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
}

extension View {
    /// The native title menu listing the area's screens, when this screen is
    /// an area's root. Apply it where the screen's navigation title is.
    func areaTitleMenu() -> some View { modifier(AreaTitleMenuModifier()) }
}

private struct AreaTitleMenuModifier: ViewModifier {
    @Environment(\.areaScreenMenu) private var menu
    @Environment(\.showAreaScreen) private var show

    func body(content: Content) -> some View {
        #if os(iOS)
        if let menu, menu.area.hasScreenMenu {
            content
            // Inline from the start. A large title (and inline-large too)
            // hides the menu and its chevron until the list scrolls, which
            // left the area's other screens undiscoverable.
            .toolbarTitleDisplayMode(.inline)
            .toolbarTitleMenu {
                ForEach(menu.area.screens, id: \.self) { tab in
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
