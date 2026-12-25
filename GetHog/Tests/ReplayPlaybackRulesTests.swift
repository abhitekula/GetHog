import Foundation
import GetHogKit
import Testing

@testable import GetHog

@Suite("Replay skip-inactive rule")
struct ReplayInactivitySkipTests {
    private func activity(
        _ interactions: [TimeInterval],
        coverage: TimeInterval,
        complete: Bool = false,
        duration: TimeInterval? = nil
    ) -> ReplayActivity {
        ReplayActivity(
            interactions: interactions,
            coverage: coverage,
            isComplete: complete,
            duration: duration ?? coverage
        )
    }

    private func decide(
        at position: TimeInterval,
        speed: Double = 1,
        _ activity: ReplayActivity
    ) -> ReplayInactivitySkip.Decision {
        ReplayInactivitySkip.decide(position: position, speed: speed, activity: activity, lookahead: 60)
    }

    @Test("a gap longer than ten seconds is one jump to just before the next interaction")
    func jumpsLongGap() {
        let known = activity([5, 120, 121], coverage: 300)
        #expect(decide(at: 6, known) == .jump(to: 119))
    }

    @Test("a gap of ten seconds or less plays through")
    func playsShortGap() {
        let known = activity([5, 15, 30], coverage: 300)
        #expect(decide(at: 5.5, known) == .none)
        // After the jump lands a second before the interaction, it stays put.
        #expect(decide(at: 119, activity([5, 120], coverage: 300)) == .none)
    }

    @Test("the threshold is ten seconds of playback at the current speed, as rrweb's is")
    func thresholdScalesWithSpeed() {
        let known = activity([0, 30], coverage: 300)
        #expect(decide(at: 1, speed: 1, known) == .jump(to: 29))
        #expect(decide(at: 1, speed: 4, known) == .none)
        #expect(decide(at: 1, speed: 2, known) == .jump(to: 29))
    }

    @Test("switching skip on in the middle of a gap jumps from where the playhead is")
    func jumpsFromMidGap() {
        let known = activity([10, 500], coverage: 600)
        #expect(decide(at: 250, known) == .jump(to: 499))
        // Close to the end of the gap there is nothing left worth skipping.
        #expect(decide(at: 495, known) == .none)
    }

    @Test("a gap that runs past the loaded data waits for coverage instead of racing on")
    func awaitsCoverage() {
        let known = activity([10], coverage: 100)
        #expect(decide(at: 20, known) == .awaitCoverage(through: 160))
        // An interaction beyond the coverage is not trusted yet either.
        #expect(decide(at: 20, activity([10, 400], coverage: 100)) == .awaitCoverage(through: 160))
        // Too little of the gap is known to call it one.
        #expect(decide(at: 95, known) == .none)
    }

    @Test("trailing inactivity in a complete recording jumps to the end")
    func jumpsToEnd() {
        let known = activity([10], coverage: 400, complete: true, duration: 400)
        #expect(decide(at: 11, known) == .jump(to: 400))
        #expect(decide(at: 395, known) == .none)
    }

    @Test("a gap before the first interaction counts")
    func leadingGap() {
        #expect(decide(at: 0, activity([45], coverage: 100)) == .jump(to: 44))
    }

    @Test("the next interaction is found by binary search, strictly after the playhead")
    func firstInteraction() {
        let sorted: [TimeInterval] = [1, 2, 2, 5, 9]
        #expect(ReplayInactivitySkip.firstInteraction(after: 0, in: sorted) == 1)
        #expect(ReplayInactivitySkip.firstInteraction(after: 2, in: sorted) == 5)
        #expect(ReplayInactivitySkip.firstInteraction(after: 4.9, in: sorted) == 5)
        #expect(ReplayInactivitySkip.firstInteraction(after: 9, in: sorted) == nil)
        #expect(ReplayInactivitySkip.firstInteraction(after: 0, in: []) == nil)
    }
}

@Suite("Replay seek gate")
struct ReplaySeekGateTests {
    @Test("one preview in flight; the newest of the waiting targets goes next")
    func newestWins() {
        var gate = ReplaySeekGate()
        let first = gate.preview(10, now: 0)
        #expect(first?.target == 10)
        #expect(gate.preview(11, now: 0.01) == nil)
        #expect(gate.preview(12, now: 0.02) == nil)
        #expect(gate.queued == 12)

        let next = gate.painted(token: first!.token, now: 0.1)
        #expect(next?.target == 12)
        #expect(gate.queued == nil)
        #expect(!gate.isIdle)
        #expect(gate.painted(token: next!.token, now: 0.2) == nil)
        #expect(gate.isIdle)
    }

    @Test("a commit goes out at once and drops the waiting preview")
    func commitDropsQueue() {
        var gate = ReplaySeekGate()
        let first = gate.preview(10, now: 0)!
        _ = gate.preview(20, now: 0.05)
        let commit = gate.commit(30, now: 0.06)
        #expect(commit.target == 30)
        #expect(gate.queued == nil)
        // The stale preview's paint report releases nothing.
        #expect(gate.painted(token: first.token, now: 0.1) == nil)
        #expect(!gate.isIdle)
        #expect(gate.painted(token: commit.token, now: 0.2) == nil)
        #expect(gate.isIdle)
    }

