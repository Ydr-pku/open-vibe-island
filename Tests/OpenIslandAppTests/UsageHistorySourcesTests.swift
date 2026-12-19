import OpenIslandCore
import SwiftUI
import Testing
@testable import OpenIslandApp

struct UsageHistorySourcesTests {
    @Test func allRowsReuseSourceBucketsWithoutDoubleCountingCodex() {
        let day = "2026-12-18"
        var sources = UsageHistorySources()
        sources.add(
            style: .init(id: "Codex/local", label: "Local", color: .green),
            daily: [.init(key: day, tokens: 12)], hourly: [.init(key: "08", tokens: 4)]
        )
        sources.add(
            style: .init(id: "Antig./remote/pro", label: "Pro", color: .orange),
            daily: [.init(key: day, tokens: 20)], hourly: [.init(key: "08", tokens: 2)]
        )
        sources.add(
            style: .init(id: "Antig./remote/ultra", label: "Ultra", color: .orange),
            daily: [.init(key: day, tokens: 7)], hourly: [.init(key: "08", tokens: 0)]
        )

        let official = sources.point(kind: .officialDaily, key: day, codexTokens: 100)
        #expect(official.tokens == 127)
        #expect(official.segments.map(\.id) == ["Codex/account", "Antig./remote/pro", "Antig./remote/ultra"])
        #expect(official.segments.map(\.tokens) == [100, 20, 7])

        let local = sources.point(kind: .localDaily, key: day, codexTokens: 12)
        #expect(local.tokens == 39)
        #expect(local.segments.map(\.id) == sources.styles.map(\.id))
        #expect(local.segments.map(\.tokens) == [12, 20, 7])

        let hourly = sources.point(kind: .localHourly, key: "08", codexTokens: 4)
        #expect(hourly.label == "08:00")
        #expect(hourly.tokens == 6)
        #expect(hourly.segments.map(\.tokens) == [4, 2])
    }

    @Test func missingTotalsStayDistinctFromZeroAndProviderOnlyUsage() {
        var sources = UsageHistorySources()
        sources.add(
            style: .init(id: "Antig./local", label: "Local", color: .orange),
            daily: [], hourly: [.init(key: "08", tokens: 10)]
        )
        #expect(sources.point(kind: .localHourly, key: "08", codexTokens: nil).tokens == 10)
        #expect(sources.point(kind: .localHourly, key: "09", codexTokens: nil).tokens == nil)
        #expect(sources.point(kind: .localHourly, key: "09", codexTokens: 0).tokens == 0)

        let fallback = sources.point(kind: .localHourly, key: "08", codexTokens: 25)
        #expect(fallback.tokens == 35)
        #expect(fallback.segments.map(\.tokens) == [25, 10])
    }
}
