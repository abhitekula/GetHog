import Foundation
import Observation
import GetHogKit
#if canImport(WidgetKit)
import WidgetKit
#endif

/// The authoritative result of a feature-flag PATCH. Callers that have a UI
/// consume the failure; out-of-process intent hand-off may deliberately ignore
/// it because it has nowhere to present one.
enum FlagWriteOutcome: Equatable, Sendable {
    case changed
    case failed(String)
}

/// The complete namespace in which a numeric feature-flag id is meaningful.
/// Project ids can repeat across US Cloud, EU Cloud, and self-hosted instances,
/// so region is part of the write authority rather than display metadata.
struct FlagWriteScope: Equatable, Sendable {
    let projectID: Int
    let projectRegion: PostHogRegion?
    let authSessionID: UUID
}

/// Session-wide state: who we are, which project we're looking at, and what the
/// current credential is actually allowed to do.
@MainActor
@Observable
final class AppModel {

    enum Phase: Equatable {
        case loading
        case onboarding
        case ready
    }

    /// What the saved credential needs after bootstrap failed. A transient
    /// outage keeps the key and can retry it; a rejected key is removed and
    /// needs replacement.
    enum StoredCredentialRecovery: Equatable {
        case retryable
        case replaceCredential(PostHogRegion)
    }

    private(set) var phase: Phase = .loading {
        didSet {
            // Leaving the session for onboarding ends whatever client was
            // reporting; a stale reconnect loop must not outlive it.
            if phase == .onboarding { resetConnectivity() }
        }
    }

    /// Whether PostHog is answering this session, as the client last saw it.
    ///
    /// Not a gate on `phase`: a session whose saved data can stand in stays
    /// `.ready` while PostHog is out of reach, and screens say what they are
    /// showing instead of the app sending its reader back to the welcome
    /// screen. See `ConnectivityState`.
    private(set) var connectivity: ConnectivityState = .online

    /// Bumped each time PostHog answers again after a stretch of silence, so
    /// screens that painted saved data can quietly reload themselves.
    private(set) var reconnectEpoch = 0

    /// Fences connectivity reports to the client that is currently active: a
    /// signed-out or replaced client can still have a request in flight.
    private var connectivityToken = UUID()
    private var reconnectLoop: Task<Void, Never>?
    /// Stable across relaunches and retries of one saved credential, and
    /// replaced whenever a different key is connected. It is intentionally
    /// non-secret; its only purpose is to make old snapshot write authority
    /// expire without persisting or comparing the bearer key itself.
    private(set) var authSessionID: UUID?
    private(set) var client: PostHogClient?
    private(set) var me: MeResponse?
    private(set) var capabilities: CapabilityReport?
    private(set) var connectionError: String?
    private(set) var storedCredentialRecovery: StoredCredentialRecovery?
    /// The OAuth directory this session authenticated through. Nil for
    /// personal-key sessions — and always nil in builds without a configured
    /// `GetHogOAuthDomain`, where OAuth entry points stay hidden.
    private(set) var oauthDirectory: OAuthDirectory?

    var projects: [Project] = []
    var selectedProject: Project? {
        didSet {
            guard let selectedProject, selectedProject.id != oldValue?.id else { return }
            snapshotPublicationGeneration &+= 1
            if !isRuntimeDemo,
               let published = snapshotStore.loadOrNil(),
               published.projectID != selectedProject.id
                || published.projectRegion != activeRegion {
                clearPublishedProjectData()
            }
            persistSelectedProject(selectedProject.id)
            Task { await refreshCapabilities(reuseRecent: true) }
        }
    }

    // MARK: - Organizations
    //
    // `/api/users/@me/` hydrates the projects of exactly one organization. For
    // everyone in a single organization — which is most people — that is the
    // whole story and nothing below ever costs a request. For everyone else it
    // was a wall: `MeResponse.organizations` was decoded and read by nothing, so
    // a user in two organizations could reach the projects of one and had no way
    // to learn that the others existed.

    /// Every organization the credential can see. One entry is the common case.
    private(set) var organizations: [OrganizationSummary] = []

    /// Which one `projects` currently describes.
    private(set) var selectedOrganizationID: String?

    /// Projects per organization, for the session.
    ///
    /// Kept rather than refetched because the set of projects in an organization
    /// does not change while somebody is looking at a chart, and switching back
    /// and forth to compare two projects is exactly what this control is for —
    /// paying a request each way would make comparing them cost more than
    /// looking at them. The rate-limit budget is organisation-wide and shared
    /// with whatever else the user has integrated.
    private var projectsByOrganization: [String: [Project]] = [:]

    /// True while an organization's projects are being fetched.
    private(set) var isSwitchingOrganization = false

    /// Why the last organization switch did not happen. Nil once acknowledged.
    var organizationError: String?

    /// Whether the organization is worth naming on screen at all.
    ///
    /// One organization is the overwhelmingly common case, and for that user the
    /// organization's name is a constant — printing it in every navigation
    /// subtitle would spend a line of chrome on a word that never changes. The
    /// moment there are two it stops being a constant and starts being the thing
    /// that decides whose numbers these are.
    var isMultiOrganization: Bool { organizations.count > 1 }

    var selectedOrganization: OrganizationSummary? {
        organizations.first { $0.id == selectedOrganizationID }
    }

    /// The scope a personal API key needs before any of this can work.
    ///
    /// Not a `Capability`: there is no screen to gate, and adding a case would
    /// change what onboarding asks every user to tick for a control most of them
    /// will never see.
    static let organizationReadScope = "organization:read"

    let store: any CredentialStoring
    let cache: ResponseCache
    private let governor = RateLimitGovernor()
    private let snapshotStore: SharedSnapshotStore
    private let snapshotRefresher: SnapshotRefreshCoordinator
    private var activeRegion: PostHogRegion?
    /// Changes whenever session state that authorizes snapshot side effects
    /// changes. A publication retains this alongside its full scope and must
    /// still match both after every suspension.
    private var snapshotPublicationGeneration: UInt64 = 0
    /// Lower bound for the cache generation a foreground client may publish
    /// with. Sign-out advances it before crossing to the cache actor; activation
    /// rechecks it after binding so no suspension can publish a stale lease.
    private var requiredResponseCachePublicationGeneration: UInt64?

    private enum SnapshotPublicationAuthority {
        case live(FlagWriteScope)
        case storedCredential(
            projectID: Int,
            projectRegion: PostHogRegion,
            authSessionID: UUID
        )

