import SwiftUI
import UIKit
import UniformTypeIdentifiers

// The pieces of signing in on iPhone (`SignInScreen`): a page with a
// mark in the middle, the list of networks, the paste button, and the sheet for someone who doesn't see theirs.
// Each keeps the main button in one place, with its small link under it.

/// One mark, a title and a line, in the middle of the screen: the welcome, a network's own page, an invite.
struct SignInHero<Mark: View, Trouble: View, Actions: View>: View {
    let title: String
    let detail: String
    /// `detail` says what went wrong.
    var detailIsProblem = false
    @ViewBuilder let mark: () -> Mark
    /// What went wrong, over the button and off the layout, so nothing moves when it shows.
    @ViewBuilder let trouble: () -> Trouble
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        VStack(spacing: 0) {
            mark()
                .padding(.bottom, FatlineStyle.welcomeSection)
            Text(verbatim: title)
                .font(FatlineStyle.display).tracking(-0.8)
                .accessibilityAddTraits(.isHeader)
                .padding(.bottom, FatlineStyle.itemGap)
            Text(verbatim: detail)
                .font(FatlineStyle.body).foregroundStyle(detailIsProblem ? FatlineStyle.danger : FatlineStyle.secondary)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, FatlineStyle.welcomeMargin)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) { trouble() }
                .padding(.horizontal, FatlineStyle.welcomeMargin)
                .padding(.bottom, FatlineStyle.itemGap)
        }
        .fatlineBottomAction(gutter: FatlineStyle.welcomeMargin, bottom: FatlineStyle.welcomeMargin) {
            VStack(spacing: FatlineStyle.groupGap) { actions() }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .fatlineStepBar()
    }
}

/// The app's own mark, as on the welcome.
struct FatlineHeroMark: View {
    var body: some View {
        Image("FatlineIcon").resizable()
            .frame(width: FatlineStyle.welcomeHeroMark, height: FatlineStyle.welcomeHeroMark)
            .clipShape(.rect(cornerRadius: FatlineStyle.welcomeHeroMark * FatlineStyle.markRadiusRatio, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// The small link under the main button.
struct SignInLink: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.ink)
                .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Networks to open, each a tap: its mark and name, and its address only where two names look the same.
struct NetworkChoiceList: View {
    let choices: [NetworkChoice]
    let looks: [String: NetworkLook]
    /// The ones saved in this iPhone's Keychain, which a long press can forget.
    let saved: Set<String>
    let open: (NetworkChoice) -> Void
    let forget: (NetworkChoice) -> Void

    var body: some View {
        let alike = NetworkChoice.alike(choices)
        VStack(spacing: 0) {
            ForEach(choices) { choice in
                Button { open(choice) } label: {
                    HStack(spacing: FatlineStyle.groupGap) {
                        NetworkMark(name: choice.title, icon: looks[choice.host]?.icon, iconDark: looks[choice.host]?.iconDark, known: looks[choice.host] != nil,
                                    size: FatlineStyle.choiceMark)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: choice.title).font(FatlineStyle.bodyStrong)
                            if alike.contains(choice.host), choice.title != choice.host {
                                Text(verbatim: choice.host).font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").foregroundStyle(FatlineStyle.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, FatlineStyle.groupGap)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if saved.contains(choice.host) {
                        Button("Forget network", systemImage: "minus.circle", role: .destructive) { forget(choice) }
                    }
                }
                .accessibilityIdentifier("network-choice-\(choice.host)")
                .overlay(alignment: .top) {
                    if choice != choices.first { FeedRule() }
                }
            }
        }
    }
}

/// iOS's own paste button, as wide as any main button. Tapping it asks nothing, where reading the clipboard
/// from a button of ours brings an alert. iOS picks its words, so it says Paste.
struct PasteInviteButton: UIViewRepresentable {
    let paste: (String) -> Void

    final class Target: UIView {
        var take: (String) -> Void = { _ in }

        override init(frame: CGRect) {
            super.init(frame: frame)
            pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.url.identifier, UTType.text.identifier])
        }

        required init?(coder: NSCoder) { nil }

        override func paste(itemProviders: [NSItemProvider]) {
            guard let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: String.self) || $0.canLoadObject(ofClass: URL.self) }) else {
                take("")
                return
            }
            // A copied link can come with its page's title as the text, so the link itself first.
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                    let text = url?.absoluteString ?? ""
                    Task { @MainActor in self?.take(text) }
                }
            } else {
                _ = provider.loadObject(ofClass: String.self) { [weak self] text, _ in
                    let text = text ?? ""
                    Task { @MainActor in self?.take(text) }
                }
            }
        }
    }

    func makeUIView(context: Context) -> Target {
        let target = Target()
        let look = UIPasteControl.Configuration()
        look.baseBackgroundColor = UIColor(FatlineStyle.action)
        look.baseForegroundColor = UIColor(FatlineStyle.actionInk)
        look.cornerStyle = .capsule
        look.displayMode = .iconAndLabel
        let control = UIPasteControl(configuration: look)
        control.target = target
        control.accessibilityIdentifier = "paste-invite"
        control.translatesAutoresizingMaskIntoConstraints = false
        target.addSubview(control)
        NSLayoutConstraint.activate([
            control.leadingAnchor.constraint(equalTo: target.leadingAnchor), control.trailingAnchor.constraint(equalTo: target.trailingAnchor),
            control.topAnchor.constraint(equalTo: target.topAnchor), control.bottomAnchor.constraint(equalTo: target.bottomAnchor),
        ])
        target.take = paste
        return target
    }

    func updateUIView(_ target: Target, context: Context) { target.take = paste }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Target, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width, height: FatlineStyle.regularButtonHeight)
    }
}

/// For someone whose network isn't listed, or who can't sign in. The only way to the address page.
struct MissingNetworkSheet: View {
    let useAddress: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                Text("Missing a network?").fatlineScreenTitle()
                    .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight, alignment: .leading)
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                        .background(FatlineStyle.quiet, in: .circle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
            Text("Open its invite link on this iPhone, or ask whoever runs it for a new one.")
                .font(FatlineStyle.body).foregroundStyle(FatlineStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, FatlineStyle.itemGap)
                .padding(.bottom, FatlineStyle.sectionGap)
            FeedRule()
            HStack(spacing: FatlineStyle.itemGap) {
                Text("Joined before Fatline accounts?")
                    .font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    dismiss()
                    useAddress()
                } label: {
                    Text("Use its address").font(FatlineStyle.metaStrong)
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sign-in-use-address")
            }
            .padding(.top, FatlineStyle.itemGap)
        }
        .foregroundStyle(FatlineStyle.ink)
        .padding(FatlineStyle.sectionGap)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents(height > 0 ? [.height(height)] : [.medium])
        .presentationBackground(FatlineStyle.paper)
    }
}
