import CryptoKit
import Foundation
import os
import Synchronization

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw PostHogError.transport("Non-HTTP response")
            }
            return (data, http)
        } catch {
            throw Self.postHogError(from: error)
        }
    }

    /// Maps URL loading without throwing away the numeric Foundation code.
    ///
    /// Internal so the package tests can exercise the same boundary without a
    /// real request or a custom `URLProtocol`; the live `send` path above is
    /// the sole caller in production.
    static func postHogError(from error: any Error) -> PostHogError {
        if let error = error as? PostHogError { return error }
        let foundation = error as NSError
        if foundation.domain == NSURLErrorDomain {
            return .network(code: foundation.code, description: foundation.localizedDescription)
        }
        return .transport(error.localizedDescription)
    }
}

public struct Endpoint: Sendable {
    public var path: String
    public var method: String
    public var query: [URLQueryItem]
    public var body: Data?
    public var category: RateLimitGovernor.Category

    public init(
        path: String,
        method: String = "GET",
        query: [URLQueryItem] = [],
        body: Data? = nil,
        category: RateLimitGovernor.Category
    ) {
        self.path = path
        self.method = method
        self.query = query
        self.body = body
        self.category = category
    }
}

public actor PostHogClient {
    private let auth: any AuthProvider
    private let transport: any HTTPTransport
    private let governor: RateLimitGovernor
    private let responseCache: ResponseCache?
    private let responseCacheNamespace: String?
    private var responseCacheLease: ResponseCache.PublicationLease?
    private let decoder = JSONDecoder()
    private let connectivityObserver: (@Sendable (ConnectivityState) -> Void)?

    /// Reads in flight, by what they ask for. A second identical read that
    /// starts while the first is still out waits for the same answer instead
    /// of going to PostHog again. Measured at launch: the dashboard list, the
    /// pinned-metrics query, the recordings page and the flag list were each
    /// requested two or three times at once by the widget snapshot, Today and
    /// the tab roots. One request each now, and one slot of the query budget.
    private var inFlightReads: [String: SharedRead] = [:]

    /// One read in flight and who is waiting for it.
    private struct SharedRead {
        let id: UUID
        let task: Task<(Data, HTTPURLResponse), Error>
        let waiters: ReadWaiters
    }

    /// Counts a shared read's waiters without a hop onto the actor, because a
    /// cancellation handler runs synchronously wherever the caller was
    /// cancelled. When the last waiter is cancelled the read is cancelled and
    /// marked abandoned at once, so a caller arriving a moment later starts
    /// its own request instead of joining one that is being torn down.
    private final class ReadWaiters: Sendable {
        private let state = Mutex((count: 0, abandoned: false))

        /// Adds a waiter, unless the read was already abandoned.
        func join() -> Bool {
            state.withLock { state in
                guard !state.abandoned else { return false }
                state.count += 1
                return true
            }
        }

        /// Removes a waiter. True when a cancelled waiter was the last one,
        /// meaning the read should be cancelled.
        func leave(cancelled: Bool) -> Bool {
            state.withLock { state in
                state.count -= 1
                guard state.count == 0, cancelled else { return false }
                state.abandoned = true
                return true
            }
        }

        var isAbandoned: Bool { state.withLock { $0.abandoned } }
    }

    /// Makes sure each waiter leaves exactly once, whether by cancellation or
    /// by the read finishing.
    private final class LeaveOnce: Sendable {
        private let done = Mutex(false)
        func claim() -> Bool {
            done.withLock { done in
                defer { done = true }
                return !done
            }
        }
    }

    /// Whether PostHog is answering, as of the last request that reached a
    /// conclusion. See `ConnectivityState`.
    public private(set) var connectivity: ConnectivityState = .online

    /// The largest body kept as an offline stand-in. Lists and dashboards fit
    /// comfortably; anything bigger is a replay payload or an export, which
    /// has its own cache contract and is not worth a second copy on disk.
    static let offlineCopyByteLimit = 2_000_000

    /// Whether reads in the current task may be answered with a saved
    /// stand-in. Work that *records* what PostHog said — the widget snapshot,
    /// which stamps its own capture time — turns this off, so a stale body can
    /// never be re-published under a new timestamp.
    @TaskLocal public static var allowsSavedStandIns = true

    public init(
        auth: any AuthProvider,
        transport: any HTTPTransport = URLSessionTransport(),
        governor: RateLimitGovernor = RateLimitGovernor(),
        responseCache: ResponseCache? = nil,
        responseCacheNamespace: String? = nil,
        connectivityObserver: (@Sendable (ConnectivityState) -> Void)? = nil
    ) {
        self.auth = auth
        self.transport = transport
        self.governor = governor
        self.responseCache = responseCache
        self.responseCacheNamespace = responseCacheNamespace
        self.responseCacheLease = nil
        self.connectivityObserver = connectivityObserver
    }

    /// Immutable configuration, so it is safe to read without actor hops —
    /// callers need the host to build web-console links from the main actor.
    public nonisolated var region: PostHogRegion { auth.region }
    public nonisolated var host: URL { auth.region.host }

    /// Whether this client authenticates through PostHog Cloud OAuth rather
    /// than a personal key. Write-denial copy branches on it: a declined
    /// OAuth scope is granted in Settings, a missing key scope is added to
    /// the key — pointing at the wrong remedy wastes the user's time.
    public nonisolated var authenticatesWithOAuth: Bool { auth is OAuthAuthProvider }

    /// Performs a request and decodes the response.
    ///
    /// Reads are also kept as offline stand-ins: when PostHog cannot answer
    /// (see `PostHogError.unreachableReason`), the last successful response to
    /// the same read is returned instead of the error, and `connectivity`
    /// says that what is on screen is saved data and from when. A read with
    /// no saved copy still throws, so a screen never invents a result.
    public func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let request = try await request(for: endpoint)
        let data: Data
        do {
            data = try await perform(endpoint, request: request)
        } catch let error as PostHogError {
            if endpoint.isOfflineReplayable,
               Self.allowsSavedStandIns,
               let namespace = await cachePublicationLease()?.namespace,
               let saved: T = try await savedStandIn(
                   for: error,
                   keys: [Self.offlineKey(namespace: namespace, endpoint: endpoint, url: request.url)]
               ) {
                return saved
            }
            if let reason = error.unreachableReason() {
                noteUnreachable(reason, savedDataFrom: nil)
            }
            throw error
        }
        try Task.checkCancellation()
        let decoded = try decode(T.self, from: data)
        await saveOfflineCopy(data, endpoint: endpoint, url: request.url)
        return decoded
    }

    /// Performs an explicitly cacheable GET and decodes its response.
    ///
    /// This is opt-in rather than an `Endpoint` default: most reads represent a
    /// deliberate refresh, paging cursor, replay payload, or background snapshot
    /// whose owner has a different freshness contract. Dashboard and Insight
    /// cached-result routes are the narrow callers that can safely share their
    /// completed body across preview and detail owners.
    public func sendCached<T: Decodable & Sendable>(
        _ endpoint: Endpoint,
        ttl: TimeInterval
    ) async throws -> T {
        guard endpoint.method == "GET", endpoint.body == nil,
              let responseCache else {
            return try await send(endpoint)
        }

        try Task.checkCancellation()
        guard let responseCacheLease = await cachePublicationLease() else {
            return try await send(endpoint)
        }
        try Task.checkCancellation()
        let request = try await request(for: endpoint)
        let cacheKey = Self.cacheKey(
            namespace: responseCacheLease.namespace,
            method: endpoint.method,
            url: request.url
        )

        try Task.checkCancellation()
        let lookup = await responseCache.entry(for: cacheKey, lease: responseCacheLease)
        try Task.checkCancellation()
        guard case .available(let cachedEntry) = lookup else {
            throw CancellationError()
        }
        if let entry = cachedEntry, entry.isFresh(ttl: ttl) {
            try Task.checkCancellation()
            do {
                let decoded = try decode(T.self, from: entry.data)
                RequestTrace.record("net \(RequestTrace.route(endpoint)) cache-hit")
                return decoded
            } catch {
                // A response that was valid for an older model can become
                // undecodable after an app update. It must not poison this URL
                // until TTL expiry; evict it and make one ordinary request.
                try Task.checkCancellation()
                await responseCache.remove(cacheKey, lease: responseCacheLease)
                try Task.checkCancellation()
            }
        }

        let data: Data
        do {
            data = try await perform(endpoint, request: request)
        } catch let error as PostHogError {
            // An expired entry is still the most recent thing PostHog said
            // about this URL, and a better stand-in for silence than an error.
            if let saved: T = try await savedStandIn(for: error, keys: [cacheKey]) {
                return saved
            }
            if let reason = error.unreachableReason() {
                noteUnreachable(reason, savedDataFrom: nil)
            }
            throw error
        }
        try Task.checkCancellation()
        let decoded = try decode(T.self, from: data)
        try Task.checkCancellation()
        let publication = await responseCache.publish(
            data,
            for: cacheKey,
            lease: responseCacheLease
        )
        switch publication {
        case .published:
            return decoded
        case .storageFailure:
            // The request and decode succeeded. Disk availability must not turn
            // a valid network response into a screen failure, but this body was
            // not published and therefore cannot be claimed or reused later.
            return decoded
        case .revoked:
            throw CancellationError()
        }
    }

    /// Permanently withdraws this client's authority to read or publish through
    /// its response-cache lease. Kept for owners that need a single-client
    /// boundary; AppModel sign-out uses the cache-wide generation boundary.
    public func revokeCachePublication() async {
        guard let responseCache,
              let responseCacheLease = await cachePublicationLease() else { return }
        await responseCache.revoke(responseCacheLease)
    }

    /// Binds this client to the cache generation current at the call's actor
    /// turn. AppModel awaits it before publishing a foreground client and may
    /// repeat it when an older sign-out boundary overlapped replacement setup.
    @discardableResult
    public func refreshCachePublicationLease() async -> UInt64? {
        guard let responseCache, let responseCacheNamespace else { return nil }
        let lease = await responseCache.issuePublicationLease(
            namespace: responseCacheNamespace
        )
        responseCacheLease = lease
        return lease.generation
    }

    private func cachePublicationLease() async -> ResponseCache.PublicationLease? {
        if let responseCacheLease { return responseCacheLease }
        guard let responseCache, let responseCacheNamespace else { return nil }
        let lease = await responseCache.issuePublicationLease(namespace: responseCacheNamespace)
        responseCacheLease = lease
        return lease
    }

    private func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        from data: Data
    ) throws -> T {
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw PostHogError.decoding(String(describing: error))
        }
    }

    /// Performs a request and returns the raw body — used for `application/jsonl`
    /// replay snapshots, which are not JSON documents.
    public func data(for endpoint: Endpoint) async throws -> Data {
        let request = try await request(for: endpoint)
        return try await perform(endpoint, request: request)
    }

    private func request(for endpoint: Endpoint) async throws -> URLRequest {
        var components = URLComponents(
            url: auth.region.host.appending(path: endpoint.path),
            resolvingAgainstBaseURL: false
        )
        if !endpoint.query.isEmpty {
            components?.queryItems = endpoint.query
        }
        guard let url = components?.url else {
            throw PostHogError.transport("Could not build URL for \(endpoint.path)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = endpoint.method
        request.httpBody = endpoint.body
        request.setValue(try await auth.authorizationHeader(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // The snapshot endpoint honours gzip, which roughly halves replay payloads.
        request.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        if endpoint.body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    /// Sends `request`, sharing the answer with any identical read already
    /// in flight. Only reads PostHog answers the same way twice — a `GET`
    /// with no body, or a `/query/` — are shared; writes always go out.
    ///
    /// The shared work is an unstructured task, so one caller giving up
    /// (its screen closed) does not cancel the answer the others wait for.
    private func coalescedSend(
        _ endpoint: Endpoint,
        request: URLRequest
    ) async throws -> (data: Data, response: HTTPURLResponse, shared: Bool) {
        guard endpoint.isOfflineReplayable else {
            try await governor.waitForSlot(endpoint.category)
            try Task.checkCancellation()
            let (data, response) = try await transport.send(request)
            return (data, response, false)
        }
        var key = "\(request.httpMethod ?? endpoint.method) \(request.url?.absoluteString ?? endpoint.path)"
        if let body = request.httpBody ?? endpoint.body {
            key += " " + Self.bodyDigest(body)
        }
        if let joined = try await join(key) {
            return (joined.0, joined.1, true)
        }
        // The joiner above spends no rate-limit slot: only the read that
        // actually goes to PostHog waits for one.
        try await governor.waitForSlot(endpoint.category)
        try Task.checkCancellation()
        if let joined = try await join(key) {
            return (joined.0, joined.1, true)
        }
        let transport = self.transport
        inFlightReads[key] = SharedRead(
            id: UUID(),
            task: Task { try await transport.send(request) },
            waiters: ReadWaiters()
        )
        guard let answer = try await join(key) else { throw CancellationError() }
        return (answer.0, answer.1, false)
    }

    /// Waits for the live shared read under `key`, or returns nil when there
    /// is none to join. A caller that is cancelled stops waiting; if it was
    /// the last one waiting, the request is cancelled too. One screen
    /// closing never cancels a read another screen still waits for.
    private func join(_ key: String) async throws -> (Data, HTTPURLResponse)? {
        guard let shared = inFlightReads[key] else { return nil }
        guard shared.waiters.join() else {
            inFlightReads[key] = nil
            return nil
        }
        let once = LeaveOnce()
        let waiters = shared.waiters
        let task = shared.task
        defer {
            if once.claim() { _ = waiters.leave(cancelled: false) }
            if inFlightReads[key]?.id == shared.id, waiters.isAbandoned || !Task.isCancelled {
                inFlightReads[key] = nil
            }
        }
        return try await withTaskCancellationHandler {
            let answer = try await task.value
            try Task.checkCancellation()
            return answer
        } onCancel: {
            if once.claim(), waiters.leave(cancelled: true) {
                task.cancel()
            }
        }
    }

    private func perform(_ endpoint: Endpoint, request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        let queuedAt = ContinuousClock.now
        let route = RequestTrace.route(endpoint)
        let interval = RequestTrace.signposter.beginInterval("request", id: RequestTrace.signposter.makeSignpostID(), "\(route)")
        let sentAt = ContinuousClock.now
        let data: Data
        let response: HTTPURLResponse
        let shared: Bool
        do {
            let sent = try await coalescedSend(endpoint, request: request)
            (data, response, shared) = (sent.data, sent.response, sent.shared)
        } catch {
            RequestTrace.signposter.endInterval("request", interval, "failed")
            RequestTrace.record("net \(route) failed after \(RequestTrace.ms(since: sentAt))ms")
            throw error
        }
        RequestTrace.signposter.endInterval("request", interval, "\(response.statusCode)")
        if shared {
            RequestTrace.record("net \(route) shared \(RequestTrace.ms(since: sentAt))ms")
        } else {
            RequestTrace.record(
                "net \(route) \(response.statusCode) \(RequestTrace.ms(since: sentAt))ms wait=\(RequestTrace.ms(since: queuedAt) - RequestTrace.ms(since: sentAt))ms \(data.count)B"
            )
        }
        try Task.checkCancellation()

        // Any answer other than a gateway failure or a back-off is PostHog
        // answering — including a 401, which is very much an answer.
        if ![429, 502, 503, 504].contains(response.statusCode) {
            noteReachable()
        }

        switch response.statusCode {
        case 200..<300:
            if !endpoint.isOfflineReplayable {
                await noteWrite(endpoint)
            }
            return data

        case 401:
            try await auth.handleUnauthorized()
            throw PostHogError.unauthorized

        case 400:
            // PostHog reports missing per-resource access as a 400 rather than a
            // 403, so treating every 400 as a malformed request would show a
            // permissions problem as a client bug.
            let envelope = try? decoder.decode(PostHogErrorEnvelope.self, from: data)
            if let resource = envelope?.deniedResource {
                throw PostHogError.accessDenied(resource: resource)
            }
            throw PostHogError.http(status: 400, detail: envelope?.detail)

        case 402:
            let envelope = try? decoder.decode(PostHogErrorEnvelope.self, from: data)
            throw PostHogError.paymentRequired(envelope?.detail)

        case 403:
            let envelope = try? decoder.decode(PostHogErrorEnvelope.self, from: data)
            throw PostHogError.forbidden(
                missingScope: envelope?.missingScope,
                detail: envelope?.detail
            )

        // The one status in this switch that can mean the request *worked*.
        //
        // Under an organisation approval policy a flag write — and the two
        // experiment actions that call `set_flag_active` on the linked flag —
        // answer 409 with `{"code": "approval_required", "change_request_id": …,
        // "required_approvers": […]}` and leave the object unchanged. Before this
        // case existed the whole family fell through to `default` and reached the
        // screen as `PostHogError.http(status: 409, …)`, which every optimistic
        // caller reports as "couldn't do that" — a description that is wrong
        // about the one thing that matters, because a change request exists and
        // approvers were emailed.
        //
        // Keyed on the body's `code`, not on the status: 409 is also what the
        // flag serializer's version check raises, and that one really is a
        // conflict. An unrecognised 409 becomes `.editConflict` rather than being
        // dressed up as an approval.
        //
        // **Source-derived, never observed by deterministic tests.** Synthetic
        // envelopes cover the decoder without retaining a tenant response.
        // `ApprovalOutcome` records which parts of the body's shape are guesses.
        case 409:
            if let outcome = (try? decoder.decode(ApprovalEnvelope.self, from: data))?.outcome {
                throw PostHogError.approvalRequired(outcome)
            }
            let envelope = try? decoder.decode(PostHogErrorEnvelope.self, from: data)
            throw PostHogError.editConflict(detail: envelope?.detail)

        case 429:
            let retryAfter = response.value(forHTTPHeaderField: "Retry-After")
                .flatMap(TimeInterval.init) ?? 60
            // Back the whole category off, not just this call — the budget is
            // organisation-wide and shared with the user's other integrations.
            await governor.penalize(endpoint.category, retryAfter: retryAfter)
            throw PostHogError.rateLimited(retryAfter: retryAfter)

        default:
            let envelope = try? decoder.decode(PostHogErrorEnvelope.self, from: data)
            // Observed as a 504 whose body is advice for someone at a SQL
            // console. Recognised here so it stops being an anonymous 5xx and
            // reaches the screen as a retryable timeout with its own sentence.
            if PostHogError.isQueryTimeout(detail: envelope?.detail) {
                throw PostHogError.queryTimeout(envelope?.detail)
            }
            throw PostHogError.http(status: response.statusCode, detail: envelope?.detail)
        }
    }

    private static func cacheKey(namespace: String, method: String, url: URL?) -> String {
        [namespace, method, url?.absoluteString ?? "<invalid-url>"].joined(separator: "\n")
    }

    // MARK: - Offline stand-ins

    /// A separate key space from `sendCached`'s, so writing an offline copy
    /// never turns an ordinary read into a TTL cache hit for some other owner.
    /// Query bodies are part of the identity: two HogQL queries share a URL.
    static func offlineKey(namespace: String, endpoint: Endpoint, url: URL?) -> String {
        var parts = ["offline", namespace, endpoint.method, url?.absoluteString ?? "<invalid-url>"]
        if let body = endpoint.body {
            parts.append(bodyDigest(body))
        }
        return parts.joined(separator: "\n")
    }

    /// A body's identity for the keys above, independent of key order.
    ///
    /// Query bodies are built from dictionaries, and Swift seeds dictionary
    /// order per process: the same query serialises with its keys in a
    /// different order on every launch. Hashing the bytes as sent therefore
    /// gave a query a new key each launch, and no query screen ever found the
    /// saved copy the previous launch had written. Only the key is
    /// canonicalised; the body PostHog receives is untouched.
    static func bodyDigest(_ body: Data) -> String {
        let canonical = (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]))
            .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]) }
            ?? body
        return SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
    }

    /// The last answer PostHog gave to this read, whatever its age, without
    /// asking again — `nil` when there is none.
    ///
    /// For showing something at once while the real request runs: a screen
    /// that opens on its last-known rows and then updates them feels instant,
    /// where one that opens on a spinner every time feels slow even when the
    /// network is fast. The saved copy is the one `send` already keeps for
    /// offline use, so this costs no extra storage and is wiped by the same
    /// sign-out.
    public func savedCopy<T: Decodable & Sendable>(
        _ endpoint: Endpoint
    ) async -> (value: T, savedAt: Date)? {
        guard endpoint.isOfflineReplayable,
              let responseCache,
              let lease = await cachePublicationLease(),
              let request = try? await request(for: endpoint)
        else { return nil }
        let key = Self.offlineKey(namespace: lease.namespace, endpoint: endpoint, url: request.url)
        guard case .available(let entry?) = await responseCache.entry(for: key, lease: lease),
              let value = try? decode(T.self, from: entry.data)
        else { return nil }
        // Nothing from before a write to the same project: the screen waits
        // for PostHog instead of showing a value the user just changed.
        let marker = Self.writeMarkerKey(
            namespace: lease.namespace,
            host: request.url?.host(),
            scope: Self.projectScope(of: endpoint.path)
        )
        if case .available(let written?) = await responseCache.entry(for: marker, lease: lease),
           written.storedAt >= entry.storedAt {
            return nil
        }
        RequestTrace.record("net \(RequestTrace.route(endpoint)) saved-copy")
        return (value, entry.storedAt)
    }

    // MARK: - Writes

    /// Counts successful writes made by any client in this process. Screens
    /// that skip a reload because they loaded a moment ago compare against
    /// it, so a change made anywhere — a flag rollout, an issue's status —
    /// is never answered with the list from before it.
    public static var writeGeneration: Int { writeCounter.withLock { $0 } }
    private static let writeCounter = Mutex(0)

    /// The part of a path that names the project a request belongs to:
    /// `/api/projects/<id>/` or `/api/environments/<id>/`, else the path.
    static func projectScope(of path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[0] == "api",
              parts[1] == "projects" || parts[1] == "environments"
        else { return path }
        return "/\(parts[0])/projects/\(parts[2])/"
    }

    private static func writeMarkerKey(namespace: String, host: String?, scope: String) -> String {
        ["write-marker", namespace, host ?? "", scope].joined(separator: "\n")
    }

    /// A write changed something in this project: saved copies of the
    /// project's reads taken before now are no longer shown in place of a
    /// live answer.
    private func noteWrite(_ endpoint: Endpoint) async {
        Self.writeCounter.withLock { $0 += 1 }
        guard let responseCache, let lease = await cachePublicationLease() else { return }
        let host = try? await request(for: endpoint).url?.host()
        let key = Self.writeMarkerKey(
            namespace: lease.namespace,
            host: host,
            scope: Self.projectScope(of: endpoint.path)
        )
        _ = await responseCache.publish(Data(), for: key, lease: lease)
    }

    /// Keeps a successful read so it can stand in for PostHog later.
    ///
    /// Published through the same generation-checked lease as `sendCached`,
    /// so a sign-out that has begun clearing the cache can never be
    /// repopulated by a response that was in flight when it started.
    private func saveOfflineCopy(_ data: Data, endpoint: Endpoint, url: URL?) async {
        guard endpoint.isOfflineReplayable,
              data.count <= Self.offlineCopyByteLimit,
              let responseCache,
              let lease = await cachePublicationLease()
        else { return }
        _ = await responseCache.publish(
            data,
            for: Self.offlineKey(namespace: lease.namespace, endpoint: endpoint, url: url),
            lease: lease
        )
    }

    /// The newest saved response under any of `keys`, decoded, when `error`
    /// means PostHog could not answer. Records the stand-in on `connectivity`.
    private func savedStandIn<T: Decodable & Sendable>(
        for error: PostHogError,
        keys: [String]
    ) async throws -> T? {
        guard Self.allowsSavedStandIns,
              let reason = error.unreachableReason(),
              let responseCache,
              let lease = await cachePublicationLease()
        else { return nil }
        for key in keys {
            try Task.checkCancellation()
            guard case .available(let entry?) = await responseCache.entry(for: key, lease: lease),
                  let value = try? decode(T.self, from: entry.data)
            else { continue }
            noteUnreachable(reason, savedDataFrom: entry.storedAt)
            return value
        }
        return nil
    }

    private func noteUnreachable(_ reason: UnreachableReason, savedDataFrom: Date?) {
        switch connectivity {
        case .online:
            connectivity = .unreachable(since: Date(), reason: reason, savedDataFrom: savedDataFrom)
        case .unreachable(let since, _, let earlier):
            let oldest = [earlier, savedDataFrom].compactMap { $0 }.min()
            connectivity = .unreachable(since: since, reason: reason, savedDataFrom: oldest)
        }
        connectivityObserver?(connectivity)
    }

    private func noteReachable() {
        guard !connectivity.isOnline else { return }
        connectivity = .online
        connectivityObserver?(connectivity)
    }

    public func usage() async -> [RateLimitGovernor.Category: Double] {
        await governor.usage()
    }
}

