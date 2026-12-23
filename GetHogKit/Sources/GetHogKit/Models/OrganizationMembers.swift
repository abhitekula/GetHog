import Foundation

/// Someone in the organization, and how much of it they can change.
public struct OrganizationMember: Sendable, Decodable, Identifiable, Hashable {
    public let id: String
    public let name: String?
    public let email: String?
    public let level: Level
    public let joinedAt: Date?
    public let lastLogin: Date?
    public let isTwoFactorEnabled: Bool

    /// PostHog stores the membership level as a number: 1, 8, 15.
    public enum Level: Int, Sendable, Comparable, CaseIterable {
        case member = 1
        case admin = 8
        case owner = 15

        public var title: String {
            switch self {
            case .member: "Member"
            case .admin: "Admin"
            case .owner: "Owner"
            }
        }

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    enum CodingKeys: String, CodingKey {
        case id, user, level
        case joinedAt = "joined_at"
        case lastLogin = "last_login"
        case isTwoFactorEnabled = "is_2fa_enabled"
    }

    enum UserKeys: String, CodingKey {
        case email
        case firstName = "first_name"
        case lastName = "last_name"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        if let user = try? c.nestedContainer(keyedBy: UserKeys.self, forKey: .user) {
            let first = (try? user.decodeIfPresent(String.self, forKey: .firstName)) ?? nil
            let last = (try? user.decodeIfPresent(String.self, forKey: .lastName)) ?? nil
            let joined = [first, last].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            name = joined.isEmpty ? nil : joined
            email = (try? user.decodeIfPresent(String.self, forKey: .email)) ?? nil
        } else {
            name = nil
            email = nil
        }
        // An unknown level reads as the least privileged one rather than
        // failing the page: claiming less access than someone has is the safe
        // direction to be wrong in.
        level = ((try? c.decodeIfPresent(Int.self, forKey: .level)) ?? nil).flatMap(Level.init) ?? .member
        joinedAt = try c.decodeIfPresent(String.self, forKey: .joinedAt).flatMap(PostHogDate.parse)
        lastLogin = ((try? c.decodeIfPresent(String.self, forKey: .lastLogin)) ?? nil).flatMap(PostHogDate.parse)
        isTwoFactorEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .isTwoFactorEnabled)) ?? false
    }

    public var displayName: String { name ?? email ?? "Unnamed member" }

    /// Owners first, then admins, then by name.
    public static func ordered(_ members: [OrganizationMember]) -> [OrganizationMember] {
        members.sorted {
            ($0.level.rawValue, $1.displayName.lowercased()) > ($1.level.rawValue, $0.displayName.lowercased())
        }
    }
}

/// A role: a named group that access controls grant to.
public struct OrganizationRole: Sendable, Decodable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let memberCount: Int
    public let isDefault: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, members
        case isDefault = "is_default"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Unnamed role"
        // `members` is a list of memberships; only its length is shown.
        memberCount = ((try? c.decodeIfPresent([JSONValue].self, forKey: .members)) ?? nil)?.count ?? 0
        isDefault = (try? c.decodeIfPresent(Bool.self, forKey: .isDefault)) ?? false
    }
}
