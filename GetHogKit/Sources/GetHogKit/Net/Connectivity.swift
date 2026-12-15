import Foundation

/// Whether PostHog is answering, as the client last observed it.
///
/// Derived from outcomes the client already has rather than from a separate
/// reachability probe: a probe answers "is there a route", while the question
/// a screen needs answered is "did PostHog answer *this* app". A captive portal,
/// a 503 storm, and a rate-limit back-off all have a route and no answers.
public enum ConnectivityState: Sendable, Equatable {
    case online
    /// PostHog has not answered since `since`.
    ///
    /// `savedDataFrom` is the oldest saved response a screen has been shown
    /// instead of a live one during this stretch, or `nil` when nothing saved
    /// could stand in. It is the honest timestamp for "you are looking at
    /// data from …".
    case unreachable(since: Date, reason: UnreachableReason, savedDataFrom: Date?)

    public var isOnline: Bool {
        if case .online = self { true } else { false }
    }
}

/// Why PostHog could not answer, reduced to what the reader can act on.
public enum UnreachableReason: Sendable, Equatable {
    /// No connection to the host at all — airplane mode, a dead zone, DNS.
    case offline
    /// PostHog answered, but with a gateway or availability failure.
    case serverTrouble
    /// PostHog asked the app to wait. The budget is organisation-wide.
    case rateLimited(until: Date)
}

extension PostHogError {
    /// Whether this failure means "PostHog couldn't answer right now" — the
    /// family of errors for which a saved response is an honest stand-in.
    ///
    /// Deliberately narrow. A 401, a missing scope, a decoding failure, or a
    /// query PostHog *ran* and stopped are answers, not silence; serving saved
    /// data over them would hide a real problem behind a stale chart.
    /// `.transport` is excluded too: it is raised for non-HTTP responses and
    /// malformed URLs, which a retry will not fix.
    public func unreachableReason(now: Date = Date()) -> UnreachableReason? {
        switch self {
        case .network:
            .offline
        case .http(let status, _) where status == 502 || status == 503 || status == 504:
            .serverTrouble
        case .rateLimited(let retryAfter):
            .rateLimited(until: now.addingTimeInterval(retryAfter))
        default:
            nil
        }
    }
}

extension Endpoint {
    /// Whether a saved copy of this request's response may stand in for it
    /// when PostHog cannot be reached.
    ///
    /// Reads only: a `GET` without a body, or a `POST` to `/query/`, which
    /// PostHog executes read-only. Every other `POST`/`PATCH`/`DELETE` is a
    /// write, and pretending a write succeeded because a similar request once
    /// did would be a lie about the user's workspace.
    public var isOfflineReplayable: Bool {
        if method == "GET" { return body == nil }
        return method == "POST" && category == .query && path.hasSuffix("/query/")
    }
}
