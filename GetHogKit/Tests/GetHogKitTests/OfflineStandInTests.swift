import Foundation
import Testing

@testable import GetHogKit

/// A transport that answers each request from a script of outcomes, so a test
/// can say "first PostHog answers, then the connection drops".
private actor ScriptedTransport: HTTPTransport {
    enum Outcome: Sendable {
        case status(Int, String)
        case failure(PostHogError)
    }

    private var outcomes: [Outcome]
    private(set) var requestCount = 0

    init(_ outcomes: [Outcome]) {
        self.outcomes = outcomes
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        guard !outcomes.isEmpty else { throw PostHogError.transport("script exhausted") }
        switch outcomes.removeFirst() {
        case .status(let code, let body):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: code,
                httpVersion: nil,
                headerFields: [:]
            )!
            return (Data(body.utf8), response)
        case .failure(let error):
            throw error
        }
    }
}

private final class StateRecorder: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var recorded: [ConnectivityState] = []

    func record(_ state: ConnectivityState) {
        lock.withLock { recorded.append(state) }
    }

    var states: [ConnectivityState] { lock.withLock { recorded } }
}

@Suite("Offline stand-ins")
struct OfflineStandInTests {
    private struct Value: Codable, Equatable, Sendable {
        let value: String
    }

    private static let offline = PostHogError.network(
        code: NSURLErrorNotConnectedToInternet,
        description: "The Internet connection appears to be offline."
    )

    private func withClient<T: Sendable>(
        _ outcomes: [ScriptedTransport.Outcome],
        recorder: StateRecorder? = nil,
        _ body: (PostHogClient, ScriptedTransport) async throws -> T
    ) async throws -> T {
        let cache = ResponseCache(subdirectory: "GetHogOfflineTests-\(UUID().uuidString)")
        let transport = ScriptedTransport(outcomes)
        let observer: @Sendable (ConnectivityState) -> Void = { state in
            recorder?.record(state)
        }
        let client = PostHogClient(
            auth: PersonalKeyAuthProvider(key: "phx_synthetic", region: .usCloud),
            transport: transport,
            responseCache: cache,
            responseCacheNamespace: "synthetic-auth-epoch",
            connectivityObserver: observer
        )
        defer { Task { await cache.clear() } }
        return try await body(client, transport)
    }

    private let list = Endpoint(path: "/api/projects/1001/feature_flags/", category: .crud)

    @Test("a read PostHog answered once stands in when the connection drops")
    func savedReadStandsInWhileOffline() async throws {
        let recorder = StateRecorder()
        try await withClient(
            [.status(200, #"{"value":"saved"}"#), .failure(Self.offline)],
            recorder: recorder
        ) { client, _ in
            let live: Value = try await client.send(list)
            let offline: Value = try await client.send(list)

            #expect(live == offline)
            guard case .unreachable(_, .offline, let savedFrom) = await client.connectivity else {
                Issue.record("expected the client to report it is serving saved data")
                return
            }
            #expect(savedFrom != nil)
            #expect(recorder.states.count == 1)
        }
    }

    @Test("work that records PostHog's answer can refuse saved stand-ins")
    func recordingWorkRefusesStandIns() async throws {
        try await withClient(
            [.status(200, #"{"value":"saved"}"#), .failure(Self.offline)]
        ) { client, _ in
            let _: Value = try await client.send(list)
            await #expect(throws: PostHogError.self) {
                try await PostHogClient.$allowsSavedStandIns.withValue(false) {
                    let _: Value = try await client.send(list)
                }
            }
        }
    }

    @Test("a read with nothing saved still fails, and says PostHog is unreachable")
    func unsavedReadStillFails() async throws {
        try await withClient([.failure(Self.offline)]) { client, _ in
            await #expect(throws: PostHogError.self) {
                let _: Value = try await client.send(list)
            }
            guard case .unreachable(_, .offline, nil) = await client.connectivity else {
                Issue.record("expected unreachable with no saved data")
                return
            }
        }
    }

    @Test("an answer from PostHog — even a rejection — clears the unreachable state")
    func anyAnswerRestoresOnline() async throws {
        try await withClient(
            [.failure(Self.offline), .status(401, "{}")]
        ) { client, _ in
            let _: Value? = try? await client.send(list)
            #expect(await client.connectivity.isOnline == false)
            await #expect(throws: PostHogError.unauthorized) {
                let _: Value = try await client.send(list)
            }
            #expect(await client.connectivity.isOnline)
        }
    }

    @Test("a rejected key is never papered over with saved data")
    func unauthorizedIsNotReplaced() async throws {
        try await withClient(
            [.status(200, #"{"value":"saved"}"#), .status(401, "{}")]
        ) { client, _ in
            let _: Value = try await client.send(list)
            await #expect(throws: PostHogError.unauthorized) {
                let _: Value = try await client.send(list)
            }
        }
    }

    @Test("writes never replay a saved response")
    func writesAreNotReplayable() async throws {
        let write = Endpoint(
            path: "/api/projects/1001/feature_flags/42/",
            method: "PATCH",
            body: Data(#"{"active":true}"#.utf8),
            category: .crud
        )
        #expect(write.isOfflineReplayable == false)
        try await withClient(
            [.status(200, #"{"value":"written"}"#), .failure(Self.offline)]
        ) { client, _ in
            let _: Value = try await client.send(write)
            await #expect(throws: PostHogError.self) {
                let _: Value = try await client.send(write)
            }
        }
    }

    @Test("query reads replay by body, so two queries never share a stand-in")
    func queriesReplayByBody() async throws {
        let first = PostHogAPI.hogql(projectID: 1001, sql: "SELECT 1")
        let second = PostHogAPI.hogql(projectID: 1001, sql: "SELECT 2")
        #expect(first.isOfflineReplayable)
        try await withClient(
            [.status(200, #"{"value":"one"}"#), .failure(Self.offline), .failure(Self.offline)]
        ) { client, _ in
            let _: Value = try await client.send(first)
            let replayed: Value = try await client.send(first)
            #expect(replayed.value == "one")
            await #expect(throws: PostHogError.self) {
                let _: Value = try await client.send(second)
            }
        }
    }

    @Test("an expired cache entry stands in for a cache-aware read")
    func expiredCacheEntryStandsIn() async throws {
        let dashboard = Endpoint(
            path: "/api/projects/1001/dashboards/725001/",
            query: [URLQueryItem(name: "refresh", value: "force_cache")],
            category: .analytics
        )
        try await withClient(
            [.status(200, #"{"value":"tiles"}"#), .failure(Self.offline)]
        ) { client, transport in
            let _: Value = try await client.sendCached(dashboard, ttl: 0)
            let standIn: Value = try await client.sendCached(dashboard, ttl: 0)
            #expect(standIn.value == "tiles")
            #expect(await transport.requestCount == 2)
        }
    }

    @Test("gateway failures and back-offs count as unreachable; other answers don't")
    func unreachableClassification() {
        #expect(Self.offline.unreachableReason() == .offline)
        #expect(PostHogError.http(status: 503, detail: nil).unreachableReason() == .serverTrouble)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(
            PostHogError.rateLimited(retryAfter: 60).unreachableReason(now: now)
                == .rateLimited(until: now.addingTimeInterval(60))
        )
        #expect(PostHogError.http(status: 500, detail: nil).unreachableReason() == nil)
        #expect(PostHogError.unauthorized.unreachableReason() == nil)
        #expect(PostHogError.queryTimeout(nil).unreachableReason() == nil)
        #expect(PostHogError.transport("malformed").unreachableReason() == nil)
    }
}
