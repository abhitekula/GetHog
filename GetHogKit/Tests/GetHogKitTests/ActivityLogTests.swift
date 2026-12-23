import Foundation
import Testing

@testable import GetHogKit

/// The activity log, in the shape of PostHog's public `ActivityLog` serializer.
/// Every value here is synthetic.
@Suite("Activity log")
struct ActivityLogTests {
    private func entry(_ json: String) throws -> ActivityLogEntry {
        try JSONDecoder().decode(ActivityLogEntry.self, from: Data(json.utf8))
    }

    @Test("item ids decode whether PostHog sends a number or a string")
    func itemIDEitherType() throws {
        let numeric = try entry(#"{"id":"a","activity":"updated","scope":"FeatureFlag","item_id":42,"detail":{"name":"example-flag"}}"#)
        let string = try entry(#"{"id":"b","activity":"updated","scope":"Insight","item_id":"7","detail":{"short_id":"abc"}}"#)
        #expect(numeric.itemID == "42")
        #expect(string.itemID == "7")
        #expect(string.shortID == "abc")
    }

    @Test("a change without a user, detail or date still decodes")
    func sparseRow() throws {
        let row = try entry(#"{"id":"c","user":null,"activity":"deleted","scope":"Dashboard","is_system":true}"#)
        #expect(row.displayActor == "PostHog")
        #expect(row.isSystem)
        #expect(row.changes.isEmpty)
        #expect(row.createdAt == nil)
    }

    @Test("a one-line summary shows scalars and refuses structures")
    func changeSummary() {
        #expect(ActivityChange(field: "rollout_percentage", action: nil, before: .number(20), after: .number(50)).summary == "20 → 50")
        #expect(ActivityChange(field: "active", action: nil, before: .bool(false), after: .bool(true)).summary == "off → on")
        #expect(ActivityChange(field: "name", action: nil, before: nil, after: .string("New")).summary == "New")
        #expect(ActivityChange(field: "filters", action: nil, before: .object([:]), after: .object(["a": .number(1)])).summary == nil)
        #expect(ActivityChange(field: "name", action: nil, before: .string("Same"), after: .string("Same")).summary == nil)
    }

    @Test("a flag's own history reads its total_count envelope")
    func flagHistoryEnvelope() throws {
        let page = try JSONDecoder().decode(ActivityPage.self, from: Data(#"{"results":[],"next":null,"previous":null,"total_count":12}"#.utf8))
        #expect(page.totalCount == 12)
    }
}

/// Organization members, in the shape of PostHog's `OrganizationMember`
/// serializer. Synthetic values.
@Suite("Organization members")
struct OrganizationMemberTests {
    @Test("levels decode from PostHog's numbers, and an unknown one claims the least access")
    func levels() throws {
        let json = #"{"results":[{"id":"a","level":15,"user":{"first_name":"Ada","email":"ada@example.net"}},{"id":"b","level":99,"user":{"email":"bo@example.net"}},{"id":"c","level":8,"user":{"first_name":"Cy"},"last_login":null}]}"#
        let page = try JSONDecoder().decode(Page<OrganizationMember>.self, from: Data(json.utf8))
        let ordered = OrganizationMember.ordered(page.results)
        #expect(ordered.map(\.level) == [.owner, .admin, .member])
        #expect(ordered.last?.displayName == "bo@example.net")
        #expect(ordered[1].lastLogin == nil)
    }
}
