import GetHogKit
import GetHogUI
import SwiftUI

@MainActor
@Observable
final class EventsStore {
    var events: [EventRow] = []
    var isLoading = false
    var isPaging = false
    var failure: LoadFailure?
    var pagingFailure: LoadFailure?
    /// A periodic refresh failure is deliberately separate from the initial
    /// feed failure: the rows already on screen remain valid and visible.
    var liveTailFailure: LoadFailure?
    var loadedAt: Date?
    var reachedEnd = false

    /// The rows exactly as `/query/` returned them, kept alongside the decoded
    /// `EventRow`s so the feed can be exported as what it actually is.
    ///
    /// **This costs very little, which is why it is worth doing rather than
    /// re-deriving.** `EventRow` already holds the row's `properties` value, and
    /// `JSONValue`'s payloads are copy-on-write, so keeping the positional array
    /// as well shares that storage instead of duplicating it — the addition is
    /// one array header per row. Re-deriving would have meant re-formatting
    /// timestamps back into text and inventing column names, so the export would
    /// have disagreed in small ways with the query that produced it. An export
    /// that disagrees with its source is the failure mode `InsightCSV` was
    /// written to avoid.
    private(set) var responseColumns: [String] = []
    private(set) var responseRows: [[JSONValue]] = []

    /// Owns the time bound and the keyset cursor. Every request the feed makes
    /// is bounded, because an unbounded one does not reliably finish — see
    /// `EventFeed.swift` for the measurements.
    private var pager = EventFeedPager()
    private let pageSize = 50
    /// A replacement load owns every mutation until the next replacement load.
    /// Cancellation is advisory; the token rejects a transport that delivers
    /// an old project's response after cancellation.
    private var generation = 0
    private var loadedScope: ProjectPreferenceScope?
    private var loadedSignature: ReloadSignature?
    /// The search that authored the current pager and its cursor. Text still in
    /// the field is only a local draft until the user submits it, so a later page
    /// must continue this search even if a caller momentarily supplies the draft.
    private var pagingSearch: String?
    /// Both the feed host and a restored compact destination can appear in the
    /// same layout turn. They ask for the same initial page from independent
    /// `.task`s, so identity belongs at the store boundary: equal in-flight
    /// reloads share the first request, while a new client, project, filter, or
    /// submitted search still supersedes it immediately.
    private var inFlightReload: ReloadFlight?
    /// The rows on screen are the last saved first page, shown while the live
    /// one loads; the live page replaces them rather than appending.
    private var showingSavedCopy = false

    /// A first page's lower bound, rounded down to the hour. The bound is only
    /// a floor under `ORDER BY timestamp DESC LIMIT`, so an hour more of window
    /// changes no row, and it makes the request the same one for an hour —
    /// which is what lets the screen open on its saved copy instead of a spinner.
    static func since(_ pager: EventFeedPager, now: Date = Date()) -> Date {
        let floor = pager.floor(now: now)
        guard pager.cursor == nil else { return floor }
        return Date(timeIntervalSince1970: (floor.timeIntervalSince1970 / 3_600).rounded(.down) * 3_600)
    }

    private struct RequestSignature: Equatable {
        let scope: ProjectPreferenceScope
        let tokenIDs: [String]
        let search: String?
    }

