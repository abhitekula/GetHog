import Foundation
import GetHogKit
import GetHogUI
import SwiftUI

/// One thing on the Today screen that is worth opening.
enum TodayAttention: Identifiable, Equatable {
    case newError(ErrorIssue)
    case health(HealthIssue)

    var id: String {
        switch self {
        case .newError(let issue): "error.\(issue.id)"
        case .health(let issue): "health.\(issue.id)"
        }
    }
}

/// What Today says in one line about whether anything needs the reader.
///
/// "All clear" is a claim, so it is only made when every source answered. A
/// briefing whose error query failed says when it checked and nothing else —
/// silence from a failed request is not the same as silence from PostHog.
enum TodayVerdict: Equatable {
    case allClear
    case moved(Int)
    case unknown

    static func resolve(items: [TodayAttention], everySourceAnswered: Bool) -> Self {
        if !items.isEmpty { return .moved(items.count) }
        return everySourceAnswered ? .allClear : .unknown
    }

    var phrase: String? {
        switch self {
        case .allClear: "all clear"
        case .moved(let count): "\(count.counted("thing")) to look at"
        case .unknown: nil
        }
    }
}

@MainActor
@Observable
final class TodayBriefingStore {
    private(set) var items: [TodayAttention] = []
    private(set) var verdict: TodayVerdict = .unknown
    private(set) var checkedAt: Date?
    private(set) var isLoading = false
    private var loadedProjectID: Int?

    /// Issues PostHog first saw this long ago or less count as new.
    static let newWindow: TimeInterval = 24 * 3_600
    static let errorLimit = 10

    /// Two cheap reads, in parallel. The error query is the only one that
    /// spends from the query budget, and it asks for ten rows.
    func load(client: PostHogClient, projectID: Int, now: Date = Date()) async {
        if loadedProjectID != projectID {
            items = []
            verdict = .unknown
            checkedAt = nil
        }
        loadedProjectID = projectID
        isLoading = true
        defer { isLoading = false }

        async let errors: ErrorTrackingResponse? = try? client.send(
            PostHogAPI.errorTrackingIssues(
                projectID: projectID,
                dateFrom: AnalyticsWindow.day.rawValue,
                orderBy: ErrorIssueOrder.firstSeen.rawValue,
                limit: Self.errorLimit
            )
        )
        async let health: Page<HealthIssue>? = try? client.send(
            PostHogAPI.healthIssues(projectID: projectID)
        )
        let (errorResponse, healthPage) = await (errors, health)
        guard loadedProjectID == projectID, !Task.isCancelled else { return }

        let attention = Self.attention(
            errors: errorResponse?.issues ?? [],
            health: healthPage?.results ?? [],
            now: now
        )
        items = attention
        verdict = .resolve(
            items: attention,
            everySourceAnswered: errorResponse != nil && healthPage != nil
        )
        checkedAt = now
    }

    /// New, unresolved errors first, newest first; then active critical
    /// health issues. Warnings stay on the Health screen: a briefing that
    /// lists every outdated SDK is a briefing nobody reads twice.
    static func attention(errors: [ErrorIssue], health: [HealthIssue], now: Date) -> [TodayAttention] {
        let newErrors = errors
            .filter { issue in
                guard !issue.isResolved, !issue.isSuppressed, let first = issue.firstSeen else { return false }
                return now.timeIntervalSince(first) <= newWindow
            }
            .sorted { ($0.firstSeen ?? .distantPast) > ($1.firstSeen ?? .distantPast) }
            .prefix(5)
            .map(TodayAttention.newError)
        let critical = health
            .filter { $0.status == .active && !$0.dismissed && $0.severity == .critical }
            .prefix(3)
            .map(TodayAttention.health)
        return Array(newErrors) + Array(critical)
    }
}

/// "Worth a look": the few things since yesterday that need a person.
struct TodayAttentionSection: View {
    let store: TodayBriefingStore
    let triage: ErrorTriageController

    var body: some View {
        if !store.items.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                SectionLabel(text: "Worth a look", systemImage: "eye")
                VStack(spacing: 0) {
                    ForEach(store.items) { item in
                        row(item)
                        if item.id != store.items.last?.id {
                            Divider().padding(.leading, 44)
                        }
                    }
                }
                .padding(.vertical, Theme.Space.xs)
                .background(Theme.cardBackground, in: .rect(cornerRadius: Theme.Radius.medium, style: .continuous))
            }
            .accessibilityIdentifier("gethog.today.attention")
        }
    }

    @ViewBuilder
    private func row(_ item: TodayAttention) -> some View {
        switch item {
        case .newError(let issue):
            NavigationLink {
                ErrorIssueDetailView(issue: issue, triage: triage)
            } label: {
                TodayAttentionRow(
                    glyph: "exclamationmark.triangle",
                    tint: Theme.Status.criticalInk,
                    title: issue.name,
                    detail: Self.errorDetail(issue)
                )
            }
            .buttonStyle(.plain)
        case .health(let issue):
            NavigationLink {
                HealthRoot()
            } label: {
                TodayAttentionRow(
                    glyph: HealthRoot.glyph(issue.kind),
                    tint: Theme.Status.criticalInk,
                    title: Self.healthTitle(issue),
                    detail: Self.healthDetail(issue)
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// A short name for the problem; the version numbers go underneath.
    static func healthTitle(_ issue: HealthIssue) -> String {
        switch issue.detail {
        case .sdkOutdated(let name, _, _): "\(name) is out of date"
        default: issue.detail.summary
        }
    }

    static func healthDetail(_ issue: HealthIssue) -> String {
        switch issue.detail {
        case .sdkOutdated(_, let current, let latest): "Critical · \(current) → \(latest)"
        default: "Critical health issue"
        }
    }

    static func errorDetail(_ issue: ErrorIssue) -> String {
        var parts = ["New error"]
        if let first = issue.firstSeen {
            parts.append("first seen \(first.formatted(.relative(presentation: .named)))")
        }
        if issue.users > 0 { parts.append(issue.users.counted("user")) }
        return parts.joined(separator: " · ")
    }
}

private struct TodayAttentionRow: View {
    let glyph: String
    let tint: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            Image(systemName: glyph)
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Theme.Ink.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: Theme.Space.s)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.Ink.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.s)
        .frame(minHeight: PlatformPresentationMetrics.minimumInteractiveLength)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}
