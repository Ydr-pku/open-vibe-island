import Foundation
import Testing
@testable import OpenIslandApp

struct GeminiUsageTests {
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
        let result = partial.preservingHistory(from: old)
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
}
