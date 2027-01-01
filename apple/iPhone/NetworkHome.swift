import PhotosUI
import SwiftUI
import UIKit

// A Fatline network on iPhone: its feed and Activity as the system's tabs, with the network's mark at
// the top left opening the network menu, which switches networks and opens Members and Settings, and
// Compose at the top right.

/// Where a network's feed or Activity has gone from its first screen.
enum NetworkRoute: Hashable {
    /// A post and its replies: the conversation's post, opened. `lit` is a reply the feed or a
    /// notification was about, shown in its stack and lit for a moment.
    case thread(NetworkPost, lit: String? = nil, source: ThreadOpenSource = .other)
    /// A thread opened at 0 ms from a push notification or quoted post before its post is in memory;
    /// `NetworkThreadView` renders a quiet shell while loading.
    case threadHash(String, lit: String? = nil, source: ThreadOpenSource)
    /// A reply on its own screen: what it answers above it, its replies under it. `answering` opens the
    /// card to answer it, as Reply on a reply in the feed does.
    case reply(NetworkPost, answering: Bool = false)
    /// The network's members, from the network menu.
    case members
    /// Everyone one of Activity's join rows names, newest first.
    case joined([NetworkJoin])
    /// The Lobby, from its bar on Home in iPhone Duo's split. Elsewhere it's the Chat tab.
    case lobby
    /// The network's chats, in iPhone Duo's split. Elsewhere they're the Chat tab.
    case chats
    /// One chat, by its ID, at one of its messages when a search found it.
    case chat(String, at: String? = nil)
    /// Saved from the drawer, or Search from the top right. In iPhone Duo's split they're tabs.
    case library(saved: Bool)
}

extension View {
    /// Where `NetworkRoute`s lead, for the feed's stack and Activity's. `open` goes on from a post's
    /// screen to another, in the same stack.
    func networkRoutes(open: @escaping (NetworkRoute) -> Void) -> some View {
        navigationDestination(for: NetworkRoute.self) { route in
            NetworkRouteView(route: route, open: open)
        }
        .modifier(QuoteOpener(open: open))
    }
}

/// A route's screen: pushed in a tab's stack, or first in iPhone Duo's detail column (`NetworkDetail`).
private struct NetworkRouteView: View {
    let route: NetworkRoute
    let open: (NetworkRoute) -> Void

    var body: some View {
        Group {
            switch route {
            case .thread(let post, let lit, let source):
                NetworkThreadView(post: post, lit: lit, source: source, open: open).tabBar().screenshotHiddenScreen()
            case .threadHash(let hash, let lit, let source):
                NetworkThreadView(hash: hash, lit: lit, source: source, open: open).tabBar().screenshotHiddenScreen()
            case .reply(let post, let answering):
                NetworkThreadView(post: post, opensReply: true, answering: answering, open: open).tabBar().screenshotHiddenScreen()
            case .members: NetworkMembersView().tabBar().screenshotHiddenScreen(forNames: true)
            case .joined(let joins): NetworkJoinedView(joins: joins).tabBar().screenshotHiddenScreen(forNames: true)
            case .lobby: NetworkLobbyView().tabBar().screenshotHiddenScreen()
            case .chats: ChatsView(open: open).behindChatLock().tabBar().screenshotHiddenScreen()
            case .chat(let id, let line): ChatView(id: id, start: line).behindChatLock().screenshotHiddenScreen()
            case .library(saved: true): LibraryRouteView(saved: true, open: open).tabBar().screenshotHiddenScreen()
            case .library(saved: false): LibraryRouteView(saved: false, open: open).tabBar().screenshotHiddenScreen()
            }
        }
        .modifier(QuoteOpener(open: open))
    }
}

/// A quoted post's card opens that post in the same stack: a post on its screen, a reply on its own.
private struct QuoteOpener: ViewModifier {
    let open: (NetworkRoute) -> Void
    @Environment(NetworkModel.self) private var model

    func body(content: Content) -> some View {
        content.environment(\.openQuote, EnvironmentAction(id: ObjectIdentifier(model)) { hash in
            // A post the feed has opens at once; one it doesn't pushes a 0 ms shell that loads in place.
            if let post = model.feedPost(hash), !post.deleted, !post.hidden {
                open(post.parent == nil ? .thread(post) : .reply(post))
                return
            }
            open(.threadHash(hash, source: .quote))
        })
    }
}

/// Where Settings has gone.
enum NetworkSettingsRoute: Hashable {
    case profile, passkeys, notifications, chats, muted, debug, checks, log, pushTest
}

/// A network's screens, or where it stands while the admin decides.
struct NetworkHome: View {
    let membership: NetworkMembership
    /// Starts joining another network, from the network menu.
    let addNetwork: () -> Void

