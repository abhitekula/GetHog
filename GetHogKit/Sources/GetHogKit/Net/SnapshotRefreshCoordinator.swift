import Foundation

public struct SnapshotPinnedDashboard: Sendable, Equatable {
    public let id: Int
    public let title: String

    public init(id: Int, title: String) {
        self.id = id
        self.title = title
    }
}

public enum SnapshotRefreshFailure: String, Codable, Sendable, Equatable {
    case offline
    case unauthorized
    case forbidden
    case unavailable
    case expired
}

public enum SnapshotRefreshResult: Sendable, Equatable {
    case refreshed(SharedSnapshot, pinnedDashboard: SnapshotPinnedDashboard?)
    case current(SharedSnapshot?)
    case coalesced(SharedSnapshot)
    case failed(SnapshotRefreshFailure, retained: SharedSnapshot?)
    case superseded
}

public struct SnapshotRefreshCoordinator: Sendable {
    public static let ingestionWindow: IngestionWarningWindow = .sevenDays

    public let store: SharedSnapshotStore
    public let leases: SnapshotRefreshLeaseStore

    public init(store: SharedSnapshotStore) {
        self.store = store
        self.leases = SnapshotRefreshLeaseStore(directory: store.directory)
    }

    public func refresh(
        trigger: SnapshotRefreshTrigger,
        client: PostHogClient,
        scope: SnapshotRefreshScope,
        now: Date = Date(),
        quickToggleAllowed: @escaping @Sendable (Int) -> Bool,
        isAuthorized: @escaping @Sendable () async -> Bool
    ) async -> SnapshotRefreshResult {
        var previous = store.loadOrNil()
        if let existing = previous,
           existing.projectID != scope.projectID
            || existing.projectRegion != scope.region
            || existing.authSessionID != scope.authSessionID {
            store.clearProjectData()
            previous = nil
        }

        guard SnapshotRefreshPolicy.shouldRefresh(
            trigger: trigger,
            capturedAt: previous?.capturedAt,
            now: now
        ) else {
            return .current(previous)
        }
        guard await isAuthorized() else { return .superseded }

        guard let lease = leases.acquire(scope: scope, trigger: trigger, now: now) else {
            if trigger == .manualWidget || trigger == .foreground {
                return await waitForMatchingRefresh(previous: previous, scope: scope)
            }
            return .current(previous)
        }
        defer { leases.release(token: lease.token) }

        // The four reads are independent, so they go out together: one
        // round trip instead of five in a row. Measured on launch, the widget
        // snapshot (and Today, which waits for it) arrived about half a second
        // sooner. The rate-limit governor still decides how many run at once.
        let projectID = scope.projectID
        async let dashboardPart = Self.fetchPinnedMetrics(client: client, projectID: projectID)
        async let flagsPart = Self.attempt {
            let page: Page<FeatureFlag> = try await client.send(
                PostHogAPI.featureFlags(projectID: projectID, limit: 100)
            )
            return page
        }
        async let ingestionPart = Self.attempt {
            let data = try await client.data(
                for: PostHogAPI.ingestionWarnings(projectID: projectID, window: Self.ingestionWindow)
            )
            return try IngestionWarning.decodeList(from: data)
        }
        let quotaDue = SharedSnapshot.QuotaDigest.isDue(previous: previous?.quota, now: now)
        async let quotaPart: Result<QuotaLimits, Error>? = quotaDue
            ? Self.attempt {
                let limits: QuotaLimits = try await client.send(PostHogAPI.quotaLimits(projectID: projectID))
                return limits
            }
            : nil

        let dashboards = await dashboardPart
        let flagsResult = await flagsPart
        let ingestionResult = await ingestionPart
        let quotaResult = await quotaPart
        guard await isAuthorized() else { return .superseded }

        // Failures are reported in the order the reads used to run.
        var firstFailure: SnapshotRefreshFailure? = dashboards.failure
        var reachedTheAPI = dashboards.reachedTheAPI
        let metrics = dashboards.metrics
        let metricSource = dashboards.metricSource
        let pinnedDashboard = dashboards.pinnedDashboard

        var flags: [SharedSnapshot.Flag] = []
        switch flagsResult {
        case .success(let page):
            flags = page.results
                .filter { !$0.deleted && !$0.archived }
                .map {
                    SharedSnapshot.Flag(
                        id: $0.id,
                        key: $0.key,
                        active: $0.active,
                        quickToggleAllowed: quickToggleAllowed($0.id)
                    )
                }
            reachedTheAPI = true
        case .failure(let error):
            firstFailure = firstFailure ?? Self.failure(from: error)
        }

        var ingestion = previous?.ingestion
        switch ingestionResult {
        case .success(let warnings):
            ingestion = SharedSnapshot.IngestionDigest(
                warnings: warnings,
                window: Self.ingestionWindow,
                capturedAt: now
            )
            reachedTheAPI = true
        case .failure(let error):
            firstFailure = firstFailure ?? Self.failure(from: error)
        }

        var quota = previous?.quota
        switch quotaResult {
        case .success(let limits)?:
            quota = SharedSnapshot.QuotaDigest(limits, capturedAt: now)
            reachedTheAPI = true
        case .failure(let error)?:
            firstFailure = firstFailure ?? Self.failure(from: error)
        case nil:
            break
        }

        guard reachedTheAPI else {
            let failure = firstFailure ?? .unavailable
            recordStatus(at: now, failure: failure)
            return .failed(failure, retained: previous)
        }
        guard await isAuthorized() else { return .superseded }

        let refreshed = SharedSnapshot(
            projectID: scope.projectID,
            projectName: scope.projectName,
            metrics: metrics,
            metricSource: metricSource,
            flags: flags,
            ingestion: ingestion,
            quota: quota,
            projectRegion: scope.region,
            authSessionID: scope.authSessionID,
            capturedAt: now
        )
        do {
            try store.write(refreshed)
        } catch {
            recordStatus(at: now, failure: .unavailable)
            return .failed(.unavailable, retained: previous)
        }
        recordStatus(at: now, failure: nil)
        return .refreshed(refreshed, pinnedDashboard: pinnedDashboard)
    }

