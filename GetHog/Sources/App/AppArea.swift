import SwiftUI

/// The five tabs: where a person goes, not which PostHog product answers.
///
/// Today and Search are one screen each. The other three hold several, and a
/// title menu inside the tab moves between them; each remembers the last one
/// it showed. The fourth tab is Issues or Releases — chosen once per sign-in
/// from what the project uses, and after that only by the person — and the
/// other set stays one search away.
enum AppArea: String, CaseIterable, Hashable, Sendable {
    case today, metrics, users, issues, releases, search

    static let dataAndToolsTitle = "Data and tools"

    var title: String {
        switch self {
        case .today: "Today"
        case .metrics: "Metrics"
        case .users: "Users"
        case .issues: "Issues"
        case .releases: "Releases"
        case .search: "Search"
        }
    }

    var systemImage: String {
        switch self {
        case .today: "sun.horizon"
        case .metrics: "chart.xyaxis.line"
        case .users: "person.2"
        case .issues: "exclamationmark.triangle"
        case .releases: "flag"
        case .search: "magnifyingglass"
        }
    }

    /// In the order the title menu lists them. The first is where the area
    /// opens, and stays one tap away.
    var screens: [AppTab] {
        switch self {
        case .today: [.today]
        case .search: [.search]
        default: AppTab.sections.first { $0.title == title }?.tabs ?? []
        }
    }

    var firstScreen: AppTab { screens[0] }

    /// Whether the area's tab switches between screens.
    var hasScreenMenu: Bool { screens.count > 1 }

    /// The area a screen lives in, or nil for Data and tools and Settings,
    /// which are reached from Search.
    static func home(of tab: AppTab) -> AppArea? {
        allCases.first { $0.screens.contains(tab) }
    }

    /// The two choices for the fourth tab.
    static let fourthChoices: [AppArea] = [.issues, .releases]
}

/// What the tab bar selects. In compact width it is always an area; in
/// regular width the sidebar can also select a single screen from its groups.
enum RootSelection: Hashable, Sendable, RawRepresentable {
    case area(AppArea)
    case screen(AppTab)

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "area": guard let area = AppArea(rawValue: parts[1]) else { return nil }; self = .area(area)
        case "screen": guard let tab = AppTab(rawValue: parts[1]) else { return nil }; self = .screen(tab)
        default: return nil
        }
    }

    var rawValue: String {
        switch self {
        case .area(let area): "area.\(area.rawValue)"
        case .screen(let tab): "screen.\(tab.rawValue)"
        }
    }
}

/// Supplied by an area's tab to the screen it shows, so the screen's root can
/// offer the area's other screens from its title.
struct AreaScreenMenu: Equatable {
    let area: AppArea
    let current: AppTab
}

extension EnvironmentValues {
    @Entry var areaScreenMenu: AreaScreenMenu?
    /// Switches an area's tab to one of its screens. Set by `RootView`.
    @Entry var showAreaScreen: @MainActor (AppTab) -> Void = { _ in }
    /// Opens a screen from Search's index: its area's tab when the area is
    /// in the bar, otherwise its sidebar row. Set by `RootView`.
    @Entry var openIndexedScreen: (@MainActor (AppTab) -> Void)? = nil
    /// Whether the root shows the five area tabs (narrow or short windows)
    /// rather than the grouped sidebar. Set by `RootView`.
    @Entry var usesAreaTabs: Bool = true
}

extension View {
    /// The native title menu listing the area's screens, when this screen is
    /// an area's root. Apply it where the screen's navigation title is.
    func areaTitleMenu() -> some View { modifier(AreaTitleMenuModifier()) }
}

