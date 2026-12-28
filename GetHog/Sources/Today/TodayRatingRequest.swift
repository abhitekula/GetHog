import GetHogKit
import SwiftUI
#if os(iOS) || os(macOS)
import StoreKit

/// Asks for an App Store rating while Today sits open on data that just
/// loaded without a failure. `RatingPrompt` decides whether it is time.
///
/// The wait is what keeps it out of the way: opening a row, a sheet, another
/// tab or another app within it cancels the request, and the next good visit
/// gets another chance.
private struct TodayRatingRequest: ViewModifier {
    private static let quietTime: Duration = .seconds(6)

    let feed: TodayFeedStore
    /// Something is presented over Today.
    let isCovered: Bool

    @Environment(AppModel.self) private var model
    @Environment(\.requestReview) private var requestReview
    @Environment(\.scenePhase) private var scenePhase
    /// The load last counted, so coming back to the same data is not a visit.
    @State private var countedLoad: Date?

    /// When the data on screen was loaded; nil while it is still loading or
    /// someone is busy elsewhere.
    private var settledLoad: Date? {
        guard feed.needsSettled, !isCovered, scenePhase == .active else { return nil }
        return feed.checkedAt
    }

    private var visit: RatingPrompt.Visit {
        let states = feed.checks.values
        return RatingPrompt.Visit(
            isDemo: model.isDemo,
            showsData: states.contains(.answered),
            hasFailure: states.contains(.failed)
                || !model.connectivity.isOnline
                // PostHog went quiet earlier in this session.
                || model.reconnectEpoch > 0
        )
    }

    func body(content: Content) -> some View {
        content.task(id: settledLoad) {
            guard let load = settledLoad, load != countedLoad,
                  let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            else { return }
            countedLoad = load

            var prompt = RatingPrompt.load()
            let isDue = prompt.record(visit, version: version)
            prompt.save()
            guard isDue else { return }

            try? await Task.sleep(for: Self.quietTime)
            guard !Task.isCancelled, visit.isGood else { return }
            prompt.markAsked(version: version)
            prompt.save()
            requestReview()
        }
    }
}
#endif

extension View {
    /// Asks for a rating at a quiet moment on Today, on iPhone, iPad and Mac.
    @ViewBuilder
    func todayRatingRequest(feed: TodayFeedStore, isCovered: Bool) -> some View {
        #if os(iOS) || os(macOS)
        modifier(TodayRatingRequest(feed: feed, isCovered: isCovered))
        #else
        self
        #endif
    }
}
