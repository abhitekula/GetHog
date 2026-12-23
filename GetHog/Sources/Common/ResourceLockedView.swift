import GetHogKit
import GetHogUI
import SwiftUI

/// The locked state, named.
///
/// Distinct from `LockedCapabilityView` because the fix is different: a missing
/// *scope* is repaired by the user editing their own API key, while a denied
/// *resource* needs an organisation admin to grant role access. Sending someone
/// to regenerate a key over a role problem wastes their afternoon, so this view
/// says which of the two it is.
struct ResourceLockedView: View {
    let state: ResourceAccessState
    let copy: ResourceCopy
    var onRecheck: (() -> Void)?

    var body: some View {
        ContentUnavailableView {
            Label(state.headline(copy), systemImage: "lock")
                .font(.title2.weight(.semibold))
        } description: {
            VStack(spacing: Theme.Space.s) {
                Text(state.detail(copy))
                if case .denied(let resource) = state {
                    Text(resource)
                        .font(.body.monospaced())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, Theme.Space.s)
                        .padding(.vertical, Theme.Space.xs)
                        .background(.quaternary, in: .rect(cornerRadius: 6))
                        .accessibilityLabel("Denied resource: \(resource)")
                }
            }
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Ink.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: Theme.Measure.prose)
        } actions: {
            if let onRecheck {
                Button("Re-check access", action: onRecheck)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    // White on `Theme.accent` measures 2.08:1 in dark. This was
                    // `Theme.pageBackground`, one of four sites that had each
                    // arrived at that answer separately; see
                    // `Theme.inkOnAccent`, which is the one answer and keeps
                    // light at white's 6.00:1 rather than the ground's 5.23:1.
                    .foregroundStyle(Theme.inkOnAccent)
            }
        }
        // This is a whole-screen/detail replacement, not an inline row. The
        // spatial host supplies glass rather than an opaque fallback, so the
        // state itself has to claim and paint the complete canvas.
        .appGround()
    }
}
