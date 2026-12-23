import GetHogKit
import GetHogUI
import SwiftUI

/// What PostHog will do to this flag later, and a way to plan the next one.
///
/// Only turning the flag on or off can be scheduled from here: it is the one
/// operation PostHog lets repeat, and the one whose effect a sentence can state
/// exactly. Schedules made in PostHog that rewrite release conditions or
/// variants are listed, but are made and changed there.
struct FlagScheduleSection: View {
    let flag: FeatureFlag
    let projectID: Int
    /// The flag's state as this screen shows it, so the sheet offers the
    /// opposite by default.
    let isActive: Bool

    @Environment(AppModel.self) private var model
    @State private var changes: [ScheduledFlagChange] = []
    @State private var state: ResourceAccessState = .loading
    @State private var isScheduling = false
    @State private var cancelling: ScheduledFlagChange?
    @State private var message: WriteOutcomeMessage?

    private var isCurrentProject: Bool { model.projectID == projectID }

    var body: some View {
        Section {
            if state.isBlocked {
                Label(state.headline(scheduleCopy), systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(Theme.Ink.secondary)
            } else {
                ForEach(pending) { change in
                    ScheduleRow(change: change)
                        #if !os(tvOS)
                        .swipeActions {
                            Button("Cancel", role: .destructive) { cancelling = change }
                        }
                        .contextMenu {
                            Button("Cancel schedule", systemImage: "xmark.circle", role: .destructive) { cancelling = change }
                        }
                        #endif
                }
                ForEach(past.prefix(3)) { ScheduleRow(change: $0) }
                if changes.isEmpty, state != .loading {
                    Text("Nothing scheduled.")
                        .font(.footnote)
                        .foregroundStyle(Theme.Ink.secondary)
                }
                #if !os(tvOS)
                Button {
                    isScheduling = true
                } label: {
                    Label("Schedule turning \(isActive ? "off" : "on")…", systemImage: "calendar.badge.clock")
                }
                .disabled(!isCurrentProject)
                #endif
            }
            if let message {
                WriteOutcomeMessageView(message: message) { self.message = nil }
            }
        } header: {
            // List applies a Section's modifiers to every row in it, so the
            // one load, the sheet and the dialog hang off the header: one view.
            SectionLabel(text: "Scheduled", systemImage: "calendar.badge.clock")
                .task(id: flag.id) { await load() }
            #if !os(tvOS)
            .sheet(isPresented: $isScheduling) {
                FlagScheduleSheet(flag: flag, projectID: projectID, turnOn: !isActive) { await load() }
            }
            .confirmationDialog(
                "Cancel this schedule?",
                isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }),
                titleVisibility: .visible,
                presenting: cancelling
            ) { change in
                Button("Cancel schedule", role: .destructive) { Task { await cancel(change) } }
                Button("Keep it", role: .cancel) {}
            } message: { change in
                Text("\(flag.key) will not \(change.operation.title.lowercased())\(change.scheduledAt.map { " on \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "").")
            }
            #endif
        }
    }

    private var pending: [ScheduledFlagChange] {
        changes.filter { $0.isPending() }
            .sorted { ($0.scheduledAt ?? .distantFuture) < ($1.scheduledAt ?? .distantFuture) }
    }

    private var past: [ScheduledFlagChange] {
        changes.filter { !$0.isPending() }
            .sorted { ($0.executedAt ?? $0.scheduledAt ?? .distantPast) > ($1.executedAt ?? $1.scheduledAt ?? .distantPast) }
    }

    private func load() async {
        guard let client = model.client else { return }
        do {
            let page: Page<ScheduledFlagChange> = try await client.send(
                PostHogAPI.scheduledFlagChanges(projectID: projectID, flagID: flag.id)
            )
            changes = page.results.filter { $0.recordID == String(flag.id) }
            state = .resolved(rowCount: changes.count)
        } catch is CancellationError {
        } catch {
            state = ResourceAccessState(failure: error, resource: "scheduled changes", defaultScope: "feature_flag:read")
        }
    }

    private func cancel(_ change: ScheduledFlagChange) async {
        guard let client = model.client, isCurrentProject else { return }
        do {
            _ = try await client.data(for: PostHogAPI.deleteScheduledChange(projectID: projectID, id: change.id))
            changes.removeAll { $0.id == change.id }
            message = nil
        } catch {
            message = WriteFailure.message(
                for: error,
                object: flag.key,
                action: "cancel the schedule for",
                writeScope: "feature_flag:write"
            )
        }
    }
}

