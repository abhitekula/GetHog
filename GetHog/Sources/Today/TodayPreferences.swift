import Foundation

/// What Today remembers on this device: snoozes, the numbers a person chose,
/// and when they last looked.
///
/// On this device only, deliberately. A snooze here is "not now, on my phone",
/// and writing it to PostHog would quiet the same alert for the whole team.
/// Every key carries the project, and sign-out removes them all.
struct TodayPreferences {
    static let prefix = "today."
    static let maxNumbers = 4

    let projectID: Int
    var defaults: UserDefaults = .standard

    private func key(_ name: String) -> String { "\(Self.prefix)\(projectID).\(name)" }

    // MARK: Snoozes

    /// Active snoozes by row id, with when each ends.
    var snoozes: [String: Date] {
        let raw = defaults.dictionary(forKey: key("snoozes")) as? [String: Double] ?? [:]
        return raw.mapValues(Date.init(timeIntervalSince1970:))
    }

    func isSnoozed(_ id: String, now: Date = Date()) -> Bool {
        guard let until = snoozes[id] else { return false }
        return until > now
    }

    /// Quiet until the start of tomorrow, local time.
    func snooze(_ id: String, now: Date = Date(), calendar: Calendar = .current) {
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now
        var raw = snoozes.filter { $0.value > now }.mapValues(\.timeIntervalSince1970)
        raw[id] = tomorrow.timeIntervalSince1970
        defaults.set(raw, forKey: key("snoozes"))
    }

    func unsnoozeAll() {
        defaults.removeObject(forKey: key("snoozes"))
    }

    // MARK: Numbers

    /// The insights a person picked, in their order. Empty means "not chosen
    /// yet", and Today suggests instead.
    var numbers: [Int] {
        get { defaults.array(forKey: key("numbers")) as? [Int] ?? [] }
        nonmutating set { defaults.set(Array(newValue.prefix(Self.maxNumbers)), forKey: key("numbers")) }
    }

    // MARK: Last visit

    /// When Today last finished loading, for "since your last visit".
    var lastVisit: Date? {
        get {
            let value = defaults.double(forKey: key("lastVisit"))
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        nonmutating set {
            defaults.set(newValue?.timeIntervalSince1970, forKey: key("lastVisit"))
        }
    }

    /// Removes every project's Today state. Called on sign-out: chosen
    /// insight ids and snoozed problem ids belong to the account that saw them.
    static func clearAll(defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
