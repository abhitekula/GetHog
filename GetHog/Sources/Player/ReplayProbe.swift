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
@MainActor
@Observable
final class ReplayProbeRunner {
    struct ScrubRequest: Equatable {
        let id: Int
        let path: [TimeInterval]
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

    func run(
        controller: ReplayPlayerController,
        loader: ReplayLoader,
        duration: @escaping @MainActor () -> TimeInterval
    ) async {
        guard ReplayProbe.isEnabled, !hasRun else { return }
        hasRun = true

        guard await wait(seconds: 90, until: {
            controller.isReady && self.isTransportAttached && (loader.bufferedSeconds >= 90 || loader.isComplete)
        }) else {
            ReplayProbe.log("abort reason=not-ready buffered=\(Int(loader.bufferedSeconds))")
            return
        }
        ReplayProbe.log(
            "begin duration=\(Int(duration())) events=\(loader.archivedEventCount) buffered=\(Int(loader.bufferedSeconds))"
        )
        monitor.start()
        // A run lasts minutes with nobody touching the phone; auto-lock would
        // end it halfway.
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        try? await Task.sleep(for: .seconds(2))

        // 1. A minute of ordinary playback at 1x, then at 4x.
        mark("play1x", controller)
        controller.setSkipInactive(false)
        controller.setSpeed(1)
        controller.seek(to: 0, resume: true)
        try? await Task.sleep(for: .seconds(60))
        mark("play4x", controller)
        controller.setSpeed(4)
        try? await Task.sleep(for: .seconds(60))
        // Playback across the buffer's edge at 2x, so a chunk lands mid-play.
        mark("play-edge", controller)
        let edge = loader.bufferedSeconds
        controller.setSpeed(2)
        controller.seek(to: max(0, edge - 70), resume: true)
        try? await Task.sleep(for: .seconds(40))
        ReplayProbe.log(String(format: "edge from=%.0f buffered=%.0f position=%.1f", edge, loader.bufferedSeconds, controller.currentTime))
        controller.pause()
        controller.setSpeed(1)
        try? await Task.sleep(for: .seconds(2))

        // 2. A fixed scrub: two minutes forward, four back, two forward again.
        let origin = min(max(controller.currentTime, 150), max(0, loader.bufferedSeconds - 130))
        let path = Self.ramp(from: origin, to: origin + 120, samples: 120)
            + Self.ramp(from: origin + 120, to: max(0, origin - 120), samples: 240)
            + Self.ramp(from: max(0, origin - 120), to: origin, samples: 120)
        mark("scrub", controller)
        await scrub(path)
        ReplayProbe.log(String(format: "scrub-end epoch=%.0f target=%.1f", Date().timeIntervalSince1970 * 1_000, origin))
        try? await Task.sleep(for: .seconds(3))
        ReplayProbe.log(String(format: "scrub-settled position=%.1f", controller.currentTime))

        // 3. Skip inactive over long gaps: once arriving with skip on, once
        //    switching it on in the middle of a gap.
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

        mark("done", controller)
        monitor.stop()
        ReplayProbe.log("end")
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
            format: "skip-cross gap=%.0f-%.0f length=%.0f crossedAfterMS=%@ maxPosition=%.1f afterFive=%.1f buffered=%.0f finished=%@",
            gap.start, gap.end, gap.end - gap.start,
            crossed.map { String(format: "%.0f", $0 * 1_000) } ?? "never",
            maximum, controller.currentTime, loader.bufferedSeconds,
            controller.didFinish ? "yes" : "no"
        ))
    }

    private func mark(_ next: String, _ controller: ReplayPlayerController) {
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
