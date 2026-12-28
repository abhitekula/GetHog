import Charts
import GetHogKit
import GetHogUI
import SwiftUI

/// The first screen: what needs you, the numbers you check, what changed,
/// and the sessions worth watching — in that order, because that is the
/// order a morning glance asks them.
///
/// "Needs you" loads first and is the only section that decides the verdict.
/// The sections under it load when they scroll into view, so their queries
/// are only spent on a person who looks that far.
struct TodayRoot: View {
    @Environment(AppModel.self) private var model
    @State private var feed = TodayFeedStore()
    @State private var revisit = RevisitGate()
    @State private var triage = ErrorTriageController()
    @State private var editsNumbers = false
    @State private var isLoadingNeeds = false

    var body: some View {
        content
            .navigationTitle("Today")
            .toolbar { ProjectSwitcher() }
            .projectSubtitle()
            .screenRefreshable { await refresh() }
            .task(id: model.projectID) {
                RequestTrace.record("ui today-task")
                model.reloadBriefingSnapshot()
                // Settled, not merely on screen: a hidden Today is rebuilt when
                // an iPhone Duo unfolds, and its load is cancelled once the saved
                // copies are up and before PostHog answers. Counting that as
                // showing data left the partial list and the placeholders below
                // it in place on every return inside the revisit window.
                guard revisit.shouldLoad(model.projectID, isShowingData: feed.needsSettled) else { return }
                await loadNeeds()
            }
            .sheet(isPresented: $editsNumbers) {
                if let projectID = model.projectID {
                    TodayNumbersPicker(
                        projectID: projectID,
                        initial: feed.preferences?.numbers ?? []
                    ) { chosen in
                        feed.choose(chosen)
                        Task { await loadNumbers() }
                    }
                }
            }
            .todayRatingRequest(feed: feed, isCovered: editsNumbers)
            .accessibilityIdentifier(AppTab.today.selectedRootAccessibilityIdentifier)
    }

    private var content: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.xl) {
                TodayStamp(store: feed, isLoading: isLoadingNeeds)
                TodayNeedsSection(store: feed, triage: triage)
                TodayNumbersSection(store: feed) { editsNumbers = true }
                    // The sections below "Needs you" wait for it to settle,
                    // even when they are on the first screen: its checks go
                    // first in the query budget and the network.
                    .task(id: LowerLoad(projectID: model.projectID, ready: feed.needsSettled)) {
                        guard feed.needsSettled, !feed.numbersLoaded else { return }
                        await loadNumbers()
                    }
                TodayChangesSection(store: feed)
                    .task(id: LowerLoad(projectID: model.projectID, ready: feed.needsSettled)) {
                        guard feed.needsSettled, !feed.changesLoaded, let client = model.client, let projectID = model.projectID else { return }
                        await feed.loadChanges(client: client, projectID: projectID)
                    }
                TodayWatchingSection(store: feed)
                    .frame(minHeight: 1)
                    .task(id: LowerLoad(projectID: model.projectID, ready: feed.needsSettled)) {
                        guard feed.needsSettled, !feed.watchingLoaded, let client = model.client, let projectID = model.projectID else { return }
                        await feed.loadWatching(client: client, projectID: projectID)
                    }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.l)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .pageSurface()
    }

    private struct LowerLoad: Hashable {
        let projectID: Int?
        let ready: Bool
    }

    private func loadNeeds() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        isLoadingNeeds = true
        defer { isLoadingNeeds = false }
        await feed.loadNeeds(client: client, projectID: projectID)
    }

    private func loadNumbers() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        await feed.loadNumbers(
            client: client,
            projectID: projectID,
            snapshot: model.briefingSnapshot,
            pinnedDashboardID: model.briefingPinnedDashboard?.id
        )
    }

    private func refresh() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        async let needs: Void = loadNeeds()
        async let numbers: Void = loadNumbers()
        async let changes: Void = feed.loadChanges(client: client, projectID: projectID)
        async let watching: Void = feed.loadWatching(client: client, projectID: projectID)
        _ = await (needs, numbers, changes, watching)
    }
}

/// One headline number: what it is, its value, how it moved, and its shape.
struct TodayMetricCard: View {
    let metric: SharedSnapshot.Metric

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Text(metric.title)
                    .font(.subheadline)
                    .foregroundStyle(Theme.Ink.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(WidgetNumber.compact(metric.value, unit: metric.unit))
                    .font(Theme.Typography.metricSmall)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                TodayChange(metric: metric)
                if metric.sparkline.count > 1 {
                    TodaySparkline(values: metric.sparkline)
                        .frame(height: 32)
                }
            }
        }
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenLabel)
        .accessibilityIdentifier("gethog.today.metric.\(metric.id)")
    }

    private var spokenLabel: String {
        var parts = [metric.title, WidgetNumber.full(metric.value, unit: metric.unit)]
        if let change = TodayChange.spoken(metric) { parts.append(change) }
        return parts.joinedAsSentences()
    }
}

/// The change since the previous reading, without judging it. Up is not good
/// and down is not bad until someone knows which metric this is.
struct TodayChange: View {
    let metric: SharedSnapshot.Metric

    var body: some View {
        if let label = WidgetNumber.changeLabel(for: metric) {
            Label {
                Text("\(label) vs previous")
            } icon: {
                Image(systemName: Self.symbol(metric.direction))
            }
            .font(.caption)
            .foregroundStyle(Theme.Ink.secondary)
            .labelStyle(.titleAndIcon)
        } else {
            Text("No earlier reading")
                .font(.caption)
                .foregroundStyle(Theme.Ink.secondary)
        }
    }

    static func symbol(_ direction: SharedSnapshot.Metric.Direction) -> String {
        switch direction {
        case .up: "arrow.up.right"
        case .down: "arrow.down.right"
        case .flat, .unknown: "arrow.right"
        }
    }

    static func spoken(_ metric: SharedSnapshot.Metric) -> String? {
        guard let label = WidgetNumber.changeLabel(for: metric) else { return nil }
        switch metric.direction {
        case .up: return "Up \(label) from the previous reading"
        case .down: return "Down \(label) from the previous reading"
        case .flat: return "Unchanged from the previous reading"
        case .unknown: return nil
        }
    }
}

/// The metric's recent shape, drawn as a line — or as points when there are
/// too few readings for a line to mean anything.
struct TodaySparkline: View {
    let values: [Double]

    var body: some View {
        Chart(Array(values.enumerated()), id: \.offset) { index, value in
            if values.count < 4 {
                PointMark(x: .value("Reading", index), y: .value("Value", value))
                    .foregroundStyle(SeriesPalette.color(at: 0))
            } else {
                LineMark(x: .value("Reading", index), y: .value("Value", value))
                    .foregroundStyle(SeriesPalette.color(at: 0))
                    .interpolationMethod(.monotone)
            }
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: .automatic(includesZero: false))
        .accessibilityHidden(true)
    }
}
