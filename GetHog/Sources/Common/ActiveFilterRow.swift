import GetHogUI
import SwiftUI

/// The first row of a list that is showing less than everything: what it is
/// narrowed to, and one tap back to all of it.
///
/// Every screen that keeps a filter across launches shows this while the filter
/// is on, so a list someone narrowed last week is never read as the whole
/// project.
///
/// A list row rather than a section header, so it scrolls away with the list
/// and VoiceOver reaches it in reading order. Its vertical insets are removed:
/// as an ordinary row, the default insets above and below a 44-point `Clear`
/// target drew as an empty band on each side, and it read as a gap under the
/// search field rather than as part of the list.
///
/// **Not `ViewThatFits`**, which is the obvious answer and does not work here.
/// A wrapping `Text` reports that it fits any width, so the horizontal candidate
/// always won and the vertical fallback was unreachable: at accessibility sizes
/// a `Clear` button floated beside the first word with six lines of summary
/// flowing underneath it. The type size is asked directly instead.
struct ActiveFilterRow: View {
    let summary: String
    /// What VoiceOver says for `Clear`, naming what it clears.
    let clearLabel: String
    var onClear: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    sentence
                    clearButton
                }
            } else {
                HStack(alignment: .center, spacing: Theme.Space.s) {
                    sentence
                    Spacer(minLength: Theme.Space.s)
                    clearButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("gethog.active-filter")
        .listRowInsets(.vertical, 0)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    /// The icon and summary share a text baseline. The row itself is centred
    /// so the visible `Clear` glyph, not the top edge of its 44-point target,
    /// lines up with a one-line summary.
    private var sentence: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(systemName: "line.3.horizontal.decrease.circle.fill")
                .font(.subheadline)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(Theme.Ink.secondary)
                // Wraps rather than truncates: this explains a short list, and
                // half an explanation is not one. Callers keep it short.
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var clearButton: some View {
        Button("Clear", action: onClear)
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            .minimumHitTarget()
            .accessibilityLabel(clearLabel)
    }
}
