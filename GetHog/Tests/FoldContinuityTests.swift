import Foundation
import GetHogKit
import Testing

@testable import GetHog

/// What has to survive a window crossing the size-class boundary, as an
/// iPhone Duo does every time it folds or unfolds.
@Suite("Fold continuity")
@MainActor
struct FoldContinuityTests {

    @Test("a width change ignores the teardown's nil but keeps a later Back")
    func teardownNilIsIgnoredOnlyRightAfterAWidthChange() async throws {
        let details = OpenDetails()
        details.noteWidth(isCompact: false)
        details[.sessions] = AnyHashable("recording-a")

        // The split host's list column pops on its way out.
        details.noteWidth(isCompact: true)
        details[.sessions] = nil
        #expect(details[.sessions] == AnyHashable("recording-a"))

        // A new selection is never refused, settling or not.
        details[.sessions] = AnyHashable("recording-b")
        #expect(details[.sessions] == AnyHashable("recording-b"))

        try await Task.sleep(for: .milliseconds(700))
        details[.sessions] = nil
        #expect(details[.sessions] == nil)
    }

    @Test("drawing again at the same width does not hold back a clear")
    func sameWidthDoesNotArmTheGuard() {
        let details = OpenDetails()
        details.noteWidth(isCompact: true)
        details[.dashboards] = AnyHashable(1_001)
        details.noteWidth(isCompact: true)
        details[.dashboards] = nil
        #expect(details[.dashboards] == nil)
    }

    @Test("applying a project's saved filter is not a filter edit")
    func savedFilterIsNotAnEdit() {
        let suite = "FoldContinuityTests.savedFilter"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let scope = ProjectPreferenceScope(projectID: 1_001, region: .usCloud)
        SessionsPreferences(defaults: defaults).set(
            .init(filterTestAccounts: true, playableOnly: true, order: .consoleErrorCount),
            for: scope
        )

        // A rebuilt screen's fresh store, applying what was saved.
        let store = SessionsStore(preferences: SessionsPreferences(defaults: defaults))
        let before = store.requestSignature
        store.activate(scope: scope)
        #expect(store.requestSignature != before)
        #expect(store.filterEditCount == 0)

        store.filter.signal = .rageClick
        #expect(store.filterEditCount == 1)
    }

    @Test("a recorded playhead is handed over once")
    func replayPositionIsTakenOnce() {
        let book = ReplayPositionBook()
        book.record(.init(seconds: 46, wasPlaying: true), for: "recording-a")
        book.record(.init(seconds: 63, wasPlaying: true), for: "recording-a")

        #expect(book.take(for: "recording-a") == .init(seconds: 63, wasPlaying: true))
        #expect(book.take(for: "recording-a") == nil)
        #expect(book.take(for: "recording-b") == nil)
    }

    @Test("a project change forgets every playhead")
    func resetClearsPlayheads() {
        let details = OpenDetails()
        details.replayPositions.record(.init(seconds: 12, wasPlaying: false), for: "recording-a")
        details.reset()
        #expect(details.replayPositions.take(for: "recording-a") == nil)
    }
}
