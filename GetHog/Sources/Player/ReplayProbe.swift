#if DEBUG && os(iOS)
import Foundation
import QuartzCore
import UIKit
import GetHogKit

/// DEBUG-only replay measurement, for putting a stutter in numbers.
///
/// Inert unless the app is launched with `GETHOG_REPLAY_PROBE=1`, which also
/// asks the page to time its own frames and seeks. Paired with
/// `GETHOG_SOLO_RECORDING=<id>`, the inline player runs one fixed scenario —
/// a minute at 1x, a minute at 4x, a scrub forward and back, and two passes
/// over long inactive gaps with skip on — and writes one line per phase to
/// stdout and to `GETHOG_REQUEST_TRACE`.
enum ReplayProbe {
    static let isEnabled = ProcessInfo.processInfo.environment["GETHOG_REPLAY_PROBE"] != nil

    static func log(_ line: String) {
        RequestTrace.record("probe \(line)")
        print("REPLAYPROBE \(line)")
    }

    static func describe(_ body: [String: Any]) -> String {
        body.keys.sorted()
            .filter { $0 != "type" && $0 != "rendererGeneration" }
            .map { "\($0)=\(body[$0].map { "\($0)" } ?? "nil")" }
            .joined(separator: " ")
    }

    /// rrweb's own notion of a user interaction: an incremental snapshot whose
    /// source is mouse move, mouse interaction, scroll, viewport resize or input.
    static func interactionOffsets(_ events: [SnapshotEvent]) -> [TimeInterval] {
        guard let first = events.first?.timestamp else { return [] }
        return events.compactMap { event in
            guard event.isUserInteraction else { return nil }
            return (event.timestamp - first) / 1_000
        }
    }

    /// Inactive stretches of at least `minimum` seconds, earliest first.
    static func gaps(in offsets: [TimeInterval], minimum: TimeInterval) -> [(start: TimeInterval, end: TimeInterval)] {
        zip(offsets, offsets.dropFirst()).compactMap { start, end in
            end - start >= minimum ? (start, end) : nil
        }
    }
}

/// Main-thread frame gaps, from a display link, for the native half of the
/// picture: the scrubber knob and time label are SwiftUI, not web content.
@MainActor
final class ReplayNativeFrameMonitor: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var gaps: [Double] = []

    func start() {
        guard link == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        if let last { gaps.append((link.timestamp - last) * 1_000) }
        last = link.timestamp
    }

    func flush() -> String {
        defer { gaps.removeAll(keepingCapacity: true) }
        guard !gaps.isEmpty else { return "nativeFrames=0" }
        let sorted = gaps.sorted()
        let p95 = sorted[min(sorted.count - 1, Int(0.95 * Double(sorted.count)))]
        let long50 = gaps.filter { $0 > 50 }.count
        return String(
            format: "nativeFrames=%d nativeP95=%.1f nativeMax=%.1f nativeLong50=%d",
            gaps.count, p95, sorted.last ?? 0, long50
        )
    }
}

/// Runs the fixed measurement scenario against the inline player once.
///
/// `GETHOG_REPLAY_PROBE_SCENARIO` picks it: `full` (default) plays, scrubs and
/// skips; `scrub` only scrubs; `skipspeed` crosses gaps at 2x and 4x and runs
/// into the end of the recording. `GETHOG_REPLAY_SEEK_STALL_MS` holds the
/// page's main thread that long on every seek, to stand in for a device
/// that draws a seek far slower than the simulator.
@MainActor
@Observable
final class ReplayProbeRunner {
    struct ScrubRequest: Equatable {
        let id: Int
        let path: [TimeInterval]
    }

    static var scenario: String {
        ProcessInfo.processInfo.environment["GETHOG_REPLAY_PROBE_SCENARIO"] ?? "full"
    }

    static var seekStallMS: Int {
        Int(ProcessInfo.processInfo.environment["GETHOG_REPLAY_SEEK_STALL_MS"] ?? "") ?? 0
    }