    private func waitForMatchingRefresh(
        previous: SharedSnapshot?,
        scope: SnapshotRefreshScope
    ) async -> SnapshotRefreshResult {
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(250))
            guard leases.current() == nil else { continue }
            if let snapshot = store.loadOrNil(),
               snapshot.projectID == scope.projectID,
               snapshot.projectRegion == scope.region,
               snapshot.authSessionID == scope.authSessionID,
               snapshot.capturedAt != previous?.capturedAt {
                return .coalesced(snapshot)
            }
            return .failed(.expired, retained: previous)
        }
        return .failed(.expired, retained: previous)
    }

    private static func attempt<T: Sendable>(
        _ body: @Sendable () async throws -> T
    ) async -> Result<T, Error> {
        do { return .success(try await body()) } catch { return .failure(error) }
    }

    private struct PinnedMetrics: Sendable {
        var metrics: [SharedSnapshot.Metric] = []
        var metricSource: SharedSnapshot.MetricSource = .unknown
        var pinnedDashboard: SnapshotPinnedDashboard?
        var reachedTheAPI = false
        var failure: SnapshotRefreshFailure?
    }

    /// The dashboard list, then the pinned dashboard's tiles: the one pair of
    /// reads that has to run in order.
    private static func fetchPinnedMetrics(client: PostHogClient, projectID: Int) async -> PinnedMetrics {
        var part = PinnedMetrics()
        let summaries: Page<DashboardSummary>
        do {
            // The same page the Dashboards tab reads, so the two share one request
            // and one saved copy instead of fetching the list twice at launch.
            summaries = try await client.send(PostHogAPI.dashboards(projectID: projectID))
            part.reachedTheAPI = true
        } catch {
            part.failure = failure(from: error)
            return part
        }
        let pinned = summaries.results.first(where: \.pinned)
        if let pinned {
            part.pinnedDashboard = SnapshotPinnedDashboard(id: pinned.id, title: pinned.title)
        }
        guard let dashboardSummary = pinned ?? summaries.results.first else { return part }
        part.metricSource = pinned == nil ? .deterministicFallback : .pinnedDashboard
        do {
            let dashboard: Dashboard = try await client.send(
                PostHogAPI.dashboard(projectID: projectID, dashboardID: dashboardSummary.id)
            )
            part.metrics = dashboard.tiles.compactMap {
                SharedSnapshot.Metric(tile: $0, dashboardID: dashboardSummary.id)
            }
        } catch {
            part.failure = failure(from: error)
        }
        return part
    }

    private static func failure(from error: any Error) -> SnapshotRefreshFailure {
        guard let postHog = error as? PostHogError else { return .unavailable }
        switch postHog {
        case .network, .transport:
            return .offline
        case .unauthorized:
            return .unauthorized
        case .forbidden, .accessDenied:
            return .forbidden
        default:
            return .unavailable
        }
    }

    private func recordStatus(at date: Date, failure: SnapshotRefreshFailure?) {
        try? store.writeSnapshotRefreshStatus(SnapshotRefreshStatus(
            attemptedAt: date,
            failure: failure
        ))
    }
}
