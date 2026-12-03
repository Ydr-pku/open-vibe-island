import Foundation
import OpenIslandCore

struct GeminiUsageSourceSeries: Sendable {
    let id: String
    let hostID: String
    let providerID: String
    let providerLabel: String
    let providerIndex: Int
    let providerCountOnHost: Int
    let dailyBuckets: [CodexUsageHistoryBucket]
    let hourlyBuckets: [CodexUsageHistoryBucket]
}

struct GeminiUsageSnapshot: Codable, Sendable {
    struct Record: Codable, Sendable {
        let timestamp: TimeInterval
        let tokens: Int64
    }
    struct Weekly: Codable, Sendable, Equatable {
        let remaining: Double
        let resetsAt: String?

        var resetDate: Date? {
            guard let resetsAt else { return nil }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter.date(from: resetsAt) ?? ISO8601DateFormatter().date(from: resetsAt)
        }
    }
    struct Provider: Codable, Sendable {
        let id: String
        let name: String
        var accountID: String? = nil
        let records: [Record]
        let weekly: Weekly?
        let errors: [String]
        var historyComplete: Bool? = nil
        var weeklyCapturedAt: TimeInterval? = nil

        var accountKey: String {
            if let accountID, !accountID.isEmpty { return accountID }
            return id
        }

        func quotaCapturedAt(fallback: TimeInterval) -> TimeInterval? {
            weekly == nil ? nil : (weeklyCapturedAt ?? fallback)
        }

        func preservingLastSuccess(from previous: Self?, capturedAt: TimeInterval, previousFallback: TimeInterval?) -> Self {
            Self(
                id: id,
                name: name,
                accountID: accountID ?? previous?.accountID,
                records: historyComplete == false ? (previous?.records ?? records) : records,
                weekly: weekly ?? previous?.weekly,
                errors: errors,
                historyComplete: historyComplete,
                weeklyCapturedAt: weekly != nil ? capturedAt : previous?.quotaCapturedAt(fallback: previousFallback ?? capturedAt)
            )
        }

