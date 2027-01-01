import SwiftUI

// Sign in on iPhone: the app's whole first run and Add Network from the network menu. One use of the Fatline
// passkey lists someone's networks, and a tap opens one. People join on the web, or here with a pasted invite
// when they have a Fatline passkey. The pages' pieces are in NetworkPicker.swift.

/// First run with no network on this iPhone: the welcome, or Sign in.
struct GettingStarted: View {
    var body: some View {
        SignInScreen(close: nil)
    }
}

/// Sign in to a network, with no address on any main path.
/// - The welcome, with one button for the Fatline passkey, then the list of networks it's in.
/// - Add Network, the same list without the ones already here, and Paste.
/// - A network's own page, from `fatline://open?network=<host>`, with sign-in already under way.
/// - An invite's page, for someone with a Fatline passkey; anyone else joins on the web, in a sheet.
/// - The address page, behind "Don't see one?". A build with no Fatline account domain starts there.
///
/// How a network signs someone in:
/// - Hosts that say `fatlineAccount`: the Fatline passkey, then the network's own if that can't work, and
///   Use an Older Passkey once an attempt hasn't got in.
/// - Hosts under the build's `FATLINE_ASSOCIATED_DOMAIN`: native passkey sign-in (`PasskeySheet.use`).
/// - Any other host: `/app-signin` in an ephemeral `ASWebAuthenticationSession`.
struct SignInScreen: View {
    /// Set when presented as Add Network from the network menu; nil on first run.
    let close: (() -> Void)?

    /// An invite someone with a Fatline passkey can take right here.
    private struct Offer: Equatable {
        let invite: InviteLink
        let title: String
        let look: NetworkLook?
        /// Their username on their other networks. Nil until they've used their Fatline passkey.
        let name: String?
    }

    private enum Place: Equatable {
        /// The welcome, or the list once there's anything in it. Add Network is always the list.
        case home
        /// Their Fatline account is in no network.
        case none
        case address
        case network(NetworkChoice)
        case invite(Offer)
        /// Their username is someone else's there.
        case rename(Offer)
        /// This build doesn't open that network.
        case notApproved(host: String)
        /// No list has ever come, so nobody can say whether it does.
        case unchecked
    }

    @Environment(NetworkModel.self) private var networks
    @Environment(\.openURL) private var openURL
    @State private var place = Place.home
    /// The network being added, for what its page says when it isn't approved: its invite, or its address alone.
    @State private var adding: (host: String, invite: InviteLink?)?
    /// The networks the Fatline account named, once its passkey was used here.
    @State private var known: [FatlineAccountSession.Network]?
    /// Ones that turned out not to be theirs.
    @State private var gone: Set<String> = []
    /// Ones forgotten here, which their account may still name.
    @State private var forgotten: Set<String> = []
    /// Asking their account which networks they're in, with everything here still usable. Whatever they do next stops it.
    @State private var asking: Task<Void, Never>?
    /// Add Network is on its way out.
    @State private var closing = false
    @State private var looks: [String: NetworkLook] = [:]
    @State private var address = ""
    @State private var username = ""
    @State private var missing = false
    @State private var removing: NetworkChoice?
    /// A link opened this screen, so Back closes it.
    @State private var linked = false
    @State private var working = false
    @State private var error: String?
    /// The network a Fatline sign-in just didn't get in to, which still takes its own passkeys.
    @State private var olderHost: String?
    /// An invite under way, so another username needs no second Face ID.
    @State private var joining: NetworkModel.FatlineJoining?
    @FocusState private var focused: Bool

    private var account: FatlineAccount? { FatlineAccount.shared }
    /// How to start a network, from `FATLINE_GUIDE_URL`. A build with none doesn't offer it.
    private static let guide = ApprovedNetworks.address(Bundle.main.object(forInfoDictionaryKey: "FatlineGuideURL") as? String)
    private var trimmed: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var choices: [NetworkChoice] {
        NetworkChoice.list(account: known ?? [], saved: networks.saved.suggestions(networks.memberships),
                           here: Set(networks.memberships.map(\.host)).union(gone).union(forgotten), serves: { account?.serves($0) == true })
    }

