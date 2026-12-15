import Foundation
import GetHogKit
import Testing

@testable import GetHog

/// Answers every request with a synthetic identity, or fails every request as
/// if the device had no connection — switchable mid-test.
private actor TogglingTransport: HTTPTransport {
    private var online: Bool

    init(online: Bool) {
        self.online = online
    }

    func setOnline(_ value: Bool) {
        online = value
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard online else {
            throw PostHogError.network(
                code: NSURLErrorNotConnectedToInternet,
                description: "The Internet connection appears to be offline."
            )
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (Data(connectivityMeJSON.utf8), response)
    }
}

private let connectivityMeJSON = """
{"email":"synthetic@example.com","first_name":"Synthetic","distinct_id":"d-synthetic",
 "team":{"id":4201,"name":"Synthetic Prod","api_token":"phc_synthetic","timezone":"UTC"},
 "organization":{"id":"org-synthetic","name":"Synthetic Org",
   "teams":[{"id":4201,"name":"Synthetic Prod","api_token":"phc_synthetic","timezone":"UTC"}]},
 "organizations":[{"id":"org-synthetic","name":"Synthetic Org"}]}
"""

/// Joins the serialized `AppModel session` suite: the selected project is
/// persisted to `UserDefaults.standard`, which every session test shares.
extension AppModelTests {

    private func connectivityFixtures() -> (SharedSnapshotStore, ResponseCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppConnectivityTests-\(UUID().uuidString)", isDirectory: true)
        let cache = ResponseCache(subdirectory: "AppConnectivityTests-\(UUID().uuidString)")
        return (SharedSnapshotStore(directory: directory), cache, directory)
    }

    @Test("a saved session opens on saved data offline instead of the welcome screen")
    func savedSessionOpensOffline() async throws {
        let (snapshots, cache, directory) = connectivityFixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let credential = StoredCredential(
            key: "phx_synthetic_offline",
            region: .usCloud,
            authSessionID: UUID()
        )
        let store = InMemoryTokenStore(credential: credential)

        // Yesterday's launch: PostHog answered, and its identity was kept.
        let yesterday = AppModel(
            store: store,
            transport: TogglingTransport(online: true),
            snapshotStore: snapshots,
            cache: cache
        )
        await yesterday.bootstrap()
        #expect(yesterday.phase == .ready)

        // Today's launch, with no connection.
        let transport = TogglingTransport(online: false)
        let today = AppModel(
            store: store,
            transport: transport,
            snapshotStore: snapshots,
            cache: cache
        )
        await today.bootstrap()

        #expect(today.phase == .ready)
        #expect(today.selectedProject?.id == 4201)
        guard case .unreachable(_, .offline, let savedFrom) = today.connectivity else {
            Issue.record("expected the session to say it is showing saved data")
            return
        }
        #expect(savedFrom != nil)
        #expect(ConnectionStatus(today.connectivity)?.badge == "Offline")
        #expect(try store.load() == credential)

        // PostHog answers again: the session says so and asks screens to reload.
        await transport.setOnline(true)
        let epoch = today.reconnectEpoch
        await today.reconnect()
        try await waitUntil { today.connectivity.isOnline }
        #expect(today.reconnectEpoch == epoch + 1)
        #expect(ConnectionStatus(today.connectivity) == nil)

        await cache.clear()
    }

    @Test("a first launch with nothing saved still explains itself on the welcome screen")
    func firstLaunchOfflineStillOnboards() async throws {
        let (snapshots, cache, directory) = connectivityFixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let credential = StoredCredential(
            key: "phx_synthetic_first",
            region: .usCloud,
            authSessionID: UUID()
        )
        let store = InMemoryTokenStore(credential: credential)
        let model = AppModel(
            store: store,
            transport: TogglingTransport(online: false),
            snapshotStore: snapshots,
            cache: cache
        )

        await model.bootstrap()

        #expect(model.phase == .onboarding)
        #expect(model.storedCredentialRecovery == .retryable)
        #expect(model.connectivity.isOnline)
        await cache.clear()
    }

    @Test("connection status copy names the reason and the age of what is shown")
    func connectionStatusCopy() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let earlier = now.addingTimeInterval(-3_600)
        let lastWeek = now.addingTimeInterval(-7 * 86_400)

        let offline = try #require(ConnectionStatus(
            .unreachable(since: now, reason: .offline, savedDataFrom: earlier),
            now: now,
            calendar: calendar
        ))
        #expect(offline.badge == "Offline")
        #expect(offline.detail.hasPrefix("Offline · showing data saved at "))

        let old = try #require(ConnectionStatus(
            .unreachable(since: now, reason: .serverTrouble, savedDataFrom: lastWeek),
            now: now,
            calendar: calendar
        ))
        #expect(old.badge == "Unreachable")
        #expect(old.detail.contains("saved on "))

        let paused = try #require(ConnectionStatus(
            .unreachable(since: now, reason: .rateLimited(until: now.addingTimeInterval(90)), savedDataFrom: nil),
            now: now,
            calendar: calendar
        ))
        #expect(paused.badge == "Paused")
        #expect(paused.detail.contains("resumes at "))
        #expect(!paused.spoken.contains("·"))

        #expect(ConnectionStatus(.online) == nil)
    }

    private func waitUntil(
        _ condition: @MainActor () -> Bool,
        timeout: Duration = .seconds(2)
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            guard clock.now < deadline else {
                Issue.record("condition not met before timeout")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
