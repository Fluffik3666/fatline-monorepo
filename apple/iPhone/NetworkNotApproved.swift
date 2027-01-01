import SwiftUI

/// What the app says about a network this build doesn't open (`ApprovedNetworks`), laid out as Set up is.
/// Nothing is asked of the network to show it.
private struct NotApprovedPage<Mark: View, Under: View>: View {
    let title: String
    let detail: String
    /// What Copy link copies, for a browser on a computer.
    let link: URL
    @ViewBuilder let mark: () -> Mark
    @ViewBuilder let under: () -> Under
    @State private var copied = false

    var body: some View {
        SignInHero(title: title, detail: detail, mark: mark) {
        } actions: {
            Button {
                Platform.copyToClipboard(link.absoluteString)
                Platform.haptic(.tap)
                Platform.announce("Link copied")
                copied = true
            } label: {
                Group {
                    if copied { Label("Link copied", systemImage: "checkmark") } else { Text("Copy link") }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton())
            .accessibilityIdentifier("not-approved-copy")
            under()
        }
    }
}

/// A network already on this iPhone, in place of its feed. Its membership and keys stay, so it comes back by
/// itself once it's approved.
struct NetworkNotApproved: View {
    let membership: NetworkMembership
    let addNetwork: () -> Void

    @Environment(NetworkModel.self) private var model
    @State private var removing = false

    private var others: [NetworkMembership] { model.memberships.filter { $0.host != membership.host } }

    var body: some View {
        NotApprovedPage(title: "Fatline can’t open \(membership.title)",
                        detail: "It’s no longer approved for this app. Open it in a browser on a computer.",
                        link: NetworkMessages.origin(membership.host)) {
            NetworkMark(name: membership.title, icon: membership.icon, iconDark: membership.iconDark,
                        size: FatlineStyle.welcomeHeroMark, cachedOnly: true)
        } under: {
            Menu {
                ForEach(others) { other in
                    Button(other.title) { model.select(other.host) }
                }
                Divider()
                Button("Add network", systemImage: "plus", action: addNetwork)
                Button("Remove \(membership.title)", systemImage: "trash", role: .destructive) { removing = true }
            } label: {
                Text("Switch network")
                    .font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.ink)
                    .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                    .contentShape(.rect)
            }
            .menuOrder(.fixed)
            .buttonStyle(.plain)
            .accessibilityIdentifier("not-approved-switch")
            .confirmationDialog("Remove \(membership.title) from this iPhone?", isPresented: $removing, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { model.forget(membership.host) }
            }
        }
    }
}

/// One being added. Its name and picture aren't known, since it's never contacted.
struct AddedNetworkNotApproved: View {
    let host: String
    let link: URL
    let later: () -> Void

    var body: some View {
        NotApprovedPage(title: "Fatline can’t open this network",
                        detail: "\(host) isn’t approved for this app. Open it in a browser on a computer.",
                        link: link) {
            FatlineHeroMark()
        } under: {
            SignInLink("Not now", action: later)
                .accessibilityIdentifier("not-approved-later")
        }
    }
}

/// One being added when no list has ever reached this iPhone, so nothing says either way.
struct AddedNetworkUnchecked: View {
    let working: Bool
    let again: () -> Void
    let later: () -> Void

    var body: some View {
        SignInHero(title: "Couldn’t check this network", detail: "Make sure you’re online, then try again.") {
            FatlineHeroMark()
        } trouble: {
        } actions: {
            Button(action: again) {
                Text(working ? "Checking…" : "Try again").frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton(isWorking: working))
            .accessibilityIdentifier("unchecked-again")
            SignInLink("Not now", action: later)
                .accessibilityIdentifier("not-approved-later")
        }
    }
}
