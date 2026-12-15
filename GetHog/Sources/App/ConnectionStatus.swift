import Foundation
import GetHogKit

/// What the project control says while PostHog is out of reach.
///
/// Lives beside the project stamp because that control is already on every
/// root screen and already answers "whose numbers are these". "And from when"
/// is the same question's second half, so it belongs in the same place rather
/// than in a banner that pushes every screen's content down.
struct ConnectionStatus: Equatable {
    /// One word for the toolbar, next to the stamp.
    let badge: String
    /// One line for the top of the project menu: what is on screen and why.
    let detail: String
    /// The same facts, spoken.
    let spoken: String

    init?(_ state: ConnectivityState, now: Date = Date(), calendar: Calendar = .current) {
        guard case .unreachable(_, let reason, let savedFrom) = state else { return nil }
        let saved = savedFrom.map { Self.moment($0, now: now, calendar: calendar) }
        switch reason {
        case .offline:
            badge = "Offline"
            detail = saved.map { "Offline · showing data saved \($0)" }
                ?? "Offline · nothing saved for this screen yet"
        case .serverTrouble:
            badge = "Unreachable"
            detail = saved.map { "PostHog isn't answering · showing data saved \($0)" }
                ?? "PostHog isn't answering right now"
        case .rateLimited(let until):
            badge = "Paused"
            let resume = Self.moment(until, now: now, calendar: calendar)
            detail = "PostHog asked GetHog to slow down · resumes \(resume)"
        }
        spoken = detail.replacingOccurrences(of: " · ", with: ". ")
    }

    /// "at 2:14 PM" today, "yesterday at 2:14 PM", otherwise "on Dec 12".
    static func moment(_ date: Date, now: Date, calendar: Calendar) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return "at \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday at \(time)"
        }
        return "on \(date.formatted(.dateTime.month(.abbreviated).day()))"
    }
}