    var body: some View {
        NavigationStack {
            Group {
                switch place {
                case .home: home
                case .none: noNetworks
                case .address: addressPage
                case .network(let choice): networkPage(choice)
                case .invite(let offer): invitePage(offer)
                case .rename(let offer): renamePage(offer)
                case .notApproved(let host):
                    AddedNetworkNotApproved(host: host, link: link(to: host), later: leave)
                case .unchecked:
                    AddedNetworkUnchecked(working: working, again: tryAgain, later: leave)
                }
            }
            .disabled(working)
            .toolbar {
                if let back {
                    ToolbarItem(placement: .navigation) {
                        Button(action: back) { Image(systemName: "chevron.left") }
                            .accessibilityLabel("Back")
                            .keyboardShortcut(.cancelAction)
                            .disabled(working)
                    }
                }
            }
            .toolbar(back == nil ? .hidden : .visible, for: .navigationBar)
            .task { await networks.saved.refresh(networks.memberships) }
            .task(id: choices.map(\.host)) { await loadLooks(choices.map(\.host)) }
            .sheet(isPresented: $missing) { MissingNetworkSheet { go(.address) } }
            .confirmationDialog("Forget \(removing?.title ?? "network") on all devices?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { choice in
                Button("Forget network", role: .destructive) { forget(choice) }
            } message: { _ in Text("Your membership and passkey stay intact.") }
            .onChange(of: address) { error = nil; olderHost = nil }
            .onChange(of: username) { error = nil }
            .onAppear {
                known = known ?? account?.current?.networks
                if let link = networks.linkedPost, place == .home {
                    linked = true
                    place = .network(NetworkChoice(host: link.host, name: nil))
                }
                if networks.linkedInvite != nil || networks.linkedSignInHost != nil { linked = true }
                takeIncomingLink()
                askWhichNetworks()
            }
            .onChange(of: networks.linkedInvite) { _, invite in
                if invite != nil { takeIncomingLink() }
            }
            .onChange(of: networks.linkedSignInHost) { _, host in
                if host != nil { takeIncomingLink() }
            }
            .onDisappear {
                asking?.cancel()
                if close != nil { networks.addNetworkClosed() }
            }
        }
        .tint(FatlineStyle.action)
    }

    /// What Back does here, or nil where there's nowhere to go back to.
    private var back: (() -> Void)? {
        switch place {
        case .home: close
        case .none, .address, .network, .invite: leave
        // Not now does it.
        case .notApproved, .unchecked: nil
        case .rename(let offer): { go(.invite(offer)) }
        }
    }

    private func leave() {
        adding = nil
        if linked, let close { close() } else { go(.home) }
    }

    private func link(to host: String) -> URL {
        let origin = NetworkMessages.origin(host)
        guard let invite = adding?.invite, invite.host == host else { return origin }
        return origin.appending(path: "i/\(invite.code)")
    }

    private func tryAgain() {
        guard let adding else { return leave() }
        if let invite = adding.invite { take(invite) } else { run { try await performSignIn(host: adding.host) } }
    }

    /// The network being added passed the check, so a page saying it didn't goes. What follows can still be
    /// closed or refused, which needs a page that says so.
    private func passed() {
        guard let adding else { return }
        switch place {
        case .notApproved, .unchecked:
            let choice = NetworkChoice(host: adding.host, name: nil)
            go(adding.invite.map { .invite(Offer(invite: $0, title: choice.title, look: nil, name: nil)) } ?? .network(choice))
        default: break
        }
    }

    private func go(_ next: Place) {
        focused = false
        error = nil
        olderHost = nil
        if next == .home { address = "" }
        place = next
    }

    // MARK: Pages

    @ViewBuilder private var home: some View {
        if close != nil, account != nil || !choices.isEmpty { list }
        else if !choices.isEmpty { list }
        else if account != nil { welcome }
        else { addressPage }
    }

