import GetHogKit
import GetHogUI
import SwiftUI

// MARK: - Stamp

/// When Today checked, the verdict, and any check that did not answer.
struct TodayStamp: View {
    let store: TodayFeedStore
    var isLoading: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Group {
                if let checkedAt = store.checkedAt {
                    Text(Self.line(checkedAt: checkedAt, verdict: store.verdict))
                } else if isLoading {
                    Label("Checking…", systemImage: "clock")
                }
            }
            .font(.subheadline)
            .foregroundStyle(Theme.Ink.secondary)

            if !store.unanswered.isEmpty {
                Label(Self.unansweredLine(store.unanswered), systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("gethog.today.stamp")
    }

    static func line(checkedAt: Date, verdict: String?) -> String {
        let time = checkedAt.formatted(date: .omitted, time: .shortened)
        guard let verdict else { return "Checked \(time)" }
        return "Checked \(time) · \(verdict)"
    }

    /// "Couldn't check Signals (no access) or Inbox." Named, so a quiet list
    /// is never mistaken for a clean one.
    static func unansweredLine(_ items: [(check: TodayCheck, state: TodayCheck.State)]) -> String {
        let names = items.map { item in
            item.state == .locked ? "\(item.check.title) (no access)" : item.check.title
        }
        return "Couldn't check \(ListFormatter.localizedString(byJoining: names).replacingOccurrences(of: " and ", with: " or "))"
    }
}

// MARK: - Needs you

struct TodayNeedsSection: View {
    let store: TodayFeedStore
    let triage: ErrorTriageController

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel(text: "Needs you", systemImage: "exclamationmark.circle")
            if store.needs.isEmpty {
                if store.checkedAt != nil, store.unanswered.isEmpty {
                    TodayRowCard {
                        TodayRow(glyph: "checkmark.circle", tint: Theme.accent, title: "Nothing needs you", detail: "Alerts, errors, health, ingestion, signals and Inbox are quiet", showsChevron: false)
                    }
                }
            } else {
                TodayRowCard {
                    ForEach(store.needs) { need in
                        link(for: need)
                            .contextMenu {
                                Button("Snooze Until Tomorrow", systemImage: "moon.zzz") {
                                    withAnimation { store.snooze(need) }
                                }
                            }
                        if need.id != store.needs.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
            }
            if store.snoozedCount > 0 {
                Button {
                    withAnimation { store.unsnoozeAll() }
                } label: {
                    Text("\(store.snoozedCount) snoozed on this iPhone until tomorrow · Show")
                        .font(.footnote)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Ink.secondary)
            }
        }
        .accessibilityIdentifier("gethog.today.needs")
    }

