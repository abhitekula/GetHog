import Foundation

public extension PostHogAPI {

    /// The project's prompt library, latest version of each prompt.
    /// Needs `llm_prompt:read`, which onboarding does not ask for.
    static func llmPrompts(projectID: Int, limit: Int = 100) -> Endpoint {
        Endpoint(
            path: "/api/projects/\(projectID)/llm_prompts/",
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "order_by", value: "-updated_at"),
            ],
            category: .crud
        )
    }

    /// One prompt with its version list; `version` picks an older one.
    static func llmPromptResolution(projectID: Int, name: String, version: Int? = nil) -> Endpoint {
        // A prompt name is free text, so it is escaped as one path segment.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let segment = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? name
        var query = [URLQueryItem(name: "limit", value: "50")]
        if let version { query.append(URLQueryItem(name: "version", value: String(version))) }
        return Endpoint(
            path: "/api/projects/\(projectID)/llm_prompts/resolve/name/\(segment)/",
            query: query,
            category: .crud
        )
    }
}
