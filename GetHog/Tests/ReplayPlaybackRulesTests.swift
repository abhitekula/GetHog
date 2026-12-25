import Foundation
import Testing

@testable import GetHog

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