    @Environment(NetworkModel.self) private var model
    /// For Activity's count: the pinned update row is one until Activity shows it. Nil in a preview.
    @Environment(BuildCheck.self) private var builds: BuildCheck?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.homeBarHeight) private var homeBar
    @State private var tab = FatlineTab.home
    @State private var path: [NetworkRoute] = []
    @State private var savedPath: [NetworkRoute] = []
    @State private var searchPath: [NetworkRoute] = []
    @State private var savedPosition = ScrollPosition()
    @State private var searchPosition = ScrollPosition()

    private var currentPath: [NetworkRoute] {
        switch tab {
        case .home: path
        case .activity: activityPath
        case .saved: savedPath
        case .search: searchPath
        case .chat: chatPath
        }
    }
    @State private var activityPath: [NetworkRoute] = []
    /// The Chat tab's stack, and whether the drawer is open.
    @State private var chatPath: [NetworkRoute] = []
    @State private var drawerOpen = false
    /// Where the feed and Activity are scrolled, so tapping the tab you're on can take it back to the top.
    /// `feedScroll` is a non-observed box so crossing the 900 pt mark mid-scroll triggers zero view updates.
    private final class FeedScrollFlag { var farDown = false }
    @State private var feedPosition = ScrollPosition()
    @State private var feedScroll = FeedScrollFlag()
    @State private var activityPosition = ScrollPosition()
    @State private var settingsPath: [NetworkSettingsRoute] = []
    @State private var composing = false
    @State private var showingSettings = false
    /// The Lobby's intro is due or open (`LobbyIntro`): the banner waits for it, as for Settings.
    @State private var lobbyIntroCovers = false
    /// The Fatline passkey for someone here since before it (`FatlineSetUp`).
    @State private var setUp = FatlineSetUp()
    /// Set Up is over everything, because the network requires it.
    @State private var setUpCovers = false
    @Namespace private var composeZoom
    /// The edge iPhone Duo's vertical bar is on, closed or open in landscape; nil on every other iPhone.
    /// There, Compose is an item in that bar.
    @State private var verticalBar: HorizontalEdge?
    /// Wider than tall and at least `FatlineStyle.splitMinHeight` tall: room for the feed beside a post.
    @State private var roomy = false
    /// Whether the tabs were last laid out split, which trails `split` a moment as the Duo closes (`folding`).
    @State private var shownSplit = false
    /// Half open, the fold across the screen, a vertical strip; nil open flat and closed.
    @State private var fold: CGRect?
    /// Compose opens on Story, from your face in the stories row.
    @State private var composingStory = false
    /// The screen Compose opened over, for "Attach this screen" on an @feedback post (ScreenDrawing).
    @State private var composeScreen: UIImage?
    /// Stories being watched, and whose, for the zoom back into their ring.
    @State private var watching: StoryWatch?
    @State private var watchingFID: UInt64 = 0
    @Namespace private var storyZoom
    /// Single hoisted dialog/alert host shared by every `NetworkPostRow` in this network's feed and threads.
    @State private var postRowDialogs = NetworkPostRowDialogs()
    /// Single hoisted `PictureViewer` host shared by every `CastPictures` in this network's feed, threads, and Activity.
    @State private var pictureViewer = PictureViewerHost()
    @Namespace private var pictureZoom

    private var approved: Bool { membership.status == .approved }
    /// What a screenshot may show: nothing hidden before the network lets you in, or for its admins.
    private var screenshotRule: ScreenshotRule { membership.screenshotRule }
    /// Saved and Search live on Home's stack, but neither they nor posts opened from them read the feed.
    private var libraryOpen: Bool {
        path.contains { route in
            if case .library = route { return true }
            return false
        }
    }

    private var feedInFront: Bool {
        approved && tab == .home && !drawerOpen && !libraryOpen && !showingSettings && !composing && !setUpCovers
    }

    private var perfScreen: PerfMetric? {
        guard approved, !showingSettings, !composing, !split else { return nil }
        if watching != nil { return .scrollStories }
        switch currentPath.last {
        case .thread, .threadHash, .reply: return .scrollThread
        case nil: return tab == .home ? .scrollHome : tab == .activity ? .scrollActivity : nil
        default: return nil
        }
    }

    /// Home is what's on screen: its tab, with nothing over it.
    private var homeInFront: Bool { tab == .home && !showingSettings && !composing && watching == nil }

    /// The feed itself, with nothing over it and no link, notification or unsent post about to open something.
    private var asksSetUp: Bool {
        homeInFront && approved && path.isEmpty && !drawerOpen && !lobbyIntroCovers && scenePhase == .active && model.appInFront
            && pictureViewer.target == nil && model.lastRead != nil && model.notificationsAsked(membership.host)
            && model.linkedPost == nil && model.linkedInvite == nil && model.linkedSignInHost == nil
            && model.notificationOpening == nil && !model.hasUnsent(for: membership.host)
    }

    /// Writing something, with a post that didn't go, or in the Lobby: Set Up waits, even where it's required.
    private var writesOrTalks: Bool {
        if case .reply = currentPath.last { return true }
        return composing || lobbyOnScreen || !model.writingReplies.isEmpty || model.hasUnsent(for: membership.host)
    }

    /// A post that didn't go waits for the composer here, and nothing is up that the composer would
    /// collide with.
    private var reopensUnsent: Bool {
        model.hasUnsent(for: membership.host) && !composing && !showingSettings && watching == nil
    }

    private struct ChatsKey: Hashable {
        let host: String?
        let runs: Bool
    }

    private struct LobbyBarKey: Hashable {
        let host: String?
        let runs: Bool
        /// The first touch after five minutes without one (`Touches`), which reads at once.
        let returns: Int
    }

    /// The Lobby's presence reads the room while Home's or Activity's tab is in front, whatever their stacks
    /// show, and not while the room is open. Drives the faces in the top bar (`LobbyFacesButton`), Chat's dot,
    /// the banner when people start talking (`LobbyTalkAlerts`) and, in iPhone Duo's split on networks
    /// without stories, the faces in the Lobby's circle (`NetworkLobbyButton`).
    private var lobbyBarRuns: Bool {
        approved && model.showsLobby && (tab == .home || tab == .activity) && scenePhase == .active
            && !path.contains(.lobby) && !activityPath.contains(.lobby)
    }

    /// The Lobby is on screen: the Chat tab, or on a stack in iPhone Duo's split. No banner there.
    private var lobbyOnScreen: Bool { tab == .chat && (!model.showsChats || chatPath.contains(.lobby)) || path.contains(.lobby) || activityPath.contains(.lobby) }

    /// Everyone in the Lobby but you, away included, while the network has one (`NetworkLobby.othersHere`).
    private var othersInLobby: [NetworkLobbyPerson] {
        model.showsLobby ? NetworkLobby.othersHere(model.lobby.here, you: model.ownFID) : []
    }

    /// Who's in the Lobby takes Home's and Activity's title while anyone else is in, and a tap opens the room.
    /// iPhone Duo's split keeps its titles: there the Lobby has its own button (`NetworkLobbyButton`).
    private var lobbyFaces: LobbyTitleFaces? {
        drawerTabs && approved ? LobbyTitleFaces(tap: openLobby) : nil
    }

    /// One read of the Lobby for who's in and the banner, without counting you there: every 30 seconds, and
    /// every five minutes once the app is left alone (`PollPace`). Back on Home or Activity, the first read
    /// waits out the rest of the 30 seconds since the last (`PollRestart`).
    private func lobbyBarPoll() async {
        guard lobbyBarRuns else { return }
        // A blip of `.inactive`, or closing the room, which was live, restarts this: the first read waits out
        // the rest of `barPoll` since the last (`PollRestart`). The first touch after a while reads at once.
        let key = LobbyBarKey(host: model.selectedHost, runs: true, returns: Touches.shared.returns)
        let interval = TimeInterval(NetworkLobby.barPoll.components.seconds)
        let wait = PollRestart.lobbyBar.firstWait(key, now: .now, interval: interval, lastRead: model.lobby.readAt)
        if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        var checked = Date.distantPast
        while !Task.isCancelled {
            if PollPace.isDue(now: .now, touched: Touches.shared.last, checked: checked) {
                await model.refreshLobby(here: false)
                checked = .now
                PollRestart.lobbyBar.checked(key, at: checked)
            }
            try? await Task.sleep(for: NetworkLobby.barPoll)
        }
    }

    private func openLinkedPost() async {
        guard approved, let link = model.linkedPost(in: membership.host) else { return }
        do {
            let post = try await model.linkedThread(link.hash)
            drawerOpen = false
            showingSettings = false
            composing = false
            tab = .home
            path = [.thread(post)]
            model.linkedPostOpened(link)
        } catch is CancellationError {
            return
        } catch {
            model.linkedPostOpened(link)
            model.toast = "That post isn’t here."
        }
    }

    /// What a notification's screen waits on: the network letting you in, for "You're in."
    private struct NotificationKey: Hashable {
        let opening: NetworkModel.NotificationOpening?
        let approved: Bool
    }

    /// A tapped notification's screen: a post with a reply lit, the feed, Activity, the admin pages, or the Lobby.
    private func openNotification() async {
        guard let opening = model.notificationOpening(in: membership.host) else { return }
        drawerOpen = false
        // A waiting request shows where it stands until the network lets you in.
        guard approved else {
            if opening.target == .feed { model.notificationOpened(opening) }
            return
        }
        showingSettings = false
        composing = false
        switch opening.target {
        case .thread(let hash, let lit):
            // Open at 0 ms: use the feed's post if we have it, or push a shell that loads in place.
            tab = .home
            if let kept = model.feedPost(hash) {
                path = [.thread(kept, lit: lit, source: .notification)]
            } else {
                path = [.threadHash(hash, lit: lit, source: .notification)]
            }
        case .feed:
            tab = .home
            path = []
        case .activity:
            tab = .activity
            activityPath = []
        case .manage:
            tab = .home
            if membership.isAdmin, let link = try? await model.adminLink() { openURL(link) }
        case .lobby:
            openLobby()
        case .chats:
            openChats()
        }
        model.notificationOpened(opening)
    }

    /// `tabsAndDrawer`, `following` and the covers here are one view in three parts: as one expression it took
    /// the compiler two seconds.
    var body: some View {
        following
            // This view lasts as long as its network shows, so the composer posts to the one it opened on.
            .sheet(isPresented: $composing, onDismiss: { composeScreen = nil }) {
                NetworkComposer(host: membership.host, story: composingStory, screen: composeScreen)
                    .tint(FatlineStyle.action)
                    .navigationTransition(.zoom(sourceID: ComposeZoom.id, in: composeZoom))
            }
            .fullScreenCover(item: $watching) { watch in
                StoryViewer(people: watch.people, host: membership.host, current: $watchingFID, hash: watch.hash)
                    .navigationTransition(.zoom(sourceID: watchingFID, in: storyZoom))
                    // A story is someone's face and words, so either rule leaves it out whole.
                    .screenshotHiddenScreen(forNames: true)
            }
            .fullScreenCover(item: $pictureViewer.target) { target in
                PictureViewer(urls: target.urls, thumbhashes: target.thumbhashes, index: $pictureViewer.index)
                    .navigationTransition(.zoom(sourceID: CastPictureZoomID(group: target.group, index: pictureViewer.index), in: pictureZoom))
            }
            // A reply's line opens the story it answers, where stories show.
            .environment(\.openStory, model.showsStories ? EnvironmentAction(id: membership.host) { reply in watchReplied(reply) } : nil)
            .environment(postRowDialogs)
            .environment(pictureViewer)
            .environment(\.pictureViewerZoom, pictureZoom)
            .modifier(PostRowDialogsModifier(dialogs: postRowDialogs))
            // Screens and sheets inside leave out what the network says.
            .environment(\.screenshotRule, screenshotRule)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
                model.screenshotTaken(screenshotRule)
            }
            #if DEBUG
            // `-FatlineWalkthrough YES`: the site's walkthrough video plays its shots here (WalkthroughShots).
            .task {
                await WalkthroughShots.play(.init(model: model, host: membership.host, select: { tab = $0 },
                                                  push: { route in if tab == .home { path.append(route) } else { activityPath.append(route) } },
                                                  back: { if tab == .home { path = [] } else { activityPath = [] } },
                                                  top: { tab = .home; backToTop(.home) }))
            }
            #endif
    }

    /// What the screen does as the network, the tabs and notifications change.
    private var following: some View {
        tabsAndDrawer
            .sheet(isPresented: $showingSettings) { settings }
            // After the first sign-in: iOS's notifications alert directly, with the level at Twice a day.
            .task(id: approved && homeInFront && !setUpCovers && !model.notificationsAsked(membership.host)) {
                guard approved, homeInFront, !setUpCovers, !model.notificationsAsked(membership.host) else { return }
                model.askedNotifications(membership.host)
                await PushCenter.shared.ask(for: membership.host)
            }
            .modifier(LobbyIntro(waits: setUp.isRequired(membership), covers: $lobbyIntroCovers))
            .modifier(FatlineSetUpAsk(membership: membership, setUp: setUp, clear: asksSetUp))
            .modifier(FatlineSetUpRequired(membership: membership, setUp: setUp, busy: writesOrTalks, covers: $setUpCovers))
            .onChange(of: feedInFront, initial: true) { _, inFront in model.feedShows(membership.host, inFront) }
            .onChange(of: perfScreen, initial: true) { _, screen in HitchMonitor.shared.details.screen = screen }
            .onDisappear {
                HitchMonitor.shared.details.screen = nil
                model.feedShows(membership.host, false)
            }
            // Chats stay read whatever shows, for their count; only the app going away stops them.
            .task(id: ChatsKey(host: model.selectedHost, runs: approved && model.showsChats && scenePhase == .active)) {
                if approved, model.showsChats, scenePhase == .active { await model.keepChatsFresh() }
            }
            .task(id: LobbyBarKey(host: model.selectedHost, runs: lobbyBarRuns, returns: Touches.shared.returns)) { await lobbyBarPoll() }
            // A post link opens its thread on Home, once this network has let you in.
            .task(id: approved ? model.linkedPost : nil) { await openLinkedPost() }
            // A tapped notification opens its screen here.
            .task(id: NotificationKey(opening: model.notificationOpening(in: membership.host), approved: approved)) { await openNotification() }
            // A post that didn't go, after its composer closed, opens the composer again with it, once nothing
            // else is up to collide with: it says why, and Post sends it again (`NetworkModel.takeUnsent`).
            .onChange(of: reopensUnsent, initial: true) { _, reopens in
                guard reopens else { return }
                Task {
                    // After a sheet that just closed has finished going.
                    try? await Task.sleep(for: .milliseconds(400))
                    guard reopensUnsent else { return }
                    composingStory = false
                    composeScreen = nil
                    composing = true
                }
            }
    }

    private var tabsAndDrawer: some View {
        Group {
            if drawerTabs {
                DrawerShell(open: $drawerOpen) {
                    NetworkDrawer(membership: membership, open: drawerOpen, actions: drawerActions)
                } content: { bottomInset in
                    tabsWithRow(keyboardUp: bottomInset > homeBar)
                }
            } else {
                tabs
            }
        }
        .onChange(of: tab) { drawerOpen = false }
        // iOS 27 requires the selection to be a tab that shows: Chat goes with the Lobby or the drawer, and Saved
        // and Search with iPhone Duo's split.
        .onChange(of: drawerTabList + (drawerTabs ? [] : [.saved, .search])) { _, _ in
            let showing: [FatlineTab] = drawerTabs ? drawerTabList : [.home, .activity, .saved, .search]
            if !showing.contains(tab) { tab = .home }
            if !drawerTabs { drawerOpen = false }
        }
        .tint(FatlineStyle.action)
        .onGeometryChange(for: Bool.self) { proxy in
            Self.roomForSplit(proxy.size, bottomInset: proxy.safeAreaInsets.bottom)
        } action: { roomy = $0 }
        .onGeometryChange(for: CGRect?.self) { proxy in Self.fold(in: proxy) } action: { fold = $0 }
        .environment(\.networkSplit, split)
        .onChange(of: split) { _, now in splitChanged(now) }
        // A picture, name, or @username opens that member's card. Your own card's Edit Profile opens Settings at Profile.
        .memberCards {
            settingsPath = [.profile]
            showingSettings = true
        }
        // iOS 27 requires the selection to be a tab that shows, and Activity goes if the network stops letting you in.
        .onChange(of: approved) { _, approved in
            if !approved {
                tab = .home
                if libraryOpen { path = [] }
                savedPath = []
                searchPath = []
                chatPath = []
            }
        }
        .environment(\.inlineLoopsCovered, composing || showingSettings || watching != nil || pictureViewer.target != nil)
        .overlay(alignment: .top) { BookmarkNotice() }
        // People talking in the Lobby: a banner at the top, at most hourly.
        .modifier(LobbyTalkAlerts(lobbyOnScreen: lobbyOnScreen, covered: showingSettings || composing || watching != nil
                                      || lobbyIntroCovers || setUpCovers, open: openLobby))
    }

    /// Activity's count: its news, and the pinned update row until Activity shows it.
    private var activityCount: Int { model.newActivityCount + (builds?.activityCount ?? 0) }

    /// Read the keyboard inset outside TabView. Remove the row and its space together so the
    /// Lobby field rests on the keyboard and the icons can't show through its glass.
    private func tabsWithRow(keyboardUp: Bool) -> some View {
        tabs
            .environment(\.drawerTabRoom, keyboardUp ? 0 : drawerTabRoom)
            .overlay(alignment: .bottom) {
                if !keyboardUp, drawerTabList.count > 1, currentPath.isEmpty {
                    VStack(alignment: .trailing, spacing: FatlineStyle.drawerNewPostGap) {
                        if showsNewPost {
                            DrawerNewPostButton(action: compose)
                                .matchedTransitionSource(id: ComposeZoom.id, in: composeZoom)
                                .accessibilityIdentifier("compose")
                                .demoTarget("compose", perform: compose)
                                .padding(.trailing, FatlineStyle.gutter)
                                // Over the row's paper, which reaches up behind it (BottomFade).
                                .zIndex(1)
                        }
                        DrawerTabRow(tabs: drawerTabList, current: tab, activityCount: activityCount,
                                     chatHere: othersInLobby.count, chatUnread: model.chats?.unread ?? 0) { picked in
                            selection.wrappedValue = picked
                        }
                    }
                }
            }
    }

    /// The tabs. Each keeps its own navigation, so coming back finds it as it was.
    private var tabs: some View {
        TabView(selection: selection) {
            Tab("Home", systemImage: "house", value: FatlineTab.home) {
                home
            }
            if approved {
                Tab("Activity", systemImage: "tray", value: FatlineTab.activity) {
                    activity
                }
                .badge(activityCount)
                if drawerTabs {
                    // Chat is the Lobby and chats, Saved is in the drawer and Search at the top right.
                    if showsChatTab {
                        Tab("Chat", systemImage: "bubble.left", value: FatlineTab.chat) {
                            chat
                        }
                    }
                } else {
                    Tab("Saved", systemImage: "bookmark", value: FatlineTab.saved) {
                        library(saved: true, routes: $savedPath, position: $savedPosition)
                    }
                    Tab("Search", systemImage: "magnifyingglass", value: FatlineTab.search) {
                        library(saved: false, routes: $searchPath, position: $searchPosition)
                    }
                }
            }
        }
        // Keep Activity's count and both library tabs in view while reading.
        .tabBarMinimizeBehavior(.never)
        // A sidebar on iPad, when the app gets there.
        .tabViewStyle(.sidebarAdaptable)
    }

    /// The drawer and the app's own tab row, everywhere but iPhone Duo's split, which keeps the system's four
    /// tabs beside the open post.
    private var drawerTabs: Bool { !split }

    /// New post floats over Home's feed, and nowhere else.
    private var showsNewPost: Bool { drawerTabs && approved && tab == .home && path.isEmpty }

    /// What the row and New post cover at the bottom, while they show.
    private var drawerTabRoom: CGFloat {
        guard drawerTabs, drawerTabList.count > 1 else { return 0 }
        return FatlineStyle.drawerTabRow + (showsNewPost ? FatlineStyle.drawerNewPostGap + FatlineStyle.drawerNewPost : 0)
    }

    /// The drawer's tab row: Home, then Activity and Chat once the network has let you in, Chat while it has the Lobby or chats.
    private var drawerTabList: [FatlineTab] {
        guard approved else { return [.home] }
        return showsChatTab ? [.home, .activity, .chat] : [.home, .activity]
    }

    /// What the drawer's rows and buttons do: each closes the drawer, then opens its screen on Home's stack or
    /// its sheet, as the network menu did.
    private var drawerActions: DrawerActions {
        let then: (@escaping () -> Void) -> () -> Void = { action in
            {
                drawerOpen = false
                action()
            }
        }
        let onHome: (NetworkRoute) -> () -> Void = { route in
            then {
                tab = .home
                openHome(route)
            }
        }
        return DrawerActions(
            close: { drawerOpen = false },
            addNetwork: then(addNetwork),
            signIn: { host in
                drawerOpen = false
                model.requestSignIn(host)
                addNetwork()
            },
            openSaved: onHome(.library(saved: true)),
            openMembers: approved ? onHome(.members) : nil,
            openSettings: then({ showingSettings = true }))
    }

    /// The Chat tab: the Lobby's row over your chats, first on their own stack, with the mark in the bar and no Search.
    private var chat: some View {
        NavigationStack(path: $chatPath) {
            Group {
                // A network without chats has the Lobby alone.
                if model.showsChats { ChatsView(open: { chatPath.append($0) }).behindChatLock() } else { NetworkLobbyView(inTab: true) }
            }
                .screenshotHiddenScreen()
                .drawerTabRoom()
                .toolbar { bar(search: false, open: { chatPath.append($0) }) }
                .networkRoutes { chatPath.append($0) }
        }
        .background { screenshotCard }
        .homeBarGuard()
        .tabBar()
    }

    /// The tab bar's choice. Tapping the tab you're on sets it again, unchanged, which takes that tab back up.
    private var selection: Binding<FatlineTab> {
        Binding(get: { tab }, set: { picked in
            if picked == tab { backToTop(picked) }
            tab = picked
        })
    }

    /// The tab you're on, tapped again: a post open goes back to the tab's first screen, as on X, and
    /// that screen goes to its top, stories and all. Scrolled far down a `LazyVStack`, animating from
    /// the bottom lays out every row on the way up (1–3 s), so jump near the top first and animate the
    /// last stretch smoothly.
    private func backToTop(_ tab: FatlineTab) {
        let animation: Animation? = Platform.reduceMotion ? nil : .default
        switch tab {
        case .home:
            // Split, the post stays open beside the feed, and only the feed goes up.
            guard split || path.isEmpty else { path = []; return }
            if feedScroll.farDown, let animation {
                feedPosition.scrollTo(y: 400)
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(animation) { feedPosition.scrollTo(edge: .top) }
                }
            } else {
                withAnimation(animation) { feedPosition.scrollTo(edge: .top) }
            }
        case .activity:
            guard split || activityPath.isEmpty else { activityPath = []; return }
            withAnimation(animation) { activityPosition.scrollTo(edge: .top) }
        case .saved:
            if savedPath.isEmpty { savedPosition.scrollTo(edge: .top) } else { savedPath = [] }
        case .search:
            if searchPath.isEmpty { searchPosition.scrollTo(edge: .top) } else { searchPath = [] }
        case .chat:
            chatPath = []
        }
    }

    private var home: some View {
        Group {
            if split {
                splitView(path: $path) {
                    homeRoot.modifier(QuoteOpener(open: openHome))
                }
            } else {
                NavigationStack(path: folding ? .constant([]) : $path) {
                    homeRoot
                        .onVerticalBarChange { verticalBar = $0 }
                        .networkRoutes { path.append($0) }
                }
            }
        }
        .background { screenshotCard }
        .homeBarGuard()
        .tabBar()
    }

    /// Home's first screen: the feed, or where your request to join stands.
    private var homeRoot: some View {
        Group {
            switch membership.status {
            case .approved:
                feed.screenshotHiddenScreen()
            case .pending:
                NetworkStatusView(status: .pending, host: membership.host, button: "Check again") {
                    Platform.haptic(.tap)
                    Task { await model.checkAgain(membership.host) }
                }
            case .refused:
                NetworkStatusView(status: .refused, host: membership.host, removed: membership.removed, button: "Remove from this iPhone") {
                    model.forget(membership.host)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .foregroundStyle(FatlineStyle.ink)
        
        .drawerTabRoom()
        // Small and centered, as in Messages. The network is the mark beside it.
        .networkTitle("Home", faces: lobbyFaces)
        .toolbar { bar(open: openHome) }
    }

    @ViewBuilder private func library(saved: Bool, routes: Binding<[NetworkRoute]>, position: Binding<ScrollPosition>) -> some View {
        let push: (NetworkRoute) -> Void = { route in
            if split { routes.wrappedValue = [route] } else { routes.wrappedValue.append(route) }
        }
        let content = NetworkLibrary(savedOnly: saved, host: membership.host, position: position) { post in
            if let root = post.root ?? post.parent {
                push(.threadHash(root, lit: post.hash, source: .other))
            } else { push(.thread(post)) }
        }
        .id(membership.host)
        
        .screenshotHiddenScreen()
        .toolbar { bar(open: push) }
        Group {
            if split {
                splitView(path: routes) { content.modifier(QuoteOpener(open: push)) }
            } else {
                NavigationStack(path: folding ? .constant([]) : routes) {
                    content.onVerticalBarChange { verticalBar = $0 }.networkRoutes(open: push)
                }
            }
        }
        .background { screenshotCard }
        .homeBarGuard()
        .tabBar()
    }

    private var activity: some View {
        Group {
            if split {
                splitView(path: $activityPath) {
                    activityRoot.modifier(QuoteOpener(open: openActivity))
                }
            } else {
                NavigationStack(path: folding ? .constant([]) : $activityPath) {
                    activityRoot
                        .onVerticalBarChange { verticalBar = $0 }
                        .networkRoutes { activityPath.append($0) }
                }
            }
        }
        .background { screenshotCard }
        .homeBarGuard()
        .tabBar()
    }

    private var activityRoot: some View {
        NetworkActivityView(membership: membership, showing: tab == .activity, position: $activityPosition,
                            open: { post in
                                if post.isStory { watchYours(post); return }
                                HitchMonitor.shared.details.tapped(.activity)
                                openActivity(.thread(post, source: .activity))
                            },
                            openJoined: { openActivity(.joined($0)) },
                            lobbyFaces: lobbyFaces)
            .drawerTabRoom()
            .toolbar { bar(open: openActivity) }
    }

    /// iPhone Duo open: the feed in a leading column that stays put, and what it opens beside it, as Mail
    /// shows its list and a message. Only where the screen is wide and tall (`FatlineStyle.splitMinHeight`),
    /// so no other iPhone, on its side or not, changes.
    private var split: Bool { sizeClass == .regular && roomy }

    /// The Duo just closed with a post open beside the feed. The stack that takes over starts at the feed,
    /// and the post goes back on it, unanimated, once the screen has settled: built with the post already
    /// on it mid-fold, iOS 27.2 leaves the vertical bar without Back or the post's •••.
    private var folding: Bool { !split && shownSplit }

    /// Whether the space is wide and tall enough to split. What the keyboard covers counts as room: without it,
    /// typing in Search or a reply ended the split, and with it the Search tab.
    nonisolated static func roomForSplit(_ size: CGSize, bottomInset: CGFloat) -> Bool {
        let height = size.height + bottomInset
        return size.width > height && height >= FatlineStyle.splitMinHeight
    }

    /// Half open, the fold, where it runs top to bottom across the space; nil open flat, closed, and before iOS 27.1.
    nonisolated private static func fold(in proxy: GeometryProxy) -> CGRect? {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return nil }
        let fold = proxy.reservedRegions(kind: .division).first { $0.isActive && $0.frame.height > $0.frame.width }
        guard let frame = fold?.frame, frame.minX > 0, frame.maxX < proxy.size.width else { return nil }
        return frame
        #else
        return nil
        #endif
    }

    private func splitChanged(_ now: Bool) {
        if now {
            shownSplit = true
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: FatlineStyle.foldSettle)
            guard !split else { return }
            var unanimated = Transaction()
            unanimated.disablesAnimations = true
            withTransaction(unanimated) { shownSplit = false }
        }
    }

    /// A tab's first screen in the leading column, and `NetworkDetail` beside it. The column can't be
    /// hidden, so there's no sidebar button.
    private func splitView<Root: View>(path: Binding<[NetworkRoute]>, @ViewBuilder root: () -> Root) -> some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            // Half open, the column ends where the fold starts, so nothing in it (its bar's glass included) touches
            // the fold; the detail starts past it, and the fold divides the two.
            root()
                .overlay(alignment: .trailing) { if fold == nil { ColumnRule() } }
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: fold?.minX ?? FatlineStyle.splitColumnMin,
                                                ideal: fold?.minX ?? FatlineStyle.splitColumnIdeal,
                                                max: fold?.minX ?? FatlineStyle.splitColumnMax)
        } detail: {
            NetworkDetail(path: path, verticalBar: { verticalBar = $0 })
                .modifier(ClearOfFold())
        }
        .navigationSplitViewStyle(.balanced)
    }

    /// Opens from Home's first screen: over the feed, or split, beside it in place of what was open there.
    private func openHome(_ route: NetworkRoute) {
        if split { path = [route] } else { path.append(route) }
    }

    /// Opens from Activity, as `openHome` does.
    private func openActivity(_ route: NetworkRoute) {
        if split { activityPath = [route] } else { activityPath.append(route) }
    }

    /// The Lobby: the Chat tab, or on Home's stack in iPhone Duo's split.
    private func openLobby() {
        drawerOpen = false
        if drawerTabs {
            tab = .chat
            chatPath = model.showsChats ? [.lobby] : []
            return
        }
        tab = .home
        if path.last != .lobby { openHome(.lobby) }
    }

    /// The list of chats, the newest first: the Chat tab, or on Home's stack in iPhone Duo's split.
    private func openChats() {
        drawerOpen = false
        if drawerTabs {
            tab = .chat
            chatPath = []
            return
        }
        tab = .home
        if path.last != .chats { openHome(.chats) }
    }

    /// The Chat tab shows for the Lobby, chats, or both.
    private var showsChatTab: Bool { model.showsLobby || model.showsChats }

    /// The thread open beside the feed, whose stack is lit there.
    private var litThread: String? {
        guard split else { return nil }
        switch path.first {
        case .thread(let post, _, _): return post.hash.lowercased()
        case .threadHash(let hash, _, _): return hash.lowercased()
        default: return nil
        }
    }

    /// What a screenshot shows of a network that leaves its screens out. Behind a tab's stack, the
    /// nearest place under its screens that has no background of its own (ScreenshotHiding).
    @ViewBuilder private var screenshotCard: some View {
        if screenshotRule == .posts { ScreenshotCard(membership: membership) }
    }

    /// Settings, from the network menu, as a sheet with its own navigation.
    private var settings: some View {
        NavigationStack(path: $settingsPath) {
            SettingsSheet {
                NetworkSettingsView(membership: membership) { settingsPath.append($0) }
            }
            .navigationDestination(for: NetworkSettingsRoute.self) { route in
                switch route {
                case .profile: NetworkProfileView()
                case .passkeys: NetworkPasskeysView(membership: membership)
                case .notifications: NetworkNotificationsView(membership: membership)
                case .muted: NetworkMutedView()
                case .chats: ChatSettingsView()
                case .debug:
                    DebugView(scope: membership.host, forgetNetworks: { model.forgetEverything() }) { next in
                        switch next {
                        case .checks: settingsPath.append(.checks)
                        case .log: settingsPath.append(.log)
                        case .pushTest: settingsPath.append(.pushTest)
                        }
                    }
                case .checks: ChecksView(host: membership.host, model: model)
                case .pushTest: PushTestView(host: membership.host, model: model)
                case .log: LaunchLogView(place: membership.title, scope: membership.host)
                }
            }
        }
        // Members open their cards here, over Settings. Your own card's Edit Profile goes on to Profile.
        .memberCards { settingsPath.append(.profile) }
        .tint(FatlineStyle.action)
    }

    /// The mark at the top left of both tabs, opening the network menu, whose Members `open` pushes on that
    /// tab, and the Lobby and Compose across from it. `search` false leaves Search off, as the Lobby's tab
    /// does.
    @ToolbarContentBuilder private func bar(search: Bool = true, open: @escaping (NetworkRoute) -> Void) -> some ToolbarContent {
        FeedBar(name: approved ? membership.title : membership.host, label: menuLabel,
                addNetwork: addNetwork, openSettings: { showingSettings = true },
                openMembers: approved ? { open(.members) } : nil,
                openDrawer: drawerTabs ? { drawerOpen = true } : nil) {
            if approved {
                NetworkMark(name: membership.title, icon: membership.icon, iconDark: membership.iconDark, size: FatlineStyle.toolbarMark, dot: model.othersHaveNews)
            } else {
                NetworkWaitingMark(size: FatlineStyle.toolbarMark)
                    .unreadDot(model.othersHaveNews, inset: -3) // layout-ok: the dot sits over the mark's corner, as on a network's mark
            }
        }
        if approved {
            // The Lobby: its own glass circle, apart from Compose's.
            // Outside iPhone Duo's split the Lobby is the Chat tab instead.
            if model.showsLobby, !drawerTabs {
                ToolbarItem(placement: .topBarTrailing) {
                    NetworkLobbyButton { open(.lobby) }
                        .demoTarget("lobby")
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            if model.showsChats, !drawerTabs {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Chats", systemImage: "lock.shield") { open(.chats) }
                        .accessibilityIdentifier("chats")
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
            }
            // The drawer and tabs: Search at the top right, opening on the tab you're on.
            // New post floats over Home instead (`DrawerNewPostButton`).
            if drawerTabs {
                if search {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Search", systemImage: "magnifyingglass") {
                            Platform.haptic(.tap)
                            open(.library(saved: false))
                        }
                        .accessibilityIdentifier("search")
                    }
                }
            // iPhone Duo's split: four tabs fill the bottom bar, so Compose is at the top right.
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Compose", systemImage: "square.and.pencil", action: compose)
                        .accessibilityIdentifier("compose")
                        .demoTarget("compose", perform: compose)
                }
                .matchedTransitionSource(id: ComposeZoom.id, in: composeZoom)
            }
        }
    }

    /// Opens the composer on Post, from the circle or the vertical bar's item.
    private func compose() {
        Platform.haptic(.tap)
        composingStory = false
        composeScreen = model.feedback && membership.host == model.selectedHost ? ScreenDrawing.now() : nil
        composing = true
    }

    private var menuLabel: String {
        "\(approved ? membership.label : membership.host). \(approved ? "Networks, Members and Settings" : "Networks and Settings")" + (model.othersHaveNews ? ", news in another network" : "")
    }

    private var feed: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                NetworkFeedHeader(membership: membership, approved: approved, setUp: setUp, storyZoom: storyZoom, addNetwork: addNetwork,
                                  watch: watch, addStory: addStory)
                NetworkFeedRows(openThread: { post, lit in
                    HitchMonitor.shared.details.tapped(.home)
                    openHome(.thread(post, lit: lit, source: .home))
                },
                                answerReply: { reply in openHome(.reply(reply, answering: true)) },
                                lit: litThread)
            }
        }
        .scrollPosition($feedPosition)
        .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y + $0.contentInsets.top > 900 } action: { _, far in
            feedScroll.farDown = far
        }
        // Stays under the title until the problem clears.
        .safeAreaInset(edge: .top, spacing: 0) {
            NetworkFeedProblemInset()
        }
        .overlay {
            if model.posts.isEmpty {
                Text(emptyMessage)
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, FatlineStyle.gutter)
                    .allowsHitTesting(false)
            }
        }
        .refreshable { await model.refresh() }
        .onAppear {
            if !model.posts.isEmpty {
                // The kept feed's first rows are laid out; what's left of the launch is drawing them.
                PerfMetrics.shared.launchPhaseSinceLaunch(.launchFeedAppearMs)
                PerfMetrics.shared.recordColdLaunchOnce(fromKept: model.lastRead == nil)
            }
        }
    }

    /// Watches from `fid`: your own or an already-seen person alone, or through everyone else with unseen stories.
    private func watch(_ fid: UInt64) {
        let people = NetworkStories.watching(fid, in: model.storyRow, you: model.ownFID)
        guard !people.isEmpty else { return }
        watchingFID = fid
        watching = StoryWatch(people: people, start: fid)
    }

    /// A like on your story, from Activity: the story while it's live.
    private func watchYours(_ story: NetworkPost) {
        guard let yours = model.yourStories, yours.stories.contains(where: { $0.hash.lowercased() == story.hash.lowercased() }) else {
            model.storyEnded("That story has ended.")
            return
        }
        watchingFID = yours.fid
        watching = StoryWatch(people: [yours], start: yours.fid, hash: story.hash)
    }

    /// The story a reply answers, from its line in the feed: that person's stories from it, while it's
    /// live. Once it's gone, the line says so.
    private func watchReplied(_ reply: NetworkPost.StoryReply) {
        let hash = reply.hash.lowercased()
        guard let person = model.storyRow.first(where: { $0.fid == reply.fid }),
              person.stories.contains(where: { $0.hash.lowercased() == hash }) else {
            model.storyEnded("\(model.handle(for: reply.fid))’s story has ended")
            return
        }
        watchingFID = person.fid
        watching = StoryWatch(people: [person], start: person.fid, hash: reply.hash)
    }

    private func addStory() {
        composingStory = true
        composing = true
    }

    private var emptyMessage: String {
        if model.problem != nil { return "Couldn’t load this network. Pull down to try again." }
        if model.lastRead == nil { return "Loading…" }
        return "No posts yet"
    }
}

