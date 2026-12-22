import Foundation
import GetHogKit

/// A recent capability verdict, kept on this device for one sign-in and
/// project so launch need not probe again.
///
/// Only a verdict PostHog actually gave is kept: a report with any probe
/// that failed to get an answer is never remembered, so a dropped connection
/// can't stand in for a key's scopes for hours.
enum CapabilityMemory {
    static let prefix = "capabilities."
    static let lifetime: TimeInterval = 6 * 3_600

    private static func key(_ scope: FlagWriteScope) -> String {
        "\(prefix)\(scope.authSessionID.uuidString).\(scope.projectID)"
    }

    static func remember(_ report: CapabilityReport, scope: FlagWriteScope, now: Date = Date(), defaults: UserDefaults = .standard) {
        var encoded: [String: String] = [:]
        for capability in Capability.allCases {
            switch report.status(capability) {
            case .available: encoded[capability.rawValue] = "available"
            case .locked(let scope): encoded[capability.rawValue] = "locked:\(scope ?? "")"
            case .failed:
                defaults.removeObject(forKey: key(scope))
                return
            }
        }
        defaults.set(["at": now.timeIntervalSince1970, "results": encoded], forKey: key(scope))
    }

    static func recall(scope: FlagWriteScope, now: Date = Date(), defaults: UserDefaults = .standard) -> CapabilityReport? {
        guard let stored = defaults.dictionary(forKey: key(scope)),
              let at = stored["at"] as? Double,
              now.timeIntervalSince1970 - at < lifetime,
              let encoded = stored["results"] as? [String: String]
        else { return nil }
        var results: [Capability: CapabilityStatus] = [:]
        for capability in Capability.allCases {
            guard let value = encoded[capability.rawValue] else { return nil }
            if value == "available" {
                results[capability] = .available
            } else if value.hasPrefix("locked:") {
                let name = String(value.dropFirst("locked:".count))
                results[capability] = .locked(scope: name.isEmpty ? nil : name)
            } else {
                return nil
            }
        }
        return CapabilityReport(results: results)
    }

    static func clearAll(defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
