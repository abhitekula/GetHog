import GetHogUI
import SwiftUI

/// A detail screen's answer beside its evidence, when the width allows.
///
/// iPad detail panes stacked one narrow column of sections down a wide
/// canvas: a flag's state at the top, its release conditions a long scroll
/// below, and two thirds of the pane empty beside both. Past `minimumWidth`
/// the primary sections — what this object *is* and what it is doing now —
/// keep the leading column and the evidence moves to a second one. Narrower,
/// it is the single list it always was, in the same order.
struct AnswerFirstColumns<Primary: View, Secondary: View>: View {
    var minimumWidth: CGFloat = 700
    @ViewBuilder var primary: Primary
    @ViewBuilder var secondary: Secondary

    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var width: CGFloat = 0

    private var isTwoColumn: Bool {
        sizeClass == .regular && width >= minimumWidth
    }

    var body: some View {
        Group {
            if isTwoColumn {
                HStack(alignment: .top, spacing: 0) {
                    List { primary }
                        .frame(maxWidth: .infinity)
                    Divider()
                    List { secondary }
                        .frame(maxWidth: .infinity)
                }
            } else {
                List {
                    primary
                    secondary
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}