extension View {
    /// A network screen's title, small and centered as `fatlineTitle` sets it. The network's
    /// confirmations, such as Reply sent, take its place for a moment, as on X.
    /// With `faces`, who's in the Lobby takes its place while anyone is.
    func networkTitle(_ text: String, faces: LobbyTitleFaces? = nil) -> some View {
        modifier(NetworkTitled(text: text, faces: faces))
    }
}

/// How a screen's title shows who's in the Lobby (`LobbyFacesButton`).
struct LobbyTitleFaces {
    /// Your face too, last, as in the room itself.
    var withYou = false
    let tap: () -> Void
}

private struct NetworkTitled: ViewModifier {
    let text: String
    let faces: LobbyTitleFaces?
    /// The middle of the screen's own column, which is the bar's.
    @State private var middle: CGFloat?

    func body(content: Content) -> some View {
        content
            .navigationTitle(text)
            .navigationBarTitleDisplayMode(.inline)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { middle = $0 }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    NetworkTitle(text: text, faces: faces, middle: middle)
                }
                .sharedBackgroundVisibility(.hidden)
            }
    }
}

/// Feed header above the thread stacks, isolated so stories and pending updates don't re-diff the rows.
private struct NetworkFeedHeader: View {
    let membership: NetworkMembership
    let approved: Bool
    let setUp: FatlineSetUp
    let storyZoom: Namespace.ID
    let addNetwork: () -> Void
    let watch: (UInt64) -> Void
    let addStory: () -> Void
    @Environment(NetworkModel.self) private var model

