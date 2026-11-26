import AppKit
import Foundation
import OpenIslandCore

/// Manages the lifecycle of the Codex app-server connection.
///
/// Automatically starts the app-server subprocess when Codex.app is
/// detected, and tears it down when the app quits.  Converts incoming
/// app-server notifications into `AgentEvent`s that flow through the
/// standard `SessionState` reducer.
@Observable
@MainActor
final class CodexAppServerCoordinator {
    @ObservationIgnored
    private var client: CodexAppServerClient?

    @ObservationIgnored
    private var connectTask: Task<Void, Never>?

    @ObservationIgnored
    private let resolveExecutable: () -> URL?

    @ObservationIgnored
    private let resolveT3Executable: () -> URL?

    init(resolveExecutable: @escaping () -> URL? = {
        guard let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            return nil
        }
        return CodexAppServerCoordinator.bundledCodexExecutable(in: bundleURL)
    }, resolveT3Executable: @escaping () -> URL? = {
        CodexAppServerCoordinator.t3CodexExecutable()
    }) {
        self.resolveExecutable = resolveExecutable
        self.resolveT3Executable = resolveT3Executable
    }

    /// Callback to emit AgentEvents into AppModel.
    @ObservationIgnored
    var onEvent: ((AgentEvent) -> Void)?

    /// Callback to log status messages.
    @ObservationIgnored
    var onStatusMessage: ((String) -> Void)?

    /// Returns `true` if a session with the given id is already tracked.
    /// Used to avoid re-emitting `sessionStarted` (which rebuilds the
    /// session and wipes richer state from hooks/rediscovery).
    @ObservationIgnored
    var isSessionTracked: ((String) -> Bool)?

    /// Called after the client is ready so account usage can refresh
    /// immediately instead of waiting for the polling interval.
    @ObservationIgnored
    var onConnected: (() -> Void)?

    private(set) var isConnected = false

    // MARK: - Public API

    /// Ensure a connection exists.  Called from the monitoring loop when
    /// Codex.app is detected as running.  Idempotent — does nothing if
    /// already connected or a connection attempt is in progress.
    func ensureConnected() {
        guard !isConnected, connectTask == nil else { return }

        // Resolve the Codex.app bundle location dynamically — users may
        // have installed Codex outside `/Applications` (e.g. ~/Applications).
        guard let codexURL = resolveExecutable() else {
            onStatusMessage?("Could not find the bundled Codex app-server executable.")
            return
        }
        let codexPath = codexURL.path

        connectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let newClient = CodexAppServerClient(codexPath: codexPath)
                newClient.onNotification = { [weak self] notification in
                    Task { @MainActor [weak self] in
                        self?.handleNotification(notification)
                    }
                }
                try await newClient.start()

                self.client = newClient
                self.isConnected = true
                self.connectTask = nil

                self.onStatusMessage?("Connected to Codex app-server.")
                self.onConnected?()

                // Fetch currently loaded threads and create sessions.
                await self.syncLoadedThreads()
            } catch {
                self.connectTask = nil
                self.onStatusMessage?("Failed to connect to Codex app-server: \(error.localizedDescription)")
            }
        }
    }

    /// Newer desktop bundles embed a signed CLI app; older Codex versions
    /// put the executable directly in Resources. Resolve within the selected
    /// app bundle so usage and notifications use the desktop's own CLI.
    static func bundledCodexExecutable(
        in bundleURL: URL,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        [
            "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "Contents/Resources/codex-cli/bin/codex",
            "Contents/Resources/codex",
        ]
        .map { bundleURL.appendingPathComponent($0) }
        .first { isExecutable($0.path) }
    }

    static func t3CodexExecutable(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) -> URL? {
        let tools = home.appendingPathComponent(".t3/tools/codex", isDirectory: true)
        guard let versions = try? fileManager.contentsOfDirectory(
            at: tools, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }

        return versions.sorted {
            $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending
        }
        .map { $0.appendingPathComponent("bin/codex", isDirectory: false) }
        .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    func readUsageSnapshot() async throws -> CodexUsageSnapshot? {
        try await readAccountData { try await $0.readRateLimits() }
    }

    func readAccountUsageSnapshot() async throws -> CodexAccountUsageSnapshot {
        guard let snapshot = try await readAccountData({ try await $0.readAccountUsage() }) else {
            throw CodexAppServerError.notConnected
        }
        return snapshot
    }

    private func readAccountData<Value: Sendable>(
        _ read: (CodexAppServerClient) async throws -> Value?
    ) async throws -> Value? {
        var lastError: (any Error)?
        if let client, isConnected {
            do {
                if let value = try await read(client) { return value }
            } catch {
                lastError = error
            }
        }

        // Standalone account readers never become the desktop session connection.
        for executable in [resolveT3Executable(), resolveExecutable()].compactMap({ $0 }) {
            let reader = CodexAppServerClient(codexPath: executable.path)
            defer { reader.stop() }
            do {
                try await reader.start()
                if let value = try await read(reader) { return value }
            } catch {
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    /// Disconnect and clean up.  Called when Codex.app is no longer running.
    func disconnect() {
        connectTask?.cancel()
        connectTask = nil
        client?.stop()
        client = nil
        isConnected = false
    }

    // MARK: - Thread sync

    private func syncLoadedThreads() async {
        guard let client else { return }
        do {
            let threads = try await client.listLoadedThreads()
            var created = 0
            for thread in threads where !thread.ephemeral {
                // Skip threads already tracked — re-emitting sessionStarted
                // rebuilds the AgentSession and would wipe richer state
                // already accumulated from hooks or rediscovery.
                if isSessionTracked?(thread.id) == true { continue }
                emitSessionStarted(from: thread)
                created += 1
            }
            if created > 0 {
                onStatusMessage?("Synced \(created) new Codex thread(s) from app-server.")
            }
        } catch {
            onStatusMessage?("Failed to list loaded Codex threads: \(error.localizedDescription)")
        }
    }

    // MARK: - Notification handling

    private func handleNotification(_ notification: CodexAppServerNotification) {
        switch notification {
        case .threadStarted(let thread):
            guard !thread.ephemeral else { return }
            guard isSessionTracked?(thread.id) != true else { return }
            emitSessionStarted(from: thread)

        case .threadStatusChanged(let threadId, let status):
            switch status.type {
            case .active:
                if status.isWaitingOnApproval {
                    onEvent?(.permissionRequested(
                        PermissionRequested(
                            sessionID: threadId,
                            request: PermissionRequest(
                                title: "Approval Required",
                                summary: "Codex is waiting for approval.",
                                affectedPath: ""
                            ),
                            timestamp: .now
                        )
                    ))
                } else if status.isWaitingOnUserInput {
                    onEvent?(.questionAsked(
                        QuestionAsked(
                            sessionID: threadId,
                            prompt: QuestionPrompt(
                                title: "Codex is waiting for input.",
                                options: []
                            ),
                            timestamp: .now
                        )
                    ))
                } else {
                    onEvent?(.activityUpdated(
                        SessionActivityUpdated(
                            sessionID: threadId,
                            summary: "Codex is working…",
                            phase: .running,
                            timestamp: .now
                        )
                    ))
                }
            case .idle:
                // Idle means "between turns" in the same thread — the thread
                // is still open.  Only `thread/closed` truly ends a session.
                onEvent?(.activityUpdated(
                    SessionActivityUpdated(
                        sessionID: threadId,
                        summary: "Idle.",
                        phase: .completed,
                        timestamp: .now
                    )
                ))
            case .systemError:
                // Quota limits and other hard failures can leave the thread in
                // systemError without a turn/completed notification. Mark the
                // turn as finished so the island does not stay stuck running.
                onEvent?(.activityUpdated(
                    SessionActivityUpdated(
                        sessionID: threadId,
                        summary: "Turn failed.",
                        phase: .completed,
                        timestamp: .now
                    )
                ))
            case .notLoaded:
                break
            }

        case .threadClosed(let threadId):
            onEvent?(.sessionCompleted(
                SessionCompleted(
                    sessionID: threadId,
                    summary: "Codex thread closed.",
                    timestamp: .now,
                    isSessionEnd: true
                )
            ))

        case .threadNameUpdated:
            // Title updates don't have a dedicated AgentEvent and we can't
            // safely overwrite phase/summary here (would clobber running or
            // waiting-for-approval state).  Skip for now — the title is
            // populated at sessionStarted time which is usually enough.
            break

        case .turnStarted(let threadId, _):
            onEvent?(.activityUpdated(
                SessionActivityUpdated(
                    sessionID: threadId,
                    summary: "Codex is working…",
                    phase: .running,
                    timestamp: .now
                )
            ))

        case .turnCompleted(let threadId, let turn):
            // A turn completing doesn't end the thread — the user can send
            // another message.  Use activityUpdated(phase: .completed) so the
            // session stays visible as "Completed" rather than being torn
            // down.  `thread/closed` is the authoritative end signal.
            let summary: String
            switch turn.status {
            case .completed: summary = "Turn completed."
            case .interrupted: summary = "Turn interrupted."
            case .failed: summary = "Turn failed."
            case .inProgress: summary = "Turn in progress."
            }
            onEvent?(.activityUpdated(
                SessionActivityUpdated(
                    sessionID: threadId,
                    summary: summary,
                    phase: .completed,
                    timestamp: .now
                )
            ))

        case .unknown:
            break
        }
    }

    // MARK: - Helpers

    private func emitSessionStarted(from thread: CodexThread) {
        let workspaceName = Self.displayWorkspaceName(for: thread.cwd)
        let threadName = thread.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = threadName.flatMap { $0.isEmpty ? nil : $0 } ?? workspaceName
        let prompt = CodexSessionPresentationSanitizer.prompt(thread.preview)
        let summary = prompt.map { String($0.prefix(120)) } ?? "Codex session."

        let phase: SessionPhase
        switch thread.status.type {
        case .active: phase = .running
        case .idle: phase = .completed
        case .notLoaded, .systemError: phase = .completed
        }

        onEvent?(.sessionStarted(
            SessionStarted(
                sessionID: thread.id,
                title: title,
                tool: .codex,
                origin: .live,
                initialPhase: phase,
                summary: summary,
                timestamp: .now,
                jumpTarget: JumpTarget(
                    terminalApp: "Codex.app",
                    workspaceName: workspaceName,
                    paneTitle: title,
                    workingDirectory: thread.cwd,
                    codexThreadID: thread.id
                ),
                codexMetadata: CodexSessionMetadata(
                    transcriptPath: thread.path,
                    initialUserPrompt: prompt
                )
            )
        ))
    }

    /// Produces a stable project label for Codex Desktop threads. Foundation
    /// reports `/` as the last path component of the filesystem root, which
    /// previously leaked into headlines such as `/ · <recommended_plugins>`.
    static func displayWorkspaceName(for cwd: String) -> String {
        let trimmedCWD = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCWD.isEmpty else {
            return "Codex"
        }

        let standardizedPath = URL(fileURLWithPath: trimmedCWD).standardizedFileURL.path
        guard standardizedPath != "/" else {
            return "Codex"
        }

        let workspaceName = WorkspaceNameResolver.workspaceName(for: trimmedCWD)
        return workspaceName == "Workspace" ? "Codex" : workspaceName
    }
}