    @ViewBuilder
    private func link(for need: TodayNeed) -> some View {
        NavigationLink {
            switch need.destination {
            case .error(let issue): ErrorIssueDetailView(issue: issue, triage: triage)
            case .alert: TabRootView(tab: .alerts)
            case .screen(let tab): TabRootView(tab: tab)
            }
        } label: {
            TodayRow(
                glyph: need.kind.glyph,
                tint: need.kind.isUrgent ? Theme.Status.criticalInk : Theme.Ink.secondary,
                title: need.title,
                detail: need.detail
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Your numbers

struct TodayNumbersSection: View {
    let store: TodayFeedStore
    let onEdit: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 160), spacing: Theme.Space.m, alignment: .top)]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(alignment: .firstTextBaseline) {
                SectionLabel(text: "Your numbers", productMark: .dashboard)
                Spacer()
                Button(store.numbersSource == .chosen ? "Edit" : "Choose", action: onEdit)
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("gethog.today.numbers.edit")
            }
            if store.numbers.isEmpty {
                if store.isLoadingNumbers || !store.numbersLoaded {
                    LazyVGrid(columns: columns, spacing: Theme.Space.m) {
                        ForEach(0..<2, id: \.self) { _ in
                            Card { Color.clear.frame(height: 96) }.redacted(reason: .placeholder)
                        }
                    }
                } else {
                    Button(action: onEdit) {
                        TodayRowCard {
                            TodayRow(glyph: "plus.circle", tint: Theme.accent, title: "Pick the numbers you check", detail: "Any saved insight, up to four, in your order")
                        }
                    }
                    .buttonStyle(.plain)
                }
            } else {
                LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(store.numbers) { metric in
                        destination(for: metric)
                    }
                }
                if store.numbersSource == .suggested {
                    Text(store.suggestionNote)
                        .font(.footnote)
                        .foregroundStyle(Theme.Ink.secondary)
                }
            }
        }
        .accessibilityIdentifier("gethog.today.numbers")
    }

    @ViewBuilder
    private func destination(for metric: SharedSnapshot.Metric) -> some View {
        NavigationLink {
            if let dashboardID = metric.dashboardID {
                DashboardDetailView(dashboardID: dashboardID)
            } else if metric.id.hasPrefix("web.") {
                TabRootView(tab: .webAnalytics)
            } else {
                SavedInsightDetailView(identifier: metric.id)
            }
        } label: {
            TodayMetricCard(metric: metric)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - What changed

struct TodayChangesSection: View {
    let store: TodayFeedStore

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            SectionLabel(text: store.since == nil ? "This week" : "Since your last visit", systemImage: "clock.arrow.circlepath")
            if !store.changesLoaded {
                TodayRowCard {
                    TodayRow(glyph: "clock", tint: Theme.Ink.secondary, title: "Checking recent changes, experiments and surveys", detail: " ", showsChevron: false)
                        .redacted(reason: .placeholder)
                }
            } else if rows.isEmpty {
                Text("No new changes or annotations, and no experiments or surveys running.")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
            } else {
                TodayRowCard {
                    ForEach(rows) { row in
                        Group {
                            if let entry = row.activity {
                                ActivityLink(entry: entry, fallsBackToScreen: true) {
                                    TodayRow(glyph: row.glyph, tint: Theme.Ink.secondary, title: row.title, detail: row.detail)
                                }
                            } else {
                                NavigationLink {
                                    TabRootView(tab: row.tab)
                                } label: {
                                    TodayRow(glyph: row.glyph, tint: Theme.Ink.secondary, title: row.title, detail: row.detail)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        if row.id != rows.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("gethog.today.changes")
    }

    private struct Row: Identifiable {
        let id: String
        let glyph: String
        let title: String
        let detail: String
        let tab: AppTab
        var activity: ActivityLogEntry? = nil
    }

    private var rows: [Row] {
        var rows: [Row] = []
        rows += store.recentActivity.map { entry in
            var detail = "\(entry.displayActor) \(entry.verb) this \(entry.scopeNoun)"
            if let when = entry.createdAt {
                detail += " · \(when.formatted(.relative(presentation: .named)))"
            }
            return Row(
                id: "activity.\(entry.id)",
                glyph: ActivityRowView.glyph(for: entry.scope),
                title: entry.itemName?.isEmpty == false ? entry.itemName! : "Untitled \(entry.scopeNoun)",
                detail: detail,
                tab: .activity,
                activity: entry
            )
        }
        rows += store.annotations.prefix(3).map { note in
            Row(
                id: "annotation.\(note.id)",
                glyph: "note.text",
                title: note.content?.isEmpty == false ? note.content! : "Annotation",
                detail: ["Annotation", note.dateMarker?.formatted(date: .abbreviated, time: .omitted)]
                    .compactMap { $0 }.joined(separator: " · "),
                tab: .annotations
            )
        }
        rows += store.runningExperiments.prefix(3).map { experiment in
            var detail = "Experiment running"
            if let start = experiment.startDate {
                detail += " since \(start.formatted(date: .abbreviated, time: .omitted))"
            }
            return Row(id: "experiment.\(experiment.id)", glyph: "flask", title: experiment.name, detail: detail, tab: .experiments)
        }
        rows += store.runningSurveys.prefix(3).map { survey in
            let count = store.surveyResponses[survey.id] ?? 0
            let detail = count > 0
                ? "\(count.counted("new response"))"
                : "Survey running · no new responses"
            return Row(id: "survey.\(survey.id)", glyph: "bubble.left.and.text.bubble.right", title: survey.name, detail: detail, tab: .surveys)
        }
        return rows
    }
}

// MARK: - Worth watching

struct TodayWatchingSection: View {
    let store: TodayFeedStore

    var body: some View {
        // Always a container, even when empty: the section's loading task
        // hangs off it, and an empty `if` would leave nothing to attach to.
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            if !store.watching.isEmpty {
                SectionLabel(text: "Worth watching", systemImage: "play.rectangle")
                TodayRowCard {
                    ForEach(store.watching) { recording in
                        NavigationLink {
                            SessionDetailView(recording: recording)
                        } label: {
                            TodayRow(
                                glyph: "play.circle",
                                tint: Theme.accent,
                                title: recording.personDisplayName,
                                detail: Self.detail(recording),
                                titleLines: 1
                            )
                        }
                        .buttonStyle(.plain)
                        if recording.id != store.watching.last?.id {
                            Divider().padding(.leading, 52)
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("gethog.today.watching")
    }

    static func detail(_ recording: SessionRecording) -> String {
        var parts = [recording.consoleErrorCount.counted("console error")]
        if let path = recording.startURL.flatMap({ URL(string: $0)?.path }), !path.isEmpty { parts.append(path) }
        if let start = recording.startTime { parts.append(start.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Rows

/// Rows grouped on one rounded surface, the way Settings groups them.
struct TodayRowCard<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.vertical, Theme.Space.xs)
            .background(Theme.cardBackground, in: .rect(cornerRadius: Theme.Radius.medium, style: .continuous))
    }
}

struct TodayRow: View {
    let glyph: String
    let tint: Color
    let title: String
    let detail: String
    var showsChevron = true
    var titleLines = 2

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: glyph)
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(titleLines)
                    .truncationMode(titleLines == 1 ? .middle : .tail)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.Ink.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.Ink.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s)
        .frame(minHeight: PlatformPresentationMetrics.minimumInteractiveLength)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