    @Test("a seek that is never acknowledged does not latch the scrub")
    func patience() {
        var gate = ReplaySeekGate()
        _ = gate.preview(10, now: 0)
        #expect(gate.preview(11, now: 0.5) == nil)
        let late = gate.preview(12, now: ReplaySeekGate.patience + 0.01)
        #expect(late?.target == 12)
    }

    @Test("reset forgets the seek in flight and the waiting one")
    func resetClears() {
        var gate = ReplaySeekGate()
        _ = gate.preview(10, now: 0)
        _ = gate.preview(11, now: 0)
        gate.reset()
        #expect(gate.isIdle)
        #expect(gate.queued == nil)
        #expect(gate.preview(12, now: 0)?.target == 12)
    }
}

@Suite("Replay controller skip and seek wiring")
@MainActor
struct ReplayControllerPlaybackTests {
    private func playingController(totalSeconds: Double) -> ReplayPlayerController {
        let controller = ReplayPlayerController()
        controller.handle(message: ["type": "ready", "totalTime": totalSeconds * 1_000])
        controller.play()
        return controller
    }

    @Test("a playhead tick inside a long gap jumps the clock to just before the next interaction")
    func tickJumps() {
        let controller = playingController(totalSeconds: 600)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)

        controller.handle(message: ["type": "time", "currentTime": 6_000.0])

        #expect(controller.currentTime == 299)
        #expect(controller.isPlaying)
    }

    @Test("with skip off, the same tick plays on")
    func skipOffPlaysOn() {
        let controller = playingController(totalSeconds: 600)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)

        controller.handle(message: ["type": "time", "currentTime": 6_000.0])

        #expect(controller.currentTime == 6)
    }

    @Test("turning skip on mid-gap jumps at once")
    func toggleJumps() {
        let controller = playingController(totalSeconds: 600)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)
        controller.handle(message: ["type": "time", "currentTime": 150_000.0])

        controller.setSkipInactive(true)

        #expect(controller.currentTime == 299)
    }

    @Test("a gap past the loaded data asks for coverage and says so, without jumping")
    func asksForCoverage() {
        let controller = playingController(totalSeconds: 100)
        var asked: [TimeInterval] = []
        controller.onCoverageNeeded = { asked.append($0) }
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5], buffered: 100, isComplete: false)

        controller.handle(message: ["type": "time", "currentTime": 20_000.0])
        controller.handle(message: ["type": "time", "currentTime": 20_500.0])

        #expect(controller.currentTime == 20.5)
        #expect(asked == [160])
        #expect(controller.skipStatus == ReplayPlayerController.skipLoadingStatus)
    }

    @Test("a jump never lands past what this renderer has been given")
    func capsAtRendererDuration() {
        // The loader has fetched 600 s, but this renderer holds only 100 s.
        let controller = playingController(totalSeconds: 100)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)

        controller.handle(message: ["type": "time", "currentTime": 20_000.0])

        #expect(controller.currentTime == 20)
    }

    @Test("scrub previews leave the published clock alone; the commit moves it")
    func previewsDoNotMoveClock() {
        let controller = playingController(totalSeconds: 600)
        controller.pause()
        controller.previewSeek(to: 100)
        controller.previewSeek(to: 200)
        #expect(controller.currentTime == 0)

        controller.seek(to: 250, resume: false)
        #expect(controller.currentTime == 250)
    }
}

@Suite("Replay interaction index")
struct ReplayInteractionIndexTests {
    private func interaction(at timestamp: Double, source: Int = 2) -> SnapshotEvent {
        SnapshotEvent(
            windowID: "w",
            type: 3,
            timestamp: timestamp,
            event: .object(["type": .number(3), "data": .object(["source": .number(Double(source))])])
        )
    }

    @Test("rrweb's interaction sources count; mutations and other event types do not")
    func interactionSources() {
        #expect(interaction(at: 0, source: 1).isUserInteraction)
        #expect(interaction(at: 0, source: 5).isUserInteraction)
        #expect(!interaction(at: 0, source: 0).isUserInteraction)
        #expect(!interaction(at: 0, source: 6).isUserInteraction)
        let fullSnapshot = SnapshotEvent(windowID: "w", type: 2, timestamp: 0, event: .object([:]))
        #expect(!fullSnapshot.isUserInteraction)
    }

    @Test("chunks merge into one sorted index, whatever order they arrive in")
    @MainActor
    func mergesChunks() {
        let first = ReplayLoader.mergedSorted([], [3_000, 5_000])
        #expect(first == [3_000, 5_000])
        #expect(ReplayLoader.mergedSorted(first, [1_000, 4_000]) == [1_000, 3_000, 4_000, 5_000])
        #expect(ReplayLoader.mergedSorted(first, []) == first)
    }
}
