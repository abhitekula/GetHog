import GetHogKit
import GetHogUI
import SwiftUI

/// One day's changes, under a heading a person would use.
struct ActivityDay: Identifiable {
    let id: String
    let title: String
    let entries: [ActivityLogEntry]

    static func group(
        _ entries: [ActivityLogEntry],
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [ActivityDay] {
        var order: [String] = []
        var buckets: [String: (title: String, entries: [ActivityLogEntry])] = [:]
        for entry in entries {
            let (key, title) = heading(for: entry.createdAt, calendar: calendar, now: now)
            if buckets[key] == nil {
                order.append(key)
                buckets[key] = (title, [])
            }
            buckets[key]?.entries.append(entry)
        }
        return order.compactMap { key in
            buckets[key].map { ActivityDay(id: key, title: $0.title, entries: $0.entries) }
        }
    }

    private static func heading(for date: Date?, calendar: Calendar, now: Date) -> (String, String) {
        guard let date else { return ("undated", "Undated") }
        let day = calendar.startOfDay(for: date)
        let key = String(Int(day.timeIntervalSince1970))
        if calendar.isDate(date, inSameDayAs: now) { return (key, "Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return (key, "Yesterday")
        }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return (key, date.formatted(sameYear
            ? .dateTime.weekday(.wide).month(.abbreviated).day()
            : .dateTime.month(.abbreviated).day().year()))
    }
}

/// A change, as one row: the object, who did it, and what moved.
struct ActivityRowView: View {
    let entry: ActivityLogEntry
    /// The flag's own history already says which flag; there the row leads
    /// with the person instead.
    var showsObject = true
    /// Inline on a flag, where rows are not grouped under a day heading.
    var showsDate = false

    var body: some View {
        DataRow(
            glyph: Self.glyph(for: entry.scope),
            tint: entry.activity == "deleted" ? Theme.Status.critical : Theme.accent,
            title: showsObject ? objectTitle : "\(entry.displayActor) \(entry.verb)",
            subtitle: showsObject ? "\(entry.displayActor) · \(entry.verb)" : nil,
            footnote: Self.changeLine(entry),
            accessory: entry.createdAt.map {
                .metric(showsDate
                    ? $0.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
                    : $0.formatted(date: .omitted, time: .shortened))
            } ?? .none
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(spoken)
    }

    /// The sentence the row abbreviates: the kind is a glyph on screen.
    private var spoken: String {
        var parts = ["\(entry.displayActor) \(entry.verb) \(showsObject ? "the \(entry.scopeNoun) \(objectTitle)" : "this \(entry.scopeNoun)")"]
        if let line = Self.changeLine(entry) { parts.append(line.replacingOccurrences(of: "→", with: "to")) }
        if let when = entry.createdAt { parts.append(when.formatted(.relative(presentation: .named))) }
        return parts.joined(separator: ". ")
    }

    private var objectTitle: String {
        if let name = entry.itemName, !name.isEmpty { return name }
        return "Untitled \(entry.scopeNoun)"
    }

    /// "rollout percentage: 20 → 50 · and 2 more", or nil when nothing
    /// changed that a line can show — a creation, or a filter rewrite.
    static func changeLine(_ entry: ActivityLogEntry) -> String? {
        let shown = entry.changes.compactMap { change in
            change.summary.map { "\(change.fieldLabel): \($0)" }
        }
        guard let first = shown.first else {
            // Only fields that genuinely moved: a structure (filters, payloads)
            // that differs. A scalar that PostHog logged unchanged is not news.
            let fields = entry.changes.filter(\.isStructuralChange).compactMap(\.field)
            guard !fields.isEmpty else { return nil }
            return "Changed " + fields.prefix(3).map { $0.replacingOccurrences(of: "_", with: " ") }
                .formatted(.list(type: .and))
        }
        let rest = entry.changes.count - 1
        return rest > 0 ? "\(first) · and \(rest) more" : first
    }

    static func glyph(for scope: String) -> String {
        switch scope {
        case "FeatureFlag": "flag"
        case "Dashboard": "square.grid.2x2"
        case "Insight": "chart.xyaxis.line"
        case "Experiment": "flask"
        case "Survey": "list.clipboard"
        case "Cohort": "person.3"
        case "Notebook": "book.closed"
        case "Annotation": "note.text"
        case "Person": "person"
        case "ErrorTrackingIssue": "exclamationmark.triangle"
        default: "clock.arrow.circlepath"
        }
    }
}
