import Foundation

/// One change PostHog recorded: who did what to which object, and when.
///
/// The same shape serves the project-wide log (`GET /activity_log/`) and each
/// object's own history (`GET /feature_flags/{id}/activity/`), which is why the
/// flag screen and the Activity screen can share rows.
public struct ActivityLogEntry: Sendable, Decodable, Identifiable, Hashable {
    public let id: String
    /// `nil` when PostHog made the change itself, or when the user was deleted.
    public let userName: String?
    /// The verb PostHog stored: `created`, `updated`, `deleted`, and a few
    /// product-specific ones such as `exported`. Kept raw so a new verb still
    /// reads rather than failing to decode.
    public let activity: String
    /// The kind of object: `FeatureFlag`, `Dashboard`, `Insight`, …
    public let scope: String
    public let itemID: String?
    public let itemName: String?
    /// The insight short id, the one an insight link needs; `nil` elsewhere.
    public let shortID: String?
    public let changes: [ActivityChange]
    public let createdAt: Date?
    public let isSystem: Bool

    enum CodingKeys: String, CodingKey {
        case id, user, activity, scope, detail
        case itemID = "item_id"
        case createdAt = "created_at"
        case isSystem = "is_system"
    }

    enum DetailKeys: String, CodingKey {
        case name, changes
        case shortID = "short_id"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        userName = c.decodeUserName(forKey: .user)
        activity = try c.decodeIfPresent(String.self, forKey: .activity) ?? ""
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? ""
        // A number for flags and dashboards, a string for everything with a
        // uuid. Accepting one of the two would drop half the log.
        if let string = (try? c.decodeIfPresent(String.self, forKey: .itemID)) ?? nil {
            itemID = string
        } else if let number = (try? c.decodeIfPresent(Int.self, forKey: .itemID)) ?? nil {
            itemID = String(number)
        } else {
            itemID = nil
        }
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt).flatMap(PostHogDate.parse)
        isSystem = (try? c.decodeIfPresent(Bool.self, forKey: .isSystem)) ?? false

        if let detail = try? c.nestedContainer(keyedBy: DetailKeys.self, forKey: .detail) {
            itemName = (try? detail.decodeIfPresent(String.self, forKey: .name)) ?? nil
            shortID = (try? detail.decodeIfPresent(String.self, forKey: .shortID)) ?? nil
            changes = ((try? detail.decodeIfPresent([ActivityChange].self, forKey: .changes)) ?? nil) ?? []
        } else {
            itemName = nil
            shortID = nil
            changes = []
        }
    }

    /// Who to show. A system change is named as PostHog rather than left blank.
    public var displayActor: String { userName ?? "PostHog" }

    /// The object kind as a person would say it: "flag", "dashboard".
    public var scopeNoun: String {
        switch scope {
        case "FeatureFlag": "flag"
        case "Dashboard": "dashboard"
        case "Insight": "insight"
        case "Experiment": "experiment"
        case "Survey": "survey"
        case "Cohort": "cohort"
        case "Notebook": "notebook"
        case "Annotation": "annotation"
        case "Person": "person"
        case "Action": "action"
        case "EarlyAccessFeature": "early access feature"
        case "ErrorTrackingIssue": "issue"
        case "AlertConfiguration": "alert"
        case "HogFunction": "destination"
        default:
            // `DataWarehouseSavedQuery` → "data warehouse saved query".
            scope.reduce(into: "") { out, char in
                if char.isUppercase, !out.isEmpty { out.append(" ") }
                out.append(char.lowercased())
            }
        }
    }

    /// "updated", "created" — a verb that reads after a name.
    public var verb: String {
        activity.replacingOccurrences(of: "_", with: " ")
    }
}

/// One field a change touched.
public struct ActivityChange: Sendable, Decodable, Hashable {
    public let field: String?
    public let action: String?
    public let before: JSONValue?
    public let after: JSONValue?

