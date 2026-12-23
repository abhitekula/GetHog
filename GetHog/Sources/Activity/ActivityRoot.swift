import GetHogKit
import GetHogUI
import SwiftUI

let activityCopy = ResourceCopy(
    subject: "Activity",
    itemNoun: "changes",
    emptyHint: "Changes to flags, dashboards, insights, experiments and surveys appear here as people make them."
)

/// Who changed what in the project, newest first.
///
/// The question it answers is the one asked after something moved: "who
/// turned this flag up, and when?" So each row leads with the object, says who
/// did it, and shows the change itself when one line can show it honestly.
struct ActivityRoot: View {
    @Environment(AppModel.self) private var model
    @State private var entries: [ActivityLogEntry] = []
    @State private var state: ResourceAccessState = .loading
    @State private var loadedAt: Date?
    @State private var page = 1
    @State private var hasMore = false
    @State private var isLoadingMore = false
    @SavedViewChoice(screen: "activity", choice: "kind") private var kind: ActivityKind = .all
    @State private var search = ""

    var body: some View {
        content
            .navigationTitle("Activity")
            .toolbar {
                if !state.isBlocked {
                    ToolbarItem(placement: .primaryAction) { kindMenu }
                }
                ProjectSwitcher()
            }
            .projectSubtitle()
            .screenRefreshable { await load() }
            .searchable(text: $search, placement: .rootScreen, prompt: "Who changed it, or what changed")
            .task(id: TaskKey(projectID: model.projectID, kind: kind)) { await load() }
    }

    private struct TaskKey: Hashable {
        let projectID: Int?
        let kind: ActivityKind
    }

