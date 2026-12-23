import Foundation
import SwiftUI

/// What a person pinned to the top of Search: screens, dashboards, insights
/// and flags. On this device only, per project, and forgotten at sign-out.
struct SearchPin: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case screen, dashboard, insight, flag }

    let kind: Kind
    /// The screen's raw value, or the object's id (an insight's short id).
    let key: String
    let name: String

    var id: String { "\(kind.rawValue):\(key)" }

    static func screen(_ tab: AppTab) -> SearchPin {
        SearchPin(kind: .screen, key: tab.rawValue, name: tab.title)
    }

    /// The pin for an object row, or nil for a kind that cannot be pinned.
    init?(push: ProjectSearchPush) {
        switch push {
        case .dashboard(let id, let name): self.init(kind: .dashboard, key: String(id), name: name)
        case .insight(let shortID, let name): self.init(kind: .insight, key: shortID, name: name)
        case .featureFlag(let id, let name): self.init(kind: .flag, key: String(id), name: name)
        case .cohort, .sessionRecordingPlaylist: return nil
        }
    }

    init(kind: Kind, key: String, name: String) {
        self.kind = kind
        self.key = key
        self.name = name
    }

    var screen: AppTab? { kind == .screen ? AppTab(rawValue: key) : nil }

    var push: ProjectSearchPush? {
        switch kind {
        case .screen: nil
        case .dashboard: Int(key).map { .dashboard(id: $0, name: name) }
        case .insight: .insight(shortID: key, name: name)
        case .flag: Int(key).map { .featureFlag(id: $0, name: name) }
        }
    }

    var systemImage: String {
        switch kind {
        case .screen: screen?.systemImage ?? "square.grid.2x2"
        case .dashboard: "square.grid.2x2"
        case .insight: "chart.xyaxis.line"
        case .flag: "flag"
        }
    }
}

@MainActor
@Observable
final class SearchPins {
    /// Also spelled out in `AppModel`'s sign-out wipe.
    static let prefix = "search.pins."

    @ObservationIgnored private let defaults: UserDefaults
    private(set) var projectID: Int?
    private(set) var pins: [SearchPin] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load(projectID: Int?) {
        self.projectID = projectID
        guard let projectID,
              let data = defaults.data(forKey: Self.prefix + String(projectID)),
              let stored = try? JSONDecoder().decode([SearchPin].self, from: data)
        else {
            pins = []
            return
        }
        pins = stored
    }

    func isPinned(_ pin: SearchPin) -> Bool { pins.contains { $0.id == pin.id } }

    func toggle(_ pin: SearchPin) {
        if let index = pins.firstIndex(where: { $0.id == pin.id }) {
            pins.remove(at: index)
        } else {
            pins.append(pin)
        }
        save()
    }

    /// Pins once; pinning what is already pinned changes nothing. Rows that
    /// offer only "Pin" use this, so they need not read the pins to draw.
    func pin(_ pin: SearchPin) {
        guard !isPinned(pin) else { return }
        pins.append(pin)
        save()
    }

    private func save() {
        guard let projectID else { return }
        let key = Self.prefix + String(projectID)
        if pins.isEmpty {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(pins) {
            defaults.set(data, forKey: key)
        }
    }
}

extension View {
    /// The long-press item on a pinned row, which unpins it.
    ///
    /// Neither menu reads the pins to draw. With every row of the list reading
    /// them, Search kept the main thread at 100% in the simulator, demo data
    /// too; a pinned row is pinned by definition and any other row offers "Pin".
    func searchUnpinMenu(_ pin: SearchPin, in pins: SearchPins) -> some View {
        contextMenu {
            Button { pins.toggle(pin) } label: {
                Label("Unpin from Search", systemImage: "pin.slash")
            }
        }
    }
}