        var authSessionID: UUID {
            switch self {
            case .live(let scope): scope.authSessionID
            case .storedCredential(_, _, let authSessionID): authSessionID
            }
        }
    }

    private struct SnapshotPublicationContext {
        let generation: UInt64
        let authority: SnapshotPublicationAuthority
    }

    /// The live session scope a snapshot-backed write must still match. A nil
    /// region cannot authorize a write; legacy snapshots deliberately carry
    /// nil and are therefore treated as untrusted by equality with this value.
    var flagWriteScope: FlagWriteScope? {
        guard let project = selectedProject, let activeRegion, let authSessionID else { return nil }
        return FlagWriteScope(
            projectID: project.id,
            projectRegion: activeRegion,
            authSessionID: authSessionID
        )
    }

    /// The transport the model was built with, kept so `signOut()` can restore
    /// it after a runtime demo session swapped it out.
    private let baseTransport: any HTTPTransport
    private var transport: any HTTPTransport

    /// True only for a demo entered from onboarding at runtime, never for a
    /// model *built* around `DemoTransport` (the `-GetHogDemo` launch and the
    /// tests that inject it). The distinction carries the guards below: a
    /// launch-argument demo owns its whole simulator, while a runtime demo runs
    /// on a device whose widget cache and pending intents belong to the user's
    /// real workspace and must survive the visit untouched.
    private(set) var isRuntimeDemo = false

    /// Whether this session is browsing the bundled fictional data, however it
    /// got there.
    var isDemo: Bool { transport is DemoTransport }

    init(
        store: any CredentialStoring = KeychainTokenStore(),
        transport: any HTTPTransport = URLSessionTransport(),
        snapshotStore: SharedSnapshotStore = .shared,
        cache: ResponseCache = ResponseCache()
    ) {
        self.store = store
        self.baseTransport = transport
        self.transport = transport
        self.snapshotStore = snapshotStore
        self.snapshotRefresher = SnapshotRefreshCoordinator(store: snapshotStore)
        self.cache = cache
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        RequestTrace.record("ui bootstrap-start")
        phase = .loading
        connectionError = nil
        storedCredentialRecovery = nil
        guard let storedCredential = try? store.load() else {
            requiredResponseCachePublicationGeneration =
                (requiredResponseCachePublicationGeneration ?? 0) &+ 1
            // A missing credential is an independent privacy boundary. It must
            // request a full clear on every launch because an earlier sign-out
            // may have lost both its response removal and its marker write. One
            // attempt is enough for launch: failure remains non-blocking, while
            // the next credential-absent process repeats the boundary without
            // depending on any in-memory or on-disk obligation.
            _ = await cache.revokeAllPublicationsAndClear()
            // A replacement connection can complete while the cache actor owns
            // the clear turn. Its activation binds against the announced
            // generation; do not overwrite its ready state with onboarding.
            guard authSessionID == nil else { return }
            clearPublishedProjectData()
            phase = .onboarding
            return
        }
        let credential = credentialWithAuthenticationEpoch(storedCredential)
        if credential.isOAuth, OAuthDirectory.resolve() == nil {
            // An OAuth grant with no configured directory cannot refresh:
            // the build holding it was replaced by one naming no callback
            // host. The secret leaves with the session rather than lingering
            // in the Keychain behind an entry point that no longer exists.
            connectionError = "This build isn't set up for PostHog Cloud sign-in."
            storedCredentialRecovery = .replaceCredential(credential.region)
            try? store.clear()
            clearPublishedProjectData()
            phase = .onboarding
            return
        }
        do {
            if credential.isOAuth, let directory = OAuthDirectory.resolve() {
                try await activate(
                    credential: credential,
                    auth: OAuthAuthProvider(
                        credential: credential,
                        directory: directory,
                        store: store,
                        transport: transport
                    ),
                    persistAfterAuthentication: storedCredential.authSessionID == nil,
                    opensOnSavedIdentity: storedCredential.authSessionID != nil
                )
                oauthDirectory = directory
            } else {
                try await activate(
                    credential: credential,
                    persistAfterAuthentication: storedCredential.authSessionID == nil,
                    opensOnSavedIdentity: storedCredential.authSessionID != nil
                )
            }
        } catch {
            let postHogError = error as? PostHogError
            connectionError = postHogError?.localizedDescription ?? error.localizedDescription
            if postHogError == .unauthorized {
                storedCredentialRecovery = .replaceCredential(credential.region)
                // A 401 must not trap every subsequent launch in the same failed
                // bootstrap. The rejected secret does not remain in Keychain.
                try? store.clear()
            } else {
                // Only PostHog's explicit rejection implicates the credential.
                // Network/server faults, rate limits, and even a response this
                // build cannot decode all keep it so Retry can retry rather than
                // making somebody paste the same key again.
                storedCredentialRecovery = .retryable
            }
            clearPublishedProjectData()
            phase = .onboarding
        }
    }

    /// Retries the credential still in the store after a transient bootstrap
    /// failure. A rejected credential was deleted and therefore falls through
    /// to ordinary onboarding rather than looping.
    func retryStoredCredential() async {
        await bootstrap()
    }

    /// Validates a credential and, on success, becomes the active session.
    func connect(key: String, region: PostHogRegion) async throws {
        let credential = StoredCredential(
            key: key,
            region: region,
            authSessionID: UUID()
        )
        try await activate(credential: credential, persistAfterAuthentication: true)
    }