    var body: some View {
        let stories = model.storyRow
        // Always, on a network that takes stories, so your + is there to share one.
        if approved && model.showsStories {
            NetworkStoriesRow(people: stories, you: model.ownFID, host: membership.host, zoom: storyZoom,
                              watch: watch, add: addStory)
        }
        FeedRule()
        if setUp.asked, setUp.isDue(membership) {
            FatlineSetUpRow(setUp: setUp) { Task { await setUp.run(membership.host, model: model) } }
            FeedRule()
        }
        if approved, model.saved.showHint {
            let count = model.saved.suggestions(model.memberships).count
            if count > 0 {
                HStack(spacing: FatlineStyle.itemGap) {
                    Text(count == 1 ? "1 saved network" : "\(count) saved networks")
                        .font(FatlineStyle.bodyStrong)
                    Spacer(minLength: 0)
                    Button("View", action: addNetwork)
                    Button { model.saved.showHint = false } label: {
                        Image(systemName: "xmark")
                            .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                    }.accessibilityLabel("Dismiss")
                }
                .padding(.leading, FatlineStyle.gutter)
                .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.vertical, FatlineStyle.rowPadding)
                FeedRule()
            }
        }
        // Pending photo posts, shown as the composer closes.
        ForEach(model.pendingPosts(for: membership.host)) { pending in
            PendingPhotoRow(pending: pending,
                            avatarURL: model.you?.avatar.flatMap { FeedCast.networkMediaURL($0, host: membership.host) },
                            handle: model.you?.username ?? "you",
                            retry: { model.retryPending(pending.id) },
                            delete: { model.deletePending(pending.id) })
            FeedRule()
        }
    }
}

/// The feed's thread stacks, isolated so it only observes `model.threads` (not lobby, stories, or loading).
private struct NetworkFeedRows: View {
    let openThread: (NetworkPost, String?) -> Void
    let answerReply: (NetworkPost) -> Void
    /// The thread open beside the feed in iPhone Duo's split, lowercased; its stack is lit.
    var lit: String?
    @Environment(NetworkModel.self) private var model

    var body: some View {
        let threads = model.threads
        let lastID = threads.last?.id
        // One conversation a stack (docs/NETWORK.md, Conversations in the feed). Who joined is in Activity.
        ForEach(threads) { thread in
            NetworkFeedStack(thread: thread, open: { lit in openThread(thread.post, lit) },
                             answer: answerReply)
                .environment(\.fatlineRowLit, lit != nil && thread.post.hash.lowercased() == lit)
                .demoTarget("thread.\(thread.post.hash.lowercased())") { openThread(thread.post, nil) }
                .transition(.fatlineFold)
                .onAppear { model.prefetchFeedImages(afterThreadID: thread.id) }
            if thread.id != lastID { FeedRule().transition(.fatlineFold) }
        }
    }
}

/// Top problem banner, isolated so `model.loading` toggling on minute polls doesn't invalidate `NetworkHome.body`.
private struct NetworkFeedProblemInset: View {
    @Environment(NetworkModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            if let problem = model.problem, !model.posts.isEmpty {
                FeedProblemBanner(message: problem, lastRead: model.feedReadAt, ends: model.problemEnds, checking: model.loading) {
                    Platform.haptic(.tap)
                    Task { await model.refresh() }
                }
                FatlineDivider()
            }
        }
        .background(FatlineStyle.paper)
    }
}

/// The title, and over it the network's latest confirmation, which the model clears after a couple of
/// seconds. The title fades out as the toast fades in, and back as it goes. The toast fades out in
/// place rather than being taken away, so a screen that changes while it goes can't leave it behind.
///
/// It takes all the room the bar has between its buttons and centers both on the screen itself. Sized to what
/// it holds, the item would grow to the toast's capsule and keep that width after, since the toast stays;
/// beside two buttons that's too wide for the bar to center, so the toast, and the title after it until the
/// app closed, would sit against the mark.
///
/// On Home, Activity and the Lobby, the faces of who's in the Lobby take the title's place while anyone is.
/// With nobody in, the title is back.
private struct NetworkTitle: View {
    let text: String
    var faces: LobbyTitleFaces?
    /// The screen's middle, where both go.
    var middle: CGFloat?
    @Environment(NetworkModel.self) private var model
    /// The last toast, which stays to fade out.
    @State private var last: String?

    var body: some View {
        let shown = model.toast
        let people = inLobby
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            OnScreenMiddle(middle: middle.map { $0 - frame.minX }) {
                // One place in the layout for both, so they cross-fade on the middle.
                ZStack {
                    if let faces, !people.isEmpty {
                        LobbyFacesButton(people: people, tap: faces.tap)
                            .transition(.opacity)
                    } else {
                        title.transition(.opacity)
                    }
                }
                    .opacity(shown == nil ? 1 : 0)
                    .animation(shown == nil ? .easeOut(duration: 0.18) : .snappy(duration: 0.28), value: shown == nil)
                if let text = shown ?? last {
                    NetworkToastView(text: text, symbol: model.toastSymbol ?? "checkmark.circle.fill")
                        .toastPresence(shown != nil, from: .top)
                        .transition(Platform.reduceMotion ? .opacity : .toast(from: .top))
                }
            }
        }
        // The bar sizes its item to what it asks for, so it asks for more than any bar has, and gets the room
        // between the buttons. It asks for a button's height too: with none, the item is 10 points tall, and
        // only a strip through the middle takes a tap.
        .frame(idealWidth: 2000, idealHeight: FatlineStyle.buttonHitHeight)
        .animation(.snappy(duration: 0.28), value: shown ?? last)
        .animation(Platform.reduceMotion ? nil : .snappy, value: people.map(\.fid))
        .onChange(of: shown, initial: true) { _, new in
            if let new { last = new }
        }
    }

    /// Who shows in the title's place: nobody on a screen without faces, or a network without a Lobby.
    private var inLobby: [NetworkLobbyPerson] {
        guard let faces, model.showsLobby else { return [] }
        return NetworkLobby.barFaces(model.lobby.here, you: model.ownFID, withYou: faces.withYou)
    }

    private var title: some View {
        Text(verbatim: text)
            .font(.headline)
            .foregroundStyle(FatlineStyle.ink)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Lays each view over the others, centered on `middle`, a point along its own width, and moved only
/// as far as it takes to stay inside: the bar's title and toast, on the screen's middle while they fit
/// between the bar's buttons, and beside them when they don't. A view wider than the room is cut short.
private struct OnScreenMiddle: Layout {
    /// Nil centers on the layout's own middle.
    let middle: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
            let width = min(size.width, bounds.width)
            let x = min(max((middle ?? bounds.width / 2) - width / 2, 0), bounds.width - width)
            subview.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: width, height: size.height))
        }
    }
}

/// A network's confirmation, such as Reply sent: a glass capsule as tall as the bar's buttons, with a
/// check, where the title was.
private struct NetworkToastView: View {
    let text: String
    let symbol: String

    var body: some View {
        HStack(spacing: FatlineStyle.itemGap) {
            Image(systemName: symbol)
                .font(FatlineStyle.bigGlyph)
                .foregroundStyle(FatlineStyle.action)
                .accessibilityHidden(true)
            Text(text)
                .font(FatlineStyle.bodyStrong)
                .foregroundStyle(FatlineStyle.ink)
                .lineLimit(1)
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .frame(height: FatlineStyle.buttonHitHeight)
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("network-toast")
    }
}

/// Single hoisted dialog/alert host shared by every `NetworkPostRow` in `NetworkHome` (feed + thread),
/// replacing 4 per-row presentation modifiers (2 `.confirmationDialog` + 2 `.alert`) inside `LazyVStack`.
@MainActor
@Observable
final class NetworkPostRowDialogs {
    struct Problem: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    var deleteTarget: NetworkPost?
    var muteTarget: (fid: UInt64, handle: String)?
    var reportTarget: NetworkPost?
    var reportNote = ""
    var problem: Problem?
    /// Hashes currently being deleted so their row dims while `model.delete` is in flight.
    /// Cleared in the `Task` completion right after `model.delete` returns.
    private(set) var deletingHashes: Set<String> = []

    func isDeleting(_ hash: String) -> Bool {
        deletingHashes.contains(hash)
    }

    func confirmDelete(_ post: NetworkPost) {
        deleteTarget = post
    }

    func confirmMute(fid: UInt64, handle: String) {
        muteTarget = (fid, handle)
    }

    func startReport(_ post: NetworkPost) {
        reportNote = ""
        reportTarget = post
    }

    func performDelete(in model: NetworkModel) {
        guard let post = deleteTarget else { return }
        deleteTarget = nil
        deletingHashes.insert(post.hash)
        Task {
            await attempt("Couldn’t delete the post") { try await model.delete(post) }
            deletingHashes.remove(post.hash)
        }
    }

    func performMute(in model: NetworkModel) {
        guard let target = muteTarget else { return }
        muteTarget = nil
        Task {
            await attempt("Couldn’t mute \(target.handle)") { try await model.setMuted(target.fid, true) }
        }
    }

    func performReport(in model: NetworkModel) {
        guard let post = reportTarget else { return }
        reportTarget = nil
        let note = String(reportNote.trimmingCharacters(in: .whitespacesAndNewlines).prefix(NetworkMessages.maxReportCharacters))
        Task {
            await attempt("Couldn’t report the post") { try await model.report(post, note: note) }
        }
    }

    private func attempt(_ title: String, _ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            Platform.haptic(.problem)
            problem = Problem(title: title, message: error.localizedDescription)
        }
    }
}

struct PostRowDialogsModifier: ViewModifier {
    @Bindable var dialogs: NetworkPostRowDialogs
    @Environment(NetworkModel.self) private var model

