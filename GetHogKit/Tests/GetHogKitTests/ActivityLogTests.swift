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

/// Prompt payloads come in three shapes; each must read as text, in order.
@Suite("Prompt library")
struct LLMPromptTests {
    private func parts(_ payload: String) throws -> [PromptPart] {
        let json = #"{"id":"p","name":"n","version":1,"prompt":\#(payload)}"#
        return try JSONDecoder().decode(LLMPrompt.self, from: Data(json.utf8)).parts
    }

    @Test("a string template, chat messages, and content blocks all read as text")
    func payloadShapes() throws {
        #expect(try parts(#""Hello {{name}}""#).map(\.text) == ["Hello {{name}}"])
        let chat = try parts(#"[{"role":"system","content":"Be brief."},{"role":"user","content":"Hi"}]"#)
        #expect(chat.map(\.role) == ["system", "user"])
        #expect(chat.map(\.text) == ["Be brief.", "Hi"])
        let blocks = try parts(#"[{"role":"system","content":[{"type":"text","text":"A"},{"type":"text","text":"B"}]}]"#)
        #expect(blocks.first?.text == "A\n\nB")
    }

    @Test("a payload that is neither is shown as JSON rather than dropped")
    func unknownShape() throws {
        let other = try parts(#"{"template":"x"}"#)
        #expect(other.count == 1)
        #expect(other.first?.text.contains("template") == true)
    }

    @Test("a prompt name becomes one escaped path segment")
    func nameEscaping() {
        let endpoint = PostHogAPI.llmPromptResolution(projectID: 1, name: "support reply/v2")
        #expect(endpoint.path == "/api/projects/1/llm_prompts/resolve/name/support%20reply%2Fv2/")
    }
}

/// Sharing answers a GET with a one-element array and a PATCH with the object.
@Suite("Share links")
struct SharingConfigurationTests {
    @Test("both response shapes decode, and only an enabled link has a URL")
    func shapes() throws {
        let host = URL(string: "https://us.posthog.com")!
        let list = try SharingConfiguration.decode(Data(#"[{"enabled":true,"access_token":"tok-example"}]"#.utf8))
        #expect(list.url(host: host)?.absoluteString == "https://us.posthog.com/shared/tok-example")
        let object = try SharingConfiguration.decode(Data(#"{"enabled":false,"access_token":"tok-example"}"#.utf8))
        #expect(object.url(host: host) == nil)
        let empty = try SharingConfiguration.decode(Data("[]".utf8))
        #expect(!empty.enabled)
    }

    @Test("turning a link on sends only enabled, by PATCH, to the object's own path")
    func writeShape() throws {
        let endpoint = try #require(PostHogAPI.setSharing(projectID: 1, target: .recording("abc"), enabled: true))
        #expect(endpoint.method == "PATCH")
        #expect(endpoint.path == "/api/projects/1/session_recordings/abc/sharing/")
        #expect(String(decoding: endpoint.body ?? Data(), as: UTF8.self) == #"{"enabled":true}"#)
    }
}

/// Scheduled flag changes: what is sent, and what counts as still to happen.
@Suite("Scheduled flag changes")
struct ScheduledFlagChangeTests {
    private func change(_ json: String) throws -> ScheduledFlagChange {
        try JSONDecoder().decode(ScheduledFlagChange.self, from: Data(json.utf8))
    }

    @Test("a schedule sends update_status for exactly this flag, at the chosen time")
    func requestBody() throws {
        let when = Date(timeIntervalSince1970: 1_767_960_000)
        let endpoint = try #require(PostHogAPI.scheduleFlagStatus(projectID: 1, flagID: 42, enable: false, at: when, repeating: .weekly))
        #expect(endpoint.method == "POST")
        let body = try #require(endpoint.body)
        let object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["record_id"] as? String == "42")
        #expect(object["model_name"] as? String == "FeatureFlag")
        let payload = try #require(object["payload"] as? [String: Any])
        #expect(payload["operation"] as? String == "update_status")
        #expect(payload["value"] as? Bool == false)
        #expect(object["is_recurring"] as? Bool == true)
        #expect(object["recurrence_interval"] as? String == "weekly")
        #expect(PostHogDate.parse(object["scheduled_at"] as? String ?? "") == when)
    }

    @Test("operations read from the payload; a run or failed one-off is no longer pending")
    func operationsAndPending() throws {
        let on = try change(#"{"id":1,"record_id":"42","payload":{"operation":"update_status","value":true},"executed_at":null}"#)
        #expect(on.operation == .turnOn)
        #expect(on.isPending())
        let ran = try change(#"{"id":2,"record_id":42,"payload":{"operation":"add_release_condition","value":{}},"executed_at":"2026-01-05T10:00:00Z"}"#)
        #expect(ran.operation == .releaseConditions)
        #expect(ran.recordID == "42")
        #expect(!ran.isPending())
        let failed = try change(#"{"id":3,"record_id":"42","payload":{"operation":"update_status","value":false},"failure_reason":"Flag deleted"}"#)
        #expect(!failed.isPending())
        let repeating = try change(#"{"id":4,"record_id":"42","payload":{"operation":"update_status","value":false},"is_recurring":true,"recurrence_interval":"daily","executed_at":"2026-01-05T10:00:00Z"}"#)
        #expect(repeating.recurrence == .daily)
        #expect(repeating.isPending())
    }
}