private struct AreaTitleMenuModifier: ViewModifier {
    @Environment(\.areaScreenMenu) private var menu
    @Environment(\.showAreaScreen) private var show
    #if os(iOS)
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    func body(content: Content) -> some View {
        #if os(iOS)
        if let menu, menu.area.hasScreenMenu {
            content
            // Inline from the start. A large title (and inline-large too)
            // hides the menu and its chevron until the list scrolls, which
            // left the area's other screens undiscoverable.
            .toolbarTitleDisplayMode(.inline)
            .toolbarTitleMenu {
                ForEach(menu.area.screens.filter { model.canOpen($0) || $0 == menu.current }, id: \.self) { tab in
                    Button {
                        show(tab)
                    } label: {
                        if tab == menu.current {
                            Label(tab.title, systemImage: "checkmark")
                        } else {
                            Label(tab.title, systemImage: tab.systemImage)
                        }
                    }
                }
            }
        } else if menu != nil, sizeClass == .compact {
            // An area root with no screens to switch between (Today, Search).
            // A plain large title took a row of its own under the toolbar,
            // so the screen started a whole row below the button beside it.
            // Inline-large puts the same large title on the button's row and
            // still collapses to inline on scroll; with no menu to hide, the
            // caveat above does not apply. Compact width only: under iPad's
            // top tab bar an inline-large title was not drawn at all.
            content.toolbarTitleDisplayMode(.inlineLarge)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension SearchFieldPlacement {
    /// A screen's own search, always showing under its title. The area tabs
    /// use inline titles for their screen menus, and an inline title hides an
    /// automatic search drawer until the list is pulled down.
    static var rootScreen: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }
}

extension AppTab {
    /// Other words people use for a screen, so Search finds it by the name
    /// they have in mind: PostHog's own product names, older names in this
    /// app, and the everyday word.
    var searchTerms: [String] {
        switch self {
        case .today: ["home", "overview", "needs"]
        case .dashboards: ["boards", "reports"]
        case .insights: ["charts", "trends", "funnels", "retention", "graphs"]
        case .webAnalytics: ["web analytics", "traffic", "pageviews", "visitors", "referrers"]
        case .llm: ["AI", "LLM analytics", "generations", "AI costs", "tokens", "prompts", "prompt library"]
        case .sql: ["HogQL", "query", "SQL editor"]
        case .templates: ["dashboard templates"]
        case .sessions: ["replay", "session replay", "recordings", "videos"]
        case .people: ["persons", "users", "cohorts", "customers"]
        case .events: ["activity", "live events", "event stream"]
        case .groups: ["companies", "accounts", "organizations"]
        case .clickmap: ["heatmap", "clickmap", "clicks", "scroll map"]
        case .sessionSummaries: ["AI", "replay summaries", "session summaries"]
        case .surveys: ["feedback", "NPS", "questionnaire"]
        case .support: ["tickets", "help desk", "conversations"]
        case .errorTracking: ["exceptions", "crashes", "error tracking", "bugs"]
        case .alerts: ["alerts", "notifications", "thresholds", "monitors"]
        case .health: ["SDK health", "SDKs", "outdated"]
        case .ingestion: ["ingestion warnings", "warnings", "dropped events"]
        case .logs: ["logging", "log messages"]
        case .tracing: ["traces", "spans", "APM"]
        case .signals: ["anomalies", "signal reports"]
        case .inbox: ["tasks", "agent tasks"]
        case .flags: ["feature flags", "toggles", "rollouts"]
        case .experiments: ["A/B tests", "AB tests", "split tests"]
        case .earlyAccess: ["beta", "feature previews", "early access"]
        case .annotations: ["notes", "markers", "releases"]
        case .activity: ["activity log", "audit", "history", "changes", "who changed"]
        case .warehouse: ["data warehouse", "sources", "tables"]
        case .pipelines: ["CDP", "destinations", "transformations", "batch exports"]
        case .automation: ["workflows", "messaging", "endpoints", "subscriptions"]
        case .actions: ["action definitions"]
        case .taxonomy: ["data management", "properties", "event definitions", "definitions"]
        case .notebooks: ["docs", "notes"]
        case .max: ["AI", "assistant", "chat", "PostHog AI"]
        case .renders: ["exports", "renders", "downloads", "video exports"]
        case .settings: ["account", "sign out", "preferences", "fourth tab"]
        case .search: []
        }
    }

    /// Whether Search should offer this screen for what was typed.
    func matchesSearch(_ needle: String) -> Bool {
        title.localizedCaseInsensitiveContains(needle)
            || searchTerms.contains { $0.localizedCaseInsensitiveContains(needle) }
    }
}

