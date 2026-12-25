import Foundation
import Observation
import GetHogKit

struct ReplayArchiveDeliveryCursor: Equatable {
    let generation: Int
    let batchIndex: Int
    let originTimestampMS: Double?
}

enum ReplayArchiveDeliveryMode: Equatable {
    case restart
    case append
}

struct ReplayArchiveDelivery {
    let mode: ReplayArchiveDeliveryMode
    let events: [SnapshotEvent]
    let cursor: ReplayArchiveDeliveryCursor
    let playheadAdjustment: TimeInterval
}

struct ReplayPendingDelivery {
    let mode: ReplayArchiveDeliveryMode
    let events: [SnapshotEvent]
    let playheadAdjustment: TimeInterval
}

/// Append-only identities for renderer delivery, separate from the globally
/// sorted archive used to boot a new renderer.
struct ReplayArchiveDeliveryLedger {
    private(set) var generation = 0
    private var batches: [[SnapshotEvent]] = []

    mutating func append(_ events: [SnapshotEvent]) {
        guard !events.isEmpty else { return }
        batches.append(events)
    }

    mutating func reset() {
        generation &+= 1
        batches.removeAll(keepingCapacity: false)
    }

    mutating func restart() {
        reset()
    }

    func delivery(
        sortedArchive: [SnapshotEvent],
        currentOriginMS: Double?,
        after cursor: ReplayArchiveDeliveryCursor?
    ) -> ReplayArchiveDelivery {
        let nextCursor = ReplayArchiveDeliveryCursor(
            generation: generation,
            batchIndex: batches.count,
            originTimestampMS: currentOriginMS
        )
        guard let cursor,
              cursor.generation == generation,
              cursor.batchIndex <= batches.count
        else {
            return ReplayArchiveDelivery(
                mode: .restart,
                events: sortedArchive,
                cursor: nextCursor,
                playheadAdjustment: Self.playheadAdjustment(
                    from: cursor?.originTimestampMS,
                    to: currentOriginMS
                )
            )
        }

        return ReplayArchiveDelivery(
            mode: .append,
            events: batches[cursor.batchIndex...].flatMap { $0 },
            cursor: nextCursor,
            playheadAdjustment: 0
        )
    }

    private static func playheadAdjustment(
        from previousOriginMS: Double?,
        to currentOriginMS: Double?
    ) -> TimeInterval {
        guard let previousOriginMS, let currentOriginMS else { return 0 }
        return (previousOriginMS - currentOriginMS) / 1_000
    }
}

/// Streams rrweb snapshot events for one recording.
///
/// This type is the *only* thing in the app that talks to the snapshot
/// endpoints. PostHog documents them as internal and subject to change without
/// notice, so every call is wrapped and every failure resolves to a value of
/// `Availability` — never a thrown error that could unwind the session screen.
/// A break here must cost the player and nothing else.
@MainActor
@Observable
final class ReplayLoader {

    enum Availability: Equatable {
        /// Nothing attempted yet.
        case idle
        /// Listing sources, or waiting for the first chunk to be playable.
        case preparing
        /// Enough data has arrived to construct a player.
        case ready
        /// Recorded by a mobile SDK: the snapshots are in a format PostHog has
        /// not open-sourced a transform for, so there is nothing to try.
        case mobileOnly
        /// The API answered, but there is no stored replay to play.
        case noData
        /// The internal API failed. The message is shown verbatim in a card.
        case unavailable(String)
    }

    // MARK: - Tuning

    /// The endpoint caps a request at 20 blobs and rejects a lone `blob_key`
    /// for `blob_v2`, so every fetch is expressed as a bounded range.
    private static let blobsPerRequest = 20

    /// Seconds of playback kept buffered ahead of the playhead.
    ///
    /// Deliberately *not* conditioned on Wi-Fi vs cellular. Fetching only what
    /// the viewer is about to watch is itself the data-saving mechanism, and
    /// connection-type branching only makes the app behave differently for
    /// reasons the user can't see. A 54-minute session is 43 blobs — three
    /// requests — and most viewers watch far less than all of it.
    static let prefetchLead: TimeInterval = 60

    /// How much to have in hand before playback starts.
    private static let initialCoverage: TimeInterval = 30

    // MARK: - Observed state

    private(set) var availability: Availability = .idle
    private(set) var isFetching = false

    /// Snapshot events fetched but not yet handed to the web player.
    private(set) var pending: [SnapshotEvent] = []
    var pendingCount: Int { pending.count }
    @ObservationIgnored private var pendingDeliveryMode: ReplayArchiveDeliveryMode = .append
    @ObservationIgnored private var pendingPlayheadAdjustment: TimeInterval = 0

