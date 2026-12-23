import Observation
import SwiftUI

/// Where a secondary screen keeps the detail it currently has open.
///
/// A secondary screen is hosted **twice**. Above the size-class boundary it is
/// a `Tab` of its own, because `sidebarSections` is declared only there; below
/// it, that `Tab` does not exist and the screen is a destination pushed on the
/// search tab's stack. Crossing the boundary swaps hosts, so SwiftUI builds
/// `TabRootView` — and every `@State` in the screen underneath it — from
/// scratch.
///
/// Moving between size classes rebuilds the secondary host. Without shared
/// state, the open detail disappears in both directions while primary tabs,
/// which retain one host, keep their selection. That localises the fault to the
/// double-hosting boundary rather than to split-view navigation itself.
///
/// This object is owned by `RootView`, which straddles the boundary, so the two
/// hosts can hand the open detail to each other. `AnyHashable` because every
/// screen in `AppTab.secondary` has a detail type of its own and this file must
/// not know any of them.
///
/// **One box, two presenters.** Every secondary screen keeps its open detail
/// here; what differs is who turns that value back into a visible screen.
///
/// * A screen that *pushes* presents it itself, with
///   `navigationDestination(item:)` bound to this box. The destination lives in
///   whichever stack currently hosts the screen, and it is rebuilt from the
///   value on the far side of a resize. Tearing down the stack does **not** write
///   `nil` through the item binding, so the value survives the host swap.
/// * A screen that shows a **sheet** cannot present it itself. A sheet is a
///   presented view controller, its dismissal is a real event, and the resize
///   dismisses it — writing `nil` back through whatever drove it and destroying
///   the record meant to survive. Those four screens only *write* here;
///   `RootView` does the presenting, from above the boundary, where nothing
///   tears the presentation down.
///
/// `level` exists for the one screen that nests: Groups pushes a group type and
/// then a group inside it, and both have to come back.
@MainActor
@Observable
final class OpenDetails {
    private struct Slot: Hashable {
        let tab: AppTab
        let level: Int
    }

    private var byTab: [Slot: AnyHashable] = [:]

    /// Dashboard range and inspector state crosses the same double-hosting
    /// boundary as the selected dashboard id. Keeping the sessions in this
    /// root-owned box lets both structural hosts resolve the same store after a
    /// resize instead of rebuilding Saved/no-inspector defaults.
    let dashboardStores = DashboardDetailStorePool()

    /// Where an open recording had got to, for the same reason: the width
    /// change that rebuilds the screen rebuilds its player too.
    let replayPositions = ReplayPositionBook()

    subscript(tab: AppTab) -> AnyHashable? {
        get { byTab[Slot(tab: tab, level: 0)] }
        set { write(newValue, to: Slot(tab: tab, level: 0)) }
    }

    /// The level a screen keeps an open sheet at, so a fold that rebuilds the
    /// screen presents it again; the sheet's dismissal on the way out is a
    /// clear like any other and the same guard ignores it.
    static let sheetLevel = -1

    /// A deeper push on the same screen. Level 0 is the screen's own detail and
    /// is what the subscript above reaches.
    subscript(tab: AppTab, level level: Int) -> AnyHashable? {
        get { byTab[Slot(tab: tab, level: level)] }
        set { write(newValue, to: Slot(tab: tab, level: level)) }
    }

    /// The width the root last drew at, and when it last changed.
    @ObservationIgnored private var lastWidthIsCompact: Bool?
    @ObservationIgnored private var widthChangedAt: Date = .distantPast

    /// Called by the root as it draws, before anything under it updates.
    ///
    /// Crossing the size-class boundary tears down the regular split, and
    /// SwiftUI pops its list column on the way out, writing nil into the
    /// selection: measured on an iPhone Duo folding with a recording open,
    /// the stack went through `NavigationColumnState.pop`. That is not a
    /// person going back, and it closed what the new host was about to show.
    func noteWidth(isCompact: Bool) {
        if let last = lastWidthIsCompact, last != isCompact {
            widthChangedAt = Date()
        }
        lastWidthIsCompact = isCompact
    }

    /// Long enough for the teardown's writes and short of anyone reaching for
    /// Back after a fold.
    private static let resizeSettleInterval: TimeInterval = 0.6

    private func write(_ value: AnyHashable?, to slot: Slot) {
        if value == nil, byTab[slot] != nil,
           Date().timeIntervalSince(widthChangedAt) < Self.resizeSettleInterval {
            return
        }
        byTab[slot] = value
    }

    /// Ends the ownership of every project-bound selection and detail session.
    /// Called synchronously when the selected project becomes a different
    /// security scope, including the `project -> nil` leg of sign-out.
    func reset() {
        byTab.removeAll()
        dashboardStores.removeAll()
        replayPositions.removeAll()
    }
}

/// The playhead of each recording a rebuilt player should resume.
///
/// Written when a recording's page goes away and read once by the page that
/// replaces it, so it carries a recording across an iPhone Duo folding or an
/// iPad window resizing. Backing out records it too, so reopening the same
/// recording picks up where it was left; the entry is taken when read.
@MainActor
final class ReplayPositionBook {
    struct Position: Equatable {
        let seconds: TimeInterval
        let wasPlaying: Bool
    }

    private var byRecording: [String: Position] = [:]

    func record(_ position: Position, for recordingID: String) {
        byRecording[recordingID] = position
    }

    func take(for recordingID: String) -> Position? {
        byRecording.removeValue(forKey: recordingID)
    }

    func removeAll() {
        byRecording.removeAll()
    }
}

extension EnvironmentValues {
    /// Absent where no root keeps one, such as a recording's own window.
    @Entry var replayPositions: ReplayPositionBook? = nil
}
