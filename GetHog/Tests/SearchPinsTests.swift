import Foundation
import GetHogKit
import Testing

@testable import GetHog

/// Search's pins and synonyms: what a person finds, and what they keep.
@MainActor
@Suite("Search pins and synonyms")
struct SearchPinsTests {

    private func store(_ name: String = #function) -> UserDefaults {
        let suite = "SearchPinsTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("pins are kept per project and come back in the order pinned")
    func pinsArePerProject() {
        let defaults = store()
        let pins = SearchPins(defaults: defaults)
        pins.load(projectID: 1)
        pins.toggle(.screen(.sessions))
        pins.toggle(SearchPin(push: .dashboard(id: 7, name: "Example board"))!)

        let reloaded = SearchPins(defaults: defaults)
        reloaded.load(projectID: 1)
        #expect(reloaded.pins.map(\.id) == ["screen:sessions", "dashboard:7"])

        reloaded.load(projectID: 2)
        #expect(reloaded.pins.isEmpty)
    }

    @Test("pinning twice keeps one pin, and unpinning removes it")
    func pinIsIdempotent() {
        let pins = SearchPins(defaults: store())
        pins.load(projectID: 1)
        let flag = SearchPin(push: .featureFlag(id: 3, name: "example-flag"))!
        pins.pin(flag)
        pins.pin(flag)
        #expect(pins.pins.count == 1)
        pins.toggle(flag)
        #expect(!pins.isPinned(flag))
    }

    @Test("a pin opens the object it was made from")
    func pinRoundTrips() {
        let insight = ProjectSearchPush.insight(shortID: "abc123", name: "Example insight")
        #expect(SearchPin(push: insight)?.push == insight)
        #expect(SearchPin(push: .cohort(id: 1, name: "Example cohort")) == nil)
    }

    @Test("Search finds a screen by the word people use for it",
          arguments: [("replay", AppTab.sessions), ("heatmap", .clickmap), ("exports", .renders),
                      ("A/B", .experiments), ("alerts", .alerts), ("AI", .max)])
    func synonymFindsScreen(term: String, tab: AppTab) {
        #expect(ScreenIndexSections.matching(ScreenIndexSections.indexedScreens, query: term).contains(tab))
    }
}