    @ViewBuilder
    private var content: some View {
        if state.isBlocked {
            ResourceLockedView(state: state, copy: activityCopy) {
                Task { await load() }
            }
        } else if case .failed(let message) = state, entries.isEmpty {
            EmptyStateView(
                title: "Couldn't load activity",
                systemImage: "exclamationmark.triangle",
                message: message,
                actionTitle: "Try again",
                action: { Task { await load() } }
            )
        } else if visible.isEmpty, state == .empty || (!search.isEmpty && state == .loaded) {
            EmptyStateView(
                title: search.isEmpty ? "No changes" : "No matching changes",
                systemImage: "clock.arrow.circlepath",
                message: search.isEmpty
                    ? (kind == .all ? activityCopy.emptyHint : "No one has changed \(kind.plural) yet.")
                    : "No change by or to “\(search)” on this page."
            )
        } else if visible.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            list
        }
    }

    private var list: some View {
        List {
            ForEach(ActivityDay.group(visible)) { day in
                Section {
                    ForEach(day.entries) { entry in
                        ActivityLink(entry: entry) {
                            ActivityRowView(entry: entry)
                        }
                        .listRowBackground(
                            Theme.cardBackground
                                .clipShape(.rect(cornerRadius: Theme.Radius.medium, style: .continuous))
                                .padding(.vertical, PlatformPresentationMetrics.listCardVerticalInset)
                        )
                        .listRowSeparator(.hidden)
                        .scrollMemoryRow(entry.id, in: scrollKey)
                    }
                } header: {
                    SectionLabel(text: day.title, systemImage: "calendar")
                }
            }
            if hasMore && search.isEmpty {
                Button {
                    Task { await loadMore() }
                } label: {
                    HStack {
                        Text("Show older changes")
                        if isLoadingMore { Spacer(); ProgressView() }
                    }
                }
                .disabled(isLoadingMore)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            if let loadedAt {
                FreshnessLabel(date: loadedAt)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .scrollMemory(scrollKey, ids: visible.map(\.id))
        .listRowSpacing(Theme.Space.xs)
        .pinnedSearchSurface()
    }

    private var scrollKey: String { "activity.\(model.projectID ?? 0).\(kind.rawValue)" }

    private var kindMenu: some View {
        Menu {
            Picker("Show", selection: $kind) {
                ForEach(ActivityKind.allCases) { kind in
                    Label(kind.title, systemImage: kind.systemImage).tag(kind)
                }
            }
        } label: {
            Label(kind == .all ? "Filter" : kind.title, systemImage: kind == .all
                ? "line.3.horizontal.decrease.circle"
                : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("Show changes to")
        .accessibilityValue(kind.title)
    }

    private var visible: [ActivityLogEntry] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return entries }
        return entries.filter {
            $0.displayActor.localizedCaseInsensitiveContains(needle)
                || ($0.itemName?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    private func endpoint(projectID: Int, page: Int) -> Endpoint {
        var endpoint = PostHogAPI.activityLog(projectID: projectID, scopes: kind.scopes, pageSize: 50)
        if page > 1 { endpoint.query.append(URLQueryItem(name: "page", value: String(page))) }
        return endpoint
    }

    private func load() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        let first = endpoint(projectID: projectID, page: 1)
        if let saved: (value: Page<ActivityLogEntry>, savedAt: Date) = await client.savedCopy(first) {
            entries = saved.value.results
            loadedAt = saved.savedAt
            hasMore = saved.value.next != nil
            state = .resolved(rowCount: entries.count)
        } else if entries.isEmpty {
            state = .loading
        }
        do {
            let result: Page<ActivityLogEntry> = try await client.send(first)
            // Today stops asking after a refusal; a screen that just got an
            // answer tells it to ask again.
            ActivityAccessMemory.record(refusedAt: nil, projectID: projectID)
            guard projectID == model.projectID else { return }
            entries = result.results
            page = 1
            hasMore = result.next != nil
            loadedAt = Date()
            state = .resolved(rowCount: entries.count)
        } catch is CancellationError {
        } catch {
            state = ResourceAccessState(failure: error, resource: "activity log", defaultScope: APIKeyScopeGuidance.activityLogRead.scope)
        }
    }

    private func loadMore() async {
        guard let client = model.client, let projectID = model.projectID, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let result: Page<ActivityLogEntry> = try await client.send(endpoint(projectID: projectID, page: page + 1))
            guard projectID == model.projectID else { return }
            let known = Set(entries.map(\.id))
            entries += result.results.filter { !known.contains($0.id) }
            page += 1
            hasMore = result.next != nil
        } catch {
            hasMore = false
        }
    }
}

/// The object kinds worth filtering by: the ones people change on purpose.
enum ActivityKind: String, Codable, CaseIterable, Identifiable, Hashable {
    case all, flags, dashboards, insights, experiments, surveys

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "Everything"
        case .flags: "Flags"
        case .dashboards: "Dashboards"
        case .insights: "Insights"
        case .experiments: "Experiments"
        case .surveys: "Surveys"
        }
    }

    var plural: String { title.lowercased() }

    var systemImage: String {
        switch self {
        case .all: "square.stack.3d.up"
        case .flags: "flag"
        case .dashboards: "square.grid.2x2"
        case .insights: "chart.xyaxis.line"
        case .experiments: "flask"
        case .surveys: "list.clipboard"
        }
    }

    var scopes: [String] {
        switch self {
        case .all: []
        case .flags: ["FeatureFlag"]
        case .dashboards: ["Dashboard"]
        case .insights: ["Insight"]
        case .experiments: ["Experiment"]
        case .surveys: ["Survey"]
        }
    }
}

/// Opens the object a change was made to, where the app has a screen for it.
///
/// With `fallsBackToScreen`, a change with no screen of its own opens its
/// kind's list (Experiments, Surveys) or the Activity log, so a row that looks
/// tappable always is.
struct ActivityLink<Label: View>: View {
    let entry: ActivityLogEntry
    var fallsBackToScreen = false
    @ViewBuilder var label: Label

    var body: some View {
        switch entry.scope {
        case "FeatureFlag" where entry.activity != "deleted":
            NavigationLink {
                FlagSearchDestination(flagID: entry.itemID.flatMap(Int.init), key: entry.itemName)
            } label: { label }
        case "Dashboard" where entry.activity != "deleted":
            if let id = entry.itemID.flatMap(Int.init) {
                NavigationLink {
                    DashboardDetailView(dashboardID: id, title: entry.itemName)
                } label: { label }
            } else {
                fallback
            }
        case "Insight" where entry.activity != "deleted":
            if let identifier = entry.shortID ?? entry.itemID {
                NavigationLink {
                    SavedInsightDetailView(identifier: identifier)
                } label: { label }
            } else {
                fallback
            }
        default:
            fallback
        }
    }

    @ViewBuilder
    private var fallback: some View {
        if fallsBackToScreen {
            NavigationLink {
                TabRootView(tab: Self.screen(for: entry.scope))
            } label: { label }
        } else {
            label
        }
    }

    static func screen(for scope: String) -> AppTab {
        switch scope {
        case "Experiment": .experiments
        case "Survey": .surveys
        case "FeatureFlag": .flags
        case "Dashboard": .dashboards
        case "Insight": .insights
        default: .activity
        }
    }
}