    /// Picked up by the transport bar, which drags its own slider through
    /// `path`, one sample per 16 ms, through the same callbacks a finger
    /// drives. Observed, so the bar runs it with its *current* inputs — a
    /// closure registered once would keep the buffer size it saw at launch.
    private(set) var scrubRequest: ScrubRequest?
    @ObservationIgnored var isTransportAttached = false
    @ObservationIgnored private var scrubDone: CheckedContinuation<Void, Never>?

    @ObservationIgnored private var hasRun = false
    @ObservationIgnored private let monitor = ReplayNativeFrameMonitor()
    @ObservationIgnored private var phase = "boot"

    func finishScrub() {
        scrubDone?.resume()
        scrubDone = nil
    }

    private func scrub(_ path: [TimeInterval]) async {
        await withCheckedContinuation { continuation in
            scrubDone = continuation
            scrubRequest = ScrubRequest(id: (scrubRequest?.id ?? 0) + 1, path: path)
        }
    }

    /// One line per finger sample batch: epoch of each sample and where the
    /// finger put the knob, for lining up against what the page drew.
    static func logFinger(_ samples: [(epoch: Double, position: TimeInterval)], liftEpoch: Double) {
        guard let first = samples.first else { return }
        let body = samples.map { String(format: "%.1f:%.3f", $0.epoch - first.epoch, $0.position) }
            .joined(separator: ",")
        log(String(format: "finger t0=%.1f lift=%.1f samples=%@", first.epoch, liftEpoch, body))
    }

    private static func log(_ line: String) { ReplayProbe.log(line) }

    func run(
        controller: ReplayPlayerController,
        loader: ReplayLoader,
        duration: @escaping @MainActor () -> TimeInterval
    ) async {
        guard ReplayProbe.isEnabled, !hasRun else { return }
        hasRun = true
        let scenario = Self.scenario

        guard await wait(seconds: 150, until: {
            controller.isReady && self.isTransportAttached && (loader.bufferedSeconds >= 300 || loader.isComplete)
        }) else {
            ReplayProbe.log("abort reason=not-ready buffered=\(Int(loader.bufferedSeconds))")
            return
        }
        ReplayProbe.log(
            "begin scenario=\(scenario) stallMS=\(Self.seekStallMS) duration=\(Int(duration())) events=\(loader.archivedEventCount) buffered=\(Int(loader.bufferedSeconds))"
        )
        monitor.start()
        // A run lasts minutes with nobody touching the phone; auto-lock would
        // end it halfway.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        try? await Task.sleep(for: .seconds(2))

        if scenario == "full" {
            await playPhases(controller: controller, loader: loader)
        }
        if scenario == "full" || scenario == "scrub" {
            await scrubPhases(controller: controller, loader: loader)
        }
        if scenario == "full" {
            await skipPhases(controller: controller, loader: loader)
        }
        if scenario == "skipspeed" {
            await skipSpeedPhases(controller: controller, loader: loader, duration: duration)
        }

        mark("done", controller)
        monitor.stop()
        // The page reports the last phase asynchronously.
        try? await Task.sleep(for: .seconds(1))
        ReplayProbe.log("end")
    }

    // 1. A minute of ordinary playback at 1x, then at 4x, then across the
    //    buffer's edge at 2x so a chunk lands mid-play.
    private func playPhases(controller: ReplayPlayerController, loader: ReplayLoader) async {
        mark("play1x", controller)
        controller.setSkipInactive(false)
        controller.setSpeed(1)
        controller.seek(to: 0, resume: true)
        try? await Task.sleep(for: .seconds(60))
        mark("play4x", controller)
        controller.setSpeed(4)
        try? await Task.sleep(for: .seconds(60))
        mark("play-edge", controller)
        let edge = loader.bufferedSeconds
        controller.setSpeed(2)
        controller.seek(to: max(0, edge - 70), resume: true)
        try? await Task.sleep(for: .seconds(40))
        ReplayProbe.log(String(format: "edge from=%.0f buffered=%.0f position=%.1f", edge, loader.bufferedSeconds, controller.currentTime))
        controller.pause()
        controller.setSpeed(1)
        try? await Task.sleep(for: .seconds(2))
    }

