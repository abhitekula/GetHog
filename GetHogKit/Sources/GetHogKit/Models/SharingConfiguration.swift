import Foundation

/// Whether a dashboard, insight or recording has a public link, and its token.
public struct SharingConfiguration: Sendable, Decodable, Hashable {
    public let enabled: Bool
    public let accessToken: String?
    public let passwordRequired: Bool
    public let expiresAt: Date?

    public init(enabled: Bool, accessToken: String?, passwordRequired: Bool = false, expiresAt: Date? = nil) {
        self.enabled = enabled
        self.accessToken = accessToken
        self.passwordRequired = passwordRequired
        self.expiresAt = expiresAt
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case accessToken = "access_token"
        case passwordRequired = "password_required"
        case expiresAt = "link_expires_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil ?? false
        accessToken = (try? c.decodeIfPresent(String.self, forKey: .accessToken)) ?? nil
        passwordRequired = (try? c.decodeIfPresent(Bool.self, forKey: .passwordRequired)) ?? nil ?? false
        expiresAt = ((try? c.decodeIfPresent(String.self, forKey: .expiresAt)) ?? nil).flatMap(PostHogDate.parse)
    }

    /// The public page, on the same host as the project.
    public func url(host: URL) -> URL? {
        guard enabled, let accessToken, !accessToken.isEmpty else { return nil }
        return host.appendingPathComponent("shared").appendingPathComponent(accessToken)
    }

    /// The GET answers with a one-element array; the PATCH with the object.
    /// Accepts either, so neither shape silently reads as "not shared".
    public static func decode(_ data: Data) throws -> SharingConfiguration {
        if let list = try? JSONDecoder().decode([SharingConfiguration].self, from: data) {
            return list.first ?? SharingConfiguration(enabled: false, accessToken: nil)
        }
        return try JSONDecoder().decode(SharingConfiguration.self, from: data)
    }
}

/// What a share link is for.
public enum SharingTarget: Sendable, Hashable {
    case dashboard(Int)
    case insight(Int)
    case recording(String)

    func path(projectID: Int) -> String {
        switch self {
        case .dashboard(let id): "/api/projects/\(projectID)/dashboards/\(id)/sharing/"
        case .insight(let id): "/api/projects/\(projectID)/insights/\(id)/sharing/"
        case .recording(let id): "/api/projects/\(projectID)/session_recordings/\(id)/sharing/"
        }
    }

    /// "dashboard", "insight", "recording" — for sentences.
    public var noun: String {
        switch self {
        case .dashboard: "dashboard"
        case .insight: "insight"
        case .recording: "recording"
        }
    }
}

public extension PostHogAPI {

    /// Whether `target` has a public link. Needs `sharing_configuration:read`.
    static func sharing(projectID: Int, target: SharingTarget) -> Endpoint {
        Endpoint(path: target.path(projectID: projectID), category: .crud)
    }

    /// Turns the public link on or off. Needs `sharing_configuration:write`.
    ///
    /// PostHog's published schema lists only GET on this path; PATCH is how
    /// PostHog's own web app turns a link on and off. Called only after the
    /// person has confirmed, from the share sheet.
    static func setSharing(projectID: Int, target: SharingTarget, enabled: Bool) -> Endpoint? {
        guard let body = try? JSONEncoder().encode(JSONValue.object(["enabled": .bool(enabled)])) else { return nil }
        return Endpoint(path: target.path(projectID: projectID), method: "PATCH", body: body, category: .crud)
    }
}