    public init(field: String?, action: String?, before: JSONValue?, after: JSONValue?) {
        self.field = field
        self.action = action
        self.before = before
        self.after = after
    }

    enum CodingKeys: String, CodingKey {
        case field, action, before, after
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        field = (try? c.decodeIfPresent(String.self, forKey: .field)) ?? nil
        action = (try? c.decodeIfPresent(String.self, forKey: .action)) ?? nil
        before = (try? c.decodeIfPresent(JSONValue.self, forKey: .before)) ?? nil
        after = (try? c.decodeIfPresent(JSONValue.self, forKey: .after)) ?? nil
    }

    /// "rollout percentage", from `rollout_percentage`.
    public var fieldLabel: String {
        (field ?? "value").replacingOccurrences(of: "_", with: " ")
    }

    /// "20 → 50", "off → on", or nil when either side is a structure that a
    /// line of text can't show honestly (filters, payloads).
    public var summary: String? {
        guard let after = Self.short(after) else { return nil }
        guard let before, before != .null else { return after }
        guard let old = Self.short(before) else { return nil }
        return old == after ? nil : "\(old) → \(after)"
    }

    /// A filter or payload rewrite: something changed that one line can't show.
    public var isStructuralChange: Bool {
        func isStructure(_ value: JSONValue?) -> Bool {
            switch value {
            case .array, .object: true
            default: false
            }
        }
        return (isStructure(before) || isStructure(after)) && before != after
    }

    private static func short(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let s): s.isEmpty ? "empty" : (s.count > 40 ? String(s.prefix(39)) + "…" : s)
        case .number(let n): n.rounded() == n ? String(Int(n)) : String(n)
        case .bool(let b): b ? "on" : "off"
        case .null, nil: "none"
        case .array, .object: nil
        }
    }
}

/// `GET /feature_flags/{id}/activity/` wraps its rows in `total_count`, not
/// the `count` the project-wide log uses.
public struct ActivityPage: Sendable, Decodable {
    public let results: [ActivityLogEntry]
    public let next: String?
    public let totalCount: Int?

    enum CodingKeys: String, CodingKey {
        case results, next, count
        case totalCount = "total_count"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        results = try c.decodeIfPresent([ActivityLogEntry].self, forKey: .results) ?? []
        next = (try? c.decodeIfPresent(String.self, forKey: .next)) ?? nil
        totalCount = ((try? c.decodeIfPresent(Int.self, forKey: .totalCount)) ?? nil)
            ?? ((try? c.decodeIfPresent(Int.self, forKey: .count)) ?? nil)
    }
}

/// When PostHog last refused a project's activity log: a plan without audit
/// logs, or a key without `activity_log:read`. That answer does not change
/// from one launch to the next, so a passive reader (Today's "What changed")
/// stops asking for a day rather than spending a request on every launch to
/// hear it again. The Activity screen still asks, and its success clears it.
public enum ActivityAccessMemory {
    private static func key(_ projectID: Int) -> String { "activity.refusedAt.\(projectID)" }

    public static func record(refusedAt date: Date?, projectID: Int, defaults: UserDefaults = .standard) {
        // Only a change is written. Every write posts
        // `UserDefaults.didChangeNotification`, which the app's preference
        // stores observe; clearing a key that was never set, on each launch's
        // successful read, re-rendered screens mid-scroll for nothing.
        let stored = defaults.object(forKey: key(projectID)) as? Date
        guard stored != date else { return }
        if let date {
            defaults.set(date, forKey: key(projectID))
        } else {
            defaults.removeObject(forKey: key(projectID))
        }
    }

    public static func shouldAsk(projectID: Int, now: Date, defaults: UserDefaults = .standard) -> Bool {
        guard let refused = defaults.object(forKey: key(projectID)) as? Date else { return true }
        return now.timeIntervalSince(refused) > 86_400
    }
}
