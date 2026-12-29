import SwiftUI

// Shared building blocks for the first-run Sign in screen.
// Layout tokens from FatlineStyle: 72 mark, 32 margins, 44-point controls.

/// A first-run screen: its content from the welcome's top, and its buttons at the bottom.
struct FirstRunPage<Content: View, Actions: View>: View {
    /// Whether the bar shows a back or close button. Without one it takes no room, so the content starts
    /// at the welcome's own top, and the title sits in the same place either way.
    var hasBack = true
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(.horizontal, FatlineStyle.welcomeMargin)
                .padding(.top, hasBack ? FatlineStyle.firstRunTop : FatlineStyle.welcomeTop)
                .padding(.bottom, FatlineStyle.welcomeSection)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .fatlineBottomAction(gutter: FatlineStyle.welcomeMargin, bottom: FatlineStyle.welcomeMargin) {
            VStack(spacing: FatlineStyle.groupGap) { actions() }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .fatlineStepBar()
    }
}

/// The big title, and the line under it.
struct FirstRunTitle: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            Text(verbatim: title)
                .font(FatlineStyle.display)
                .tracking(-0.8)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let detail {
                Text(verbatim: detail)
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// An error under a screen's content.
struct FirstRunError: View {
    let text: String?

    var body: some View {
        if let text {
            Text(verbatim: text)
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.danger)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
        }
    }
}