    func body(content: Content) -> some View {
        content
            .muteConfirmation(
                dialogs.muteTarget?.handle ?? "",
                isPresented: Binding(get: { dialogs.muteTarget != nil }, set: { if !$0 { dialogs.muteTarget = nil } }),
                mute: { dialogs.performMute(in: model) }
            )
            .confirmationDialog(
                "Delete this post?",
                isPresented: Binding(get: { dialogs.deleteTarget != nil }, set: { if !$0 { dialogs.deleteTarget = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) { dialogs.performDelete(in: model) }
            } message: {
                Text((dialogs.deleteTarget?.replies ?? 0) > 0
                     ? "Its replies stay, under “This post was deleted.”"
                     : "It’s removed for everyone in this network.")
            }
            .alert(
                "Report this post?",
                isPresented: Binding(get: { dialogs.reportTarget != nil }, set: { if !$0 { dialogs.reportTarget = nil } })
            ) {
                TextField("Note", text: $dialogs.reportNote, prompt: Text("Optional note"))
                Button("Cancel", role: .cancel) { dialogs.reportTarget = nil }
                Button("Report") { dialogs.performReport(in: model) }
            } message: {
                Text("The admin of \(model.selected?.title ?? "this network") will see it.")
            }
            .alert(
                dialogs.problem?.title ?? "",
                isPresented: Binding(get: { dialogs.problem != nil }, set: { if !$0 { dialogs.problem = nil } }),
                presenting: dialogs.problem
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { problem in
                Text(problem.message)
            }
    }
}

/// A post with Reply and Like under it, each in a fixed 64-point slot so the heart stays put, in the same
/// place on every row. Holding
/// it opens the system menu: Reply, Copy Text, Copy Link, then Mute and Report for
/// someone else's post, or Delete for your own, and neither on feedback's reply, which is no member's.
/// Opened, at the top of its replies, it's laid out as X lays one out, with the full time, bigger Reply
/// and Like, Share, and the same menu from More in the bar.
struct NetworkPostRow: View {
    /// A stack reply usually gets its context from the line above it.
    enum Place { case feed, root, reply, stack }

    let post: NetworkPost
    var place = Place.feed
    /// The reply a notification was about, lit for a moment with the menu's background.
    var lit = false
    /// Says whose post it answers on a post's screen too, where the line can't: a reply opened in place
    /// under one it doesn't answer (NetworkConversation).
    var saysReplyingTo = false
    /// Opens the post's replies, from the feed, or a reply on its own screen, from a post's.
    var open: (() -> Void)? = nil
    /// What Reply does on a post's screen: opens the card to answer this one. From the feed, Reply opens
    /// the replies.
    var reply: (() -> Void)? = nil
    /// As Like is tapped, before the network has it, for a list that reads its own copy after (`liked`).
    var liking: () -> Void = {}
    /// After a like goes through, for a list that holds its own copy of the post.
    var liked: (@MainActor () async -> Void)?

    @Environment(NetworkModel.self) private var model
    @Environment(NetworkPostRowDialogs.self) private var dialogs
    @Environment(\.openURL) private var openURL
    @Environment(\.screenshotRule) private var screenshotRule
    @Environment(\.openMember) private var openMember
    @Environment(\.openStory) private var openStory
    /// The stack's line this row is on, drawn over its background (threadLine).
    @Environment(\.networkThreadLine) private var threadLine
    /// Liked by, from an opened post's line.
    @State private var likers: NetworkLikersTarget?
    /// Held past a beat: the row tints as its menu does (`FatlineRowPress`).
    @State private var pressed = false

    /// Opens the author's card, from their picture or name. Feedback isn't a member, so it has none.
    private var openAuthor: (() -> Void)? {
        guard let openMember, !post.isFeedback else { return nil }
        let fid = post.fid
        return { openMember(fid) }
    }
    /// Open beside the feed, in iPhone Duo's split.
    @Environment(\.fatlineRowLit) private var rowLit
    /// Lit by a notification, held, or open beside the feed.
    private var shaded: Bool { lit || pressed || rowLit }
    private var handle: String { model.handle(for: post.fid) }
    private var isOwn: Bool { post.fid == model.ownFID }
    private var replyAction: (() -> Void)? { reply ?? open }
    /// In the feed a reply says whose post it answers. Under that post it needn't.
    private var replyingTo: String? {
        guard place == .feed || saysReplyingTo, post.parent != nil, let fid = post.parentFid else { return nil }
        return model.handle(for: fid)
    }

    var body: some View {
        let authorHandle = handle
        let rowTop = place == .root ? FatlineStyle.rowPadding : FatlineStyle.postTop
        let base = full(authorHandle: authorHandle, rowTop: rowTop)
            // The stack's line over the background and under the post, so a swiped row of pictures covers it.
            .background {
                ZStack {
                    shaded ? FatlineStyle.quiet : FatlineStyle.paper
                    if let threadLine { NetworkThreadLineView(spec: threadLine) }
                }
            }
            .opacity(dialogs.isDeleting(post.hash) ? 0.4 : 1)
            .contentShape(.rect)
            .fatlineRowButton(open, tint: $pressed)
            .accessibilityActions {
                if let open { Button("Open replies", action: open) }
                if let replyAction, reply != nil { Button("Reply", action: replyAction) }
                if !post.text.isEmpty { Button("Copy text", action: copyText) }
                if let openAuthor { Button("Show \(authorHandle)’s profile", action: openAuthor) }
                if isOwn {
                    Button("Delete…") { dialogs.confirmDelete(post) }
                } else if !post.isFeedback {
                    Button("Mute \(authorHandle)…") { dialogs.confirmMute(fid: post.fid, handle: authorHandle) }
                    Button("Report…") { dialogs.startReport(post) }
                }
            }
        if place == .root {
            base.toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu { menu } label: { Label("More", systemImage: "ellipsis") }
                        .accessibilityIdentifier("network-post-more")
                }
            }
        } else {
            base
        }
    }

    /// A post as the feed, a stack, or an opened post lays it out.
    @ViewBuilder private func full(authorHandle: String, rowTop: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // A reply to a story says whose, above the name, as X's "reposted" does.
            if let storyReply = post.storyReply {
                storyLine(storyReply)
                    .padding(.top, rowTop)
            }
            CastRow(cast: model.cast(for: post, underCards: true), handle: authorHandle,
                    topInset: post.storyReply == nil ? rowTop : FatlineStyle.castGap, bottomInset: 0, highlighted: shaded,
                    paintsBackground: false, replyingTo: replyingTo, opened: place == .root, openAuthor: openAuthor,
                    actionsBesideAvatar: place != .root)
                .contextMenu { menu }
            if let poll = post.poll, NetworkModel.showsPollBars(post, underCards: true) {
                NetworkPollBars(post: post, poll: poll, voting: liking, voted: { await liked?() })
                    .padding(.leading, place == .root ? FatlineStyle.gutter : FatlineStyle.textColumn)
                    .padding(.trailing, FatlineStyle.gutter)
                    .padding(.top, FatlineStyle.castGap)
            }
            ForEach(model.linkCards(for: post)) { card in
                NetworkLinkCard(card: card, highlighted: shaded)
                    .padding(.leading, place == .root ? FatlineStyle.gutter : FatlineStyle.textColumn)
                    .padding(.trailing, FatlineStyle.gutter)
                    .padding(.top, FatlineStyle.castGap)
            }
            if place == .root {
                CastFullTime(date: Date(timeIntervalSince1970: TimeInterval(post.time)))
                    .padding(.horizontal, FatlineStyle.gutter)
                    .padding(.top, FatlineStyle.groupGap)
                // Keep the Liked by line's sheet on a stable row even if its count reaches zero.
                openedActions
                    .likersSheet($likers)
                if post.likes > 0 && !post.isStory {
                    NetworkLikedByLine(post: post) { likers = NetworkLikersTarget(post: post, count: post.likes) }
                }
            } else {
                actions
            }
        }
    }

