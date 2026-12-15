import Foundation
import GetHogKit
import Testing

@testable import GetHog

@Suite("Today briefing")
@MainActor
struct TodayBriefingTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func error(_ id: String, hoursAgo: Double, status: String = "active") throws -> ErrorIssue {
        let first = Self.now.addingTimeInterval(-hoursAgo * 3_600)
        let json = """
        {"id":"\(id)","name":"Synthetic failure \(id)","status":"\(status)",
         "first_seen":"\(first.ISO8601Format())",
         "aggregations":{"occurrences":3,"sessions":2,"users":1}}
        """
        return try JSONDecoder().decode(ErrorIssue.self, from: Data(json.utf8))
    }

    private func health(_ id: String, severity: String, status: String = "active") throws -> HealthIssue {
        let json = """
        {"id":"\(id)","kind":"ingestion_warning","severity":"\(severity)","status":"\(status)",
         "dismissed":false,"payload":{"summary":"Synthetic warning"}}
        """
        return try JSONDecoder().decode(HealthIssue.self, from: Data(json.utf8))
    }

    @Test("only unresolved errors first seen in the last day count, newest first")
    func newErrorsOnly() throws {
        let items = TodayBriefingStore.attention(
            errors: [
                try error("old", hoursAgo: 30),
                try error("fresh", hoursAgo: 2),
                try error("fixed", hoursAgo: 1, status: "resolved"),
                try error("fresher", hoursAgo: 1),
            ],
            health: [],
            now: Self.now
        )
        #expect(items.map(\.id) == ["error.fresher", "error.fresh"])
    }

    @Test("only active critical health issues reach the briefing")
    func criticalHealthOnly() throws {
        let items = TodayBriefingStore.attention(
            errors: [],
            health: [
                try health("w", severity: "warning"),
                try health("c", severity: "critical"),
                try health("r", severity: "critical", status: "resolved"),
            ],
            now: Self.now
        )
        #expect(items.map(\.id) == ["health.c"])
    }

    @Test("all clear is claimed only when every source answered")
    func verdictIsHonest() throws {
        #expect(TodayVerdict.resolve(items: [], everySourceAnswered: true) == .allClear)
        #expect(TodayVerdict.resolve(items: [], everySourceAnswered: false) == .unknown)
        let one = [TodayAttention.newError(try error("a", hoursAgo: 1))]
        #expect(TodayVerdict.resolve(items: one, everySourceAnswered: false) == .moved(1))

        #expect(TodayStamp.line(checkedAt: Self.now, verdict: .allClear).hasSuffix("· all clear"))
        #expect(TodayStamp.line(checkedAt: Self.now, verdict: .moved(2)).hasSuffix("· 2 things to look at"))
        #expect(TodayStamp.line(checkedAt: Self.now, verdict: .moved(1)).hasSuffix("· 1 thing to look at"))
        #expect(!TodayStamp.line(checkedAt: Self.now, verdict: .unknown).contains("·"))
    }
}
