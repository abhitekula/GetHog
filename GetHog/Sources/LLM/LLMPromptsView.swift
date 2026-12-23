import GetHogKit
import GetHogUI
import SwiftUI

let promptsCopy = ResourceCopy(
    subject: "Prompt library",
    itemNoun: "prompts",
    emptyHint: "Prompts saved in PostHog's prompt management appear here, with their versions and labels."
)

/// The project's prompt library: what each prompt says, which version is
/// live, and who changed it.
///
/// Read-only. Publishing a version or moving a label changes what production
/// sends to a model, so it stays in PostHog where it can be diffed and tested.
struct LLMPromptsView: View {
    @Environment(AppModel.self) private var model
    @State private var prompts: [LLMPrompt] = []
    @State private var state: ResourceAccessState = .loading
    @State private var loadedAt: Date?
    @State private var search = ""

    var body: some View {
        content
            .navigationTitle("Prompts")
            .projectSubtitle()
            #if !os(tvOS)
            .searchable(text: $search, prompt: "Search prompts")
            #endif
            .task(id: model.projectID) { await load() }
            .refreshable { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if state.isBlocked {
            ResourceLockedView(state: state, copy: promptsCopy) { Task { await load() } }
        } else if case .failed(let message) = state, prompts.isEmpty {
            EmptyStateView(
                title: "Couldn't load prompts",
                systemImage: "exclamationmark.triangle",
                message: message,
                actionTitle: "Try again",
                action: { Task { await load() } }
            )
        } else if visible.isEmpty, state == .empty || !search.isEmpty {
            EmptyStateView(
                title: search.isEmpty ? "No prompts" : "No matching prompts",
                systemImage: "text.quote",
                message: search.isEmpty ? promptsCopy.emptyHint : "No prompt name or text matches “\(search)”."
            )
        } else if visible.isEmpty {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(visible) { prompt in
                    NavigationLink {
                        LLMPromptDetailView(name: prompt.name, initial: prompt)
                    } label: {
                        DataRow(
                            glyph: "text.quote",
                            title: prompt.name,
                            subtitle: prompt.preview.map(Self.oneLine),
                            footnote: Self.versionLine(prompt),
                            accessory: prompt.labels.first.map { .pill($0, Theme.accent) } ?? .none
                        )
                    }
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
            .pageSurface()
        }
    }

    static func oneLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).joined(separator: " ")
    }

    static func versionLine(_ prompt: LLMPrompt) -> String {
        var parts = ["Version \(prompt.version)"]
        if let count = prompt.versionCount, count > 1 { parts[0] += " of \(count)" }
        if let author = prompt.authorName { parts.append(author) }
        if let updated = prompt.updatedAt { parts.append(updated.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: " · ")
    }

    private var visible: [LLMPrompt] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return prompts }
        return prompts.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || ($0.preview?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    private func load() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        let endpoint = PostHogAPI.llmPrompts(projectID: projectID)
        if prompts.isEmpty, let saved: (value: Page<LLMPrompt>, savedAt: Date) = await client.savedCopy(endpoint) {
            prompts = saved.value.results
            loadedAt = saved.savedAt
            state = .resolved(rowCount: prompts.count)
        }
        do {
            let page: Page<LLMPrompt> = try await client.send(endpoint)
            guard projectID == model.projectID else { return }
            prompts = page.results
            loadedAt = Date()
            state = .resolved(rowCount: prompts.count)
        } catch is CancellationError {
        } catch {
            state = ResourceAccessState(failure: error, resource: "prompts", defaultScope: APIKeyScopeGuidance.llmPromptRead.scope)
        }
    }
}

/// One prompt: its messages, its labels, and its versions.
struct LLMPromptDetailView: View {
    let name: String
    var initial: LLMPrompt?

    @Environment(AppModel.self) private var model
    @State private var resolution: LLMPromptResolution?
    @State private var version: Int?
    @State private var error: String?

    /// Long prompts are shown up to here; the rest is in PostHog.
    static let characterLimit = 20_000

    private var prompt: LLMPrompt? { resolution?.prompt ?? initial }

    var body: some View {
        List {
            if let prompt {
                Section {
                    LabeledContent("Version", value: versionTitle(prompt))
                    if !prompt.labels.isEmpty {
                        LabeledContent("Labels", value: prompt.labels.formatted(.list(type: .and)))
                    }
                    if let note = prompt.versionDescription, !note.isEmpty {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Theme.Ink.secondary)
                    }
                }

                let parts = prompt.parts
                if parts.isEmpty, resolution == nil {
                    Section {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                } else {
                    ForEach(parts) { part in
                        Section {
                            PromptText(text: part.text, limit: Self.characterLimit)
                        } header: {
                            SectionLabel(text: part.role.map(Self.roleTitle) ?? "Prompt", systemImage: Self.roleGlyph(part.role))
                        }
                    }
                }
            }

            if let versions = resolution?.versions, versions.count > 1 {
                Section {
                    ForEach(versions) { entry in
                        Button {
                            version = entry.version
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Version \(entry.version)")
                                        .foregroundStyle(.primary)
                                    Text(Self.versionDetail(entry))
                                        .font(.caption)
                                        .foregroundStyle(Theme.Ink.secondary)
                                        .lineLimit(2)
                                }
                                Spacer()
                                if entry.version == prompt?.version {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Theme.accent)
                                        .accessibilityLabel("Showing")
                                }
                            }
                        }
                    }
                } header: {
                    SectionLabel(text: "Versions", systemImage: "clock.arrow.circlepath")
                }
            }

            if let error {
                SectionEmptyState(text: "Couldn't load this prompt. \(error)", systemImage: "exclamationmark.triangle")
                    .listRowBackground(Color.clear)
            }
        }
        .pageSurface()
        .navigationTitle(name)
        .task(id: version) { await load() }
    }

    private func versionTitle(_ prompt: LLMPrompt) -> String {
        if prompt.isLatest { return "\(prompt.version), the latest" }
        return "\(prompt.version) of \(prompt.latestVersion ?? prompt.version)"
    }

    static func versionDetail(_ entry: LLMPromptVersion) -> String {
        var parts: [String] = []
        if !entry.labels.isEmpty { parts.append(entry.labels.formatted(.list(type: .and))) }
        if let author = entry.authorName { parts.append(author) }
        if let created = entry.createdAt { parts.append(created.formatted(date: .abbreviated, time: .shortened)) }
        if let note = entry.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }

    static func roleTitle(_ role: String) -> String {
        switch role {
        case "system": "System"
        case "user": "User"
        case "assistant": "Assistant"
        case "developer": "Developer"
        default: role.capitalized
        }
    }

    static func roleGlyph(_ role: String?) -> String {
        switch role {
        case "system": "gearshape"
        case "user": "person"
        case "assistant": "sparkles"
        default: "text.quote"
        }
    }

    private func load() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        let endpoint = PostHogAPI.llmPromptResolution(projectID: projectID, name: name, version: version)
        if resolution == nil,
           let saved: (value: LLMPromptResolution, savedAt: Date) = await client.savedCopy(endpoint) {
            resolution = saved.value
        }
        do {
            resolution = try await client.send(endpoint)
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A prompt's text, monospaced and selectable, cut at `limit` characters.
private struct PromptText: View {
    let text: String
    let limit: Int

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Text(text.count > limit ? String(text.prefix(limit)) : text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if text.count > limit {
                Text("Shown up to \(limit.formatted()) characters. The full prompt is in PostHog.")
                    .font(.caption)
                    .foregroundStyle(Theme.Ink.secondary)
            }
        }
    }
}
