import Foundation
import Testing

@testable import GetHog

/// The tab bar's memory: which set holds the fourth tab, and which screen each
/// area last showed.
///
/// Every test drives a `UserDefaults` suite of its own rather than
/// `.standard`, so no test changes the bar of whatever runs next.
@MainActor
@Suite("Nav preferences")
struct NavPreferencesTests {

    private func store(_ name: String = #function) -> UserDefaults {
        let suite = "NavPreferencesTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @Test("a new sign-in opens on Today, Metrics, Users, Issues and Search, not yet settled")
    func freshBar() {
        let prefs = NavPreferences(defaults: store())
        #expect(prefs.barAreas == [.today, .metrics, .users, .issues, .search])
        #expect(!prefs.fourthIsSettled)
    }

    @Test("the project decides the fourth tab once; after that only the person does")
    func fourthIsChosenOnce() {
        let defaults = store()
        let prefs = NavPreferences(defaults: defaults)
        prefs.settleFourth(projectHasReleases: true)
        #expect(prefs.fourth == .releases)
        prefs.settleFourth(projectHasReleases: false)
        #expect(prefs.fourth == .releases)
        prefs.choose(fourth: .issues)
        #expect(NavPreferences(defaults: defaults).fourth == .issues)
        #expect(NavPreferences(defaults: defaults).fourthIsSettled)
    }

    @Test("sign-out forgets the fourth tab and every remembered screen")
    func resetForgets() {
        let defaults = store()
        let prefs = NavPreferences(defaults: defaults)
        prefs.choose(fourth: .releases)
        prefs.show(.insights, in: .metrics)
        prefs.reset()
        let next = NavPreferences(defaults: defaults)
        #expect(!next.fourthIsSettled)
        #expect(next.screen(in: .metrics) == .dashboards)
    }

    @Test("an area remembers its last screen and refuses one from another area")
    func remembersScreens() {
        let defaults = store()
        let prefs = NavPreferences(defaults: defaults)
        prefs.show(.events, in: .users)
        prefs.show(.flags, in: .users)
        #expect(NavPreferences(defaults: defaults).screen(in: .users) == .events)
    }

    @Test("the old four-slot bar carries over: its set picks the fourth tab, its screens open their areas")
    func migratesLegacyBar() {
        let defaults = store()
        defaults.set(["today", "events", "errorTracking", "insights"], forKey: "tabBarTabs")
        let prefs = NavPreferences(defaults: defaults)
        #expect(prefs.fourth == .issues)
        #expect(prefs.fourthIsSettled)
        #expect(prefs.screen(in: .users) == .events)
        #expect(prefs.screen(in: .metrics) == .insights)
        #expect(defaults.stringArray(forKey: "tabBarTabs") == nil)
    }

    @Test("an old bar holding both sets leaves the choice to the project")
    func ambiguousLegacyBarDefers() {
        let defaults = store()
        defaults.set(["today", "dashboards", "flags", "errorTracking"], forKey: "tabBarTabs")
        #expect(!NavPreferences(defaults: defaults).fourthIsSettled)
    }

    @Test("every screen but Search and Settings lives in exactly one place")
    func everyScreenHasOneHome() {
        let placed = AppTab.productScreens
        #expect(Set(placed).count == placed.count)
        #expect(Set(placed).union([.search, .settings]) == Set(AppTab.allCases))
    }

    @Test("a screen in the other fourth set or in Data and tools is not in the bar")
    func barMembership() {
        let prefs = NavPreferences(defaults: store())
        #expect(prefs.isInBar(.insights))
        #expect(prefs.isInBar(.errorTracking))
        #expect(!prefs.isInBar(.flags))
        #expect(!prefs.isInBar(.warehouse))
        #expect(!prefs.isInBar(.settings))
    }
}