    private var welcome: some View {
        SignInHero(title: "Welcome to Fatline", detail: "New here? Open your invite link.") {
            FatlineHeroMark()
        } trouble: { trouble } actions: {
            signInButton("Sign in", id: "welcome-sign-in", action: signInFromWelcome)
            SignInLink("Can’t sign in?") { missing = true }
                .accessibilityIdentifier("sign-in-help")
        }
    }

    private var noNetworks: some View {
        SignInHero(title: "No networks yet", detail: "Open an invite link, or paste one here.") {
            FatlineHeroMark()
        } trouble: { trouble } actions: {
            PasteInviteButton(paste: takePasted)
            SignInLink("Expected to see one?") { missing = true }
                .accessibilityIdentifier("sign-in-help")
        }
    }

    private func networkPage(_ choice: NetworkChoice) -> some View {
        let look = looks[choice.host]
        let named = NetworkChoice(host: choice.host, name: choice.name ?? look?.name)
        return SignInHero(title: named.title, detail: "Sign in to open it on this iPhone.") {
            NetworkMark(name: named.title, icon: look?.icon, iconDark: look?.iconDark, known: look != nil, size: FatlineStyle.welcomeHeroMark)
        } trouble: { trouble } actions: {
            signInButton("Sign in", id: "network-sign-in") { run { try await performSignIn(host: choice.host) } }
            // Holds the link's place, so the button is where it is everywhere else.
            Color.clear.frame(height: FatlineStyle.buttonHitHeight)
        }
        .task(id: choice.host) { await loadLooks([choice.host]) }
    }

    private func invitePage(_ offer: Offer) -> some View {
        SignInHero(title: offer.title, detail: "You’re invited to join.") {
            NetworkMark(name: offer.title, icon: offer.look?.icon, iconDark: offer.look?.iconDark, known: offer.look != nil, size: FatlineStyle.welcomeHeroMark)
        } trouble: { trouble } actions: {
            Button {
                if let name = offer.name { join(offer, as: name) } else { take(offer.invite) }
            } label: {
                Label(working ? "Joining…" : offer.name.map { "Join as @\($0)" } ?? "Join", systemImage: "faceid").lineLimit(1).frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton(isWorking: working))
            .accessibilityIdentifier("invite-join")
            // For someone who'd rather not use the passkey on this iPhone.
            if offer.name == nil {
                SignInLink("Join on the web") { run { try await joinOnTheWeb(offer.invite) } }
                    .accessibilityIdentifier("invite-join-web")
            } else {
                Color.clear.frame(height: FatlineStyle.buttonHitHeight)
            }
        }
    }

