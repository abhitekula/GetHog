import Foundation

/// What playback knows about where the user was active, as offsets in seconds
/// from the first snapshot event, and how much of the recording that covers.
struct ReplayActivity: Equatable, Sendable {
    /// Sorted ascending. rrweb's own definition of a user interaction; see
    /// `SnapshotEvent.isUserInteraction`.
    var interactions: [TimeInterval] = []
    /// Seconds of the recording the renderer can actually play.
    var coverage: TimeInterval = 0
    var isComplete = false
    var duration: TimeInterval = 0
}

/// The skip-inactive rule, done by the app instead of by rrweb.
///
/// rrweb's version looked for the next interaction by walking every event from
/// the first one, for every event it played — quadratic over a long recording —
/// and then fast-forwarded through the gap at up to 360x, playing every change
/// in it over about five seconds, which also outran the prefetch buffer. This
/// keeps rrweb's threshold (a gap counts when it is longer than ten seconds of
/// playback at the current speed) and replaces the fast-forward with one jump.
enum ReplayInactivitySkip {
    /// rrweb's `inactivePeriodThreshold`, in seconds of playback at 1x.
    static let threshold: TimeInterval = 10
    /// How far before the next interaction a jump lands, so the viewer sees
    /// the activity begin rather than arrive mid-gesture.
    static let leadIn: TimeInterval = 1

    enum Decision: Equatable {
        /// Keep playing.
        case none
        /// Seek here and keep playing.
        case jump(to: TimeInterval)
        /// The gap runs past what is loaded: fetch through here, then decide
        /// again. Playback carries on at its own speed meanwhile; it no longer
        /// races ahead of the buffer.
        case awaitCoverage(through: TimeInterval)
    }

    /// - Parameter lookahead: how far past the loaded data to ask for when the
    ///   end of a gap is not loaded yet.
    static func decide(
        position: TimeInterval,
        speed: Double,
        activity: ReplayActivity,
        lookahead: TimeInterval
    ) -> Decision {
        let gapThreshold = threshold * max(1, speed)
        let position = max(0, position)
        let end = activity.isComplete ? activity.duration : activity.coverage

        if let next = firstInteraction(after: position, in: activity.interactions), next <= end {
            return next - position > gapThreshold ? .jump(to: next - leadIn) : .none
        }
        // Nothing loaded says when activity resumes.
        if activity.isComplete {
            // Trailing inactivity: rrweb raced to the end, so go there.
            return end - position > gapThreshold ? .jump(to: end) : .none
        }
        // At least this much of the gap is known; where it ends is not.
        guard activity.coverage - position > gapThreshold else { return .none }
        return .awaitCoverage(through: activity.coverage + lookahead)
    }

    /// The first interaction strictly after `position`, by binary search.
    static func firstInteraction(after position: TimeInterval, in sorted: [TimeInterval]) -> TimeInterval? {
        var low = 0
        var high = sorted.count
        while low < high {
            let middle = (low + high) / 2
            if sorted[middle] <= position {
                low = middle + 1
            } else {
                high = middle
            }
        }
        return low < sorted.count ? sorted[low] : nil
    }
}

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
    /// The preview in flight, if the seek in flight is one.
    private var inFlightPreview: TimeInterval?
    /// The preview the page last drew, while nothing has moved it since.
    private var drawnPreview: TimeInterval?

    var isIdle: Bool { inFlight == nil }

    /// Idle, or waiting on a seek past `patience` that is never coming.
    func isSettled(now: TimeInterval) -> Bool {
        guard let inFlight else { return true }
        return now - inFlight.sentAt >= Self.patience
    }

    /// A scrub preview: sent now when nothing is in flight, otherwise kept
    /// as the one target to send next, replacing any older one.
    mutating func preview(_ target: TimeInterval, now: TimeInterval) -> Seek? {
        if let inFlight, now - inFlight.sentAt < Self.patience {
            queued = target
            return nil
        }
        return issue(target, now: now, isPreview: true)
    }

    /// Any seek that is not a preview — a commit, a marker, a skip — goes out
    /// at once and drops a waiting preview.
    mutating func commit(_ target: TimeInterval, now: TimeInterval) -> Seek {
        queued = nil
        return issue(target, now: now)
    }

    /// The paused landing at the end of a scrub: nothing to send when the page
    /// is already drawing, or has drawn, that very frame.
    ///
    /// A finger usually rests before it lifts, so the last preview is the
    /// landing. Sending it again queued a second identical seek behind the
    /// first — a whole extra seek, measured at 80 ms on a page slowed to
    /// 80 ms a seek, before the scrub settled.
    mutating func land(_ target: TimeInterval, now: TimeInterval) -> Seek? {
        let shown: TimeInterval?
        if let inFlight, now - inFlight.sentAt < Self.patience {
            shown = inFlightPreview
        } else {
            shown = inFlight == nil ? drawnPreview : nil
        }
        if let shown, Self.sameFrame(shown, target) {
            queued = nil
            return nil
        }
        return commit(target, now: now)
    }

    /// Playback moved the page away from the last drawn preview.
    mutating func forgetDrawn() {
        drawnPreview = nil
    }

    /// The page seeks to whole milliseconds.
    private static func sameFrame(_ a: TimeInterval, _ b: TimeInterval) -> Bool {
        Int(a * 1000) == Int(b * 1000)
    }

    /// The page drew seek `token`. Returns the waiting preview to send next.
    mutating func painted(token: Int, now: TimeInterval) -> Seek? {
        guard inFlight?.token == token else { return nil }
        inFlight = nil
        drawnPreview = inFlightPreview
        inFlightPreview = nil
        guard let queued else { return nil }
        self.queued = nil
        return issue(queued, now: now, isPreview: true)
    }

    mutating func reset() {
        inFlight = nil
        queued = nil
        inFlightPreview = nil
        drawnPreview = nil
    }

    private mutating func issue(_ target: TimeInterval, now: TimeInterval, isPreview: Bool = false) -> Seek {
        nextToken &+= 1
        inFlight = (nextToken, now)
        inFlightPreview = isPreview ? target : nil
        drawnPreview = nil
        return Seek(token: nextToken, target: target)
    }
}
