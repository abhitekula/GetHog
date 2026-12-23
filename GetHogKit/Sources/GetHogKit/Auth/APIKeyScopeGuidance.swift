/// The least-privilege scope guidance GetHog shows for a personal API key.
///
/// This is deliberately a catalog of the app's current, user-facing contract,
/// not a claim that every PostHog endpoint has been inventoried. Core read
/// scopes unblock the app's main read surfaces. Write scopes remain optional
/// until a person chooses the corresponding action in the app.
public enum APIKeyScopeGuidance {

    public enum Kind: Sendable, Equatable {
        case coreRead
        /// Read access to a screen outside the main ones. Asked for, never
        /// required: a key without it locks only that screen, and an existing
        /// key keeps working unchanged.
        case optionalRead
        case optionalWrite
    }

    /// A live mutation the app actually offers. Every production writer names
    /// one of these cases instead of retaining its own spelling of the scope.
    public enum OptionalWriteAction: String, CaseIterable, Hashable, Sendable {
        case featureFlags
        case alerts
        case annotations
        case errorTracking
        case experiments
        case surveys
        case sharing
        case comments
    }

    /// Write surfaces differ by shell even though they share the same catalog.
    public enum ClientSurface: Sendable {
        case fullClient
        case flagToggleOnly
    }

    public struct Descriptor: Sendable, Equatable, Identifiable {
        public let scope: String
        public let action: String
        public let kind: Kind

        public var id: String { scope }

        init(scope: String, action: String, kind: Kind) {
            self.scope = scope
            self.action = action
            self.kind = kind
        }
    }

    private static let dashboardRead = Descriptor(
        scope: "dashboard:read",
        action: "Read dashboards",
        kind: .coreRead
    )
    private static let insightRead = Descriptor(
        scope: "insight:read",
        action: "Read insights",
        kind: .coreRead
    )
    private static let queryRead = Descriptor(
        scope: "query:read",
        action: "Read events and query-backed surfaces",
        kind: .coreRead
    )
    private static let sessionRecordingRead = Descriptor(
        scope: "session_recording:read",
        action: "Read session recordings and replay",
        kind: .coreRead
    )
    private static let featureFlagRead = Descriptor(
        scope: "feature_flag:read",
        action: "Read feature flags",
        kind: .coreRead
    )
    private static let projectRead = Descriptor(
        scope: "project:read",
        action: "Read the selected project",
        kind: .coreRead
    )
    /// The baseline shown while someone creates a key. It intentionally names
    /// only the read access needed for GetHog's primary surfaces.
    public static let coreReadScopes: [Descriptor] = [
        dashboardRead,
        insightRead,
        queryRead,
        sessionRecordingRead,
        featureFlagRead,
        projectRead,
    ]

    public static let activityLogRead = Descriptor(
        scope: "activity_log:read",
        action: "See who changed what: Activity and flag history",
        kind: .optionalRead
    )
    public static let organizationMemberRead = Descriptor(
        scope: "organization_member:read",
        action: "List the organization's members",
        kind: .optionalRead
    )
    public static let llmPromptRead = Descriptor(
        scope: "llm_prompt:read",
        action: "Read the LLM prompt library",
        kind: .optionalRead
    )
    public static let sharingConfigurationRead = Descriptor(
        scope: "sharing_configuration:read",
        action: "See public links on dashboards, insights and recordings",
        kind: .optionalRead
    )
    public static let commentRead = Descriptor(
        scope: "comment:read",
        action: "Read comments on insights and recordings",
        kind: .optionalRead
    )

    /// Screens beyond the main ones, each locked only on its own without its
    /// scope. Shown beside the core list so a new key can unlock them at once.
    public static let optionalReadScopes: [Descriptor] = [
        activityLogRead,
        organizationMemberRead,
        llmPromptRead,
        sharingConfigurationRead,
        commentRead,
    ]

    /// The descriptor owned by a named live mutation. This switch is the only
    /// production source of write-scope spellings and their customer-facing
    /// action descriptions.
    public static func optionalWriteDescriptor(for action: OptionalWriteAction) -> Descriptor {
        switch action {
        case .featureFlags:
            Descriptor(
                scope: "feature_flag:write",
                action: "Toggle feature flags and change rollouts",
                kind: .optionalWrite
            )
        case .alerts:
            Descriptor(
                scope: "alert:write",
                action: "Create, change, and snooze alerts",
                kind: .optionalWrite
            )
        case .annotations:
            Descriptor(
                scope: "annotation:write",
                action: "Create annotations",
                kind: .optionalWrite
            )
        case .errorTracking:
            Descriptor(
                scope: "error_tracking:write",
                action: "Triage error issues",
                kind: .optionalWrite
            )
        case .experiments:
            Descriptor(
                scope: "experiment:write",
                action: "End, pause, or resume experiments",
                kind: .optionalWrite
            )
        case .surveys:
            Descriptor(
                scope: "survey:write",
                action: "Launch, stop, or resume surveys",
                kind: .optionalWrite
            )
        case .sharing:
            Descriptor(
                scope: "sharing_configuration:write",
                action: "Create and turn off public links",
                kind: .optionalWrite
            )
        case .comments:
            Descriptor(
                scope: "comment:write",
                action: "Post comments on recordings",
                kind: .optionalWrite
            )
        }
    }

    /// Granted only when a person intends to perform one of the actions the
    /// current shell can actually execute. TV and Watch expose a live flag
    /// toggle, but neither exposes rollout editing or the other five writes.
    public static func optionalWriteActions(for surface: ClientSurface) -> [Descriptor] {
        switch surface {
        case .fullClient:
            return OptionalWriteAction.allCases.map(optionalWriteDescriptor(for:))
        case .flagToggleOnly:
            let featureFlags = optionalWriteDescriptor(for: .featureFlags)
            return [Descriptor(
                scope: featureFlags.scope,
                action: "Toggle feature flags",
                kind: featureFlags.kind
            )]
        }
    }

    /// The platform projection Settings consumes. Kept in the catalog so a
    /// shared Settings view cannot accidentally advertise another shell's
    /// capabilities.
    public static var currentPlatformOptionalWriteActions: [Descriptor] {
        #if os(tvOS) || os(watchOS)
        optionalWriteActions(for: .flagToggleOnly)
        #else
        optionalWriteActions(for: .fullClient)
        #endif
    }

    /// The catalog entries a locked read surface can recover with when PostHog
    /// does not name a more specific missing scope.
    public static func requiredReadScopes(for capability: Capability) -> [Descriptor] {
        switch capability {
        case .dashboards: [dashboardRead, insightRead]
        case .events: [queryRead]
        case .sessions, .replay: [sessionRecordingRead]
        case .flags: [featureFlagRead]
        }
    }

    /// The one capability that currently offers a write action directly from
    /// its read surface. Other optional writes are owned by their action
    /// controllers and become relevant only when that action is chosen.
    public static func optionalWriteScope(for capability: Capability) -> Descriptor? {
        capability == .flags ? optionalWriteDescriptor(for: .featureFlags) : nil
    }
}
