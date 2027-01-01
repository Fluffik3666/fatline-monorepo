import SwiftUI

@main
struct FatlineApp: App {
    @UIApplicationDelegateAdaptor(FatlineAppDelegate.self) private var appDelegate

    @State private var pendingInstall: Bool

    init() {
        let initStarted = ContinuousClock.now
        // The unit tests' host skips it, or it would clear a Simulator's saved account.
        let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #if DEBUG && targetEnvironment(simulator)
        // A disposable saved-feed benchmark must never clear other simulator profiles.
        let skipCleanup = isTesting || LaunchBenchmark.active
        #else
        let skipCleanup = isTesting
        #endif
        let install = skipCleanup ? FreshInstall.Outcome.earlierInstall : FreshInstall.runForApp()
        _pendingInstall = State(initialValue: install == .unavailable)
        #if DEBUG && targetEnvironment(simulator)
        LaunchBenchmark.prepare()
        #endif
        LaunchLog.opened()
        if !skipCleanup { Task.detached(priority: .utility) { FarcasterLeftovers.clear() } }
        if !isTesting {
            PerfMetrics.shared.start()
            MetricKitBridge.shared.start()
            HitchMonitor.shared.start()
        }
        if install == .cleared { LaunchLog.record(.info, "Fresh install", "Cleared the sign-in an earlier install left") }
        if !isTesting { PerfMetrics.shared.launchPhase(.launchAppInitMs, since: initStarted) }
    }

    var body: some Scene {
        WindowGroup {
            if pendingInstall {
                // Never construct NetworkModel from an earlier install's keys. Retry after unlock
                // even if iOS keeps this same process alive.
                SplashScreen()
                    .task {
                        var delay = 1
                        while !Task.isCancelled {
                            if UIApplication.shared.isProtectedDataAvailable, FreshInstall.runForApp() != .unavailable {
                                pendingInstall = false
                                return
                            }
                            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                            delay = min(delay * 2, 5)
                        }
                    }
            } else {
                AppRoot()
            }
        }
    }
}

/// The splash state belongs to a view, not the App: an animated change to App state doesn't reach
/// the window's views, so the splash would vanish without fading. It stays false for as long as
/// the window lives, so returning from the background never replays the splash.
private struct AppRoot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSplash = true
    @State private var splashGone = false

    var body: some View {
        Composer(splashGone: splashGone)
            .measuresHomeBar()
            .overlay {
                if showSplash {
                    SplashScreen()
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.12)))
                        .allowsHitTesting(false)
                }
            }
            .statusBarHidden(showSplash)
            .task {
                PerfMetrics.shared.launchPhaseSinceLaunch(.launchRootMs)
                await Task.yield()
                withAnimation(.easeOut(duration: 0.2)) { showSplash = false } completion: { splashGone = true }
            }
            // For Debug's Launch Log: when the app left the screen and came back.
            .onChange(of: scenePhase) { old, phase in
                switch phase {
                case .background:
                    LaunchLog.record(.info, "Went to background")
                    LaunchLog.flush()
                case .inactive where old == .active:
                    LaunchLog.record(.info, "Went inactive")
                case .active:
                    LaunchLog.cameBack()
                    MinuteClock.shared.refresh()
                    // Notifications may have been turned on or off in iOS Settings meanwhile, or cleared.
                    Task { await PushCenter.shared.refreshAuthorization() }
                    PushCenter.shared.cameForward()
                default:
                    break
                }
            }
    }
}

