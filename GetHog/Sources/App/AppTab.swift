import SwiftUI

enum ScreenNavigationPlacement: Sendable {
    case standalone
    case visionSectionDetail
}

private struct ScreenNavigationPlacementKey: EnvironmentKey {
    static let defaultValue = ScreenNavigationPlacement.standalone
}

extension EnvironmentValues {
    var screenNavigationPlacement: ScreenNavigationPlacement {
        get { self[ScreenNavigationPlacementKey.self] }
        set { self[ScreenNavigationPlacementKey.self] = newValue }
    }
}

enum AppTab: String, Hashable, CaseIterable {
    /// The briefing: what moved in this project since the reader last looked.
    ///
    /// First in the bar because it answers the question most visits start
    /// with — "is anything wrong, and is anything new" — without the reader
    /// having to know which dashboard holds the answer.
    case today
    case dashboards, events, sessions, flags
    /// The saved-insight library.
    ///
    /// A screen of its own rather than a corner of Dashboards, because saved
    /// insights and dashboards are different collections. An insight saved from
    /// the console's own editor can belong to no dashboard at all, so before
    /// this tab existed the app could not reach it by any route.
    case insights
    case webAnalytics, clickmap, people, sql
    case errorTracking, alerts, sessionSummaries, tracing, logs
    case support, inbox, signals, health, ingestion
    case experiments, surveys, earlyAccess
    case llm, warehouse, pipelines, automation, actions, annotations, activity
    case notebooks, max, renders, templates
    case groups, taxonomy
    case settings
    /// One field over everything: the app's own screens, and every object in the
    /// project via PostHog's index.
    ///
    /// This is the fifth tab, and it is also the index of everything the phone's
    /// tab bar cannot hold — the two used to be separate and could not both fit.
    /// A phone's bar holds five items; four are product surfaces and the fifth
    /// has to be the way to every screen in `AppTab.secondary` — Settings
    /// included, since the index is the only route to it on a phone.
    ///
    /// Screens are named through the array rather than counted in prose, so the
    /// explanation stays current as screens are added.
    ///
    /// So they are one surface. The index already had a search field over the
    /// screen names; it now searches the project's objects in the same breath,
    /// which is one field where there were two and costs no product surface its
    /// slot. In regular width the sidebar lists every screen itself, so only the
    /// object half is shown there.
    case search

    /// A stable, non-sensitive witness for the root the active shell mounted.
    /// Acceptance automation waits for this exact value before it treats a
    /// loading, empty, or rendered descendant as belonging to a destination.
    var selectedRootAccessibilityIdentifier: String {
        "gethog.root.\(rawValue)"
    }

    var title: String {
        switch self {
        case .today: "Today"
        case .dashboards: "Dashboards"
        case .events: "Events"
        // Deliberately "Sessions", not "Replays": the tab must never promise
        // video before the player has loaded, and mobile-source recordings can
        // never be played at all.
        case .sessions: "Sessions"
        case .flags: "Flags"
        // "Insights", the console's own word for the collection. Deliberately
        // not "Charts": a saved insight is a saved *question*, and it may be a
        // HogQL result table, a headline value, or another non-chart display.
        case .insights: "Insights"
        case .webAnalytics: "Web"
        // "Clickmap", not "Heatmap" — and the reason has changed, so the old one
        // is not left standing. It used to be that no page screenshot existed to
        // overlay. One does now, and the app draws it.
        //
        // The name stays for three reasons that survive that: a render exists
        // only for URLs somebody saved in the web console (one, here, against a
        // whole site's traffic), the aggregate charts span *every* URL so no
        // single page image backs them, and what is drawn is discrete points
        // rather than a smoothed density field. "Heatmap" would promise the
        // picture on every visit and deliver it almost never.
        case .clickmap: "Heatmaps"
        case .people: "People"
        case .sql: "SQL"
        case .errorTracking: "Errors"
        case .alerts: "Alerts"
        // "Summaries", not "AI summaries": the screen's own header says a model
        // wrote them, and the tab has to fit a sidebar row beside "Ingestion".
        case .sessionSummaries: "Summaries"
        case .tracing: "Tracing"
        case .logs: "Logs"
        // "Support", the name PostHog's own console gives the product at
        // `/support/tickets`. Deliberately not "Conversations", which is the API
        // prefix it shares with Max — two products, one namespace, and the tab
        // bar is the last place to reproduce that ambiguity.
        case .support: "Support"
        case .inbox: "Inbox"
        case .signals: "Signals"
        case .health: "Health"
        // "Ingestion", not "Warnings": the screen answers "is my data arriving
        // intact", and a tab called Warnings sits next to Health and Errors
        // saying nothing about which of the three it is.
        case .ingestion: "Ingestion"
        case .experiments: "Experiments"
        case .surveys: "Surveys"
        case .earlyAccess: "Early access"
        case .llm: "LLM"
        case .warehouse: "Warehouse"
        case .pipelines: "Pipelines"
        case .automation: "Automation"
        case .actions: "Actions"
        case .annotations: "Annotations"
        case .activity: "Activity"
        case .notebooks: "Notebooks"
        case .max: "Max"
        // "Renders", not "Exports": `GET /exports/` is named for chart exports
        // and returns none — every row is a video render of a session recording,
        // and a tab called "Exports" would promise CSVs that are not on it.
        case .renders: "Exports"
        // "Templates", not "Dashboard templates": the word already sits under a
        // sidebar heading, and the longer name is the one that truncates.
        case .templates: "Templates"
        case .groups: "Groups"
        case .taxonomy: "Taxonomy"
        case .settings: "Settings"
        // "Browse", not "Search": the tab is the index of every screen the
        // bar cannot hold, with a search field at its top. Named for the
        // larger job, so a reader looking for Logs knows where to go.
        case .search: "Search"
        }
    }