    /// Snapshot events retained for the full-screen replay renderer.
    private(set) var archivedEvents: [SnapshotEvent] = []
    var archivedEventCount: Int { archivedEvents.count }
    private(set) var archiveDeliveryRevision = 0

    /// Wall-clock time of the first snapshot event. rrweb measures its offsets
    /// from this instant, so it — not `recording.start_time` — is what timeline
    /// entries must be rebased against before seeking.
    private(set) var replayStart: Date?

    /// Seconds of session covered by everything fetched so far.
    private(set) var bufferedSeconds: TimeInterval = 0

    /// Console output and network timing, read out of the same events.
    ///
    /// This is free. rrweb carries both as `type: 6` plugin events inside the
    /// blobs already being fetched to render frames, so the console and network
    /// panes add no request and consume none of the organisation-wide rate
    /// limit. They are accumulated here rather than in the view because
    /// `pending` is drained into the web player and then discarded.
    private(set) var diagnostics = ReplayDiagnostics()

    /// Timestamps (ms) of every user interaction fetched so far, sorted. The
    /// skip-inactive rule reads these instead of rrweb walking its whole event
    /// list on every event it plays.
    @ObservationIgnored private(set) var interactionTimestampsMS: [Double] = []

    /// `interactionTimestampsMS` as offsets in seconds from the first event.
    var interactionOffsets: [TimeInterval] {
        guard let firstTimestampMS else { return [] }
        return interactionTimestampsMS.map { ($0 - firstTimestampMS) / 1_000 }
    }

    private(set) var loadedRangeCount = 0
    private(set) var rangeCount = 0

    /// Set when a *later* chunk fails after playback already started. The player
    /// keeps running on what it has; this is surfaced as a footnote, not a
    /// full-screen failure.
    private(set) var streamingError: String?

    // MARK: - Internals

    @ObservationIgnored private var ranges: [BlobRange] = []
    @ObservationIgnored private var nextRangeIndex = 0
    @ObservationIgnored private var targetCoverage: TimeInterval = 0
    @ObservationIgnored private var firstTimestampMS: Double?
    @ObservationIgnored private var lastTimestampMS: Double?
    @ObservationIgnored private var hasFullSnapshot = false
    @ObservationIgnored private var totalEventCount = 0
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var archiveDeliveryLedger = ReplayArchiveDeliveryLedger()

    @ObservationIgnored private var client: PostHogClient?
    @ObservationIgnored private var projectID: Int?
    @ObservationIgnored private var recordingID: String?

    var isComplete: Bool { !ranges.isEmpty && nextRangeIndex >= ranges.count }

    /// rrweb needs at least two events and one full snapshot before it can paint
    /// a frame, so booting earlier than this just throws inside the web view.
    var canBoot: Bool { hasFullSnapshot && totalEventCount >= 2 }

    var progressFraction: Double {
        guard rangeCount > 0 else { return 0 }
        return Double(loadedRangeCount) / Double(rangeCount)
    }

    // MARK: - Lifecycle

    func start(client: PostHogClient, projectID: Int, recording: SessionRecording) async {
        RequestTrace.record("ui replay-start")
        guard availability == .idle else { return }
        let generation = loadGeneration

        // The cheapest possible check comes first: mobile recordings are never
        // attempted, so the user gets an explanation instead of a spinner that
        // resolves into a broken player.
        guard recording.isReplayable else {
            availability = .mobileOnly
            return
        }

        self.client = client
        self.projectID = projectID
        self.recordingID = recording.id
        availability = .preparing

        do {
            let data = try await client.data(
                for: PostHogAPI.snapshotSources(projectID: projectID, recordingID: recording.id)
            )
            guard generation == loadGeneration else { return }
            let listing = try SnapshotSourceListing.decode(from: data)

            guard !listing.isRealtimeOnly else {
                // An in-progress session with nothing flushed to blob storage.
                availability = .noData
                return
            }

            ranges = listing.blobRanges(maxPerRequest: Self.blobsPerRequest)
            rangeCount = ranges.count
            guard !ranges.isEmpty else {
                availability = .noData
                return
            }

            targetCoverage = Self.initialCoverage
            await pump(generation: generation)
        } catch {
            guard generation == loadGeneration else { return }
            availability = .unavailable(Self.describe(error))
        }
    }

    func retryUnavailable(
        client: PostHogClient,
        projectID: Int,
        recording: SessionRecording
    ) async {
        guard case .unavailable = availability else { return }
        reset()
        await start(client: client, projectID: projectID, recording: recording)
    }

