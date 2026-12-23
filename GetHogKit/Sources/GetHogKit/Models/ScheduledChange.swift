import Foundation

/// A change PostHog will make to a flag at a set time.
public struct ScheduledFlagChange: Sendable, Decodable, Identifiable, Hashable {
    public let id: Int
    public let recordID: String
    public let operation: Operation
    public let scheduledAt: Date?
    public let executedAt: Date?
    public let failureReason: String?
    public let authorName: String?
    public let recurrence: Recurrence?
    public let endDate: Date?

    public enum Operation: Sendable, Hashable {
        case turnOn
        case turnOff
        case releaseConditions
        case variants
        case other(String)

        public var title: String {
            switch self {
            case .turnOn: "Turn on"
            case .turnOff: "Turn off"
            case .releaseConditions: "Add release conditions"
            case .variants: "Change variants"
            case .other(let raw): raw.replacingOccurrences(of: "_", with: " ").capitalized
            }
        }
    }

    public enum Recurrence: String, Sendable, Hashable, CaseIterable {
        case daily, weekly, monthly, yearly

        public var title: String { rawValue.capitalized }
    }

    enum CodingKeys: String, CodingKey {
        case id, payload
        case recordID = "record_id"
        case scheduledAt = "scheduled_at"
        case executedAt = "executed_at"
        case failureReason = "failure_reason"
        case createdBy = "created_by"
        case isRecurring = "is_recurring"
        case recurrence = "recurrence_interval"
        case endDate = "end_date"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        if let string = (try? c.decodeIfPresent(String.self, forKey: .recordID)) ?? nil {
            recordID = string
        } else {
            recordID = ((try? c.decodeIfPresent(Int.self, forKey: .recordID)) ?? nil).map(String.init) ?? ""
        }
        let payload = (try? c.decodeIfPresent(JSONValue.self, forKey: .payload)) ?? nil
        operation = Self.operation(of: payload)
        scheduledAt = ((try? c.decodeIfPresent(String.self, forKey: .scheduledAt)) ?? nil).flatMap(PostHogDate.parse)
        executedAt = ((try? c.decodeIfPresent(String.self, forKey: .executedAt)) ?? nil).flatMap(PostHogDate.parse)
        failureReason = (try? c.decodeIfPresent(String.self, forKey: .failureReason)) ?? nil
        authorName = c.decodeUserName(forKey: .createdBy)
        let repeats = (try? c.decodeIfPresent(Bool.self, forKey: .isRecurring)) ?? nil ?? false
        recurrence = repeats
            ? ((try? c.decodeIfPresent(String.self, forKey: .recurrence)) ?? nil).flatMap(Recurrence.init)
            : nil
        endDate = ((try? c.decodeIfPresent(String.self, forKey: .endDate)) ?? nil).flatMap(PostHogDate.parse)
    }

    private static func operation(of payload: JSONValue?) -> Operation {
        guard case .object(let object) = payload, case .string(let name) = object["operation"] else {
            return .other("change")
        }
        switch name {
        case "update_status":
            if case .bool(let on) = object["value"] { return on ? .turnOn : .turnOff }
            return .other(name)
        case "add_release_condition": return .releaseConditions
        case "update_variants": return .variants
        default: return .other(name)
        }
    }

    /// Still to happen: not run yet, or a repeating schedule that has not
    /// passed its end date. A failed one-off is not pending; it is a failure.
    public func isPending(now: Date = Date()) -> Bool {
        if failureReason != nil && recurrence == nil { return false }
        if recurrence != nil { return endDate.map { $0 > now } ?? true }
        return executedAt == nil
    }
}

public extension PostHogAPI {

    /// The schedules on one flag. Needs `feature_flag:read`.
    static func scheduledFlagChanges(projectID: Int, flagID: Int) -> Endpoint {
        Endpoint(
            path: "/api/projects/\(projectID)/scheduled_changes/",
            query: [
                URLQueryItem(name: "model_name", value: "FeatureFlag"),
                URLQueryItem(name: "record_id", value: String(flagID)),
                URLQueryItem(name: "limit", value: "50"),
            ],
            category: .crud
        )
    }

    /// Schedules turning a flag on or off. Needs `feature_flag:write`.
    /// Called only after the person has confirmed the time and the effect.
    static func scheduleFlagStatus(
        projectID: Int,
        flagID: Int,
        enable: Bool,
        at date: Date,
        repeating: ScheduledFlagChange.Recurrence? = nil
    ) -> Endpoint? {
        var body: [String: JSONValue] = [
            "record_id": .string(String(flagID)),
            "model_name": .string("FeatureFlag"),
            "payload": .object(["operation": .string("update_status"), "value": .bool(enable)]),
            "scheduled_at": .string(PostHogDate.iso8601(date)),
            "is_recurring": .bool(repeating != nil),
        ]
        if let repeating { body["recurrence_interval"] = .string(repeating.rawValue) }
        guard let data = try? JSONEncoder().encode(JSONValue.object(body)) else { return nil }
        return Endpoint(
            path: "/api/projects/\(projectID)/scheduled_changes/",
            method: "POST",
            body: data,
            category: .crud
        )
    }

    /// Cancels a schedule before it runs. Needs `feature_flag:write`.
    static func deleteScheduledChange(projectID: Int, id: Int) -> Endpoint {
        Endpoint(path: "/api/projects/\(projectID)/scheduled_changes/\(id)/", method: "DELETE", category: .crud)
    }
}