    private struct ReloadSignature: Equatable {
        /// Retained while this signature is authoritative so a replacement
        /// client cannot reuse the preceding client's object address.
        let client: PostHogClient
        let request: RequestSignature

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.client === rhs.client && lhs.request == rhs.request
        }
    }

    private struct ReloadFlight {
        let signature: ReloadSignature
        let generation: Int
        let task: Task<Void, Never>
    }

    /// The loaded page of the feed as CSV.
    ///
    /// Deliberately **what has been loaded**, not what matches the filter on the
    /// server. The feed is keyset-paged 50 rows at a time and the button sits
    /// above a list the reader can see the end of; an export that quietly went
    /// back and fetched everything would spend an unbounded, organisation-wide
    /// query budget on a tap that looks like it costs nothing. The row count in
    /// the menu says how much there is, and "Load older events" is how you get
    /// more into it.
    var export: CSVExport? {
        guard !responseRows.isEmpty else { return nil }
        return .query(title: "Events", columns: responseColumns, rows: responseRows)
    }

    /// How far back the feed has actually looked, so an empty screen can say so
    /// rather than implying it searched everything.
    var searchedDescription: String {
        let days = Int(pager.window / 86_400)
        if days >= 365 {
            let years = days / 365
            return years == 1 ? "year" : "\(years) years"
        }
        return days == 1 ? "day" : "\(days) days"
    }

    func reload(
        client: PostHogClient, projectID: Int, tokens: [EventFilterToken], search: String?
    ) async {
        let normalizedSearch = Self.normalized(search)
        let signature = makeSignature(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: normalizedSearch
        )
        if let inFlightReload, inFlightReload.signature == signature {
            await inFlightReload.task.value
            return
        }
        inFlightReload?.task.cancel()
        generation += 1
        let token = generation
        let requestChanged = loadedSignature != signature
        loadedScope = signature.request.scope
        pagingSearch = normalizedSearch
        liveTailFailure = nil
        pagingFailure = nil
        if requestChanged {
            pager.restart()
            events = []
            responseColumns = []
            responseRows = []
            reachedEnd = false
            loadedAt = nil
            loadedSignature = nil
            showingSavedCopy = false
        }
        // Chips are remembered across launches, so a filtered feed is the
        // usual first screen too; its saved copy is the same query's answer
        // and so only ever holds matching rows. Typed text is not remembered
        // and does not get one.
        let opensOnSavedCopy = requestChanged && normalizedSearch == nil
        isLoading = true
        isPaging = false
        failure = nil

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            // The feed opens on its last saved first page for these chips.
            // Read inside the flight, so a second identical reload shares it.
            if opensOnSavedCopy,
               let saved: (value: QueryResponse, savedAt: Date) = await client.savedCopy(
                   PostHogAPI.events(projectID: projectID, limit: self.pageSize, since: Self.since(self.pager),
                                     before: nil, tokens: tokens, search: nil)
               ),
               token == self.generation, self.events.isEmpty {
                self.events = saved.value.rows.compactMap(EventRow.init(row:))
                self.responseColumns = saved.value.columns
                self.responseRows = saved.value.rows.map(\.values)
                self.loadedAt = saved.savedAt
                self.showingSavedCopy = !self.events.isEmpty
                RequestTrace.record("ui events-saved")
            }
            await self.performReload(
                client: client,
                projectID: projectID,
                tokens: tokens,
                search: normalizedSearch,
                signature: signature,
                preservesLastGoodResult: !requestChanged,
                generation: token
            )
        }
        inFlightReload = ReloadFlight(signature: signature, generation: token, task: task)
        await task.value
    }

    private func performReload(
        client: PostHogClient,
        projectID: Int,
        tokens: [EventFilterToken],
        search: String?,
        signature: ReloadSignature,
        preservesLastGoodResult: Bool,
        generation token: Int
    ) async {
        defer {
            if token == generation, loadedScope == signature.request.scope {
                isLoading = false
                if inFlightReload?.generation == token {
                    inFlightReload = nil
                }
            }
        }

        // A window that came back empty is not evidence that the project has no
        // events, only that this window is thin — so widen and look again before
        // the screen is allowed to say there is nothing here.
        //
        // **Cost.** One request whenever the project has traffic in the last
        // week, which is the case this is tuned for; at worst one per rung of
        // `EventFeedPager.windows`, and only while the feed is still empty. Live
        // Tail restarts the pager on each tick, so a project with nothing in the
        // last week costs that worst case every 30s — the budget is
        // organisation-wide, and that is the price of not telling someone with
        // two years of events that they have none.
        if preservesLastGoodResult {
            var candidatePager = EventFeedPager()
            var candidateEvents: [EventRow] = []
            var candidateColumns: [String] = []
            var candidateRows: [[JSONValue]] = []
            do {
                repeat {
                    let response: QueryResponse = try await client.send(
                        PostHogAPI.events(
                            projectID: projectID,
                            limit: pageSize,
                            since: Self.since(candidatePager),
                            before: candidatePager.cursor,
                            tokens: tokens,
                            search: search
                        )
                    )
                    guard token == generation,
                          loadedScope == signature.request.scope,
                          !Task.isCancelled
                    else { return }
                    let page = response.rows.compactMap(EventRow.init(row:))
                    candidateEvents.append(contentsOf: page)
                    if candidateColumns.isEmpty { candidateColumns = response.columns }
                    candidateRows.append(contentsOf: response.rows.map(\.values))
                    candidatePager.advance(
                        rowCount: page.count,
                        limit: pageSize,
                        cursor: response.eventCursor()
                    )
                } while candidateEvents.isEmpty && !candidatePager.isExhausted

                pager = candidatePager
                events = candidateEvents
                responseColumns = candidateColumns
                responseRows = candidateRows
                reachedEnd = candidatePager.isExhausted
                loadedAt = Date()
                loadedSignature = signature
                failure = nil
            } catch {
                guard token == generation,
                      loadedScope == signature.request.scope,
                      !Task.isCancelled,
                      !(error is CancellationError)
                else { return }
                failure = LoadFailure(error, loading: "events")
            }
        } else {
            repeat {
                guard await fetchPage(
                    client: client,
                    projectID: projectID,
                    tokens: tokens,
                    search: search,
                    signature: signature,
                    generation: token
                ) else { return }
            } while token == generation
                && loadedScope == signature.request.scope
                && events.isEmpty
                && !pager.isExhausted
            if token == generation, loadedScope == signature.request.scope, failure == nil {
                loadedSignature = signature
            }
        }
    }

    private static func normalized(_ search: String?) -> String? {
        let value = search?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    func loadMore(
        client: PostHogClient, projectID: Int, tokens: [EventFilterToken], search _: String?
    ) async {
        let pageSearch = pagingSearch
        let signature = makeSignature(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: pageSearch
        )
        guard loadedSignature == signature, !isPaging, !isLoading, !reachedEnd else { return }
        let token = generation
        pagingFailure = nil
        isPaging = true
        defer {
            if token == generation, loadedSignature == signature {
                isPaging = false
            }
        }

        // Keeps going until it has rows to show or the pager is finished, for
        // the same reason `reload` does: a page that came back empty *widened
        // the window* rather than declaring the end, and nothing schedules the
        // request that widening implies. The footer's `.task` fires once per
        // appearance, so a single fetch could leave the feed asking for more
        // and nobody asking again — which is precisely how the spinner outlived
        // the request that justified it.
        //
        // **Cost.** At worst one request per rung of `EventFeedPager.windows`,
        // and only while there is nothing to show for them; a page that returns
        // rows returns here immediately.
        repeat {
            let before = events.count
            guard await fetchPage(
                client: client,
                projectID: projectID,
                tokens: tokens,
                search: pageSearch,
                signature: signature,
                requiresCommittedSignature: true,
                generation: token
            ) else { return }
            if events.count > before { return }
        } while token == generation && loadedSignature == signature && !pager.isExhausted
    }

    /// Fetches only the newest bounded page and prepends rows this feed does not
    /// already hold. It never restarts or advances the scrollback pager, and it
    /// never clears export rows before a network request succeeds.
    func refreshLatest(
        client: PostHogClient, projectID: Int, tokens: [EventFilterToken], search _: String?
    ) async {
        let refreshSearch = pagingSearch
        let signature = makeSignature(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: refreshSearch
        )
        guard !isLoading, loadedSignature == signature else { return }
        let token = generation
        do {
            let latestPager = EventFeedPager()
            let response: QueryResponse = try await client.send(
                PostHogAPI.events(
                    projectID: projectID,
                    limit: pageSize,
                    since: latestPager.floor(now: Date()),
                    before: nil,
                    tokens: tokens,
                    search: refreshSearch
                )
            )

            guard token == generation, loadedSignature == signature, !Task.isCancelled else {
                return
            }

            var known = Set(events.map(\.id))
            var newEvents: [EventRow] = []
            var newResponseRows: [[JSONValue]] = []
            for row in response.rows {
                guard let event = EventRow(row: row), known.insert(event.id).inserted else {
                    continue
                }
                newEvents.append(event)
                if responseColumns.isEmpty || response.columns == responseColumns {
                    newResponseRows.append(row.values)
                } else {
                    // The endpoint authors a fixed SELECT, but align by name if
                    // a server version ever reorders those columns so the CSV
                    // still describes the values under the right headings.
                    newResponseRows.append(
                        responseColumns.map { row.value($0) ?? .null }
                    )
                }
            }

            if responseColumns.isEmpty { responseColumns = response.columns }
            events.insert(contentsOf: newEvents, at: 0)
            responseRows.insert(contentsOf: newResponseRows, at: 0)
            loadedAt = Date()
            liveTailFailure = nil
        } catch {
            guard token == generation, loadedSignature == signature, !Task.isCancelled else {
                return
            }
            if error is CancellationError { return }
            // Do not touch `events`, `responseRows`, `pager`, `reachedEnd`, or
            // the full-load failure. This tick failed; the feed did not.
            liveTailFailure = LoadFailure(error, loading: "new events")
        }
    }

    /// One page. Returns whether it succeeded, so `reload` stops widening after
    /// a failure instead of spending the shared budget on the same error.
    private func fetchPage(
        client: PostHogClient,
        projectID: Int,
        tokens: [EventFilterToken],
        search: String?,
        signature: ReloadSignature,
        requiresCommittedSignature: Bool = false,
        generation token: Int
    ) async -> Bool {
        do {
            let response: QueryResponse = try await client.send(
                PostHogAPI.events(
                    projectID: projectID,
                    limit: pageSize,
                    since: Self.since(pager),
                    before: pager.cursor,
                    tokens: tokens,
                    search: search
                )
            )
            guard token == generation,
                  loadedScope == signature.request.scope,
                  (!requiresCommittedSignature || loadedSignature == signature),
                  !Task.isCancelled
            else {
                return false
            }
            let page = response.rows.compactMap(EventRow.init(row:))
            if showingSavedCopy {
                showingSavedCopy = false
                events = []
                responseColumns = []
                responseRows = []
            }
            events.append(contentsOf: page)
            RequestTrace.record("ui events-live")

            // Every page of this feed is the same SELECT, so the columns are
            // the same each time; taking the first non-empty set rather than
            // overwriting means a later page that came back with none — an
            // empty widening step — cannot blank the header of rows already
            // held.
            if responseColumns.isEmpty { responseColumns = response.columns }
            responseRows.append(contentsOf: response.rows.map(\.values))

            pager.advance(rowCount: page.count, limit: pageSize, cursor: response.eventCursor())
            reachedEnd = pager.isExhausted
            loadedAt = Date()
            if requiresCommittedSignature {
                pagingFailure = nil
            } else {
                failure = nil
            }
            return true
        } catch {
            guard token == generation,
                  loadedScope == signature.request.scope,
                  (!requiresCommittedSignature || loadedSignature == signature),
                  !Task.isCancelled
            else {
                return false
            }
            if error is CancellationError { return false }
            if requiresCommittedSignature {
                pagingFailure = LoadFailure(error, loading: "older events")
            } else {
                failure = LoadFailure(error, loading: "events")
            }
            return false
        }
    }

    private func makeSignature(
        client: PostHogClient,
        projectID: Int,
        tokens: [EventFilterToken],
        search: String?
    ) -> ReloadSignature {
        ReloadSignature(
            client: client,
            request: RequestSignature(
                scope: ProjectPreferenceScope(projectID: projectID, region: client.region),
                tokenIDs: tokens.map(\.id).sorted(),
                search: Self.normalized(search)
            )
        )
    }

    /// Groups into human time buckets rather than raw timestamps.
    var buckets: [(title: String, events: [EventRow])] {
        let now = Date()
        var justNow: [EventRow] = [], lastHour: [EventRow] = []
        var today: [EventRow] = [], earlier: [EventRow] = []

        for event in events {
            guard let ts = event.timestamp else { earlier.append(event); continue }
            let age = now.timeIntervalSince(ts)
            if age < 300 { justNow.append(event) }
            else if age < 3600 { lastHour.append(event) }
            else if Calendar.current.isDateInToday(ts) { today.append(event) }
            else { earlier.append(event) }
        }

        return [
            ("Just now", justNow), ("Last hour", lastHour),
            ("Earlier today", today), ("Earlier", earlier),
        ].filter { !$0.1.isEmpty }
    }

    // MARK: - Rotors

    /// Every `$exception` in the feed, in the order it is drawn.
    ///
    /// Built from `buckets` rather than from `events` so the order matches what
    /// is on screen exactly: `buckets` is a partition, not a filter, and a rotor
    /// whose entries run in a different order than the list reads as the screen
    /// jumping about at random.
    var exceptionRows: [EventRow] {
        buckets.flatMap(\.events).filter { $0.event == "$exception" }
    }

    /// The events somebody on the product team instrumented themselves.
    ///
    /// The same distinction `EventAppearance.isCustom` draws for the row tint,
    /// and for the same stated reason: a feed that is mostly `$autocapture` and
    /// `$pageview` buries the handful of rows that were deliberately added. A
    /// tint answers that for a reader who can see the list; this answers it for
    /// one who is hearing it one row at a time.
    var customEventRows: [EventRow] {
        buckets.flatMap(\.events).filter { EventAppearance.isCustom($0.event) }
    }

    /// The first row of each time bucket, labelled with the bucket's own
    /// heading — so a rotor jump lands on a row rather than on a header, which
    /// is what a reader actually wants to be put next to.
    var bucketAnchors: [RotorAnchor] {
        buckets.compactMap { bucket in
            bucket.events.first.map { RotorAnchor(id: $0.id, label: bucket.title) }
        }
    }
}

