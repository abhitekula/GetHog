#if !os(tvOS)
import GetHogKit
import GetHogUI
import SwiftUI

/// A dashboard's, insight's or recording's public link: whether there is one,
/// the link itself, and turning it on or off.
///
/// Turning a link on publishes the object to anyone who has the URL, without
/// signing in, so it is never one tap: the sheet says what will happen and asks
/// first. Turning it off is confirmed too, because it breaks every place the
/// link was pasted.
struct ShareLinkSheet: View {
    static let requiredWriteScope = APIKeyScopeGuidance.optionalWriteDescriptor(for: .sharing).scope

    let target: SharingTarget
    let title: String
    /// Captured when the sheet opened; a write never follows a project switch.
    let projectID: Int

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var configuration: SharingConfiguration?
    @State private var state: ResourceAccessState = .loading
    @State private var isWriting = false
    @State private var confirming: Bool?
    @State private var message: WriteOutcomeMessage?
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                content
                if let message {
                    Section { WriteOutcomeMessageView(message: message) { self.message = nil } }
                }
            }
            .navigationTitle("Public link")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await load() }
            .confirmationDialog(
                confirming == true ? "Create a public link?" : "Turn off the public link?",
                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                titleVisibility: .visible,
                presenting: confirming
            ) { enable in
                Button(enable ? "Create public link" : "Turn off link", role: enable ? nil : .destructive) {
                    Task { await setEnabled(enable) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { enable in
                Text(enable
                    ? "Anyone with the link can view “\(title)” without signing in to PostHog, until the link is turned off."
                    : "The link stops working everywhere it has been shared. A new link made later will have a different address.")
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var content: some View {
        if state.isBlocked {
            Section {
                Label(state.headline(shareCopy), systemImage: "lock")
                Text(state.detail(shareCopy))
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
            }
        } else if case .failed(let text) = state, configuration == nil {
            Section {
                Text("Couldn't check this \(target.noun)'s link. \(text)")
                    .font(.footnote)
                Button("Try again") { Task { await load() } }
            }
        } else if let configuration {
            if let client = model.client, let url = configuration.url(host: client.host) {
                Section {
                    Text(url.absoluteString)
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(3)
                    ShareLink(item: url, subject: Text(title)) {
                        Label("Share…", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        UIPasteboardBridge.copy(url.absoluteString)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy link", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    SectionLabel(text: "Public link is on", systemImage: "link")
                } footer: {
                    Text(footer(configuration))
                }
                Section {
                    Button("Turn off link", role: .destructive) { confirming = false }
                        .disabled(!canWrite)
                }
            } else {
                Section {
                    Text("This \(target.noun) has no public link. A link lets anyone who has it view the \(target.noun) without a PostHog account.")
                        .font(.footnote)
                        .foregroundStyle(Theme.Ink.secondary)
                    Button {
                        confirming = true
                    } label: {
                        HStack {
                            Label("Create public link", systemImage: "link.badge.plus")
                            if isWriting { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!canWrite)
                }
            }
        } else {
            Section { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    private var canWrite: Bool { !isWriting && model.projectID == projectID }

    private func footer(_ configuration: SharingConfiguration) -> String {
        var parts = ["Anyone with this link can view it without signing in."]
        if configuration.passwordRequired { parts.append("It also asks for a password set in PostHog.") }
        if let expires = configuration.expiresAt {
            parts.append("It stops working \(expires.formatted(date: .abbreviated, time: .shortened)).")
        }
        return parts.joined(separator: " ")
    }

    private func load() async {
        guard let client = model.client else { return }
        do {
            let data = try await client.data(for: PostHogAPI.sharing(projectID: projectID, target: target))
            configuration = try SharingConfiguration.decode(data)
            state = .loaded
        } catch is CancellationError {
        } catch {
            state = ResourceAccessState(failure: error, resource: "sharing", defaultScope: APIKeyScopeGuidance.sharingConfigurationRead.scope)
        }
    }

    private func setEnabled(_ enabled: Bool) async {
        guard let client = model.client, model.projectID == projectID,
              let endpoint = PostHogAPI.setSharing(projectID: projectID, target: target, enabled: enabled)
        else { return }
        isWriting = true
        defer { isWriting = false }
        do {
            _ = try await client.data(for: endpoint)
            // The write's own reply is not trusted: PostHog's published API
            // documents no write on this path, so a server that ignored the
            // request could still answer 200. What PostHog says on a fresh read
            // is what the sheet shows.
            let reread = try await client.data(for: PostHogAPI.sharing(projectID: projectID, target: target))
            let actual = try SharingConfiguration.decode(reread)
            configuration = actual
            copied = false
            message = actual.enabled == enabled ? nil : WriteOutcomeMessage(
                kind: .failure,
                text: "PostHog answered, but the link is still \(actual.enabled ? "on" : "off"). Nothing changed. "
                    + "Change it in PostHog's share dialog instead."
            )
        } catch {
            message = WriteFailure.message(
                for: error,
                object: "“\(title)”",
                action: enabled ? "create a public link for" : "turn off the public link for",
                writeScope: Self.requiredWriteScope
            )
        }
    }
}

/// What a share sheet was opened for, captured at the tap.
struct ShareLinkRequest: Identifiable {
    let id = UUID()
    let target: SharingTarget
    let title: String
    let projectID: Int
}

extension View {
    func shareLinkSheet(_ request: Binding<ShareLinkRequest?>) -> some View {
        sheet(item: request) { request in
            ShareLinkSheet(target: request.target, title: request.title, projectID: request.projectID)
        }
    }
}

let shareCopy = ResourceCopy(
    subject: "Sharing",
    itemNoun: "links",
    emptyHint: "No public link."
)

/// The pasteboard, on whichever platform this is.
enum UIPasteboardBridge {
    @MainActor
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}
#endif