    /// Requests that the buffer reach `seconds` of session time. Cheap to call
    /// often — it collapses into the in-flight fetch when one is running.
    func ensureCoverage(upTo seconds: TimeInterval) {
        let generation = loadGeneration
        targetCoverage = max(targetCoverage, seconds)
        guard !isFetching, !isComplete, streamingError == nil else { return }
        guard availability == .ready || availability == .preparing else { return }
        Task { await pump(generation: generation) }
    }

    /// Hands over everything fetched since the last call.
    func drainPending() -> [SnapshotEvent] {
        drainPendingDelivery().events
    }

    func drainPendingDelivery() -> ReplayPendingDelivery {
        defer {
            pending.removeAll(keepingCapacity: true)
            pendingDeliveryMode = .append
            pendingPlayheadAdjustment = 0
        }
        return ReplayPendingDelivery(
            mode: pendingDeliveryMode,
            events: pending,
            playheadAdjustment: pendingPlayheadAdjustment
        )
    }

    func archiveDelivery(after cursor: ReplayArchiveDeliveryCursor?) -> ReplayArchiveDelivery {
        archiveDeliveryLedger.delivery(
            sortedArchive: archivedEvents,
            currentOriginMS: firstTimestampMS,
            after: cursor
        )
    }

    /// Clears all progress so a failed load can be retried from scratch.
    func reset() {
        loadGeneration &+= 1
        availability = .idle
        isFetching = false
        pending = []
        pendingDeliveryMode = .append
        pendingPlayheadAdjustment = 0
        archivedEvents.removeAll(keepingCapacity: false)
        archiveDeliveryLedger.reset()
        archiveDeliveryRevision &+= 1
        diagnostics = ReplayDiagnostics()
        interactionTimestampsMS = []
        replayStart = nil
        bufferedSeconds = 0
        loadedRangeCount = 0
        rangeCount = 0
        streamingError = nil
        ranges = []
        nextRangeIndex = 0
        targetCoverage = 0
        firstTimestampMS = nil
        lastTimestampMS = nil
        hasFullSnapshot = false
        totalEventCount = 0
    }

    // MARK: - Fetching

    /// Loads ranges until the buffer covers `targetCoverage`.
    ///
    /// Serialised by `isFetching`: everything here is main-actor isolated, so
    /// the check-and-set can't race even though the body suspends.
    private func pump(generation: Int) async {
        guard generation == loadGeneration, !isFetching else { return }
        isFetching = true
        defer {
            if generation == loadGeneration {
                isFetching = false
            }
        }

        while generation == loadGeneration, !isComplete, bufferedSeconds < targetCoverage {
            let advanced = await loadNextRange(generation: generation)
            if !advanced { break }
        }
    }

    private func loadNextRange(generation: Int) async -> Bool {
        guard generation == loadGeneration,
              let client, let projectID, let recordingID,
              nextRangeIndex < ranges.count
        else { return false }

        let range = ranges[nextRangeIndex]
        do {
            let data = try await client.data(
                for: PostHogAPI.snapshotBlobs(
                    projectID: projectID, recordingID: recordingID, range: range
                )
            )
            guard generation == loadGeneration else { return false }
            // ~1.6 MB of JSONL per range; parsing it on the main actor would
            // drop frames in whatever is already on screen. Everything derived
            // from it rides along in the same detached task — the console and
            // network extraction, the sort, and the merges into the archive,
            // the diagnostics and the interaction index, which grow with the
            // recording and used to run on the main actor as each chunk landed.
            // `pump` serialises loads, so nothing else writes these meanwhile.
            let existingArchive = archivedEvents
            let existingDiagnostics = diagnostics
            let existingInteractions = interactionTimestampsMS
            let merged = try await Task.detached(priority: .userInitiated) {
                let events = try SnapshotParser.parse(jsonl: data)
                return Self.merge(
                    events,
                    archive: existingArchive,
                    diagnostics: existingDiagnostics,
                    interactions: existingInteractions
                )
            }.value
            guard generation == loadGeneration else { return false }

            nextRangeIndex += 1
            loadedRangeCount = nextRangeIndex
            diagnostics = merged.diagnostics
            interactionTimestampsMS = merged.interactions
            ingest(merged.batch, archive: merged.archive)
            return true
        } catch {
            guard generation == loadGeneration else { return false }
            let message = Self.describe(error)
            if canBoot {
                // Playback already works; losing a later chunk must not take the
                // player down, so it becomes a footnote instead.
                streamingError = message
            } else {
                availability = .unavailable(message)
            }
            return false
        }
    }