    /// "Replied to devon’s story": a glyph in the avatar's column and the words on the text column, in
    /// gray. It opens the story while it's live, and says when it's ended.
    @ViewBuilder private func storyLine(_ reply: NetworkPost.StoryReply) -> some View {
        let who = model.handle(for: reply.fid)
        let line = HStack(spacing: FatlineStyle.avatarGap) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(FatlineStyle.meta)
                .frame(width: FatlineStyle.avatarSize)
            // It goes when the story does, so the line says when.
            let left = NetworkStories.goneIn(ends: post.ends, now: Int64(MinuteClock.shared.now.timeIntervalSince1970))
            Text("Replied to \(Text(verbatim: who).font(FatlineStyle.metaStrong))’s story\(left.map { " · " + $0 } ?? "")")
                .font(FatlineStyle.meta)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(FatlineStyle.secondary)
        .padding(.horizontal, FatlineStyle.gutter)
        if let openStory {
            Button { openStory(reply) } label: { line.contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityLabel("Replied to \(who)’s story. Opens it")
                .accessibilityIdentifier("network-story-line")
        } else {
            line
                .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var menu: some View {
        if let replyAction {
            Button("Reply", systemImage: "arrowshape.turn.up.left", action: replyAction)
        }
        if !post.text.isEmpty {
            Button("Copy text", systemImage: "doc.on.doc", action: copyText)
        }
        if let link = model.link(for: post) {
            Button("Copy link", systemImage: "link") {
                UIPasteboard.general.string = link.absoluteString
                Platform.haptic(.tap)
            }
        }
        // The post's words as a new chat's prompt, above the divider so Mute and Report stay put.
        if AIPrompt.offers(text: post.text, rule: screenshotRule) {
            Menu("Open in…", systemImage: "sparkle") {
                ForEach(AIApp.allCases) { app in
                    Button(app.title) { openURL(AIPrompt.url(app, text: post.text)) }
                }
            }
        }
        // Feedback's reply is the network's own, from no member, so there's no one to mute or report.
        if !post.isFeedback {
            Divider()
            if isOwn {
                if !dialogs.isDeleting(post.hash) {
                    // Red, as its word is: the app's tint would otherwise color the glyph.
                    Button("Delete…", systemImage: "trash", role: .destructive) { dialogs.confirmDelete(post) }
                        .tint(FatlineStyle.danger)
                }
            } else {
                Button("Mute \(handle)…", systemImage: "speaker.slash") { dialogs.confirmMute(fid: post.fid, handle: handle) }
                Button("Report…", systemImage: "exclamationmark.bubble") { dialogs.startReport(post) }
            }
        }
    }

    private func copyText() {
        UIPasteboard.general.string = post.text
        Platform.haptic(.tap)
    }

    private var actions: some View {
        // Replies can answer replies, so every row has Reply, and its count is its own replies.
        NetworkFeedActions(replies: post.replies, post: post, reply: { (reply ?? open)?() }, liking: liking, liked: liked)
    }

    /// An opened post's: Reply and Like from the gutter, in 64-point slots, with 18-point glyphs and
    /// body-size counts, and Share on the trailing gutter, all `tertiary` but a liked heart. One 44-point row.
    private var openedActions: some View {
        HStack(spacing: 0) {
            FatlineActionSlot(symbol: "bubble.left", count: post.replies, color: FatlineStyle.tertiary) { replyAction?() }
                .accessibilityLabel("Reply")
                .accessibilityValue(post.replies == 1 ? "1 reply" : "\(post.replies) replies")
            NetworkLikeButton(post: post, opensLikers: true, liking: liking, liked: liked)
            Spacer(minLength: 0)
            BookmarkButton(post: post)
            if let link = model.link(for: post) {
                ShareLink(item: link) {
                    Image(systemName: "square.and.arrow.up")
                        .font(FatlineStyle.actionGlyph)
                        .frame(minWidth: FatlineStyle.buttonHitHeight, minHeight: FatlineStyle.buttonHitHeight, alignment: .trailing)
                        .contentShape(.rect)
                }
                .buttonStyle(FatlinePress())
                .accessibilityLabel("Share")
                .accessibilityIdentifier("network-post-share")
            }
        }
        .font(FatlineStyle.body)
        .foregroundStyle(FatlineStyle.tertiary)
        .padding(.horizontal, FatlineStyle.gutter)
    }
}

/// A row's Reply and Like, as every post and reply shows them, in the feed, a stack, a self-thread
/// (`NetworkRunRow`) and under an opened post. Each a 44-point target taking 40 points of the row right under
/// the text, its 18-point icon, the opened post's, on the text column, so the icons center 20 under the
/// text's last line and 20 over the rule: about 12 clear of the words or picture above, as X's. Both are
/// `tertiary` unless liked.
struct NetworkFeedActions: View {
    let replies: Int
    let post: NetworkPost
    let reply: () -> Void
    var liking: () -> Void = {}
    var liked: (@MainActor () async -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            slot(symbol: "bubble.left", count: replies, color: FatlineStyle.tertiary, action: reply)
                .accessibilityLabel("Reply")
                .accessibilityValue(replies == 1 ? "1 reply" : "\(replies) replies")
            NetworkLikeButton(post: post, inset: FatlineStyle.groupGap, liking: liking, liked: liked)
                .padding(.vertical, -(FatlineStyle.buttonHitHeight - FatlineStyle.actionRowHeight) / 2)
            Spacer(minLength: 0)
            BookmarkButton(post: post)
                .padding(.trailing, FatlineStyle.gutter)
                .padding(.vertical, -(FatlineStyle.buttonHitHeight - FatlineStyle.actionRowHeight) / 2)
        }
        .font(FatlineStyle.meta)
        .foregroundStyle(FatlineStyle.tertiary)
        // Each slot insets its icon by 12, so the icons start on the text column. Nothing above, so the
        // icons sit right under the text, as X's do.
        .padding(.leading, FatlineStyle.textColumn - FatlineStyle.groupGap)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A 44-point target that takes 40 points of the row. Counts are hidden at zero, at 13 beside the
    /// 18-point icon. The slot grows past 64 by 44 only for the largest text sizes, where its icon and
    /// count don't fit.
    private func slot(symbol: String, count: Int, color: Color, on: Bool? = nil, action: @escaping () -> Void) -> some View {
        FatlineActionSlot(symbol: symbol, count: count, color: color, inset: FatlineStyle.groupGap, on: on, action: action)
            .padding(.vertical, -(FatlineStyle.buttonHitHeight - FatlineStyle.actionRowHeight) / 2)
    }
}

/// A post's screen, pushed from the feed or another post's screen, with a glass bar at the bottom to
/// reply, as on X. It opens the conversation's post, or a reply with what it answers above it. Under the
/// open post, each reply to it is a stack, as in the feed: that reply, then its newest reply, after that
/// one's parent, with faces and "N replies" opening the others in place when some are behind them
/// (docs/NETWORK.md, Conversations in the feed). Reply on any reply answers that one. A post deleted
/// since it was opened shows a placeholder, and its replies stay under it with no bar. So does a post that
/// doesn't check out (NetworkSignatures), as "Post hidden".
struct NetworkThreadView: View {
    let post: NetworkPost?
    /// The conversation or post hash to load (set directly for 0 ms push/quote shells).
    let targetHash: String
    let source: ThreadOpenSource
    /// A reply the feed or a notification was about: shown in its stack, and lit when it first shows,
    /// then fading to paper.
    var lit: String? = nil
    /// Opens `post` itself, a reply, rather than its conversation's post.
    var opensReply = false
    /// Opens with the card answering the open post, as Reply on a reply in the feed does.
    var answering = false
    /// Goes on to another post's screen, in the same navigation.
    var open: (NetworkRoute) -> Void = { _ in }

    init(post: NetworkPost, lit: String? = nil, source: ThreadOpenSource = .other, opensReply: Bool = false, answering: Bool = false, open: @escaping (NetworkRoute) -> Void = { _ in }) {
        self.post = post
        self.source = source
        self.targetHash = post.conversation
        self.lit = lit
        self.opensReply = opensReply
        self.answering = answering
        self.open = open
    }

    init(hash: String, lit: String? = nil, source: ThreadOpenSource, open: @escaping (NetworkRoute) -> Void = { _ in }) {
        self.post = nil
        self.source = source
        self.targetHash = hash
        self.lit = lit
        self.opensReply = false
        self.answering = false
        self.open = open
    }

    @Environment(NetworkModel.self) private var model
    /// The reply lit now, and whether it has been, so a later read doesn't light it again.
    @State private var litShown: String?
    @State private var litDone = false
    @State private var root: NetworkPost?
    @State private var replies: [NetworkPost] = []
    @State private var loaded = false
    /// Whether this thread is the one showing: not under another pushed over it, and not on the tab that
    /// isn't. Only then does the feed's read bring it again; one out of sight reads as it comes back (`.task`).
    @State private var onScreen = false
    @State private var failure: String?
    /// What's typed in the card, apart from this screen, so a keystroke redraws the card and not every
    /// row of the conversation. The screen reads only whether it's empty or feedback.
    @State private var reply = ReplyText()
    @State private var images: [NetworkImage] = []
    /// The screen as the card opened over it, on a network that takes feedback, for "Attach this screen"
    /// on an @feedback reply (ScreenDrawing), and the picture it made once attached. Dropped as the card
    /// closes.
    @State private var replyScreen: UIImage?
    @State private var replyScreenPicture: UUID?
    @State private var attachingScreen = false
    @State private var choosingPhotos = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    /// The clipboard holds a picture, so Photo offers Paste Picture. Asking doesn't read it.
    @State private var canPaste = false
    @State private var sending = false
    @State private var sendFailure: String?
    /// The reply just sent, in its stack from the moment Reply is tapped until the network's copy
    /// replaces it, and the last one sent here, which keeps its place in its stack after that.
    @State private var sent: NetworkPost?
    @State private var lastSent: String?
    /// Keep the last reply available after switching to the open post. Only the selected
    /// destination drives highlighting, mentions, draft storage and sending.
    @State private var replyOption: NetworkPost?
    @State private var answeringPost = false
    private var target: NetworkPost? {
        get { answeringPost ? nil : replyOption }
        nonmutating set {
            replyOption = newValue
            answeringPost = false
        }
    }
    /// The lit reply has been made the card's target, or passed over, once: a later read leaves the
    /// card answering whatever you picked since.
    @State private var aimed = false
    /// The network this thread is on, which a reply goes to whatever is showing later.
    @State private var host: String?
    /// The post whose draft the card holds (`NetworkDrafts.reply`): what it answers, once its draft is read.
    @State private var draftFor: String?
    @FocusState private var replyFocused: Bool
    @State private var replyID = UUID()
    /// The bottom took room while the thread was at its end, so it's going back there.
    @State private var keepingEnd = false
    /// Every reply between the conversation's post and the open reply, once "Show more" above it is tapped.
    @State private var wholeChain = false
    /// The stacks whose replies are open in place, from their faces row. They come from the conversation this
    /// screen already reads, so opening one asks the network nothing.
    @State private var opened: NetworkConversation.Opened = [:]
    @State private var position = ScrollPosition()
    @State private var conversationCache = ConversationCache()
    /// Your likes and replies here, read back once each run, not again as the feed's read of them lands.
    @State private var reload = ThreadReload()
    /// Tap-to-render timing for `thread_open` telemetry.
    @State private var openedAt = ContinuousClock.now
    @State private var recordedOpen = false

    private struct ConversationKey: Equatable {
        let root: NetworkPost
        let replies: [NetworkPost]
        let sent: NetworkPost?
        let focus: String
        let lit: String?
        let wholeChain: Bool
        let opened: NetworkConversation.Opened
    }

    @MainActor
    private final class ConversationCache {
        var key: ConversationKey?
        var value: (conversation: NetworkConversation, items: [Item])?

        func resolve(root: NetworkPost?, replies: [NetworkPost], sent: NetworkPost?, focus: String,
                     lit: String?, wholeChain: Bool, opened: NetworkConversation.Opened) -> (conversation: NetworkConversation, items: [Item])? {
            guard let root else {
                key = nil
                value = nil
                return nil
            }
            let currentKey = ConversationKey(root: root, replies: replies, sent: sent, focus: focus, lit: lit,
                                             wholeChain: wholeChain, opened: opened)
            if key == currentKey, let value { return value }
            let listed: [NetworkPost]
            if let sent, !replies.contains(where: { $0.hash == sent.hash }) {
                listed = replies + [sent]
            } else {
                listed = replies
            }
            HitchMonitor.shared.details.note(.layout)
            let built = NetworkConversation(root: root, replies: listed, focus: focus, lit: lit, wholeChain: wholeChain,
                                            opened: opened)
            let resolved = (built, NetworkThreadView.items(built))
            key = currentKey
            value = resolved
            return resolved
        }
    }

    /// A reply opened from Activity, or a notification's, opens its conversation with it lit.
    private var litReply: String? {
        if let lit { return lit }
        guard let post, !opensReply, post.parent != nil else { return nil }
        return post.hash
    }
    private var listed: [NetworkPost] {
        guard let sent, !replies.contains(where: { $0.hash == sent.hash }) else { return replies }
        return replies + [sent]
    }
    private var resolvedConversation: (conversation: NetworkConversation, items: [Item])? {
        guard let root else {
            _ = conversationCache.resolve(root: nil, replies: [], sent: nil, focus: "", lit: nil, wholeChain: wholeChain, opened: opened)
            return nil
        }
        let focusHash = (opensReply ? post?.hash : nil) ?? root.hash
        return conversationCache.resolve(root: root, replies: replies, sent: sent,
                                         focus: focusHash,
                                         lit: lastSent ?? litReply, wholeChain: wholeChain, opened: opened)
    }
    private var conversation: NetworkConversation? { resolvedConversation?.conversation }
    /// The open post. Until the conversation is read, the post opened, when that's what shows.
    private var shown: NetworkPost? {
        if let focus = conversation?.focus { return focus }
        if let post, post.parent == nil || opensReply || (failure != nil && lit == post.hash) { return post }
        return nil
    }

    /// Read on Send, not in `body`: the card works it out from its own text (`NetworkReplyBar.canSend`).
    private var canSend: Bool {
        NetworkReplyBar.canSend(reply.text, ready: !sending && host != nil, pictures: images.count, limit: limit)
    }
    /// How many pictures the thread's network says a post can have. Nil until it says, or if it never will.
    private var networkPictures: Int? { host != nil && host == model.selectedHost ? model.maxPictures : nil }
    /// How long a reply can be on the thread's network, as it says. 280 until it says, or if it never will.
    private var limit: Int { NetworkMessages.characterLimit(network: host != nil && host == model.selectedHost ? model.maxCharacters : nil) }
    private var roomForPhotos: Int {
        max(NetworkMessages.pictureLimit(network: networkPictures, link: false) - images.count, 0)
    }
    /// "Attach this screen" in the card, while the reply is feedback and has room for it.
    private var offersScreen: Bool {
        replyScreen != nil && !attachingScreen && networkPictures != 0 && roomForPhotos > 0 && !sending
            && reply.isFeedback && !images.contains { $0.id == replyScreenPicture }
    }
    /// What the card answers, whose draft it holds: the reply it's aimed at, or the open post.
    private var replyParent: String? { (target ?? shown)?.hash }
    /// The bar opens into the card while you write, and stays open while it holds a draft or a send error.
    private var writing: Bool {
        replyFocused || choosingPhotos || !reply.isEmpty || !images.isEmpty || sendFailure != nil
    }

    var body: some View {
        let resolved = resolvedConversation
        let currentConversation = resolved?.conversation
        let currentShown: NetworkPost? = if let focus = currentConversation?.focus {
            focus
        } else if let post, post.parent == nil || opensReply || (failure != nil && lit == post.hash) {
            post
        } else {
            nil
        }
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    if currentShown == nil && !loaded && failure == nil {
                        ThreadSkeletonRow()
                        FeedRule()
                    }
                    // Outside the lazy stack, so they stay loaded, and More stays in the bar, however far down.
                    if let currentConversation {
                        let ancestors = currentConversation.ancestors
                        // "Show more" above fills in the chain in place: everything between the post and the parent.
                        ForEach(Array(ancestors.enumerated()), id: \.element.id) { index, row in
                            conversationRow(row, inPlace: wholeChain && index > 0 && index < ancestors.count - 1)
                        }
                    }
                    if let currentShown {
                        Group {
                            if currentShown.hidden {
                                NetworkHiddenRow(post: currentShown, top: FatlineStyle.rowPadding)
                            } else if currentShown.deleted {
                                NetworkDeletedRow(top: FatlineStyle.rowPadding)
                            } else {
                                NetworkPostRow(post: currentShown, place: .root, reply: { answer(nil) },
                                               liking: { reload.wrote() }, liked: { await readAfterOwnWrite() })
                            }
                        }
                        // The line from what it answers comes down into its avatar, on the row's padding.
                        .threadLine(above: !(currentConversation?.ancestors.isEmpty ?? true), below: false, avatarTop: FatlineStyle.rowPadding)
                        .id(currentShown.id)
                        FeedRule()
                    }
                    LazyVStack(spacing: 0) {
                        if let failure {
                            FeedMessage(text: failure, color: FatlineStyle.danger)
                        }
                        if let items = resolved?.items {
                            ForEach(items) { item in
                                switch item {
                                case .row(let row): conversationRow(row)
                                case .opened(_, let rows):
                                    // The replies opened in place as one item, which the lazy stack measures
                                    // as it comes in. A row at a time, it guesses their heights and moves the
                                    // thread up as they open.
                                    VStack(spacing: 0) {
                                        ForEach(rows) { row in
                                            conversationRow(row, inPlace: true)
                                        }
                                    }
                                    .fatlineInPlace()
                                case .rule: FeedRule().transition(.fatlineFold)
                                }
                            }
                        }
                    }
                }
            }
            // Not a ScrollViewReader: its scrollTo came to nothing once the post sat outside the lazy stack.
            .scrollPosition($position)
            // The keyboard, the card, a send error, or a longer reply takes room from the bottom. A reply
            // being answered stays just above the card. Otherwise, if the thread was at its end, it goes
            // back there, so the last reply isn't left under the bar; scrolled up to read, it stays where
            // it was. The keyboard shrinks the view a moment before it adds its inset, so this keeps going
            // to the end until the thread is there again.
            .onScrollGeometryChange(for: ThreadViewport.self, of: ThreadViewport.init) { old, new in
                if let target, new.height < old.height {
                    keepingEnd = false
                    position.scrollTo(id: target.id, anchor: .bottom)
                    return
                }
                // Replies loading change the content, not the room, so they don't count.
                if new.contentHeight != old.contentHeight {
                    keepingEnd = false
                } else if new.height < old.height, old.atEnd {
                    keepingEnd = true
                }
                if new.height > old.height || new.atEnd { keepingEnd = false }
                guard keepingEnd else { return }
                withAnimation(Platform.reduceMotion ? nil : .default) { position.scrollTo(edge: .bottom) }
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable { await load() }
            // A reply you send scrolls into view, under what it answers. The thread opens at its post, as
            // on X, and others' replies coming in don't move it.
            .onChange(of: sent?.hash) { _, hash in
                guard let hash else { return }
                withAnimation(Platform.reduceMotion ? nil : .default) { position.scrollTo(id: hash, anchor: .bottom) }
            }
            // The lit reply comes into view when it's further down, scrolling only as far as that takes.
            // Centered, a reply near either end of the thread asked for a place past its top or end, and
            // the scroll view went there: a gap above the post until the thread was dragged.
            .onChange(of: litShown) { _, lit in
                guard let lit else { return }
                position.scrollTo(id: lit)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let currentShown, !currentShown.deleted, !currentShown.hidden { replyBar }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .networkTitle(model.selected?.title ?? "")
        .photosPicker(isPresented: $choosingPhotos, selection: $pickedPhotos, maxSelectionCount: max(roomForPhotos, 1),
                      selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task {
                // Each shows as it's ready, so ten don't all wait for the last, a few made ready at a time.
                await NetworkComposer.prepare(items) { picture in
                    if let picture, roomForPhotos > 0 { images.append(picture) }
                }
            }
        }
        .clipboardHasPictures($canPaste, while: writing)
        // Back to the text once the library closes, picked or not, as on X.
        .onChange(of: choosingPhotos) { _, choosing in
            if !choosing { replyFocused = true }
        }
        .onAppear { if writing { model.writingReplies.insert(replyID) } }
        .onDisappear { model.writingReplies.remove(replyID) }
        // Closing the card with nothing in it goes back to answering the open post, and lets the screen go.
        .onChange(of: writing) { _, writing in
            if writing { model.writingReplies.insert(replyID) } else { model.writingReplies.remove(replyID) }
            if !writing {
                target = nil
                replyScreen = nil
            }
        }
        // The text took focus some other way, as with VoiceOver, or in a card a draft keeps open: the screen
        // on the next turn of the run loop, since a drawing in the middle of this update leaves out what
        // the network hides (ScreenDrawing).
        .onChange(of: replyFocused) { _, focused in
            guard focused, replyScreen == nil else { return }
            DispatchQueue.main.async { if replyFocused { drawReplyScreen() } }
        }
        // The card holds the draft of what it answers, saved once typing pauses, as the composer's is
        // (the card's `keep`, which reads the text, so a keystroke doesn't redraw this screen).
        .onChange(of: replyParent) { readDraft() }
        .task {
            if host == nil { host = model.selectedHost }
            let first = !loaded
            await load(openingNotification: first && source == .notification)
            if !recordedOpen, root != nil {
                recordedOpen = true
                PerfMetrics.shared.recordThreadOpen(since: openedAt, fromKept: false, source: source)
            }
            // A reply opens at itself, as on X, with what it answers a scroll up.
            if first, opensReply, let post, conversation?.ancestors.isEmpty == false {
                position.scrollTo(id: post.id, anchor: .top)
            }
            if first, answering, shown?.deleted == false { answer(nil) }
            await light()
        }
        // Its conversation's notifications don't show while it's open, and those already in Notification
        // Center are read. The draft is read before the bar's first frame, so a reply you started is there
        // as the post opens. Also seed root + replies from what the app has, so frame 0 draws the conversation.
        .onAppear {
            HitchMonitor.shared.details.appeared(source)
            onScreen = true
            if host == nil { host = model.selectedHost }
            // The feed's copy, one read before, or Activity's (`keptConversation`). A reply opened as itself
            // waits for a copy that has it, so the screen doesn't open on its post and then move to it.
            if root == nil, let kept = model.keptConversation(targetHash, post: post, required: opensReply ? post?.hash : nil) {
                root = kept.root
                replies = kept.replies
            }
            if !recordedOpen, shown != nil {
                recordedOpen = true
                PerfMetrics.shared.recordThreadOpen(since: openedAt, fromKept: true, source: source)
            }
            if let host {
                model.threadOnScreen = (host, targetHash)
                PushCenter.shared.threadOpened(host, targetHash)
            }
            readDraft()
        }
        // Leaving keeps the draft, and reads it again on coming back, in case another screen of this
        // conversation answered the same post meanwhile.
        .onDisappear {
            onScreen = false
            if model.threadOnScreen?.hash == targetHash { model.threadOnScreen = nil }
            if let host, let draftFor { NetworkDrafts.keepReply(reply.text, to: draftFor, on: host) }
            draftFor = nil
        }
        // The feed reads each minute, and its posts changing means this thread may have too. A thread out of
        // sight skips it: every one kept under a reply opened from it, or on the other tab, asked again each
        // time, and its `.task` reads it as it comes back anyway.
        // Nor for the feed's read that your own like or reply here set off, which the thread reads once
        // itself (`readAfterOwnWrite`, #22).
        .onChange(of: model.posts) {
            // The wake's feed often lands during the initial notification read.
            guard onScreen, !sending, source != .notification || loaded,
                  reload.reloads(feedReadStarted: model.threadsReadStarted) else { return }
            Task { await load() }
        }
    }

    /// The stacks under the open post as one list, a rule between stacks, so each row can be scrolled to.
    private enum Item: Identifiable {
        case row(NetworkConversation.Row)
        /// The rows a stack's faces opened in place, "Show more" for the next page included, as one item.
        case opened(String, [NetworkConversation.Row])
        case rule(String)

        var id: String {
            switch self {
            case .row(let row): row.id
            case .opened(let stack, _): "opened " + stack
            case .rule(let after): "rule " + after
            }
        }
    }

    private static func items(_ conversation: NetworkConversation) -> [Item] {
        var result: [Item] = []
        result.reserveCapacity(conversation.stacks.count * 2)
        for (index, stack) in conversation.stacks.enumerated() {
            guard let first = stack.first else { continue }
            for (offset, row) in stack.enumerated() {
                result.append(.row(row))
                if case .more(_, _, _, true) = row {
                    result.append(.opened(first.id, Array(stack.dropFirst(offset + 1))))
                    break
                }
            }
            if index + 1 < conversation.stacks.count { result.append(.rule(first.id)) }
        }
        return result
    }

    /// A row as it comes and goes (FatlineMotion): one opened in place is uncovered by the rows below as
    /// they move down, and covered as they move back; any other row folds away as it fades when it goes,
    /// as a deleted reply does.
    @ViewBuilder private func conversationRow(_ row: NetworkConversation.Row, inPlace: Bool = false) -> some View {
        if inPlace {
            // "Show more" under them is a row below the next page, so it covers it.
            if case .page = row { conversationRowContent(row).transition(.fatlineInPlace) } else { conversationRowContent(row).fatlineInPlace() }
        } else {
            conversationRowContent(row).transition(.fatlineFold)
        }
    }

    /// A post or reply above or under the open one, on the line, faces and "N replies", or "Show more".
    @ViewBuilder private func conversationRowContent(_ row: NetworkConversation.Row) -> some View {
        switch row {
        case .post(let item, let above, let below, let replyingTo):
            Group {
                if item.hidden {
                    Button { go(to: item) } label: { NetworkHiddenRow(post: item) }
                        .buttonStyle(.plain)
                } else if item.deleted {
                    Button { go(to: item) } label: { NetworkDeletedRow() }
                        .buttonStyle(.plain)
                } else {
                    NetworkPostRow(post: item, place: .reply, lit: item.hash == litShown || (writing && item.hash == target?.hash),
                                   saysReplyingTo: replyingTo, open: { go(to: item) }, reply: { answer(item) },
                                   liking: { reload.wrote() }, liked: { await readAfterOwnWrite() })
                        // Not liked, answered or deleted until the network has it.
                        .allowsHitTesting(item.hash != sent?.hash)
                }
            }
            .threadLine(above: above, below: below)
            .id(row.id)
        case .more(let reply, let count, let fids, let open):
            // Opens the replies behind in place, under the reply, rather than on its own screen, and folds
            // them again.
            NetworkFacesRow(fids: fids, count: count, open: open) {
                openInPlace { opened = NetworkConversation.toggled(opened, reply.hash) }
            }
            .id(row.id)
        case .earlier:
            NetworkShowMoreRow { openInPlace { wholeChain = true } }
                .id(row.id)
        case .page(let reply):
            NetworkShowMoreRow {
                openInPlace { opened = NetworkConversation.nextPage(opened, reply.hash) }
            }
            .id(row.id)
        }
    }

    /// Opens or folds replies in place, or the chain above: their container opens on `openInPlace` and the
    /// rows below move with its edge.
    private func openInPlace(_ change: () -> Void) {
        withAnimation(Platform.reduceMotion ? nil : FatlineStyle.openInPlace, change)
    }

    /// Opens a reply on its own screen, or the conversation's post on its.
    private func go(to item: NetworkPost) {
        open(item.hash == root?.hash ? .thread(item) : .reply(item))
    }

    /// The screen as it is before the card opens over it, for "Attach this screen" on an @feedback reply.
    /// Only on a network that takes feedback, where it's drawn on each opening, and only once a card.
    private func drawReplyScreen() {
        guard replyScreen == nil, model.feedback, host != nil, host == model.selectedHost else { return }
        replyScreen = ScreenDrawing.now()
    }

    /// What the capsule's tap does first, on a network that takes feedback: draws the screen.
    private var opening: (() -> Void)? {
        guard model.feedback, host != nil, host == model.selectedHost else { return nil }
        return { drawReplyScreen() }
    }

    /// Opens the card to answer `item`, lit and kept just above the card, or the open post for nil.
    private func answer(_ item: NetworkPost?) {
        drawReplyScreen()
        target = item
        replyFocused = true
        if let item { withAnimation(Platform.reduceMotion ? nil : .default) { position.scrollTo(id: item.id, anchor: .bottom) } }
    }

    /// The glass capsule, or the card while writing, riding the keyboard. It stops growing where Reply
    /// would crowd out the text, as the composer's header does.
    private var replyBar: some View {
        let open = shown.map { model.handle(for: $0.fid) } ?? ""
        let option = replyOption.map { model.handle(for: $0.fid) }
        return NetworkReplyBar(text: Bindable(reply).text, images: $images, focused: $replyFocused, open: writing,
                               postName: open, replyName: option, answeringPost: $answeringPost, ready: !sending && host != nil,
                               canAddPhoto: roomForPhotos > 0 && !sending, photoLimit: NetworkMessages.pictureLimitText(network: networkPictures),
                               limit: limit, canPaste: canPaste, failure: sendFailure,
                               screen: offersScreen ? replyScreen : nil, attachScreen: attachScreen,
                               opening: opening,
                               host: host, suggest: mentionSuggestions,
                               addPhoto: { choosingPhotos = true },
                               pastePicture: { Task { attachPasted(await PastedPictures.fromClipboard()) } },
                               attachPasted: attachPasted, draftFor: draftFor, keep: keepDraft, send: send)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    /// The screen the card opened over as a picture, made ready off the main thread like a pasted one.
    private func attachScreen() {
        guard offersScreen, let screen = replyScreen else { return }
        Platform.haptic(.pick)
        attachingScreen = true
        Task {
            if let picture = await PastedPictures.prepare(screen), roomForPhotos > 0 {
                images.append(picture)
                replyScreenPicture = picture.id
            }
            attachingScreen = false
            replyFocused = true
        }
    }

    /// Pasted pictures go in while there's room, as picked ones do, and the keyboard stays up.
    private func attachPasted(_ pictures: [NetworkImage]) {
        guard !pictures.isEmpty else {
            sendFailure = "Couldn’t paste the picture."
            return
        }
        let room = roomForPhotos
        images.append(contentsOf: pictures.prefix(room))
        sendFailure = pictures.count > room ? NetworkMessages.pictureLimitText(network: networkPictures) : nil
        replyFocused = true
    }

    /// The members an @name in the reply could be: whom it answers first, then the others in this
    /// conversation, then people you've talked with.
    private func mentionSuggestions(matching name: String, startsPost: Bool) -> [NetworkMember] {
        guard let host else { return [] }
        return model.mentionSuggestions(matching: name, for: host, root: root, conversation: listed, answering: (target ?? shown)?.fid,
                                        startsPost: startsPost)
    }

    /// The card empties and closes with the keyboard, as on X, and the reply shows under what it answers
    /// at once. Reply sent shows at the top once the network has it. If it doesn't go, it comes off the
    /// list and its text, pictures, and what it answered go back in the card.
    private func send() {
        guard canSend, let host, let shown else { return }
        let text = reply.text
        let pictures = images
        let answered = target
        let parent = answered ?? shown
        Platform.haptic(.done)
        sending = true
        reload.wrote()
        sendFailure = nil
        // A reply that doesn't go comes back in the card, and is saved again from there.
        NetworkDrafts.keepReply("", to: parent.hash, on: host)
        reply.text = ""
        images = []
        replyFocused = false
        Task {
            do {
                try await model.post(to: host, text: text, images: pictures, parent: parent) {
                    sent = $0
                    lastSent = $0.hash
                }
                // Set here, not by the model.
                model.toast = "Reply sent"
                sending = false
                await readAfterOwnWrite()
            } catch {
                Platform.haptic(.problem)
                reload.failed()
                sent = nil
                sending = false
                sendFailure = error.localizedDescription
                if reply.isEmpty { reply.text = text }
                if images.isEmpty { images = pictures }
                if target == nil { target = answered }
            }
        }
    }

    /// Keeps what the card holds as the draft of what it answers, once typing pauses (the card's `.task`).
    private func keepDraft(_ text: String) {
        guard let host, let parent = draftFor else { return }
        NetworkDrafts.keepReply(text, to: parent, on: host)
    }

    /// The card's text is the draft of what it answers, read as the post opens and when the card is aimed at
    /// another. Aimed at one with no draft, the text goes with the card; at one with its own, each keeps its
    /// own.
    private func readDraft() {
        guard let host, let parent = replyParent, parent != draftFor else { return }
        let left = draftFor
        draftFor = parent
        let kept = (try? NetworkDrafts.reply(to: parent, on: host).load()) ?? ""
        if let left {
            if !reply.isEmpty, kept.isEmpty {
                NetworkDrafts.keepReply("", to: left, on: host)
                return
            }
            NetworkDrafts.keepReply(reply.text, to: left, on: host)
        }
        reply.text = kept
    }

    /// A reply you started on this screen to one of the replies shown, and left, comes back aimed at it.
    /// Otherwise the reply you came for (from Activity, a notification, or tapped in a feed stack) is what
    /// Reply answers, as if you'd tapped Reply on it. The menu also offers the open post. Not your own, which
    /// you'd more likely add to under the open post.
    private func aimAtLit() {
        guard !aimed else { return }
        aimed = true
        guard target == nil, reply.isEmpty, images.isEmpty else { return }
        // Not when Reply on a reply in the feed opened it, which answers the open post (`answering`).
        if !answering, let host, let conversation {
            // A network with no reply drafts never needs to walk the visible rows.
            lazy var candidates = conversation.draftTargets
            if let started = NetworkDrafts.newestReply(among: candidates.map(\.hash), on: host),
               let item = candidates.first(where: { $0.hash == started }) {
                target = item
                return
            }
        }
        guard let lit = litReply,
              let item = replies.first(where: { $0.hash == lit }),
              item.fid != model.ownFID, !item.deleted, !item.hidden else { return }
        target = item
    }

    /// The reply the feed or a notification was about: lit with the menu's background, then back to paper.
    private func light() async {
        guard let lit = litReply, !litDone, replies.contains(where: { $0.hash == lit }) else { return }
        litDone = true
        litShown = lit
        try? await Task.sleep(for: .seconds(1.5))
        withAnimation(.easeOut(duration: 1)) { litShown = nil }
    }

    /// After a like or reply of yours here: the thread is read once the last of a run is done, so it shows
    /// what the network has, and the feed's read of the same write doesn't read it again (`ThreadReload`).
    private func readAfterOwnWrite() async {
        guard reload.done() else { return }
        await load()
        reload.read()
    }

    private func load(openingNotification: Bool = false) async {
        guard host == model.selectedHost, !Task.isCancelled else { return }
        do {
            let thread = try await model.thread(targetHash, openingNotification: openingNotification)
            guard host == model.selectedHost, !Task.isCancelled else { return }
            // A reply deleted since, here or elsewhere, folds away as the rows below close the gap.
            let gone = NetworkConversation.lostReply(from: replies, to: thread.replies)
            withAnimation(gone && !Platform.reduceMotion ? FatlineStyle.closeGap : nil) {
                root = thread.post
                replies = thread.replies
            }
            if replies.contains(where: { $0.hash == sent?.hash }) { sent = nil }
            failure = nil
            // The open post's draft first, which a thread opened from a reply learns only now.
            readDraft()
            aimAtLit()
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
        }
        loaded = true
    }
}

/// Quiet skeleton row shown for 0 ms push/quote thread shells until `GET /posts/:hash` returns.
struct ThreadSkeletonRow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: FatlineStyle.groupGap) {
            HStack(spacing: FatlineStyle.avatarGap) {
                Circle()
                    .fill(FatlineStyle.quiet)
                    .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                Capsule()
                    .fill(FatlineStyle.quiet)
                    .frame(width: FatlineStyle.skeletonNameWidth, height: FatlineStyle.skeletonLineHeight)
            }
            VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                Capsule()
                    .fill(FatlineStyle.quiet)
                    .frame(maxWidth: .infinity)
                    .frame(height: FatlineStyle.skeletonLineHeight)
                Capsule()
                    .fill(FatlineStyle.quiet)
                    .frame(width: FatlineStyle.skeletonLastLineWidth, height: FatlineStyle.skeletonLineHeight)
            }
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.rowPadding)
        .accessibilityHidden(true)
    }
}

