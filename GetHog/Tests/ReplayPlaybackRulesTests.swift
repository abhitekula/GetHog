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

    @Test("a scrub that lands where the last preview is sends nothing more")
    func landOnPreview() {
        var gate = ReplaySeekGate()
        let first = gate.preview(10, now: 0)!
        // Still drawing the landing frame: nothing to add.
        #expect(gate.land(10, now: 0.05) == nil)
        #expect(gate.painted(token: first.token, now: 0.1) == nil)
        #expect(gate.isIdle)
        // Already drawn and untouched since: nothing either.
        #expect(gate.land(10.0001, now: 0.2) == nil)
        // A different frame still goes out, and drops the waiting preview.
        _ = gate.preview(20, now: 0.3)
        _ = gate.preview(25, now: 0.31)
        let landing = gate.land(25, now: 0.32)
        #expect(landing?.target == 25)
        #expect(gate.queued == nil)
    }

    @Test("a landing after playback moved the page is sent again")
    func landAfterPlayback() {
        var gate = ReplaySeekGate()
        let first = gate.preview(10, now: 0)!
        _ = gate.painted(token: first.token, now: 0.1)
        gate.forgetDrawn()
        #expect(gate.land(10, now: 0.2)?.target == 10)
        // A commit in between is not a preview the page shows.
        var other = ReplaySeekGate()
        let commit = other.commit(10, now: 0)
        _ = other.painted(token: commit.token, now: 0.1)
        #expect(other.land(10, now: 0.2)?.target == 10)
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

    @Test("a skip says how much it skipped")
    func skipNotice() {
        let controller = playingController(totalSeconds: 600)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)

        controller.handle(message: ["type": "time", "currentTime": 6_000.0])

        #expect(controller.skipNotice?.skipped == 293)
        #expect(controller.skipNotice?.text == "Skipped 4:53 of inactivity")
        // A second skip while the notice shows adds to it.
        controller.handle(message: ["type": "seeked", "token": 1])
        controller.updateActivity(interactions: [5, 300, 400], buffered: 600, isComplete: true)
        controller.handle(message: ["type": "time", "currentTime": 300_500.0])
        #expect(controller.currentTime == 399)
        #expect(controller.skipNotice?.skipped == 293 + 98.5)

        let id = controller.skipNotice!.id
        controller.clearSkipNotice(id: id + 1)
        #expect(controller.skipNotice != nil)
        controller.clearSkipNotice(id: id)
        #expect(controller.skipNotice == nil)
    }

    @Test("rewinding into a gap after a skip plays what the viewer asked for")
    func rewindAfterSkipHolds() {
        let controller = playingController(totalSeconds: 600)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5, 300, 301], buffered: 600, isComplete: true)
        controller.handle(message: ["type": "time", "currentTime": 6_000.0])
        #expect(controller.currentTime == 299)
        controller.handle(message: ["type": "seeked", "token": 1])
        controller.handle(message: ["type": "time", "currentTime": 299_000.0])

        // Back 10 seconds lands 11 s before the next interaction: still a gap
        // by the rule, but the viewer put the playhead there.
        controller.seek(to: 289)
        controller.handle(message: ["type": "seeked", "token": 2])
        controller.handle(message: ["type": "time", "currentTime": 289_000.0])
        controller.handle(message: ["type": "time", "currentTime": 290_000.0])
        #expect(controller.currentTime == 290)
    }

    @Test("the hold ends at the next interaction, and skipping resumes after it")
    func holdReleases() {
        let controller = playingController(totalSeconds: 900)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5, 300, 800], buffered: 900, isComplete: true)

        controller.seek(to: 100)
        controller.handle(message: ["type": "seeked", "token": 1])
        controller.handle(message: ["type": "time", "currentTime": 100_000.0])
        #expect(controller.currentTime == 100)

        controller.handle(message: ["type": "time", "currentTime": 300_500.0])
        #expect(controller.currentTime == 799)
    }

    @Test("switching skip on clears a hold; a hand-off seek never sets one")
    func toggleAndHandoffSkip() {
        let controller = playingController(totalSeconds: 600)
        controller.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)
        controller.seek(to: 100)
        controller.handle(message: ["type": "seeked", "token": 1])
        controller.handle(message: ["type": "time", "currentTime": 100_000.0])
        controller.setSkipInactive(true)
        #expect(controller.currentTime == 299)

        let handoff = playingController(totalSeconds: 600)
        handoff.setSkipInactive(true)
        handoff.updateActivity(interactions: [5, 300], buffered: 600, isComplete: true)
        handoff.seek(to: 100, resume: true, byViewer: false)
        handoff.handle(message: ["type": "seeked", "token": 1])
        handoff.handle(message: ["type": "time", "currentTime": 100_000.0])
        #expect(handoff.currentTime == 299)
    }

    @Test("trailing inactivity skips to the end at any speed")
    func trailingAtSpeed() {
        let controller = playingController(totalSeconds: 600)
        controller.setSpeed(4)
        controller.setSkipInactive(true)
        controller.updateActivity(interactions: [5], buffered: 600, isComplete: true)

        controller.handle(message: ["type": "time", "currentTime": 6_000.0])

        #expect(controller.currentTime == 600)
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

@Suite("Replay renderer payloads")
struct ReplayPayloadTests {
    private func event(_ index: Int, bytes: Int) -> SnapshotEvent {
        SnapshotEvent(
            windowID: "w",
            type: 3,
            timestamp: Double(index),
            event: .object(["i": .number(Double(index)), "pad": .string(String(repeating: "x", count: bytes))])
        )
    }

    @Test("appends split into JSON arrays near the piece size, keeping every event in order")
    func piecesKeepEvents() throws {
        let events = (0..<10).map { event($0, bytes: 100) }
        let pieces = try #require(ReplayPlayerController.encode(events, pieceBytes: 350))
        #expect(pieces.count > 1)

        var indices: [Int] = []
        for piece in pieces {
            let array = try #require(
                try JSONSerialization.jsonObject(with: Data(piece.utf8)) as? [[String: Any]]
            )
            #expect(!array.isEmpty)
            indices += array.compactMap { $0["i"] as? Int }
        }
        #expect(indices == Array(0..<10))
    }

    @Test("an event bigger than the piece size still travels, alone")
    func oversizedEvent() throws {
        let pieces = try #require(ReplayPlayerController.encode([event(0, bytes: 1_000)], pieceBytes: 10))
        #expect(pieces.count == 1)
    }

    @Test("boot sends one array")
    func bootIsOnePiece() throws {
        let pieces = try #require(ReplayPlayerController.encode((0..<10).map { event($0, bytes: 100) }, pieceBytes: nil))
        #expect(pieces.count == 1)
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
        let late = ReplayLoader.merge(
            [interaction(at: 5_000), interaction(at: 3_000), interaction(at: 9_000, source: 0)],
            archive: [],
            diagnostics: ReplayDiagnostics(),
            interactions: []
        )
        #expect(late.interactions == [3_000, 5_000])
        #expect(late.batch.map(\.timestamp) == [3_000, 5_000, 9_000])

        let early = ReplayLoader.merge(
            [interaction(at: 1_000), interaction(at: 4_000)],
            archive: late.archive,
            diagnostics: late.diagnostics,
            interactions: late.interactions
        )
        #expect(early.interactions == [1_000, 3_000, 4_000, 5_000])
        #expect(early.archive.map(\.timestamp) == [1_000, 3_000, 4_000, 5_000, 9_000])
    }
}