    var systemImage: String {
        switch self {
        case .today: "sun.horizon"
        case .dashboards: "square.grid.2x2"
        case .events: "bolt"
        case .sessions: "rectangle.stack"
        case .flags: "flag"
        // The same glyph used for line-chart tiles and verified by
        // `SymbolNameTests`.
        case .insights: "chart.xyaxis.line"
        case .webAnalytics: "globe"
        case .clickmap: "cursorarrow.click.2"
        case .people: "person.2"
        case .sql: "terminal"
        case .errorTracking: "exclamationmark.triangle"
        case .alerts: "bell"
        // The Sessions glyph with sparkles on it: these *are* sessions, read by
        // a model, and the family resemblance is the point.
        case .sessionSummaries: "sparkles.rectangle.stack"
        case .tracing: "point.3.connected.trianglepath.dotted"
        case .logs: "text.alignleft"
        case .support: "lifepreserver"
        case .inbox: "tray.full"
        case .signals: "antenna.radiowaves.left.and.right"
        case .health: "stethoscope"
        // `arrow.down.circle.badge.exclamationmark` does not exist — the badge
        // family only runs to `.pause` and `.xmark` — so this tab rendered an
        // empty tile. `bolt.trianglebadge.exclamationmark` is real, and it is
        // the Events glyph with a warning on it, which is what an ingestion
        // warning is. `MonitorRoots` names the same symbol for the same reason.
        case .ingestion: "bolt.trianglebadge.exclamationmark"
        case .experiments: "flask"
        case .surveys: "list.clipboard"
        case .earlyAccess: "sparkles"
        case .llm: "brain"
        case .warehouse: "cylinder.split.1x2"
        case .pipelines: "arrow.triangle.branch"
        case .automation: "gearshape.2"
        // `cursorarrow.rays` resolves, but repeatedly drove the iPad tab item's
        // image host into an unbounded relayout loop. The click variant says
        // what an action matches and remained stable across repeated launches.
        case .actions: "cursorarrow.click"
        case .annotations: "note.text"
        case .activity: "clock.arrow.circlepath"
        case .notebooks: "book"
        case .max: "bubble.left.and.bubble.right"
        case .renders: "film"
        case .templates: "rectangle.on.rectangle.angled"
        case .groups: "building.2"
        case .taxonomy: "list.bullet.indent"
        case .settings: "gearshape"
        case .search: "magnifyingglass"
        }
    }

    /// Whether the screen shows its open detail in a **sheet**, presented by
    /// `RootView` rather than by the screen itself.
    ///
    /// These four are the ones whose detail is a short read-only summary — a
    /// survey's questions, an experiment's variants — where a second column
    /// would be mostly empty and a push would promise a screen's worth of
    /// content that isn't there.
    ///
    /// The presentation is hoisted because a sheet **cannot** be driven from
    /// inside a secondary screen across the size-class boundary. See
    /// `RootView.presentedDetail` for the shared presentation rationale.
    var presentsDetailAsSheet: Bool {
        switch self {
        case .llm, .pipelines, .experiments, .surveys: true
        default: false
        }
    }

