import GetHogKit
import Testing

@testable import GetHog

@Suite("Event display names")
struct EventDisplayNameTests {
    @Test("an autocapture row names what was clicked, submitted or changed")
    func autocapture() {
        let click = JSONValue.object(["$event_type": .string("click"), "$el_text": .string("  Start trial ")])
        #expect(EventAppearance.displayName(for: "$autocapture", properties: click) == "Clicked “Start trial”")
        let submit = JSONValue.object(["$event_type": .string("submit")])
        #expect(EventAppearance.displayName(for: "$autocapture", properties: submit) == "Submitted an element")
        #expect(EventAppearance.displayName(for: "$autocapture", properties: nil) == "Autocapture")
    }

    @Test("a long element text is shortened, and a custom name is never rewritten")
    func boundaries() {
        let long = JSONValue.object(["$el_text": .string(String(repeating: "a", count: 80))])
        let title = EventAppearance.displayName(for: "$autocapture", properties: long)
        #expect(title == "Clicked “" + String(repeating: "a", count: 59) + "…”")
        let props = JSONValue.object(["$el_text": .string("Nope")])
        #expect(EventAppearance.displayName(for: "checkout_started", properties: props) == "checkout_started")
    }
}
