import Foundation
import GetHogKit

@MainActor
struct SessionsPreferences {
    struct Value: Equatable, Sendable {
        var filterTestAccounts: Bool
        var playableOnly: Bool
        var order: SessionRecordingFilter.Order
        /// Relative, as the sheet offers it: "Last 7 days" reopens as the last
        /// seven days from now, never as the dates it covered when chosen.
        var dateWindow: SessionRecordingFilter.DateWindow
        var signal: SessionRecordingFilter.Signal?
        var minimumDuration: Double?
        var durationMetric: SessionRecordingFilter.DurationMetric
        var durationComparison: SessionRecordingFilter.DurationComparison

        init(
            filterTestAccounts: Bool = false,
            playableOnly: Bool = false,
            order: SessionRecordingFilter.Order = .startTime,
            dateWindow: SessionRecordingFilter.DateWindow = .allTime,
            signal: SessionRecordingFilter.Signal? = nil,
            minimumDuration: Double? = nil,
            durationMetric: SessionRecordingFilter.DurationMetric = .total,
            durationComparison: SessionRecordingFilter.DurationComparison = .atLeast
        ) {
            self.filterTestAccounts = filterTestAccounts
            self.playableOnly = playableOnly
            self.order = order
            self.dateWindow = dateWindow
            self.signal = signal
            self.minimumDuration = minimumDuration
            self.durationMetric = durationMetric
            self.durationComparison = durationComparison
        }

        /// The sheet's own controls. The person and URL searches are typed text
        /// and are not kept; a playlist's clauses and pinned ids belong to the
        /// playlist and are not kept either.
        init(filter: SessionRecordingFilter) {
            self.init(
                filterTestAccounts: filter.filterTestAccounts,
                playableOnly: filter.source == .web,
                order: filter.order,
                dateWindow: filter.dateWindow,
                signal: filter.signal,
                minimumDuration: filter.minimumDuration,
                durationMetric: filter.durationMetric,
                durationComparison: filter.durationComparison
            )
        }

        func apply(to filter: inout SessionRecordingFilter) {
            filter.filterTestAccounts = filterTestAccounts
            filter.source = playableOnly ? .web : nil
            filter.order = order
            filter.dateWindow = dateWindow
            filter.signal = signal
            filter.minimumDuration = minimumDuration
            filter.durationMetric = durationMetric
            filter.durationComparison = durationComparison
        }
    }

    /// Every field optional and every enum a raw string, so a value written by
    /// an older or newer build reads back field by field: what this build
    /// does not recognise falls back to its default instead of losing the rest.
    private struct StoredValue: Codable {
        var filterTestAccounts: Bool?
        var playableOnly: Bool?
        var order: String?
        var dateWindow: String?
        var signal: String?
        var minimumDuration: Double?
        var durationMetric: String?
        var durationComparison: String?
    }

    static let keyPrefix = "sessions.preferences.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func defaultsKey(for scope: ProjectPreferenceScope) -> String {
        "\(keyPrefix).\(scope.storageKeyComponent)"
    }

    func value(for scope: ProjectPreferenceScope) -> Value {
        guard let data = defaults.data(forKey: Self.defaultsKey(for: scope)),
              let stored = try? JSONDecoder().decode(StoredValue.self, from: data)
        else { return Value() }

        return Value(
            filterTestAccounts: stored.filterTestAccounts ?? false,
            playableOnly: stored.playableOnly ?? false,
            order: stored.order.flatMap(SessionRecordingFilter.Order.init(rawValue:))
                ?? .startTime,
            dateWindow: stored.dateWindow.flatMap(SessionRecordingFilter.DateWindow.init(rawValue:))
                ?? .allTime,
            signal: stored.signal.flatMap(SessionRecordingFilter.Signal.init(rawValue:)),
            minimumDuration: stored.minimumDuration.flatMap { $0 > 0 ? $0 : nil },
            durationMetric: stored.durationMetric
                .flatMap(SessionRecordingFilter.DurationMetric.init(rawValue:)) ?? .total,
            durationComparison: stored.durationComparison
                .flatMap(SessionRecordingFilter.DurationComparison.init(rawValue:)) ?? .atLeast
        )
    }

    func set(_ value: Value, for scope: ProjectPreferenceScope) {
        let stored = StoredValue(
            filterTestAccounts: value.filterTestAccounts,
            playableOnly: value.playableOnly,
            order: value.order.rawValue,
            dateWindow: value.dateWindow.rawValue,
            signal: value.signal?.rawValue,
            minimumDuration: value.minimumDuration,
            durationMetric: value.durationMetric.rawValue,
            durationComparison: value.durationComparison.rawValue
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        defaults.set(data, forKey: Self.defaultsKey(for: scope))
    }
}
