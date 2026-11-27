import Foundation
import OpenIslandCore

struct GeminiUsageSnapshot: Codable, Sendable {
    struct Record: Codable, Sendable {
        let timestamp: TimeInterval
        let tokens: Int64
    }
    struct Weekly: Codable, Sendable {
        let remaining: Double
        let resetsAt: String?

        var resetDate: Date? {
            guard let resetsAt else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: resetsAt) ?? ISO8601DateFormatter().date(from: resetsAt)
        }
    }
    let records: [Record]
    let weekly: Weekly?
    let errors: [String]
    let capturedAt: TimeInterval
    var historyComplete: Bool? = nil

    // Independent of history refreshes, so failed quota probes cannot make an
    // old quota look newly fetched. Older cache files use capturedAt.
    var weeklyCapturedAt: TimeInterval? = nil

    var quotaCapturedAt: TimeInterval? {
        weekly == nil ? nil : (weeklyCapturedAt ?? capturedAt)
    }

    func preservingLastSuccess(from previous: Self?) -> Self {
        Self(records: historyComplete == false ? (previous?.records ?? records) : records,
             weekly: weekly ?? previous?.weekly, errors: errors,
             capturedAt: capturedAt, historyComplete: historyComplete,
             weeklyCapturedAt: weekly != nil ? capturedAt : previous?.quotaCapturedAt)
    }

    func buckets(hourly: Bool, now: Date = .now, calendar: Calendar = .current) -> [CodexUsageHistoryBucket] {
        let today = calendar.startOfDay(for: now)
        let first = hourly ? today : calendar.date(byAdding: .day, value: -29, to: today)!
        var totals: [String: Int64] = [:]
        for record in records where record.tokens >= 0 {
            let date = Date(timeIntervalSince1970: record.timestamp)
            guard date >= first, date <= now else { continue }
            let parts = calendar.dateComponents([.year, .month, .day, .hour], from: date)
            let key = hourly ? String(format: "%02d", parts.hour ?? 0)
                : String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            totals[key, default: 0] += record.tokens
        }
        return totals.map { .init(key: $0.key, tokens: $0.value) }.sorted { $0.key < $1.key }
    }
}

@Observable @MainActor
final class GeminiUsageMonitor {
    private(set) var snapshots: [String: GeminiUsageSnapshot] = [:]
    private(set) var errors: [String: String] = [:]
    private var refreshing = false
    private let cacheURL: URL

    init(cacheURL: URL = CodexSessionStore.defaultDirectoryURL.appendingPathComponent("gemini-usage.json")) {
        self.cacheURL = cacheURL
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode([String: GeminiUsageSnapshot].self, from: data) {
            snapshots = cached
        }
    }

    private var selectedWeeklySnapshot: GeminiUsageSnapshot? {
        let available = snapshots.values.filter { $0.weekly != nil }
        let fresh = available.filter { Date.now.timeIntervalSince1970 - ($0.quotaCapturedAt ?? 0) < 300 }
        // Prefer current probes over stale readings from an unavailable machine.
        if let current = fresh.min(by: { $0.weekly!.remaining < $1.weekly!.remaining }) {
            return current
        }
        return available.max { ($0.quotaCapturedAt ?? 0) < ($1.quotaCapturedAt ?? 0) }
    }

    var weekly: GeminiUsageSnapshot.Weekly? { selectedWeeklySnapshot?.weekly }

    var sources: [CodexUsageSourceBuckets] {
        snapshots.keys.sorted().map { id in
            let snapshot = snapshots[id]!
            return .init(sourceID: id, dailyBuckets: snapshot.buckets(hourly: false),
                         hourlyBuckets: snapshot.buckets(hourly: true))
        }
    }

    var status: String {
        var messages = errors.keys.sorted().compactMap { errors[$0] }
        if let at = selectedWeeklySnapshot?.quotaCapturedAt,
           Date.now.timeIntervalSince1970 - at >= 300 {
            messages.append("Showing the last successful Gemini quota from " + Date(timeIntervalSince1970: at).formatted() + ".")
        }
        return messages.joined(separator: "\n")
    }

    func refresh(remoteSources: [CodexRemoteUsageSource]) async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        guard let url = Bundle.module.url(forResource: "gemini-usage", withExtension: "py"),
              let script = try? Data(contentsOf: url) else { return }
        var targets = [("local", [String]())]
        for source in remoteSources where !targets.contains(where: { $0.0 == source.hostID }) {
            targets.append((source.hostID, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                                          "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2",
                                          "--", source.sshAlias, "python3 -"]))
        }
        await withTaskGroup(of: (String, GeminiUsageSnapshot?, String?).self) { group in
            for (id, arguments) in targets {
                group.addTask {
                    do {
                        let data = try await RemoteUsageCommand.run(
                            executable: URL(fileURLWithPath: id == "local" ? "/usr/bin/env" : "/usr/bin/ssh"),
                            arguments: id == "local" ? ["python3", "-"] : arguments,
                            input: script, timeout: 55, maximumOutputBytes: 8 * 1_024 * 1_024
                        )
                        let snapshot = try JSONDecoder().decode(GeminiUsageSnapshot.self, from: data)
                        return (id, snapshot, nil)
                    } catch {
                        return (id, nil, "Gemini usage could not be refreshed on \(id).")
                    }
                }
            }
            for await (id, snapshot, error) in group {
                if let snapshot {
                    snapshots[id] = snapshot.preservingLastSuccess(from: snapshots[id])
                    errors[id] = snapshot.errors.isEmpty ? nil : snapshot.errors.joined(separator: "\n")
                } else {
                    errors[id] = error
                }
            }
        }
        snapshots = snapshots.filter { id, _ in targets.contains { $0.0 == id } }
        if let data = try? JSONEncoder().encode(snapshots) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }
}