/// How much of a thread shows above the reply bar and keyboard, and whether that reaches its end.
private struct ThreadViewport: Equatable {
    let height: CGFloat
    let atEnd: Bool
    /// The room the reply bar and keyboard take, so a change to it alone is seen too.
    let inset: CGFloat
    let contentHeight: CGFloat

    init(_ geometry: ScrollGeometry) {
        // The container's size leaves out the insets (the title bar, the reply bar, the keyboard), and the
        // offset counts from under the title bar.
        height = geometry.containerSize.height
        inset = geometry.contentInsets.bottom
        contentHeight = geometry.contentSize.height
        let shownTo = geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height
        // Within a small gap of the end counts, for rounding as the bar and keyboard move.
        atEnd = shownTo >= geometry.contentSize.height - FatlineStyle.itemGap
    }
}

/// Replying, as on X, in glass. At rest it's a "Post your reply" capsule floating over the thread's end,
/// with the paper fading in behind it. Writing, it opens into a card above the keyboard: whom it
/// answers, the text, its pictures, then Photo on the card's keyline and Reply in its corner. Typing @
/// suggests members in a second glass card just above it, as the composer does over its bar.
private struct NetworkReplyBar: View {
    @Binding var text: String
    @Binding var images: [NetworkImage]
    var focused: FocusState<Bool>.Binding
    let open: Bool
    let postName: String
    let replyName: String?
    @Binding var answeringPost: Bool
    @Environment(\.screenshotRule) private var screenshotRule
    /// Nothing's sending and the thread knows its network: Reply waits only on what's typed.
    let ready: Bool
    let canAddPhoto: Bool
    /// What Photo says when the reply can take no more.
    let photoLimit: String
    /// How many characters the reply can have, as its network says.
    let limit: Int
    /// The clipboard holds a picture, so Photo is a menu with Paste Picture.
    let canPaste: Bool
    let failure: String?
    /// The screen to offer, while the reply is @feedback ("Attach this screen"), and attaching it.
    let screen: UIImage?
    let attachScreen: () -> Void
    /// The capsule tapped, just before the card opens, on a network that takes feedback: the screen is
    /// drawn then, as it is.
    let opening: (() -> Void)?
    /// The network the reply goes to, whose members' pictures the suggestions show.
    let host: String?
    /// The members an @name could be, given what's typed after the @.
    /// The members an @name could be; true when it starts the reply, where @feedback is offered.
    let suggest: (String, Bool) -> [NetworkMember]
    let addPhoto: () -> Void
    let pastePicture: () -> Void
    /// Pictures the text's own Paste hands over.
    let attachPasted: ([NetworkImage]) -> Void
    /// Whose draft the text is, so a pause in typing keeps it there (`keep`), and the card aimed at
    /// another keeps it there too.
    let draftFor: String?
    /// Keeps the text as the draft, once typing pauses for half a second.
    let keep: (String) -> Void
    let send: () -> Void