        func buckets(hourly: Bool, now: Date = .now, calendar: Calendar = .current) -> [CodexUsageHistoryBucket] {
            GeminiUsageSnapshot.buckets(from: records, hourly: hourly, now: now, calendar: calendar)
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
    var providers: [Provider]? = nil

    var quotaCapturedAt: TimeInterval? {
        weekly == nil ? nil : (weeklyCapturedAt ?? capturedAt)
    }

    var effectiveProviders: [Provider] {
        if let providers, !providers.isEmpty {
            return providers
        }
        return [
            Provider(
                id: "antigravity",
                name: "Antigravity",
                accountID: nil,
                records: records,
                weekly: weekly,
                errors: errors,
                historyComplete: historyComplete,
                weeklyCapturedAt: quotaCapturedAt
            )
        ]
    }

    func preservingLastSuccess(from previous: Self?) -> Self {
        let preservedProviders: [Provider]? = providers.map { currentProviders in
            currentProviders.map { provider in
                let match: Provider?
                if let prevProviders = previous?.providers, !prevProviders.isEmpty {
                    match = prevProviders.first { $0.id == provider.id }
                        ?? prevProviders.first { $0.accountKey == provider.accountKey }
                } else if currentProviders.count == 1 {
                    match = previous?.effectiveProviders.first
                } else {
                    match = nil
                }
                return provider.preservingLastSuccess(
                    from: match,
                    capturedAt: capturedAt,
                    previousFallback: previous?.quotaCapturedAt ?? previous?.capturedAt
                )
            }
        }
        return Self(
            records: historyComplete == false ? (previous?.records ?? records) : records,
            weekly: weekly ?? previous?.weekly,
            errors: errors,
            capturedAt: capturedAt,
            historyComplete: historyComplete,
            weeklyCapturedAt: weekly != nil ? capturedAt : previous?.quotaCapturedAt,
            providers: preservedProviders ?? previous?.providers
        )
    }

    func buckets(hourly: Bool, now: Date = .now, calendar: Calendar = .current) -> [CodexUsageHistoryBucket] {
        Self.buckets(from: records, hourly: hourly, now: now, calendar: calendar)
    }

    static func buckets(from records: [Record], hourly: Bool, now: Date = .now, calendar: Calendar = .current) -> [CodexUsageHistoryBucket] {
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
    struct AccountQuota: Sendable, Equatable, Identifiable {
        let id: String
        let name: String
        let expandedTitle: String
        let weekly: GeminiUsageSnapshot.Weekly?
        let capturedAt: TimeInterval?
    }

    private(set) var snapshots: [String: GeminiUsageSnapshot] = [:]
    private(set) var transportErrors: [String: String] = [:]
    private var hostOrder: [String] = []
    private var refreshing = false
    private let cacheURL: URL

    init(cacheURL: URL = CodexSessionStore.defaultDirectoryURL.appendingPathComponent("gemini-usage.json")) {
        self.cacheURL = cacheURL
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode([String: GeminiUsageSnapshot].self, from: data) {
            snapshots = cached
        }
    }

    func setSnapshotsForTesting(_ snapshots: [String: GeminiUsageSnapshot]) {
        self.snapshots = snapshots
    }

    private var orderedHostIDs: [String] {
        var result = hostOrder.filter { snapshots[$0] != nil }
        let remaining = snapshots.keys.filter { !result.contains($0) }.sorted { lhs, rhs in
            if lhs == "local" { return true }
            if rhs == "local" { return false }
            return lhs < rhs
        }
        result.append(contentsOf: remaining)
        return result
    }

    var accounts: [AccountQuota] {
        let hosts = orderedHostIDs
        // Multi-provider hosts define explicit provider order (e.g. primary then Ultra),
        // keeping account indices stable regardless of which account is active locally.
        let discoveryHosts = hosts.filter { (snapshots[$0]?.effectiveProviders.count ?? 0) > 1 }
            + hosts.filter { (snapshots[$0]?.effectiveProviders.count ?? 0) <= 1 }

        var orderedKeys: [String] = []
        var namesByKey: [String: String] = [:]
        var candidatesByKey: [String: [(weekly: GeminiUsageSnapshot.Weekly, capturedAt: TimeInterval)]] = [:]

        for hostID in discoveryHosts {
            guard let snapshot = snapshots[hostID] else { continue }
            for provider in snapshot.effectiveProviders {
                let key = provider.accountKey
                if !orderedKeys.contains(key) {
                    orderedKeys.append(key)
                }
                if namesByKey[key] == nil, !provider.name.isEmpty {
                    namesByKey[key] = provider.name
                }
                if let weekly = provider.weekly {
                    let capturedAt = provider.quotaCapturedAt(fallback: snapshot.quotaCapturedAt ?? snapshot.capturedAt)
                        ?? snapshot.capturedAt
                    candidatesByKey[key, default: []].append((weekly, capturedAt))
                }
            }
        }

        let now = Date.now.timeIntervalSince1970
        let rawNames = orderedKeys.map { namesByKey[$0] ?? "Antigravity" }
        let titles = Self.expandedTitles(for: rawNames)

        return zip(orderedKeys.indices, orderedKeys).map { index, key in
            let candidates = candidatesByKey[key] ?? []
            let fresh = candidates.filter { now - $0.capturedAt < 300 }
            let selected = fresh.min(by: { $0.weekly.remaining < $1.weekly.remaining })
                ?? candidates.max(by: { $0.capturedAt < $1.capturedAt })
            return AccountQuota(
                id: key,
                name: rawNames[index],
                expandedTitle: titles[index],
                weekly: selected?.weekly,
                capturedAt: selected?.capturedAt
            )
        }
    }

    /// Collapsed island displays the second Antigravity account when two or more
    /// accounts exist, falling back to the sole account otherwise.
    var collapsedAccount: AccountQuota? {
        let current = accounts
        return current.count >= 2 ? current[1] : current.first
    }

    var weekly: GeminiUsageSnapshot.Weekly? {
        collapsedAccount?.weekly
    }

    var sources: [GeminiUsageSourceSeries] {
        orderedHostIDs.flatMap { hostID -> [GeminiUsageSourceSeries] in
            guard let snapshot = snapshots[hostID] else { return [] }
            let providers = snapshot.effectiveProviders
            let labels = Self.chartProviderLabels(for: providers.map(\.name))
            return providers.enumerated().map { index, provider in
                GeminiUsageSourceSeries(
                    id: providers.count == 1 ? hostID : "\(hostID)/\(provider.id)",
                    hostID: hostID,
                    providerID: provider.id,
                    providerLabel: labels[index],
                    providerIndex: index,
                    providerCountOnHost: providers.count,
                    dailyBuckets: provider.buckets(hourly: false),
                    hourlyBuckets: provider.buckets(hourly: true)
                )
            }
        }
    }

    var status: String {
        let now = Date.now.timeIntervalSince1970
        let currentAccounts = accounts
        let freshAccountIDs = Set(currentAccounts.filter {
            guard let at = $0.capturedAt else { return false }
            return $0.weekly != nil && now - at < 300
        }.map(\.id))

        var messages: [String] = []
        for id in transportErrors.keys.sorted() {
            if let error = transportErrors[id] {
                messages.append(error)
            }
        }
        for hostID in orderedHostIDs {
            guard transportErrors[hostID] == nil, let snapshot = snapshots[hostID] else { continue }
            for provider in snapshot.effectiveProviders {
                for error in provider.errors {
                    let isSignInOrQuotaError = error.contains("sign-in") || error.contains("quota")
                    if isSignInOrQuotaError && freshAccountIDs.contains(provider.accountKey) {
                        continue
                    }
                    if !messages.contains(error) {
                        messages.append(error)
                    }
                }
            }
        }
        let staleDates = currentAccounts.compactMap { account -> TimeInterval? in
            guard account.weekly != nil, let at = account.capturedAt, now - at >= 300 else { return nil }
            return at
        }
        if let oldestStale = staleDates.min() {
            messages.append("Showing the last successful Gemini quota from " + Date(timeIntervalSince1970: oldestStale).formatted() + ".")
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
        hostOrder = targets.map(\.0)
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
                    transportErrors[id] = nil
                } else {
                    transportErrors[id] = error
                }
            }
        }
        snapshots = snapshots.filter { id, _ in targets.contains { $0.0 == id } }
        transportErrors = transportErrors.filter { id, _ in targets.contains { $0.0 == id } }
        if let data = try? JSONEncoder().encode(snapshots) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    static func expandedTitles(for names: [String]) -> [String] {
        guard names.count > 1 else {
            return names.map { _ in "Antigravity" }
        }
        let base = names.map { raw -> String in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Antigravity") != .orderedSame else {
                return "Antig."
            }
            if trimmed.lowercased().hasPrefix("antigravity") {
                let suffix = String(trimmed.dropFirst("antigravity".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " _-."))
                if suffix.isEmpty { return "Antig." }
                return suffix.count < 3 ? "Antig.\(suffix)" : suffix
            }
            return trimmed
        }
        return disambiguate(base, separator: "")
    }

    static func chartProviderLabels(for names: [String]) -> [String] {
        guard names.count > 1 else {
            return names.map { _ in "Antig." }
        }
        let base = names.map { raw -> String in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Antigravity") != .orderedSame else {
                return "Antig."
            }
            if trimmed.lowercased().hasPrefix("antigravity") {
                let suffix = String(trimmed.dropFirst("antigravity".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: " _-."))
                return suffix.isEmpty ? "Antig." : "Antig. \(suffix)"
            }
            return trimmed
        }
        return disambiguate(base, separator: " ")
    }

    private static func disambiguate(_ labels: [String], separator: String) -> [String] {
        var totals: [String: Int] = [:]
        for label in labels { totals[label, default: 0] += 1 }
        var seen: [String: Int] = [:]
        return labels.map { label in
            guard (totals[label] ?? 0) > 1 else { return label }
            let next = (seen[label] ?? 0) + 1
            seen[label] = next
            return "\(label)\(separator)\(next)"
        }
    }
}
