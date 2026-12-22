import Foundation
import GetHogKit

/// Remembers when a screen last loaded on its own, so that coming back to it
/// a moment later shows what is already there instead of asking PostHog again.
///
/// A `TabView` re-runs a root's `.task` every time its tab is reselected. Each
/// return to Flags, Sessions or Dashboards was therefore a fresh request and,
/// on some screens, a spinner where the rows had just been. The gate turns the
/// automatic load into "load if this is new or not recent"; pull-to-refresh and
/// every explicit retry call the load directly and are never gated.
@MainActor
final class RevisitGate {
    /// How long a load counts as recent. Long enough to cover flicking
    /// between tabs; short enough that coming back after reading something
    /// else shows current data.
    static let defaultWindow: TimeInterval = 60

    private var key: AnyHashable?
    private var loadedAt: Date?
    private var writeGeneration = 0

    /// Whether the automatic load for `key` should run now. Records the run
    /// when it should, so the next call inside the window answers `false`.
    ///
    /// - Parameter isShowingData: `false` when the screen has nothing to show
    ///   or is showing a failure; the load then always runs.
    ///   Any successful write since the last load — a flag rolled out, an
    ///   issue resolved — also makes it run, so a change is never answered
    ///   with the list from before it.
    func shouldLoad(
        _ key: AnyHashable,
        isShowingData: Bool,
        window: TimeInterval = RevisitGate.defaultWindow,
        now: Date = Date(),
        writeGeneration: Int = PostHogClient.writeGeneration
    ) -> Bool {
        if isShowingData, key == self.key, let loadedAt,
           writeGeneration == self.writeGeneration,
           now.timeIntervalSince(loadedAt) < window {
            return false
        }
        self.key = key
        loadedAt = now
        self.writeGeneration = writeGeneration
        return true
    }
}
