import SwiftUI

// Set Up: the one Fatline passkey for someone who is already in a network.
// Asked once on this iPhone, on opening the feed; after that a row at the top of the feed
// asks until it's done. They stay signed in throughout, and nothing else about their account changes.
// Once the network says it's required (`setUpRequired`), a screen over the network asks instead, with no Not Now.

/// Where Set Up stands on the network showing.
@Observable @MainActor
final class FatlineSetUp {
    /// This iPhone has been asked. Kept across networks: another one that wants it shows only its row.
    static let askedKey = "fatlineSetUpAsked" + DevProfile.suffix
    /// When Continue for now was last tapped, by network, in seconds.
    static let laterKey = "fatlineSetUpLater" + DevProfile.suffix
    /// Closing the passkey sheet isn't a failed try, but iOS also says "closed" when it can't make a passkey, as with
    /// iCloud Keychain off. So this many in a row offers Continue for now, and nobody is locked out.
    static let closedTries = 2
    /// How long Continue for now lasts, in seconds: a day, as in the web app.
    static let laterLasts: TimeInterval = 24 * 60 * 60

    private(set) var asked: Bool
    var showing = false {
        // The row comes once the sheet has gone, not behind it.
        didSet { if oldValue, !showing { asked = true } }
    }
    private(set) var working = false
    /// Why the last try didn't work, which the sheet says in place of its own line.
    private(set) var problem: String?
    /// Setting up failed, so the required screen can be put off for a day.
    private(set) var canContinue = false
    private var later: [String: Double]
    @ObservationIgnored private var closed = 0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let account: FatlineAccount?

    static let failed = "That didn’t work. You’re still signed in, so try again any time."
    static let failedRequired = "That didn’t work. Try again, or continue for now and we’ll ask again tomorrow."

    init(account: FatlineAccount? = .shared, defaults: UserDefaults = .standard) {
        self.account = account
        self.defaults = defaults
        asked = defaults.bool(forKey: Self.askedKey)
        later = defaults.dictionary(forKey: Self.laterKey) as? [String: Double] ?? [:]
    }

    /// Whether `membership` takes the Fatline passkey and doesn't have this member's yet. A network that doesn't
    /// take it says nothing of `fatlineLinked`, and only a device key of this iPhone's own can add one.
    func isDue(_ membership: NetworkMembership) -> Bool {
        membership.status == .approved && membership.fatlineLinked == false && membership.hasOwnDevice
            && account?.serves(membership.host) == true
    }

    /// Whether the network won't go on without it. Continue for now puts it off for a day.
    func isRequired(_ membership: NetworkMembership, now: Date = .now) -> Bool {
        guard membership.setUpRequired == true, isDue(membership) else { return false }
        guard let put = later[membership.host] else { return true }
        // A clock set back since doesn't stretch it.
        return !(0..<Self.laterLasts).contains(now.timeIntervalSince1970 - put)
    }

    /// Continue for now: the row at the top of the feed asks until then.
    func continueForNow(_ host: String, now: Date = .now) {
        guard canContinue, !working else { return }
        later[host] = now.timeIntervalSince1970
        defaults.set(later, forKey: Self.laterKey)
        defaults.set(true, forKey: Self.askedKey)
        asked = true
        problem = nil
        canContinue = false
        closed = 0
    }

