import GetHogKit
import GetHogUI
import SwiftUI

/// A few recordings tied to something else on screen — a person, an error —
/// each opening its replay. Loads when it first appears, so a detail screen
/// that is never scrolled this far asks PostHog nothing.
struct LinkedRecordingsSection: View {
    let footnote: String
    let emptyText: String
    /// The recordings to show, or an empty list when there are none.
    let load: @MainActor (PostHogClient, Int) async throws -> [SessionRecording]
    /// In a scrolling page of cards rather than a `List`.
    var inCards = false

    @Environment(AppModel.self) private var model
    @State private var recordings: [SessionRecording] = []
    @State private var isLoading = true
    @State private var error: String?

    var body: some View {
        Group {
            if inCards {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    SectionLabel(text: "Recordings", systemImage: "play.rectangle")
                    VStack(alignment: .leading, spacing: Theme.Space.s) { content }
                        .buttonStyle(.plain)
                        .padding(Theme.Space.m)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.cardBackground, in: .rect(cornerRadius: Theme.Radius.medium, style: .continuous))
                    Text(footnote)
                        .font(.caption)
                        .foregroundStyle(Theme.Ink.secondary)
                }
            } else {
                Section {
                    content
                } header: {
                    SectionLabel(text: "Recordings", systemImage: "play.rectangle")
                } footer: {
                    Text(footnote)
                }
            }
        }
        .task(id: model.projectID) { await fetch() }
    }

    @ViewBuilder
    private var content: some View {
            if !model.isAvailable(.sessions) {
                caption("Recordings need the session_recording:read scope on your API key.")
            } else if let error, recordings.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    caption(error)
                    Button("Try again") { Task { await fetch() } }
                        .font(.caption)
                }
            } else if recordings.isEmpty && !isLoading {
                caption(emptyText)
            } else if recordings.isEmpty {
                ProgressView().frame(maxWidth: .infinity)
            } else {
                ForEach(recordings) { recording in
                    NavigationLink {
                        SessionDetailView(recording: recording)
                    } label: {
                        SessionRowView(recording: recording)
                    }
                }
            }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(Theme.Ink.secondary)
    }

    private func fetch() async {
        guard model.isAvailable(.sessions), let client = model.client, let projectID = model.projectID else {
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            recordings = try await load(client, projectID)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension LinkedRecordingsSection {
    /// A person's latest recordings, across their distinct IDs.
    static func person(_ person: PersonSummary) -> LinkedRecordingsSection {
        LinkedRecordingsSection(
            footnote: "Their most recent recordings, up to five.",
            emptyText: "No recordings for this person."
        ) { client, projectID in
            guard !person.distinctIDs.isEmpty else { return [] }
            var filter = SessionRecordingFilter()
            filter.distinctIDs = Array(person.distinctIDs.prefix(20))
            let page: Page<SessionRecording> = try await client.send(
                PostHogAPI.sessionRecordings(projectID: projectID, limit: 5, filter: filter)
            )
            return page.results
        }
    }

    /// The recordings in which an error was captured, most recent first.
    static func error(issueID: String) -> LinkedRecordingsSection {
        LinkedRecordingsSection(
            footnote: "Sessions where this error was captured in the last 30 days.",
            emptyText: "No recorded session captured this error in the last 30 days.",
            load: { client, projectID in
            let response: QueryResponse = try await client.send(
                PostHogAPI.errorIssueSessions(projectID: projectID, issueID: issueID)
            )
            let ids = response.rows.compactMap { $0.string("session_id") }.filter { !$0.isEmpty }
            guard !ids.isEmpty else { return [] }
            var filter = SessionRecordingFilter()
            filter.sessionIDs = ids
            let page: Page<SessionRecording> = try await client.send(
                PostHogAPI.sessionRecordings(projectID: projectID, limit: ids.count, filter: filter)
            )
            // In the order the exceptions happened, latest first.
            return page.results.sorted { lhs, rhs in
                (ids.firstIndex(of: lhs.id) ?? .max) < (ids.firstIndex(of: rhs.id) ?? .max)
            }
        },
            inCards: true
        )
    }
}

/// The person behind a recording, loaded by distinct ID.
struct PersonByDistinctIDView: View {
    let distinctID: String
    let name: String

    @Environment(AppModel.self) private var model
    @State private var person: PersonSummary?
    @State private var failed: String?

    var body: some View {
        Group {
            if let person {
                PersonDetailView(person: person)
            } else if let failed {
                EmptyStateView(title: "Couldn't open this person", systemImage: "person.crop.circle.badge.exclamationmark", message: failed)
            } else {
                ProgressView().controlSize(.large)
            }
        }
        .navigationTitle(name)
        .task(id: distinctID) {
            guard let client = model.client, let projectID = model.projectID else { return }
            do {
                let page: Page<PersonSummary> = try await client.send(
                    PostHogAPI.persons(projectID: projectID, limit: 1, distinctID: distinctID)
                )
                if let first = page.results.first { person = first } else { failed = "PostHog has no person with this distinct ID." }
            } catch is CancellationError {
            } catch {
                failed = error.localizedDescription
            }
        }
    }
}