    // 2. Four drags, each from rest and each ending with a lift: slow, fast
    //    forward, fast back (the expensive direction: rrweb rebuilds from the
    //    last full snapshot), and a quick back and forth.
    private func scrubPhases(controller: ReplayPlayerController, loader: ReplayLoader) async {
        controller.pause()
        controller.setSkipInactive(false)
        controller.setSpeed(1)
        let origin = min(300, max(0, (loader.bufferedSeconds - 60) / 2))
        let reach = min(250, max(0, loader.bufferedSeconds - 50 - origin))
        let wiggle = [origin, origin + 60, origin - 60, origin + 60, origin - 60, origin]
            .map { min(max(0, $0), loader.bufferedSeconds - 10) }
        let segments: [(String, [TimeInterval])] = [
            ("scrub-slow", Self.ramp(from: origin, to: origin + 30, samples: 180)),
            ("scrub-fastfwd", Self.ramp(from: origin + 30, to: origin + reach, samples: 30)),
            ("scrub-fastback", Self.ramp(from: origin + reach, to: max(0, origin - 200), samples: 30)),
            ("scrub-wiggle", zip(wiggle, wiggle.dropFirst()).flatMap { Self.ramp(from: $0, to: $1, samples: 15) }),
            // A finger usually rests before it lifts: a short drag, then about
            // a third of a second still.
            ("scrub-rest", Self.ramp(from: origin, to: origin + 20, samples: 60)
                + Array(repeating: origin + 20, count: 20)),
        ]
        for (name, path) in segments {
            guard let start = path.first else { continue }
            controller.seek(to: start, resume: false)
            try? await Task.sleep(for: .seconds(2))
            mark(name, controller)
            await scrub(path)
            try? await Task.sleep(for: .milliseconds(2500))
            ReplayProbe.log(String(
                format: "scrub-settled phase=%@ final=%.3f position=%.3f",
                name, path.last ?? 0, controller.currentTime
            ))
        }
    }

    // 3. Skip inactive over long gaps: once arriving with skip on, once
    //    switching it on in the middle of a gap.
    private func skipPhases(controller: ReplayPlayerController, loader: ReplayLoader) async {
        let gaps = ReplayProbe.gaps(
            in: ReplayProbe.interactionOffsets(loader.archivedEvents),
            minimum: 30
        )
        ReplayProbe.log("gaps count=\(gaps.count) first=\(gaps.prefix(4).map { "\(Int($0.start))-\(Int($0.end))" })")
        if let gap = gaps.first {
            mark("skip-arrive", controller)
            controller.seek(to: max(0, gap.start - 2), resume: false)
            try? await Task.sleep(for: .seconds(1))
            controller.setSkipInactive(true)
            controller.play()
            await measureCrossing(gap: gap, controller: controller, loader: loader)
            controller.pause()
            controller.setSkipInactive(false)
        }
        if let gap = gaps.dropFirst().first ?? gaps.first {
            mark("skip-toggle", controller)
            let middle = (gap.start + gap.end) / 2
            controller.seek(to: middle, resume: true)
            try? await Task.sleep(for: .seconds(1))
            controller.setSkipInactive(true)
            await measureCrossing(gap: gap, controller: controller, loader: loader)
            controller.pause()
            controller.setSkipInactive(false)
        }
    }

