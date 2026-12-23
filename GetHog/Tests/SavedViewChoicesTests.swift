import Foundation
import GetHogKit
import Testing

@testable import GetHog

@MainActor
@Suite("Saved view choices")
struct SavedViewChoicesTests {
    private func storage(_ name: String = #function) -> UserDefaults {
        let suite = "SavedViewChoicesTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private let project = ProjectPreferenceScope(projectID: 1_001, region: .usCloud)
    // The same id on another host is another project.
    private let otherProject = ProjectPreferenceScope(projectID: 1_001, region: .euCloud)

    @Test("a choice reopens in its own project and screen, and nowhere else")
    func scopedByProjectAndScreen() {
        let defaults = storage()
        SavedViewChoices(defaults: defaults).set(
            ErrorIssueOrder.lastSeen, default: .users,
            screen: "errors", choice: "order", scope: project
        )

        // A fresh instance stands in for the next launch.
        let relaunched = SavedViewChoices(defaults: defaults)
        #expect(relaunched.value(ErrorIssueOrder.self, screen: "errors", choice: "order", scope: project) == .lastSeen)
        #expect(relaunched.value(ErrorIssueOrder.self, screen: "errors", choice: "order", scope: otherProject) == nil)
        #expect(relaunched.value(ErrorIssueOrder.self, screen: "issues", choice: "order", scope: project) == nil)
    }

    @Test("choosing the default again stores nothing")
    func defaultRemovesTheKey() {
        let defaults = storage()
        let choices = SavedViewChoices(defaults: defaults)
        let key = SavedViewChoices.key(screen: "logs", choice: "problemsOnly", scope: project)

        choices.set(true, default: false, screen: "logs", choice: "problemsOnly", scope: project)
        #expect(defaults.data(forKey: key) != nil)
        choices.set(false, default: false, screen: "logs", choice: "problemsOnly", scope: project)
        #expect(defaults.data(forKey: key) == nil)
        #expect(SavedViewChoices(defaults: defaults)
            .value(Bool.self, screen: "logs", choice: "problemsOnly", scope: project) == nil)
    }

    @Test("a value this build cannot read falls back to the default and is dropped")
    func unreadableValueIsDropped() {
        let defaults = storage()
        let key = SavedViewChoices.key(screen: "web", choice: "window", scope: project)
        // An option a later build might add, or an earlier one removed.
        defaults.set(try! JSONEncoder().encode("-365d"), forKey: key)

        let choices = SavedViewChoices(defaults: defaults)
        #expect(choices.value(screen: "web", choice: "window", scope: project, default: AnalyticsWindow.week) == .week)
        #expect(defaults.data(forKey: key) == nil)
    }

    @Test("signing out clears every screen's choices, Sessions' included, and nothing else")
    func clearAllRemovesOnlyChoices() {
        let defaults = storage()
        let choices = SavedViewChoices(defaults: defaults)
        choices.set(TaxonomyScope.properties, default: .events, screen: "taxonomy", choice: "scope", scope: project)
        SessionsPreferences(defaults: defaults).set(.init(filterTestAccounts: true), for: project)
        defaults.set("kept", forKey: "unrelated.setting")

        choices.clearAll()

        #expect(choices.value(TaxonomyScope.self, screen: "taxonomy", choice: "scope", scope: project) == nil)
        #expect(SessionsPreferences(defaults: defaults).value(for: project) == .init())
        #expect(defaults.string(forKey: "unrelated.setting") == "kept")
    }
}

@MainActor
@Suite("Sessions filter across launches")
struct SessionsFilterPersistenceTests {
    private func storage(_ name: String = #function) -> UserDefaults {
        let suite = "SessionsFilterPersistenceTests.\(name)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private let project = ProjectPreferenceScope(projectID: 1_001, region: .usCloud)

    @Test("the sheet's choices reopen; typed searches do not")
    func sheetChoicesReopenWithoutSearchText() {
        let preferences = SessionsPreferences(defaults: storage())
        let store = SessionsStore(preferences: preferences)
        store.activate(scope: project)
        store.filter.signal = .rageClick
        store.filter.dateWindow = .last7Days
        store.filter.minimumDuration = 120
        store.filter.durationMetric = .active
        store.filter.personSearch = "someone"

        let relaunched = SessionsStore(preferences: preferences)
        relaunched.activate(scope: project)
        #expect(relaunched.filter.signal == .rageClick)
        #expect(relaunched.filter.dateWindow == .last7Days)
        #expect(relaunched.filter.minimumDuration == 120)
        #expect(relaunched.filter.durationMetric == .active)
        #expect(relaunched.filter.personSearch == nil)
    }

    @Test("a playlist's filter is shown but does not replace the saved one")
    func linkedFilterIsTemporary() {
        let preferences = SessionsPreferences(defaults: storage())
        let store = SessionsStore(preferences: preferences)
        store.activate(scope: project)
        store.filter.filterTestAccounts = true

        var playlist = SessionRecordingFilter()
        playlist.signal = .exception
        store.replaceFilter(playlist)
        #expect(store.filter.signal == .exception)

        let relaunched = SessionsStore(preferences: preferences)
        relaunched.activate(scope: project)
        #expect(relaunched.filter.filterTestAccounts)
        #expect(relaunched.filter.signal == nil)
    }

    @Test("clearing is a choice too, and is what reopens")
    func clearIsSaved() {
        let preferences = SessionsPreferences(defaults: storage())
        let store = SessionsStore(preferences: preferences)
        store.activate(scope: project)
        store.filter.filterTestAccounts = true
        store.filter.dateWindow = .last30Days
        store.clearFilters()

        let relaunched = SessionsStore(preferences: preferences)
        relaunched.activate(scope: project)
        #expect(!relaunched.filter.isNarrowed)
    }
}