extension View {

    /// The events feed's three rotors, as one named thing.
    ///
    /// Split out of `EventsRoot.list` so the declaration can be applied to a
    /// list of real `EventRowView`s in a test and read back off the rendered
    /// tree. Demo mode answers every `/query/` with the same five-row HogQL
    /// fixture — see `AccessibilityAuditTests`, which documents the same
    /// limitation from the other side — so the feed there has neither an
    /// exception nor more than one time bucket to jump between.
    func eventFeedRotors(
        exceptions: [EventRow],
        custom: [EventRow],
        periods: [RotorAnchor]
    ) -> some View {
        accessibilityRotor(
            Text("Errors"),
            entries: exceptions,
            entryID: \.id,
            entryLabel: \.rotorLabel
        )
        .accessibilityRotor(
            Text("Custom events"),
            entries: custom,
            entryID: \.id,
            entryLabel: \.rotorLabel
        )
        // The "by day" rotor, named for what this feed actually buckets by. Its
        // sections are relative — "Just now", "Earlier today" — not calendar
        // days, and a rotor called "Days" that jumps to "Last hour" would be
        // claiming a granularity the screen does not have.
        .accessibilityRotor(
            Text("Time periods"),
            entries: periods,
            entryLabel: \.label
        )
    }
}

extension EventRow {