    // 4. Gaps crossed at 2x and 4x, where a gap has to be longer to count,
    //    and inactivity that runs to the end of the recording.
    private func skipSpeedPhases(
        controller: ReplayPlayerController,
        loader: ReplayLoader,
        duration: @escaping @MainActor () -> TimeInterval
    ) async {
        for speed in [2.0, 4.0] {
            let offsets = ReplayProbe.interactionOffsets(loader.archivedEvents)
            let gaps = ReplayProbe.gaps(in: offsets, minimum: 10 * speed + 10)
                .filter { $0.end < loader.bufferedSeconds - 5 }
            guard let gap = gaps.first else {
                ReplayProbe.log("skip-speed speed=\(speed) none")
                continue
            }
            mark("skip-\(Int(speed))x", controller)
            controller.pause()
            controller.setSkipInactive(false)
            controller.setSpeed(speed)
            controller.seek(to: max(0, gap.start - 2), resume: false)
            try? await Task.sleep(for: .seconds(1))
            controller.setSkipInactive(true)
            controller.play()
            await measureCrossing(gap: gap, controller: controller, loader: loader)
            controller.pause()
            controller.setSkipInactive(false)
        }

        // Load to the end: park near it and let the loader catch up.
        controller.setSpeed(1)
        controller.seek(to: max(0, duration() - 30), resume: false)
        let loaded = await wait(seconds: 240) { loader.isComplete }
        let offsets = ReplayProbe.interactionOffsets(loader.archivedEvents)
        guard loaded, let last = offsets.last else {
            ReplayProbe.log("skip-end skipped complete=\(loader.isComplete) buffered=\(Int(loader.bufferedSeconds))")
            return
        }
        let end = duration()
        for speed in [1.0, 4.0] {
            mark("skip-end-\(Int(speed))x", controller)
            controller.pause()
            controller.setSkipInactive(false)
            controller.setSpeed(speed)
            controller.seek(to: max(0, last - 2), resume: false)
            try? await Task.sleep(for: .seconds(1))
            controller.setSkipInactive(true)
            controller.play()
            let began = Date()
            var finishedAfter: TimeInterval?
            while Date().timeIntervalSince(began) < 30 {
                if controller.didFinish {
                    finishedAfter = Date().timeIntervalSince(began)
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            try? await Task.sleep(for: .seconds(2))
            ReplayProbe.log(String(
                format: "skip-end speed=%.0f lastInteraction=%.1f end=%.1f trailing=%.0f finishedAfterMS=%@ position=%.1f",
                speed, last, end, end - last,
                finishedAfter.map { String(format: "%.0f", $0 * 1_000) } ?? "never",
                controller.currentTime
            ))
            controller.pause()
            controller.setSkipInactive(false)
        }
    }

    private func measureCrossing(
        gap: (start: TimeInterval, end: TimeInterval),
        controller: ReplayPlayerController,
        loader: ReplayLoader
    ) async {
        let began = Date()
        var maximum = controller.currentTime
        var crossed: TimeInterval?
        while Date().timeIntervalSince(began) < 30 {
            maximum = max(maximum, controller.currentTime)
            if controller.currentTime >= gap.end - 1 {
                crossed = Date().timeIntervalSince(began)
                break
            }
            if controller.didFinish { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        // Then watch the next five seconds: skipping should land and play on
        // at normal speed, not overshoot the buffer.
        try? await Task.sleep(for: .seconds(5))
        ReplayProbe.log(String(
            format: "skip-cross speed=%.0f gap=%.0f-%.0f length=%.0f crossedAfterMS=%@ maxPosition=%.1f afterFive=%.1f buffered=%.0f finished=%@",
            controller.speed, gap.start, gap.end, gap.end - gap.start,
            crossed.map { String(format: "%.0f", $0 * 1_000) } ?? "never",
            maximum, controller.currentTime, loader.bufferedSeconds,
            controller.didFinish ? "yes" : "no"
        ))
    }

    private func mark(_ next: String, _ controller: ReplayPlayerController) {
        controller.probeSeekStall(Self.seekStallMS)
        ReplayProbe.log("native phase=\(phase) \(monitor.flush())")
        phase = next
        controller.probeMark(next)
    }

    private func wait(seconds: TimeInterval, until condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return condition()
    }

    private static func ramp(from start: TimeInterval, to end: TimeInterval, samples: Int) -> [TimeInterval] {
        (1...samples).map { start + (end - start) * Double($0) / Double(samples) }
    }
}
#endif
