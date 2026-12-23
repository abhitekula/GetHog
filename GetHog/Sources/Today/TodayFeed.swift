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
    /// True once every check has answered; the sections below wait for it.
    private(set) var needsSettled = false
    private var rawNeeds: [TodayNeed] = []
    private var rawInboxTasks: [AgentTask] = []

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

    /// The latest changes people made to flags, dashboards, insights,
    /// experiments and surveys since the last visit. Empty, never an error, when
    /// the key lacks `activity_log:read`: Today does not nag about a scope.
    private(set) var recentActivity: [ActivityLogEntry] = []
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
        let pending = TodayCheck.allCases.filter { (checks[$0] ?? .pending) == .pending }.count
        return Self.verdict(needs: needs.count, unanswered: unanswered.count + pending)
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
        needs = []; rawNeeds = []; rawInboxTasks = []; checks = [:]; checkedAt = nil; snoozedCount = 0
        needsSettled = false
        numbers = []; numbersLoaded = false
        recentActivity = []; annotations = []; runningExperiments = []; runningSurveys = []; surveyResponses = [:]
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
        let tasksEndpoint = PostHogAPI.tasks(projectID: projectID, limit: 2)
        let errorsEndpoint = PostHogAPI.errorTrackingIssues(
            projectID: projectID,
            dateFrom: "-7d",
            orderBy: "last_seen",
            limit: 25
        )
        let ingestionEndpoint = PostHogAPI.ingestionWarnings(projectID: projectID, window: .sevenDays)

        // Saved answers first, read side by side, so the list is on screen
        // before PostHog is.
        if checkedAt == nil {
            async let savedAlerts: (value: Page<InsightAlert>, savedAt: Date)? = client.savedCopy(alertsEndpoint)
            async let savedHealth: (value: Page<HealthIssue>, savedAt: Date)? = client.savedCopy(healthEndpoint)
            async let savedErrors: (value: ErrorTrackingResponse, savedAt: Date)? = client.savedCopy(errorsEndpoint)
            async let savedSignals: (value: Page<SignalReport>, savedAt: Date)? = client.savedCopy(signalsEndpoint)
            async let savedTasks: (value: Page<AgentTask>, savedAt: Date)? = client.savedCopy(tasksEndpoint)
            let copies = await (savedAlerts, savedHealth, savedErrors, savedSignals, savedTasks)
            var saved = TodayNeedsInput()
            saved.alerts = copies.0?.value.results ?? []
            saved.health = copies.1?.value.results ?? []
            saved.errors = copies.2?.value.issues ?? []
            saved.signals = copies.3?.value.results ?? []
            saved.tasks = copies.4?.value.results ?? []
            let savedAt = [copies.0?.savedAt, copies.1?.savedAt, copies.2?.savedAt, copies.3?.savedAt, copies.4?.savedAt]
                .compactMap { $0 }.max()
            if let savedAt, self.projectID == projectID, checkedAt == nil {
                publish(TodayNeedsRanking.needs(from: saved, now: now))
                checkedAt = savedAt
                RequestTrace.record("ui today-saved")
            }
        }

        async let alerts: Outcome<Page<InsightAlert>> = Self.read(client, alertsEndpoint)
        async let health: Outcome<Page<HealthIssue>> = Self.read(client, healthEndpoint)
        // Signals is a heavy page that changes on the scale of hours; a copy
        // younger than ten minutes is used as it is.
        async let signals: Outcome<Page<SignalReport>> = Self.attempt {
            try await client.sendCached(signalsEndpoint, ttl: 10 * 60)
        }
        async let ingestion: Outcome<[IngestionWarning]> = Self.attempt {
            try IngestionWarning.decodeList(from: try await client.data(for: ingestionEndpoint))
        }
        async let errors: Outcome<ErrorTrackingResponse> = Self.read(client, errorsEndpoint)

        let results = await (alerts, health, signals, ingestion, errors)
        guard self.projectID == projectID, !Task.isCancelled else { return }

        var input = TodayNeedsInput()
        input.alerts = record(.alerts, results.0)?.results ?? []
        input.health = record(.health, results.1)?.results ?? []
        input.signals = record(.signals, results.2)?.results ?? []
        input.ingestion = record(.ingestion, results.3) ?? []
        input.errors = record(.errors, results.4)?.issues ?? []
        // Until Inbox answers, its last copy stands in, and "all clear" waits.
        input.tasks = rawInboxTasks
        publish(TodayNeedsRanking.needs(from: input, now: now))
        checkedAt = now
        RequestTrace.record("ui today-live")

        // Inbox last, and on its own. PostHog's task list cannot be trimmed:
        // every task carries its whole run history, nearly 100 KB each, and
        // there is no count or status filter. So Today reads the newest two,
        // only after the other checks have answered, and reuses a copy for
        // half an hour.
        let tasks: Outcome<Page<AgentTask>> = await Self.readCached(client, tasksEndpoint, ttl: 30 * 60)
        guard self.projectID == projectID, !Task.isCancelled else { return }
        input.tasks = record(.inbox, tasks)?.results ?? []
        rawInboxTasks = input.tasks
        publish(TodayNeedsRanking.needs(from: input, now: now))
        needsSettled = true
        TodayPreferences(projectID: projectID).lastVisit = now
        RequestTrace.record("ui today-inbox")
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
        defer { RequestTrace.record("ui today-numbers") }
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
        // The first few insight tiles only: a dashboard of tables has no
        // single number to lift, and trying every tile would compute them all.
        let candidates = dashboard.tiles
            .sorted(by: { ($0.order ?? 0) < ($1.order ?? 0) })
            .filter { $0.insight != nil }
            .prefix(4)
        for tile in candidates {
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

    static let activityScopes = ["FeatureFlag", "Dashboard", "Insight", "Experiment", "Survey"]

    /// People's changes since `from`, newest first, at most four. A change
    /// PostHog made itself is left out: it is not news someone needs to hear.
    static func recent(_ entries: [ActivityLogEntry], since from: Date) -> [ActivityLogEntry] {
        Array(
            entries
                .filter { !$0.isSystem && ($0.createdAt ?? .distantPast) > from }
                .sorted { ($0.createdAt ?? .distantPast) > ($1.createdAt ?? .distantPast) }
                .prefix(4)
        )
    }

    private static func fetchActivity(client: PostHogClient, projectID: Int, now: Date) async -> Page<ActivityLogEntry>? {
        guard ActivityAccessMemory.shouldAsk(projectID: projectID, now: now) else { return nil }
        do {
            let page: Page<ActivityLogEntry> = try await client.send(
                PostHogAPI.activityLog(projectID: projectID, scopes: activityScopes, pageSize: 10)
            )
            ActivityAccessMemory.record(refusedAt: nil, projectID: projectID)
            return page
        } catch let error as PostHogError {
            switch error {
            case .paymentRequired, .forbidden, .accessDenied:
                ActivityAccessMemory.record(refusedAt: now, projectID: projectID)
            default: break
            }
            return nil
        } catch {
            return nil
        }
    }

    func loadChanges(client: PostHogClient, projectID: Int, now: Date = Date()) async {
        reset(for: projectID)
        let from = since ?? now.addingTimeInterval(-7 * 86_400)

        async let annotationPage: Page<Annotation>? = try? client.send(PostHogAPI.annotations(projectID: projectID, limit: 50))
        async let experimentPage: Page<Experiment>? = try? client.send(PostHogAPI.experiments(projectID: projectID))
        async let surveyPage: Page<Survey>? = try? client.send(PostHogAPI.surveys(projectID: projectID))
        async let activityPage: Page<ActivityLogEntry>? = Self.fetchActivity(client: client, projectID: projectID, now: now)
        let (annotationResult, experimentResult, surveyResult, activityResult) =
            await (annotationPage, experimentPage, surveyPage, activityPage)
        guard self.projectID == projectID else { return }

        recentActivity = Self.recent(activityResult?.results ?? [], since: from)

        annotations = (annotationResult?.results ?? [])
            .filter { ($0.createdAt ?? $0.dateMarker ?? .distantPast) > from }
            .sorted { ($0.dateMarker ?? .distantPast) > ($1.dateMarker ?? .distantPast) }
        runningExperiments = (experimentResult?.results ?? []).filter { $0.status == .running && !$0.archived }
        runningSurveys = (surveyResult?.results ?? []).filter(\.isRunning)
        changesLoaded = true
        RequestTrace.record("ui today-changes")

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
        RequestTrace.record("ui today-watching")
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

    nonisolated private static func readCached<T: Decodable & Sendable>(
        _ client: PostHogClient,
        _ endpoint: Endpoint,
        ttl: TimeInterval
    ) async -> Outcome<T> {
        await attempt { try await client.sendCached(endpoint, ttl: ttl) }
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