    /// The caret, for the @name being typed.
    @State private var selection: TextSelection?

    /// Whether Reply sends: something to say, pictures or words, within the network's length.
    static func canSend(_ text: String, ready: Bool, pictures: Int, limit: Int) -> Bool {
        ready && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || pictures > 0)
            && NetworkMessages.characterCount(text) <= limit
    }
    private var canSend: Bool { Self.canSend(text, ready: ready, pictures: images.count, limit: limit) }
    private var count: Int { NetworkMessages.characterCount(text) }
    /// A capsule at rest, and the card's corners open.
    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: open ? FatlineStyle.glassCardRadius : FatlineStyle.regularButtonHeight / 2, style: .continuous)
    }
    /// The @name just before the caret, while the text has focus.
    private var mention: (range: Range<String.Index>, name: String)? {
        guard focused.wrappedValue, case .selection(let range)? = selection?.indices, range.isEmpty,
              range.upperBound <= text.endIndex else { return nil }
        return MentionSuggestions.query(in: text, caret: range.upperBound)
    }

    var body: some View {
        VStack(spacing: FatlineStyle.itemGap) {
            if let host, let mention {
                let members = suggest(mention.name, MentionSuggestions.startsPost(text, before: mention.range))
                if !members.isEmpty { suggestions(members, host: host) }
            }
            card
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.bottom, FatlineStyle.itemGap)
        .background { fade }
        .animation(Platform.reduceMotion ? nil : .snappy(duration: 0.28), value: open)
        // Here, where the text is read, rather than on the thread, which a keystroke would redraw.
        .task(id: [draftFor ?? "", text]) {
            guard draftFor != nil else { return }
            let typed = text
            do { try await Task.sleep(for: .seconds(0.5)) } catch { return }
            keep(typed)
        }
    }

    /// The members as rows in their own glass card, with the reply card's corners, each picture on the
    /// reply's text keyline, 12 in. 4 above the first row and under the last makes it 12 there too.
    private func suggestions(_ members: [NetworkMember], host: String) -> some View {
        MentionList(members: members, host: host, inCard: true, pick: complete)
            .padding(.vertical, FatlineStyle.castGap)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: FatlineStyle.glassCardRadius, style: .continuous))
    }

    /// Puts in the member's whole @username and a space, with the caret after it.
    private func complete(_ member: NetworkMember) {
        guard let mention else { return }
        Platform.haptic(.pick)
        let done = MentionSuggestions.complete(text, range: mention.range, with: member.username)
        text = done.text
        selection = TextSelection(insertionPoint: done.caret)
    }

    /// The menu is presented outside the protected screen. Use roles alone there when
    /// screenshots can't show names. Keep the text field mounted when the selection changes.
    @ViewBuilder private var recipient: some View {
        let name = answeringPost ? postName : replyName ?? postName
        let label = Text("Replying to \(Text(verbatim: name).font(FatlineStyle.metaStrong))")
            .font(FatlineStyle.meta)
            .foregroundStyle(FatlineStyle.secondary)
            .lineLimit(1)
            .screenshotHiddenName(background: FatlineStyle.paper)
        if let replyName {
            Menu {
                Picker("Reply to", selection: $answeringPost) {
                    Text(verbatim: screenshotRule == .allowed ? "Post by \(postName)" : "Post").tag(true)
                    Text(verbatim: screenshotRule == .allowed ? "Reply by \(replyName)" : "Reply").tag(false)
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: FatlineStyle.castGap) {
                    label
                    Image(systemName: "chevron.down")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                }
                .frame(minHeight: FatlineStyle.buttonHitHeight)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.vertical, -FatlineStyle.itemGap)
            .disabled(!ready)
            .accessibilityLabel("Replying to \(name)")
            .accessibilityIdentifier("network-reply-target")
        } else {
            label
        }
    }

    /// The capsule, or the card while writing.
    private var card: some View {
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            if open {
                recipient
                if let failure {
                    Text(failure)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            TextField("Reply", text: $text, selection: $selection,
                      prompt: Text("Post your reply").foregroundStyle(FatlineStyle.secondary), axis: .vertical)
                .font(FatlineStyle.body)
                .lineSpacing(FatlineStyle.bodyLineSpacing)
                .lineLimit(1...5)
                .focused(focused)
                .pastesPictures(focused: focused.wrappedValue, canPaste: canPaste, attachPasted)
                .accessibilityIdentifier("network-reply-text")
            if !images.isEmpty || screen != nil { pictures }
            // 12 under the text, like the card's padding.
            if open { tools.padding(.top, FatlineStyle.castGap) }
        }
        // 12 all round the card. The capsule is 44 tall, with its text on the gutter's 16.
        .padding(.horizontal, open ? FatlineStyle.groupGap : FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.groupGap)
        .frame(maxWidth: .infinity, minHeight: FatlineStyle.regularButtonHeight, alignment: .leading)
        // At rest, a tap anywhere on the capsule opens the card, the screen drawn first (`opening`): the
        // text field taking the tap itself would open it in the middle of an update, too late to draw.
        .overlay {
            if !open, let opening {
                Color.clear
                    .contentShape(shape)
                    .onTapGesture {
                        opening()
                        focused.wrappedValue = true
                    }
            }
        }
        .contentShape(shape)
        // A tap anywhere on the glass goes to the text.
        .onTapGesture { focused.wrappedValue = true }
        .glassEffect(.regular, in: shape)
        .demoTarget("reply.card") { focused.wrappedValue = true }
    }

    /// Each picture as a small square with its × on the corner, in a row that swipes sideways once
    /// they pass the card's width, out to the card's edges.
    private var pictures: some View {
        ScrollView(.horizontal) {
            HStack(spacing: FatlineStyle.itemGap) {
                if let screen {
                    ScreenOffer(screen: screen, side: FatlineStyle.replyAttachmentSide, labelled: false, attach: attachScreen)
                    // Words beside the square while it's alone, as the composer's says them inside.
                    if images.isEmpty {
                        Button("Attach this screen", action: attachScreen)
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                            .buttonStyle(.plain)
                            .accessibilityHidden(true)
                    }
                }
                ForEach(images) { image in
                    Image(decorative: image.thumbnail, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: FatlineStyle.replyAttachmentSide, height: FatlineStyle.replyAttachmentSide)
                        .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        .accessibilityElement()
                        .accessibilityLabel("Picture")
                        .overlay(alignment: .topTrailing) {
                            // The circle sits 4 in from the corner.
                            RemoveAttachmentButton(label: "Remove picture", target: FatlineStyle.removeButtonSize + 2 * FatlineStyle.castGap) {
                                images.removeAll { $0.id == image.id }
                            }
                        }
                }
            }
        }
        .scrollIndicators(.hidden)
        // The card's 12 on each side, which the row swipes into.
        .contentMargins(.horizontal, FatlineStyle.groupGap, for: .scrollContent)
        .frame(height: FatlineStyle.replyAttachmentSide)
        .padding(.horizontal, -FatlineStyle.groupGap)
    }

    /// Photo on the card's keyline, and Reply in its corner, with the count before it from 250.
    private var tools: some View {
        HStack(spacing: FatlineStyle.itemGap) {
            photo
                .buttonStyle(.plain)
                .disabled(!canAddPhoto)
                .accessibilityLabel(canAddPhoto ? "Add photo" : "Add photo. \(photoLimit)")
                .accessibilityIdentifier("network-reply-photo")
            Spacer(minLength: FatlineStyle.itemGap)
            if count >= limit - 30 {
                Text("\(count) / \(limit)")
                    .font(FatlineStyle.meta)
                    .monospacedDigit()
                    .foregroundStyle(count > limit ? FatlineStyle.danger : FatlineStyle.secondary)
                    .accessibilityLabel("\(count) of \(limit) characters")
            }
            // It stays Reply: the reply shows in the thread as it goes.
            Button("Reply", action: send)
                .buttonStyle(FatlinePrimaryButton(compact: true, minWidth: FatlineStyle.postPillWidth))
                .disabled(!canSend)
                .accessibilityIdentifier("network-reply-post")
                .demoTarget("reply.send", perform: send)
        }
        // The pill's 44-point target reaches past the row, which keeps the pill's own 32.
        .frame(height: FatlineStyle.compactButtonHeight)
    }

    /// The library in one tap, or, while the clipboard holds a picture, the composer's menu: Photo
    /// Library, then Paste Picture.
    @ViewBuilder private var photo: some View {
        if canPaste {
            Menu {
                Button("Photo library", systemImage: "photo.on.rectangle", action: addPhoto)
                Button("Paste picture", systemImage: "doc.on.clipboard", action: pastePicture)
            } label: {
                photoGlyph
            }
            .menuStyle(.button)
            .menuOrder(.fixed)
        } else {
            Button(action: addPhoto) { photoGlyph }
        }
    }

    private var photoGlyph: some View {
        Image(systemName: "photo")
            .font(FatlineStyle.bigGlyph)
            .foregroundStyle(canAddPhoto ? FatlineStyle.action : FatlineStyle.outline)
            .frame(minWidth: FatlineStyle.compactButtonHeight, minHeight: FatlineStyle.compactButtonHeight, alignment: .leading)
            .contentShape(.rect)
    }

    /// The thread fades into the paper under the bar, so text doesn't run behind the glass.
    private var fade: some View {
        LinearGradient(stops: [.init(color: FatlineStyle.paper.opacity(0), location: 0),
                               .init(color: FatlineStyle.paper.opacity(0.92), location: 0.6)], // layout-ok: the fade's ink
                       startPoint: .top, endPoint: .bottom)
            .padding(.top, -FatlineStyle.sectionGap)
            .ignoresSafeArea(edges: .bottom)
            .allowsHitTesting(false)
    }
}

private extension View {
    /// The system's tab bar shows only in iPhone Duo's split, where the feed stays beside the post and
    /// so do the tabs. Everywhere else the drawer and tabs draw their own row (`DrawerTabRow`).
    func tabBar() -> some View {
        modifier(TabBarInSplit())
    }

    /// Room at the bottom of a tab's first screen for the app's tab row (`DrawerTabRoom`).
    func drawerTabRoom() -> some View {
        modifier(DrawerTabRoom())
    }
}

private struct TabBarInSplit: ViewModifier {
    @Environment(\.networkSplit) private var split

    func body(content: Content) -> some View {
        content.toolbar(split ? .visible : .hidden, for: .tabBar)
    }
}

/// A tab's first screen keeps clear of the app's tab row and floating New post. It goes inside
/// the tab's NavigationStack, since neither the TabView nor a stack passes a safe-area inset from outside in.
private struct DrawerTabRoom: ViewModifier {
    @Environment(\.drawerTabRoom) private var room

    func body(content: Content) -> some View {
        content.safeAreaPadding(.bottom, room)
    }
}

extension EnvironmentValues {
    /// iPhone Duo open: Home and Activity show their first screen beside what it opens (`NetworkHome`).
    @Entry var networkSplit = false
    /// How much of the bottom the tab row and floating New post cover, for a tab's first screen to keep clear.
    @Entry var drawerTabRoom: CGFloat = 0
}

/// Keeps content out of the part of the fold that runs through a view's edge, half open. The system insets for the
/// fold only sometimes (a column laid out half open, not one that was open flat first), so this measures what's left.
private struct ClearOfFold: ViewModifier {
    @State private var overlap = Overlap()

    struct Overlap: Equatable { var leading: CGFloat = 0; var trailing: CGFloat = 0 }

    func body(content: Content) -> some View {
        content
            .safeAreaPadding(.leading, overlap.leading)
            .safeAreaPadding(.trailing, overlap.trailing)
            .onGeometryChange(for: Overlap.self) { proxy in Self.overlap(in: proxy) } action: { overlap = $0 }
    }

    /// How far the fold reaches into this view's safe area from the nearer edge; none open flat, closed, and before 27.1.
    nonisolated private static func overlap(in proxy: GeometryProxy) -> Overlap {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return Overlap() }
        let width = proxy.size.width
        let fold = proxy.reservedRegions(kind: .division).first { $0.isActive && $0.frame.height > $0.frame.width }
        guard let frame = fold?.frame, frame.maxX > 0, frame.minX < width else { return Overlap() }
        return frame.midX < width / 2 ? Overlap(leading: frame.maxX) : Overlap(trailing: width - frame.minX)
        #else
        return Overlap()
        #endif
    }
}

/// The hairline between the split's columns, top to bottom, as the feed's own rules are drawn.
private struct ColumnRule: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(FatlineStyle.line)
            .frame(width: 1 / displayScale)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// iPhone Duo's detail column: what the feed opened, first and with no Back, as Mail shows a message,
/// and what that opens pushed over it. Before anything is open, "No post selected", as Mail's "No
/// Message Selected". The path is the one the tab's stack uses closed, so closing the Duo shows the
/// post over the feed and opening it shows the post beside it.
private struct NetworkDetail: View {
    @Binding var path: [NetworkRoute]
    let verticalBar: (HorizontalEdge?) -> Void

    var body: some View {
        NavigationStack(path: pushed) {
            Group {
                if let first = path.first {
                    NetworkRouteView(route: first, open: { path.append($0) })
                        .id(first)
                } else {
                    Text("No post selected")
                        .font(FatlineStyle.body)
                        .foregroundStyle(FatlineStyle.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(FatlineStyle.paper.ignoresSafeArea())
                }
            }
            // The detail's bar is the one that goes vertical; the leading column's stays horizontal.
            .onVerticalBarChange(verticalBar)
            .networkRoutes { path.append($0) }
        }
    }

    /// What's pushed over the first: the rest of the path.
    private var pushed: Binding<[NetworkRoute]> {
        Binding(get: { Array(path.dropFirst()) }, set: { path = Array(path.prefix(1)) + $0 })
    }
}