    /// The required screen comes up fresh, whatever a try from the row or the sheet said before.
    func startOver() {
        guard !working else { return }
        problem = nil
        canContinue = false
        closed = 0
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
        let required = model.memberships.first { $0.host == host }.map { isRequired($0) } == true
        working = true
        defer { working = false }
        do {
            try await Self.setUp(host, model: model, account: account)
            problem = nil
            canContinue = false
            closed = 0
            showing = false
            Platform.haptic(.done)
            model.toast = "You’re set up"
        } catch PasskeySheet.Problem.cancelled {
            guard required else { return }
            closed += 1
            if closed >= Self.closedTries {
                problem = Self.failedRequired
                canContinue = true
            }
        } catch is CancellationError {
            return
        } catch {
            // Only this one can't be put right by trying again.
            let refusal = error as? NetworkRefusal
            let words = required ? Self.failedRequired : Self.failed
            problem = refusal?.code == "fatline-linked" ? refusal?.message ?? words : words
            canContinue = true
            Platform.haptic(.problem)
            // The required screen is up already, and says it itself.
            if !required { showing = true }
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

    private var due: Bool { clear && !setUp.asked && !setUp.showing && setUp.isDue(membership) && !setUp.isRequired(membership) }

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

/// Set Up once the network requires it: over the whole network, with no Not Now. An overlay, so nothing under it is
/// lost and anything open over the network, such as the composer, closes onto it.
struct FatlineSetUpRequired: ViewModifier {
    let membership: NetworkMembership
    let setUp: FatlineSetUp
    /// They're in the middle of something, such as writing a post. It comes up after.
    let busy: Bool
    /// It's up, so the feed under it isn't being read.
    @Binding var covers: Bool
    @Environment(NetworkModel.self) private var model
    @State private var typing = false
    /// Read again as the app comes forward, which may be the next day.
    @Environment(\.scenePhase) private var scenePhase

    private var wanted: Bool { setUp.isRequired(membership) }
    /// The screen covers the network menu, and what this network needs shouldn't keep anyone out of the rest.
    private var others: [NetworkMembership] { model.memberships.filter { $0.host != membership.host } }
    /// Once up it stays, unless a notification opens the Lobby or a post they sent fails.
    private var up: Bool { wanted && !busy && (covers || !typing) }

    func body(content: Content) -> some View {
        content
            // Nothing under it can be tapped, and as a modal it's all that's read out. `accessibilityHidden` here would
            // also show the closed drawer, which hides itself.
            .allowsHitTesting(!up)
            .overlay {
                if up {
                    FatlineSetUpScreen(network: membership.title, setUp: setUp, others: others, open: { model.select($0) }) {
                        Task { await setUp.run(membership.host, model: model) }
                    } later: {
                        setUp.continueForNow(membership.host)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                }
            }
            .onChange(of: up, initial: true) { _, up in
                if up, !covers { setUp.startOver() }
                covers = up
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in typing = true }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidHideNotification)) { _ in typing = false }
    }
}

private struct FatlineSetUpScreen: View {
    let network: String
    let setUp: FatlineSetUp
    /// Their other networks, which Switch network lists until Continue for now takes its place.
    let others: [NetworkMembership]
    let open: (String) -> Void
    let go: () -> Void
    let later: () -> Void

    var body: some View {
        SignInHero(title: "Set up your Fatline passkey",
                   detail: setUp.problem ?? "\(network) now needs it. It takes one Face ID, and your account and posts stay just as they are.",
                   detailIsProblem: setUp.problem != nil) {
            FatlineHeroMark()
        } trouble: {
        } actions: {
            Button(action: go) {
                Label(setUp.working ? "Setting up…" : setUp.problem == nil ? "Set up" : "Try again", systemImage: "faceid")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton(isWorking: setUp.working))
            .accessibilityIdentifier("set-up-required")
            // Holds its place, so Set Up doesn't move when it comes.
            Button(action: later) {
                Text("Continue for now").font(FatlineStyle.bodyStrong)
                    .frame(maxWidth: .infinity, minHeight: FatlineStyle.regularButtonHeight)
                    .overlay { Capsule().strokeBorder(FatlineStyle.outline, lineWidth: 1) }
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .opacity(setUp.canContinue ? 1 : 0)
            .disabled(!setUp.canContinue)
            .accessibilityHidden(!setUp.canContinue)
            .accessibilityIdentifier("set-up-continue")
            .overlay {
                if !setUp.canContinue, !others.isEmpty {
                    Menu {
                        ForEach(others) { other in
                            Button(other.title) { open(other.host) }
                        }
                    } label: {
                        Text("Switch network")
                            .font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.ink)
                            .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("set-up-switch")
                }
            }
        }
        .disabled(setUp.working)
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
                        Label(setUp.working ? "Setting up…" : setUp.problem == nil ? "Set up" : "Try again", systemImage: "faceid")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(FatlinePrimaryButton(isWorking: setUp.working))
                    .accessibilityIdentifier("set-up")
                    Button { setUp.showing = false } label: {
                        Text("Not now").font(FatlineStyle.bodyStrong)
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
            Button(setUp.working ? "Setting up…" : "Set up", action: go)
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
