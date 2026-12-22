import Foundation
import GetHogKit

/// Everything Today shows, loaded in the order a person reads it.
///
/// "Needs you" goes first: five list reads that compute nothing plus one
/// error query. The sections below it are loaded when they scroll into view,
/// and their queries — chosen numbers, web visitors, survey responses — are
/// the only ones that spend from the query budget. Every read starts from its
/// saved copy, so a returning person sees the last answer at once.
@MainActor
@Observable
final class TodayFeedStore {
    // MARK: Needs you

    private(set) var needs: [TodayNeed] = []
    private(set) var checks: [TodayCheck: TodayCheck.State] = [:]
    private(set) var checkedAt: Date?
    private(set) var snoozedCount = 0
    private var rawNeeds: [TodayNeed] = []

    // MARK: Your numbers

    enum NumbersSource: Equatable {
        case chosen
        case suggested
    }

    private(set) var numbers: [SharedSnapshot.Metric] = []
    private(set) var numbersSource: NumbersSource = .suggested
    private(set) var numbersLoaded = false
    private(set) var isLoadingNumbers = false
    private(set) var suggestionNote = ""

    // MARK: What changed

    private(set) var annotations: [Annotation] = []
    private(set) var runningExperiments: [Experiment] = []
    private(set) var runningSurveys: [Survey] = []
    private(set) var surveyResponses: [String: Int] = [:]
    private(set) var changesLoaded = false
    /// The visit before this one; "new since" is measured from here.
    private(set) var since: Date?

    // MARK: Worth watching

    private(set) var watching: [SessionRecording] = []
    private(set) var watchingLoaded = false

    private var projectID: Int?

    var preferences: TodayPreferences? { projectID.map { TodayPreferences(projectID: $0) } }

    /// "All clear" is a claim, so it is only made when every check answered.
    var verdict: String? {
        guard checkedAt != nil else { return nil }
        return Self.verdict(needs: needs.count, unanswered: unanswered.count)
    }

    static func verdict(needs: Int, unanswered: Int) -> String? {
        if needs > 0 { return "\(needs) need\(needs == 1 ? "s" : "") you" }
        return unanswered == 0 ? "all clear" : nil
    }

    /// Checks that did not answer, named rather than hidden.
    var unanswered: [(check: TodayCheck, state: TodayCheck.State)] {
        TodayCheck.allCases.compactMap { check in
            let state = checks[check] ?? .pending
            return state == .failed || state == .locked ? (check, state) : nil
        }
    }

    private func reset(for projectID: Int) {
        guard self.projectID != projectID else { return }
        self.projectID = projectID
        needs = []; rawNeeds = []; checks = [:]; checkedAt = nil; snoozedCount = 0
        numbers = []; numbersLoaded = false
        annotations = []; runningExperiments = []; runningSurveys = []; surveyResponses = [:]
        changesLoaded = false
        watching = []; watchingLoaded = false
        since = TodayPreferences(projectID: projectID).lastVisit
    }

    // MARK: - Loading needs