/// Matches the system launch screen in Info.plist exactly, so the handoff between them is invisible.
private struct SplashScreen: View {
    var body: some View {
        ZStack {
            Color("SplashBackground")
            Image("SplashMark")
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct Composer: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    /// For the switcher cover's mark, which draws the network's dark mode picture on a dark screen.
    @Environment(\.colorScheme) private var colorScheme
    @State private var networks = NetworkModel()
    /// Add Network was chosen in the network menu.
    @State private var addingNetwork = false
    @State private var builds = BuildCheck()
    /// An alert shown during the splash would sit over it.
    let splashGone: Bool

    private func openLink(_ url: URL) {
        guard let target = networks.open(OwnScheme.plain(url)) else { return }
        // A browser's sign-in link asks over whatever is showing, and changes nothing under it.
        if case .browser(let link) = target {
            BrowserApprovalSheet.present(link, networks: networks, join: openLink)
            return
        }
        // On first run, GettingStarted is already SignInScreen; only present the sheet when a network is showing.
        guard target == .join, networks.selected != nil else {
            addingNetwork = false
            return
        }
        Task {
            // A member's card closes for it (`MemberCardHost`), and iOS shows nothing over a sheet that's leaving.
            for _ in 0..<40 where !addingNetwork && Self.somethingIsUp {
                try? await Task.sleep(for: .milliseconds(50))
            }
            // Taken, or dropped, meanwhile.
            if networks.linkWaits || networks.linkedPost != nil { addingNetwork = true }
        }
    }

    private static var somethingIsUp: Bool {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .contains { $0.windows.contains { $0.isKeyWindow && $0.rootViewController?.presentedViewController != nil } }
    }

    /// A link tapped in a post. An invite to a network the app can join opens Add Network here; iOS would hand the
    /// app's own link to Safari. Every other link goes where it always did.
    private func tapped(_ url: URL) -> OpenURLAction.Result {
        guard let invite = InviteLink(url) else { return .systemAction }
        let here = networks.memberships.first { $0.host == invite.host && $0.status == .approved }
        guard here != nil || FatlineAccount.shared?.serves(invite.host) == true else { return .systemAction }
        if invite.host == networks.selectedHost { networks.cardsClosed += 1 }
        openLink(url)
        if let here { networks.toast = "Already in \(here.title)" }
        return .handled
    }

    /// What the network reads restart on: another network, the app coming forward, or one joined or left.
    private struct NetworkPoll: Hashable {
        let host: String?
        let active: Bool
        let count: Int
        /// The first touch after five minutes without one (`Touches`).
        let returns: Int
    }

    /// What the live feed `"new"` WebSocket restarts on (`NetworkModel.keepFeedLive`).
    private struct FeedLiveKey: Hashable {
        let host: String?
        let active: Bool
        let live: Bool
    }

    /// The network showing says when its feed changes, and this build opens it.
    private var feedIsLive: Bool {
        guard let host = networks.selectedHost else { return false }
        return networks.lobbyLiveOn && !networks.turnedDown.contains(host)
    }

    /// What the app switcher's cover loads its mark again for.
    private struct SwitcherMark: Hashable {
        let host: String?
        let icon: String?
        let rule: ScreenshotRule?
    }

    /// The network the switcher's cover is for. One this build doesn't open isn't asked for its picture.
    private var covered: NetworkMembership? { networks.selected.flatMap { networks.turnedDown.contains($0.host) ? nil : $0 } }

    var body: some View {
        Group {
            if let membership = networks.selected, networks.turnedDown.contains(membership.host) {
                NetworkNotApproved(membership: membership) { addingNetwork = true }
                    .id(membership.host)
            } else if let membership = networks.selected {
                // Its own identity, so switching networks starts clean.
                NetworkHome(membership: membership) { addingNetwork = true }
                    .id(membership.host)
            } else {
                GettingStarted()
            }
        }
        .tint(FatlineStyle.accentText)
        // A network's feed counts as read only while the app is active with nothing over it.
        .onChange(of: scenePhase == .active && !addingNetwork, initial: true) { _, inFront in
            networks.appInFront = inFront
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                networks.flushPerf()
                networks.askToUpdateAgain()
                FatlineAccount.shared?.drop()
            }
        }
        // Signed out of a network: getting back in takes Face ID again.
        .onChange(of: networks.memberships.count) { before, now in
            if now < before { FatlineAccount.shared?.drop() }
        }
        .task(id: networks.selected.map { "\($0.host) \($0.oldPasskeysOff == true)" }) {
            guard let membership = networks.selected, !networks.turnedDown.contains(membership.host), PasskeySheet.canUseOwnSheet(membership.host) else { return }
            await OldPasskeyReports().update(membership) { try await networks.passkeys(on: membership.host) }
        }
        .fullScreenCover(isPresented: $addingNetwork) {
            SignInScreen { addingNetwork = false }
        }
        // A post's link, an invite's, or a browser's sign-in link: `fatline://open` or `fatline://join`
        // from its page, or its own address as a universal link.
        .onOpenURL(perform: openLink)
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // Its own task: a blip out of the front doesn't call it off.
            Task { await networks.checkApprovals() }
            await networks.saved.refresh(networks.memberships)
            // Keychain sync can arrive after first launch. Don't disturb a typed address.
            for delay in [2, 5, 15] {
                guard networks.memberships.isEmpty else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                await networks.saved.refresh(networks.memberships)
            }
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            if let url = activity.webpageURL { openLink(url) }
        }
        // Reads the network showing, and looks for news in the others, now and each minute while the
        // app is in front and was touched in the last five minutes; left alone, every five (`PollPace`).
        // Coming forward, or the first touch after that, starts it again, so it reads right away.
        .task(id: NetworkPoll(host: networks.selectedHost, active: scenePhase == .active, count: networks.memberships.count,
                              returns: Touches.shared.returns)) {
            guard scenePhase == .active, !networks.memberships.isEmpty else { return }
            #if DEBUG && targetEnvironment(simulator)
            guard !LaunchBenchmark.active else { return }
            #endif
            Touches.shared.cameForward()
            // A blip of `.inactive` (Control Center, a Face ID or passkey sheet) restarts this without the app
            // leaving: the first read waits out the minute since the last (`PollRestart`).
            let key = NetworkPoll(host: networks.selectedHost, active: true, count: networks.memberships.count,
                                  returns: Touches.shared.returns)
            let wait = PollRestart.feed.firstWait(key, now: .now, interval: NetworkModel.pollInterval)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            var checked = Date.distantPast
            while !Task.isCancelled {
                if PollPace.isDue(now: .now, touched: Touches.shared.last, checked: checked) {
                    // The network showing and the others at once: neither needs the other.
                    async let showing: Void = networks.refresh()
                    await networks.checkOthers()
                    await showing
                    checked = .now
                    PollRestart.feed.checked(key, at: checked)
                }
                try? await Task.sleep(for: .seconds(NetworkModel.pollInterval))
            }
        }
        .task(id: FeedLiveKey(host: networks.selectedHost, active: scenePhase == .active, live: feedIsLive)) {
            guard scenePhase == .active, feedIsLive else { return }
            await networks.keepFeedLive()
        }
        .onAppear { PushCenter.shared.attach(networks) }
        // A link that came while a first run was signing in to another network: Add Network takes it from here.
        .onChange(of: networks.selected == nil) { _, none in
            guard !none else { return }
            if networks.linkWaits { addingNetwork = true } else { networks.addNetworkClosed() }
        }
        // A tapped notification opens its network, over Sign in.
        .onChange(of: networks.notificationOpening) { _, opening in
            if opening != nil { addingNetwork = false }
        }
        // One this build doesn't open has nowhere to go, so its message shows over nothing.
        .onChange(of: networks.selectedHost) { _, host in
            if let host, networks.turnedDown.contains(host) { addingNetwork = false }
        }
        .task { await builds.runIfDue() }
        #if DEBUG
        .task {
            await networks.joinFromLaunch()
            WalkthroughShots.prepare(networks)
        }
        #endif
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else {
                if phase == .background {
                    AppLock.shared.lock()
                    PollRestart.feed.wentToBackground()
                    PollRestart.lobbyBar.wentToBackground()
                }
                // First, so it's up before iOS takes the switcher's picture.
                SwitcherCover.show(for: covered)
                // What was read goes now, rather than waiting out the minute.
                networks.reportSeenNow()
                return
            }
            SwitcherCover.hide()
            Task { await builds.runIfDue() }
        }
        .onChange(of: scenePhase == .active, initial: true) { _, active in LockWindow.update(active: active) }
        .onChange(of: AppLock.shared.coversApp) { LockWindow.update(active: scenePhase == .active) }
        .task(id: SwitcherMark(host: covered?.host, icon: covered?.icon(dark: colorScheme == .dark), rule: covered?.screenshotRule)) {
            await SwitcherCover.prepare(for: covered)
        }
        // One alert for both, as iOS shows one at a time: a network that refuses this build, or a newer build.
        .alert(networks.updateAsked != nil ? "Update Fatline" : builds.offered.map { "Fatline build \($0.build) is available" } ?? "",
               isPresented: Binding(
            get: { (networks.updateAsked != nil || builds.offered != nil) && splashGone },
            set: { if !$0 { networks.updateAsked = nil; builds.dismiss() } }
        )) {
            if let link = builds.offered?.link ?? BuildCheck.testFlight { Button("Open TestFlight") { openURL(link) } }
            Button("Later", role: .cancel) {}
        } message: {
            Text(verbatim: networks.updateAsked ?? "You have build \(builds.current).")
        }
        .environment(\.openURL, OpenURLAction(handler: tapped))
        // Last, so the covers and sheets above have them too. Activity's pinned row reads `builds`.
        .environment(networks)
        .environment(builds)
    }
}
