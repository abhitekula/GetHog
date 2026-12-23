import Foundation

/// A prompt in PostHog's prompt library, at one version.
///
/// One type for the list (`LLMPromptList`, which adds `prompt_preview`) and
/// the resolved prompt (`LLMPrompt`, which carries the whole payload): every
/// field either may lack is optional.
public struct LLMPrompt: Sendable, Decodable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let version: Int
    public let latestVersion: Int?
    public let versionCount: Int?
    /// Labels pointing at this version, such as `production`.
    public let labels: [String]
    public let preview: String?
    public let payload: JSONValue?
    public let versionDescription: String?
    public let authorName: String?
    public let updatedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id, name, version, labels, prompt
        case latestVersion = "latest_version"
        case versionCount = "version_count"
        case preview = "prompt_preview"
        case versionDescription = "version_description"
        case createdBy = "created_by"
        case updatedAt = "updated_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Untitled prompt"
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? nil ?? 1
        latestVersion = (try? c.decodeIfPresent(Int.self, forKey: .latestVersion)) ?? nil
        versionCount = (try? c.decodeIfPresent(Int.self, forKey: .versionCount)) ?? nil
        labels = ((try? c.decodeIfPresent([String].self, forKey: .labels)) ?? nil) ?? []
        preview = (try? c.decodeIfPresent(String.self, forKey: .preview)) ?? nil
        payload = (try? c.decodeIfPresent(JSONValue.self, forKey: .prompt)) ?? nil
        versionDescription = (try? c.decodeIfPresent(String.self, forKey: .versionDescription)) ?? nil
        authorName = c.decodeUserName(forKey: .createdBy)
        updatedAt = ((try? c.decodeIfPresent(String.self, forKey: .updatedAt)) ?? nil).flatMap(PostHogDate.parse)
    }

    /// Whether a newer version exists than the one shown.
    public var isLatest: Bool { latestVersion.map { version >= $0 } ?? true }

    /// The prompt as a reader sees it: chat messages in order, or one block
    /// of text. A payload that is neither is shown as JSON, never dropped.
    public var parts: [PromptPart] { PromptPart.parts(of: payload) }
}

/// One block of a prompt: a chat message with its role, or plain text.
public struct PromptPart: Sendable, Hashable, Identifiable {
    public let id: Int
    /// `system`, `user`, `assistant`; nil for a plain template.
    public let role: String?
    public let text: String

    static func parts(of payload: JSONValue?) -> [PromptPart] {
        switch payload {
        case .string(let text):
            return [PromptPart(id: 0, role: nil, text: text)]
        case .array(let items):
            let messages: [PromptPart] = items.enumerated().compactMap { index, item in
                guard case .object(let message) = item else { return nil }
                let role: String? = if case .string(let r) = message["role"] { r } else { nil }
                return PromptPart(id: index, role: role, text: Self.text(of: message["content"]))
            }
            if messages.count == items.count { return messages }
            return [PromptPart(id: 0, role: nil, text: Self.text(of: payload))]
        case nil, .null:
            return []
        default:
            return [PromptPart(id: 0, role: nil, text: Self.text(of: payload))]
        }
    }

    /// Content as text: a string as is, content blocks joined, anything else
    /// as JSON.
    private static func text(of value: JSONValue?) -> String {
        switch value {
        case .string(let s): return s
        case .array(let blocks):
            let texts = blocks.compactMap { block -> String? in
                if case .object(let o) = block, case .string(let t) = o["text"] { return t }
                if case .string(let s) = block { return s }
                return nil
            }
            if texts.count == blocks.count { return texts.joined(separator: "\n\n") }
            return json(value)
        case nil, .null: return ""
        default: return json(value)
        }
    }

    private static func json(_ value: JSONValue?) -> String {
        guard let value,
              let data = try? JSONEncoder.sortedPretty.encode(value),
              let text = String(data: data, encoding: .utf8)
        else { return "" }
        return text
    }
}

private extension JSONEncoder {
    static var sortedPretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

/// One saved version of a prompt.
public struct LLMPromptVersion: Sendable, Decodable, Identifiable, Hashable {
    public let id: String
    public let version: Int
    public let note: String?
    public let authorName: String?
    public let createdAt: Date?
    public let labels: [String]

    enum CodingKeys: String, CodingKey {
        case id, version, labels
        case note = "version_description"
        case createdBy = "created_by"
        case createdAt = "created_at"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? nil ?? 0
        note = (try? c.decodeIfPresent(String.self, forKey: .note)) ?? nil
        authorName = c.decodeUserName(forKey: .createdBy)
        createdAt = ((try? c.decodeIfPresent(String.self, forKey: .createdAt)) ?? nil).flatMap(PostHogDate.parse)
        labels = ((try? c.decodeIfPresent([String].self, forKey: .labels)) ?? nil) ?? []
    }
}

/// `GET /llm_prompts/resolve/name/{name}/`: the prompt and its versions.
public struct LLMPromptResolution: Sendable, Decodable {
    public let prompt: LLMPrompt
    public let versions: [LLMPromptVersion]
    public let hasMore: Bool

    enum CodingKeys: String, CodingKey {
        case prompt, versions
        case hasMore = "has_more"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        prompt = try c.decode(LLMPrompt.self, forKey: .prompt)
        versions = ((try? c.decodeIfPresent([LLMPromptVersion].self, forKey: .versions)) ?? nil) ?? []
        hasMore = ((try? c.decodeIfPresent(Bool.self, forKey: .hasMore)) ?? nil) ?? false
    }
}
