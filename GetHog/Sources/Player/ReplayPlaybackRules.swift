import Foundation

/// Keeps at most one seek in flight to the renderer; the newest target wins.
///
/// Scrub previews used to go out every 0.12 seconds whether or not the last one
/// had been drawn. Going backwards, rrweb rebuilds the page from the previous
/// full snapshot on every seek, so on a phone they queued up behind each other
/// and the picture trailed the finger, then kept moving after it lifted. Now a
/// preview is sent only once the page reports the previous seek painted, the
/// targets that arrive meanwhile collapse to the latest, and a committing seek
/// drops whatever preview is still waiting.
struct ReplaySeekGate {
    struct Seek: Equatable {
        let token: Int
        let target: TimeInterval
    }

    /// How long a seek may go unacknowledged before the gate stops waiting
    /// for it. The page acknowledges every seek, but a renderer that is torn
    /// down or crashes mid-seek never will, and a scrub must not latch.
    static let patience: TimeInterval = 1

    private var nextToken = 0
    private(set) var inFlight: (token: Int, sentAt: TimeInterval)?
    private(set) var queued: TimeInterval?

    var isIdle: Bool { inFlight == nil }

    /// A scrub preview: sent now when nothing is in flight, otherwise kept
    /// as the one target to send next, replacing any older one.
    mutating func preview(_ target: TimeInterval, now: TimeInterval) -> Seek? {
        if let inFlight, now - inFlight.sentAt < Self.patience {
            queued = target
            return nil
        }
        return issue(target, now: now)
    }

    /// Any seek that is not a preview — a commit, a marker, a skip — goes out
    /// at once and drops a waiting preview.
    mutating func commit(_ target: TimeInterval, now: TimeInterval) -> Seek {
        queued = nil
        return issue(target, now: now)
    }

    /// The page drew seek `token`. Returns the waiting preview to send next.
    mutating func painted(token: Int, now: TimeInterval) -> Seek? {
        guard inFlight?.token == token else { return nil }
        inFlight = nil
        guard let queued else { return nil }
        self.queued = nil
        return issue(queued, now: now)
    }

    mutating func reset() {
        inFlight = nil
        queued = nil
    }

    private mutating func issue(_ target: TimeInterval, now: TimeInterval) -> Seek {
        nextToken &+= 1
        inFlight = (nextToken, now)
        return Seek(token: nextToken, target: target)
    }
}
