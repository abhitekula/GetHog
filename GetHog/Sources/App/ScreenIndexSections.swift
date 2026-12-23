import GetHogUI
import SwiftUI

/// The app's own screens, as sections inside the search list.
///
/// This is what replaced the "More" list SwiftUI generates for tabs past the
/// fourth, which cost the app twice over.
///
/// It was a navigation stack in its own right, so each of the 24 destinations
/// behind it — every one of which carried a stack of its own — rendered **two**
/// navigation bars: one holding nothing but a back chevron, a second holding the
/// project switcher and the screen's actions, and only then the title. Measured
/// on device on Errors and on Web. That is the same row of chrome the project
/// name was moved out of the toolbar to reclaim (see `ScreenChrome`), spent
/// again on 24 of 28 screens.
///
/// And it was the one surface here that had never had a design pass: system
/// chrome on system grey, no `DataRow`, no project subtitle, and no way to
/// search 24 entries — which is the real cost, because scanning is what a list
/// this long charges you for.
///
/// It began as a screen of its own, `MoreIndexView`, with a search field over
/// those 24 names. It is sections now because the phone's tab bar holds five
/// items and search could not have a sixth: the index and the project search
/// share the fifth slot, and therefore share one field. Two fields that both
/// answer "find me the thing I want" is the redundancy that made the merge worth
/// doing rather than merely necessary.
///
/// Compact width only. The iPad sidebar lists every one of these screens itself,
/// so offering them again — and pushing them into the search tab's own stack,
/// where the sidebar would not follow — would be both duplication and a wrong
/// destination.
struct ScreenIndexSections: View {
    let query: String
    let rotorNamespace: Namespace.ID
    var pins: SearchPins? = nil

    @Environment(NavPreferences.self) private var nav
    @Environment(AppModel.self) private var model
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.openIndexedScreen) private var openScreen
    @Environment(\.usesAreaTabs) private var usesAreaTabs

    var body: some View {
        ForEach(visibleSections) { section in
            Section {
                ForEach(section.tabs, id: \.self) { row($0) }
            } header: {
                SectionLabel(
                    text: section.title,
                    systemImage: nil,
                    brandEmblem: BrandEmblem(sectionTitle: section.title)
                )
            }
        }

        if !visibleUtility.isEmpty {
            Section {
                ForEach(visibleUtility, id: \.self) { row($0) }
            } header: {
                SectionLabel(text: "App", systemImage: "macwindow")
            }
        }

        // Screens this key cannot open, folded into one row that says why,
        // rather than a dozen rows that each open onto a lock.
        if !unavailable.isEmpty {
            Section {
                NavigationLink {
                    UnavailableScreensView(tabs: unavailable)
                } label: {
                    DataRow(
                        glyph: "lock",
                        tint: Theme.neutralMark,
                        title: "Not available here",
                        subtitle: unavailableSummary,
                        accessory: .none
                    )
                }
                .listRowBackground(
                    Theme.cardBackground
                        .clipShape(.rect(cornerRadius: Theme.Radius.medium, style: .continuous))
                        .padding(.vertical, PlatformPresentationMetrics.listCardVerticalInset)
                )
                .listRowSeparator(.hidden)
            }
        }
    }

    private var unavailable: [AppTab] {
        Self.matching(Self.indexedScreens, query: query).filter { !model.canOpen($0) }
    }

    private var unavailableSummary: String {
        let names = unavailable.prefix(3).map(\.title).joined(separator: ", ")
        let more = unavailable.count > 3 ? " and \(unavailable.count - 3) more" : ""
        return "\(names)\(more) · your API key lacks a permission"
    }

    @ViewBuilder
    private func row(_ tab: AppTab) -> some View {
        // A screen whose area is a tab opens there, not a second copy inside
        // Search; so does every screen in regular width, where the sidebar
        // holds it.
        if let openScreen, nav.isInBar(tab) || !usesAreaTabs {
            Button {
                openScreen(tab)
            } label: {
                DataRow(glyph: tab.systemImage, title: tab.title, accessory: .chevron)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .modifier(PinMenu(tab: tab, pins: pins))
            .modifier(IndexRowChrome(tab: tab, rotorNamespace: rotorNamespace))
        } else {
            NavigationLink(value: tab) {
                // No accessory: a `NavigationLink` in a `List` draws its own
                // disclosure indicator, and `DataRow`'s would sit beside it.
                DataRow(glyph: tab.systemImage, title: tab.title, accessory: .none)
            }
            .modifier(PinMenu(tab: tab, pins: pins))
            .modifier(IndexRowChrome(tab: tab, rotorNamespace: rotorNamespace))
        }
    }

    // MARK: - Filtering

    /// The areas in the bar, then the other fourth set, then Data and tools.
    static func orderedSections(fourth: AppArea) -> [AppTabSection] {
        let order = [AppArea.metrics.title, AppArea.users.title, fourth.title,
                     (fourth == .issues ? AppArea.releases : AppArea.issues).title,
                     AppArea.dataAndToolsTitle]
        return order.compactMap { title in AppTab.sections.first { $0.title == title } }
    }

    private var visibleSections: [AppTabSection] {
        Self.orderedSections(fourth: nav.fourth).compactMap { section in
            let tabs = Self.matching(section.tabs, query: query).filter(model.canOpen)
            return tabs.isEmpty ? nil : AppTabSection(title: section.title, tabs: tabs)
        }
    }

    private var visibleUtility: [AppTab] { Self.matching(AppTab.utility, query: query).filter(model.canOpen) }

    static var indexedScreens: [AppTab] { AppTab.sections.flatMap(\.tabs) + AppTab.utility }

    static func hasMatches(query: String) -> Bool {
        !matching(indexedScreens, query: query).isEmpty
    }

    static func matching(_ tabs: [AppTab], query: String) -> [AppTab] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return tabs }
        return tabs.filter { $0.matchesSearch(needle) }
    }
}

/// Pinning a screen is a leading swipe rather than a long-press: a context
/// menu on each of the index's forty rows kept the main thread at 100% (measured
/// in the simulator, demo data too), while a swipe action costs nothing until used.
private struct PinMenu: ViewModifier {
    let tab: AppTab
    let pins: SearchPins?

    func body(content: Content) -> some View {
        if let pins {
            // Reads nothing from `pins` while drawing; see `SearchPins.pin(_:)`.
            content.swipeActions(edge: .leading) {
                Button {
                    pins.pin(.screen(tab))
                } label: {
                    Label("Pin", systemImage: "pin")
                }
                .tint(Theme.accent)
            }
        } else {
            content
        }
    }
}

private struct IndexRowChrome: ViewModifier {
    let tab: AppTab
    let rotorNamespace: Namespace.ID

    func body(content: Content) -> some View {
        content
            .accessibilityRotorEntry(id: tab, in: rotorNamespace)
            .id(tab)
            .listRowBackground(
                Theme.cardBackground
                    .clipShape(.rect(cornerRadius: Theme.Radius.medium, style: .continuous))
                    .padding(.vertical, PlatformPresentationMetrics.listCardVerticalInset)
            )
            .listRowSeparator(.hidden)
    }
}
