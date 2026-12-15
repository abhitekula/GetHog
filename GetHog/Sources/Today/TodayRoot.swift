import Charts
import GetHogKit
import GetHogUI
import SwiftUI

/// The first screen: the numbers this project agreed matter, and whether they
/// moved.
///
/// Built on the widget snapshot rather than its own fetch. The snapshot is
/// already published on every foreground from the pinned dashboard, so Today
/// opens instantly, works with no connection, spends nothing from the query
/// budget, and can never disagree with the home-screen widget showing the same
/// metric.
struct TodayRoot: View {
    @Environment(AppModel.self) private var model

    private var snapshot: SharedSnapshot? { model.briefingSnapshot }

    var body: some View {
        content
            .navigationTitle("Today")
            .toolbar { ProjectSwitcher() }
            .projectSubtitle()
            .screenRefreshable { await refresh() }
            .task(id: model.projectID) { model.reloadBriefingSnapshot() }
            .accessibilityIdentifier(AppTab.today.selectedRootAccessibilityIdentifier)
    }

    @ViewBuilder
    private var content: some View {
        PageScaffold(spacing: Theme.Space.xl) {
            if let snapshot {
                TodayStamp(snapshot: snapshot)
                if snapshot.metrics.isEmpty {
                    noMetrics
                } else {
                    TodayMetricsSection(snapshot: snapshot)
                }
            } else {
                noMetrics
            }
        }
        .background(Theme.pageBackground)
    }

    private var noMetrics: some View {
        EmptyStateView(
            title: "Nothing pinned yet",
            systemImage: "pin",
            message: "Pin a dashboard in PostHog and its headline numbers appear here, with how they moved."
        )
    }

    private func refresh() async {
        await model.publishWidgetSnapshot()
    }
}

/// When the briefing's numbers were read.
struct TodayStamp: View {
    let snapshot: SharedSnapshot

    var body: some View {
        Text("Checked \(snapshot.capturedAt, format: .dateTime.hour().minute())")
            .font(.subheadline)
            .foregroundStyle(Theme.Ink.secondary)
            .accessibilityIdentifier("gethog.today.stamp")
    }
}

/// The pinned dashboard's headline numbers, each with its trend.
struct TodayMetricsSection: View {
    let snapshot: SharedSnapshot

    private let columns = [
        GridItem(.adaptive(minimum: 160), spacing: Theme.Space.m, alignment: .top),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel(
                text: snapshot.metricSource == .pinnedDashboard ? "Pinned" : "Key numbers",
                productMark: .dashboard
            )
            LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.m) {
                ForEach(snapshot.metrics.prefix(6)) { metric in
                    destination(for: metric)
                }
            }
        }
    }

    @ViewBuilder
    private func destination(for metric: SharedSnapshot.Metric) -> some View {
        if let dashboardID = metric.dashboardID {
            NavigationLink {
                DashboardDetailView(dashboardID: dashboardID)
            } label: {
                TodayMetricCard(metric: metric)
            }
            .buttonStyle(.plain)
        } else {
            TodayMetricCard(metric: metric)
        }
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
