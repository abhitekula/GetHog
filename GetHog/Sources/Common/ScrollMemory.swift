import GetHogKit
import SwiftUI

/// Where a long list was scrolled, kept across the narrow and wide layouts.
///
/// The phone-width tab and the wide split build each screen as a separate view,
/// so a list's own scroll state dies when the width changes: opening an iPhone
/// Duo, rotating a large iPhone, or resizing an iPad window put the list back at
/// the top. Each list registers its rows in order, each row reports when it is
/// on screen, and the list scrolls back to its top visible row when it appears
/// again. Kept for this process only; a relaunch starts at the top.
@MainActor
final class ScrollMemory {
    static let shared = ScrollMemory()

    private var order: [String: [AnyHashable]] = [:]
    private var visible: [String: Set<AnyHashable>] = [:]
    private var top: [String: AnyHashable] = [:]
    /// While a list is scrolling itself back, the rows it passes are not the
    /// person's position and must not overwrite it.
    private var restoringUntil: [String: Date] = [:]

    func register(_ key: String, order ids: [AnyHashable]) {
        order[key] = ids
    }

    func row(_ id: AnyHashable, in key: String, isVisible: Bool) {
        if let until = restoringUntil[key], until > Date() { return }
        if isVisible { visible[key, default: []].insert(id) } else { visible[key]?.remove(id) }
        guard let shown = visible[key], let ids = order[key],
              let first = ids.first(where: shown.contains) else { return }
        if top[key] != first { RequestTrace.record("ui scroll-top \(key) \(ids.firstIndex(of: first) ?? -1)") }
        top[key] = first
    }

    /// The row to scroll back to, or nil when the list was at its top.
    func restorePoint(_ key: String) -> AnyHashable? {
        guard let saved = top[key], order[key]?.first != saved,
              order[key]?.contains(saved) == true else { return nil }
        restoringUntil[key] = Date().addingTimeInterval(0.8)
        return saved
    }

    /// Visible rows are forgotten when the list leaves the screen; the top row
    /// is what is kept.
    func listDisappeared(_ key: String) {
        visible[key] = nil
    }
}

extension View {
    /// Keeps this list's scroll position across a change of layout width.
    /// `ids` are the rows in order; each row also needs `scrollMemoryRow`.
    func scrollMemory<ID: Hashable>(_ key: String, ids: [ID]) -> some View {
        modifier(ScrollMemoryList<ID>(key: key, ids: ids))
    }

    /// Reports that this row is on screen, for its list's `scrollMemory`.
    func scrollMemoryRow<ID: Hashable>(_ id: ID, in key: String) -> some View {
        onScrollVisibilityChange(threshold: 0.5) { isVisible in
            ScrollMemory.shared.row(AnyHashable(id), in: key, isVisible: isVisible)
        }
    }
}

private struct ScrollMemoryList<ID: Hashable>: ViewModifier {
    let key: String
    let ids: [ID]
    private var anyIDs: [AnyHashable] { ids.map(AnyHashable.init) }

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content
                .onAppear {
                    ScrollMemory.shared.register(key, order: anyIDs)
                    restore(proxy)
                }
                .onChange(of: ids) { old, new in
                    ScrollMemory.shared.register(key, order: new.map(AnyHashable.init))
                    // A fresh copy of the screen often appears before its rows
                    // do; restore once they arrive.
                    if old.isEmpty { restore(proxy) }
                }
                .onDisappear { ScrollMemory.shared.listDisappeared(key) }
        }
    }

    private func restore(_ proxy: ScrollViewProxy) {
        guard !ids.isEmpty, let saved = ScrollMemory.shared.restorePoint(key),
              let point = saved.base as? ID else { return }
        RequestTrace.record("ui scroll-restore \(key)")
        // After the rows have been laid out; a scroll asked for in the same
        // pass as the list's first layout is dropped.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            proxy.scrollTo(point, anchor: .top)
        }
    }
}