    func loadNeeds(client: PostHogClient, projectID: Int, now: Date = Date()) async {
        reset(for: projectID)
        for check in TodayCheck.allCases where checks[check] == nil { checks[check] = .pending }

        let alertsEndpoint = PostHogAPI.alerts(projectID: projectID, insightID: nil)
        let healthEndpoint = PostHogAPI.healthIssues(projectID: projectID)
        let signalsEndpoint = PostHogAPI.signalReports(projectID: projectID)
        // Five, not the Inbox's fifty: each task embeds its runs, and fifty
        // can run to megabytes. Today needs only the newest.
        let tasksEndpoint = PostHogAPI.tasks(projectID: projectID, limit: 5)
        let errorsEndpoint = PostHogAPI.errorTrackingIssues(
            projectID: projectID,
            dateFrom: "-7d",
            orderBy: "last_seen",
            limit: 25
        )
        let ingestionEndpoint = PostHogAPI.ingestionWarnings(projectID: projectID, window: .sevenDays)

        // Saved answers first, so the list is on screen before PostHog is.
        if checkedAt == nil {
            var saved = TodayNeedsInput()
            var savedAt: Date?
            func note(_ date: Date) { savedAt = max(savedAt ?? date, date) }
            if let copy: (value: Page<InsightAlert>, savedAt: Date) = await client.savedCopy(alertsEndpoint) {
                saved.alerts = copy.value.results; note(copy.savedAt)
            }
            if let copy: (value: Page<HealthIssue>, savedAt: Date) = await client.savedCopy(healthEndpoint) {
                saved.health = copy.value.results; note(copy.savedAt)
            }
            if let copy: (value: ErrorTrackingResponse, savedAt: Date) = await client.savedCopy(errorsEndpoint) {
                saved.errors = copy.value.issues; note(copy.savedAt)
            }
            if let copy: (value: Page<SignalReport>, savedAt: Date) = await client.savedCopy(signalsEndpoint) {
                saved.signals = copy.value.results; note(copy.savedAt)
            }
            if let copy: (value: Page<AgentTask>, savedAt: Date) = await client.savedCopy(tasksEndpoint) {
                saved.tasks = copy.value.results; note(copy.savedAt)
            }
            if let savedAt, self.projectID == projectID, checkedAt == nil {
                publish(TodayNeedsRanking.needs(from: saved, now: now))
                checkedAt = savedAt
            }
        }

        async let alerts: Outcome<Page<InsightAlert>> = Self.read(client, alertsEndpoint)
        async let health: Outcome<Page<HealthIssue>> = Self.read(client, healthEndpoint)
        // Signals and Inbox are the two heavy pages (each task embeds its
        // runs), and both change on the scale of hours. A copy younger than
        // ten minutes is used as it is.
        async let signals: Outcome<Page<SignalReport>> = Self.attempt {
            try await client.sendCached(signalsEndpoint, ttl: 10 * 60)
        }
        async let tasks: Outcome<Page<AgentTask>> = Self.attempt {
            try await client.sendCached(tasksEndpoint, ttl: 10 * 60)
        }
        async let ingestion: Outcome<[IngestionWarning]> = Self.attempt {
            try IngestionWarning.decodeList(from: try await client.data(for: ingestionEndpoint))
        }
        async let errors: Outcome<ErrorTrackingResponse> = Self.read(client, errorsEndpoint)

        let results = await (alerts, health, signals, tasks, ingestion, errors)
        guard self.projectID == projectID, !Task.isCancelled else { return }

        var input = TodayNeedsInput()
        input.alerts = record(.alerts, results.0)?.results ?? []
        input.health = record(.health, results.1)?.results ?? []
        input.signals = record(.signals, results.2)?.results ?? []
        input.tasks = record(.inbox, results.3)?.results ?? []
        input.ingestion = record(.ingestion, results.4) ?? []
        input.errors = record(.errors, results.5)?.issues ?? []

        publish(TodayNeedsRanking.needs(from: input, now: now))
        checkedAt = now
        TodayPreferences(projectID: projectID).lastVisit = now
    }

    /// Applies this device's snoozes to the ranked list.
    private func publish(_ ranked: [TodayNeed]) {
        rawNeeds = ranked
        applySnoozes()
    }

    func applySnoozes(now: Date = Date()) {
        guard let preferences else { return }
        let active = preferences.snoozes.filter { $0.value > now }
        needs = rawNeeds.filter { active[$0.id] == nil }
        snoozedCount = rawNeeds.count - needs.count
    }

    func snooze(_ need: TodayNeed) {
        preferences?.snooze(need.id)
        applySnoozes()
    }

    func unsnoozeAll() {
        preferences?.unsnoozeAll()
        applySnoozes()
    }

    private func record<T: Sendable>(_ check: TodayCheck, _ outcome: Outcome<T>) -> T? {
        switch outcome {
        case .value(let value):
            checks[check] = .answered
            return value
        case .locked:
            checks[check] = .locked
        case .failed:
            checks[check] = .failed
        }
        return nil
    }

    // MARK: - Your numbers

