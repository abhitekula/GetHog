import Foundation
import GetHogKit
import SwiftUI

/// The view choices a person made on a screen (a status filter, a sort order,
/// a time window, which half of a segmented picker) kept per project, so the
/// screen opens the way they left it after a relaunch.
///
/// One store for every screen, rather than a preferences type per screen: the
/// rules are the same everywhere and are easiest to keep in one place.
///
/// - Per project and per screen. The key is
///   `view.choices.v1.<screen>.<choice>.<project scope>`, so one project's
///   "errors only" never narrows another's list.
/// - Only a choice that differs from its default is written. Choosing the
///   default again removes the key, so a screen nobody changed stores nothing.
/// - A value that can no longer be read (a renamed case, a removed option)
///   reads as the default and is removed, quietly.
/// - Cleared on sign-out with the rest of the account's data.
/// - Read synchronously, so a screen's first request already uses it: no
///   request for the default goes out first and then gets replaced.
///
/// Typed search text never goes through here. A search is a one-off question;
/// finding last week's question still typed into the field reads as the app
/// having made it up.
@MainActor
@Observable
final class SavedViewChoices {
    static let shared = SavedViewChoices()

    static let keyPrefix = "view.choices.v1."

    @ObservationIgnored private let defaults: UserDefaults
    /// What has been read or written this launch, so a body that reads a choice
    /// on every update does not decode it from defaults every time. Observed,
    /// so a write redraws the screens that read it.
    private var cache: [String: Data] = [:]
    @ObservationIgnored private var missing: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    static func key(screen: String, choice: String, scope: ProjectPreferenceScope) -> String {
        "\(keyPrefix)\(screen).\(choice).\(scope.storageKeyComponent)"
    }

    func value<Value: Codable>(
        _ type: Value.Type,
        screen: String,
        choice: String,
        scope: ProjectPreferenceScope
    ) -> Value? {
        let key = Self.key(screen: screen, choice: choice, scope: scope)
        let data: Data
        if let cached = cache[key] {
            data = cached
        } else if missing.contains(key) {
            return nil
        } else if let stored = defaults.data(forKey: key) {
            data = stored
        } else {
            missing.insert(key)
            return nil
        }
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else {
            // Saved by a build that had an option this one does not. The
            // default is shown and the stale value is dropped, so it cannot
            // come back if the option does.
            defaults.removeObject(forKey: key)
            missing.insert(key)
            return nil
        }
        return value
    }

    func set<Value: Codable & Equatable>(
        _ value: Value,
        default defaultValue: Value,
        screen: String,
        choice: String,
        scope: ProjectPreferenceScope
    ) {
        let key = Self.key(screen: screen, choice: choice, scope: scope)
        if value == defaultValue {
            guard cache[key] != nil || !missing.contains(key) else { return }
            cache[key] = nil
            missing.insert(key)
            defaults.removeObject(forKey: key)
            return
        }
        guard let data = try? JSONEncoder().encode(value), cache[key] != data else { return }
        cache[key] = data
        missing.remove(key)
        defaults.set(data, forKey: key)
    }

    /// Everything saved for every project. Choices name an account's data
    /// (a service, a category), so none outlive the sign-in that made them.
    func clearAll() {
        cache = [:]
        missing = []
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(Self.keyPrefix) || key.hasPrefix(SessionsPreferences.keyPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

/// One saved view choice, for a screen that keeps the choice in the view.
///
/// Reads like `@State`, and differs from it in where the value lives: in
/// `SavedViewChoices` under the current project, so it is the same after a
/// relaunch and different in another project.
///
/// ```swift
/// @SavedViewChoice(screen: "errors", choice: "order") private var order = ErrorIssueOrder.users
/// ```
///
/// With no project selected it holds the default.
@MainActor
@propertyWrapper
struct SavedViewChoice<Value: Codable & Equatable & Sendable>: DynamicProperty {
    @Environment(AppModel.self) private var model
    private let screen: String
    private let choice: String
    private let defaultValue: Value
    /// Without a project there is nowhere to save; the value lives only here.
    @State private var unscoped: Value

    init(wrappedValue: Value, screen: String, choice: String) {
        self.screen = screen
        self.choice = choice
        self.defaultValue = wrappedValue
        _unscoped = State(initialValue: wrappedValue)
    }

    private var scope: ProjectPreferenceScope? {
        guard let projectID = model.projectID, let client = model.client else { return nil }
        return ProjectPreferenceScope(projectID: projectID, region: client.region)
    }

    var wrappedValue: Value {
        get {
            guard let scope else { return unscoped }
            return SavedViewChoices.shared.value(
                Value.self, screen: screen, choice: choice, scope: scope
            ) ?? defaultValue
        }
        nonmutating set {
            guard let scope else {
                unscoped = newValue
                return
            }
            SavedViewChoices.shared.set(
                newValue, default: defaultValue, screen: screen, choice: choice, scope: scope
            )
        }
    }

    var projectedValue: Binding<Value> {
        Binding(get: { wrappedValue }, set: { wrappedValue = $0 })
    }
}

extension SavedViewChoices {
    /// For a store that owns its choices rather than a view: the saved value
    /// for `scope`, or `fallback`.
    func value<Value: Codable>(
        screen: String,
        choice: String,
        scope: ProjectPreferenceScope,
        default fallback: Value
    ) -> Value {
        value(Value.self, screen: screen, choice: choice, scope: scope) ?? fallback
    }
}

/// The same saved choices, for a screen whose choices live on its store.
///
/// The store calls `activate` when its project changes, before its first
/// request, and reads its choices back; each choice's `didSet` calls `write`.
/// Until a project is active, writes go nowhere.
@MainActor
struct SavedChoiceScope {
    let screen: String
    private(set) var scope: ProjectPreferenceScope?

    init(screen: String) {
        self.screen = screen
    }

    /// Returns whether the project changed, so the caller restores its
    /// choices only when there is a different project's to restore.
    mutating func activate(_ authority: ResourceRequestAuthority?) -> Bool {
        let next = authority.map {
            ProjectPreferenceScope(projectID: $0.projectID, region: $0.region)
        }
        guard next != scope else { return false }
        scope = next
        return next != nil
    }

    func read<Value: Codable>(_ choice: String, default fallback: Value) -> Value {
        guard let scope else { return fallback }
        return SavedViewChoices.shared.value(
            screen: screen, choice: choice, scope: scope, default: fallback
        )
    }

    func write<Value: Codable & Equatable>(_ value: Value, _ choice: String, default fallback: Value) {
        guard let scope else { return }
        SavedViewChoices.shared.set(
            value, default: fallback, screen: screen, choice: choice, scope: scope
        )
    }
}