    /// What a rotor speaks for this row.
    ///
    /// The name leads, because that is what the rotor selected on. The path or
    /// distinct id follows for the same reason `EventRowView` prints it: four
    /// consecutive `$autocapture` rows are otherwise indistinguishable, and a
    /// rotor that reads the same four words four times has not moved anywhere as
    /// far as the listener can tell.
    var rotorLabel: String {
        var parts = [event]
        if let url = currentURL, let path = URL(string: url)?.path, !path.isEmpty {
            parts.append(path)
        } else if let distinctID {
            parts.append(distinctID)
        }
        if let timestamp {
            parts.append(timestamp.formatted(date: .omitted, time: .shortened))
        }
        return parts.joined(separator: ", ")
    }
}

struct EventsRoot: View {
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.screenNavigationPlacement) private var navigationPlacement
    @Environment(OpenDetails.self) private var openDetails
    @Environment(CSVExportCoordinator.self) private var exporter: CSVExportCoordinator?
    @State private var store = EventsStore()
    @State private var revisit = RevisitGate()
    @State private var search = ""
    /// The free text the server has actually been asked about, set by reload.
    /// While the live text differs from this, the list narrows locally.
    @State private var submittedSearch = ""
    /// Finished chips are filters, so they are kept per project across
    /// launches; the half-typed text in `search` is not.
    @SavedViewChoice(screen: "events", choice: "tokens") private var tokens: [EventFilterToken] = []
    @State private var suggestedTokens: [EventFilterToken] = []
    @State private var liveTail = LiveTailController()

    /// Committed filters reload immediately; free text waits for submit, because
    /// one request per keystroke would spend a budget shared with the whole
    /// organisation.
    ///
    /// But waiting silently was its own defect: this field looks identical to
    /// the Dashboards and Flags fields, which filter live, so typing here
    /// appeared to do nothing at all — measured in the sweep, `qqzzxx` left the full
    /// unfiltered list on screen indefinitely. So typing now narrows the rows
    /// already loaded (free, no request) and Return still runs the real search.
    /// Local narrowing switches off once the text matches `submittedSearch`:
    /// the server matches property values the row text never shows, and
    /// re-filtering its results locally would hide real hits.
    private var filterSignature: String {
        "\(model.projectID ?? 0)|" + tokens.map(\.id).joined(separator: ",")
    }

    private var isNarrowingLocally: Bool {
        !search.isEmpty && search != submittedSearch
    }

    private func matchesLocalSearch(_ event: EventRow) -> Bool {
        guard isNarrowingLocally else { return true }
        return event.event.localizedCaseInsensitiveContains(search)
            || (event.currentURL?.localizedCaseInsensitiveContains(search) ?? false)
            || (event.distinctID?.localizedCaseInsensitiveContains(search) ?? false)
    }

    /// The open event's id, and deliberately **not** `@State`.
    ///
    /// See `FlagsRoot.selectedID` for the measurement. Since the tab bar became
    /// a preference this screen can be demoted, a demoted screen is pushed onto
    /// the search tab's stack, and a `NavigationSplitView` nested in a
    /// `NavigationStack` has nowhere to put its detail - so the row opened
    /// nothing at all.
    private var selectedID: Binding<String?> {
        Binding(
            get: { openDetails[.events] as? String },
            set: { openDetails[.events] = $0.map(AnyHashable.init) }
        )
    }

    private var selected: EventRow? {
        selectedID.wrappedValue.flatMap { id in store.events.first { $0.id == id } }
    }

    private var usesHostNavigation: Bool {
        #if os(iOS)
        if dynamicTypeSize.isAccessibilitySize {
            return true
        }
        #endif
        return sizeClass == .compact || navigationPlacement == .visionSectionDetail
    }

    #if os(macOS)
    @Environment(\.macRegularListWidth) private var macRegularListWidth
    #endif

    var body: some View {
        if usesHostNavigation {
            listChrome
                .navigationDestination(item: selectedID) { id in
                    EventDetailDestination(
                        eventID: id,
                        store: store,
                        load: { await reload() }
                    )
                }
        } else {
            #if os(macOS)
            MacRegularListDetailSplit(
                accessibilityIdentifier: "gethog.mac-product-divider.events",
                accessibilityLabel: "Events list width",
                minimumListWidth: 300,
                idealListWidth: 360,
                maximumListWidth: 420,
                preferredListWidth: macRegularListWidth
            ) {
                listChrome
            } detail: {
                detailPane
                    .environment(\.suppressesFullStates, false)
            }
            #else
            NavigationSplitView {
                listChrome
                    .areaTitleMenu()
                    // Sized to the monospaced line under the event name, which
                    // is a path or a distinct id — and a distinct id is a
                    // 36-character UUID, ~300pt set monospaced. At the ~320pt
                    // the column took by default that left the row identifying
                    // nothing.
                    .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 420)
                    // The tab sidebar already puts a toggle in this bar; the
                    // split view added a second, identical one beside it.
                    .toolbar(removing: .sidebarToggle)
            } detail: {
                detailPane
                    .environment(\.suppressesFullStates, false)
            }
            #endif
        }
    }

    /// The list and everything attached to it, shared by both widths so the two
    /// arrangements cannot drift in what they load or filter.
    private var listChrome: some View {
            content
                .topLevelNavigationTitle("Events")
                .toolbar {
                    ProjectSwitcher()
                    #if os(macOS)
                    ToolbarSpacer(.flexible)
                    #endif
                    #if !os(tvOS)
                    // tvOS guarantees persistence only for a small preferences
                    // domain; its other local storage is purgeable. Saved
                    // filters are user-authored and have no server source, so
                    // the TV cannot honestly offer this authoring surface.
                    ToolbarItem(placement: .topBarTrailing) {
                        SavedFiltersMenu(projectID: model.projectID, tokens: $tokens)
                    }
                    #endif
                    if let export = store.export {
                        ToolbarItem(placement: .topBarTrailing) {
                            CSVShareMenu(export: export)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) { liveTailButton }
                }
                // The same table the share menu above offers, behind File ▸
                // Export CSV and Edit ▸ Copy CSV.
                .focusedSceneValue(
                    \.insightCSVExport,
                    InsightCSVExportAction.routing(store.export, through: exporter)
                )
                .projectSubtitle()
                // Placement is pinned rather than left to `.automatic`. Measured
                // on iPad: with the placement automatic the field was not drawn
                // at all in the list column — the list was short enough to fit
                // without scrolling, so it was absent rather than scrolled off —
                // while the iPhone drew it normally. The drawer is where the
                // field belongs at both widths, and `.always` keeps a *filter*
                // visible, which is the point of one.
                // Two separate reasons this is absent on tvOS, and the second
                // is the decisive one. The token overload does not exist
                // there — not the placement, the whole initializer. And the
                // plain overload that does exist is the wrong shape anyway,
                // for the reason `DashboardsRoot` records in full: the field
                // takes initial focus and raises the full-screen grid keyboard
                // over the feed it filters.
                .screenRefreshable { await reload() }
                #if !os(tvOS)
                .searchable(
                    text: $search,
                    tokens: $tokens,
                    placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Filter events"
                ) { token in
                    Label(token.displayText, systemImage: token.systemImage)
                }
                // The readings of the typed text, offered as rows that turn
                // into chips. They were passed as `suggestedTokens`, which
                // the system draws only while the field is empty — and the
                // readings exist only once something is typed, so no chip
                // could ever be made. Measured on iOS 27: typing `$pageview`
                // offered nothing.
                .searchSuggestions {
                    ForEach(suggestedTokens) { token in
                        Label(token.suggestionText, systemImage: token.systemImage)
                            .searchCompletion(token)
                    }
                }
                #endif
                .onChange(of: search) { _, text in
                    suggestedTokens = EventFilterToken.suggestions(for: text)
                    // Clearing the field un-narrows immediately; if a server
                    // search was applied, fetch the unfiltered feed back too.
                    if text.isEmpty, !submittedSearch.isEmpty {
                        Task { await reload() }
                    }
                }
                // A term an intent asked this screen to filter by, typed in
                // rather than dropped on the floor.
                .onAppear {
                    if let term = LinkInbox.consumeQuery(for: .events) { search = term }
                }
                .onSubmit(of: .search) { Task { await reload() } }
                .task(id: filterSignature) {
                    AppTips.refresh(from: model)
                    // A shorter window than other screens: this is a live
                    // feed, and a minute-old top row is already behind.
                    guard revisit.shouldLoad(
                        "\(model.projectID ?? 0)|\(filterSignature)",
                        isShowingData: !store.events.isEmpty && store.failure == nil,
                        window: 20
                    ) else { return }
                    await reload()
                }
                .onDisappear { liveTail.stop() }
    }

    /// The detail column: the chosen event, or a summary of the feed when nothing
    /// is chosen yet.
    ///
    /// The no-selection branch mirrors the list's own states rather than summarising thin air: a locked
    /// key and a filter that matches nothing are both normal outcomes, and a
    /// grid of zeroes would misreport either one.
    @ViewBuilder
    private var detailPane: some View {
        if let selected {
            EventDetailView(event: selected)
        } else if !model.isAvailable(.events) {
            LockedCapabilityView(capability: .events, scope: model.lockedScope(for: .events)) {
                Task { await model.refreshCapabilities() }
            }
        } else if let failure = store.failure, store.events.isEmpty {
            LoadFailureState(
                title: "Couldn't load events",
                failure: failure,
                retry: { Task { await reload() } }
            )
        } else if store.events.isEmpty {
            if store.isLoading {
                ProgressView().controlSize(.large)
            } else {
                EmptyStateView(
                    title: "No events",
                    systemImage: "bolt.slash",
                    message: emptyMessage
                )
            }
        } else {
            EventsOverview(events: store.events, loadedAt: store.loadedAt)
        }
    }

    /// Live Tail is explicit and self-limiting: no hidden polling, no fake pulse
    /// indicator, and it draws from the same visible rate-limit budget.
    private var liveTailButton: some View {
        Button {
            if liveTail.isRunning {
                liveTail.stop()
            } else {
                liveTail.start { await refreshLatest() }
            }
        } label: {
            if liveTail.isRunning {
                Label("\(liveTail.secondsRemaining)s", systemImage: "stop.circle.fill")
                    .font(.caption.monospacedDigit())
            } else {
                Label("Live", systemImage: "dot.radiowaves.left.and.right")
            }
        }
        .televisionAccentControlInk()
        .accessibilityLabel(liveTail.isRunning ? "Stop live tail" : "Start live tail for five minutes")
    }

    @ViewBuilder
    private var content: some View {
        if !model.isAvailable(.events) {
            LockedCapabilityView(capability: .events, scope: model.lockedScope(for: .events)) {
                Task { await model.refreshCapabilities() }
            }
        } else if let failure = store.failure, store.events.isEmpty {
            LoadFailureState(
                title: "Couldn't load events",
                failure: failure,
                retry: { Task { await reload() } }
            )
        } else if store.events.isEmpty && !store.isLoading {
            EmptyStateView(
                title: "No events",
                systemImage: "bolt.slash",
                message: emptyMessage
            )
        } else {
            list
        }
    }

    /// Names the window that was actually searched.
    ///
    /// The feed now looks back a bounded distance per request, so a bare "No
    /// events" would assert something it never checked — the same overclaim as
    /// the scope message this release also removes. What the app knows is that
    /// it looked back this far and found nothing.
    private var emptyMessage: String {
        let searched = "Nothing in the last \(store.searchedDescription)."
        return tokens.isEmpty && search.isEmpty
            ? searched
            : searched + " Try a different filter."
    }

    private var scrollKey: String { "events.\(model.projectID ?? 0)" }

    private var list: some View {
        List(selection: selectedID) {
            if !tokens.isEmpty {
                ActiveFilterRow(
                    summary: "Filtered by \(tokens.map(\.displayText).formatted(.list(type: .and)))",
                    clearLabel: "Show all events",
                    onClear: { tokens = [] }
                )
            }
            if let failure = store.failure, !store.events.isEmpty {
                SectionEmptyState(
                    text: "Couldn't refresh events. \(failure.summary)",
                    systemImage: "exclamationmark.triangle",
                    detail: failure.detail,
                    actionTitle: "Try again"
                ) {
                    Task { await reload() }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            if store.liveTailFailure != nil {
                Section {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        Label("Live Tail couldn't refresh", systemImage: "exclamationmark.triangle")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.Status.warningInk)
                        Text("The events already loaded are still shown.")
                            .font(.footnote)
                            .foregroundStyle(Theme.Ink.secondary)
                        Button("Try Live Tail again") { Task { await refreshLatest() } }
                            .font(.footnote.weight(.medium))
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            ForEach(store.buckets, id: \.title) { bucket in
                let rows = bucket.events.filter(matchesLocalSearch)
                if !rows.isEmpty {
                    Section {
                        ForEach(rows) { event in
                            NavigationLink(value: event.id) {
                                EventRowView(event: event)
                                    .quickPreview {
                                        EventQuickPreview(row: event)
                                    } menuItems: {
                                        Button {
                                            selectedID.wrappedValue = event.id
                                        } label: {
                                            Label("Open Event", systemImage: "arrow.right.circle")
                                        }
                                    }
                            }
                            .selectableListCard(isSelected: selectedID.wrappedValue == event.id, route: "events", id: event.id)
                            .listRowSeparator(.hidden)
                            .scrollMemoryRow(event.id, in: scrollKey)
                        }
                    } header: {
                        SectionLabel(text: bucket.title, productMark: .event)
                    }
                }
            }

            if isNarrowingLocally, !store.events.contains(where: matchesLocalSearch) {
                // The local pass found nothing — say so, and say what Return
                // does, because the deeper search is invisible otherwise.
                Section {
                    Text("No loaded event matches “\(search)”. Press Search to look further back.")
                        .font(.footnote)
                        .foregroundStyle(Theme.Ink.secondary)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            if !store.reachedEnd {
                // A spinner only while a request is actually in flight.
                //
                // It used to spin whenever the feed had not reached its end,
                // which is not the same fact: the footer's `.task` runs once per
                // appearance, so the moment a page came back short the screen
                // held an animation over a request nobody was going to make. A
                // view that animates forever means the app never quiesces, and
                // XCUITest waits for quiescence on every launch and every query
                // — measured, the third consecutive launch on this tab ended the
                // run rather than failing an assertion.
                //
                // The button is not just somewhere to put the idle state. Scroll
                // position was the only thing that could ask for another page,
                // and scroll position is not something a VoiceOver or Full
                // Keyboard Access user has — so until now the feed's second page
                // was unreachable for them.
                if let failure = store.pagingFailure {
                    SectionEmptyState(
                        text: "Couldn't load older events. \(failure.summary)",
                        systemImage: "exclamationmark.triangle",
                        detail: failure.detail,
                        actionTitle: "Try loading older events again"
                    ) {
                        Task { await loadMore() }
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    HStack {
                        Spacer()
                        if store.isPaging {
                            ProgressView()
                        } else {
                            Button("Load older events") { Task { await loadMore() } }
                                .font(.footnote)
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.accent)
                                .minimumHitTarget()
                        }
                        Spacer()
                    }
                    .task { await loadMore() }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }

            FreshnessLabel(date: store.loadedAt)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .scrollMemory(scrollKey, ids: store.events.filter(matchesLocalSearch).map(\.id))
        .listRowSpacing(Theme.Space.xs)
        .pinnedSearchSurface()
        .skeleton(store.isLoading && store.events.isEmpty)
        // Three rotors, and each one is a question this feed already answers for
        // a reader who can see it and answered for nobody else.
        //
        // The feed's first page is 50 rows and it pages further; scrolling is
        // how a sighted reader skips the noise, and scroll position is not
        // something a VoiceOver user has — the same gap that made the "Load
        // older events" button necessary in the footer above.
        //
        // Every entry id is an `EventRow.id`, which is the identity the
        // `ForEach` above uses, so each entry resolves to a row on screen. The
        // entry lists are built from `buckets` rather than from `events` so
        // their order is the drawn order.
        .eventFeedRotors(
            exceptions: store.exceptionRows,
            custom: store.customEventRows,
            periods: store.bucketAnchors
        )
    }

    private func reload() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        let requested = search
        await store.reload(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: requested.isEmpty ? nil : requested
        )
        // What the results on screen were actually searched for — local
        // narrowing stands down while the live text matches this.
        submittedSearch = requested
    }

    private func loadMore() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        await store.loadMore(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: submittedSearch.isEmpty ? nil : submittedSearch
        )
    }

    private func refreshLatest() async {
        guard let client = model.client, let projectID = model.projectID else { return }
        await store.refreshLatest(
            client: client,
            projectID: projectID,
            tokens: tokens,
            search: submittedSearch.isEmpty ? nil : submittedSearch
        )
    }
}

/// Resolves a pushed event from the store that belongs to the current width.
///
/// `RootView` must exchange the compact `NavigationStack` host for the regular
/// split-view host when a window crosses size classes. `OpenDetails` preserves
/// the selected id across that exchange, but the newly mounted `EventsRoot`
/// starts with a fresh store. Resolving the row directly inside
/// `navigationDestination` produced an `EmptyView` on that first render, and
/// the destination never rebuilt when the replacement store finished loading.
/// Keeping the observable store read inside a real view makes restoration a
/// state transition instead: loading, restored detail, load failure, or an
/// honest indication that the event is no longer in the bounded feed.
private struct EventDetailDestination: View {
    let eventID: String
    let store: EventsStore
    let load: () async -> Void

    var body: some View {
        Group {
            if let event = store.events.first(where: { $0.id == eventID }) {
                EventDetailView(event: event)
                    .id(eventID)
            } else if store.isLoading || (store.loadedAt == nil && store.failure == nil) {
                ProgressView("Restoring event…")
                    .controlSize(.large)
                    .navigationTitle("Event")
                    .navigationBarTitleDisplayMode(.inline)
            } else if let failure = store.failure {
                LoadFailureState(
                    title: "Couldn't restore event",
                    failure: failure,
                    retry: { Task { await load() } }
                )
                .navigationTitle("Event")
                .navigationBarTitleDisplayMode(.inline)
            } else {
                EmptyStateView(
                    title: "Event no longer loaded",
                    systemImage: "bolt.slash",
                    message: "Go back to Events and choose it again."
                )
                .navigationTitle("Event")
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task(id: eventID) {
            guard store.events.allSatisfy({ $0.id != eventID }),
                  store.loadedAt == nil,
                  store.failure == nil
            else { return }
            await load()
        }
    }
}

/// Shape and colour for an event, keyed by its name.
///
/// Lifted out of `EventRowView` so the feed and the overview beside it agree.
/// On iPad the two are on screen at once, and the same event drawn as two
/// different glyphs in adjacent columns reads as two different things.
enum EventAppearance {

    /// Anything without PostHog's `$` prefix was instrumented by the product
    /// team, which is usually what someone is scanning a feed for.
    static func isCustom(_ name: String) -> Bool { !name.hasPrefix("$") }

    /// One humaniser for PostHog's own event names, shared by the feed and the
    /// session timeline. The two used to disagree — the timeline said
    /// "Page view" while the feed printed `$pageleave` raw two tabs away —
    /// which read as half a translation. Custom events stay verbatim: they are
    /// the product team's own words. The raw name remains on the detail
    /// screen, where copy-the-identifier flows live.
    static func displayName(for name: String) -> String {
        switch name {
        case "$pageview": return "Page view"
        case "$pageleave": return "Page leave"
        case "$screen": return "Screen view"
        case "$autocapture": return "Autocapture"
        case "$exception": return "Exception"
        case "$rageclick": return "Rage click"
        case "$identify": return "Identify"
        case "$groupidentify": return "Group identify"
        case "$web_vitals": return "Web vitals"
        case "$feature_flag_called": return "Feature flag called"
        case "$survey_sent": return "Survey sent"
        case "$survey_shown": return "Survey shown"
        case "$survey_dismissed": return "Survey dismissed"
        case "$set": return "Set person properties"
        default: break
        }
        guard name.hasPrefix("$") else { return name }
        // Unknown PostHog-internal names still read better as words than as
        // identifiers: `$some_new_event` → "Some new event".
        let words = name.dropFirst().replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// The name, told apart by what the event was about where PostHog says.
    /// A feed of autocapture rows used to read "Autocapture /checkout" eight
    /// times over, with nothing but the path to tell them apart.
    static func displayName(for name: String, properties: JSONValue?) -> String {
        func text(_ key: String) -> String? {
            guard let value = properties?[key]?.stringValue?
                .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value.count > 60 ? String(value.prefix(59)) + "…" : value
        }
        switch name {
        case "$autocapture", "$rageclick":
            let verb: String = switch text("$event_type") {
            case "submit": "Submitted"
            case "change": "Changed"
            default: name == "$rageclick" ? "Rage-clicked" : "Clicked"
            }
            if let label = text("$el_text") { return "\(verb) “\(label)”" }
            if text("$event_type") != nil { return "\(verb) an element" }
        case "$screen":
            if let screen = text("$screen_name") { return "Screen: \(screen)" }
        default: break
        }
        return displayName(for: name)
    }

    /// Says what *kind* of event a row is before the name is read.
    static func glyph(for name: String) -> String {
        switch name {
        case "$pageview", "$screen": "doc.richtext"
        case "$pageleave": "rectangle.portrait.and.arrow.right"
        case "$autocapture": "hand.tap"
        case "$rageclick": "hand.tap.fill"
        case "$exception": "exclamationmark.triangle.fill"
        case "$identify", "$set": "person.crop.circle"
        default: isCustom(name) ? "bolt.fill" : "bolt"
        }
    }

    static func brandGlyph(for name: String) -> BrandObjectGlyph {
        switch name {
        case "$pageview", "$screen": .screenEvent
        case "$exception": .exceptionEvent
        case "$feature_flag_called": .featureFlagEvent
        default: .event
        }
    }

    /// Custom events take the warm secondary and PostHog's own autocapture
    /// recedes to the app accent, so a feed that is mostly `$autocapture` does
    /// not bury the handful of rows somebody deliberately instrumented.
    static func tint(for name: String) -> Color {
        if name == "$exception" { return Theme.Status.critical }
        return isCustom(name) ? Theme.accentWarm : Theme.accent
    }
}

struct EventRowPresentation: Equatable {
    let subtitle: String?
    let subtitleLineLimit: Int

    init(event: EventRow) {
        if let url = event.currentURL, let path = URL(string: url)?.path, !path.isEmpty {
            subtitle = path
            subtitleLineLimit = 2
        } else {
            subtitle = event.distinctID
            // Person identifiers are often UUIDs or much longer opaque keys.
            // One monospaced line keeps a single row from consuming the feed;
            // the complete value remains in the event detail.
            subtitleLineLimit = 1
        }
    }
}

struct EventRowView: View {
    let event: EventRow

    private var presentation: EventRowPresentation { EventRowPresentation(event: event) }

    var body: some View {
        DataRow(
            glyph: EventAppearance.glyph(for: event.event),
            brandGlyph: EventAppearance.brandGlyph(for: event.event),
            tint: EventAppearance.tint(for: event.event),
            title: EventAppearance.displayName(for: event.event, properties: event.properties),
            subtitle: presentation.subtitle,
            footnote: footnote,
            // The event name leads the row as its title now. The identifier
            // beneath it — a URL path or a distinct id — is what stays
            // monospaced, since that is the column being compared downwards.
            isSubtitleMonospaced: true,
            subtitleLineLimit: presentation.subtitleLineLimit,
            accessory: .none
        )
    }

    /// A clock time, not a relative one.
    ///
    /// Consecutive events can share a name, route and rounded relative time.
    /// The section header above already gives the rough
    /// when — "Just now", "Earlier today" — so the row's remaining job is to
    /// separate one event from the next, and only a real time does that.
    private var footnote: String? {
        guard let timestamp = event.timestamp else { return nil }
        return Calendar.current.isDateInToday(timestamp)
            ? timestamp.formatted(date: .omitted, time: .standard)
            : timestamp.formatted(date: .abbreviated, time: .standard)
    }
}

/// Bounded auto-refresh: 30s cadence, stops itself after five minutes.
@MainActor
@Observable
final class LiveTailController {
    private(set) var isRunning = false
    private(set) var secondsRemaining = 0
    private var task: Task<Void, Never>?

    private let interval = 30
    private let maxDuration = 300

    func start(_ refresh: @escaping @Sendable () async -> Void) {
        stop()
        isRunning = true
        secondsRemaining = maxDuration

        // The task inherits this type's main-actor isolation, so state reads and
        // writes below need no hops.
        task = Task { [weak self] in
            while let self, self.isRunning, self.secondsRemaining > 0 {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await refresh()
                self.secondsRemaining = max(0, self.secondsRemaining - self.interval)
                if self.secondsRemaining == 0 { self.stop() }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        isRunning = false
        secondsRemaining = 0
    }
}

private extension EventFilterToken {
    /// A suggestion row says which reading it is, since the same text is
    /// offered both as an event name and as a person.
    var suggestionText: String {
        switch kind {
        case .event: "Event named \(value)"
        case .person: "Person \(value)"
        case .property: "Property \(key) is \(value)"
        }
    }
}