    /// Chosen insights, or a suggestion: web visitors and the pinned
    /// dashboard's headline tiles. Never an empty card that only says "go
    /// elsewhere": a pinned dashboard with nothing computed gets its first
    /// few tiles computed here, through the same on-device cache its own
    /// screen uses.
    func loadNumbers(
        client: PostHogClient,
        projectID: Int,
        snapshot: SharedSnapshot?,
        pinnedDashboardID: Int?
    ) async {
        reset(for: projectID)
        isLoadingNumbers = true
        defer { isLoadingNumbers = false; numbersLoaded = true }

        let chosen = TodayPreferences(projectID: projectID).numbers
        if !chosen.isEmpty {
            numbersSource = .chosen
            var metrics: [SharedSnapshot.Metric] = []
            for insightID in chosen {
                if let metric = await Self.metric(client: client, projectID: projectID, insightID: insightID) {
                    metrics.append(metric)
                }
            }
            guard self.projectID == projectID else { return }
            numbers = metrics
            return
        }

        numbersSource = .suggested
        async let web = Self.webVisitors(client: client, projectID: projectID)
        var tiles = snapshot?.metrics.prefix(3).map { $0 } ?? []
        if tiles.isEmpty, let pinnedDashboardID {
            tiles = await Self.pinnedTiles(client: client, projectID: projectID, dashboardID: pinnedDashboardID)
        }
        let visitors = await web
        guard self.projectID == projectID else { return }
        numbers = Array((tiles + visitors).prefix(TodayPreferences.maxNumbers))
        let sources = [tiles.isEmpty ? nil : "your pinned dashboard", visitors.isEmpty ? nil : "your site"].compactMap { $0 }
        suggestionNote = "Suggested from \(ListFormatter.localizedString(byJoining: sources)). Choose your own any time."

    }

    func choose(_ insightIDs: [Int]) {
        preferences?.numbers = insightIDs
        numbersLoaded = false
    }

    private static func metric(client: PostHogClient, projectID: Int, insightID: Int) async -> SharedSnapshot.Metric? {
        let compute = PostHogAPI.computeInsight(projectID: projectID, insightID: insightID)
        // The tile cache first, then PostHog's own cache, then a computation
        // that the next visit reuses.
        if let saved: Insight = try? await client.sendCached(compute, ttl: DashboardDetailStore.staleAfter),
           !DashboardDetailStore.isPastTargetAge(saved),
           let metric = SharedSnapshot.Metric(insight: saved, dashboardID: nil) {
            return metric
        }
        if let cached: Insight = try? await client.send(PostHogAPI.insight(projectID: projectID, insightID: insightID)),
           let metric = SharedSnapshot.Metric(insight: cached, dashboardID: nil) {
            return metric
        }
        guard let computed: Insight = try? await client.send(compute) else { return nil }
        return SharedSnapshot.Metric(insight: computed, dashboardID: nil)
    }

    private static func pinnedTiles(client: PostHogClient, projectID: Int, dashboardID: Int) async -> [SharedSnapshot.Metric] {
        guard let dashboard: Dashboard = try? await client.send(
            PostHogAPI.dashboard(projectID: projectID, dashboardID: dashboardID)
        ) else { return [] }
        var metrics: [SharedSnapshot.Metric] = []
        for tile in dashboard.tiles.sorted(by: { ($0.order ?? 0) < ($1.order ?? 0) }) {
            guard metrics.count < 3, let insight = tile.insight else { continue }
            if let metric = SharedSnapshot.Metric(insight: insight, dashboardID: dashboardID) {
                metrics.append(metric)
                continue
            }
            let compute = PostHogAPI.computeInsight(projectID: projectID, insightID: insight.id)
            if let computed: Insight = try? await client.sendCached(compute, ttl: DashboardDetailStore.staleAfter),
               let metric = SharedSnapshot.Metric(insight: computed, dashboardID: dashboardID) {
                metrics.append(metric)
            }
        }
        return metrics
    }

    private static func webVisitors(client: PostHogClient, projectID: Int) async -> [SharedSnapshot.Metric] {
        let endpoint = PostHogAPI.webOverview(projectID: projectID, dateFrom: "-7d", compare: true)
        guard let response: WebOverviewResponse = try? await client.sendCached(endpoint, ttl: 15 * 60),
              let visitors = response.metric(named: "visitors"),
              let value = visitors.value
        else { return [] }
        var metrics = [SharedSnapshot.Metric(
            id: "web.visitors",
            title: "Visitors · 7 days",
            value: value,
            unit: nil,
            previous: visitors.previous,
            sparkline: [],
            dashboardID: nil
        )]
        if let sessions = response.metric(named: "sessions"), let count = sessions.value {
            metrics.append(SharedSnapshot.Metric(
                id: "web.sessions",
                title: "Sessions · 7 days",
                value: count,
                unit: nil,
                previous: sessions.previous,
                sparkline: [],
                dashboardID: nil
            ))
        }
        return metrics
    }