let scheduleCopy = ResourceCopy(
    subject: "Schedules",
    itemNoun: "scheduled changes",
    emptyHint: "Nothing scheduled."
)

private struct ScheduleRow: View {
    let change: ScheduledFlagChange

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(change.operation.title)
                if let recurrence = change.recurrence {
                    Text(recurrence.title)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                }
                Spacer()
                if let when = change.scheduledAt {
                    Text(when.formatted(date: .abbreviated, time: .shortened))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(Theme.Ink.secondary)
                }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(change.failureReason != nil ? Theme.Status.warningInk : Theme.Ink.secondary)
                .lineLimit(2)
        }
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts: [String] = []
        if let failure = change.failureReason {
            parts.append("Failed: \(failure)")
        } else if let ran = change.executedAt, change.recurrence == nil {
            parts.append("Done \(ran.formatted(.relative(presentation: .named)))")
        } else {
            parts.append("Pending")
        }
        if let author = change.authorName { parts.append(author) }
        return parts.joined(separator: " · ")
    }
}

#if !os(tvOS)
/// Picks when to turn the flag on or off, then asks before writing.
private struct FlagScheduleSheet: View {
    let flag: FeatureFlag
    let projectID: Int
    @State var turnOn: Bool
    let onScheduled: () async -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var date = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
    @State private var repeats = false
    @State private var recurrence: ScheduledFlagChange.Recurrence = .daily
    @State private var isConfirming = false
    @State private var isWriting = false
    @State private var message: WriteOutcomeMessage?

    init(flag: FeatureFlag, projectID: Int, turnOn: Bool, onScheduled: @escaping () async -> Void) {
        self.flag = flag
        self.projectID = projectID
        _turnOn = State(initialValue: turnOn)
        self.onScheduled = onScheduled
    }

    private var projectName: String { model.selectedProject?.name ?? "this project" }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Change", selection: $turnOn) {
                        Text("Turn on").tag(true)
                        Text("Turn off").tag(false)
                    }
                    .pickerStyle(.segmented)
                    DatePicker("When", selection: $date, in: Date().addingTimeInterval(60)...)
                    Toggle("Repeat", isOn: $repeats)
                    if repeats {
                        Picker("Every", selection: $recurrence) {
                            ForEach(ScheduledFlagChange.Recurrence.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                } footer: {
                    Text("Times are in \(TimeZone.current.localizedName(for: .standard, locale: .current) ?? TimeZone.current.identifier). PostHog applies the change at that moment, for everyone the flag's release conditions match.")
                }
                if let message {
                    Section { WriteOutcomeMessageView(message: message) { self.message = nil } }
                }
            }
            .navigationTitle("Schedule a change")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Schedule") { isConfirming = true }
                        .disabled(isWriting || model.projectID != projectID || date <= Date())
                }
            }
            .confirmationDialog(headline, isPresented: $isConfirming, titleVisibility: .visible) {
                Button(turnOn ? "Schedule turning on" : "Schedule turning off") { Task { await schedule() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(consequence)
            }
        }
    }

    private var headline: String {
        "\(turnOn ? "Turn on" : "Turn off") \(flag.key) on \(date.formatted(date: .abbreviated, time: .shortened))?"
    }

    private var consequence: String {
        let effect = turnOn
            ? "it starts serving to everyone its release conditions match"
            : "it stops serving to everyone, and code sees it as off"
        let cadence = repeats ? ", and again \(recurrence.title.lowercased()) after that," : ""
        return "In \(projectName), at that time\(cadence) \(effect). You can cancel it from this flag before it runs."
    }

    private func schedule() async {
        guard let client = model.client, model.projectID == projectID,
              let endpoint = PostHogAPI.scheduleFlagStatus(
                projectID: projectID,
                flagID: flag.id,
                enable: turnOn,
                at: date,
                repeating: repeats ? recurrence : nil
              )
        else { return }
        isWriting = true
        defer { isWriting = false }
        do {
            _ = try await client.data(for: endpoint)
            await onScheduled()
            dismiss()
        } catch {
            message = WriteFailure.message(
                for: error,
                object: flag.key,
                action: "schedule a change to",
                writeScope: "feature_flag:write"
            )
        }
    }
}
#endif
