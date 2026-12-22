import GetHogKit
import GetHogUI
import SwiftUI

/// Picks up to four saved insights for Today, in the order they show.
struct TodayNumbersPicker: View {
    let projectID: Int
    let initial: [Int]
    let onDone: ([Int]) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [Insight] = []
    @State private var results: [Insight] = []
    @State private var search = ""
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            List {
                if !chosen.isEmpty {
                    Section {
                        ForEach(chosen) { insight in
                            Label(insight.title, systemImage: "line.3.horizontal")
                                .labelStyle(.titleOnly)
                        }
                        .onMove { chosen.move(fromOffsets: $0, toOffset: $1) }
                        .onDelete { chosen.remove(atOffsets: $0) }
                    } header: {
                        Text("On Today · \(chosen.count) of \(TodayPreferences.maxNumbers)")
                    } footer: {
                        Text("Drag to reorder. Each shows its latest value and the change from the period before.")
                    }
                }
                Section(search.isEmpty ? "Saved insights" : "Results") {
                    if isLoading && results.isEmpty {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    ForEach(results) { insight in
                        row(insight)
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search insights")
            .navigationBarTitleDisplayMode(.inline)
            #else
            .searchable(text: $search, prompt: "Search insights")
            #endif
            .navigationTitle("Your numbers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onDone(chosen.map(\.id))
                        dismiss()
                    }
                }
            }
            .task(id: search) {
                if !search.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                await load()
            }
        }
    }

    private func row(_ insight: Insight) -> some View {
        let isChosen = chosen.contains { $0.id == insight.id }
        let isFull = chosen.count >= TodayPreferences.maxNumbers
        return Button {
            if isChosen {
                chosen.removeAll { $0.id == insight.id }
            } else if !isFull {
                chosen.append(insight)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(insight.title).foregroundStyle(.primary).lineLimit(2)
                    if let kind = insight.kindTitle {
                        Text(kind).font(.caption).foregroundStyle(Theme.Ink.secondary)
                    }
                }
                Spacer()
                Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isChosen ? Theme.accent : Theme.Ink.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .disabled(!isChosen && isFull)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func load() async {
        guard let client = model.client else { return }
        isLoading = true
        defer { isLoading = false }
        let page: Page<Insight>? = try? await client.send(
            PostHogAPI.insights(projectID: projectID, limit: 100, search: search.isEmpty ? nil : search)
        )
        guard !Task.isCancelled else { return }
        results = (page?.results ?? []).filter { !$0.deleted }
        if chosen.isEmpty, !initial.isEmpty {
            let byID = Dictionary(results.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            chosen = initial.compactMap { byID[$0] }
        }
    }
}

private extension Insight {
    var kindTitle: String? {
        let kind = sourceKind
        guard kind != "Unknown" else { return nil }
        return kind.replacingOccurrences(of: "Query", with: "")
    }
}
