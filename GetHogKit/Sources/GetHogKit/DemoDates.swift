import Foundation

/// Moves a demo file's dates so that its last day reads as yesterday.
///
/// The files are written in January 2026. Served as they are, every demo screen
/// would call its data months old. Whole days are added, so times and the gaps
/// between dates stay as written, and yesterday rather than today keeps the
/// latest row out of the future.
public enum DemoDates {
    /// Files that describe the same objects move together even where one of
    /// them ends earlier.
    private static let sharedLastDays = ["experiment": "2026-01-31"]

    private static let day: TimeInterval = 86_400
    private static let dayStyle = Date.ISO8601FormatStyle().year().month().day()
    /// The date part of any 2026 date or timestamp.
    private static let dayPattern = "(?<![0-9-])2026-[0-9]{2}-[0-9]{2}(?![0-9])"
    /// The same months as replay milliseconds.
    private static let millisecondPattern = "(?<![0-9.])17[67][0-9]{10}(?![0-9.])"

    public static func moved(_ data: Data, file: String, now: Date = Date()) -> Data {
        guard let expression = try? NSRegularExpression(pattern: "\(dayPattern)|\(millisecondPattern)"),
              let text = String(data: data, encoding: .utf8)
        else { return data }

        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text) }
            .compactMap { range in date(text[range]).map { (range, $0) } }
        let shared = sharedLastDays.first { file.hasPrefix($0.key) }.flatMap { date($0.value[...]) }
        guard let last = matches.map(\.1).max().map({ max($0, shared ?? $0) }) else { return data }

        let shift = startOfDay(now) - startOfDay(last) - day
        guard shift > 0 else { return data }

        var moved = ""
        var end = text.startIndex
        for (range, date) in matches {
            moved += text[end..<range.lowerBound]
            let date = date.addingTimeInterval(shift)
            moved += text[range].contains("-")
                ? date.formatted(dayStyle)
                : String(Int64((date.timeIntervalSince1970 * 1_000).rounded()))
            end = range.upperBound
        }
        moved += text[end...]
        return Data(moved.utf8)
    }

    private static func date(_ text: Substring) -> Date? {
        if text.contains("-") { return try? Date(String(text), strategy: dayStyle) }
        return Double(text).map { Date(timeIntervalSince1970: $0 / 1_000) }
    }

    private static func startOfDay(_ date: Date) -> TimeInterval {
        (date.timeIntervalSince1970 / day).rounded(.down) * day
    }
}
