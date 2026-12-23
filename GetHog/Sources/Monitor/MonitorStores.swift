import GetHogKit
import SwiftUI

/// Loading for the three "what needs my attention" surfaces.
///
/// One file because the three stores are the same shape — fetch a page, keep an
/// error string, stamp the load — and three near-identical files would be three
/// places to fix the same bug. The screens differ; the loading does not.
///
/// A generic store was tried and rejected: `Page<T>` decoding plus the
/// per-resource sort each screen needs put the type parameters in the view
/// layer, which is exactly where they are least useful.

@MainActor
@Observable
final class InboxStore {
    var tasks: [AgentTask] = []
    var isLoading = false
    var isLoadingMore = false
    var error: String?
    var loadedAt: Date?
    /// Whether PostHog has more tasks past the ones loaded.
    var hasMore = false
    private var projectID: Int?

    /// The first page: the saved copy at once, then the live one.
    func load(client: PostHogClient, projectID: Int) async {
        let endpoint = PostHogAPI.tasks(projectID: projectID)
        if self.projectID != projectID {
            self.projectID = projectID
            tasks = []
            loadedAt = nil
            if let saved: (value: Page<AgentTask>, savedAt: Date) = await client.savedCopy(endpoint) {
                apply(saved.value, replacing: true)
                loadedAt = saved.savedAt
                RequestTrace.record("ui inbox-saved")
            }
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let page: Page<AgentTask> = try await client.send(endpoint)
            guard self.projectID == projectID else { return }
            apply(page, replacing: true)
            loadedAt = Date()
            error = nil
            RequestTrace.record("ui inbox-live")
        } catch is CancellationError {
        } catch {
            self.error = (error as? PostHogError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// The next page, appended.
    func loadMore(client: PostHogClient, projectID: Int) async {
        guard hasMore, !isLoadingMore, self.projectID == projectID else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page: Page<AgentTask> = try await client.send(
                PostHogAPI.tasks(projectID: projectID, offset: tasks.count)
            )
            guard self.projectID == projectID else { return }
            apply(page, replacing: false)
        } catch is CancellationError {
        } catch {
            self.error = (error as? PostHogError)?.localizedDescription ?? error.localizedDescription
        }
    }

    private func apply(_ page: Page<AgentTask>, replacing: Bool) {
        // The list has no archived rows to filter — see `PostHogAPI.tasks`,
        // where the missing archive parameter is documented — but the field
        // is honoured rather than ignored in case that changes.
        let fresh = page.results.filter { !$0.archived }
        if replacing {
            tasks = fresh
        } else {
            let known = Set(tasks.map(\.id))
            tasks += fresh.filter { !known.contains($0.id) }
        }
        hasMore = page.next != nil
    }
}

@MainActor
@Observable
final class SignalsStore {
    var reports: [SignalReport] = []
    var isLoading = false
    var error: String?
    var loadedAt: Date?
    private var loadedScope: ResultScope?
    private var requestAuthority = ResultRequestAuthority()

    var resultState: ResultSurfaceState {
        ResultSurfaceState.resolve(
            lastSuccess: loadedAt.map {
                ResultSuccess(
                    content: reports.isEmpty ? .empty : .populated,
                    updatedAt: $0,
                    scope: loadedScope
                )
            },
            currentScope: requestAuthority.currentScope,
            isLoading: requestAuthority.isLoading,
            failure: error.map { LoadFailure(summary: $0) }
        )
    }

    func load(client: PostHogClient, authority: ResourceRequestAuthority) async {
        let scope = ResultScope.request(authority: authority)
        let token = requestAuthority.begin(scope: scope)
        isLoading = true
        defer {
            if requestAuthority.finish(token) { isLoading = false }
        }
        do {
            let page: Page<SignalReport> = try await client.send(
                PostHogAPI.signalReports(projectID: authority.projectID)
            )
            guard requestAuthority.owns(token) else { return }
            reports = page.results
            loadedAt = Date()
            loadedScope = scope
            error = nil
        } catch {
            guard requestAuthority.owns(token) else { return }
            self.error = (error as? PostHogError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// Grouped by status, decisions first.
    var grouped: [(status: SignalReportStatus, reports: [SignalReport])] {
        Dictionary(grouping: reports, by: \.status)
            .sorted { $0.key.rank < $1.key.rank }
            .map { ($0.key, $0.value) }
    }
}

@MainActor
@Observable
final class HealthStore {
    var issues: [HealthIssue] = []
    var isLoading = false
    var error: String?
    var loadedAt: Date?

    func load(client: PostHogClient, projectID: Int) async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page: Page<HealthIssue> = try await client.send(
                PostHogAPI.healthIssues(projectID: projectID)
            )
            issues = page.results.sorted(by: HealthIssue.mostUrgentFirst)
            loadedAt = Date()
            error = nil
        } catch {
            self.error = (error as? PostHogError)?.localizedDescription ?? error.localizedDescription
        }
    }

    var active: [HealthIssue] { issues.filter { $0.status == .active } }
    var resolved: [HealthIssue] { issues.filter { $0.status != .active } }

    /// Drives the tab badge. Only critical *and* still active counts —
    /// badging a resolved issue trains people to ignore the badge.
    var criticalCount: Int {
        active.filter { $0.severity == .critical }.count
    }
}