    struct MergedChunk: Sendable {
        /// The chunk's own events, sorted by timestamp, source order on ties.
        let batch: [SnapshotEvent]
        let archive: [SnapshotEvent]
        let diagnostics: ReplayDiagnostics
        let interactions: [Double]
    }

    nonisolated static func merge(
        _ events: [SnapshotEvent],
        archive: [SnapshotEvent],
        diagnostics: ReplayDiagnostics,
        interactions: [Double]
    ) -> MergedChunk {
        let batch = events.enumerated().sorted { left, right in
            left.element.timestamp == right.element.timestamp
                ? left.offset < right.offset
                : left.element.timestamp < right.element.timestamp
        }.map(\.element)
        var mergedDiagnostics = diagnostics
        mergedDiagnostics.merge(ReplayDiagnostics.extract(from: events))
        return MergedChunk(
            batch: batch,
            archive: mergedArchivedEvents(archive, with: batch),
            diagnostics: mergedDiagnostics,
            interactions: mergedSorted(
                interactions,
                batch.lazy.filter(\.isUserInteraction).map(\.timestamp)
            )
        )
    }

    nonisolated static func mergedSorted(_ existing: [Double], _ incoming: some Sequence<Double>) -> [Double] {
        let incoming = Array(incoming)
        guard !incoming.isEmpty else { return existing }
        var merged: [Double] = []
        merged.reserveCapacity(existing.count + incoming.count)
        var left = 0
        var right = 0
        while left < existing.count, right < incoming.count {
            if existing[left] <= incoming[right] {
                merged.append(existing[left])
                left += 1
            } else {
                merged.append(incoming[right])
                right += 1
            }
        }
        merged.append(contentsOf: existing[left...])
        merged.append(contentsOf: incoming[right...])
        return merged
    }

    private func ingest(_ archiveBatch: [SnapshotEvent], archive: [SnapshotEvent]) {
        guard !archiveBatch.isEmpty else {
            if isComplete, !canBoot { availability = .noData }
            return
        }

        let previousFirstTimestampMS = firstTimestampMS
        archivedEvents = archive
        let newFirstTimestampMS = archivedEvents.first?.timestamp
        if let previousFirstTimestampMS,
           let newFirstTimestampMS,
           newFirstTimestampMS < previousFirstTimestampMS {
            let adjustment = (previousFirstTimestampMS - newFirstTimestampMS) / 1_000
            archiveDeliveryLedger.restart()
            pending = archivedEvents
            if pendingDeliveryMode == .restart {
                pendingPlayheadAdjustment += adjustment
            } else {
                pendingDeliveryMode = .restart
                pendingPlayheadAdjustment = adjustment
            }
        } else {
            archiveDeliveryLedger.append(archiveBatch)
            pending.append(contentsOf: archiveBatch)
        }
        archiveDeliveryRevision &+= 1

        firstTimestampMS = newFirstTimestampMS
        lastTimestampMS = archivedEvents.last?.timestamp
        if let firstTimestampMS {
            replayStart = Date(timeIntervalSince1970: firstTimestampMS / 1_000)
        }

        hasFullSnapshot = hasFullSnapshot || archiveBatch.contains { $0.isFullSnapshot }
        totalEventCount += archiveBatch.count

        if let first = firstTimestampMS, let last = lastTimestampMS {
            bufferedSeconds = max(0, (last - first) / 1000)
        }

        if canBoot {
            if availability != .ready { RequestTrace.record("ui replay-ready \(totalEventCount) events") }
            availability = .ready
        } else if isComplete {
            availability = .noData
        }
    }

    /// Merges timestamp-sorted archive batches while preserving source order for
    /// equal timestamps. Existing archive events win ties because they were
    /// fetched from an earlier blob range.
    nonisolated static func mergedArchivedEvents(
        _ existing: [SnapshotEvent],
        with incoming: [SnapshotEvent]
    ) -> [SnapshotEvent] {
        var merged: [SnapshotEvent] = []
        merged.reserveCapacity(existing.count + incoming.count)

        var existingIndex = 0
        var incomingIndex = 0
        while existingIndex < existing.count, incomingIndex < incoming.count {
            if existing[existingIndex].timestamp <= incoming[incomingIndex].timestamp {
                merged.append(existing[existingIndex])
                existingIndex += 1
            } else {
                merged.append(incoming[incomingIndex])
                incomingIndex += 1
            }
        }
        merged.append(contentsOf: existing[existingIndex...])
        merged.append(contentsOf: incoming[incomingIndex...])
        return merged
    }

    private static func describe(_ error: any Error) -> String {
        (error as? PostHogError)?.localizedDescription ?? error.localizedDescription
    }
}
