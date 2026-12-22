import Foundation
import GetHogKit
import Testing

@testable import GetHog

/// Serves a dashboard whose one insight has never been computed, and a
/// computed copy of that insight for the blocking request.
private actor UncomputedDashboardTransport: HTTPTransport {
    private(set) var computeRequests = 0
    private let computeSucceeds: Bool

    init(computeSucceeds: Bool = true) {
        self.computeSucceeds = computeSucceeds
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let body: String
        var status = 200
        if url.path.contains("/insights/") {
            computeRequests += 1
            if computeSucceeds {
                body = DashboardTileComputeTests.computedInsight
            } else {
                status = 503
                body = "{}"
            }
        } else {
            body = DashboardTileComputeTests.uncomputedDashboard
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}

@Suite("Dashboard tile computation")
@MainActor
struct DashboardTileComputeTests {
    private func makeStore(
        _ transport: UncomputedDashboardTransport
    ) async -> (DashboardDetailStore, PostHogClient) {
        let client = PostHogClient(
            auth: PersonalKeyAuthProvider(key: "phx_synthetic", region: .usCloud),
            transport: transport
        )
        let store = DashboardDetailStore()
        await store.load(client: client, projectID: 1, dashboardID: 9_301, refresh: false)
        return (store, client)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition not met before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("a blank tile that comes into view is computed once and drawn")
    func blankVisibleTileIsComputedOnce() async throws {
        let transport = UncomputedDashboardTransport()
        let (store, client) = await makeStore(transport)
        let tile = try #require(store.dashboard?.tiles.first)
        #expect(store.needsCompute(tile))

        store.computeIfNeeded(tileID: tile.id, client: client, projectID: 1)
        #expect(store.presentation(for: tile).isComputing)

        try await waitUntil { !store.computing.contains(tile.id) }
        let presented = store.presentation(for: tile)
        #expect(presented.isComputing == false)
        #expect(presented.computedAt != nil)
        guard case .timeSeries(let series, _) = presented.model else {
            Issue.record("expected the computed series")
            return
        }
        #expect(series.first?.total == 4)

        // Scrolling past it again spends nothing.
        store.computeIfNeeded(tileID: tile.id, client: client, projectID: 1)
        #expect(await transport.computeRequests == 1)
    }

    @Test("a tile computed on an earlier visit is drawn from this device, not computed again")
    func computedTileIsReusedOnTheNextVisit() async throws {
        let transport = UncomputedDashboardTransport()
        let cache = ResponseCache(subdirectory: "DashboardTileComputeTests-\(UUID().uuidString)")
        func client() -> PostHogClient {
            PostHogClient(
                auth: PersonalKeyAuthProvider(key: "phx_synthetic", region: .usCloud),
                transport: transport,
                responseCache: cache,
                responseCacheNamespace: "synthetic-auth-epoch"
            )
        }

        // First visit: PostHog's dashboard read has no result, so the tile is
        // computed.
        let first = DashboardDetailStore()
        let firstClient = client()
        await first.load(client: firstClient, projectID: 1, dashboardID: 9_301, refresh: false)
        let tile = try #require(first.dashboard?.tiles.first)
        first.computeIfNeeded(tileID: tile.id, client: firstClient, projectID: 1)
        try await waitUntil { first.presentation(for: tile).computedAt != nil }
        #expect(await transport.computeRequests == 1)

        // Next visit, a fresh screen and client as after a relaunch: the
        // dashboard read still has no result, and the tile draws at once.
        let second = DashboardDetailStore()
        let secondClient = client()
        await second.load(client: secondClient, projectID: 1, dashboardID: 9_301, refresh: false)
        second.computeIfNeeded(tileID: tile.id, client: secondClient, projectID: 1)
        try await waitUntil { second.presentation(for: tile).computedAt != nil }
        #expect(await transport.computeRequests == 1)

        // Pull-to-refresh asks PostHog again.
        second.recomputeStale(
            visible: [tile.id],
            client: secondClient,
            projectID: 1,
            now: Date().addingTimeInterval(DashboardDetailStore.staleAfter + 60)
        )
        try await waitUntil { !second.computing.contains(tile.id) }
        #expect(await transport.computeRequests == 2)
    }

    @Test("PostHog's own target age decides when a reused tile is computed again")
    func targetAgeRetiresReusedTile() throws {
        func insight(_ extra: String) throws -> Insight {
            try JSONDecoder().decode(Insight.self, from: Data("""
            {"id": 1, "name": "Synthetic", "last_refresh": "2026-02-02T10:00:00Z"\(extra)}
            """.utf8))
        }
        let now = try #require(PostHogDate.parse("2026-02-02T10:30:00Z"))
        let due = try insight(#", "cache_target_age": "2026-02-02T10:15:00Z""#)
        let notYet = try insight(#", "cache_target_age": "2026-02-02T11:00:00Z""#)
        let unstated = try insight("")
        #expect(DashboardDetailStore.isPastTargetAge(due, now: now))
        #expect(!DashboardDetailStore.isPastTargetAge(notYet, now: now))
        #expect(!DashboardDetailStore.isPastTargetAge(unstated, now: now))
    }

    @Test("a failed computation is not retried by scrolling, only by refresh")
    func failedComputeWaitsForRefresh() async throws {
        let transport = UncomputedDashboardTransport(computeSucceeds: false)
        let (store, client) = await makeStore(transport)
        let tile = try #require(store.dashboard?.tiles.first)

        store.computeIfNeeded(tileID: tile.id, client: client, projectID: 1)
        try await waitUntil { !store.computing.contains(tile.id) }
        store.computeIfNeeded(tileID: tile.id, client: client, projectID: 1)
        #expect(await transport.computeRequests == 1)
        #expect(store.presentation(for: tile).isComputing == false)

        store.recomputeStale(visible: [tile.id], client: client, projectID: 1)
        try await waitUntil { !store.computing.contains(tile.id) }
        #expect(await transport.computeRequests == 2)
    }

    @Test("refresh leaves fresh, hidden tiles alone")
    func refreshSkipsHiddenTiles() async throws {
        let transport = UncomputedDashboardTransport()
        let (store, client) = await makeStore(transport)
        store.recomputeStale(visible: [], client: client, projectID: 1)
        #expect(await transport.computeRequests == 0)
    }

    @Test("an overridden date range never triggers a saved-range computation")
    func rangeOverrideSuppressesCompute() async throws {
        let transport = UncomputedDashboardTransport()
        let (store, client) = await makeStore(transport)
        let tile = try #require(store.dashboard?.tiles.first)
        store.range = .week
        #expect(store.needsCompute(tile) == false)
        store.computeIfNeeded(tileID: tile.id, client: client, projectID: 1)
        #expect(await transport.computeRequests == 0)
    }

    nonisolated static let uncomputedDashboard = """
    {
      "id": 9301,
      "name": "Synthetic quiet dashboard",
      "tiles": [
        {
          "id": 9311,
          "insight": {
            "id": 9321,
            "name": "Synthetic signups",
            "query": {"kind":"InsightVizNode","source":{
              "kind":"TrendsQuery","series":[],"dateRange":{"date_from":"-7d"}
            }},
            "result": null
          }
        }
      ]
    }
    """

    nonisolated static let computedInsight = """
    {
      "id": 9321,
      "name": "Synthetic signups",
      "query": {"kind":"InsightVizNode","source":{
        "kind":"TrendsQuery","series":[],"dateRange":{"date_from":"-7d"}
      }},
      "result":[{"label":"Synthetic signups","count":4,
        "data":[1,3],"days":["2026-02-01","2026-02-02"]}],
      "last_refresh": "2026-02-02T10:00:00Z",
      "is_cached": false
    }
    """
}
