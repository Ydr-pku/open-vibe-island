import Foundation
import Testing
@testable import OpenIslandApp

struct GeminiUsageTests {
    @Test func emptyQuotaKeepsLastSuccessWhileHistoryContinuesUpdating() throws {
        let old = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 42, resetsAt: "2026-11-28T00:00:00Z"),
                                      errors: [], capturedAt: 100)
        let failed = GeminiUsageSnapshot(records: [.init(timestamp: 200, tokens: 500)], weekly: nil,
                                         errors: ["sign-in expired"], capturedAt: 200, historyComplete: true)
        let retained = failed.preservingLastSuccess(from: old)
        #expect(retained.weekly?.remaining == 42)
        #expect(retained.weekly?.resetsAt == old.weekly?.resetsAt)
        #expect(retained.quotaCapturedAt == 100)
        #expect(retained.records.first?.tokens == 500)
        let again = failed.preservingLastSuccess(from: retained)
        #expect(again.quotaCapturedAt == 100)
        let new = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 0, resetsAt: nil), errors: [], capturedAt: 300)
            .preservingLastSuccess(from: again)
        #expect(new.weekly?.remaining == 0)
        #expect(new.quotaCapturedAt == 300)
        #expect(failed.preservingLastSuccess(from: nil).weekly == nil)
    }

    @MainActor @Test func staleQuotaSurvivesRestartAndFreshProbeTakesPriority() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date.now.timeIntervalSince1970
        let old = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 10, resetsAt: nil), errors: [], capturedAt: now - 3600)
        let latest = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 50, resetsAt: nil), errors: [], capturedAt: now - 900)
        try JSONEncoder().encode(["local": latest, "remote": old]).write(to: url)
        let restored = GeminiUsageMonitor(cacheURL: url)
        #expect(restored.weekly?.remaining == 50)
        #expect(restored.status.contains("last successful"))
        let fresh = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 80, resetsAt: nil), errors: [], capturedAt: now)
        try JSONEncoder().encode(["local": fresh, "remote": old]).write(to: url)
        #expect(GeminiUsageMonitor(cacheURL: url).weekly?.remaining == 80)
    }

    @Test func bucketsUseDisplayTimezoneAndExcludeFutureAndOldRecords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        let now = ISO8601DateFormatter().date(from: "2026-11-26T01:00:00Z")!
        let snapshot = GeminiUsageSnapshot(records: [
            .init(timestamp: now.timeIntervalSince1970 - 10 * 3600, tokens: 10),
            .init(timestamp: now.timeIntervalSince1970 - 2 * 3600, tokens: 20),
            .init(timestamp: now.timeIntervalSince1970 - 2 * 3600 + 1, tokens: 30),
            .init(timestamp: now.timeIntervalSince1970 + 1, tokens: 100),
            .init(timestamp: now.timeIntervalSince1970 - 31 * 86400, tokens: 100)
        ], weekly: nil, errors: [], capturedAt: now.timeIntervalSince1970)
        let daily = snapshot.buckets(hourly: false, now: now, calendar: calendar)
        #expect(daily.map(\.key) == ["2026-11-25", "2026-11-26"])
        #expect(daily.map(\.tokens) == [10, 50])
        let hourly = snapshot.buckets(hourly: true, now: now, calendar: calendar)
        #expect(hourly.map(\.key) == ["07"])
        #expect(hourly.map(\.tokens) == [50])
    }

    @Test func partialReadPreservesHistoryButAcceptsNewQuota() {
        let old = GeminiUsageSnapshot(records: [.init(timestamp: 100, tokens: 500)],
                                      weekly: nil, errors: [], capturedAt: 100)
        let partial = GeminiUsageSnapshot(records: [], weekly: .init(remaining: 30, resetsAt: nil),
                                          errors: ["read failed"], capturedAt: 200, historyComplete: false)
        let result = partial.preservingLastSuccess(from: old)
        #expect(result.records.first?.tokens == 500)
        #expect(result.weekly?.remaining == 30)
        #expect(result.capturedAt == 200)
    }

    @Test func weeklyResetSupportsBothISOFormats() {
        let plain = GeminiUsageSnapshot.Weekly(remaining: 20, resetsAt: "2026-11-28T00:00:00Z")
        let fractional = GeminiUsageSnapshot.Weekly(remaining: 20, resetsAt: "2026-11-28T08:00:00.000+08:00")
        #expect(plain.resetDate != nil)
        #expect(plain.resetDate == fractional.resetDate)
        #expect(GeminiUsageSnapshot.Weekly(remaining: 100, resetsAt: nil).resetDate == nil)
    }

    @MainActor @Test func cachedUltraAloneCannotSupplyProQuota() {
        let ultra = GeminiUsageSnapshot.Provider(
            id: "antigravity_antigravityultra", name: "AntigravityUltra",
            records: [], weekly: .init(remaining: 95, resetsAt: nil), errors: []
        )
        let snapshot = GeminiUsageSnapshot(records: [], weekly: ultra.weekly, errors: [],
                                          capturedAt: Date.now.timeIntervalSince1970, providers: [ultra])
        let monitor = GeminiUsageMonitor()
        monitor.setSnapshotsForTesting(["remote": snapshot])
        #expect(monitor.weekly == nil)
    }

    @MainActor @Test func multipleRemoteProvidersSeparateHistoryAndShowOnlyProQuota() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date.now.timeIntervalSince1970

        let local = GeminiUsageSnapshot(
            records: [.init(timestamp: now - 60, tokens: 100)],
            weekly: .init(remaining: 31, resetsAt: "2026-12-08T07:57:30Z"),
            errors: [],
            capturedAt: now,
            historyComplete: true,
            providers: [
                .init(
                    id: "antigravity",
                    name: "Antigravity",
                    accountID: "acct-1",
                    records: [.init(timestamp: now - 60, tokens: 100)],
                    weekly: .init(remaining: 31, resetsAt: "2026-12-08T07:57:30Z"),
                    errors: [],
                    historyComplete: true
                )
            ]
        )
        let remote = GeminiUsageSnapshot(
            records: [.init(timestamp: now - 60, tokens: 300), .init(timestamp: now - 60, tokens: 700)],
            weekly: .init(remaining: 95, resetsAt: "2026-12-10T06:06:30Z"),
            errors: ["Antigravity sign-in expired. Start an Antigravity turn in T3 to refresh it."],
            capturedAt: now,
            historyComplete: true,
            providers: [
                .init(
                    id: "antigravity",
                    name: "Antigravity",
                    accountID: "acct-1",
                    records: [.init(timestamp: now - 60, tokens: 300)],
                    weekly: nil,
                    errors: ["Antigravity sign-in expired. Start an Antigravity turn in T3 to refresh it."],
                    historyComplete: true
                ),
                .init(
                    id: "antigravity_antigravityultra",
                    name: "AntigravityUltra",
                    accountID: "acct-2",
                    records: [.init(timestamp: now - 60, tokens: 700)],
                    weekly: .init(remaining: 95, resetsAt: "2026-12-10T06:06:30Z"),
                    errors: [],
                    historyComplete: true
                ),
            ]
        )
        try JSONEncoder().encode(["local": local, "remote": remote]).write(to: url)

        let monitor = GeminiUsageMonitor(cacheURL: url)
        #expect(monitor.weekly?.remaining == 31)
        // Sign-in expired on remote acct-1 is suppressed because local acct-1 is fresh.
        #expect(monitor.status.isEmpty)

        // All three series (local + two remote providers) appear independently in chart sources.
        #expect(monitor.sources.count == 3)
        #expect(monitor.sources.map(\.providerLabel) == ["Antig.", "Antig.", "Antig. Ultra"])

        let model = AppModel()
        model.showCodexUsage = true
        model.geminiUsage.setSnapshotsForTesting(["local": local, "remote": remote])

        if case let .weekly(closedQuotas)? = model.islandClosedRightSlotContent(compactTitle: true) {
            #expect(closedQuotas.count == 1)
            #expect(closedQuotas[0].title == "A.")
            #expect(closedQuotas[0].remaining == 31)
        } else {
            Issue.record("Expected collapsed right slot to show only Pro")
        }

        if case let .weekly(openedQuotas)? = model.islandClosedRightSlotContent() {
            #expect(openedQuotas.count == 1)
            #expect(openedQuotas.map(\WeeklyQuotaPresentation.title) == ["Antigravity Pro"])
            #expect(openedQuotas.map(\WeeklyQuotaPresentation.remaining) == [31])
        } else {
            Issue.record("Expected opened right slot to show Pro")
        }
    }
}
