import Foundation
import Testing

@testable import GetHogKit

/// Holds every request until released, so a test can start several at once
/// and count how many reached the network.
private actor GatedTransport: HTTPTransport {
    private(set) var requestCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        if !isOpen {
            await withCheckedContinuation { waiters.append($0) }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: [:])!
        return (Data(#"{"value":"synthetic"}"#.utf8), response)
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@Suite("Shared reads and saved copies")
struct ReadSharingTests {
    private struct Value: Codable, Equatable, Sendable {
        let value: String
    }

    private func client(
        _ transport: GatedTransport,
        cache: ResponseCache? = nil,
        namespace: String = "synthetic-auth-epoch",
        region: PostHogRegion = .usCloud
    ) -> PostHogClient {
        PostHogClient(
            auth: PersonalKeyAuthProvider(key: "phx_synthetic", region: region),
            transport: transport,
            responseCache: cache,
            responseCacheNamespace: cache == nil ? nil : namespace
        )
    }

    private func settle(_ transport: GatedTransport, until count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while await transport.requestCount < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        // Give any further (unwanted) request a moment to arrive.
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test("identical reads in flight together reach PostHog once")
    func identicalReadsShareOneRequest() async throws {
        let transport = GatedTransport()
        let client = client(transport)
        let endpoint = Endpoint(path: "/api/projects/1/feature_flags/", category: .crud)

        async let first: Value = client.send(endpoint)
        async let second: Value = client.send(endpoint)
        async let third: Value = client.send(endpoint)
        try await settle(transport, until: 1)
        await transport.open()

        let values = try await [first, second, third]
        #expect(values.allSatisfy { $0 == Value(value: "synthetic") })
        #expect(await transport.requestCount == 1)
    }

    @Test("different reads and writes are never shared")
    func writesAndDifferentReadsGoOut() async throws {
        let transport = GatedTransport()
        let client = client(transport)
        let flags = Endpoint(path: "/api/projects/1/feature_flags/", category: .crud)
        let dashboards = Endpoint(path: "/api/projects/1/dashboards/", category: .crud)
        let write = Endpoint(
            path: "/api/projects/1/feature_flags/7/",
            method: "PATCH",
            body: Data(#"{"active":true}"#.utf8),
            category: .crud
        )

        async let a: Value = client.send(flags)
        async let b: Value = client.send(dashboards)
        async let c: Value = client.send(write)
        async let d: Value = client.send(write)
        try await settle(transport, until: 4)
        await transport.open()

        _ = try await [a, b, c, d]
        #expect(await transport.requestCount == 4)
    }

    @Test("a read's saved copy is available without asking again, and not after sign-out")
    func savedCopyIsLocalAndWipedOnSignOut() async throws {
        let transport = GatedTransport()
        await transport.open()
        let cache = ResponseCache(subdirectory: "GetHogReadSharingTests-\(UUID().uuidString)")
        let client = client(transport, cache: cache)
        let endpoint = Endpoint(path: "/api/projects/1/dashboards/", category: .crud)

        let none: (value: Value, savedAt: Date)? = await client.savedCopy(endpoint)
        #expect(none == nil)

        let _: Value = try await client.send(endpoint)
        let saved: (value: Value, savedAt: Date)? = await client.savedCopy(endpoint)
        #expect(saved?.value == Value(value: "synthetic"))
        #expect(await transport.requestCount == 1)

        await cache.clear()
        let afterSignOut: (value: Value, savedAt: Date)? = await client.savedCopy(endpoint)
        #expect(afterSignOut == nil)
    }

    @Test("one screen giving up does not cancel the read another screen waits for")
    func cancellingOneWaiterKeepsTheOther() async throws {
        let transport = GatedTransport()
        let client = client(transport)
        let endpoint = Endpoint(path: "/api/projects/1/feature_flags/", category: .crud)

        let leaving = Task { () -> Value in try await client.send(endpoint) }
        let staying = Task { () -> Value in try await client.send(endpoint) }
        try await settle(transport, until: 1)
        leaving.cancel()
        try await Task.sleep(for: .milliseconds(50))
        await transport.open()

        #expect(try await staying.value == Value(value: "synthetic"))
        #expect(await transport.requestCount == 1)
    }

    @Test("saved copies belong to one sign-in, host and project")
    func savedCopiesAreSeparated() async throws {
        let transport = GatedTransport()
        await transport.open()
        let cache = ResponseCache(subdirectory: "GetHogReadSharingTests-\(UUID().uuidString)")
        defer { Task { await cache.clear() } }
        let project1 = Endpoint(path: "/api/projects/1/dashboards/", category: .crud)
        let project2 = Endpoint(path: "/api/projects/2/dashboards/", category: .crud)

        let _: Value = try await client(transport, cache: cache).send(project1)

        let otherProject: (value: Value, savedAt: Date)? = await client(transport, cache: cache).savedCopy(project2)
        let otherSignIn: (value: Value, savedAt: Date)? = await client(transport, cache: cache, namespace: "another-auth-epoch").savedCopy(project1)
        let otherHost: (value: Value, savedAt: Date)? = await client(transport, cache: cache, region: .euCloud).savedCopy(project1)
        let same: (value: Value, savedAt: Date)? = await client(transport, cache: cache).savedCopy(project1)
        #expect(otherProject == nil)
        #expect(otherSignIn == nil)
        #expect(otherHost == nil)
        #expect(same != nil)
    }

    @Test("a write to a project retires that project's saved copies")
    func writeRetiresSavedCopies() async throws {
        let transport = GatedTransport()
        await transport.open()
        let cache = ResponseCache(subdirectory: "GetHogReadSharingTests-\(UUID().uuidString)")
        defer { Task { await cache.clear() } }
        let client = client(transport, cache: cache)
        let flags = Endpoint(path: "/api/projects/1/feature_flags/", category: .crud)
        let otherProject = Endpoint(path: "/api/projects/2/feature_flags/", category: .crud)
        let rollout = Endpoint(
            path: "/api/projects/1/feature_flags/7/",
            method: "PATCH",
            body: Data(#"{"active":true}"#.utf8),
            category: .crud
        )

        let _: Value = try await client.send(flags)
        let _: Value = try await client.send(otherProject)
        try await Task.sleep(for: .milliseconds(20))
        let generation = PostHogClient.writeGeneration
        let _: Value = try await client.send(rollout)

        #expect(PostHogClient.writeGeneration > generation)
        let stale: (value: Value, savedAt: Date)? = await client.savedCopy(flags)
        let untouched: (value: Value, savedAt: Date)? = await client.savedCopy(otherProject)
        #expect(stale == nil)
        #expect(untouched != nil)

        // The next read is live and becomes the saved copy again.
        let _: Value = try await client.send(flags)
        let fresh: (value: Value, savedAt: Date)? = await client.savedCopy(flags)
        #expect(fresh != nil)
    }
}