    /// Completes a PostHog Cloud OAuth round trip: exchanges the browser's
    /// code, resolves which Cloud region the grant belongs to, and becomes
    /// the active session exactly the way `connect` does.
    func connectWithOAuth(directory: OAuthDirectory, code: String, verifier: String) async throws {
        let tokens = try await OAuthTokenClient(directory: directory, transport: transport)
            .exchange(code: code, verifier: verifier)
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            // An authorization-code grant without a refresh token cannot
            // survive an access-token expiry — the session would die within
            // the hour with no recovery but another browser round trip.
            throw PostHogError.transport("PostHog's sign-in response carried no refresh token.")
        }
        let region = try await resolveCloudRegion(tokens: tokens, accessToken: tokens.accessToken)
        let credential = StoredCredential(
            key: tokens.accessToken,
            region: region,
            authSessionID: UUID(),
            refreshToken: refreshToken,
            accessTokenExpiry: Date().addingTimeInterval(tokens.expiresIn ?? 3600),
            grantedScopes: tokens.scope.map { $0.split(separator: " ").map(String.init) }
        )
        try await activate(
            credential: credential,
            auth: OAuthAuthProvider(credential: credential, directory: directory, store: store, transport: transport),
            persistAfterAuthentication: true
        )
        oauthDirectory = directory
    }

    /// Which Cloud region honors this grant. The token response usually says
    /// so outright (`posthog_region` / `posthog_base_url`); only when it does
    /// not, this probes instead: a bearer unknown to a region 401s there,
    /// which is exactly the signal. Only a 401 moves to the next candidate —
    /// any other failure (network, rate limit, undecodable) is about the
    /// attempt, not the region, and throws immediately. Both candidates 401ing
    /// means the grant is dead, which is the same `.unauthorized` teardown a
    /// rejected personal key gets.
    ///
    /// The probe authenticates as a personal key on purpose: same `Bearer`
    /// wire format, but no refresh side effects and nothing persisted — the
    /// real provider (with its store writes) is built once, for the winner.
    private func resolveCloudRegion(tokens: OAuthTokenResponse, accessToken: String) async throws -> PostHogRegion {
        if let region = tokens.resolvedRegion {
            return region
        }
        for candidate in [PostHogRegion.usCloud, .euCloud] {
            let probe = PostHogClient(
                auth: PersonalKeyAuthProvider(key: accessToken, region: candidate),
                transport: transport,
                governor: governor
            )
            do {
                let me: MeResponse = try await probe.send(PostHogAPI.me())
                _ = me
                return candidate
            } catch PostHogError.unauthorized {
                continue
            }
        }
        throw PostHogError.unauthorized
    }

    /// Becomes a demo session: the bundled fixtures for a transport, the
    /// literal string "demo" for a credential, and nothing persisted anywhere —
    /// `activate` alone, never `connect`, so the keychain is not touched and
    /// the next launch still lands on onboarding. `signOut()` is the exit.
    func enterDemo() async {
        transport = DemoTransport()
        isRuntimeDemo = true
        do {
            try await activate(credential: StoredCredential(
                key: "demo",
                region: .usCloud,
                authSessionID: UUID()
            ))
        } catch {
            // Unreachable in practice — the fixtures ship in the bundle — but a
            // demo that failed to start must not leave the session wedged
            // between transports.
            transport = baseTransport
            isRuntimeDemo = false
            connectionError = error.localizedDescription
        }
    }

    private func credentialWithAuthenticationEpoch(
        _ credential: StoredCredential
    ) -> StoredCredential {
        guard credential.authSessionID == nil else { return credential }
        return StoredCredential(
            key: credential.key,
            region: credential.region,
            projectID: credential.projectID,
            authSessionID: UUID(),
            refreshToken: credential.refreshToken,
            accessTokenExpiry: credential.accessTokenExpiry,
            grantedScopes: credential.grantedScopes
        )
    }

    private func activate(
        credential: StoredCredential,
        persistAfterAuthentication: Bool = false,
        opensOnSavedIdentity: Bool = false
    ) async throws {
        try await activate(
            credential: credential,
            auth: PersonalKeyAuthProvider(key: credential.key, region: credential.region),
            persistAfterAuthentication: persistAfterAuthentication,
            opensOnSavedIdentity: opensOnSavedIdentity
        )
    }

    /// - Parameter opensOnSavedIdentity: open on the identity this sign-in
    ///   last received, and confirm it with PostHog behind the first screen.
    ///   Only for a credential this device already holds and has used: a
    ///   relaunch then paints saved data at once instead of waiting a round
    ///   trip for `/me`. PostHog refusing the credential afterwards signs out
    ///   exactly as a refusal at launch would.
    private func activate(
        credential: StoredCredential,
        auth: any AuthProvider,
        persistAfterAuthentication: Bool = false,
        opensOnSavedIdentity: Bool = false
    ) async throws {
        let token = UUID()
        let client = PostHogClient(
            auth: auth,
            transport: transport,
            governor: governor,
            responseCache: cache,
            responseCacheNamespace: credential.authSessionID?.uuidString,
            connectivityObserver: { [weak self] state in
                Task { @MainActor in self?.receive(state, token: token) }
            }
        )

        // With a saved identity this succeeds offline too: `send` answers with
        // the last `/me` this credential received, and the session opens on
        // saved data rather than on the welcome screen. Only a first launch
        // with nothing saved still fails here.
        let me: MeResponse
        var confirmsIdentityLater = false
        if opensOnSavedIdentity,
           let saved: (value: MeResponse, savedAt: Date) = await client.savedCopy(PostHogAPI.me()) {
            me = saved.value
            confirmsIdentityLater = true
        } else {
            me = try await client.send(PostHogAPI.me())
        }

        // Invalid authentication never receives cache authority. After `/me`
        // succeeds, bind as close as possible to the non-suspending session
        // publication below. A sign-out announces its next cache generation on
        // the MainActor before advancing the cache actor; if that boundary races
        // this await, discard the stale lease and bind again.
        while true {
            let requiredGeneration = requiredResponseCachePublicationGeneration
            guard let boundGeneration = await client.refreshCachePublicationLease() else {
                break
            }
            guard requiredResponseCachePublicationGeneration == requiredGeneration else {
                continue
            }
            if let requiredGeneration, boundGeneration < requiredGeneration {
                continue
            }
            requiredResponseCachePublicationGeneration = max(
                requiredGeneration ?? boundGeneration,
                boundGeneration
            )
            break
        }

        // Authentication succeeded, so a legacy payload may now be migrated;
        // a brand-new replacement is saved at the same boundary. Persist before
        // any selected-project task can publish the epoch to widgets.
        if persistAfterAuthentication {
            try store.save(credential)
        }

        snapshotPublicationGeneration &+= 1
        self.authSessionID = credential.authSessionID
        if !isRuntimeDemo,
           let published = snapshotStore.loadOrNil(),
           published.authSessionID != credential.authSessionID {
            clearPublishedProjectData()
        }
        self.client = client
        self.activeRegion = credential.region
        self.me = me
        self.projects = me.projects.isEmpty
            ? [me.currentProject].compactMap { $0 }
            : me.projects
        self.organizations = me.allOrganizations
        self.selectedOrganizationID = me.currentOrganizationID
        if let currentOrgID = me.currentOrganizationID {
            // The one organization whose projects arrived free with the identity
            // request. Seeding the cache with it means returning to it later
            // costs nothing.
            projectsByOrganization[currentOrgID] = projects
        }

        let storedID = credential.projectID ?? loadPersistedProjectID()
        self.selectedProject = projects.first { $0.id == storedID }
            ?? me.currentProject
            ?? projects.first

        self.connectionError = nil
        self.storedCredentialRecovery = nil
        self.connectivityToken = token
        self.apply(connectivity: await client.connectivity)
        self.phase = .ready
        RequestTrace.record("ui phase-ready")
        if confirmsIdentityLater {
            Task { await confirmSavedIdentity(client: client, authSessionID: credential.authSessionID) }
        }

        // Restoring the organization comes *after* `.ready`, deliberately. It is
        // the one bootstrap step that can cost a request, and blocking the first
        // screen on it would make launch slower for the single-organization user
        // who can never need it. The projects already on screen belong to the
        // identity response's own organization, so nothing shown before this
        // lands is wrong — it is just not yet the organization the user left off
        // in.
        //
        // Only ever reached when the user has genuinely switched at some point:
        // a stored id equal to the current organization, or absent, does nothing.
        if let storedOrgID = loadPersistedOrganizationID(),
           storedOrgID != me.currentOrganizationID,
           organizations.contains(where: { $0.id == storedOrgID }) {
            await selectOrganization(id: storedOrgID, restoringProjectID: storedID)
        }

        await refreshCapabilities(reuseRecent: true)
        // A snapshot built while PostHog is silent would be saved data under a
        // fresh capture time. The reconnect path publishes once it answers.
        if connectivity.isOnline {
            await publishWidgetSnapshot()
        }
    }

    // MARK: - Connectivity

    private func receive(_ state: ConnectivityState, token: UUID) {
        guard token == connectivityToken else { return }
        apply(connectivity: state)
    }

    private func apply(connectivity state: ConnectivityState) {
        let wasOnline = connectivity.isOnline
        connectivity = state
        if state.isOnline {
            reconnectLoop?.cancel()
            reconnectLoop = nil
            if !wasOnline {
                reconnectEpoch &+= 1
                Task { await publishWidgetSnapshot() }
            }
        } else if reconnectLoop == nil {
            startReconnectLoop()
        }
    }

    /// Asks PostHog for `/me` until it answers, backing off as the silence
    /// lengthens. One request per attempt from the identity budget — the
    /// cheapest call there is — and none at all while the reader is online.
    private func startReconnectLoop() {
        reconnectLoop = Task { [weak self] in
            var delay: Duration = .seconds(10)
            while !Task.isCancelled {
                var wait = delay
                if case .unreachable(_, .rateLimited(let until), _) = self?.connectivity {
                    wait = max(delay, .seconds(max(0, until.timeIntervalSinceNow)))
                }
                try? await Task.sleep(for: wait)
                guard !Task.isCancelled, let self else { return }
                await self.reconnect()
                if self.connectivity.isOnline { return }
                delay = min(delay * 2, .seconds(120))
            }
        }
    }

    /// One live attempt to reach PostHog. Saved stand-ins are refused, so the
    /// answer is a fact about PostHog rather than about the disk.
    func reconnect() async {
        guard let client, !isDemo else { return }
        _ = try? await PostHogClient.$allowsSavedStandIns.withValue(false) {
            let _: MeResponse = try await client.send(PostHogAPI.me())
        }
    }

    private func resetConnectivity() {
        connectivityToken = UUID()
        reconnectLoop?.cancel()
        reconnectLoop = nil
        connectivity = .online
    }

    // MARK: - Switching organization

    /// Moves to another organization, bringing its projects with it.
    ///
    /// Nothing on screen changes until the projects are in hand. That is the
    /// whole shape of this method: an organization with an empty project list is
    /// indistinguishable from an organization whose fetch has not finished, and
    /// this app treats a screen showing the wrong project's numbers as a
    /// correctness bug — so it never shows an in-between state where the
    /// organization has moved and the project has not.
    ///
    /// On failure nothing moves at all and `organizationError` says why. There is
    /// no partial success to roll back, which is the one way this differs from
    /// `FlagToggleController`: a read that failed simply did not happen.
    ///
    /// - Parameter restoringProjectID: which project to land on, when the caller
    ///   knows. Used at launch to restore the exact project the user left; a
    ///   switch made by hand has no such expectation and lands on the first.
    func selectOrganization(id: String, restoringProjectID: Int? = nil) async {
        guard id != selectedOrganizationID || projects.isEmpty else { return }
        guard let organization = organizations.first(where: { $0.id == id }) else { return }
        organizationError = nil

        if let cached = projectsByOrganization[id], !cached.isEmpty {
            adopt(projects: cached, organizationID: id, preferring: restoringProjectID)
            return
        }

        guard let client else { return }
        isSwitchingOrganization = true
        defer { isSwitchingOrganization = false }

        do {
            let page: Page<Project> = try await client.send(
                PostHogAPI.organizationProjects(organizationID: id)
            )
            guard !page.results.isEmpty else {
                organizationError = """
                    \(organization.name) came back with no projects, so nothing was switched. \
                    An organization can genuinely have none; if this one has some, your \
                    personal API key may not be able to see them.
                    """
                return
            }
            projectsByOrganization[id] = page.results
            adopt(projects: page.results, organizationID: id, preferring: restoringProjectID)
        } catch {
            organizationError = switchFailureMessage(for: error, organization: organization)
        }
    }

    /// Swaps in another organization's projects as one step.
    private func adopt(projects newProjects: [Project], organizationID: String, preferring id: Int?) {
        projects = newProjects
        selectedOrganizationID = organizationID
        persistSelectedOrganization(organizationID)
        // `didSet` on `selectedProject` does the rest — persisting it, refreshing
        // capabilities, republishing the widget snapshot and reindexing Spotlight
        // — because moving organization changes every one of those exactly the
        // way moving project does.
        selectedProject = newProjects.first { $0.id == id } ?? newProjects.first
    }

    /// Names the failure in terms of what the user can do about it.
    private func switchFailureMessage(
        for error: any Error,
        organization: OrganizationSummary
    ) -> String {
        guard let posthogError = error as? PostHogError else {
            return "Couldn't switch to \(organization.name). \(error.localizedDescription)"
        }
        switch posthogError {
        case .forbidden:
            // Project-scoped personal keys cannot access organization endpoints;
            // a key without the organization read scope cannot either. Both
            // causes are named because the refusal does not distinguish them,
            // and guessing one would send the user to the wrong setting.
            return """
                Couldn't switch to \(organization.name): PostHog refused the request. \
                A personal API key scoped to specific projects can't read organizations at all, \
                and a key without the \(Self.organizationReadScope) scope can't either. \
                Check both on the key in PostHog, then try again.
                """
        case .unauthorized:
            return "Couldn't switch to \(organization.name): your API key was rejected. Reconnect in Settings."
        default:
            return "Couldn't switch to \(organization.name). \(posthogError.localizedDescription)"
        }
    }

    /// Probes what this key may read.
    ///
    /// `reuseRecent` lets launch and project switches reuse a verdict this
    /// device reached for the same sign-in and project in the last few hours:
    /// four requests that otherwise ran ahead of everything on every launch.
    /// A "Re-check access" button always asks PostHog again.
    func refreshCapabilities(reuseRecent: Bool = false) async {
        guard let client, let scope = flagWriteScope else { return }
        if reuseRecent, let recent = CapabilityMemory.recall(scope: scope) {
            capabilities = recent
            return
        }
        do {
            let report = try await ScopePreflight(client: client)
                .runRequiringValidCredential(projectID: scope.projectID)
            // A project or credential replacement may have completed while the
            // probes were suspended. Its report belongs to the captured epoch,
            // not whichever session happens to be current when it returns.
            guard flagWriteScope == scope else { return }
            capabilities = report
            CapabilityMemory.remember(report, scope: scope)
        } catch PostHogError.unauthorized {
            await invalidateRejectedCredential(ifCurrent: scope)
        } catch {
            // ScopePreflight turns every non-authentication failure into a
            // capability-local `.failed` result. This remains defense-in-depth
            // if a future implementation gains another throwing dependency.
        }
    }

    /// Asks PostHog for the identity a relaunch opened on from its saved copy.
    /// A refusal signs out; a changed answer replaces the saved one.
    private func confirmSavedIdentity(client: PostHogClient, authSessionID: UUID?) async {
        do {
            let fresh: MeResponse = try await client.send(PostHogAPI.me())
            guard self.authSessionID == authSessionID, self.client === client else { return }
            me = fresh
            let freshProjects = fresh.projects.isEmpty ? [fresh.currentProject].compactMap { $0 } : fresh.projects
            if freshProjects.map(\.id) != projects.map(\.id) {
                projects = freshProjects
                if let currentOrgID = fresh.currentOrganizationID {
                    projectsByOrganization[currentOrgID] = freshProjects
                }
                if let selected = selectedProject, !freshProjects.contains(where: { $0.id == selected.id }) {
                    selectedProject = fresh.currentProject ?? freshProjects.first
                }
            }
            organizations = fresh.allOrganizations
        } catch PostHogError.unauthorized {
            guard self.authSessionID == authSessionID, let scope = flagWriteScope else { return }
            await invalidateRejectedCredential(ifCurrent: scope)
        } catch {
            // Offline or failing: the saved identity stays, exactly as an
            // offline launch's stand-in would.
        }
    }

    /// Applies a capability preflight's authentication rejection only while the
    /// exact session that made the request is still current. Internal so both
    /// app test hosts can deterministically exercise the late-response boundary
    /// without holding a live transport request open. `signOut` remains the one
    /// owner of credential, session and customer-data teardown; restoring the
    /// rejection afterward preserves the reconnect reason for onboarding.
    func invalidateRejectedCredential(ifCurrent rejectedScope: FlagWriteScope) async {
        guard flagWriteScope == rejectedScope,
              let region = rejectedScope.projectRegion else { return }
        let didSignOut = await signOut(
            ifCurrentAuthSessionID: rejectedScope.authSessionID
        )
        guard didSignOut else { return }
        connectionError = PostHogError.unauthorized.localizedDescription
        storedCredentialRecovery = .replaceCredential(region)
    }

    // MARK: - Widget snapshot

    /// Publishes the values widgets and Control Center read.
    ///
    /// Foreground publication and out-of-process widget refreshes share the same
    /// coordinator and App Group lease, so they cannot race to publish different
    /// snapshots. Opening the app remains an unconditional refresh.
    @discardableResult
    func publishWidgetSnapshot() async -> Bool {
        defer { reloadBriefingSnapshot() }
        // The widget cache renders the user's real workspace on their home
        // screen. A demo entered from onboarding must not overwrite it with
        // fiction that would outlive the visit; the launch-argument demo keeps
        // publishing, because tests and screenshots own their whole simulator.
        guard !isRuntimeDemo else { return false }
        guard let client,
              let project = selectedProject,
              let activeRegion,
              let scope = flagWriteScope else { return false }
        let context = SnapshotPublicationContext(
            generation: snapshotPublicationGeneration,
            authority: .live(scope)
        )
        return await publish(
            using: client,
            projectID: project.id,
            projectName: project.name,
            projectRegion: activeRegion,
            trigger: .foreground,
            context: context
        )
    }

    /// Revalidates the authority that began a publication. Foreground work must
    /// still belong to the exact session project, host, and credential epoch;
    /// a fresh background process must still have no adopted session and the
    /// same durable credential must remain in the store.
    private func snapshotPublicationIsCurrent(
        _ context: SnapshotPublicationContext
    ) -> Bool {
        guard context.generation == snapshotPublicationGeneration else { return false }
        switch context.authority {
        case .live(let scope):
            guard flagWriteScope == scope,
                  let credential = try? store.load() else { return false }
            return credential.region == scope.projectRegion
                && credential.authSessionID == scope.authSessionID
        case .storedCredential(let projectID, let projectRegion, let authSessionID):
            guard client == nil, self.authSessionID == nil, selectedProject == nil,
                  let credential = try? store.load() else { return false }
            let storedProjectID = IntentDependencies.storedProjectID() ?? credential.projectID
            return credential.region == projectRegion
                && credential.authSessionID == authSessionID
                && (storedProjectID == nil || storedProjectID == projectID)
        }
    }

    /// The fetch itself, decoupled from the session so a background wake can run
    /// it against a client it built for one call without disturbing `phase`,
    /// `selectedProject`, or anything else the UI observes.
    private func publish(
        using client: PostHogClient,
        projectID: Int,
        projectName: String,
        projectRegion: PostHogRegion,
        trigger: SnapshotRefreshTrigger,
        now: Date = Date(),
        context: SnapshotPublicationContext
    ) async -> Bool {
        guard snapshotPublicationIsCurrent(context) else { return false }
        let refreshScope = SnapshotRefreshScope(
            projectID: projectID,
            projectName: projectName,
            region: projectRegion,
            authSessionID: context.authority.authSessionID
        )
        let quickToggleScope = FlagQuickToggle.Scope(
            projectID: projectID,
            region: projectRegion
        )
        let result = await PostHogClient.$allowsSavedStandIns.withValue(false) {
            await snapshotRefresher.refresh(
            trigger: trigger,
            client: client,
            scope: refreshScope,
            now: now,
            quickToggleAllowed: { flagID in
                FlagQuickToggle.isAllowed(flagID: flagID, scope: quickToggleScope)
            },
            isAuthorized: { [weak self] in
                guard let self else { return false }
                return await self.snapshotPublicationIsCurrent(context)
            }
            )
        }

        switch result {
        case .refreshed(_, let pinnedDashboard):
            guard snapshotPublicationIsCurrent(context) else { return false }
            briefingPinnedDashboard = pinnedDashboard
            if let pinnedDashboard {
                QuickActions.recordPinnedDashboard(
                    id: pinnedDashboard.id,
                    title: pinnedDashboard.title,
                    projectID: projectID
                )
                QuickActions.refresh(projectID: projectID)
            }
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            #endif
            return true
        case .current, .coalesced:
            return true
        case .failed, .superseded:
            return false
        }
    }

    // MARK: - Briefing

    /// What the widgets show, read back for the Today screen.
    ///
    /// The same snapshot rather than a second fetch: it is already computed on
    /// every foreground, it costs Today no query budget, and it survives a
    /// launch with no connection. Only a snapshot of *this* session's project,
    /// host and credential is returned — another project's numbers under this
    /// project's name is the misreading the project stamp exists to prevent.
    private(set) var briefingSnapshot: SharedSnapshot?

    /// The dashboard the briefing's metrics were read from, when this session
    /// published them. Lets Today offer the dashboard itself when its tiles
    /// had no computed numbers to lift.
    private(set) var briefingPinnedDashboard: SnapshotPinnedDashboard?

    func reloadBriefingSnapshot() {
        guard let project = selectedProject,
              let snapshot = snapshotStore.loadOrNil(),
              snapshot.projectID == project.id,
              snapshot.projectRegion == nil || snapshot.projectRegion == activeRegion,
              snapshot.authSessionID == nil || snapshot.authSessionID == authSessionID
        else {
            briefingSnapshot = nil
            return
        }
        briefingSnapshot = snapshot
    }

    // MARK: - Background refresh

    /// Whether a background wake is worth scheduling at all.
    var hasStoredCredential: Bool { (try? store.load()) != nil }

    /// When the widgets' data was last written, wherever it was written from.
    ///
    /// The snapshot is its own record of freshness, so the refresh cadence needs
    /// no separate bookkeeping that could disagree with it.
    var lastSnapshotDate: Date? { snapshotStore.loadOrNil()?.capturedAt }

    /// One coalesced refresh for the retained Mac background scheduler.
    ///
    /// A background launch is a fresh process with no session. The last
    /// snapshot identifies the project, so this rebuilds only the scoped API
    /// client needed by the shared coordinator.
    func performBackgroundRefresh(now: Date = Date()) async -> Bool {
        guard !isRuntimeDemo else { return false }
        let previous = snapshotStore.loadOrNil()
        let storedCredential = try? store.load()
        let currentRegion = activeRegion ?? storedCredential?.region
        let currentAuthSessionID = authSessionID ?? storedCredential?.authSessionID
        let storedProjectID = IntentDependencies.storedProjectID()

        // Validate scope before the cadence shortcut. Otherwise a recent US
        // snapshot can survive an EU credential rotation merely because it is
        // not due yet, and every extension keeps rendering the old account.
        if let previous,
           previous.projectRegion != currentRegion
            || previous.authSessionID != currentAuthSessionID {
            clearPublishedProjectData()
            return false
        }

        let selectedProjectID = selectedProject?.id ?? storedProjectID
        let projectChanged = previous.map { previous in
            selectedProjectID.map { $0 != previous.projectID } == true
        } ?? false
        if projectChanged {
            // A Focus filter or intent can change the selection without ever
            // constructing this AppModel. The prior snapshot's timestamp still
            // decides whether this wake may spend requests, but none of its
            // project data may remain visible or be carried into the new scope.
            clearPublishedProjectData()
        }

        guard SnapshotRefreshPolicy.shouldRefresh(
            trigger: .macBackground,
            capturedAt: previous?.capturedAt,
            now: now
        ) else {
            return !projectChanged
        }

        if let client, let selectedProject, let activeRegion, let scope = flagWriteScope {
            let context = SnapshotPublicationContext(
                generation: snapshotPublicationGeneration,
                authority: .live(scope)
            )
            return await publish(
                using: client,
                projectID: selectedProject.id,
                projectName: selectedProject.name,
                projectRegion: activeRegion,
                trigger: .macBackground,
                now: now,
                context: context
            )
        }

        guard let credential = storedCredential,
              let credentialAuthSessionID = credential.authSessionID else { return false }
        // Without a previous snapshot there is no project to refresh and no
        // widget showing anything to correct. Discovering one would cost six
        // requests to learn what the next foreground launch learns for free.
        guard let previous else { return false }
        let projectID = storedProjectID ?? previous.projectID
        let projectName = projectID == previous.projectID
            ? previous.projectName
            : "Project \(projectID)"

        // Built here rather than stored: the wake must not leave a half-started
        // session behind for the next foreground launch to inherit. It shares
        // this model's governor, so background traffic counts against the same
        // budget and shows up in the Settings meter like everything else.
        // Silent refresh only: an expired OAuth grant renews through its
        // refresh token, and a dead one simply fails this wake — there is no
        // browser to re-authorize with out here.
        let auth: any AuthProvider
        if credential.isOAuth, let directory = OAuthDirectory.resolve() {
            auth = OAuthAuthProvider(
                credential: credential,
                directory: directory,
                store: store,
                transport: transport
            )
        } else if credential.isOAuth {
            return false
        } else {
            auth = PersonalKeyAuthProvider(key: credential.key, region: credential.region)
        }
        let client = PostHogClient(
            auth: auth,
            transport: transport,
            governor: governor
        )
        let context = SnapshotPublicationContext(
            generation: snapshotPublicationGeneration,
            authority: .storedCredential(
                projectID: projectID,
                projectRegion: credential.region,
                authSessionID: credentialAuthSessionID
            )
        )
        return await publish(
            using: client,
            projectID: projectID,
            projectName: projectName,
            projectRegion: credential.region,
            trigger: .macBackground,
            now: now,
            context: context
        )
    }

    /// The window the widget's ingestion section is aggregated over.
    ///
    /// The Ingestion screen's own default. Forty-eight hours would be more
    /// current but would miss a problem that started three days ago and never
    /// stopped, and — more importantly — a widget that reported a different
    /// number from the screen it opens would make both of them untrustworthy.
    static let snapshotIngestionWindow = SnapshotRefreshCoordinator.ingestionWindow

    /// The out-of-process widget and menu-bar hand-off owns the same feature-
    /// flag mutation as the on-screen controller. Keep its unnamed-403 fallback
    /// linked to the catalog rather than retaining another scope spelling.
    static var requiredFlagWriteScope: String {
        APIKeyScopeGuidance.optionalWriteDescriptor(for: .featureFlags).scope
    }

    // The tile-to-metric reduction lives in the kit, as
    // `SharedSnapshot.Metric.init?(tile:dashboardID:)`. It was duplicated
    // here, and a rule with two copies is a rule that can disagree with
    // itself — which is what the funnel branch's permanent false decline to
    // the Lock Screen was: a category error fixed in one copy at a time.
    // `AppModelTests`' tile suite now pins the kit initialiser from this
    // side, beside the kit's own "Dashboard tile reduced to a snapshot
    // metric" suite; the funnel rationale travels with the code.

    // MARK: - Intent hand-off

    /// Applies work an out-of-process intent could not finish itself.
    ///
    /// The extension has no keychain access, no rate-limit governor and nowhere
    /// to show a 403, so a flag toggle requested from a widget is recorded and
    /// completed here instead.
    func consumePendingIntentWork() async {
        // A widget-recorded toggle names a flag in the user's real workspace.
        // Consuming it against the demo fixtures would both lose the request
        // and claim it was honored; it stays pending for the real session.
        guard !isRuntimeDemo else { return }
        if let pending = snapshotStore.pendingFlagWrite() {
            snapshotStore.clearPendingFlagWrite()
            guard let projectID = pending.projectID,
                  let projectRegion = pending.projectRegion,
                  let authSessionID = pending.authSessionID else {
                // Records written by an older extension have no authenticated
                // provenance. They remain decodable so an upgrade cannot wedge
                // the hand-off file, but they are deliberately not writeable.
                return
            }
            let quickToggleScope = FlagQuickToggle.Scope(
                projectID: projectID,
                region: projectRegion
            )
            guard FlagQuickToggle.isAllowed(
                flagID: pending.flagID,
                scope: quickToggleScope
            ) else { return }
            let expectedScope = FlagWriteScope(
                projectID: projectID,
                projectRegion: projectRegion,
                authSessionID: authSessionID
            )
            _ = await setFlag(
                id: pending.flagID,
                active: pending.desiredActive,
                expectedScope: expectedScope
            )
        }
    }

    @discardableResult
    func setFlag(id: Int, active: Bool) async -> FlagWriteOutcome {
        guard let scope = flagWriteScope else {
            return .failed("GetHog isn't connected to a project.")
        }
        return await setFlag(id: id, active: active, expectedScope: scope)
    }

    /// Applies a snapshot-originated write only while that snapshot still names
    /// the active project and host. This check runs when the async call enters
    /// the main actor — after any caller-side biometric suspension — so a stale
    /// same-numeric-id flag can never be substituted into the current project.
    @discardableResult
    func setFlag(
        id: Int,
        active: Bool,
        expectedScope: FlagWriteScope
    ) async -> FlagWriteOutcome {
        guard expectedScope.projectRegion != nil, flagWriteScope == expectedScope else {
            return .failed("The project changed before the flag could be updated.")
        }
        guard let client, let project = selectedProject else {
            return .failed("GetHog isn't connected to a project.")
        }
        do {
            _ = try await client.data(
                for: PostHogAPI.setFlagActive(projectID: project.id, flagID: id, active: active)
            )
        } catch {
            if let posthog = error as? PostHogError,
               case .forbidden(let missingScope, let detail) = posthog {
                if oauthDirectory != nil, let missingScope {
                    return .failed(
                        "PostHog refused the flag change: PostHog Cloud sign-in didn't include the \(missingScope) scope. Grant it in Settings, then try again."
                    )
                }
                guard missingScope == nil else {
                    return .failed(error.localizedDescription)
                }
                let said = detail.map { " PostHog said: \($0)" } ?? ""
                if oauthDirectory != nil {
                    return .failed(
                        """
                        PostHog refused the flag change and didn't say which permission was missing.\
                        \(said) If PostHog Cloud sign-in is missing the \(Self.requiredFlagWriteScope) \
                        scope, grant it in Settings; otherwise ask an organization admin to check \
                        your role.
                        """
                    )
                }
                return .failed(
                    """
                    PostHog refused the flag change and didn't say which permission was missing.\
                    \(said) If your key is missing the \(Self.requiredFlagWriteScope) scope, \
                    adding it may fix this; otherwise ask an organization admin to check your role.
                    """
                )
            }
            return .failed(error.localizedDescription)
        }
        await publishWidgetSnapshot()
        return .changed
    }

    func signOut() async {
        let expectedAuthSessionID = authSessionID
        _ = await signOut(ifCurrentAuthSessionID: expectedAuthSessionID)
    }

    /// Tells PostHog the OAuth grant is over, when this session has one.
    /// Personal-key sessions have nothing to revoke: the key itself is deleted
    /// from the Keychain by the teardown below.
    private func revokeOAuthGrant() async {
        guard let directory = oauthDirectory,
              let refreshToken = (try? store.load())?.refreshToken
        else { return }
        try? await OAuthTokenClient(directory: directory, transport: transport)
            .revoke(refreshToken)
    }

    @discardableResult
    private func signOut(ifCurrentAuthSessionID expectedAuthSessionID: UUID?) async -> Bool {
        guard authSessionID == expectedAuthSessionID else { return false }

        // Best-effort and first: once the Keychain entry below is gone there
        // is nothing left to revoke with. Failure changes nothing about the
        // local teardown that follows — the grant dies with the refresh token
        // either way from this device's point of view.
        await revokeOAuthGrant()

        requiredResponseCachePublicationGeneration =
            (requiredResponseCachePublicationGeneration ?? 0) &+ 1

        // ResponseCache advances one instance-wide generation before its first
        // suspension, invalidating the current client and every retained prior
        // credential client. The clear follows in the same actor operation.
        await cache.revokeAllPublicationsAndClear()

        // A replacement may have completed while the cache actor was suspended
        // between revocation and clear. Never apply the older teardown to it.
        // Refreshing its lease also covers the inverse actor ordering, where it
        // captured the generation immediately before this boundary advanced.
        guard authSessionID == expectedAuthSessionID else {
            let replacementAuthSessionID = authSessionID
            let replacementClient = client
            while let replacementClient {
                let requiredGeneration = requiredResponseCachePublicationGeneration
                guard let boundGeneration =
                    await replacementClient.refreshCachePublicationLease() else { break }
                guard authSessionID == replacementAuthSessionID,
                      client === replacementClient else { return false }
                guard requiredResponseCachePublicationGeneration == requiredGeneration else {
                    continue
                }
                if let requiredGeneration, boundGeneration < requiredGeneration {
                    continue
                }
                requiredResponseCachePublicationGeneration = max(
                    requiredGeneration ?? boundGeneration,
                    boundGeneration
                )
                break
            }
            guard authSessionID == replacementAuthSessionID,
                  client === replacementClient else { return false }
            return false
        }

        snapshotPublicationGeneration &+= 1
        let preserveSharedProjectData = isRuntimeDemo
        // Also the exit from a runtime demo: the fixtures must not answer the
        // next connection's requests.
        transport = baseTransport
        isRuntimeDemo = false
        try? store.clear()
        // The retained Mac scheduler must stop with the credential. iOS has no
        // app-owned background scheduler; widgets refresh independently.
        #if os(macOS)
        BackgroundRefresh.cancel()
        #endif
        // Dashboard and flag names are project data — they name a customer's
        // business — and must not survive on the home screen past the credential
        // that could read them. A runtime demo has no credential to revoke and
        // deliberately never took ownership of the real workspace's shared
        // snapshot or pending records, so leaving it must not clear them.
        QuickActions.clear()
        if !preserveSharedProjectData {
            clearPublishedProjectData()
        }
        client = nil
        activeRegion = nil
        oauthDirectory = nil
        authSessionID = nil
        me = nil
        capabilities = nil
        connectionError = nil
        storedCredentialRecovery = nil
        projects = []
        selectedProject = nil
        // Organization names name a customer's business exactly as project names
        // do, and the cached project lists are that customer's data. Neither may
        // outlive the credential that could read them.
        organizations = []
        selectedOrganizationID = nil
        projectsByOrganization = [:]
        organizationError = nil
        UserDefaults.standard.removeObject(forKey: "selectedOrganizationID")
        // Today's chosen insights and snoozed problems name this account's data.
        TodayPreferences.clearAll()
        // Search pins carry object names, so none outlive the session. Spelled
        // out rather than calling `SearchPins`, which not every shell compiles.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("search.pins.") {
            UserDefaults.standard.removeObject(forKey: key)
        }
        CapabilityMemory.clearAll()
        // Saved filters and sort orders name this account's data too (a
        // service, a category, an issue status) and are keyed by its projects.
        SavedViewChoices.shared.clearAll()
        phase = .onboarding
        return true
    }

    private func clearPublishedProjectData() {
        snapshotStore.clearProjectData()
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    // MARK: - Convenience

    var projectID: Int? { selectedProject?.id }

    /// Whether a capability's screen may open.
    ///
    /// Permissive by design, at both levels: no report yet means the preflight
    /// has not run, and a probe that failed means it ran without getting an
    /// answer. Neither is evidence against the key, and only evidence may close
    /// a screen. `CapabilityReport.isAvailable` carries the same rule for the
    /// three-state probe result.
    func isAvailable(_ capability: Capability) -> Bool {
        capabilities?.isAvailable(capability) ?? true
    }

    /// The scope to add, and `nil` whenever there is no denial behind it.
    ///
    /// This used to pattern-match `.locked` here while `isAvailable` compared
    /// against `.available`, so the two disagreed about `.failed`: the screen
    /// locked, this returned `nil`, and the lock then made an unqualified claim
    /// about the user's key with nothing behind it. One implementation now.
    func lockedScope(for capability: Capability) -> String? {
        capabilities?.lockedScope(for: capability)
    }

    /// Why the permission check could not reach a verdict, when it could not.
    func probeFailure(for capability: Capability) -> String? {
        capabilities?.probeFailure(capability)
    }

    /// Deep link into the equivalent page of the web console.
    func webURL(path: String) -> URL? {
        guard let client, let project = selectedProject else { return nil }
        return client.host
            .appendingPathComponent("project/\(project.id)")
            .appendingPathComponent(path)
    }

    /// What happened when a link asked for a particular project.
    enum ProjectSwitch: Equatable, Sendable {
        /// Already looking at it; nothing moved.
        case current
        /// Switched, and the new project's name, so the caller can say which.
        case switched(name: String)
        /// This credential has no such project. Never resolved to anything else.
        case inaccessible
    }

    /// Moves to the project a link named, or refuses.
    ///
    /// The refusal is the point. A link carries a project id, and the id it
    /// carries is routinely not the one on screen — a colleague's link, a link
    /// from a week ago, a link from the other environment. Falling back to the
    /// selected project would render that link's dashboard id against a
    /// *different* project's data: the same numbers-under-the-wrong-name bug the
    /// project switcher sits on every screen to prevent. So an id this key
    /// cannot see stops here and is reported.
    func selectProject(id: Int) -> ProjectSwitch {
        if id == selectedProject?.id { return .current }
        guard let project = projects.first(where: { $0.id == id }) else { return .inaccessible }
        selectedProject = project
        return .switched(name: project.name)
    }

    /// Picks up a project chosen outside the app — by a Focus filter or an
    /// intent — without clobbering the user's choice if it hasn't changed.
    func adoptExternallySelectedProject() {
        guard let id = IntentDependencies.storedProjectID(),
              id != selectedProject?.id,
              let project = projects.first(where: { $0.id == id })
        else { return }
        selectedProject = project
    }

    private func persistSelectedProject(_ id: Int) {
        // Written to both stores: the app reads `.standard`, while intents and
        // widgets run in other processes and can only see the App Group.
        UserDefaults.standard.set(id, forKey: "selectedProjectID")
        IntentDependencies.persistSelectedProject(id)
        Task {
            await publishWidgetSnapshot()
            await SpotlightIndexer.reindexIfStale(projectID: id)
        }
    }

    private func loadPersistedProjectID() -> Int? {
        let id = UserDefaults.standard.integer(forKey: "selectedProjectID")
        return id == 0 ? nil : id
    }

    /// Written to `.standard` alone, unlike the project id.
    ///
    /// The project id also goes to the App Group because widgets and intents run
    /// in other processes and need it. The organization id has no such reader:
    /// nothing outside the app knows what an organization is, and a widget's
    /// project id already identifies its project unambiguously.
    private func persistSelectedOrganization(_ id: String) {
        UserDefaults.standard.set(id, forKey: "selectedOrganizationID")
    }

    private func loadPersistedOrganizationID() -> String? {
        UserDefaults.standard.string(forKey: "selectedOrganizationID")
    }
}
