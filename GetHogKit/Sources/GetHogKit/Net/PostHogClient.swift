import CryptoKit
import Foundation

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
                return try decode(T.self, from: entry.data)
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

    private func perform(_ endpoint: Endpoint, request: URLRequest) async throws -> Data {
        try Task.checkCancellation()
        try await governor.waitForSlot(endpoint.category)
        try Task.checkCancellation()
        let (data, response) = try await transport.send(request)
        try Task.checkCancellation()

        // Any answer other than a gateway failure or a back-off is PostHog
        // answering — including a 401, which is very much an answer.
        if ![429, 502, 503, 504].contains(response.statusCode) {
            noteReachable()
        }

        switch response.statusCode {
        case 200..<300:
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
            parts.append(SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined())
        }
        return parts.joined(separator: "\n")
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
