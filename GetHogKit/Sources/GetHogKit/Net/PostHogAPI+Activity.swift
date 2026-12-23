import Foundation

public extension PostHogAPI {

    /// The project's activity log, newest first: who changed which flag,
    /// dashboard, insight, experiment or survey.
    ///
    /// Needs `activity_log:read`, which the onboarding list does not ask for;
    /// without it the screen shows its locked state rather than an error.
    /// Cursor paginated — follow `next`.
    ///
    /// - Parameter scopes: object kinds to keep (`FeatureFlag`, `Dashboard`);
    ///   empty means every kind.
    static func activityLog(projectID: Int, scopes: [String] = [], pageSize: Int = 50) -> Endpoint {
        var query = [URLQueryItem(name: "page_size", value: String(pageSize))]
        if !scopes.isEmpty {
            query.append(URLQueryItem(name: "scopes", value: scopes.joined(separator: ",")))
        }
        return Endpoint(path: "/api/projects/\(projectID)/activity_log/", query: query, category: .crud)
    }

    /// One flag's change history, newest first. Needs `activity_log:read`.
    static func featureFlagActivity(projectID: Int, flagID: Int, limit: Int = 20) -> Endpoint {
        Endpoint(
            path: "/api/projects/\(projectID)/feature_flags/\(flagID)/activity/",
            query: [URLQueryItem(name: "limit", value: String(limit))],
            category: .crud
        )
    }
}
