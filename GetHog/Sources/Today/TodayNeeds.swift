import Foundation
import GetHogKit

/// One row of "Needs you": a single problem, or several of one kind collapsed
/// into a line a person can read in a glance ("3 outdated SDKs").
struct TodayNeed: Identifiable, Equatable {
    /// Ordered by how soon a person should look. The ranking is the product
    /// decision behind the whole section, so it lives in one place.
    enum Kind: Int, Comparable {
        case firingAlert
        case newError
        case criticalHealth
        case activeError
        case ingestion
        case signal
        case inbox

        static func < (lhs: Kind, rhs: Kind) -> Bool { lhs.rawValue < rhs.rawValue }

        var glyph: String {
            switch self {
            case .firingAlert: "bell.badge"
            case .newError, .activeError: "exclamationmark.triangle"
            case .criticalHealth: "stethoscope"
            case .ingestion: "tray.and.arrow.down"
            case .signal: "dot.radiowaves.left.and.right"
            case .inbox: "tray"
            }
        }

        /// Urgent kinds carry the critical tint; the rest are neutral. Colour
        /// that shouts on every row stops meaning anything.
        var isUrgent: Bool {
            switch self {
            case .firingAlert, .newError, .criticalHealth: true
            default: false
            }
        }
    }

    enum Destination: Hashable {
        case error(ErrorIssue)
        case alert(insightID: Int?)
        case screen(AppTab)
    }

    /// Stable across loads for the same problem, so a snooze keeps holding.
    /// A collapsed row's id names its members: a new member brings it back.
    let id: String
    let kind: Kind
    let title: String
    let detail: String
    let destination: Destination
    let date: Date?
}

/// The sources "Needs you" reads, named so a check that did not answer can be
/// said out loud instead of hidden behind a reassuring "all clear".
enum TodayCheck: String, CaseIterable, Identifiable {
    case alerts, errors, health, ingestion, signals, inbox

    var id: String { rawValue }

    var title: String {
        switch self {
        case .alerts: "Alerts"
        case .errors: "Errors"
        case .health: "Health"
        case .ingestion: "Ingestion"
        case .signals: "Signals"
        case .inbox: "Inbox"
        }
    }

    enum State: Equatable {
        case pending
        case answered
        case failed
        case locked
    }
}

/// What each source returned, before ranking.
struct TodayNeedsInput {
    var alerts: [InsightAlert] = []
    var errors: [ErrorIssue] = []
    var health: [HealthIssue] = []
    var ingestion: [IngestionWarning] = []
    var signals: [SignalReport] = []
    var tasks: [AgentTask] = []
}

enum TodayNeedsRanking {
    /// Errors PostHog first saw this recently count as new.
    static let newWindow: TimeInterval = 24 * 3_600
    /// Past this many rows of one kind, the rest collapse into one line.
    static let individualLimit = 2

    static func needs(from input: TodayNeedsInput, now: Date) -> [TodayNeed] {
        var rows: [TodayNeed] = []

        rows += input.alerts
            .filter { $0.enabled && $0.state == .firing }
            .map { alert in
                TodayNeed(
                    id: "alert.\(alert.id)",
                    kind: .firingAlert,
                    title: alert.name?.nonEmpty ?? alert.insightName?.nonEmpty ?? "Alert",
                    detail: ["Firing", alert.thresholdSummary].compactMap { $0 }.joined(separator: " · "),
                    destination: .alert(insightID: alert.insightID),
                    date: alert.lastCheckedAt
                )
            }

        let open = input.errors.filter { $0.status == "active" }
        let isNew: (ErrorIssue) -> Bool = { issue in
            guard let first = issue.firstSeen else { return false }
            return now.timeIntervalSince(first) <= newWindow
        }
        let newErrors = open.filter(isNew)
            .sorted { ($0.firstSeen ?? .distantPast) > ($1.firstSeen ?? .distantPast) }
        rows += newErrors.prefix(3).map { errorRow($0, kind: .newError) }

        let critical = input.health
            .filter { $0.status == .active && !$0.dismissed && $0.severity == .critical }
        rows += collapsedHealth(critical)

        let older = open.filter { !isNew($0) } + newErrors.dropFirst(3)
        rows += collapse(
            older,
            kind: .activeError,
            individual: { errorRow($0, kind: .activeError) },
            summary: { issues in
                TodayNeed(
                    id: groupID("errors", issues.map(\.id)),
                    kind: .activeError,
                    title: "\(issues.count) active errors",
                    detail: issues.prefix(2).map(errorTitle).joined(separator: ", "),
                    destination: .screen(.errorTracking),
                    date: issues.compactMap(\.lastSeen).max()
                )
            },
            id: \.id
        )

        let warnings = input.ingestion.filter { $0.count > 0 }
        if !warnings.isEmpty {
            let total = warnings.reduce(0) { $0 + $1.count }
            rows.append(TodayNeed(
                id: groupID("ingestion", warnings.map(\.type)),
                kind: .ingestion,
                title: warnings.count == 1
                    ? readableIdentifier(warnings[0].type)
                    : "\(warnings.count) kinds of ingestion warning",
                detail: "\(total.counted("event")) altered or dropped this week",
                destination: .screen(.ingestion),
                date: warnings.compactMap(\.lastSeen).max()
            ))
        }

        let untriaged = input.signals
            .filter { ($0.status == .ready || $0.status == .potential) && ($0.priority ?? "").isEmpty }
        rows += collapse(
            untriaged,
            kind: .signal,
            individual: { report in
                TodayNeed(
                    id: "signal.\(report.id)",
                    kind: .signal,
                    title: readableTitle(report.title),
                    detail: "Untriaged signal · \(report.signalCount.counted("signal"))",
                    destination: .screen(.signals),
                    date: report.createdAt
                )
            },
            summary: { reports in
                TodayNeed(
                    id: groupID("signals", reports.map(\.id)),
                    kind: .signal,
                    title: "\(reports.count) untriaged signals",
                    detail: reports.prefix(2).map { readableTitle($0.title) }.joined(separator: ", "),
                    destination: .screen(.signals),
                    date: reports.compactMap(\.createdAt).max()
                )
            },
            id: \.id
        )

        let openTasks = input.tasks.filter { task in
            guard !task.archived else { return false }
            let status = task.latestRun?.status?.lowercased() ?? ""
            return !["completed", "failed", "cancelled", "canceled"].contains(status)
        }
        rows += collapse(
            openTasks,
            kind: .inbox,
            individual: { task in
                TodayNeed(
                    id: "task.\(task.id)",
                    kind: .inbox,
                    title: task.displayTitle,
                    detail: "Open in Inbox",
                    destination: .screen(.inbox),
                    date: task.createdAt
                )
            },
            summary: { tasks in
                TodayNeed(
                    id: groupID("tasks", tasks.map(\.id)),
                    kind: .inbox,
                    title: "\(tasks.count) open Inbox tasks",
                    detail: tasks.prefix(2).map(\.displayTitle).joined(separator: ", "),
                    destination: .screen(.inbox),
                    date: tasks.compactMap(\.createdAt).max()
                )
            },
            id: \.id
        )

        return rows.sorted { lhs, rhs in
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return (lhs.date ?? .distantPast) > (rhs.date ?? .distantPast)
        }
    }