    private func renamePage(_ offer: Offer) -> some View {
        FirstRunPage {
            FirstRunTitle(title: "Pick a username", detail: "You can’t be @\(offer.name ?? "") on \(offer.title). Your account stays the same.")
            VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                TextField("Username", text: $username, prompt: Text(verbatim: "username").foregroundStyle(FatlineStyle.secondary))
                    .font(FatlineStyle.body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.join)
                    .focused($focused)
                    .onSubmit { rename(offer) }
                    .accessibilityIdentifier("join-username")
                    .signInField()
                note(error, otherwise: "Only for \(offer.title).")
            }
            .padding(.top, FatlineStyle.welcomeSection)
        } actions: {
            Button { rename(offer) } label: {
                Text(verbatim: working ? "Joining…" : "Join \(offer.title)").lineLimit(1).frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton(isWorking: working))
            .disabled(working || typedName.isEmpty)
            .accessibilityIdentifier("join-renamed")
        }
        .onAppear { focused = true }
    }

    private var list: some View {
        let adding = close != nil
        let words = !choices.isEmpty
            ? (adding ? "You’re in these too. Tap one to open it here." : "Pick one to open. Add the others any time.")
            // Only their account knows whether there are more.
            : known == nil ? "Open an invite link, or paste one here."
            : "Open an invite link, or paste one here. Every network you’re in is already on this iPhone."
        return FirstRunPage(hasBack: adding) {
            FirstRunTitle(title: adding ? "Add a network" : "Your networks", detail: words)
            NetworkChoiceList(choices: choices, looks: looks, saved: Set(networks.saved.entries.map(\.host))) { choice in
                run { try await performSignIn(host: choice.host) }
            } forget: { removing = $0 }
                .padding(.top, FatlineStyle.sectionGap)
            FirstRunError(text: error)
                .padding(.top, FatlineStyle.groupGap)
                .accessibilityIdentifier("sign-in-error")
            olderPasskey.frame(maxWidth: .infinity)
        } actions: {
            if adding { PasteInviteButton(paste: takePasted) }
            SignInLink(asking == nil ? "Don’t see one?" : "Checking…", action: missingOne)
                .accessibilityIdentifier("sign-in-help")
        }
    }

    private func signInButton(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(working ? "Signing in…" : title, systemImage: "faceid").frame(maxWidth: .infinity)
        }
        .buttonStyle(FatlinePrimaryButton(isWorking: working))
        .accessibilityIdentifier(id)
    }

    @ViewBuilder private var trouble: some View {
        FirstRunError(text: error)
            .accessibilityIdentifier("sign-in-error")
        olderPasskey
    }

    /// For someone whose only passkey for that network is its own, maybe on another device.
    @ViewBuilder private var olderPasskey: some View {
        if let olderHost {
            Button("Use an older passkey") { runOlderSignIn(host: olderHost) }
                .font(FatlineStyle.bodyStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
                .contentShape(.rect)
                .buttonStyle(.plain)
                .accessibilityIdentifier("sign-in-older")
        }
    }

    private func note(_ problem: String?, otherwise: String) -> some View {
        Text(verbatim: problem ?? otherwise)
            .font(FatlineStyle.meta)
            .foregroundStyle(problem == nil ? FatlineStyle.secondary : FatlineStyle.danger)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier(problem == nil ? "" : "sign-in-error")
    }

    private var addressPage: some View {
        FirstRunPage(hasBack: back != nil) {
            Image("FatlineIcon")
                .resizable()
                .frame(width: FatlineStyle.welcomeMark, height: FatlineStyle.welcomeMark)
                .clipShape(.rect(cornerRadius: FatlineStyle.welcomeMark * FatlineStyle.markRadiusRatio, style: .continuous))
                .accessibilityHidden(true)
                .padding(.bottom, FatlineStyle.welcomeSection)
            FirstRunTitle(
                title: close == nil ? "Sign in" : "Add a network",
                detail: "With the passkey you saved when you joined. New here? Your invite link joins on the web."
            )
            VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                HStack(spacing: FatlineStyle.itemGap) {
                    TextField("Network address", text: $address,
                              prompt: Text(verbatim: "social.example.com").foregroundStyle(FatlineStyle.secondary))
                        .font(FatlineStyle.body)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .focused($focused)
                        .onSubmit(submit)
                        .accessibilityIdentifier("sign-in-address")
                    if address.isEmpty {
                        PasteButton(payloadType: String.self) { strings in
                            guard let text = strings.first else { return }
                            address = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            submit()
                        }
                        .labelStyle(.titleOnly)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .tint(FatlineStyle.action)
                        .accessibilityIdentifier("sign-in-paste")
                    }
                }
                .signInField()
                note(error, otherwise: "Your network’s address, such as social.example.com.")
            }
            .padding(.top, FatlineStyle.welcomeSection)
        } actions: {
            Button(action: submit) {
                Label(working ? "Signing in…" : "Sign in with passkey", systemImage: "faceid")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlinePrimaryButton(isWorking: working))
            .disabled(working || trimmed.isEmpty)
            .accessibilityIdentifier("sign-in-passkey")
            olderPasskey
            if close == nil, let guide = Self.guide {
                Button { openURL(guide) } label: {
                    Text("\(Text("Starting a network?").foregroundStyle(FatlineStyle.secondary)) \(Text("How it works").font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.ink))")
                        .font(FatlineStyle.meta)
                        .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Signing in

    /// The names and pictures of ours, each as it comes. Only ours: a saved network elsewhere isn't told that
    /// this iPhone is looking at a list.
    private func loadLooks(_ hosts: [String]) async {
        await withTaskGroup(of: (String, NetworkLook?).self) { group in
            for host in hosts where looks[host] == nil && account?.serves(host) == true {
                group.addTask { (host, await networks.look(host)) }
            }
            for await (host, look) in group { if let look { looks[host] = look } }
        }
    }

    /// Consumes any invite link (`/i/<code>`, `fatline://join`) or `fatline://open?network=<host>`
    /// link that opened this screen.
    /// One that arrives while something's under way waits for that to end. Once a first run has opened a network,
    /// the app opens it in Add Network instead.
    private func takeIncomingLink() {
        guard !working, !closing, close != nil || networks.selected == nil else { return }
        if let invite = networks.takeLinkedInvite() {
            take(invite)
        } else if let host = networks.takeLinkedSignInHost() {
            go(.network(choices.first { $0.host == host } ?? NetworkChoice(host: host, name: nil)))
            run { try await performSignIn(host: host) }
        }
    }

    /// Add Network with nothing to show yet: their account says which others they're in. Nothing is said when it
    /// can't, since an invite still works.
    private func askWhichNetworks() {
        guard close != nil, place == .home, !working, asking == nil, choices.isEmpty, known == nil, let account else { return }
        asking = Task {
            await networks.saved.refresh(networks.memberships)
            if choices.isEmpty, !Task.isCancelled, let session = try? await account.signIn() { await learn(session) }
            if !Task.isCancelled { asking = nil }
        }
    }

    /// "Don't see one?" on a list of saved networks: their account may know of more, so it's asked first. The
    /// sheet comes when there are none, or when it can't say.
    private func missingOne() {
        guard let account, known == nil, !choices.isEmpty, !working, asking == nil else {
            missing = true
            return
        }
        asking = Task {
            let before = Set(choices.map(\.host))
            if let session = try? await account.signIn() { await learn(session) }
            guard !Task.isCancelled else { return }
            asking = nil
            if Set(choices.map(\.host)).isSubset(of: before) { missing = true }
        }
    }

    private func forget(_ choice: NetworkChoice) {
        Task {
            await networks.saved.forget(choice.host)
            if let problem = networks.saved.problem { error = problem } else { forgotten.insert(choice.host) }
        }
    }

    private func learn(_ session: FatlineAccountSession) async {
        known = session.networks
        await networks.saved.offer(choices.filter { account?.serves($0.host) == true }.compactMap { SavedNetwork(host: $0.host, name: $0.name) })
    }

    /// The welcome's Sign In: one use of the Fatline passkey, then the list. With one network, it just opens.
    private func signInFromWelcome() {
        guard let account else { return }
        run {
            forgotten = []
            let session: FatlineAccountSession
            do {
                session = try await account.signIn()
            } catch PasskeySheet.Problem.nonePresent {
                throw PasskeySheet.Problem.failed("No Fatline passkey on this iPhone.")
            }
            let found = NetworkChoice.list(account: session.networks, saved: [], here: gone, serves: account.serves)
            switch found.count {
            case 0:
                // The next try asks again, for another passkey or a list that has changed.
                account.drop()
                go(.none)
            case 1:
                do {
                    try await performSignIn(host: found[0].host)
                } catch {
                    // It's there to try again, unless it isn't theirs.
                    await learn(session)
                    if choices.isEmpty { account.drop() }
                    throw error
                }
            default:
                await learn(session)
            }
        }
    }

    private func submit() {
        guard !working, !trimmed.isEmpty else { return }
        focused = false
        error = nil
        let parsed = NetworkModel.parse(trimmed)
        guard let host = parsed.host else {
            error = "Enter your network’s address, such as social.example.com."
            return
        }
        if let code = parsed.invite, let invite = InviteLink(host: host, code: code) {
            take(invite)
        } else {
            run { try await performSignIn(host: host) }
        }
    }

    // MARK: Invites

    private func takePasted(_ text: String) {
        guard !working else { return }
        olderHost = nil
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = NetworkModel.parse(text)
        guard let host = parsed.host, let code = parsed.invite, let invite = InviteLink(host: host, code: code) else {
            Platform.haptic(.problem)
            error = "That’s not an invite link."
            return
        }
        take(invite)
    }

    /// An invite's own page for someone with a Fatline passkey, on a network that takes it. Anyone else joins on
    /// the network's web page, in a sheet, then signs in.
    private func take(_ invite: InviteLink) {
        run {
            if let already = networks.alreadyIn(invite.host) {
                finish(already)
                return
            }
            adding = (invite.host, invite)
            try await networks.checkApproval(adding: invite.host)
            passed()
            if let account, account.serves(invite.host), await networks.passkeyFlags(invite.host)?.fatlineAccount == true {
                // A dead invite says so before Face ID.
                let look = try await networks.look(invite.host, invite: invite.code)
                let title = NetworkChoice(host: invite.host, name: look?.name).title
                do {
                    let session = try await account.signIn()
                    if session.networks.contains(where: { $0.host == invite.host }) {
                        try await performSignIn(host: invite.host)
                        return
                    }
                    joining = nil
                    go(.invite(Offer(invite: invite, title: title, look: look, name: session.name)))
                    return
                } catch PasskeySheet.Problem.nonePresent {
                    // Someone new makes theirs on the web page.
                } catch {
                    // They closed it, or it didn't work. The invite stays, to try again or join on the web.
                    if case .invite(let offer) = place, offer.invite == invite, offer.look != nil || look == nil { throw error }
                    go(.invite(Offer(invite: invite, title: title, look: look, name: nil)))
                    throw error
                }
            }
            try await joinOnTheWeb(invite)
        }
    }

    private func joinOnTheWeb(_ invite: InviteLink) async throws {
        try await networks.checkApproval(adding: invite.host)
        let host = try await PasskeySheet.webJoin(host: invite.host, code: invite.code)
        go(.network(NetworkChoice(host: host, name: nil)))
        try await performSignIn(host: host)
    }

    private var typedName: String {
        username.trimmingCharacters(in: CharacterSet(charactersIn: "@").union(.whitespacesAndNewlines)).lowercased()
    }

    private func rename(_ offer: Offer) {
        guard !typedName.isEmpty else { return }
        focused = false
        join(offer, as: typedName)
    }

    private func join(_ offer: Offer, as name: String) {
        guard let account else { return }
        run {
            do {
                // What let them in to pick a name can run out while they think. Once more, then, from the start.
                for attempt in 0..<2 {
                    do {
                        try await joinOnce(offer, as: name, account)
                        return
                    } catch let refusal as NetworkRefusal where attempt == 0 && ["join-pass-expired", "device-known"].contains(refusal.code) {
                        joining = nil
                    }
                }
            } catch let refusal as NetworkRefusal where refusal.code?.hasPrefix("username-") == true {
                if case .invite = place {
                    username = ""
                    go(.rename(offer))
                }
                throw refusal
            }
        }
    }

    private func joinOnce(_ offer: Offer, as name: String, _ account: FatlineAccount) async throws {
        let host = offer.invite.host
        if joining?.host != host {
            let started = try await networks.startFatlineJoin(host: host) { try await account.pass(host: host, deviceKey: $0, purpose: .join) }
            if let result = started.signedIn {
                await opened(result)
                return
            }
            joining = started.joining
        }
        guard let joining else { return }
        let result = try await networks.finishFatlineJoin(joining, invite: offer.invite.code, username: name)
        self.joining = nil
        await opened(result)
    }

    // MARK: One network

    /// The sheet with every passkey for that network itself, or a code for one on another device.
    private func runOlderSignIn(host: String) {
        run {
            do {
                await opened(try await networks.signInWithPasskey(host: host) { try await PasskeySheet.use($0) })
            } catch let refusal as NetworkRefusal where refusal.code == "old-passkeys-off" {
                throw refusal
            } catch {
                olderHost = host
                throw error
            }
        }
    }

    private func fatlineSignIn(host: String, _ account: FatlineAccount) async throws -> NetworkModel.JoinResult {
        try await networks.signInWithFatline(host: host) { try await account.pass(host: host, deviceKey: $0, purpose: .signin) }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true
        error = nil
        olderHost = nil
        let before = asking
        asking = nil
        before?.cancel()
        Task {
            // A passkey sheet it has up stays until they're done with it, and only one can show.
            await before?.value
            do {
                try await work()
                working = false
            } catch PasskeySheet.Problem.cancelled {
                working = false
            } catch NetworkApprovalProblem.notApproved(let host) {
                working = false
                Platform.haptic(.problem)
                go(.notApproved(host: host))
            } catch NetworkApprovalProblem.unchecked {
                working = false
                Platform.haptic(.problem)
                go(.unchecked)
            } catch {
                working = false
                Platform.haptic(.problem)
                self.error = error.localizedDescription
            }
            takeIncomingLink()
        }
    }

    private func performSignIn(host: String) async throws {
        if let already = networks.alreadyIn(host) {
            finish(already)
            return
        }
        if adding?.host != host { adding = (host, nil) }
        try await networks.checkApproval(adding: host)
        passed()
        await opened(try await signedIn(host: host))
    }

    /// Signed in. If that took their Fatline passkey, the others it named are kept for Add Network.
    private func opened(_ result: NetworkModel.JoinResult) async {
        if let session = account?.current { await learn(session) }
        Platform.haptic(.done)
        finish(result)
    }

    private func signedIn(host: String) async throws -> NetworkModel.JoinResult {
        if let account = FatlineAccount.shared, account.serves(host), let flags = await networks.passkeyFlags(host), flags.fatlineAccount {
            do {
                return try await fatlineSignIn(host: host, account)
            } catch let problem {
                if NetworkChoice.notTheirs(problem) {
                    // One their account named, which they've left since, goes from the list. For any other they may
                    // have picked the wrong one of two passkeys, so the next try asks again.
                    if known?.contains(where: { $0.host == host }) == true { gone.insert(host) } else { account.drop() }
                }
                if flags.oldPasskeysOff { throw problem }
                // A member who hasn't switched yet still has the network's own passkey, until it turns those off.
                olderHost = host
                guard Self.triesOwnPasskey(after: problem) else { throw problem }
                do {
                    return try await networks.signInWithPasskey(host: host) { try await PasskeySheet.use($0, onlyHere: true) }
                } catch let refusal as NetworkRefusal where refusal.code == "old-passkeys-off" {
                    olderHost = nil
                    throw problem
                } catch PasskeySheet.Problem.nonePresent, PasskeySheet.Problem.otherHost {
                    throw problem
                }
            }
        }
        let ownSheet = PasskeySheet.canUseOwnSheet(host)
        return try await networks.signInWithPasskey(host: host) { options in
            if ownSheet { return try await PasskeySheet.use(options) }
            return try await PasskeySheet.webUse(host: host, options)
        }
    }

    /// Whether the network's own passkey is worth trying by itself: the Fatline one isn't here, isn't theirs
    /// or isn't any good, or the account service isn't working. Not after someone closed the sheet, nor when
    /// the network itself is what failed.
    static func triesOwnPasskey(after problem: any Error) -> Bool {
        if case PasskeySheet.Problem.nonePresent = problem { return true }
        if problem is FatlineAccountRefusal { return true }
        return ["fatline-not-member", "fatline-account-down", "fatline-account-off", "fatline-unknown", "passkey-refused", "passkey-copied"]
            .contains((problem as? NetworkRefusal)?.code)
    }

    private func finish(_ result: NetworkModel.JoinResult) {
        switch result.status {
        case .approved, .pending:
            networks.select(result.host)
        case .refused:
            networks.forget(result.host)
            error = "The network didn’t let this device in."
            return
        }
        // Another network's link came meanwhile: it's next, right here.
        guard let close, !networks.linkWaits else { return }
        closing = true
        close()
    }
}

private extension View {
    /// A text field's box on the sign-in pages.
    func signInField() -> some View {
        padding(.leading, FatlineStyle.groupGap)
            .padding(.trailing, FatlineStyle.itemGap)
            .frame(minHeight: FatlineStyle.regularButtonHeight)
            .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.fieldRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: FatlineStyle.fieldRadius, style: .continuous)
                    .strokeBorder(FatlineStyle.outline, lineWidth: 1)
            }
    }
}
