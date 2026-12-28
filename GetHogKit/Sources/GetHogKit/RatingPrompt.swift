import Foundation

/// When GetHog may ask for an App Store rating.
///
/// Only a person who keeps coming back to working data is asked: a day counts
/// once, and only if the visit showed real data with nothing failing. The demo
/// never counts. After asking, nothing counts until the next version, which
/// then needs its own run of good days.
public struct RatingPrompt: Codable, Equatable, Sendable {
    /// Days with a good visit before asking. More than one, so never on a
    /// first launch.
    public static let goodDaysNeeded = 4

    static let storageKey = "ratingPrompt.history"

    /// What one visit looked like once its first screen had loaded.
    public struct Visit: Equatable, Sendable {
        public let isDemo: Bool
        public let showsData: Bool
        public let hasFailure: Bool

        public init(isDemo: Bool, showsData: Bool, hasFailure: Bool) {
            self.isDemo = isDemo
            self.showsData = showsData
            self.hasFailure = hasFailure
        }

        public var isGood: Bool { !isDemo && showsData && !hasFailure }
    }

    public private(set) var goodDays = 0
    public private(set) var lastGoodDay: Date?
    public private(set) var askedVersion: String?

    public init() {}

    /// Counts a visit, and says whether this is the moment to ask. It stays
    /// true for later good visits until `markAsked` is called, so a person who
    /// moved on before the prompt appeared can still be asked another time.
    public mutating func record(
        _ visit: Visit,
        version: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        guard visit.isGood, askedVersion != version else { return false }
        if lastGoodDay.map({ !calendar.isDate($0, inSameDayAs: now) }) ?? true {
            goodDays += 1
            lastGoodDay = now
        }
        return goodDays >= Self.goodDaysNeeded
    }

    public mutating func markAsked(version: String) {
        askedVersion = version
        goodDays = 0
        lastGoodDay = nil
    }

    // MARK: - Storage

    /// The history on this device. An unreadable copy starts over, which can
    /// only delay the prompt.
    public static func load(from defaults: UserDefaults = .standard) -> RatingPrompt {
        defaults.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode(RatingPrompt.self, from: $0) } ?? RatingPrompt()
    }

    public func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