    private static func errorRow(_ issue: ErrorIssue, kind: TodayNeed.Kind) -> TodayNeed {
        var parts = [kind == .newError ? "New \(issue.name)" : issue.name]
        if kind == .newError, let first = issue.firstSeen {
            parts.append("first seen \(first.formatted(.relative(presentation: .named)))")
        } else if let last = issue.lastSeen {
            parts.append("last seen \(last.formatted(.relative(presentation: .named)))")
        }
        let users = Int(issue.users)
        if users > 0 { parts.append(users.counted("user")) }
        return TodayNeed(
            id: "error.\(issue.id)",
            kind: kind,
            title: errorTitle(issue),
            detail: parts.joined(separator: " · "),
            destination: .error(issue),
            date: kind == .newError ? issue.firstSeen : issue.lastSeen
        )
    }

    /// The message, not the exception class: "Error" or "TypeError" tells a
    /// person nothing, "ResizeObserver loop completed…" tells them which one.
    static func errorTitle(_ issue: ErrorIssue) -> String {
        let message = issue.issueDescription?
            .split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if let message, !message.isEmpty { return message }
        return issue.name
    }

    /// Outdated SDKs are one problem with several names, so they are one row.
    private static func collapsedHealth(_ issues: [HealthIssue]) -> [TodayNeed] {
        var sdks: [(name: String, issue: HealthIssue)] = []
        var other: [HealthIssue] = []
        for issue in issues {
            if case .sdkOutdated(let name, _, _) = issue.detail {
                sdks.append((name, issue))
            } else {
                other.append(issue)
            }
        }
        var rows: [TodayNeed] = []
        if sdks.count == 1, case .sdkOutdated(let name, let current, let latest) = sdks[0].issue.detail {
            rows.append(TodayNeed(
                id: "health.\(sdks[0].issue.id)",
                kind: .criticalHealth,
                title: "\(name) is out of date",
                detail: "\(current) → \(latest)",
                destination: .screen(.health),
                date: sdks[0].issue.createdAt
            ))
        } else if sdks.count > 1 {
            rows.append(TodayNeed(
                id: groupID("sdks", sdks.map(\.issue.id)),
                kind: .criticalHealth,
                title: "\(sdks.count) outdated SDKs",
                detail: sdks.map(\.name).joined(separator: ", "),
                destination: .screen(.health),
                date: sdks.compactMap(\.issue.createdAt).max()
            ))
        }
        rows += other.map { issue in
            TodayNeed(
                id: "health.\(issue.id)",
                kind: .criticalHealth,
                title: issue.detail.summary,
                detail: "Critical health issue",
                destination: .screen(.health),
                date: issue.createdAt
            )
        }
        return rows
    }

    private static func collapse<T>(
        _ items: [T],
        kind: TodayNeed.Kind,
        individual: (T) -> TodayNeed,
        summary: ([T]) -> TodayNeed,
        id: (T) -> String
    ) -> [TodayNeed] {
        guard items.count > individualLimit else { return items.map(individual) }
        return [summary(items)]
    }

    static func groupID(_ prefix: String, _ members: [String]) -> String {
        "\(prefix).[\(members.sorted().joined(separator: ","))]"
    }

    /// "fix(std-studio): Import lucide Send icon" → "Import lucide Send icon".
    ///
    /// Scouts title their reports like commits. The type and scope are noise
    /// on a phone; the sentence after them is what a person scans for.
    static func readableTitle(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return trimmed }
        let head = trimmed[..<colon]
        let isConventional = head.count <= 30
            && head.range(of: #"^[a-z]+(\([^)]*\))?!?$"#, options: .regularExpression) != nil
        guard isConventional else { return trimmed }
        let rest = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard let first = rest.first else { return trimmed }
        return first.uppercased() + rest.dropFirst()
    }

    /// "cannot_merge_already_identified" → "Cannot merge already identified".
    static func readableIdentifier(_ raw: String) -> String {
        let words = raw.replacingOccurrences(of: "_", with: " ")
        guard let first = words.first else { return raw }
        return first.uppercased() + words.dropFirst()
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