    // MARK: - What changed

    func loadChanges(client: PostHogClient, projectID: Int, now: Date = Date()) async {
        reset(for: projectID)
        let from = since ?? now.addingTimeInterval(-7 * 86_400)

        async let annotationPage: Page<Annotation>? = try? client.send(PostHogAPI.annotations(projectID: projectID, limit: 50))
        async let experimentPage: Page<Experiment>? = try? client.send(PostHogAPI.experiments(projectID: projectID))
        async let surveyPage: Page<Survey>? = try? client.send(PostHogAPI.surveys(projectID: projectID))
        let (annotationResult, experimentResult, surveyResult) = await (annotationPage, experimentPage, surveyPage)
        guard self.projectID == projectID else { return }

        annotations = (annotationResult?.results ?? [])
            .filter { ($0.createdAt ?? $0.dateMarker ?? .distantPast) > from }
            .sorted { ($0.dateMarker ?? .distantPast) > ($1.dateMarker ?? .distantPast) }
        runningExperiments = (experimentResult?.results ?? []).filter { $0.status == .running && !$0.archived }
        runningSurveys = (surveyResult?.results ?? []).filter(\.isRunning)
        changesLoaded = true

        // One small query, and only when a survey is running to count for.
        guard !runningSurveys.isEmpty else { return }
        let stamp = Self.hogQLTimestamp(from)
        let sql = """
            SELECT properties.$survey_id AS survey, count() AS responses \
            FROM events WHERE event = 'survey sent' AND timestamp > toDateTime('\(stamp)') \
            GROUP BY survey
            """
        guard let response: QueryResponse = try? await client.send(PostHogAPI.hogql(projectID: projectID, sql: sql)),
              self.projectID == projectID
        else { return }
        var counts: [String: Int] = [:]
        for row in response.rows where row.values.count >= 2 {
            if case .string(let id) = row.values[0], case .number(let count) = row.values[1] {
                counts[id] = Int(count)
            }
        }
        surveyResponses = counts
    }

    static func hogQLTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    // MARK: - Worth watching

    /// The recordings page the Sessions tab reads, so the two share one
    /// request and one saved copy.
    func loadWatching(client: PostHogClient, projectID: Int) async {
        reset(for: projectID)
        let endpoint = PostHogAPI.sessionRecordings(projectID: projectID, limit: 50)
        if watching.isEmpty, let saved: (value: RecordingList, savedAt: Date) = await client.savedCopy(endpoint) {
            watching = Self.worthWatching(saved.value.results)
        }
        guard let list: RecordingList = try? await client.send(endpoint), self.projectID == projectID else {
            watchingLoaded = true
            return
        }
        watching = Self.worthWatching(list.results)
        watchingLoaded = true
    }

    static func worthWatching(_ recordings: [SessionRecording]) -> [SessionRecording] {
        Array(
            recordings
                .filter(\.hasErrors)
                .sorted {
                    if $0.consoleErrorCount != $1.consoleErrorCount { return $0.consoleErrorCount > $1.consoleErrorCount }
                    return ($0.startTime ?? .distantPast) > ($1.startTime ?? .distantPast)
                }
                .prefix(3)
        )
    }

    // MARK: - Reads

    enum Outcome<T: Sendable>: Sendable {
        case value(T)
        case locked
        case failed
    }

    nonisolated private static func read<T: Decodable & Sendable>(_ client: PostHogClient, _ endpoint: Endpoint) async -> Outcome<T> {
        await attempt { try await client.send(endpoint) }
    }

    nonisolated private static func attempt<T: Sendable>(_ body: () async throws -> T) async -> Outcome<T> {
        do {
            return .value(try await body())
        } catch PostHogError.forbidden {
            return .locked
        } catch {
            return .failed
        }
    }
}
