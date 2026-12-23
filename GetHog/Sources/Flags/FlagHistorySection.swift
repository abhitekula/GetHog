import GetHogKit
import GetHogUI
import SwiftUI

/// Who changed this flag, and how, newest first.
///
/// The question a flag screen is most often opened to answer after an
/// incident: "who turned this up, and when?" Five changes inline, the rest one
/// tap away. A key without `activity_log:read` gets one line naming the scope,
/// not a wall: the flag itself is still the point of the screen.
struct FlagHistorySection: View {
    let flagID: Int
    let projectID: Int

    @Environment(AppModel.self) private var model
    @State private var entries: [ActivityLogEntry] = []
    @State private var totalCount: Int?
    @State private var state: ResourceAccessState = .loading

    static let inlineCount = 5

    var body: some View {
        Section {
            switch state {
            case .loading where entries.isEmpty:
                Text("Loading changes…")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
                    .redacted(reason: .placeholder)
            case .empty:
                Text("No recorded changes.")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
            case _ where state.isBlocked:
                Label(state.headline(flagHistoryCopy), systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
                Text(state.detail(flagHistoryCopy))
                    .font(.caption)
                    .foregroundStyle(Theme.Ink.tertiary)
            case .failed(let message) where entries.isEmpty:
                Button("Couldn't load changes. Try again") { Task { await load() } }
                    .font(.footnote)
                    .accessibilityHint(message)
            default:
                ForEach(entries.prefix(Self.inlineCount)) { entry in
                    ActivityRowView(entry: entry, showsObject: false, showsDate: true)
                }
                if entries.count > Self.inlineCount || (totalCount ?? 0) > Self.inlineCount {
                    NavigationLink {
                        FlagHistoryList(entries: entries, totalCount: totalCount)
                    } label: {
                        Text(totalCount.map { "All \($0) changes" } ?? "All changes")
                    }
                }
            }
        } header: {
            // On the header, not the Section: List repeats a Section's
            // modifiers on every row, which would load once per row.
            SectionLabel(text: "History", systemImage: "clock.arrow.circlepath")
                .task(id: flagID) { await load() }
        }
    }

    private func load() async {
        guard let client = model.client else { return }
        let endpoint = PostHogAPI.featureFlagActivity(projectID: projectID, flagID: flagID, limit: 50)
        if entries.isEmpty, let saved: (value: ActivityPage, savedAt: Date) = await client.savedCopy(endpoint) {
            entries = saved.value.results
            totalCount = saved.value.totalCount
            state = .resolved(rowCount: entries.count)
        }
        do {
            let page: ActivityPage = try await client.send(endpoint)
            entries = page.results
            totalCount = page.totalCount
            state = .resolved(rowCount: entries.count)
        } catch is CancellationError {
        } catch {
            if entries.isEmpty {
                state = ResourceAccessState(failure: error, resource: "flag history", defaultScope: APIKeyScopeGuidance.activityLogRead.scope)
            }
        }
    }
}

let flagHistoryCopy = ResourceCopy(
    subject: "Flag history",
    itemNoun: "changes",
    emptyHint: "No one has changed this flag yet."
)

/// Every loaded change to one flag, grouped by day.
struct FlagHistoryList: View {
    let entries: [ActivityLogEntry]
    let totalCount: Int?

    var body: some View {
        List {
            ForEach(ActivityDay.group(entries)) { day in
                Section {
                    ForEach(day.entries) { entry in
                        ActivityRowView(entry: entry, showsObject: false)
                    }
                } header: {
                    SectionLabel(text: day.title, systemImage: "calendar")
                }
            }
            if let totalCount, totalCount > entries.count {
                Text("The latest \(entries.count) of \(totalCount) changes. The rest are in PostHog.")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
                    .listRowBackground(Color.clear)
            }
        }
        .pageSurface()
        .navigationTitle("History")
    }
}
