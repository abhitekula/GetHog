import Foundation
import GetHogKit
import Testing

@testable import GetHog

@Suite("Today: needs you")
@MainActor
struct TodayNeedsTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func error(_ id: String, hoursAgo: Double, status: String = "active") throws -> ErrorIssue {
        let first = Self.now.addingTimeInterval(-hoursAgo * 3_600)
        let json = """
        {"id":"\(id)","name":"Error","description":"Synthetic failure \(id)\\nat frame","status":"\(status)",
         "first_seen":"\(first.ISO8601Format())","last_seen":"\(first.ISO8601Format())",
         "aggregations":{"occurrences":3,"sessions":2,"users":1}}
        """
        return try JSONDecoder().decode(ErrorIssue.self, from: Data(json.utf8))
    }

    private func health(_ id: String, severity: String) throws -> HealthIssue {
        let json = """
        {"id":"\(id)","kind":"ingestion_warning","severity":"\(severity)","status":"active",
         "dismissed":false,"payload":{"summary":"Synthetic warning"}}
        """
        return try JSONDecoder().decode(HealthIssue.self, from: Data(json.utf8))
    }

    @Test("new errors outrank critical health, which outranks older errors; many of a kind collapse")
    func rankingAndCollapsing() throws {
        var input = TodayNeedsInput()
        input.errors = [
            try error("old1", hoursAgo: 50), try error("old2", hoursAgo: 60), try error("old3", hoursAgo: 70),
            try error("fresh", hoursAgo: 2),
            try error("fixed", hoursAgo: 1, status: "resolved"),
        ]
        input.health = [try health("c", severity: "critical"), try health("w", severity: "warning")]

        let needs = TodayNeedsRanking.needs(from: input, now: Self.now)

        #expect(needs.map(\.kind) == [.newError, .criticalHealth, .activeError])
        // The message, not the exception class, names an error.
        #expect(needs[0].title == "Synthetic failure fresh")
        #expect(needs[2].title == "3 active errors")
        #expect(TodayNeedsRanking.readableTitle("fix(std-studio): import the icon") == "Import the icon")
        #expect(TodayNeedsRanking.readableTitle("Ratio: 3 to 1") == "Ratio: 3 to 1")
    }

    @Test("all clear is claimed only when every check answered")
    func verdictIsHonest() {
        #expect(TodayFeedStore.verdict(needs: 0, unanswered: 0) == "all clear")
        #expect(TodayFeedStore.verdict(needs: 0, unanswered: 1) == nil)
        #expect(TodayFeedStore.verdict(needs: 2, unanswered: 1) == "2 need you")
    }

    @Test("a snooze lives on this device until tomorrow and goes on sign-out")
    func snoozeIsLocalAndBounded() throws {
        let defaults = try #require(UserDefaults(suiteName: "TodayNeedsTests-\(UUID().uuidString)"))
        let preferences = TodayPreferences(projectID: 1, defaults: defaults)
        preferences.snooze("error.a", now: Self.now)

        #expect(preferences.isSnoozed("error.a", now: Self.now))
        #expect(!preferences.isSnoozed("error.a", now: Self.now.addingTimeInterval(2 * 86_400)))
        #expect(!TodayPreferences(projectID: 2, defaults: defaults).isSnoozed("error.a", now: Self.now))

        TodayPreferences.clearAll(defaults: defaults)
        #expect(!preferences.isSnoozed("error.a", now: Self.now))
    }
}

@Suite("Capability memory")
struct CapabilityMemoryTests {
    @Test("only a verdict PostHog gave is remembered, and only for its own sign-in")
    func onlyAnsweredVerdictsAreKept() throws {
        let defaults = try #require(UserDefaults(suiteName: "CapabilityMemoryTests-\(UUID().uuidString)"))
        let scope = FlagWriteScope(projectID: 1, projectRegion: .usCloud, authSessionID: UUID())
        let other = FlagWriteScope(projectID: 1, projectRegion: .usCloud, authSessionID: UUID())
        var answered: [Capability: CapabilityStatus] = [:]
        for capability in Capability.allCases { answered[capability] = .available }
        answered[.flags] = .locked(scope: "feature_flag:read")

        CapabilityMemory.remember(CapabilityReport(results: answered), scope: scope, defaults: defaults)
        #expect(CapabilityMemory.recall(scope: scope, defaults: defaults)?.isAvailable(.flags) == false)
        #expect(CapabilityMemory.recall(scope: other, defaults: defaults) == nil)
        #expect(CapabilityMemory.recall(scope: scope, now: Date().addingTimeInterval(CapabilityMemory.lifetime + 1), defaults: defaults) == nil)

        var flaky = answered
        flaky[.events] = .failed("timed out")
        CapabilityMemory.remember(CapabilityReport(results: flaky), scope: scope, defaults: defaults)
        #expect(CapabilityMemory.recall(scope: scope, defaults: defaults) == nil)
    }
}
