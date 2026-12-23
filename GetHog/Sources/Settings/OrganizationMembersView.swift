import GetHogKit
import GetHogUI
import SwiftUI

let membersCopy = ResourceCopy(
    subject: "Member list",
    itemNoun: "members",
    emptyHint: "No one else is in this organization yet."
)

/// Who is in the organization, what they can change, and its roles.
///
/// Read-only on purpose. Changing someone's level or removing them is an
/// owner's decision with consequences across every project, and it belongs
/// on PostHog's own screen with its own confirmations.
struct OrganizationMembersView: View {
    @Environment(AppModel.self) private var model
    @State private var members: [OrganizationMember] = []
    @State private var roles: [OrganizationRole] = []
    @State private var state: ResourceAccessState = .loading
    @State private var search = ""

    var body: some View {
        content
            .pageSurface()
            .navigationTitle("Members")
            #if !os(tvOS)
            .searchable(text: $search, prompt: "Search names and emails")
            #endif
            .task(id: model.selectedOrganizationID) { await load() }
            .refreshable { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if state.isBlocked {
            ResourceLockedView(state: state, copy: membersCopy) { Task { await load() } }
        } else if case .failed(let message) = state, members.isEmpty {
            EmptyStateView(
                title: "Couldn't load members",
                systemImage: "exclamationmark.triangle",
                message: message,
                actionTitle: "Try again",
                action: { Task { await load() } }
            )
        } else if members.isEmpty && state == .loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(OrganizationMember.Level.allCases.reversed(), id: \.self) { level in
                    let rows = visible.filter { $0.level == level }
                    if !rows.isEmpty {
                        Section {
                            ForEach(rows) { MemberRow(member: $0, isYou: $0.email == model.me?.email) }
                        } header: {
                            SectionLabel(text: level == .member ? "Members" : "\(level.title)s", systemImage: Self.glyph(level))
                        }
                    }
                }
                if !roles.isEmpty && search.isEmpty {
                    Section {
                        ForEach(roles) { role in
                            LabeledContent {
                                Text(role.memberCount.counted("member"))
                            } label: {
                                HStack(spacing: Theme.Space.xs) {
                                    Text(role.name)
                                    if role.isDefault {
                                        Text("Default")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.Ink.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        SectionLabel(text: "Roles", systemImage: "person.2.badge.key")
                    } footer: {
                        Text("Roles group people for access controls. Change them in PostHog.")
                    }
                }
            }
        }
    }

    static func glyph(_ level: OrganizationMember.Level) -> String {
        switch level {
        case .owner: "crown"
        case .admin: "shield.lefthalf.filled"
        case .member: "person"
        }
    }

    private var visible: [OrganizationMember] {
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return members }
        return members.filter {
            $0.displayName.localizedCaseInsensitiveContains(needle)
                || ($0.email?.localizedCaseInsensitiveContains(needle) ?? false)
        }
    }

    private func load() async {
        guard let client = model.client, let organizationID = model.selectedOrganizationID else { return }
        let membersEndpoint = PostHogAPI.organizationMembers(organizationID: organizationID)
        if members.isEmpty,
           let saved: (value: Page<OrganizationMember>, savedAt: Date) = await client.savedCopy(membersEndpoint) {
            members = OrganizationMember.ordered(saved.value.results)
            state = .resolved(rowCount: members.count)
        }
        // Roles are a garnish: a plan without them, or a key that can't read
        // them, still lists the people.
        async let rolePage: Page<OrganizationRole>? = try? client.send(
            PostHogAPI.organizationRoles(organizationID: organizationID)
        )
        do {
            let page: Page<OrganizationMember> = try await client.send(membersEndpoint)
            guard organizationID == model.selectedOrganizationID else { return }
            members = OrganizationMember.ordered(page.results)
            state = .resolved(rowCount: members.count)
        } catch is CancellationError {
        } catch {
            state = ResourceAccessState(
                failure: error,
                resource: "organization members",
                defaultScope: APIKeyScopeGuidance.organizationMemberRead.scope
            )
        }
        roles = (await rolePage)?.results ?? []
    }
}

private struct MemberRow: View {
    let member: OrganizationMember
    let isYou: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: Theme.Space.xs) {
                Text(member.displayName)
                    .font(.body)
                    .lineLimit(1)
                if isYou {
                    Text("You")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                Spacer(minLength: Theme.Space.s)
                if !member.isTwoFactorEnabled {
                    Label("No 2FA", systemImage: "exclamationmark.shield")
                        .labelStyle(.titleAndIcon)
                        .font(.caption)
                        .foregroundStyle(Theme.Status.warningInk)
                }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(Theme.Ink.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts: [String] = []
        if member.name != nil, let email = member.email { parts.append(email) }
        if let last = member.lastLogin {
            parts.append("signed in \(last.formatted(.relative(presentation: .named)))")
        } else {
            parts.append("never signed in")
        }
        return parts.joined(separator: " · ")
    }
}