    /// Whether the regular-width root brings its own list-and-detail split.
    ///
    /// Dashboard owns navigation at regular width too, but its landing is a
    /// single hub rather than a split. Keeping that distinction here gives the
    /// Mac shell one semantic boundary for clearing an outer source-list safe
    /// area before a nested split can consume it again.
    var ownsRegularNestedSplit: Bool {
        switch self {
        case .events, .sessions, .insights, .people, .errorTracking, .flags:
            true
        default:
            false
        }
    }

    /// The one Mac source-list section that owns this destination.
    ///
    /// Derived from `sections`, never mirrored in a switch, so sidebar layout,
    /// Go routing, deep links, and restoration cannot disagree after a screen
    /// moves. Search and Settings deliberately return nil: neither belongs to
    /// a collapsible product section.
    var sidebarSectionID: String? {
        Self.sections.first(where: { $0.tabs.contains(self) })?.id
    }

    /// Whether the screen brings a navigation container of its own.
    ///
    /// The seven list-and-detail screens are `NavigationSplitView`s, which *are* a
    /// navigation container: wrapping one in a `NavigationStack` puts a second,
    /// empty navigation bar above it on iPhone and breaks the two-column layout
    /// on iPad. Everything else is stack-less and gets its stack from whatever
    /// is showing it — a `Tab` in `RootView`, or the index behind "More".
    /// **All seven build a plain list in compact width**, so asking about the
    /// width is required rather than incidental. Events and Flags also choose
    /// that full-width list at accessibility sizes: their split sidebars leave
    /// too little measure for the row and its state. Each renders
    /// `list.navigationDestination(item:)` below that topology boundary and
    /// keeps the split view otherwise — in list topology they own nothing and
    /// need a stack from whatever hosts them.
    ///
    /// Measured both ways on iPhone, and both failures are silent-looking:
    /// with this returning `true` unconditionally, a screen *promoted* into the
    /// bar got no stack from `container(for:)` and tapping a row left
    /// `navigationBars` empty; and a screen converted to the compact shape while
    /// this still claimed a container drew no navigation bar at all.
    func ownsNavigationContainer(compact: Bool, accessibilitySize: Bool = false) -> Bool {
        guard !compact else { return false }
        if accessibilitySize && (self == .events || self == .flags) { return false }
        return self == .dashboards || ownsRegularNestedSplit
    }
}

/// One labelled group of destinations.
struct AppTabSection: Identifiable {
    let title: String
    let tabs: [AppTab]

    var id: String { title }
}

extension AppTab {

    /// Every screen but Today and Search, grouped the way the tab bar groups
    /// them: four areas a person works in, then the tools behind them.
    ///
    /// One array for every consumer — the iPhone's areas and Search index, the
    /// iPad sidebar, the Mac sidebar and Go menu, Vision's sections — so a
    /// screen moved here moves everywhere at once. Each area's first screen is
    /// the one it opens on.
    static let sections: [AppTabSection] = [
        AppTabSection(
            title: AppArea.metrics.title,
            tabs: [.dashboards, .insights, .webAnalytics, .llm, .sql, .templates]
        ),
        AppTabSection(
            title: AppArea.users.title,
            tabs: [
                .sessions, .people, .events, .groups,
                .clickmap, .sessionSummaries, .surveys, .support,
            ]
        ),
        AppTabSection(
            title: AppArea.issues.title,
            tabs: [.errorTracking, .alerts, .health, .ingestion, .logs, .tracing, .signals, .inbox]
        ),
        AppTabSection(
            title: AppArea.releases.title,
            tabs: [.flags, .experiments, .earlyAccess, .annotations, .activity]
        ),
        AppTabSection(
            title: AppArea.dataAndToolsTitle,
            tabs: [
                .warehouse, .pipelines, .automation, .actions,
                .taxonomy, .notebooks, .max, .renders,
            ]
        ),
    ]

    /// Sits below the sections rather than inside one, in the sidebar and in the
    /// index alike: settings are about the app, not about a part of PostHog.
    static let utility: [AppTab] = [.settings]

    /// Every product screen: Today and everything in a section. Excludes
    /// Search and Settings by construction.
    static let productScreens: [AppTab] = [.today] + sections.flatMap(\.tabs)

    /// The sections with `loose` removed, for shells that list some screens
    /// outside them.
    static func groupedScreens(excluding loose: [AppTab]) -> [AppTabSection] {
        sections.compactMap { section in
            let tabs = section.tabs.filter { !loose.contains($0) }
            return tabs.isEmpty ? nil : AppTabSection(title: section.title, tabs: tabs)
        }
    }

    /// Every screen reached from inside an area or from Search, rather than
    /// being a tab of its own.
    static var secondary: [AppTab] {
        sections.flatMap(\.tabs) + utility
    }
}