/// Request timing for Instruments and the unified log, with identifiers
/// removed: a route is its path with every number replaced, plus the
/// `refresh` mode, so a trace can be shared without naming a project,
/// dashboard or person.
public enum RequestTrace {
    static let signposter = OSSignposter(subsystem: "app.gethog", category: "network")
    static let log = Logger(subsystem: "app.gethog", category: "network")

    static func route(_ endpoint: Endpoint) -> String {
        let path = endpoint.path
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.allSatisfy(\.isNumber) && !$0.isEmpty ? ":id" : String($0) }
            .joined(separator: "/")
        let refresh = endpoint.query.first { $0.name == "refresh" }?.value
        let kind = queryKind(endpoint)
        return [endpoint.method, path, refresh.map { "refresh=\($0)" }, kind]
            .compactMap { $0 }
            .joined(separator: " ")
    }

    /// For `/query/` posts, the query's `kind`, which is what names the work.
    private static func queryKind(_ endpoint: Endpoint) -> String? {
        guard let body = endpoint.body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let query = object["query"] as? [String: Any],
              let kind = query["kind"] as? String
        else { return nil }
        return "kind=\(kind)"
    }

    /// DEBUG only: mirrors each line to the file named by
    /// `GETHOG_REQUEST_TRACE`, for measuring a scripted simulator run.
    public static func record(_ line: String) {
        log.debug("\(line)")
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["GETHOG_REQUEST_TRACE"] else { return }
        let stamped = "\(Date().timeIntervalSince1970) \(line)\n"
        traceQueue.sync {
            if let handle = FileHandle(forWritingAtPath: path) {
                handle.seekToEndOfFile()
                handle.write(Data(stamped.utf8))
                try? handle.close()
            } else {
                FileManager.default.createFile(atPath: path, contents: Data(stamped.utf8))
            }
        }
        #endif
    }

    #if DEBUG
    private static let traceQueue = DispatchQueue(label: "app.gethog.request-trace")
    #endif

    static func ms(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        return Int(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
