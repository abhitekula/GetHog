import GetHogKit
import GetHogUI
import SwiftUI

/// Every insight alert in the project, firing ones first.
///
/// One screen for the list that Today's alert rows and Automation's Alerts
/// entry both open. A row opens the insight it watches, where the alert is set,
/// snoozed or paused.
struct AlertsRoot: View {
    @Environment(AppModel.self) private var model
    @State private var alerts: [InsightAlert] = []
    @State private var error: String?
    @State private var isLoading = false
    @State private var loadedAt: Date?
    @State private var search = ""

    var body: some View {
        content
            .navigationTitle("Alerts")
            .toolbar { ProjectSwitcher() }
            .projectSubtitle()
            .screenRefreshable { await load() }
            .searchable(text: $search, placement: .rootScreen, prompt: "Search alerts")
            .task(id: model.projectID) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let error, alerts.isEmpty {
            EmptyStateView(
                title: "Couldn't load alerts",
                systemImage: "exclamationmark.triangle",
                message: error,
                actionTitle: "Try again",
                action: { Task { await load() } }
            )
        } else if filtered.isEmpty && !isLoading && loadedAt != nil {
            EmptyStateView(
                title: search.isEmpty ? "No alerts" : "No matching alerts",
                systemImage: "bell",
                message: search.isEmpty
                    ? "An alert watches one insight's value and e-mails people when it crosses a threshold. Set one on an insight in PostHog."
                    : "No alert or insight name matches “\(search)”."
            )
        } else if filtered.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(filtered) { alert in
                    row(alert)
                        .listRowBackground(
                            Theme.cardBackground
                                .clipShape(.rect(cornerRadius: Theme.Radius.medium, style: .continuous))
                                .padding(.vertical, PlatformPresentationMetrics.listCardVerticalInset)
                        )
                        .listRowSeparator(.hidden)
                }
                if let loadedAt {
                    FreshnessLabel(date: loadedAt)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
            .listRowSpacing(Theme.Space.xs)
            .pinnedSearchSurface()
        }
    }

    @ViewBuilder
    private func row(_ alert: InsightAlert) -> some View {
        if let identifier = alert.insightShortID ?? alert.insightID.map(String.init) {
            NavigationLink {
                SavedInsightDetailView(identifier: identifier)
            } label: {
                InsightAlertRowView(alert: alert)
            }
        } else {
            InsightAlertRowView(alert: alert)
        }
    }

    private var filtered: [InsightAlert] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return alerts }
        return alerts.filter {
            $0.displayTitle.localizedCaseInsensitiveContains(needle)
                || ($0.insightName?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    /// Firing first, then by name: the one that is firing is why you came.
    static func ordered(_ alerts: [InsightAlert]) -> [InsightAlert] {
        alerts.sorted {
            ($0.state == .firing ? 0 : 1, $0.displayTitle) < ($1.state == .firing ? 0 : 1, $1.displayTitle)
        }
    }

    private func load() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        let endpoint = PostHogAPI.alerts(projectID: projectID)
        if alerts.isEmpty, let saved: (value: Page<InsightAlert>, savedAt: Date) = await client.savedCopy(endpoint) {
            alerts = Self.ordered(saved.value.results)
            loadedAt = saved.savedAt
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let page: Page<InsightAlert> = try await client.send(endpoint)
            guard projectID == model.projectID else { return }
            alerts = Self.ordered(page.results)
            loadedAt = Date()
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
