import Foundation
import SwiftUI

/// The tab bar's two kinds of memory: which set holds the fourth tab, and
/// which screen each area last showed.
///
/// One instance per process, injected at the app root, so every shell reads
/// the same choice.
@MainActor
@Observable
final class NavPreferences {

    private static let fourthKey = "tabs.fourth"
    private static let fourthChosenKey = "tabs.fourthChosen"
    private static let screenKeyPrefix = "tabs.screen."
    /// The four-slot bar this replaced. Read once, to carry a person's choice
    /// over, then removed.
    private static let legacyBarKey = "tabBarTabs"

    @ObservationIgnored private let defaults: UserDefaults

    /// Issues or Releases.
    private(set) var fourth: AppArea
    /// False until the fourth tab has been chosen for this sign-in, by the
    /// project's contents or by the person.
    private(set) var fourthIsSettled: Bool
    private var screens: [AppArea: AppTab] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: Self.fourthKey).flatMap(AppArea.init(rawValue:))
        fourth = stored.flatMap { AppArea.fourthChoices.contains($0) ? $0 : nil } ?? .issues
        fourthIsSettled = stored != nil
        for area in AppArea.allCases {
            if let raw = defaults.string(forKey: Self.screenKeyPrefix + area.rawValue),
               let tab = AppTab(rawValue: raw), area.screens.contains(tab) {
                screens[area] = tab
            }
        }
        migrateLegacyBar()
        #if DEBUG
        if let raw = DebugLaunch.fourthTab, let area = AppArea(rawValue: raw),
           AppArea.fourthChoices.contains(area) {
            fourth = area
            fourthIsSettled = true
        }
        #endif
    }

    /// The five tabs, in order.
    var barAreas: [AppArea] { [.today, .metrics, .users, fourth, .search] }

    /// The fourth-tab set that is not in the bar.
    var otherFourth: AppArea { fourth == .issues ? .releases : .issues }

    /// Whether a screen is reached from a tab of its own area.
    func isInBar(_ tab: AppTab) -> Bool {
        guard let area = AppArea.home(of: tab) else { return false }
        return barAreas.contains(area)
    }

    func screen(in area: AppArea) -> AppTab {
        screens[area] ?? area.firstScreen
    }

    func show(_ tab: AppTab, in area: AppArea) {
        guard area.screens.contains(tab), screens[area] != tab else { return }
        screens[area] = tab
        defaults.set(tab.rawValue, forKey: Self.screenKeyPrefix + area.rawValue)
    }

    /// The person's own choice. Final until sign-out.
    func choose(fourth area: AppArea) {
        guard AppArea.fourthChoices.contains(area) else { return }
        fourth = area
        fourthIsSettled = true
        defaults.set(area.rawValue, forKey: Self.fourthKey)
        defaults.set(true, forKey: Self.fourthChosenKey)
    }

    /// The one automatic choice, made at sign-in: Releases for a project that
    /// ships behind flags or experiments, Issues otherwise. Does nothing once
    /// the tab is settled.
    func settleFourth(projectHasReleases: Bool) {
        guard !fourthIsSettled else { return }
        fourth = projectHasReleases ? .releases : .issues
        fourthIsSettled = true
        defaults.set(fourth.rawValue, forKey: Self.fourthKey)
    }

    /// Sign-out: the next sign-in chooses again, and every area opens on its
    /// first screen.
    func reset() {
        defaults.removeObject(forKey: Self.fourthKey)
        defaults.removeObject(forKey: Self.fourthChosenKey)
        for area in AppArea.allCases {
            defaults.removeObject(forKey: Self.screenKeyPrefix + area.rawValue)
        }
        fourth = .issues
        fourthIsSettled = false
        screens = [:]
    }

    /// Carries the four-slot bar over: a set the person put in it decides the
    /// fourth tab, and the first screen they kept from each area is where that
    /// area opens.
    private func migrateLegacyBar() {
        guard let legacy = defaults.stringArray(forKey: Self.legacyBarKey) else { return }
        defaults.removeObject(forKey: Self.legacyBarKey)
        let tabs = legacy.compactMap(AppTab.init(rawValue:))
        let homes = tabs.compactMap(AppArea.home(of:))
        if !fourthIsSettled {
            let releases = homes.contains(.releases), issues = homes.contains(.issues)
            if releases != issues {
                fourth = releases ? .releases : .issues
                fourthIsSettled = true
                defaults.set(fourth.rawValue, forKey: Self.fourthKey)
            }
        }
        for tab in tabs {
            guard let area = AppArea.home(of: tab), screens[area] == nil,
                  tab != area.firstScreen else { continue }
            show(tab, in: area)
        }
    }
}
