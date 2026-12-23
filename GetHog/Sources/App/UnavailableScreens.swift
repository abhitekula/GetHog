import GetHogKit
import GetHogUI
import SwiftUI

extension AppTab {
    /// The permission the screen locks on, matching the `LockedCapabilityView`
    /// each root shows. Nil for screens that never lock as a whole.
    var requiredCapability: Capability? {
        switch self {
        case .dashboards, .insights, .experiments, .annotations, .pipelines, .max,
             .people, .surveys, .automation, .warehouse, .notebooks:
            .dashboards
        case .webAnalytics, .llm, .sql, .events, .groups, .clickmap, .errorTracking,
             .logs, .tracing, .actions, .taxonomy:
            .events
        case .sessions, .sessionSummaries:
            .sessions
        case .flags, .earlyAccess:
            .flags
        default:
            nil
        }
    }
}

extension AppModel {
    /// Whether a screen can show anything with this key. A screen whose
    /// permission has not been checked yet counts as available.
    func canOpen(_ tab: AppTab) -> Bool {
        tab.requiredCapability.map(isAvailable) ?? true
    }
}

/// Every screen this key cannot open, grouped by the permission it lacks.
struct UnavailableScreensView: View {
    let tabs: [AppTab]

    @Environment(AppModel.self) private var model

    private var groups: [(Capability, [AppTab])] {
        Capability.allCases.compactMap { capability in
            let members = tabs.filter { $0.requiredCapability == capability }
            return members.isEmpty ? nil : (capability, members)
        }
    }

    var body: some View {
        List {
            ForEach(groups, id: \.0) { capability, members in
                Section {
                    ForEach(members, id: \.self) { tab in
                        DataRow(glyph: tab.systemImage, tint: Theme.neutralMark, title: tab.title, accessory: .none)
                    }
                } header: {
                    SectionLabel(text: capability.title, systemImage: "lock")
                } footer: {
                    Text(reason(for: capability))
                }
            }
        }
        .navigationTitle("Not available here")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func reason(for capability: Capability) -> String {
        if let scope = model.lockedScope(for: capability) {
            return "Your API key doesn't have \(scope). Add it to the key in PostHog's settings, then pull to refresh on any screen."
        }
        if let failure = model.probeFailure(for: capability) {
            return "GetHog couldn't check this permission: \(failure)"
        }
        return "Your API key can't read this yet."
    }
}
