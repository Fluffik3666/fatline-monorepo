import SwiftUI

// Set Up: the one Fatline passkey for someone who is already in a network.
// Asked once on this iPhone, on opening the feed; after that a row at the top of the feed
// asks until it's done. They stay signed in throughout, and nothing else about their account changes.

/// Where Set Up stands on the network showing.
@Observable @MainActor
final class FatlineSetUp {
    /// This iPhone has been asked. Kept across networks: another one that wants it shows only its row.
    static let askedKey = "fatlineSetUpAsked" + DevProfile.suffix

    private(set) var asked: Bool
    var showing = false {
        // The row comes once the sheet has gone, not behind it.
        didSet { if oldValue, !showing { asked = true } }
    }
    private(set) var working = false
    /// Why the last try didn't work, which the sheet says in place of its own line.
    private(set) var problem: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let account: FatlineAccount?

    static let failed = "That didn’t work. You’re still signed in, so try again any time."

    init(account: FatlineAccount? = .shared, defaults: UserDefaults = .standard) {
        self.account = account
        self.defaults = defaults
        asked = defaults.bool(forKey: Self.askedKey)
    }

    /// Whether `membership` takes the Fatline passkey and doesn't have this member's yet. A network that doesn't
    /// take it says nothing of `fatlineLinked`, and only a device key of this iPhone's own can add one.
    func isDue(_ membership: NetworkMembership) -> Bool {
        membership.status == .approved && membership.fatlineLinked == false && membership.hasOwnDevice
            && account?.serves(membership.host) == true
    }

    func ask() {
        guard !showing else { return }
        defaults.set(true, forKey: Self.askedKey)
        problem = nil
        showing = true
    }

    /// One use of the Fatline passkey, made first if this iPhone has none, then every network here that takes it.
    /// Closing the passkey sheet leaves everything as it was.
    func run(_ host: String, model: NetworkModel) async {
        guard !working, let account else { return }
        working = true
        defer { working = false }
        do {
            try await Self.setUp(host, model: model, account: account)
            problem = nil
            showing = false
            Platform.haptic(.done)
            model.toast = "You’re set up"
        } catch PasskeySheet.Problem.cancelled {
            return
        } catch is CancellationError {
            return
        } catch {
            // Only this one can't be put right by trying again.
            let refusal = error as? NetworkRefusal
            problem = refusal?.code == "fatline-linked" ? refusal?.message ?? Self.failed : Self.failed
            Platform.haptic(.problem)
            showing = true
        }
    }

    static func setUp(_ host: String, model: NetworkModel, account: FatlineAccount) async throws {
        do {
            _ = try await account.signIn()
        } catch PasskeySheet.Problem.nonePresent {
            guard let name = model.passkeyName(on: host) else { throw NetworkError.notSignedIn }
            _ = try await account.create(name: name)
        }
        let pass: @MainActor @Sendable (String, Data) async throws -> String = { host, key in try await account.pass(host: host, deviceKey: key, purpose: .link) }
        try await model.linkFatline(host, pass: pass)
        // The rest too. One that fails, or that doesn't take it yet, asks by itself once it's showing.
        for other in model.memberships where other.host != host && other.status == .approved && other.hasOwnDevice
            && other.fatlineLinked != true && account.serves(other.host) {
            // The passkey was used for this one: a session that ends now brings no second Face ID.
            guard account.current != nil else { break }
            try? await model.linkFatline(other.host, pass: pass)
        }
    }
}

/// Asks once: the sheet, on the feed, when nothing else is up or on its way.
struct FatlineSetUpAsk: ViewModifier {
    let membership: NetworkMembership
    let setUp: FatlineSetUp
    /// The feed is what's on screen, with nothing over it.
    let clear: Bool
    @Environment(NetworkModel.self) private var model

    private var due: Bool { clear && !setUp.asked && !setUp.showing && setUp.isDue(membership) }

    func body(content: Content) -> some View {
        @Bindable var setUp = setUp
        content
            .task(id: due) {
                guard due else { return }
                // Once the feed has settled, so it's never what a launch opens on.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, due else { return }
                setUp.ask()
            }
            .sheet(isPresented: $setUp.showing) {
                FatlineSetUpSheet(setUp: setUp) { Task { await setUp.run(membership.host, model: model) } }
                    .tint(FatlineStyle.action)
            }
    }
}

private struct FatlineSetUpSheet: View {
    let setUp: FatlineSetUp
    let go: () -> Void
    @State private var height: CGFloat = 0
    @Environment(\.homeBarHeight) private var homeBar

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                Image("FatlineIcon").resizable()
                    .frame(width: FatlineStyle.profilePictureSize, height: FatlineStyle.profilePictureSize)
                    .clipShape(.rect(cornerRadius: FatlineStyle.profilePictureSize * FatlineStyle.markRadiusRatio, style: .continuous))
                    .accessibilityHidden(true)
                    .padding(.bottom, FatlineStyle.gutter)
                Text("One passkey for all your networks")
                    .font(FatlineStyle.screenTitle)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, FatlineStyle.itemGap)
                Text(verbatim: setUp.problem ?? "Set it up with Face ID. You stay signed in, and nothing else changes.")
                    .font(FatlineStyle.body)
                    .foregroundStyle(setUp.problem == nil ? FatlineStyle.secondary : FatlineStyle.danger)
                    .accessibilityIdentifier("set-up-detail")
                    .padding(.bottom, FatlineStyle.sectionGap)
                VStack(spacing: FatlineStyle.groupGap) {
                    Button(action: go) {
                        Label(setUp.working ? "Setting Up…" : setUp.problem == nil ? "Set Up" : "Try Again", systemImage: "faceid")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(FatlinePrimaryButton(isWorking: setUp.working))
                    .accessibilityIdentifier("set-up")
                    Button { setUp.showing = false } label: {
                        Text("Not Now").font(FatlineStyle.bodyStrong)
                            .frame(maxWidth: .infinity, minHeight: FatlineStyle.regularButtonHeight)
                            .overlay { Capsule().strokeBorder(FatlineStyle.outline, lineWidth: 1) }
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("set-up-later")
                }
                .disabled(setUp.working)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, FatlineStyle.welcomeSection)
            .padding([.horizontal, .bottom], FatlineStyle.sectionGap)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(FatlineStyle.ink)
        // As tall as what's on it, as `IntroSheet` does it.
        .ignoresSafeArea(.container, edges: .bottom)
        .presentationDetents(height > 0 ? [.height(max(height - homeBar, 1))] : [.medium])
        .presentationDragIndicator(.hidden)
        .presentationBackground(FatlineStyle.paper)
        .interactiveDismissDisabled(setUp.working)
    }
}

/// The row at the top of the feed, after Not Now, until it's done.
struct FatlineSetUpRow: View {
    let setUp: FatlineSetUp
    let go: () -> Void

    var body: some View {
        HStack(spacing: FatlineStyle.groupGap) {
            Image(systemName: "key").accessibilityHidden(true)
            Text("One passkey for all your networks")
                .font(FatlineStyle.bodyStrong)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(setUp.working ? "Setting Up…" : "Set Up", action: go)
                .buttonStyle(FatlinePrimaryButton(isWorking: setUp.working))
                .fixedSize()
                .disabled(setUp.working)
                .accessibilityIdentifier("set-up-row")
        }
        .foregroundStyle(FatlineStyle.ink)
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.groupGap)
        .background(FatlineStyle.quiet)
    }
}
