import CryptoKit
import Foundation
import Intents
import SwiftUI

/// The Fatline networks this device belongs to, and the one being looked at.
@MainActor
@Observable
final class NetworkModel {
    private static let selectedKey = "selectedNetwork" + DevProfile.suffix
    private static let seenPostsKey = "networkSeenPosts" + DevProfile.suffix
    private static let seenActivityKey = "networkSeenActivity" + DevProfile.suffix
    private static let seenLikesKey = "networkSeenLikes" + DevProfile.suffix
    private static let seenJoinsKey = "networkSeenJoins" + DevProfile.suffix
    private static let notificationsAskedKey = "networkNotificationsAsked" + DevProfile.suffix
    private static let firstPostTipKey = "networkFirstPostTipDone" + DevProfile.suffix
    private static let watchedYoursKey = "networkWatchedOwnStories" + DevProfile.suffix
    static let pollInterval: TimeInterval = 60
    /// How often a poll also reads members and the network's name and icon.
    static let slowPollInterval: TimeInterval = 10 * 60

    let saved = SavedNetworks()

    func requestSignIn(_ host: String) { linkedSignInHost = host }

    private(set) var memberships: [NetworkMembership] = [] {
        didSet {
            if let read = notificationRead, current(read.member) == nil { cancelNotificationRead() }
            if oldValue != memberships {
                turnedDown = judged()
                syncShareDestinations()
            }
        }
    }

    // MARK: Approved networks

    /// Which networks this build opens.
    @ObservationIgnored let approvals: ApprovedNetworks
    /// The networks on this device that this build doesn't open now. They stay in `memberships`, which is what's
    /// saved, with their keys: nothing is read from them or sent, and they come back once they're approved.
    private(set) var turnedDown: Set<String> = []

    private func judged() -> Set<String> {
        Set(memberships.map(\.host).filter { approvals.state($0) == .notApproved })
    }

    /// The memberships this build opens.
    var opened: [NetworkMembership] { turnedDown.isEmpty ? memberships : memberships.filter { !turnedDown.contains($0.host) } }

    /// At launch and on coming forward: the list again, if it's due, and what it changes here.
    func checkApprovals() async {
        await approvals.askIfDue()
        judgeAgain()
    }

    /// Before anything goes to a network that isn't on this device.
    func checkApproval(adding host: String) async throws {
        // The list may have come anew, which can change the ones here too.
        defer { judgeAgain() }
        try await approvals.check(adding: host)
    }

    private func judgeAgain() {
        let before = turnedDown, now = judged()
        guard now != before else { return }
        turnedDown = now
        syncShareDestinations()
        if let read = notificationRead, now.contains(read.member.host) { cancelNotificationRead() }
        for host in now.subtracting(before) { LaunchLog.record(.info, "Not approved for this app", scope: host) }
        quietTurnedDown()
        let back = before.subtracting(now)
        guard !back.isEmpty else { return }
        // Heard from again with a new handle, and read right away if it's the one showing.
        Task { await syncPush() }
        if let selectedHost, back.contains(selectedHost) { Task { await refresh() } }
    }

    /// The relay drops the handles of the networks this build doesn't open. The networks aren't told.
    private func quietTurnedDown() {
        guard let push, !turnedDown.isEmpty else { return }
        for host in turnedDown {
            Task {
                await pushWork { model in
                    // Approved again while this waited its turn.
                    guard model.turnedDown.contains(host) else { return }
                    await push.stop(host, tellNetwork: false)
                }
            }
        }
    }

    @ObservationIgnored let bookmarks = NetworkBookmarks()
    @ObservationIgnored private var sharesSessions = false
    private func syncShareDestinations(initial: Bool = false) {
        bookmarks.select(selected)
        if sharesSessions { ShareDestination.sync(opened, selected: selectedHost, initial: initial) }
    }

    /// The network showing. Nil only with no networks on this device, when the first run shows.
    private(set) var selectedHost: String? {
        didSet {
            if selectedHost != oldValue { latestFeedRead = nil; clearRowCaches(); syncShareDestinations() }
        }
    }
    // The selected network's feed.
    private(set) var posts: [NetworkPost] = []
    /// The feed one conversation a stack, as iPhone shows it. `posts` is every post in them, newest first.
    private(set) var threads: [NetworkThread] = [] {
        didSet {
            #if DEBUG
            // Set again here, which doesn't call this again.
            if WorstCase.isOn, !threads.contains(where: { WorstCase.owns($0.post.hash) }) {
                threads = WorstCase.threads(host: selectedHost) + threads
            }
            #endif
            posts = NetworkThread.posts(in: threads)
            threadsReadStarted = .distantFuture
        }
    }
    /// When the read that last brought `threads` began, so a thread whose own read covers it doesn't read
    /// again (`ThreadReload`). Any other change (the kept feed, a reply added at once) sets the far
    /// future, which every thread on screen reads for.
    @ObservationIgnored private(set) var threadsReadStarted: Date = .distantFuture
    /// Who joined, newest first, as the poll or Activity last read them, for Activity's "sam joined"
    /// lines.
    @ObservationIgnored private(set) var joins: [NetworkJoin] = []
    /// The selected network's Activity as last read, by the poll or by Activity itself, so the tab shows
    /// it at once and its own read only brings it up to date. Kept on disk for the next launch (KeptNetwork).
    @ObservationIgnored private(set) var keptActivity: [NetworkActivity.Item] = []
    /// The browsers signed in to this account on the selected network lately, signed-out ones too, as
    /// the poll or Activity last read them.
    @ObservationIgnored private(set) var browsers: [NetworkBrowserNote] = []
    /// When the feed kept on disk was read. It shows until this launch's first read (KeptNetwork).
    @ObservationIgnored private var keptReadAt: Date?
    private(set) var members: [NetworkMember] = [] {
        didSet {
            rebuildMemberIndex()
            if !Self.sameRowMembers(oldValue, members) { clearRowCaches() }
        }
    }
    @ObservationIgnored private var memberByFID: [UInt64: NetworkMember] = [:]
    @ObservationIgnored private(set) var rowCache = PreparedRows()

    nonisolated struct PreparedRows: Sendable {
        fileprivate var casts: [CastCacheKey: FeedCast] = [:]
        fileprivate var cards: [LinkCardsCacheKey: [LinkCard]] = [:]
        var count: Int { casts.count }
    }
    // Polls and post-write reads can finish out of order. Compare their monotonic start times.
    @ObservationIgnored private var latestFeedRead: ContinuousClock.Instant?
    @ObservationIgnored private var appliedFeeds: [String: AppliedFeed] = [:]
    @ObservationIgnored private var appliedActivities: [String: AppliedActivity] = [:]
    @ObservationIgnored private var appliedStories: [String: AppliedStories] = [:]

    private static let rowCacheLimit = 512

    nonisolated fileprivate struct CastCacheKey: Hashable, Sendable {
        let hash: String
        let fid: UInt64
        let time: Int64
        let text: String
        let embeds: [NetworkPost.Embed]
        let mentions: [NetworkPost.Mention]
        let underCards: Bool
        /// Its text is its question alone, the poll's bars showing under it (`showsPollBars`).
        let poll: Bool

        // The post ID locates candidates cheaply. Synthesized equality still checks every field,
        // including an updated preview, member mentions or a rotated media link.
        func hash(into hasher: inout Hasher) {
            hasher.combine(hash)
            hasher.combine(underCards)
        }
    }

    nonisolated fileprivate struct LinkCardsCacheKey: Hashable, Sendable {
        let hash: String
        let embeds: [NetworkPost.Embed]

        func hash(into hasher: inout Hasher) { hasher.combine(hash) }
    }

    nonisolated private struct AppliedFeed: Sendable {
        let etag: String?
        let raw: [NetworkThread]
        let checked: [NetworkThread]
        let hasUnchecked: Bool
    }

    nonisolated private struct AppliedActivity: Sendable {
        let etag: String?
        let raw: [NetworkActivity.Item]
        let checked: [NetworkActivity.Item]
        let hasUnchecked: Bool
    }

    nonisolated private struct AppliedStories: Sendable {
        let etag: String?
        let raw: [NetworkStoryPerson]
        let checked: [NetworkStoryPerson]
        let hasUnchecked: Bool
    }

    private func rebuildMemberIndex() {
        var index = [UInt64: NetworkMember](minimumCapacity: members.count)
        var members = members
        #if DEBUG
        if WorstCase.isOn { members += WorstCase.members(host: selectedHost) }
        #endif
        for member in members where index[member.fid] == nil {
            index[member.fid] = member
        }
        memberByFID = index
    }

    /// Only handles and pictures enter a cast, including its quote. Activity times change
    /// the roster without changing the post or the cards below it.
    private static func sameRowMembers(_ old: [NetworkMember], _ new: [NetworkMember]) -> Bool {
        old.elementsEqual(new) { $0.fid == $1.fid && $0.username == $1.username && $0.avatar == $1.avatar }
    }

    private func acceptFeed(_ feed: AppliedFeed, for host: String, started: ContinuousClock.Instant) -> Bool {
        guard host == selectedHost, latestFeedRead.map({ $0 <= started }) ?? true else { return false }
        latestFeedRead = started
        appliedFeeds[host] = feed
        CastImages.feedRead()
        return true
    }

    private func clearRowCaches() {
        rowCache.casts.removeAll(keepingCapacity: true)
        rowCache.cards.removeAll(keepingCapacity: true)
    }

    private(set) var loading = false
    /// When the read under way started, for Debug's check on a stuck read.
    @ObservationIgnored private(set) var readStarted: Date?
    /// The read under way, and the network it's reading.
    @ObservationIgnored private var reading: (host: String, task: Task<Void, Never>)?
    /// When the selected network's members and name were last read.
    @ObservationIgnored private var slowReadAt: Date?
    /// Authors in the feed who weren't in the last members list read, such as someone who left.
    @ObservationIgnored private var lookedUp: Set<UInt64> = []
    private(set) var problem: String?
    /// What the network said to a build it no longer takes (426), for the alert that offers TestFlight. Once each
    /// time the app comes forward; the banner says it meanwhile.
    var updateAsked: String?
    /// The app went to the background, so a network that still refuses it says so once more.
    func askToUpdateAgain() { toldToUpdate = [] }
    /// Threads with a reply being written, or left in the field. Set up waits for them.
    var writingReplies: Set<UUID> = []
    /// An invite to the network showing was tapped: a member's card closes, so what the app says can be seen.
    var cardsClosed = 0
    @ObservationIgnored private var toldToUpdate: Set<String> = []
    /// When reads start again, for a problem that's the network's daily limit: trying before then can't help.
    private(set) var problemEnds: Date?
    /// Reads that couldn't reach the network, so one dropped request doesn't put up the banner.
    @ObservationIgnored private var outage = NetworkOutage()
    /// The quick try again after a read that couldn't reach the network, while the banner waits.
    @ObservationIgnored private var retry: Task<Void, Never>?
    /// Your posts whose links' cards this launch tried again to send, with when and how many times (`sendMissingPreviews`).
    @ObservationIgnored private var previewTries: [String: (at: Date, count: Int)] = [:]
    private(set) var lastRead: Date?
    /// You, as the selected network knows you.
    private(set) var you: NetworkMember?
    /// How long the selected network keeps posts, as it says, for the first-post tip.
    private(set) var retention: String?
    /// How many pictures a post can have on the selected network, as it says. Nil until it says, and from an
    /// older network, which takes 2 attachments in all.
    private(set) var maxPictures: Int?
    /// How many characters a post can have on the selected network, as it says. Nil until it says, and from
    /// an older network, which takes 280.
    private(set) var maxCharacters: Int?
    /// Whether the selected network has feedback on, so the composer offers @feedback first.
    private(set) var feedback = false
    /// Whether the selected network takes stories, as it says (NetworkStories).
    private(set) var storiesOn = false
    /// Low-priority pre-warm for the top unseen story rings' first images. Cancelled on network switch,
    /// when stories clear, or when a newer `takeStories` replaces it.
    @ObservationIgnored private var storyPrewarmTask: Task<Void, Never>?
    /// Off-main precompute for cached feed rows loaded by `takeKept`. Cancelled on network switch or next `takeKept`.
    @ObservationIgnored private var keptPrecomputeTask: Task<Void, Never>?
    @ObservationIgnored private let feedLookahead = FeedLookahead()
    /// Whether the selected network has the Lobby, as it says (NetworkLobby).
    private(set) var lobbyOn = false
    /// Whether its Lobby has the live room, which says when to read instead of the app asking every few seconds.
    private(set) var lobbyLiveOn = false
    /// A read of the open room is under way, and whether another was asked for meanwhile (`readLobby`).
    @ObservationIgnored private var lobbyReading = false
    @ObservationIgnored private var lobbyReadAgain = false
    /// Coalesces bursts of feed `"new"` signals from `GET /lobby/live?scope=feed` into at most one trailing refresh.
    @ObservationIgnored private var feedSignalRefreshing = false
    @ObservationIgnored private var feedSignalAgain = false
    /// When this app last said you were typing in the Lobby, and in which room (`typingInLobby`).
    @ObservationIgnored private var lobbyTyped: (room: ObjectIdentifier, at: ContinuousClock.Instant)?
    /// Whether the selected network takes polls, as `GET /network` says. Not kept between launches: a
    /// network from before refuses a poll.
    private(set) var pollsOn = false
    private(set) var memberPostsOn = false
    private(set) var lastDeletedPost: String?
    /// Whether the composer offers a poll here: on iPhone, on a network that takes them (NetworkPolls).
    var showsPolls: Bool { NetworkPolls.available && pollsOn }
    /// Detached rooms live only while a send or retry is outstanding. Never persist chat on disk.
    @ObservationIgnored private var pendingLobbies: [String: NetworkLobbyRoom] = [:]
    private(set) var lobby = NetworkLobbyRoom()
    /// The selected network's end-to-end encrypted chats, once it says it takes them or this device has some.
    private(set) var chats: NetworkChats?
    /// Whether chats show here.
    var showsChats: Bool { chats != nil }
    /// The selected network's live stories by person, as it last sent them, each checked against its
    /// author's signature. Empty where stories don't show.
    private(set) var stories: [NetworkStoryPerson] = []
    /// Stories watched on this device, seen at once here before the network's next answer says so.
    private(set) var seenStories: Set<String> = []
    /// Your own stories watched on this iPhone, by hash, with each story's time, on every network: until
    /// you watch one, your ring lights (NetworkStories.markingYours). Kept while the story is live.
    private var watchedYours: [String: Int64] = UserDefaults.standard.dictionary(forKey: watchedYoursKey) as? [String: Int64] ?? [:]
    /// The networks whose notifications step is done on this device: turned on, or Not Now.
    private var notificationsAskedHosts = Set(UserDefaults.standard.stringArray(forKey: notificationsAskedKey) ?? [])
    /// The networks where the composer's first-post tip is done on this device: posted to, or closed.
    private var firstPostTipHosts = Set(UserDefaults.standard.stringArray(forKey: firstPostTipKey) ?? [])
    /// A confirmation, such as Sent. It clears itself after a couple of seconds and is read out once,
    /// whichever screen is showing.
    var toast: String? {
        didSet {
            if toast != nil { toastSymbol = nil }
            toastTimer?.cancel()
            toastTimer = nil
            guard let toast else { return }
            Platform.announce(toast)
            toastTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(FatlineStyle.toastSeconds)) } catch { return }
                guard let self, self.toast == toast else { return }
                self.toast = nil
            }
        }
    }
    @ObservationIgnored private var toastTimer: Task<Void, Never>?
    /// The toast's symbol, when it isn't the check: the eye after a screenshot, the clock for a story that ended.
    private(set) var toastSymbol: String?

    /// Says a story is gone, with the clock rather than the check.
    func storyEnded(_ text: String) {
        toast = text
        toastSymbol = "clock.circle.fill"
    }

    /// After a screenshot of a network that leaves something out of them, says so, as a toast.
    func screenshotTaken(_ rule: ScreenshotRule) {
        switch rule {
        case .allowed: return
        case .names: toast = "Names hidden"
        case .posts: toast = "Screenshots are off"
        }
        toastSymbol = "eye.slash.circle.fill"
    }

    // What's new, by host: the newest post by someone else and the newest activity, against the
    // newest of each that was on screen. Seen times are kept, so a dot survives quitting.
    private var newestPost: [String: Int64] = [:]
    private var newestActivity: [String: Int64] = [:]
    private var seenPosts: [String: Int64] = UserDefaults.standard.dictionary(forKey: seenPostsKey) as? [String: Int64] ?? [:]
    private var seenActivity: [String: Int64] = UserDefaults.standard.dictionary(forKey: seenActivityKey) as? [String: Int64] ?? [:]
    /// How many replies and mentions in each network came after the newest Activity showed, for the
    /// count on iPhone's Activity tab. Known only after a read of Activity's list.
    private var unseenActivity: [String: Int] = [:]
    /// The newest like Activity has shown, on iPhone. Likes have a seen time of their own, so a like
    /// newer than every reply doesn't hide a reply's New, nor a reply a like's. They never reach the
    /// dot or the count on the tab: the poll reads them only to keep Activity's list (`keptActivity`).
    private var seenLikes: [String: Int64] = UserDefaults.standard.dictionary(forKey: seenLikesKey) as? [String: Int64] ?? [:]
    /// The newest join Activity has shown, on iPhone, the way likes have theirs: joins never reach the dot
    /// or the count either.
    private var seenJoins: [String: Int64] = UserDefaults.standard.dictionary(forKey: seenJoinsKey) as? [String: Int64] ?? [:]
    /// How far each network was last told Activity was read here, or said it was read anywhere, so it's
    /// told only when that moves (`tellActivitySeen`). What clears it: nothing; a launch starts empty
    /// and tells once, which moves nothing at the network if nothing's new.
    @ObservationIgnored private var toldActivity: [String: Int64] = [:]
    /// How far each network's Notification Center replies and mentions were last cleared this launch
    /// (`clearActivityBadge`). What clears it: `forgetSeen` (when a network leaves or everything is forgotten).
    @ObservationIgnored private var badgeClearedUpTo: [String: Int64] = [:]
    /// Called with a network and a time when Activity was read up to it (here or on another device),
    /// so its replies and mentions up to it can leave Notification Center.
    @ObservationIgnored var activityReadElsewhere: ((String, Int64) -> Void)?

    /// How signed-in requests go out: the shared HTTP session, or a stand-in in tests (`FakeNetwork`).
    nonisolated let transport: NetworkClient.Transport

    init() {
        approvals = .shared
        transport = { try await HTTP.loadResponse($0) }
        #if DEBUG
        // `-FatlineForgetNetworks YES` starts with no networks and no device key, for testing.
        if UserDefaults.standard.bool(forKey: "FatlineForgetNetworks") {
            Self.forgetAll()
            seenPosts = [:]
            seenActivity = [:]
            seenLikes = [:]
            seenJoins = [:]
            notificationsAskedHosts = []
            firstPostTipHosts = []
            watchedYours = [:]
        }
        #endif
        // Where a launch's time goes (`PerfMetrics.launchPhase`): the Keychain, the kept feed, and all of this.
        let initStarted = ContinuousClock.now
        memberships = (try? NetworkKeychain.memberships.load()) ?? []
        PerfMetrics.shared.launchPhase(.launchKeychainMs, since: initStarted)
        let saved = UserDefaults.standard.string(forKey: Self.selectedKey)
        turnedDown = judged()
        // None saved, one this device has left, or one this build doesn't open: the first it opens shows instead.
        selectedHost = opened.contains { $0.host == saved } ? saved : (opened.first ?? memberships.first)?.host
        #if DEBUG && targetEnvironment(simulator)
        // The offline UI test has no network response to advertise Chat.
        if LaunchBenchmark.active, selectedHost == LaunchBenchmark.host, UserDefaults.standard.bool(forKey: "FatlineSeedLobby") {
            lobbyOn = true
            // Enough lines to scroll, two people's and yours.
            let now = Int64(Date.now.timeIntervalSince1970), you = memberships.first { $0.host == selectedHost }?.fid ?? 0
            lobby.take(NetworkLobbyPage(lines: (Int64(1)...24).map { (id: Int64) in
                let who: (fid: UInt64, name: String) = id % 4 == 0 ? (you, "you") : id % 4 == 3 ? (9_002, "ola") : (9_001, "jun")
                return NetworkLobbyLine(id: id, fid: who.fid, username: who.name, avatar: nil, time: now - (25 - id) * 60,
                                        text: id % 3 == 0 ? "We’ll wait by the bridge until ten past, then walk on" : "Meet at the corner \(id)",
                                        ends: now + 3600)
            }, here: []), now: now)
        }
        #endif
        sharesSessions = true
        openChats(offered: false)
        syncShareDestinations(initial: true)
        let keptStarted = ContinuousClock.now
        takeKept(selectedHost)
        PerfMetrics.shared.launchPhase(.launchKeptMs, since: keptStarted)
        if let host = selectedHost, !turnedDown.contains(host) { HTTP.prewarm(host: host) }
        PerfMetrics.shared.modelInit(since: initStarted)
    }

    /// For tests that count requests: these memberships, the first showing, and no device key. Nothing is
    /// read from the keychain, and every signed-in request goes through `transport`. A membership with a
    /// token good for a while never signs in, so nothing is written to the keychain either.
    init(memberships: [NetworkMembership], approvals: ApprovedNetworks = .open, transport: @escaping NetworkClient.Transport) {
        self.approvals = approvals
        self.transport = transport
        self.memberships = memberships
        turnedDown = judged()
        selectedHost = (opened.first ?? memberships.first)?.host
        takeKept(selectedHost)
    }

    var selected: NetworkMembership? { memberships.first { $0.host == selectedHost } }

    /// A refreshed token is fine. A different sign-in at the same address is not.
    private func current(_ origin: NetworkMembership) -> NetworkMembership? {
        memberships.first { $0.host == origin.host && $0.fid == origin.fid && $0.signInKey == origin.signInKey && $0.status == .approved }
    }

    func isSelected(_ origin: NetworkMembership) -> Bool {
        selectedHost == origin.host && current(origin) != nil
    }

    /// Whether `host`'s notifications step is done on this device.
    func notificationsAsked(_ host: String) -> Bool { notificationsAskedHosts.contains(host) }

    func askedNotifications(_ host: String) {
        guard notificationsAskedHosts.insert(host).inserted else { return }
        UserDefaults.standard.set(notificationsAskedHosts.sorted(), forKey: Self.notificationsAskedKey)
    }

    /// The composer's tip for the selected network, until a post from this device or its ×. It waits
    /// for the network's first read, which says how long it keeps posts.
    func firstPostTip(for host: String) -> NetworkFirstPostTip? {
        guard host == selectedHost, let membership = selected, membership.status == .approved,
              let retention, !firstPostTipHosts.contains(host) else { return nil }
        return NetworkFirstPostTip(name: membership.title, retention: retention)
    }

    func firstPostTipDone(_ host: String) {
        guard firstPostTipHosts.insert(host).inserted else { return }
        UserDefaults.standard.set(firstPostTipHosts.sorted(), forKey: Self.firstPostTipKey)
    }

    func select(_ host: String?) {
        guard host != selectedHost else { return }
        cancelNotificationRead()
        let signpost = PerfSignposts.begin("networkSwitch", host ?? "none")
        let switchStarted = ContinuousClock.now
        defer {
            PerfSignposts.end("networkSwitch", signpost)
            if host != nil { PerfMetrics.shared.record(.networkSwitch, since: switchStarted) }
        }
        if let previous = selected, !lobby.outgoing.isEmpty {
            lobby.leaveScreen()
            pendingLobbies[previous.host] = lobby
        }
        lobbyTyped = nil
        lobby = host.flatMap { pendingLobbies.removeValue(forKey: $0) } ?? NetworkLobbyRoom()
        selectedHost = host
        UserDefaults.standard.set(host, forKey: Self.selectedKey)
        browsers = []
        takeKept(host)
        you = nil
        retention = nil
        maxPictures = nil
        maxCharacters = nil
        feedback = false
        openChats(offered: false)
        lobbyOn = false
        lobbyLiveOn = false
        pollsOn = false
        memberPostsOn = false
        lastDeletedPost = nil
        stories = []
        seenStories = []
        storyPrewarmTask?.cancel()
        storyPrewarmTask = nil
        feedLookahead.cancel()
        problem = nil
        problemEnds = nil
        outage = NetworkOutage()
        retry?.cancel()
        retry = nil
        lastRead = nil
        slowReadAt = nil
        lookedUp = []
    }

    // MARK: What's new

    /// Replies to you and mentions of you that the selected network has and Activity hasn't shown, and
    /// on iPhone quotes and browsers signed in to your account.
    var hasNewActivity: Bool {
        guard let host = selectedHost else { return false }
        return (newestActivity[host] ?? 0) > (seenActivity[host] ?? .max)
    }

    /// How many of those there are: at least 1 while there's news, 0 without.
    var newActivityCount: Int {
        guard hasNewActivity, let host = selectedHost else { return 0 }
        return max(1, unseenActivity[host] ?? 0)
    }

    /// New posts or activity in a network that isn't showing.
    func hasNews(_ host: String) -> Bool {
        guard host != selectedHost else { return false }
        return (newestPost[host] ?? 0) > (seenPosts[host] ?? .max) || (newestActivity[host] ?? 0) > (seenActivity[host] ?? .max)
    }

    /// Whether any network other than the one showing has something new.
    var othersHaveNews: Bool { opened.contains { $0.status == .approved && hasNews($0.host) } }

    /// The newest reply or mention Activity has shown for the selected network. Anything after it is new.
    var activitySeen: Int64? { selectedHost.flatMap { seenActivity[$0] } }
    /// Each network's newest seen Activity time, for reconciling Notification Center on launch and foreground.
    var activitySeenByHost: [String: Int64] { seenActivity }
    /// The newest like Activity has shown for the selected network, by when it was liked. Likes after it are new.
    var likesSeen: Int64? { selectedHost.flatMap { seenLikes[$0] } }
    /// The newest join Activity has shown for the selected network. Joins after it are new.
    var joinsSeen: Int64? { selectedHost.flatMap { seenJoins[$0] } }

    func markActivitySeen() {
        guard let host = selectedHost, let newest = newestActivity[host] else { return }
        if (seenActivity[host] ?? 0) < newest {
            seenActivity[host] = newest
            UserDefaults.standard.set(seenActivity, forKey: Self.seenActivityKey)
        }
        if unseenActivity[host] != 0 { unseenActivity[host] = 0 }
        let upTo = seenActivity[host] ?? newest
        if upTo > 0 {
            badgeClearedUpTo[host] = max(badgeClearedUpTo[host] ?? 0, upTo)
            activityReadElsewhere?(host, upTo)
        }
        tellActivitySeen(host)
    }

    /// Activity was on screen here: the network hears how far, by the newest reply, mention, like or join
    /// it showed, so the member's other devices count it read and clear its notifications. Only when that
    /// moved; one that doesn't get through waits for the next newer one.
    private func tellActivitySeen(_ host: String) {
        let upTo = [seenActivity[host], seenLikes[host], seenJoins[host]].compactMap { $0 }.max() ?? 0
        guard upTo > (toldActivity[host] ?? 0) else { return }
        toldActivity[host] = upTo
        Task { _ = try? await signedIn(host) { try await $0.setActivitySeen(upTo) } }
    }

    /// Activity read on another device up to `time`, as the network's `seen` or a quiet push says: what
    /// came up to it is seen here too, so its dot and count go. Answers whether anything moved.
    @discardableResult
    func readElsewhere(_ host: String, upTo time: Int64) -> Bool {
        guard time > 0, memberships.contains(where: { $0.host == host }) else { return false }
        if (toldActivity[host] ?? 0) < time { toldActivity[host] = time }
        var moved = false
        if (seenActivity[host] ?? 0) < time {
            seenActivity[host] = time
            UserDefaults.standard.set(seenActivity, forKey: Self.seenActivityKey)
            moved = true
        }
        if (seenLikes[host] ?? 0) < time {
            seenLikes[host] = time
            UserDefaults.standard.set(seenLikes, forKey: Self.seenLikesKey)
        }
        if (seenJoins[host] ?? 0) < time {
            seenJoins[host] = time
            UserDefaults.standard.set(seenJoins, forKey: Self.seenJoinsKey)
        }
        // Nothing newer than it: nothing unseen. Otherwise the next read of Activity counts again (`note`).
        if moved, (newestActivity[host] ?? 0) <= time, unseenActivity[host] != 0 { unseenActivity[host] = 0 }
        return moved
    }

    /// Records what a network has. The first look at a network counts as seen, so joining shows no dots.
    /// Without `activity`, as after a read of the feed alone, what's known about Activity stays.
    /// `seen` is how far Activity was read on any device, as the network says.
    private func note(_ host: String, posts: [NetworkPost], activity: [NetworkActivity.Item]? = nil,
                      browsers: [NetworkBrowserNote] = [], seen: Int64? = nil, fid: UInt64) {
        let newestPost = posts.first { $0.fid != fid }?.time ?? 0
        if self.newestPost[host] != newestPost { self.newestPost[host] = newestPost }
        if host == selectedHost || seenPosts[host] == nil {
            let nextSeen = max(newestPost, posts.first?.time ?? 0)
            if seenPosts[host] != nextSeen {
                seenPosts[host] = nextSeen
                UserDefaults.standard.set(seenPosts, forKey: Self.seenPostsKey)
            }
        }
        if host == selectedHost, feedOnScreen { feedRead(host, upTo: max(newestPost, posts.first?.time ?? 0)) }
        guard let activity else { return }
        // A browser signed in to your account is news as a reply is, by when a device approved it.
        let news = NetworkActivityEntry.News(items: activity, browsers: browsers)
        let newestActivity = news.newest
        if self.newestActivity[host] != newestActivity { self.newestActivity[host] = newestActivity }
        if let seen, seen > 0 {
            let moved = readElsewhere(host, upTo: seen)
            if moved || (badgeClearedUpTo[host] ?? 0) < seen {
                badgeClearedUpTo[host] = max(badgeClearedUpTo[host] ?? 0, seen)
                activityReadElsewhere?(host, seen)
            }
        }
        if seenActivity[host] == nil {
            seenActivity[host] = newestActivity
            UserDefaults.standard.set(seenActivity, forKey: Self.seenActivityKey)
        }
        let seen = seenActivity[host] ?? .max
        let unseen = news.unseen(after: seen)
        if unseenActivity[host] != unseen { unseenActivity[host] = unseen }
    }

    // MARK: Read, for twice-a-day summaries

    /// iPhone: the app is active with nothing over it, such as Add Network.
    @ObservationIgnored var appInFront = false {
        didSet {
            guard appInFront != oldValue else { return }
            if appInFront {
                // Reads that failed before the app left say nothing about now (`NetworkOutage`).
                inFrontSince = .now
                outage = NetworkOutage()
                // Back after a read, so not this launch: the read this starts is a wake's (`read`).
                if lastRead != nil { wokeAt = .now }
            }
            feedMayHaveCome()
        }
    }
    /// iPhone: when the app last came forward. A read from before it was cut off as iOS suspended the app,
    /// so its failure isn't the network being down, and time away never counts toward the banner.
    @ObservationIgnored private var inFrontSince: Date?
    /// iPhone: when the app came back after a read, until the read that starts. A read started within
    /// `wakeReadSeconds` of it is timed as a wake's; a later one (a blip of `.inactive` waits out the
    /// minute, `PollRestart`) as a poll's.
    @ObservationIgnored private var wokeAt: Date?
    static let wakeReadSeconds: TimeInterval = 5
    /// The network whose feed is the screen in front: Home, or a post opened from it, with no Settings or
    /// composer over it.
    @ObservationIgnored private var feedShowing: String? {
        didSet { if feedShowing != oldValue { feedMayHaveCome() } }
    }
    /// Only while the selected network's feed is on screen does reading it count as read for twice-a-day
    /// summaries, and clear its new-post notifications.
    private var feedOnScreen: Bool { appInFront && feedShowing != nil && feedShowing == selectedHost }
    /// Called with the network whose feed was on screen, so its new-post notifications can go.
    @ObservationIgnored var postsRead: ((String) -> Void)?
    @ObservationIgnored private var seenReports = SeenReports()

    /// A network's screen says whether its feed is the one in front. One going away only clears its own,
    /// so the next network's coming in first doesn't get undone.
    func feedShows(_ host: String, _ showing: Bool) {
        if showing { feedShowing = host } else if feedShowing == host { feedShowing = nil }
    }

    /// Coming back to a feed, from Activity or Settings or the app coming forward, reads what it shows.
    /// A kept feed, before this launch's first read, never counts: what came since isn't in it.
    private func feedMayHaveCome() {
        guard feedOnScreen, lastRead != nil, let host = selectedHost, let newest = posts.first?.time else { return }
        feedRead(host, upTo: newest)
    }

    private func feedRead(_ host: String, upTo time: Int64) {
        seenReports.show(host, upTo: time)
        if let due = seenReports.due(host) { tellSeen(host, due) }
        postsRead?(host)
    }

    /// On going to the background: every network told what its feed showed, without waiting out the minute.
    func reportSeenNow() {
        for (host, time) in seenReports.allDue() { tellSeen(host, time) }
    }

    /// `PUT /me/seen`. One that doesn't get through waits for the next newer post; the worst it does is an
    /// extra summary.
    private func tellSeen(_ host: String, _ time: Int64) {
        Task { _ = try? await signedIn(host) { try await $0.setSeen(time) } }
    }

    private static let checksAtOnce = 4

    nonisolated private struct OtherCheck: Sendable {
        let host: String
        let fid: UInt64
        let posts: [NetworkPost]
        let activity: [NetworkActivity.Item]
        let browsers: [NetworkBrowserNote]
        let seen: Int64?
    }

    /// Looks for news in the networks that aren't showing.
    func checkOthers() async {
        let others = opened.filter { $0.status == .approved && $0.host != selectedHost }
        guard !others.isEmpty else { return }
        await withTaskGroup(of: OtherCheck?.self) { group in
            var started = 0
            for membership in others {
                if started >= Self.checksAtOnce, let done = await group.next() {
                    if let done { applyOtherCheck(done) }
                }
                started += 1
                group.addTask { [weak self] in
                    await self?.fetchOther(membership)
                }
            }
            while let done = await group.next() {
                if let done { applyOtherCheck(done) }
            }
        }
    }

    private func fetchOther(_ membership: NetworkMembership) async -> OtherCheck? {
        // Activity asked as the network's first read asks it once it's chosen (`read`), stories and all,
        // so that read sends this answer's ETag and an unchanged page comes back a 304.
        let wereOn = await storiesWereOn(membership.host)
        let stories = NetworkStories.available && wereOn
        guard let (posts, activity) = try? await signedIn(membership.host, { client in
            async let page = Self.readFeed(client)
            async let activity = client.activityPage(likes: true,
                                                     quotes: true,
                                                     stories: stories,
                                                     browsers: true,
                                                     joins: true)
            return try await (NetworkThread.posts(in: page.value.threads), activity)
        }) else { return nil }
        return OtherCheck(host: membership.host, fid: membership.fid, posts: posts,
                          activity: activity.items.filter { !$0.isLike },
                          browsers: activity.browsers, seen: activity.seen)
    }

    /// Whether each network took stories when last read, as its kept copy says (`KeptNetwork.Kept.storiesOn`),
    /// which is what its first read uses once it's chosen (`takeKept`). Read from the kept copy, off the
    /// main actor, once a launch for a network not shown yet; kept up to date as a network is kept or
    /// shown. What clears it: a network leaving this device (`remove`), and forgetting everything.
    @ObservationIgnored private var storiesOnByHost: [String: Bool] = [:]

    private func storiesWereOn(_ host: String) async -> Bool {
        if let known = storiesOnByHost[host] { return known }
        let kept = await Task.detached(priority: .utility) { KeptNetwork.shared.load(host).storiesOn ?? false }.value
        // A network kept or shown meanwhile knows better.
        if let known = storiesOnByHost[host] { return known }
        storiesOnByHost[host] = kept
        return kept
    }

    private func applyOtherCheck(_ done: OtherCheck) {
        guard memberships.contains(where: { $0.host == done.host && $0.status == .approved }) else { return }
        note(done.host, posts: done.posts, activity: done.activity, browsers: done.browsers,
             seen: done.seen, fid: done.fid)
    }

    // MARK: Joining

    /// What joining a network came to, for the screen after it.
    struct JoinResult: Hashable, Sendable {
        let host: String
        let status: NetworkMembership.Status
    }

    /// A network this device is in already, let in: it shows, with "You're already in", and nothing is
    /// sent, so no way in replaces the membership it has there. Nil for any other.
    func alreadyIn(_ host: String) -> JoinResult? {
        guard let membership = memberships.first(where: { $0.host == host && $0.status == .approved }) else { return nil }
        toast = "You’re already in \(membership.title)"
        return JoinResult(host: host, status: .approved)
    }

    /// Joins `host` with a network key `signer` approves: a device key the network already knows
    /// (`-FatlineJoin`), which the membership keeps.
    private func join(host: String, signer: NetworkDeviceSigner) async throws -> JoinResult {
        try await checkApproval(adding: host)
        // Where this device hears from the network, once iOS lets notifications show, so a request
        // that waits hears "You're in."
        var target: PushTarget?
        if let push, let token = pushToken, pushAllowed { target = try? await push.prepare(host: host, name: host, token: token) }
        let joined: (membership: NetworkMembership, pushTaken: Bool)
        do {
            joined = try await NetworkClient.joinTellingPush(host: host, signer: signer, push: target)
        } catch {
            if let target { await push?.discard(target) }
            throw error
        }
        var membership = joined.membership
        membership.accounts = true
        if membership.status == .approved { membership = try await NetworkClient(membership: membership).signIn() }
        let result = try await finishSignIn(membership, tellPush: target == nil)
        if var target {
            if joined.pushTaken, let saved = memberships.first(where: { $0.host == host }), saved.status != .refused {
                target.name = saved.title
                await pushWork { model in try? model.push?.keep(target) }
            } else {
                await push?.discard(target)
            }
        }
        return result
    }

    // MARK: Passkey sign-in

    /// A network tells a member's other devices when a new one signs in. A handle this device had there before,
    /// which the relay still has, would make it hear of itself, so that goes first, once the passkey has said yes.
    /// A relay that's slow to answer doesn't hold up the sign-in.
    func quietBeforeSignIn(_ host: String, atMost: Duration = .seconds(3)) async {
        guard let push, push.hasAny(host) else { return }
        let (done, over) = AsyncStream<Void>.makeStream()
        Task {
            await pushWork { _ in await push.stop(host, tellNetwork: false) }
            over.finish()
        }
        let limit = Task {
            try? await Task.sleep(for: atMost)
            over.finish()
        }
        for await _ in done {}
        limit.cancel()
    }

    /// Signs this device in to `host` with a passkey: a device key for this network alone, which the
    /// passkey lets in via `POST /passkeys/signin`, then `POST /join` and `POST /session`.
    func signInWithPasskey(host: String, assert: @escaping @Sendable (PasskeyUseOptions) async throws -> PasskeyAssertion) async throws -> JoinResult {
        if let already = alreadyIn(host) { return already }
        try await checkApproval(adding: host)
        let key = Curve25519.Signing.PrivateKey()
        let pqKey = try PQKey.make()
        let options = try await NetworkClient.passkeySignInOptions(host: host, deviceKey: key.publicKey.rawRepresentation, transport: transport)
        let assertion = try await assert(options)
        await quietBeforeSignIn(host)
        let account = try await NetworkClient.passkeySignIn(host: host, challenge: options.challenge, assertion: assertion,
                                                            deviceKey: key, devicePqKey: pqKey, transport: transport)
        return try await finishSignIn(host, account, key: key, pqKey: pqKey)
    }

    /// Signs this device in to `host` with a pass from Fatline's account service (`pass`, given the new
    /// device key), via `POST /fatline-account/signin`. From there it's the same as any passkey.
    func signInWithFatline(host: String, pass: (Data) async throws -> String) async throws -> JoinResult {
        if let already = alreadyIn(host) { return already }
        try await checkApproval(adding: host)
        let key = Curve25519.Signing.PrivateKey()
        let pqKey = try PQKey.make()
        let allowed = try await pass(key.publicKey.rawRepresentation)
        await quietBeforeSignIn(host)
        let account = try await NetworkClient.fatlineSignIn(host: host, pass: allowed,
                                                            deviceKey: key, devicePqKey: pqKey, transport: transport)
        return try await finishSignIn(host, account, key: key, pqKey: pqKey)
    }

    /// Someone on their way in to `host` with an invite and their Fatline passkey: the keys this device will
    /// keep there, and what opens the account under any username, so one that's taken costs no second Face ID.
    struct FatlineJoining: Sendable {
        let host: String
        fileprivate let key: Curve25519.Signing.PrivateKey
        fileprivate let pqKey: PQKey
        fileprivate let joinPass: String
    }

    /// Asks `host` who holds `pass`, a `join` pass from the account service. A member already is signed in.
    func startFatlineJoin(host: String, pass: (Data) async throws -> String) async throws -> (signedIn: JoinResult?, joining: FatlineJoining?) {
        if let already = alreadyIn(host) { return (already, nil) }
        try await checkApproval(adding: host)
        let key = Curve25519.Signing.PrivateKey()
        let pqKey = try PQKey.make()
        let allowed = try await pass(key.publicKey.rawRepresentation)
        await quietBeforeSignIn(host)
        switch try await NetworkClient.fatlineCheck(host: host, pass: allowed,
                                                    deviceKey: key, devicePqKey: pqKey, transport: transport) {
        case .member(let account): return (try await finishSignIn(host, account, key: key, pqKey: pqKey), nil)
        case .open(let joinPass): return (nil, FatlineJoining(host: host, key: key, pqKey: pqKey, joinPass: joinPass))
        }
    }

    /// Opens the account with an invite, and signs this device in to it.
    func finishFatlineJoin(_ joining: FatlineJoining, invite: String, username: String) async throws -> JoinResult {
        let account = try await NetworkClient.openAccount(host: joining.host, invite: invite, username: username, joinPass: joining.joinPass,
                                                          deviceKey: joining.key, devicePqKey: joining.pqKey, transport: transport)
        return try await finishSignIn(joining.host, account, key: joining.key, pqKey: joining.pqKey)
    }

    /// A network's name and picture before anyone signs in there. Nil when it doesn't answer.
    func look(_ host: String) async -> NetworkLook? {
        accepted(try? await NetworkClient.look(host: host, transport: transport), host)
    }

    /// The network an invite is for, or the network's words for one that's no good.
    func look(_ host: String, invite: String) async throws -> NetworkLook? {
        accepted(try await NetworkClient.look(host: host, invite: invite, transport: transport), host)
    }

    private func accepted(_ look: NetworkLook?, _ host: String) -> NetworkLook? {
        guard var look else { return nil }
        look.name = NetworkMembership.acceptedName(look.name, host: host, others: memberships)
        return look
    }

    /// What this member's Fatline passkey is called: their username on `host`, or as networks say it, their
    /// number there for someone with none.
    func passkeyName(on host: String) -> String? {
        guard let membership = memberships.first(where: { $0.host == host }) else { return nil }
        // Someone with no username goes by `!` and their number, which no passkey can be called.
        let name = [membership.username, host == selectedHost ? you?.username : nil].compactMap { $0 }.first { !$0.isEmpty && !$0.hasPrefix("!") }
        return name ?? "member-\(membership.fid)"
    }

    /// Adds the Fatline passkey to this member's account on `host`. `pass` asks the account service to let this
    /// iPhone's device key there do it. A network that doesn't take it, or has it already, is left alone.
    func linkFatline(_ host: String, pass: @escaping @MainActor (_ host: String, _ deviceKey: Data) async throws -> String) async throws {
        guard let own = memberships.first(where: { $0.host == host })?.ownDeviceKey else { throw NetworkError.notSignedIn }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: own).publicKey.rawRepresentation
        let linked: Bool? = try await signedIn(host) { client in
            let linked = try await client.info().you.fatlineLinked
            guard linked == false else { return linked }
            do {
                try await client.linkFatline(pass: try await pass(host, key))
            } catch let refusal as NetworkRefusal where refusal.code == "fatline-linked" {
                // From another device, just now. Otherwise the passkey is someone else's here.
                guard try await client.info().you.fatlineLinked == true else { throw refusal }
            }
            return true
        }
        guard var membership = memberships.first(where: { $0.host == host }) else { return }
        // One that wasn't showing when it began taking the Fatline passkey is told now, as `read` tells the one showing.
        let began = membership.fatlineLinked == nil && linked != nil
        membership.fatlineLinked = linked
        if linked == true { membership.setUpRequired = nil }
        _ = try update(membership)
        if began { Task { await tellPush(host) } }
    }

    /// Which passkeys `host` takes, as `GET /` says now. Nil when it doesn't answer.
    func passkeyFlags(_ host: String) async -> NetworkRootFlags? {
        try? await NetworkClient.rootFlags(host: host, transport: transport)
    }

    private func finishSignIn(_ host: String, _ account: NetworkAccount, key: Curve25519.Signing.PrivateKey, pqKey: PQKey) async throws -> JoinResult {
        let membership = try await NetworkClient.joinWithDeviceKey(host: host, fid: account.fid, username: account.username,
                                                                   deviceKey: key, devicePqKey: pqKey, devicePqOn: account.pq == true,
                                                                   transport: transport)
        return try await finishSignIn(membership)
    }

    /// Saves a newly joined membership with the network's name, and tells the network where this
    /// device hears from it, unless `tellPush` is false because the join carried that already.
    private func finishSignIn(_ joined: NetworkMembership, tellPush: Bool = true) async throws -> JoinResult {
        var membership = joined
        let host = membership.host
        if membership.status == .approved {
            let client = NetworkClient(membership: membership, transport: transport)
            if let info = try? await client.info() {
                membership.name = NetworkMembership.acceptedName(info.name, host: host, others: memberships)
                membership.isAdmin = info.you.role == "admin"
                membership.icon = info.icon
                membership.iconDark = info.iconDark
                membership.fatlineLinked = info.you.fatlineLinked
                membership.oldPasskeysOff = info.oldPasskeysOff
                membership.setUpRequired = info.setUpRequired
            }
            // Its answer isn't used here, but it keeps the members page and its ETag (`NetworkAnswers`),
            // so the first read of Members after joining comes back unchanged.
            _ = try? await client.members()
        }
        try add(membership)
        if tellPush && membership.status == .approved {
            // iOS gave the token, or let notifications show, while this join was under way: after the
            // sync that would have told this network, so it's told now. A target kept for this host is
            // from before this join's network key, so the network doesn't know it.
            await pushWork { model in
                guard let push = model.push, let token = model.pushToken, model.pushAllowed,
                      let joined = model.memberships.first(where: { $0.host == host && $0.status == .approved }) else { return }
                await push.stop(host, tellNetwork: false)
                try? await push.apply(joined, token: token)
            }
        }
        return JoinResult(host: host, status: membership.status)
    }

    /// Makes a passkey for this member on `host` and keeps it there. `make` shows the passkey sheet.
    /// `label` says what made it, such as "iPhone".
    func makePasskey(on host: String, label: String? = nil, make: (PasskeyMakeOptions) async throws -> PasskeyMade) async throws -> NetworkPasskey {
        let options = try await signedIn(host) { try await $0.passkeyOptions() }
        let made = try await make(options)
        let kept = try await signedIn(host) { try await $0.addPasskey(made, label: label) }
        passkeyWrote(host)
        return kept
    }

    /// Passkeys saved, checked or removed on this device, by network.
    @ObservationIgnored private(set) var passkeyWrites: [String: Int] = [:]

    private func passkeyWrote(_ host: String) { passkeyWrites[host, default: 0] += 1 }

    /// Checks one of this member's passkeys on `host`: options, the sheet (`assert`), then the network
    /// verifies the answer. No device is let in. Throws `PasskeySheet`'s cancel as it comes, and anything
    /// else as a `PasskeyCheckResult` failure with the network's words.
    func checkPasskey(on host: String, hasPasskeys: Bool,
                      assert: (PasskeyUseOptions) async throws -> PasskeyAssertion) async throws -> PasskeyChecked {
        let options: PasskeyUseOptions
        do {
            options = try await signedIn(host) { try await $0.passkeyCheckOptions() }
        } catch {
            throw PasskeyCheckFailure(result: .from(error, atOptions: true, hasPasskeys: hasPasskeys))
        }
        let assertion = try await assert(options)
        // Sent, so the network may have marked it used whatever it answers.
        defer { passkeyWrote(host) }
        do {
            return try await signedIn(host) { try await $0.checkPasskey(assertion) }
        } catch {
            throw PasskeyCheckFailure(result: .from(error, atOptions: false, hasPasskeys: hasPasskeys))
        }
    }

    /// This member's passkeys on `host`.
    func passkeys(on host: String) async throws -> [NetworkPasskey] {
        try await signedIn(host) { try await $0.passkeys() }
    }

    func removePasskey(_ id: String, on host: String) async throws {
        defer { passkeyWrote(host) }
        try await signedIn(host) { try await $0.removePasskey(id) }
    }

    /// Whether members can make passkeys on `host`, as it says now: `passkeys`, or `accounts`, which implies
    /// it. What Settings › Passkeys reads.
    @discardableResult
    func checkPasskeys(_ host: String) async -> Bool? {
        guard let flags = await readRoot(host) else { return memberships.first { $0.host == host }?.takesPasskeys }
        return flags.passkeys
    }

    /// `GET /`, kept with the membership. A network that says neither is remembered for this launch, so it
    /// isn't asked again each time a screen looks. One that doesn't answer in `accountsWait` counts as not
    /// saying. `GET /` has no limit a minute.
    private func readRoot(_ host: String) async -> NetworkRootFlags? {
        if noAccountsThisLaunch.contains(host) { return NetworkRootFlags(accounts: false, passkeys: false) }
        let asked = await withTaskGroup(of: NetworkRootFlags?.self) { group in
            group.addTask { try? await NetworkClient.rootFlags(host: host) }
            group.addTask {
                try? await Task.sleep(for: Self.accountsWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let flags = asked else { return nil }
        if !flags.accounts && !flags.passkeys { noAccountsThisLaunch.insert(host) }
        if var membership = memberships.first(where: { $0.host == host }),
           membership.accounts != flags.accounts || membership.passkeys != flags.passkeys {
            membership.accounts = flags.accounts
            membership.passkeys = flags.passkeys
            _ = try? update(membership)
        }
        return flags
    }

    /// How long the accounts check waits for an answer, so an unreachable network doesn't hold Checking….
    static let accountsWait: Duration = .seconds(8)
    @ObservationIgnored private var noAccountsThisLaunch: Set<String> = []

    /// For a network that's waiting on the admin: asks whether they've decided.
    func checkAgain(_ host: String) async {
        guard let membership = memberships.first(where: { $0.host == host }) else { return }
        do {
            let updated = try await signInMending(membership)
            guard try saveSignedIn(updated, replacing: membership) else { return }
            if updated.status == .approved {
                await refresh()
                await syncPush()
            }
        } catch is CancellationError {
            return
        } catch {
            problem = error.localizedDescription
        }
    }

    #if DEBUG
    /// Networks joined with a device key from a key file the scripts share (`-FatlineJoin`). The move to
    /// ML-DSA keys leaves that device alone on them, on this launch and every later one: moving it keeps the
    /// new seed only in this build, and the key file can't join after. Their network keys still move.
    private static let launchKeyHostsKey = "FatlineLaunchKeyHosts"
    static func joinedFromLaunchKeyFile(_ host: String) -> Bool {
        UserDefaults.standard.stringArray(forKey: launchKeyHostsKey)?.contains(host) ?? false
    }
    private static func noteLaunchKeyFile(_ host: String) {
        let hosts = UserDefaults.standard.stringArray(forKey: launchKeyHostsKey) ?? []
        if !hosts.contains(host) { UserDefaults.standard.set(hosts + [host], forKey: launchKeyHostsKey) }
    }
    #else
    static func joinedFromLaunchKeyFile(_ host: String) -> Bool { false }
    #endif

    #if DEBUG
    /// `-FatlineJoin "host=keyfile,host=keyfile"` joins each network as that key file's member, whose
    /// device the network already knows (such as `npm run demo:phone`).
    /// A bare `host`, with `-FatlineDeviceKeyFile path`, joins as that key file's member: the walkthrough
    /// video's viewer on the demo network.
    func joinFromLaunch() async {
        guard let list = UserDefaults.standard.string(forKey: "FatlineJoin") else { return }
        for entry in list.split(separator: ",").map(String.init) {
            let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 1, case (let host?, nil) = Self.parse(parts[0]) {
                guard !memberships.contains(where: { $0.host == host }),
                      let path = UserDefaults.standard.string(forKey: "FatlineDeviceKeyFile"),
                      let signer = Self.launchSigner(at: path) else { continue }
                Self.noteLaunchKeyFile(host)
                _ = try? await join(host: host, signer: signer)
                continue
            }
            guard parts.count == 2, case (let host?, nil) = Self.parse(parts[0]),
                  !memberships.contains(where: { $0.host == host }),
                  let signer = Self.launchSigner(at: parts[1]) else { continue }
            Self.noteLaunchKeyFile(host)
            _ = try? await join(host: host, signer: signer)
        }
    }

    /// The device key in a key file written by the network folder's scripts (`{ fid, device: { secret } }`),
    /// as a key the network already knows.
    private static func launchSigner(at path: String) -> NetworkDeviceSigner? {
        struct KeyFile: Decodable {
            struct Device: Decodable { let secret: String; let pqSeed: String? }
            let fid: UInt64
            let device: Device
        }
        guard let data = FileManager.default.contents(atPath: path),
              let file = try? JSONDecoder().decode(KeyFile.self, from: data),
              let key = Data(hex: file.device.secret) else {
            print("-FatlineJoin: no key file at \(path)")
            return nil
        }
        let pqSeed = file.device.pqSeed.flatMap { Data(hex: $0) }
        return NetworkDeviceSigner(fid: file.fid, key: key, pqSeed: pqSeed, pqOn: pqSeed != nil)
    }
    #endif

    /// Takes the address and code from `CODE@host`, or just the address.
    static func parse(_ typed: String) -> (host: String?, invite: String?) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        // An invite's link, pasted whole.
        if let link = URL(string: text).flatMap(InviteLink.init) { return (link.host, link.code) }
        if let at = text.lastIndex(of: "@"), !text.hasPrefix("http") {
            let code = String(text[..<at])
            guard InviteLink.isCode(code) else { return (nil, nil) }
            return (NetworkMessages.host(from: String(text[text.index(after: at)...])), code)
        }
        return (NetworkMessages.host(from: text), nil)
    }

    // MARK: Reading

    /// When the feed showing was read: this launch's last read, or before it, the kept feed's.
    var feedReadAt: Date? { lastRead ?? keptReadAt }

    /// Reads the selected network's feed, members, name, and activity. A read already under way for it
    /// is awaited rather than skipped or repeated. The read is its own task, so a caller that goes away,
    /// such as the poll restarting when the app comes forward, doesn't stop it halfway.
    func refresh() async {
        guard let host = selectedHost, let title = selected?.title, selected?.status == .approved, !turnedDown.contains(host) else { return }
        if let reading, reading.host == host {
            // One from before the app last came forward was under way as iOS suspended the app: what it brings
            // is old, and it may sit out its timeout or fail on a dead connection. It's called off, and this
            // read starts afresh, rather than the feed waiting on it and the banner counting its failure.
            guard let started = readStarted, let inFrontSince, started < inFrontSince else {
                await reading.task.value
                return
            }
            reading.task.cancel()
            LaunchLog.read(host: host, name: title, .cancelled, "Under way since before the app came back")
        }
        let task = Task { await read(host, title: title) }
        reading = (host, task)
        loading = true
        readStarted = .now
        await task.value
        guard reading?.task == task else { return }
        reading = nil
        loading = false
        readStarted = nil
    }

    private func read(_ host: String, title: String) async {
        @MainActor final class ReadProgress {
            var recordedWake = false
            var feedChanged = false
        }
        let started = Date.now
        let signpost = PerfSignposts.begin("feedRead", host)
        let readStarted = ContinuousClock.now
        let progress = ReadProgress()
        // Timed as a wake's only for the read coming forward starts, not for polls.
        let wake = wokeAt.map { started.timeIntervalSince($0) < Self.wakeReadSeconds } ?? false
        wokeAt = nil
        let freshMetric: PerfMetric = wake ? .warmWakeToFresh : .feedRead
        defer {
            PerfSignposts.end("feedRead", signpost)
            PerfMetrics.shared.recordColdLaunchOnce()
            if !progress.recordedWake {
                PerfMetrics.shared.record(freshMetric, since: readStarted)
            }
        }
        do {
            // Members and the network's name change rarely, and each read counts against a member's reads
            // a minute, so they're read every few minutes, or when someone not in the list shows up: an
            // author, or someone who just joined, so they can be @mentioned before they post.
            let slow = slowReadAt.map { Date.now.timeIntervalSince($0) >= Self.slowPollInterval } ?? true
            let storiesBefore = storiesOn
            let storiesHere = NetworkStories.available
            let previousFeed = appliedFeeds[host]
            let previousActivity = appliedActivities[host]
            let previousStories = appliedStories[host]
            // Apply the feed as soon as `GET /feed` + its signature check finish rather than waiting
            // on slower `activity`, `info`, `members`, and `stories` calls (`warm_wake_to_fresh`).
            let applyEarlyFeed: @MainActor @Sendable (AppliedFeed) async -> Void = { [weak self] nextFeed in
                guard let self, !Task.isCancelled, self.acceptFeed(nextFeed, for: host, started: readStarted) else { return }
                let feed = nextFeed.checked
                let changed = self.threads != feed
                if changed {
                    let currentMembers = self.members
                    let precomputed = await Task.detached(priority: .userInitiated) { [cached = self.rowCache, index = self.memberByFID] in
                        Self.precomputeRows(threads: feed, host: host, memberIndex: index, cached: cached)
                    }.value
                    guard !Task.isCancelled, host == self.selectedHost, self.latestFeedRead == readStarted else { return }
                    if Self.sameRowMembers(self.members, currentMembers) { self.mergePrecomputed(precomputed) }
                    self.threads = feed
                    HitchMonitor.shared.details.note(.feed)
                    self.threadsReadStarted = started
                    progress.feedChanged = true
                }
                PerfMetrics.shared.recordColdLaunchOnce()
                if !progress.recordedWake {
                    progress.recordedWake = true
                    PerfMetrics.shared.record(freshMetric, since: readStarted)
                }
            }
            let (nextActivity, (browsers, joins, activitySeen), info, fetched, storyRead, wantsStories) = try await signedIn(host) { client in
                async let page = Self.readFeed(client, foreground: wake || previousFeed == nil)
                // What Activity shows, likes too, so the tab can show it at once and its own read of the
                // same address comes back a 304. Likes never reach the dot or the count (`note`).
                async let activity = client.activityPageTagged(likes: true, quotes: true,
                                                               stories: storiesHere && storiesBefore,
                                                               browsers: true, joins: true)
                async let infoTask: NetworkInfo? = slow ? try await client.info() : nil
                async let membersTask: [NetworkMember]? = slow ? try await client.members() : nil
                // Stories beside the feed, where they show. One that fails leaves the row as it was.
                async let eagerStories = storiesHere && storiesBefore
                    ? await Self.readStories(client, previous: previousStories) : nil

                // Land the feed first while the other 4 requests finish in flight.
                let read = try await page
                // Where a wake's time goes: the answer, its protocol and connection reuse, and the network's part.
                // Polls send none of these, since each member's phone sends at most 500 samples a day (`DAILY.perf`).
                if wake {
                    PerfMetrics.shared.recordWakeFeedRequest(since: readStarted, metrics: read.requestMetrics,
                                                            serverMs: read.serverMs, unchanged: read.unchanged)
                }
                let feedSame = previousFeed.map {
                    !$0.hasUnchecked && ((read.etag != nil && read.etag == $0.etag) || read.value.threads == $0.raw)
                } ?? false
                let appliedFeed: AppliedFeed
                if feedSame, let previousFeed {
                    appliedFeed = previousFeed
                } else {
                    let verified = await Self.checked(read.value.threads, [], client)
                    appliedFeed = AppliedFeed(etag: read.etag, raw: read.value.threads, checked: verified.threads,
                                              hasUnchecked: verified.hasUnchecked)
                }
                await applyEarlyFeed(appliedFeed)

                let info = try await infoTask
                let wantsStories = storiesHere && (info.map { $0.stories == true } ?? storiesBefore)
                let earlyStories = await eagerStories
                let stories: (people: [NetworkStoryPerson], applied: AppliedStories)?
                if !wantsStories {
                    stories = nil
                } else if storiesBefore {
                    stories = earlyStories
                } else {
                    stories = await Self.readStories(client, previous: previousStories)
                }
                let members = try await membersTask
                let answer = try await activity

                let activitySame = previousActivity.map {
                    !$0.hasUnchecked && ((answer.etag != nil && answer.etag == $0.etag) || answer.value.items == $0.raw)
                } ?? false
                let appliedActivity: AppliedActivity
                if activitySame, let previousActivity {
                    appliedActivity = previousActivity
                } else {
                    let verified = await Self.checked([], answer.value.items, client)
                    appliedActivity = AppliedActivity(etag: answer.etag, raw: answer.value.items, checked: verified.items,
                                                      hasUnchecked: verified.hasUnchecked)
                }
                return (appliedActivity,
                        (answer.value.browsers, answer.value.joins, answer.value.seen),
                        info, members, stories, wantsStories)
            }
            let activity = nextActivity.checked
            let members = fetched
            // Called off by a read that started after the app came back (`refresh`), which brings newer.
            try Task.checkCancellation()
            appliedActivities[host] = nextActivity
            if !wantsStories {
                appliedStories[host] = nil
            } else if let storyRead {
                appliedStories[host] = storyRead.applied
            }
            LaunchLog.read(host: host, name: title, .done, "\(Int(Date.now.timeIntervalSince(started) * 1000)) ms")
            guard host == selectedHost else { return }
            // Home already landed. Activity may finish after a newer post-write read.
            // Only prepare rows for a changed directory, using the feed now on screen.
            let effectiveMembers = members ?? self.members
            var precomputed: PreparedRows?
            if let members, !Self.sameRowMembers(self.members, members) {
                precomputed = await Task.detached(priority: .userInitiated) { [feed = threads] in
                    Self.precomputeRows(threads: feed, host: host, members: members)
                }.value
                try Task.checkCancellation()
                guard host == selectedHost else { return }
            }
            #if DEBUG
            let feedPosts = WorstCase.isOn ? NetworkThread.posts(in: Self.keptThreads(threads)) : posts
            #else
            let feedPosts = posts
            #endif
            // The index already includes every current member. Don't copy the entire
            // directory before starting a wake or allocate a set of authors on a known page.
            let needsUnknownMembers = members == nil && Self.hasUnknownAuthor(
                posts: feedPosts, joins: joins, activity: activity, members: memberByFID, lookedUp: lookedUp
            )
            let joinsChanged = self.joins != joins
            if joinsChanged { self.joins = joins }
            var membersChanged = false
            if let members {
                if self.members != members {
                    self.members = members
                    membersChanged = true
                }
                // Someone who left still has posts here. Looked up once, they don't cause another read.
                lookedUp = Self.pageAuthors(feedPosts, joins, activity).subtracting(memberByFID.keys)
            } else if needsUnknownMembers {
                // Don't hold the feed for a new author's members list: show posts now and fill names once it lands.
                let people = Self.pageAuthors(feedPosts, joins, activity)
                Task { [weak self] in
                    guard let self, let latest = try? await self.signedIn(host, { try await $0.members() }) else { return }
                    guard self.selectedHost == host else { return }
                    let changed = self.members != latest
                    if changed { self.members = latest }
                    self.lookedUp = people.subtracting(self.memberByFID.keys)
                    if changed { self.saveKept(host, changed: true) }
                }
            }
            if let precomputed, self.members == effectiveMembers {
                mergePrecomputed(precomputed)
            }
            let activityChanged = keptActivity != activity
            if activityChanged { keptActivity = activity }
            if self.browsers != browsers { self.browsers = browsers }
            if slow { slowReadAt = .now }
            let storiesChanged = info.map { storiesOn != ($0.stories == true) } ?? false
            if storiesChanged { storiesOn.toggle() }
            if let info { openChats(offered: info.chats == true) }
            if let info, lobbyOn != (info.lobby == true) { lobbyOn = info.lobby == true }
            if let info, lobbyLiveOn != (info.lobbyLive == true) { lobbyLiveOn = info.lobbyLive == true }
            if let info { memberPostsOn = info.memberPosts == true }
            if let info, pollsOn != (info.polls == true) { pollsOn = info.polls == true }
            if !showsStories {
                if !stories.isEmpty { stories = [] }
                storyPrewarmTask?.cancel()
                storyPrewarmTask = nil
            } else if let storyPeople = storyRead?.people {
                takeStories(storyPeople)
            }
            lastRead = .now
            saveKept(host, changed: progress.feedChanged || joinsChanged || membersChanged || activityChanged || storiesChanged)
            reached()
            note(host, posts: feedPosts, activity: activity.filter { !$0.isLike }, browsers: browsers,
                 seen: activitySeen, fid: info?.you.fid ?? selected?.fid ?? 0)
            if let selected, selected.status == .approved { sendMissingPreviews(selected) }
            if let info {
                if you != info.you { you = info.you }
                if retention != info.retention { retention = info.retention }
                if maxPictures != info.maxPictures { maxPictures = info.maxPictures }
                if maxCharacters != info.maxCharacters { maxCharacters = info.maxCharacters }
                let nextFeedback = info.feedback ?? false
                if feedback != nextFeedback { feedback = nextFeedback }
                let name = NetworkMembership.acceptedName(info.name, host: host, others: memberships)
                let screenshots = ScreenshotRule(said: info.screenshots)
                let lobbyAlerts: Bool? = info.lobbyAlerts == true ? true : nil
                let diagnostics: Bool? = info.diagnostics == true ? true : nil
                if var membership = selected,
                   membership.name != name || membership.isAdmin != (info.you.role == "admin") || membership.icon != info.icon
                    || membership.iconDark != info.iconDark || membership.screenshots != screenshots
                    || membership.lobbyAlerts != lobbyAlerts || membership.diagnostics != diagnostics
                    || membership.fatlineLinked != info.you.fatlineLinked || membership.oldPasskeysOff != info.oldPasskeysOff
                    || membership.setUpRequired != info.setUpRequired {
                    // It just began taking the Fatline passkey: it's told this iPhone can show a new device's sign-in.
                    let beganFatline = membership.fatlineLinked == nil && info.you.fatlineLinked != nil
                    membership.name = name
                    membership.isAdmin = info.you.role == "admin"
                    membership.icon = info.icon
                    membership.iconDark = info.iconDark
                    membership.screenshots = screenshots
                    membership.lobbyAlerts = lobbyAlerts
                    membership.diagnostics = diagnostics
                    membership.fatlineLinked = info.you.fatlineLinked
                    membership.oldPasskeysOff = info.oldPasskeysOff
                    membership.setUpRequired = info.setUpRequired
                    _ = try? update(membership)
                    if beganFatline { Task { await tellPush(host) } }
                }
            }
            if let membership = selected, case let includeDevice = !Self.joinedFromLaunchKeyFile(membership.host),
               NetworkPQMove.needsMove(membership, includeDevice: includeDevice) {
                let transport = self.transport
                let save: @Sendable (NetworkMembership) async -> Void = { [weak self] moved in
                    await self?.applyPQMove(moved)
                }
                Task.detached(priority: .utility) {
                    await NetworkPQMove.shared.moveIfNeeded(
                        membership,
                        includeDevice: includeDevice,
                        transport: transport,
                        save: save,
                        onConflict: { failure in NetworkErrorReports.shared.report(failure, membership: membership) }
                    )
                }
            }
        } catch is CancellationError {
            LaunchLog.read(host: host, name: title, .cancelled, "Stopped before it finished")
            return
        } catch {
            LaunchLog.read(host: host, name: title, Task.isCancelled ? .cancelled : .failed, error.localizedDescription)
            guard !Task.isCancelled, host == selectedHost else { return }
            failed(error, started: started)
        }
    }

    nonisolated static func hasUnknownAuthor(posts: [NetworkPost], joins: [NetworkJoin], activity: [NetworkActivity.Item],
                                              members: [UInt64: NetworkMember], lookedUp: Set<UInt64>) -> Bool {
        func unknown(_ fid: UInt64) -> Bool { members[fid] == nil && !lookedUp.contains(fid) }
        return posts.contains { unknown($0.fid) } || joins.contains { unknown($0.fid) }
            || activity.contains { unknown($0.post.fid) || ($0.parent.map { unknown($0.fid) } ?? false) }
    }

    nonisolated private static func pageAuthors(_ posts: [NetworkPost], _ joins: [NetworkJoin],
                                                _ activity: [NetworkActivity.Item]) -> Set<UInt64> {
        var people = Set(posts.map(\.fid))
        for join in joins { people.insert(join.fid) }
        for item in activity {
            people.insert(item.post.fid)
            if let parent = item.parent { people.insert(parent.fid) }
        }
        return people
    }

    /// The feed, one conversation a stack.
    nonisolated private static func readFeed(_ client: NetworkClient, foreground: Bool = false) async throws -> NetworkClient.Tagged<NetworkFeedPage> {
        var client = client
        client.foregroundFeed = foreground
        return try await client.threadsTagged()
    }

    /// The feed and activity without posts that don't check out against their authors' signatures and
    /// keys (NetworkSignatures).
    nonisolated private static func checked(_ threads: [NetworkThread], _ items: [NetworkActivity.Item],
                                _ client: NetworkClient) async -> (threads: [NetworkThread], items: [NetworkActivity.Item], hasUnchecked: Bool) {
        // Every copy, not one per hash: a copy that doesn't check out hides them all.
        let posts = NetworkThread.copies(in: threads, activity: items)
        guard !posts.isEmpty else { return (threads, items, false) }
        let check = await NetworkSignatures.shared.check(posts, client: client)
        return (check.shown(threads), check.kept(items), !check.unchecked.isEmpty)
    }

    /// For Debug's checks: `work` signed in to `host`, as the app's own reads are.
    func withClient<Result: Sendable>(_ host: String, _ work: @Sendable (NetworkClient) async throws -> Result) async throws -> Result {
        try await signedIn(host, work)
    }

    /// Reads the feed alone, after a post, like, or delete of yours, which change nothing else here.
    /// One read where `refresh` makes four, since a network allows each member only so many a minute.
    /// `removing` after a delete, so Home folds the post away.
    private func refreshFeed(removing: Bool = false) async {
        guard let host = selectedHost, let membership = selected, membership.status == .approved else { return }
        let started = Date.now
        let readStarted = ContinuousClock.now
        let previousFeed = appliedFeeds[host]
        do {
            let nextFeed = try await signedIn(host) { client -> AppliedFeed in
                let read = try await Self.readFeed(client)
                if let previousFeed, !previousFeed.hasUnchecked,
                   (read.etag != nil && read.etag == previousFeed.etag) || read.value.threads == previousFeed.raw {
                    return previousFeed
                }
                let verified = await Self.checked(read.value.threads, [], client)
                return AppliedFeed(etag: read.etag, raw: read.value.threads, checked: verified.threads,
                                   hasUnchecked: verified.hasUnchecked)
            }
            guard acceptFeed(nextFeed, for: host, started: readStarted) else { return }
            let feed = nextFeed.checked
            if threads != feed {
                // After a delete of yours the post folds away as it fades and the stacks below close the gap
                // (FatlineMotion). Other changes a read brings just show.
                withAnimation(removing && !Platform.reduceMotion ? FatlineStyle.closeGap : nil) { threads = feed }
                threadsReadStarted = started
                saveKept(host)
            }
            reached()
            note(host, posts: posts, fid: membership.fid)
            sendMissingPreviews(membership)
        } catch is CancellationError {
            return
        } catch {
            guard host == selectedHost else { return }
            failed(error, started: started)
        }
    }

    /// Your posts whose link has no card: the page didn't answer as they went, or iOS suspended the app
    /// first. After the first two minutes, which are the post's own send's, and at most three times a
    /// launch, 15 minutes apart, as the web app does for posts on X (network/web/src/lib/xcards.ts). Five
    /// posts a read, the newest, since a card's upload and send count toward your limits there.
    private func sendMissingPreviews(_ membership: NetworkMembership, now: Date = .now) {
        let due = Self.missingPreviews(posts, fid: membership.fid, host: membership.host, now: now).filter { post in
            previewTries[post.hash].map { $0.count < 3 && now.timeIntervalSince($0.at) >= 15 * 60 } ?? true
        }.prefix(5)
        guard !due.isEmpty else { return }
        for post in due { previewTries[post.hash] = (now, (previewTries[post.hash]?.count ?? 0) + 1) }
        let host = membership.host
        Task {
            var sent = false
            for (hash, links) in due {
                guard current(membership) != nil else { return }
                let uploaded = try? await signedIn(host) { await NetworkPreviews.send(links: links, hash: hash, client: $0) }
                if uploaded == true { sent = true }
            }
            if sent, isSelected(membership) { await refreshFeed() }
        }
    }

    /// `fid`'s posts in `posts`, two minutes old or more, with their links to pages that have no card. A
    /// link to a post on `host` never gets one, even once that post is gone.
    static func missingPreviews(_ posts: [NetworkPost], fid: UInt64, host: String, now: Date) -> [(hash: String, links: [String])] {
        posts.compactMap { post in
            guard post.fid == fid, !post.deleted, now.timeIntervalSince1970 - Double(post.time) >= 120 else { return nil }
            let pages = post.embeds.filter { $0.type == "link" && $0.preview == nil && $0.post == nil }.compactMap(\.url)
                .filter { page in URL(string: page).flatMap { PostLink($0) }?.host != host }
            return pages.isEmpty ? nil : (post.hash, pages)
        }
    }

    /// A read got through, so whatever was wrong is over.
    private func reached() {
        outage = NetworkOutage()
        retry?.cancel()
        retry = nil
        if problem != nil { problem = nil }
        if problemEnds != nil { problemEnds = nil }
    }

    /// A read failed. What the network itself said shows at once. Not reaching it shows only once reads
    /// have kept failing for a few seconds; until then the posts stay as they are and it tries again soon.
    private func failed(_ error: any Error, started: Date) {
        guard error as? NetworkError == .unreachable else {
            outage = NetworkOutage()
            problem = error.localizedDescription
            if ((error as? NetworkError)?.answered?.status ?? (error as? NetworkRefusal)?.status) == 426,
               let selectedHost, toldToUpdate.insert(selectedHost).inserted {
                updateAsked = error.localizedDescription
            }
            let dailyLimit = if case .dailyLimit = error as? NetworkError { true } else { (error as? NetworkRefusal)?.isDailyLimit == true }
            problemEnds = dailyLimit ? NetworkError.dailyLimitEnds() : nil
            return
        }
        if outage.failed(started: started, inFrontSince: inFrontSince) {
            if problem == nil, let selectedHost {
                LaunchLog.record(.failed, "Banner up", "Couldn’t reach the network: \(outage.count) reads over \(Int(outage.lasted())) s", scope: selectedHost)
            }
            problem = error.localizedDescription
            problemEnds = nil
        } else if retry == nil {
            retry = Task { [weak self] in
                do { try await Task.sleep(for: NetworkOutage.retryAfter) } catch { return }
                self?.retry = nil
                await self?.refresh()
            }
        }
    }

    /// A post and its replies. On iPhone, one that doesn't check out is hidden in its place (NetworkSignatures).
    func thread(_ hash: String, openingNotification: Bool = false) async throws -> (post: NetworkPost, replies: [NetworkPost]) {
        if openingNotification, let read = notificationRead,
           case .thread(hash, _) = read.opening.target, isSelected(read.member), read.recent {
            defer { if notificationRead?.task == read.task { notificationRead = nil } }
            let result = try await withTaskCancellationHandler {
                try await read.task.value
            } onCancel: {
                read.task.cancel()
            }
            try Task.checkCancellation()
            guard isSelected(read.member), !read.task.isCancelled else { throw CancellationError() }
            return result
        }
        #if DEBUG
        if WorstCase.isOn, let seeded = WorstCase.thread(hash, host: selectedHost) { return seeded }
        #endif
        let host = selectedHost
        let read = try await signedIn { client in
            let thread = try await client.thread(hash)
            let check = await NetworkSignatures.shared.check([thread.post] + thread.replies, client: client)
            return (post: check.shown(thread.post), replies: check.shown(thread.replies))
        }
        try Task.checkCancellation()
        if let host { keepConversation(read, host: host, asked: hash) }
        return read
    }

    // MARK: Conversations kept for their screens

    /// Conversations read this run, by network and post, newest last, so one opened again draws at once.
    @ObservationIgnored private var readConversations: [String: (root: NetworkPost, replies: [NetworkPost])] = [:]
    @ObservationIgnored private var readConversationOrder: [String] = []
    static let readConversationLimit = 20

    private func keepConversation(_ read: (post: NetworkPost, replies: [NetworkPost]), host: String, asked: String) {
        for hash in Set([asked.lowercased(), read.post.hash.lowercased()]) {
            let key = "\(host)/\(hash)"
            readConversations[key] = (read.post, read.replies)
            readConversationOrder.removeAll { $0 == key }
            readConversationOrder.append(key)
        }
        while readConversationOrder.count > Self.readConversationLimit {
            readConversations[readConversationOrder.removeFirst()] = nil
        }
    }

    /// What the app already has of the conversation `hash` on the network showing, so its screen draws at
    /// once and its read fills in the rest, wherever it's opened from.
    func keptConversation(_ hash: String, post: NetworkPost?, required: String? = nil) -> (root: NetworkPost, replies: [NetworkPost])? {
        Self.keptConversation(hash, post: post, threads: threads, read: previousConversation(hash),
                              activity: keptActivity, required: required)
    }

    private func previousConversation(_ hash: String) -> (root: NetworkPost, replies: [NetworkPost])? {
        guard let host = selectedHost else { return nil }
        let lowered = hash.lowercased()
        if let direct = readConversations["\(host)/\(lowered)"] { return direct }
        let prefix = "\(host)/"
        return readConversations.first { key, value in
            key.hasPrefix(prefix) && value.replies.contains { $0.hash.lowercased() == lowered }
        }?.value
    }

    /// A feed hit avoids searching up to 20 previously read conversations. When opening a
    /// specific reply, an incomplete preview must not mask a copy that contains that reply.
    nonisolated static func keptConversation(_ hash: String, post: NetworkPost?, threads: [NetworkThread],
                                             read: @autoclosure () -> (root: NetworkPost, replies: [NetworkPost])?,
                                             activity: [NetworkActivity.Item], required: String? = nil) -> (root: NetworkPost, replies: [NetworkPost])? {
        let lowered = hash.lowercased()
        func usable(_ root: NetworkPost, _ replies: [NetworkPost]) -> Bool {
            guard let required else { return true }
            return root.hash == required || replies.contains { $0.hash == required }
        }
        // Routes normally carry the root hash. Only a link to an individual reply needs
        // to search the nested arrays.
        let preview = threads.first { $0.post.hash.lowercased() == lowered } ?? threads.first { thread in
            thread.replies.contains { $0.hash.lowercased() == lowered }
                || thread.run.contains { $0.hash.lowercased() == lowered }
        }
        if let kept = preview {
            let replies = kept.run.isEmpty ? kept.replies : kept.run + kept.replies
            if usable(kept.post, replies) { return (kept.post, replies) }
        }
        if let read = read(), usable(read.root, read.replies) { return read }
        if let post, post.parent == nil, post.hash.lowercased() == lowered, usable(post, []) { return (post, []) }
        let found = activity.lazy.compactMap { item -> NetworkPost? in
            if item.post.parent == nil, item.post.hash.lowercased() == lowered { return item.post }
            if let parent = item.parent, parent.parent == nil,
               parent.hash.lowercased() == lowered || item.post.hash.lowercased() == lowered {
                return parent
            }
            return nil
        }.first
        guard let root = found else { return nil }
        let rootHash = root.hash.lowercased()
        var seen: Set<String> = []
        let replies = activity.compactMap { item -> NetworkPost? in
            guard item.post.parent?.lowercased() == rootHash, seen.insert(item.post.hash).inserted else { return nil }
            return item.post
        }
            .sorted { ($0.time, $0.hash) < ($1.time, $1.hash) }
        return usable(root, replies) ? (root, replies) : nil
    }

    /// Activity's list, which marks it seen. iPhone's has likes in it too, which are seen by their own
    /// time and leave the newest reply or mention, and so the tab's dot and count, as they were. With it
    /// come the account's browsers (`browsers`) and who joined (`joins`).
    func activity() async throws -> [NetworkActivity.Item] {
        let host = selectedHost
        var joinsChanged = false
        var membersChanged = false
        let stories = showsStories
        let previousActivity = host.flatMap { appliedActivities[$0] }
        let (nextActivity, browsers, joins, seen) = try await signedIn { client -> (AppliedActivity, [NetworkBrowserNote], [NetworkJoin], Int64?) in
            let page = try await client.activityPageTagged(likes: true, quotes: true, stories: stories,
                                                           browsers: true, joins: true)
            if let previousActivity, !previousActivity.hasUnchecked,
               (page.etag != nil && page.etag == previousActivity.etag) || page.value.items == previousActivity.raw {
                return (previousActivity, page.value.browsers, page.value.joins, page.value.seen)
            }
            let verified = await Self.checked([], page.value.items, client)
            let applied = AppliedActivity(etag: page.etag, raw: page.value.items, checked: verified.items,
                                          hasUnchecked: verified.hasUnchecked)
            return (applied, page.value.browsers, page.value.joins, page.value.seen)
        }
        // What the network says was read anywhere isn't told back to it.
        if let host, let seen, (toldActivity[host] ?? 0) < seen { toldActivity[host] = seen }
        let items = nextActivity.checked
        if let host { appliedActivities[host] = nextActivity }
        if host == selectedHost {
            if self.browsers != browsers { self.browsers = browsers }
            if self.joins != joins {
                self.joins = joins
                joinsChanged = true
            }
        }
        // Someone who joined since the members were read: read them again, as the poll does, so their
        // card and @mentions know them. One that fails waits for the poll.
        let known = Set(members.map(\.fid)).union(lookedUp)
        if let host, host == selectedHost, !Set(joins.map(\.fid)).isSubset(of: known),
           let fetched = try? await signedIn(host, { try await $0.members() }), host == selectedHost {
            if members != fetched {
                members = fetched
                membersChanged = true
            }
            lookedUp.formUnion(Set(joins.map(\.fid)).subtracting(fetched.map(\.fid)))
        }
        if let host = selectedHost {
            // Zero once Activity has shown no likes, so the first like after that is new. Joins the same way.
            let nextLikes = max(seenLikes[host] ?? 0, items.filter(\.isLike).map(\.when).max() ?? 0)
            if seenLikes[host] != nextLikes {
                seenLikes[host] = nextLikes
                UserDefaults.standard.set(seenLikes, forKey: Self.seenLikesKey)
            }
            let nextJoins = max(seenJoins[host] ?? 0, joins.first?.time ?? 0)
            if seenJoins[host] != nextJoins {
                seenJoins[host] = nextJoins
                UserDefaults.standard.set(seenJoins, forKey: Self.seenJoinsKey)
            }
        }
        if let host, host == selectedHost {
            let activityChanged = keptActivity != items
            if activityChanged { keptActivity = items }
            if activityChanged || joinsChanged || membersChanged {
                saveKept(host)
            }
        }
        if let host = selectedHost,
           let newest = [items.first(where: { !$0.isLike })?.post.time, browsers.first?.added].compactMap({ $0 }).max() {
            let updated = max(newestActivity[host] ?? 0, newest)
            if newestActivity[host] != updated { newestActivity[host] = updated }
        }
        markActivitySeen()
        return items
    }

    /// Keeps the network showing on disk as it is now: its feed, Activity, and members (KeptNetwork). When
    /// nothing `changed`, only once its saved read time is more than `keptReadStale` old, so offline the
    /// app still says how recent its posts are, without a write each minute.
    private func saveKept(_ host: String, changed: Bool = true) {
        guard host == selectedHost else { return }
        let read = feedReadAt
        if !changed {
            guard let read else { return }
            if let saved = keptReadSaved[host], read.timeIntervalSince(saved) < Self.keptReadStale { return }
        }
        keptReadSaved[host] = read
        // Captured as they are now; the copy, which strips every post, is built off the main actor.
        let (items, members, threads, joins, storiesOn) = (keptActivity, self.members, Self.keptThreads(self.threads), self.joins, self.storiesOn)
        storiesOnByHost[host] = storiesOn
        KeptNetwork.shared.saveAsync(for: host) {
            .init(items: items, members: members, threads: threads, joins: joins, read: read, storiesOn: storiesOn)
        }
    }

    /// The read time each network's kept copy last saved, and how old it gets before a read with nothing
    /// new saves it again.
    @ObservationIgnored private var keptReadSaved: [String: Date] = [:]

    /// The feed as kept on disk: without the worst-case seed's stacks, in a Debug build that shows them.
    private static func keptThreads(_ threads: [NetworkThread]) -> [NetworkThread] {
        #if DEBUG
        WorstCase.stripped(threads)
        #else
        threads
        #endif
    }
    private static let keptReadStale: TimeInterval = 5 * 60

    /// A network as last kept, shown until its first read: Home's feed, Activity, and the members their
    /// rows name. None for no network.
    private func takeKept(_ host: String?) {
        let kept = host.map(KeptNetwork.shared.load) ?? KeptNetwork.Kept()
        let keptThreads = kept.shownThreads
        threads = keptThreads
        joins = kept.joins
        keptActivity = kept.items
        members = kept.members
        keptReadAt = kept.read
        // As last read, so the first read asks for stories beside the feed. That read hears it again
        // from the network (`slowReadAt` is nil then) and puts it right.
        storiesOn = kept.storiesOn ?? false
        if let host { storiesOnByHost[host] = storiesOn }
        keptPrecomputeTask?.cancel()
        keptPrecomputeTask = nil
        let keptMembers = kept.members
        if !keptThreads.isEmpty, let host {
            let index = memberByFID
            keptPrecomputeTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                let precomputed = await Task.detached(priority: .userInitiated) {
                    Self.precomputeRows(threads: keptThreads, host: host, memberIndex: index)
                }.value
                guard !Task.isCancelled, let self, self.selectedHost == host, self.members == keptMembers else { return }
                self.mergePrecomputed(precomputed)
            }
        }
    }

    /// A post or reply in the feed showing, by hash, for opening it before any read: the screen it opens
    /// reads it fresh. Nil when the feed doesn't have it.
    func feedPost(_ hash: String) -> NetworkPost? {
        let wanted = hash.lowercased()
        return posts.first { $0.hash.lowercased() == wanted }
    }

    func member(fid: UInt64) -> NetworkMember? {
        _ = members.count
        return memberByFID[fid]
    }

    /// How a member shows: @username, or !fid without one. Feedback (FID 0) is always `feedback`.
    func handle(for fid: UInt64) -> String {
        if fid == MentionSuggestions.feedbackFID { return MentionSuggestions.feedbackSuggestion.handle }
        return member(fid: fid)?.handle ?? "!\(fid)"
    }

    /// How someone a network named shows, such as a liker: as a member shows, or by the name the
    /// network sent for someone not in the list.
    func handle(for fid: UInt64, named username: String) -> String {
        if fid == MentionSuggestions.feedbackFID { return MentionSuggestions.feedbackSuggestion.handle }
        return member(fid: fid)?.handle ?? (username.isEmpty ? "!\(fid)" : username)
    }

    var ownFID: UInt64? { selected?.fid }

    /// The members an @name typed for `host` could be, after the @. None unless `host` is the network
    /// showing, whose members these are. In a reply, whom it answers comes first, then the rest of
    /// `conversation`, then people you've talked with. With feedback on, @feedback comes before them
    /// when the @name `startsPost`.
    func mentionSuggestions(matching name: String, for host: String, root: NetworkPost? = nil, conversation: [NetworkPost] = [],
                            answering: UInt64? = nil, startsPost: Bool) -> [NetworkMember] {
        guard host == selectedHost, let you = memberships.first(where: { $0.host == host })?.fid else { return [] }
        return MentionSuggestions.members(matching: name, in: members, you: you,
                                          talkedWith: MentionSuggestions.talkedWith(in: posts, you: you),
                                          inConversation: MentionSuggestions.inConversation(conversation, root: root, answering: answering, you: you),
                                          feedback: feedback && startsPost)
    }

    /// A post in the shape the feed's rows take. `underCards`: its link cards show under it
    /// (`linkCards`), so a card's link at the end of the text is left out, as on X and the web. Without
    /// them, as in Activity, the link in the text is all there is, and stays.
    func cast(for post: NetworkPost, underCards: Bool = false) -> FeedCast {
        _ = members.count
        let host = selectedHost
        let key = Self.castKey(post, underCards: underCards)
        if let cached = rowCache.casts[key] { return cached }
        let cards = underCards ? linkCards(for: post) : []
        let built = Self.buildCast(post: post, underCards: underCards, linkCards: cards, host: host, memberByFID: memberByFID)
        if rowCache.casts.count >= Self.rowCacheLimit { rowCache.casts.removeAll(keepingCapacity: true) }
        rowCache.casts[key] = built
        return built
    }

    nonisolated private static func castKey(_ post: NetworkPost, underCards: Bool) -> CastCacheKey {
        CastCacheKey(hash: post.hash, fid: post.fid, time: post.time, text: post.text,
                     embeds: post.embeds, mentions: post.mentions, underCards: underCards,
                     poll: Self.showsPollBars(post, underCards: underCards))
    }

    /// Merges off-`@MainActor` precomputed feed rows into `rowCache.casts` and `rowCache.cards`.
    /// Both caches are cleared when member handles or avatars change, or the selected host switches.
    private func mergePrecomputed(_ precomputed: PreparedRows) {
        if rowCache.casts.count + precomputed.casts.count > Self.rowCacheLimit { rowCache.casts.removeAll(keepingCapacity: true) }
        for (k, v) in precomputed.casts { rowCache.casts[k] = v }
        if rowCache.cards.count + precomputed.cards.count > Self.rowCacheLimit { rowCache.cards.removeAll(keepingCapacity: true) }
        for (k, v) in precomputed.cards { rowCache.cards[k] = v }
    }

    /// Builds `FeedCast` and `LinkCard` models, plus warms `FeedCast.linkedText` (`NSDataDetector` + mention
    /// regex) and `ThumbHash.decode` caches off `@MainActor` so SwiftUI `body` gets zero-cost cache hits on scroll.
    /// Only reuse a snapshot for the same host and members. Counts and likes don't change a cast.
    nonisolated static func precomputeRows(threads: [NetworkThread], host: String?, members: [NetworkMember],
                                          cached: PreparedRows = PreparedRows()) -> PreparedRows {
        var index = [UInt64: NetworkMember](minimumCapacity: members.count)
        for member in members where index[member.fid] == nil {
            index[member.fid] = member
        }
        return precomputeRows(threads: threads, host: host, memberIndex: index, cached: cached)
    }

    /// The index is a value snapshot from the same members as the cached rows. When new members
    /// arrive with the feed, the overload above builds their index on the background task.
    nonisolated static func precomputeRows(threads: [NetworkThread], host: String?, memberIndex index: [UInt64: NetworkMember],
                                          cached: PreparedRows = PreparedRows()) -> PreparedRows {
        var result = PreparedRows()
        // Reserve for a full page only on the initial pass. Refreshes usually add just a few rows.
        if cached.casts.isEmpty { result.casts.reserveCapacity(threads.count * 2) }
        if cached.cards.isEmpty { result.cards.reserveCapacity(threads.count) }
        let record: (NetworkPost) -> Void = { post in
            let key = castKey(post, underCards: true)
            let needsCast = cached.casts[key] == nil && result.casts[key] == nil
            var builtCards: [LinkCard] = []
            if !post.embeds.isEmpty {
                let cardKey = LinkCardsCacheKey(hash: post.hash, embeds: post.embeds)
                if let cards = cached.cards[cardKey] ?? result.cards[cardKey] {
                    builtCards = cards
                } else {
                    builtCards = buildLinkCards(post: post, host: host)
                    result.cards[cardKey] = builtCards
                }
            }
            guard needsCast else { return }
            let built = buildCast(post: post, underCards: true, linkCards: builtCards, host: host, memberByFID: index)
            result.casts[key] = built
            _ = FeedCast.linkedText(built.text, mentions: built.mentions)
            for picture in built.pictures {
                if let hash = picture.thumbhash {
                    _ = ThumbHash.decode(hash)
                }
            }
        }
        for thread in threads {
            record(thread.post)
            for next in thread.run { record(next) }
            for reply in thread.replies { record(reply) }
        }
        return result
    }

    /// Whether a post's poll shows as bars under it, so its text is the question alone: on iPhone, where
    /// rows show cards under the text and the network sent the poll. Elsewhere a poll is its whole text.
    nonisolated static func showsPollBars(_ post: NetworkPost, underCards: Bool) -> Bool {
        underCards && post.poll != nil && !post.hidden && NetworkPolls.available
    }

    nonisolated private static let schemeAndWWW = try! NSRegularExpression(pattern: #"^https?://(www\.)?"#, options: [.caseInsensitive])

    nonisolated private static func buildCast(post: NetworkPost, underCards: Bool, linkCards: [LinkCard], host: String?, memberByFID: [UInt64: NetworkMember]) -> FeedCast {
        let quoted = quotedEmbed(of: post, host: host)
        let carded = underCards ? linkCards.map(\.url.absoluteString) : []
        // A quoted post's link at the end of the text is said by its card,
        // and so is a page's. Again while either took one, for a post that ends with both.
        var shown = showsPollBars(post, underCards: underCards) ? NetworkPolls.question(ofShown: post.text) : post.text
        var before: String
        repeat {
            before = shown
            if let quoted, let host { shown = QuoteLinks.trimmingTrailing(hash: quoted.hash, host: host, from: shown) }
            shown = LinkPreview.trimmingTrailing(links: carded, from: shown)
        } while shown != before
        // A link with a preview shows as a card, and one already in the text is a link there, so
        // neither shows again as a line under the text. Nor does the link of the post it quotes.
        let text = post.text.lowercased()
        let links = post.embeds.compactMap { $0.type == "link" && $0.preview == nil && !isQuoteLink($0, host: host) ? $0.url : nil }.filter { url in
            let range = NSRange(url.startIndex..<url.endIndex, in: url)
            let bare = schemeAndWWW.stringByReplacingMatches(in: url, range: range, withTemplate: "").lowercased()
            return !text.contains(url.lowercased()) && !text.contains(bare)
        }
        let quote = quoted.map { embed in
            embed.post.map { q in
                let qHandle = q.fid == MentionSuggestions.feedbackFID ? MentionSuggestions.feedbackSuggestion.handle : (memberByFID[q.fid]?.handle ?? "!\(q.fid)")
                return FeedCast.Quote(fid: q.fid, handle: qHandle, text: q.text, hash: q.hash.lowercased(), time: q.time,
                                      avatar: memberByFID[q.fid]?.avatar,
                                      picture: (q.embeds ?? []).first { $0.type == "image" && $0.src != nil }?.src)
            } ?? FeedCast.Quote.gone(hash: embed.hash)
        }
        let pictures = post.embeds.filter { $0.type == "image" && $0.src != nil }
        let images = pictures.compactMap(\.src)
        return FeedCast(hash: post.hash, fid: post.fid, time: post.time, text: shown,
                        links: links.isEmpty ? nil : links, quote: quote,
                        avatar: memberByFID[post.fid]?.avatar,
                        images: images.isEmpty ? nil : images, mediaHost: host,
                        imageRatios: images.isEmpty ? nil : pictures.map { ratio(of: $0) },
                        imageThumbhashes: images.isEmpty ? nil : pictures.map(\.thumbhash),
                        imageLoops: pictures.contains { $0.loop != nil } ? pictures.map { FeedCast.Motion($0, host: host) } : nil,
                        mentions: post.mentions.isEmpty ? nil
                            : Dictionary(post.mentions.map { ($0.username.lowercased(), $0.fid) }, uniquingKeysWith: { first, _ in first }))
    }

    nonisolated private static func quotedEmbed(of post: NetworkPost, host: String?) -> (hash: String, post: NetworkPost.Quoted?)? {
        if let embed = post.embeds.first(where: { $0.type == "post" }), let hash = embed.hash ?? embed.post?.hash {
            return (hash.lowercased(), embed.post)
        }
        if let embed = post.embeds.first(where: { $0.post != nil && isQuoteLink($0, host: host) }), let quoted = embed.post {
            return (quoted.hash.lowercased(), quoted)
        }
        return nil
    }

    nonisolated private static func isQuoteLink(_ embed: NetworkPost.Embed, host: String?) -> Bool {
        guard embed.type == "link", let host, let link = embed.url.flatMap(URL.init(string:)).flatMap(PostLink.init) else { return false }
        return link.host == host
    }

    nonisolated private static func buildLinkCards(post: NetworkPost, host: String?) -> [LinkCard] {
        guard !post.embeds.isEmpty else { return [] }
        return post.embeds.compactMap { embed in
            // A link to a post here shows as its quote, never as a card that says only "Fatline".
            guard embed.type == "link", let preview = embed.preview, let link = embed.url,
                  let url = URL(string: link), url.scheme == "https", url.host() != nil else { return nil }
            if let host, PostLink(url)?.host == host { return nil }
            let image = preview.image.flatMap { image in host.flatMap { FeedCast.networkMediaURL(image, host: $0) } }
            guard preview.title != nil || preview.description != nil || image != nil else { return nil }
            return LinkCard(url: url, title: preview.title, description: preview.description, image: image,
                            width: preview.width, height: preview.height)
        }
    }

    /// The post a post quotes, by its hash, with what the network sent of it: the network's own quote,
    /// or else a link to a post on this network, which the network sends with that post. A link the
    /// network sent no post for, as from a network before quotes, stays a link.
    func quotedEmbed(of post: NetworkPost) -> (hash: String, post: NetworkPost.Quoted?)? {
        Self.quotedEmbed(of: post, host: selectedHost)
    }

    /// A link to a post on the network showing.
    func isQuoteLink(_ embed: NetworkPost.Embed) -> Bool {
        Self.isQuoteLink(embed, host: selectedHost)
    }

    /// A quoted post as its card shows it: who, when, what, and its first picture.
    func quote(of quoted: NetworkPost.Quoted) -> FeedCast.Quote {
        quote(hash: quoted.hash, fid: quoted.fid, text: quoted.text, time: quoted.time, embeds: quoted.embeds ?? [])
    }

    /// The same for a whole post, as the composer has one.
    func quote(of post: NetworkPost) -> FeedCast.Quote {
        quote(hash: post.hash, fid: post.fid, text: post.text, time: post.time, embeds: post.embeds)
    }

    private func quote(hash: String, fid: UInt64, text: String, time: Int64?, embeds: [NetworkPost.Embed]) -> FeedCast.Quote {
        FeedCast.Quote(fid: fid, handle: handle(for: fid), text: text, hash: hash.lowercased(), time: time,
                       avatar: member(fid: fid)?.avatar,
                       picture: embeds.first { $0.type == "image" && $0.src != nil }?.src)
    }

    /// The post a link names, to quote: the feed's copy, or else the network's. Nil when it isn't
    /// there, is deleted, or doesn't check out.
    func quotable(_ hash: String) async -> NetworkPost? {
        let hash = hash.lowercased()
        let found: NetworkPost?
        if let copy = posts.first(where: { $0.hash.lowercased() == hash }) {
            found = copy
        } else {
            found = try? await thread(hash).post
        }
        guard let found, !found.deleted, !found.hidden else { return nil }
        return found
    }

    /// A post's first picture, for its Activity row.
    func firstPicture(of post: NetworkPost) -> FeedCast.Picture? {
        cast(for: post).pictures.first
    }

    /// An image's width over its height, or zero when the network didn't say.
    nonisolated private static func ratio(of embed: NetworkPost.Embed) -> Double {
        guard let width = embed.width, let height = embed.height, width > 0, height > 0 else { return 0 }
        return Double(width) / Double(height)
    }

    /// A link the network has read, for a card under the post.
    struct LinkCard: Identifiable, Hashable, Sendable {
        let url: URL
        let title: String?
        let description: String?
        /// The page's picture, from the network's own host.
        let image: URL?
        /// The picture's size in pixels. Nil from networks that don't send it.
        var width: Int? = nil
        var height: Int? = nil

        var id: URL { url }

        /// Whether the picture goes across the top of the card (`FatlineStyle.linkWideShape`). Never without
        /// a size.
        var isWide: Bool {
            guard image != nil, let width, let height, height > 0 else { return false }
            return width >= FatlineStyle.linkWidePixels && CGFloat(width) / CGFloat(height) >= FatlineStyle.linkWideShape
        }

        /// A post on X, which shows as a quote does.
        var xPost: XPost? { XPost(url: url, title: title, description: description, image: image, width: width, height: height) }
    }

    /// The post's links that have a title, description, or picture. Only HTTPS links open.
    func linkCards(for post: NetworkPost) -> [LinkCard] {
        let host = selectedHost
        guard !post.embeds.isEmpty else { return [] }
        let key = LinkCardsCacheKey(hash: post.hash, embeds: post.embeds)
        if let cached = rowCache.cards[key] { return cached }
        let built = Self.buildLinkCards(post: post, host: host)
        if rowCache.cards.count >= Self.rowCacheLimit { rowCache.cards.removeAll(keepingCapacity: true) }
        rowCache.cards[key] = built
        return built
    }

    // MARK: Changing

    /// A post the composer handed over as it closed that didn't go: what it held and why, so the composer
    /// opens with it again (`takeUnsent`), its line saying why. Nil once taken.
    struct UnsentPost: Identifiable, Sendable {
        let id = UUID()
        let host: String
        let text: String
        let images: [NetworkImage]
        let quote: NetworkPost?
        /// Links whose card was taken off, so it doesn't come back.
        let removedLinks: Set<URL>
        let problem: String
        /// A poll's options as it was sent, with `text` its question. Nil for any other post.
        var poll: [String]? = nil
    }

    private var unsentPosts: [UnsentPost] = []

    func hasUnsent(for host: String) -> Bool { unsentPosts.contains { $0.host == host } }

    func takeUnsent(for host: String) -> UnsentPost? {
        guard let index = unsentPosts.firstIndex(where: { $0.host == host }) else { return nil }
        return unsentPosts.remove(at: index)
    }

    /// A photo post being sent from a closed composer. Shown at the top of Home on frame 0, updated as
    /// pictures finish uploading, and reconciled once the feed has the live post, or kept with Retry and
    /// Delete if sending fails.
    struct PendingPost: Identifiable, Sendable {
        let id = UUID()
        let host: String
        let text: String
        let link: String?
        let images: [NetworkImage]
        let quote: NetworkPost?
        let removedLinks: Set<URL>
        var uploaded: Int = 0
        var progress: Double = 0.08
        var failure: String? = nil

        var total: Int { images.count }
        var statusText: String {
            if failure != nil { return "Not sent" }
            if total > 1 { return "Sending \(min(total, uploaded + 1)) of \(total)…" }
            return "Sending…"
        }
    }

    /// Photo posts currently uploading or waiting on Retry/Delete, newest first.
    private(set) var pendingPosts: [PendingPost] = []

    /// One story item queued for background upload after `StoryComposer` dismisses at 0 ms.
    struct PendingStoryItem: Sendable {
        let text: String
        let image: NetworkImage?
        /// How its member framed the picture, drawn in just before it goes (`StoryFrame.render`); nil
        /// when it fills the story as picked.
        var frame: StoryFrame? = nil
    }

    /// Stories currently uploading in the background: your ring spins dashed ("Sharing…"), turns danger on
    /// failure ("Failed"), and clears once live stories refresh.
    struct PendingStory: Identifiable, Sendable {
        let id = UUID()
        let host: String
        var remaining: [PendingStoryItem]
        var failure: String? = nil
    }

    /// Batches on the same network run in order. Other networks progress independently.
    private var storyQueues: [String: [PendingStory]] = [:]

    func pendingStory(for host: String) -> PendingStory? { storyQueues[host]?.first }

    func shareStoriesInBackground(to host: String, items: [PendingStoryItem]) {
        guard !items.isEmpty, let origin = selected, origin.host == host else { return }
        let pending = PendingStory(host: host, remaining: items)
        storyQueues[host, default: []].append(pending)
        if pendingStory(for: host)?.id == pending.id { sendPendingStory(on: origin) }
    }

    func retryPendingStory(_ batch: PendingStory) {
        guard let origin = selected, origin.host == batch.host, let first = pendingStory(for: batch.host),
              first.id == batch.id, first.failure != nil else { return }
        storyQueues[batch.host]?[0].failure = nil
        sendPendingStory(on: origin)
    }

    func discardPendingStory(_ batch: PendingStory) {
        guard let origin = selected, origin.host == batch.host, let first = pendingStory(for: batch.host),
              first.id == batch.id, first.failure != nil else { return }
        finishStory(batch.id, on: origin)
    }

    private func finishStory(_ id: UUID, on origin: NetworkMembership) {
        let host = origin.host
        guard pendingStory(for: host)?.id == id else { return }
        storyQueues[host]?.removeFirst()
        if storyQueues[host]?.isEmpty == true { storyQueues[host] = nil }
        else { sendPendingStory(on: origin) }
    }

    private func sendPendingStory(on origin: NetworkMembership) {
        let host = origin.host
        guard let batch = pendingStory(for: host) else { return }
        Task {
            do {
                let first = Date.now.addingTimeInterval(-TimeInterval(batch.remaining.count - 1))
                for (index, item) in batch.remaining.enumerated() {
                    guard pendingStory(for: host)?.id == batch.id else { return }
                    var next = item
                    if let frame = item.frame, let picked = item.image {
                        next = PendingStoryItem(text: item.text, image: await StoryFrame.render(picked, frame: frame) ?? picked)
                        guard pendingStory(for: host)?.id == batch.id else { return }
                        storyQueues[host]?[0].remaining[0] = next
                    }
                    guard current(origin) != nil else { return }
                    try await postStory(to: host, text: next.text, image: next.image,
                                        date: first.addingTimeInterval(TimeInterval(index)), last: index == batch.remaining.count - 1)
                    guard pendingStory(for: host)?.id == batch.id else { return }
                    storyQueues[host]?[0].remaining.removeFirst()
                }
                finishStory(batch.id, on: origin)
                if isSelected(origin) { Platform.haptic(.done) }
            } catch {
                guard pendingStory(for: host)?.id == batch.id else { return }
                if isSelected(origin) { Platform.haptic(.problem) }
                reportShown(error, on: origin)
                storyQueues[host]?[0].failure = error.localizedDescription
            }
        }
    }

    func pendingPosts(for host: String) -> [PendingPost] {
        pendingPosts.filter { $0.host == host }
    }

    /// Sends a post after the composer closes on frame 0. Text-only posts reopen in the composer if they
    /// fail; photo posts appear immediately at the top of Home as a `PendingPost` with inline progress,
    /// Retry, and Delete.
    /// With `poll`, its options, `text` is the question, and nothing else goes with it.
    func postInBackground(to host: String, text: String, link: String?, images: [NetworkImage], quote: NetworkPost?,
                          removedLinks: Set<URL>, poll: [String]? = nil) {
        guard let origin = memberships.first(where: { $0.host == host }) else { return }
        if poll == nil, !images.isEmpty {
            let pending = PendingPost(host: host, text: text, link: link, images: images, quote: quote, removedLinks: removedLinks)
            pendingPosts.insert(pending, at: 0)
            sendPending(pending.id)
            return
        }
        Task {
            guard current(origin) != nil else { return }
            do {
                try await post(to: host, text: text, link: poll == nil ? link : nil, images: [], quote: poll == nil ? quote : nil, poll: poll)
                if isSelected(origin) { Platform.haptic(.done) }
            } catch {
                guard current(origin) != nil else { return }
                if isSelected(origin) { Platform.haptic(.problem) }
                reportShown(error, on: origin)
                let failed = UnsentPost(host: host, text: text, images: [], quote: poll == nil ? quote : nil,
                                        removedLinks: removedLinks, problem: error.localizedDescription, poll: poll)
                let draft = NetworkDrafts.failedPost(failed.id, on: host)
                draft.saveSoon(NetworkDrafts.text(text, quoting: failed.quote?.hash, on: host))
                unsentPosts.append(failed)
            }
        }
    }

    func retryPending(_ id: UUID) {
        guard let index = pendingPosts.firstIndex(where: { $0.id == id }), pendingPosts[index].failure != nil else { return }
        pendingPosts[index].failure = nil
        pendingPosts[index].uploaded = 0
        pendingPosts[index].progress = 0.08
        sendPending(id)
    }

    func deletePending(_ id: UUID) {
        pendingPosts.removeAll { $0.id == id }
    }

    private func sendPending(_ id: UUID) {
        guard let item = pendingPosts.first(where: { $0.id == id }),
              let origin = memberships.first(where: { $0.host == item.host }) else { return }
        Task {
            guard current(origin) != nil, pendingPosts.contains(where: { $0.id == id }) else { return }
            let started = ContinuousClock.now
            do {
                try await post(to: item.host, text: item.text, link: item.link, images: item.images, quote: item.quote,
                               onImageUploaded: { done, total in
                                   guard let idx = self.pendingPosts.firstIndex(where: { $0.id == id }) else { return }
                                   self.pendingPosts[idx].uploaded = done
                                   self.pendingPosts[idx].progress = min(0.92, Double(done) / Double(max(1, total) + 1))
                               })
                // Text alone: a picture's upload is most of a send with one, and can't meet 600 ms on cellular.
                if item.images.isEmpty { PerfMetrics.shared.record(.sendToAck, since: started) }
                if let idx = pendingPosts.firstIndex(where: { $0.id == id }) {
                    pendingPosts[idx].progress = 1.0
                }
                if isSelected(origin) { await refreshFeed() }
                pendingPosts.removeAll { $0.id == id }
                if isSelected(origin) { Platform.haptic(.done) }
            } catch {
                if isSelected(origin) { Platform.haptic(.problem) }
                reportShown(error, on: origin)
                if let idx = pendingPosts.firstIndex(where: { $0.id == id }) {
                    pendingPosts[idx].failure = error.localizedDescription
                }
            }
        }
    }

    /// Posts, or replies when `parent` is set, to `host`, the network the composer opened on. Pictures
    /// go up first, as many as the network takes (`maxPictures`), then the post, with the link after
    /// them while there's room for it. Returns once the network has it. If another network is showing
    /// by now, nothing is sent and the draft stays, since its mentions name the members of the network
    /// it was written for. `signed` gets the post as it will read back, with its hash, once it's signed
    /// and before it goes, so a thread can show a reply at once and the network's copy takes its place
    /// without a jump.
    /// `quote` is a post on this network it quotes, after the pictures. Without one, a link in the text to a
    /// post here quotes that post and leaves the text, as the iPhone composer's does as it's pasted: so a
    /// reply quotes the same way, with no Quote button.
    /// With `poll`, its options (NetworkPolls), `text` is its question and the post is a poll: no pictures,
    /// links or quote go with it, and the composer never sends one as a reply.
    func post(to host: String, text: String, link: String? = nil, images: [NetworkImage] = [], quote: NetworkPost? = nil,
              parent: NetworkPost? = nil, poll: [String]? = nil, signed: ((NetworkPost) -> Void)? = nil,
              onImageUploaded: ((Int, Int) -> Void)? = nil) async throws {
        guard let membership = memberships.first(where: { $0.host == host }) else { throw NetworkError.notSignedIn }
        guard host == selectedHost else {
            throw NetworkError.server(status: 0, message: "This post is for \(membership.title). Switch back to it to post.")
        }
        if let poll {
            try await postPoll(membership, question: text, options: poll, signed: signed)
            return
        }
        // What the network said before the pictures went up, in case another is chosen meanwhile.
        let networkPictures = maxPictures
        let authors = memberByFID
        let handles = Dictionary(members.map { ($0.username.lowercased(), $0.fid) }, uniquingKeysWith: { first, _ in first })
        var text = text
        var quote = quote
        if quote == nil, NetworkMessages.hasRoomForLink(pictures: images.count, network: networkPictures),
           let found = QuoteLinks.first(in: text, host: host), let quoted = await quotable(found.link.hash),
           let again = QuoteLinks.first(in: text, host: host), again.link == found.link {
            text = QuoteLinks.removing(again.range, from: text)
            quote = quoted
        }
        guard current(membership) != nil else { throw CancellationError() }
        // A quote takes a link's place: beside the pictures where links have their own room, or one of
        // two attachments on a network from before that.
        let limit = NetworkMessages.pictureLimit(network: networkPictures, link: quote != nil)
        var embeds = try await upload(Array(images.prefix(limit)), to: membership, onUploaded: onImageUploaded).map(NetworkMessages.Embed.link)
        guard let membership = current(membership) else { throw CancellationError() }
        let pictures = embeds.count
        let quoting = quote.flatMap { NetworkMessages.hasRoomForLink(pictures: pictures, network: networkPictures) ? $0 : nil }
        if let quoting { embeds.append(.post(fid: quoting.fid, hash: quoting.hash)) }
        let linkRoom = NetworkMessages.hasRoomForLink(pictures: embeds.count, network: networkPictures)
            && embeds.count - pictures < NetworkMessages.maxLinks
        let links = link.flatMap { linkRoom ? [$0] : nil } ?? []
        embeds += links.map(NetworkMessages.Embed.link)
        let date = Date.now
        let message = try NetworkMessages.post(fid: membership.fid, text: text, handles: handles, embeds: embeds,
                                               parent: parent.map { ($0.fid, $0.hash) }, key: membership.signingKey, date: date)
        // The quote shows on a reply at once, as the network will send it.
        let shownQuote = quoting.map { quoted in
            NetworkPost.Embed(type: "post", hash: quoted.hash,
                              post: NetworkPost.Quoted(hash: quoted.hash, fid: quoted.fid, text: quoted.text, time: quoted.time,
                                                       mentions: quoted.mentions, embeds: quoted.embeds.filter { $0.type == "image" },
                                                       message: quoted.message))
        }
        // Its mentions as the network will send them, each member once, so each @username links before
        // the network's copy is in.
        var named = Set<UInt64>()
        let mentions = CastMentions(draft: text, handles: handles).fids.filter { named.insert($0).inserted }.compactMap { fid in
            authors[fid].map { NetworkPost.Mention(fid: fid, username: $0.username) }
        }
        let sent = NetworkPost(hash: message.hash, fid: membership.fid, time: Int64(date.timeIntervalSince1970), text: text,
                               mentions: mentions, parent: parent?.hash, parentFid: parent?.fid, root: parent?.conversation,
                               embeds: shownQuote.map { [$0] } ?? [],
                               replies: 0, likes: 0, liked: false, deleted: false)
        signed?(sent)
        // The network it was signed for, even if another was chosen while pictures went up. With a
        // link, this app reads the page itself and the network reads nothing.
        try await signedIn(membership.host) { try await $0.submit(message, readsLinks: !links.isEmpty) }
        // The thread shows its optimistic reply via signed. Only put confirmed replies in Home's cache.
        if let parent, isSelected(membership), feedPost(sent.hash) == nil {
            threads = NetworkThread.adding(sent, to: parent, in: threads)
        }
        // A reply shows in its thread, which is answer enough.
        if parent == nil, isSelected(membership) { toast = "Sent" }
        // The post is in. The composer closes now, and the feed catches up behind it, then again once
        // the link's preview is there. A preview that fails leaves the post as it is.
        Task { if isSelected(membership) { await refreshFeed() } }
        guard !links.isEmpty else { return }
        let hash = message.hash
        Task {
            guard current(membership) != nil else { return }
            let uploaded = try? await signedIn(host) { await NetworkPreviews.send(links: links, hash: hash, client: $0) }
            if uploaded == true, isSelected(membership) { await refreshFeed() }
        }
    }

    /// A poll, from `post(to:)`: signed and sent, shown at once with its whole text and no votes.
    private func postPoll(_ membership: NetworkMembership, question: String, options: [String],
                          signed: ((NetworkPost) -> Void)?) async throws {
        let handles = Dictionary(members.map { ($0.username.lowercased(), $0.fid) }, uniquingKeysWith: { first, _ in first })
        let date = Date.now
        let message = try NetworkMessages.poll(fid: membership.fid, question: question, options: options, handles: handles,
                                               key: membership.signingKey, date: date)
        var named = Set<UInt64>()
        let mentions = CastMentions(draft: question, handles: handles).fids.filter { named.insert($0).inserted }.compactMap { fid in
            memberByFID[fid].map { NetworkPost.Mention(fid: fid, username: $0.username) }
        }
        let sent = NetworkPost(hash: message.hash, fid: membership.fid, time: Int64(date.timeIntervalSince1970),
                               text: NetworkPolls.text(question: question, options: options) ?? question, mentions: mentions,
                               parent: nil, embeds: [], replies: 0, likes: 0, liked: false, deleted: false,
                               poll: NetworkPost.Poll(options: options, counts: options.map { _ in 0 },
                                                      fids: options.map { _ in [] }, voted: nil))
        signed?(sent)
        try await signedIn(membership.host) { try await $0.submit(message) }
        guard isSelected(membership) else { return }
        toast = "Sent"
        Task { if isSelected(membership) { await refreshFeed() } }
    }

    /// Pictures sent at once after the first.
    private static let uploadsAtOnce = 3

    /// Uploads `images` and gives their links in the same order. The first goes alone, so a sign-in the
    /// session needs happens once, then the rest go `uploadsAtOnce` at a time: ten one after another is
    /// slow on a phone's connection. The first that fails stops the rest, and the post isn't sent.
    private func upload(_ images: [NetworkImage], to membership: NetworkMembership, onUploaded: ((Int, Int) -> Void)? = nil) async throws -> [String] {
        guard let first = images.first else { return [] }
        let total = images.count
        var doneCount = 0
        let firstLink = try await uploadPicture(first, to: membership)
        doneCount += 1
        onUploaded?(doneCount, total)
        let rest = Array(images.dropFirst())
        let restLinks = try await withThrowingTaskGroup(of: (Int, String).self, returning: [String].self) { group in
            var links = [String](repeating: "", count: rest.count)
            for (index, image) in rest.enumerated() {
                if index >= Self.uploadsAtOnce, let done = try await group.next() {
                    links[done.0] = done.1
                    doneCount += 1
                    onUploaded?(doneCount, total)
                }
                group.addTask {
                    let link = try await self.uploadPicture(image, to: membership)
                    return (index, link)
                }
            }
            while let done = try await group.next() {
                links[done.0] = done.1
                doneCount += 1
                onUploaded?(doneCount, total)
            }
            return links
        }
        return [firstLink] + restLinks
    }

    private struct PreuploadKey: Hashable {
        let host: String
        let digest: Data
    }

    /// Speculative `POST /media` uploads started while the user is still typing in the post or story
    /// composer (`preupload(_:to:)`). What clears it: consumption in `uploadPicture(_:to:)`, cap at 20
    /// entries, and `forgetSeen(_:)` when a network leaves or everything is forgotten.
    @ObservationIgnored private var preuploads: [PreuploadKey: Task<String, Error>] = [:]

    /// Starts uploading `image` to `host` in the background while the user finishes writing their post
    /// or story, so tapping Post/Share skips waiting on R2. Unused uploads expire on the server in 24 h.
    func preupload(_ image: NetworkImage, to host: String) {
        guard let origin = memberships.first(where: { $0.host == host && $0.status == .approved }) else { return }
        let key = PreuploadKey(host: host, digest: Data(SHA256.hash(data: image.data)))
        guard preuploads[key] == nil else { return }
        if preuploads.count >= 20, let oldest = preuploads.keys.first {
            preuploads.removeValue(forKey: oldest)?.cancel()
        }
        let (data, type) = (image.data, image.type)
        preuploads[key] = Task {
            guard current(origin) != nil else { throw CancellationError() }
            return try await self.signedIn(host) { try await $0.upload(data, type: type) }.url
        }
    }

    private func uploadPicture(_ image: NetworkImage, to origin: NetworkMembership) async throws -> String {
        guard current(origin) != nil else { throw CancellationError() }
        let host = origin.host
        let key = PreuploadKey(host: host, digest: Data(SHA256.hash(data: image.data)))
        if let existing = preuploads.removeValue(forKey: key), let url = try? await existing.value {
            return url
        }
        guard current(origin) != nil else { throw CancellationError() }
        let (data, type) = (image.data, image.type)
        return try await signedIn(host) { try await $0.upload(data, type: type) }.url
    }

    /// Serialize repeated taps on one poll or reaction, even when the first request is slow.
    /// Different memberships and different actions never wait on one another.
    private struct TapTarget: Hashable {
        enum Kind { case reaction, vote }
        let host: String
        let key: Data
        let hash: String
        let kind: Kind
    }

    @ObservationIgnored private var taps: [TapTarget: Task<Bool, Never>] = [:]

    @discardableResult
    func toggleLike(_ post: NetworkPost, liked: Bool? = nil,
                    reread: (@MainActor () async -> Void)? = nil) async -> Bool {
        guard let origin = selected else {
            await reread?()
            return false
        }
        return await submitTap(post, on: origin, kind: .reaction, reread: reread) { member in
            try NetworkMessages.like(!(liked ?? post.liked), fid: member.fid, target: (post.fid, post.hash),
                                     key: member.signingKey)
        }
    }

    @discardableResult
    func vote(_ post: NetworkPost, option: Int, on origin: NetworkMembership) async -> Bool {
        await submitTap(post, on: origin, kind: .vote) { member in
            try NetworkMessages.vote(fid: member.fid, target: (post.fid, post.hash), option: option, key: member.signingKey)
        }
    }

    private func submitTap(_ post: NetworkPost, on origin: NetworkMembership, kind: TapTarget.Kind,
                           reread: (@MainActor () async -> Void)? = nil,
                           sign: @escaping @MainActor (NetworkMembership) throws -> SnapchainMessage) async -> Bool {
        let target = TapTarget(host: origin.host, key: origin.signInKey, hash: post.hash, kind: kind)
        let previous = taps[target]
        let task = Task { () -> Bool in
            _ = await previous?.value
            guard selectedHost == origin.host, let member = current(origin) else { return false }
            do {
                let message = try sign(member)
                try await signedIn(origin.host) { try await $0.submit(message) }
                return true
            } catch is CancellationError {
                return false
            } catch {
                if isSelected(origin) { problem = error.localizedDescription }
                return false
            }
        }
        taps[target] = task
        let sent = await task.value
        // Each tap finishes the screen's write, even on failure (ThreadReload). Only the last
        // refreshes Home. A screen reading its own copy can skip Home if the post isn't there.
        async let screen = reread?()
        if taps[target] == task {
            taps[target] = nil
            if sent, isSelected(origin) {
                if post.isStory { await refreshStories() }
                else if reread == nil || feedPost(post.hash) != nil { await refreshFeed() }
            }
        }
        _ = await screen
        return sent
    }

    func delete(_ post: NetworkPost) async throws {
        guard let membership = selected else { return }
        let message = try NetworkMessages.removal(fid: membership.fid, target: post.hash, key: membership.signingKey)
        try await signedIn(membership.host) { try await $0.submit(message) }
        if selected?.key == membership.key { lastDeletedPost = post.hash }
        bookmarks.invalidateResults()
        toast = "Deleted"
        await refreshFeed(removing: true)
    }

    func adminLink() async throws -> URL {
        try await signedIn { try await $0.adminLink() }
    }

    /// Tells the originating network's admin about an error a screen shows (NetworkErrorReports).
    func reportShown(_ error: any Error, on origin: NetworkMembership) {
        guard let member = current(origin) else { return }
        NetworkErrorReports.shared.report(error, membership: member, transport: transport)
    }

    // MARK: Stories

    /// Whether the selected network's stories show here: on iPhone, on a network that takes them.
    var showsStories: Bool { NetworkStories.available && storiesOn }

    /// The row at the top of the feed: you, then people with stories you haven't seen, then the rest,
    /// live ones only. Empty when nobody has a live story.
    var storyRow: [NetworkStoryPerson] {
        guard showsStories else { return [] }
        let live = NetworkStories.live(stories, at: Int64(Date.now.timeIntervalSince1970))
        return NetworkStories.ordered(NetworkStories.markingYours(live, you: ownFID, watched: Set(watchedYours.keys)),
                                      you: ownFID, seen: seenStories)
    }

    /// Your live stories here, oldest first.
    var yourStories: NetworkStoryPerson? { storyRow.first { $0.fid == ownFID } }

    /// Live stories, without any whose signature doesn't check out. Nil when they couldn't be read.
    nonisolated private static func readStories(_ client: NetworkClient,
                                                previous: AppliedStories? = nil) async -> (people: [NetworkStoryPerson], applied: AppliedStories)? {
        guard let tagged = try? await client.storiesTagged() else { return nil }
        if let previous, !previous.hasUnchecked,
           (tagged.etag != nil && tagged.etag == previous.etag) || tagged.value == previous.raw {
            return (previous.checked, previous)
        }
        let all = tagged.value.flatMap(\.stories)
        let check = all.isEmpty ? .none : await NetworkSignatures.shared.check(all, client: client)
        let checked: [NetworkStoryPerson] = tagged.value.compactMap { person in
            var person = person
            person.stories = person.stories.filter { !check.fails($0) }
            return person.stories.isEmpty ? nil : person
        }
        let applied = AppliedStories(etag: tagged.etag, raw: tagged.value, checked: checked, hasUnchecked: !check.unchecked.isEmpty)
        return (checked, applied)
    }

    /// How many upcoming feed threads have their avatars and pictures prefetched ahead of scroll.
    static let feedPrefetchAhead = 4
    private static let runningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    /// Maximum images prefetched in a single lookahead burst so multi-photo posts don't saturate cellular.
    static let feedPrefetchMaxImages = 12

    /// Uncached `(url, maxPixels)` pairs for the next `count` threads after `threadIndex`, using the exact
    /// decode sizes `CastAvatar` and `CastPicture` read so prefetched bitmaps hit `CastImages.cached` on frame 0.
    func feedPrefetchTargets(after threadIndex: Int, count: Int = NetworkModel.feedPrefetchAhead) -> [(url: URL, maxPixels: Int)] {
        let start = threadIndex + 1
        guard start >= 0, start < threads.count else { return [] }
        let end = min(threads.count, start + count)
        var targets: [(url: URL, maxPixels: Int)] = []
        var seen: Set<String> = []
        func add(_ url: URL, maxPixels: Int) {
            guard targets.count < Self.feedPrefetchMaxImages else { return }
            let identity = CastImages.identity(url)
            let key = "\(maxPixels) \(identity)"
            guard seen.insert(key).inserted else { return }
            if CastImages.cached(identity: identity, maxPixels: maxPixels) == nil {
                targets.append((url, maxPixels))
            }
        }
        for thread in threads[start..<end] {
            thread.forEachPost { post in
                guard targets.count < Self.feedPrefetchMaxImages else { return }
                let c = cast(for: post, underCards: true)
                if let avatar = c.avatarURL {
                    add(avatar, maxPixels: CastAvatar.maxPixels)
                }
                let pics = c.pictures
                for pic in pics {
                    let px = pics.count > 1 ? CastImages.rowPicturePixels(ratio: pic.ratio) : CastImages.feedPicturePixels
                    add(pic.url, maxPixels: px)
                }
            }
            if targets.count >= Self.feedPrefetchMaxImages { return targets }
        }
        return targets
    }

    func prefetchFeedImages(afterThreadID id: String) {
        guard !Self.runningTests else { return }
        feedLookahead.schedule { [weak self] in
            guard let self, let index = self.threads.firstIndex(where: { $0.id == id }) else { return [] }
            return self.feedPrefetchTargets(after: index)
        }
    }

    /// How many unseen story rings have their first unseen image pre-warmed at `.utility` priority.
    static let storyPrewarmLimit = 3
    /// How many more after those have it downloaded to disk, undecoded, so they open without the network.
    static let storyDownloadLimit = 12

    /// First unseen story picture URLs for the top unseen rings, in row order.
    func storyPrewarmURLs(limit: Int = storyPrewarmLimit) -> [URL] {
        var urls: [URL] = []
        var seenIdentities: Set<String> = []
        for person in storyRow where person.hasUnseen {
            guard urls.count < limit else { break }
            let story = person.stories.first { !$0.isSeen && !seenStories.contains($0.hash.lowercased()) } ?? person.stories.first
            guard let story, let url = cast(for: story).pictures.first?.url else { continue }
            let id = CastImages.identity(url)
            if seenIdentities.insert(id).inserted {
                urls.append(url)
            }
        }
        return urls
    }

    /// Takes a fresh read, and forgets what was marked seen here once the network says so too.
    private func takeStories(_ people: [NetworkStoryPerson]) {
        if stories != people { stories = people }
        let unseen = Set(people.flatMap(\.stories).filter { !$0.isSeen }.map { $0.hash.lowercased() })
        let nextSeen = seenStories.intersection(unseen)
        if seenStories != nextSeen { seenStories = nextSeen }
        prewarmStories()
    }

    /// Pre-warms the first unseen image of the top unseen story rings into `viewerMemory` at low priority
    /// so tapping a ring renders on frame 0 instead of waiting on a cold fetch (`story_open` p95), then
    /// downloads the next rings' to disk without decoding them, so those open from disk.
    /// Leaves the feed's own work alone: it runs on every read with stories, and cancelling the feed's image
    /// lookahead and the kept feed's precompute here would throw them away.
    private func prewarmStories() {
        storyPrewarmTask?.cancel()
        storyPrewarmTask = nil
        guard !Self.runningTests else { return }
        let rings = storyPrewarmURLs(limit: Self.storyPrewarmLimit + Self.storyDownloadLimit)
        let decoded = rings.prefix(Self.storyPrewarmLimit).filter { CastImages.cached($0, maxPixels: CastImages.feedPicturePixels) == nil }
        let downloaded = rings.dropFirst(Self.storyPrewarmLimit).filter { CastImages.cached($0, maxPixels: CastImages.feedPicturePixels) == nil }
        guard !decoded.isEmpty || !downloaded.isEmpty else { return }
        storyPrewarmTask = Task(priority: .utility) {
            for url in decoded {
                if Task.isCancelled { return }
                _ = await CastImages.load(url, maxPixels: CastImages.feedPicturePixels, for: .storyPrewarm)
            }
            for url in downloaded {
                if Task.isCancelled { return }
                await CastImages.download(url)
            }
        }
    }

    /// Reads stories alone, after one of yours is shared, liked, or deleted.
    func refreshStories() async {
        guard showsStories, let host = selectedHost else { return }
        let previous = appliedStories[host]
        let read = try? await signedIn(host) { await Self.readStories($0, previous: previous) }
        guard let result = read ?? nil else { return }
        appliedStories[host] = result.applied
        guard host == selectedHost else { return }
        takeStories(result.people)
    }

    /// You watched a story: it's seen here at once, then the network hears, for its author's Seen by.
    /// Your own is kept on this iPhone only, so your ring goes back to a hairline; the network hears nothing.
    func markSeen(_ story: NetworkPost) {
        if story.fid == ownFID {
            let hash = story.hash.lowercased()
            guard watchedYours[hash] == nil else { return }
            var kept = NetworkStories.keptWatched(watchedYours, at: Int64(Date.now.timeIntervalSince1970))
            kept[hash] = story.time
            watchedYours = kept
            UserDefaults.standard.set(kept, forKey: Self.watchedYoursKey)
            return
        }
        guard !story.isSeen, seenStories.insert(story.hash.lowercased()).inserted,
              let host = selectedHost else { return }
        let hash = story.hash
        // Fire and forget: a story that ended meanwhile answers 404, which is expected and goes to no one.
        Task { try? await signedIn(host) { try await $0.markSeen(hash) } }
    }

    /// Shares a story to `host` (defaulting to the selected network): the picture goes up first, then the
    /// story, signed. Several from the composer go a second apart, oldest first, so they show in its order;
    /// only the `last` says Shared and reads the row again.
    func postStory(to targetHost: String? = nil, text: String, image: NetworkImage?, date: Date = .now, last: Bool = true) async throws {
        let host = targetHost ?? selectedHost
        guard let host, let membership = memberships.first(where: { $0.host == host }), membership.status == .approved else {
            throw NetworkError.notSignedIn
        }
        if targetHost == nil { guard showsStories else { throw NetworkError.notSignedIn } }
        var link: String?
        if let image { link = try await uploadPicture(image, to: membership) }
        guard let membership = current(membership) else { throw CancellationError() }
        let message = try NetworkMessages.story(fid: membership.fid, text: text, image: link, key: membership.signingKey, date: date)
        try await signedIn(host) { try await $0.submit(message) }
        guard last, isSelected(membership) else { return }
        toast = "Shared"
        await refreshStories()
    }

    // MARK: Lobby

    /// Whether the selected network's Lobby shows here: on iPhone, where the network has one.
    var showsLobby: Bool { NetworkStories.available && lobbyOn }

    /// Reads the Lobby's new lines and who's here. `here` says the room is open, so you count among them.
    /// Quiet when it fails: the next poll tries again.
    func refreshLobby(here: Bool) async {
        guard showsLobby, let host = selectedHost else { return }
        let room = lobby
        let after = room.readThrough
        guard let page = try? await signedIn(host, { try await $0.lobby(after: after, here: here) }),
              host == selectedHost, room === lobby else { return }
        room.take(page, now: Int64(Date.now.timeIntervalSince1970))
    }

    /// Keeps the open room fresh while it shows. Where the network has the live room, a socket says when
    /// to read (`holdLive`). Without one, or while it can't be had, a read every second while people are
    /// talking and every four seconds when it's quiet (`NetworkLobbyRoom.readEvery`). Ends when the task
    /// that runs it is cancelled.
    func keepLobbyFresh() async {
        var lastRead = ContinuousClock.now - .seconds(60)
        var liveAt = ContinuousClock.now
        var wait = NetworkLobby.liveRetry
        while !Task.isCancelled {
            if lobbyLiveOn, let host = selectedHost, ContinuousClock.now >= liveAt {
                // Read first, which counts you here, so the others see you when the room tells them you came.
                await readLobby()
                let opened = ContinuousClock.now
                // A read with each ping keeps you counted here.
                await holdLive(host, heard: { await self.readLobby() }, pinged: { await self.readLobby() })
                lastRead = .now
                if ContinuousClock.now - opened >= NetworkLobby.liveSteady {
                    wait = NetworkLobby.liveRetry
                    liveAt = .now
                } else {
                    liveAt = .now + wait
                    wait = min(wait * 2, NetworkLobby.liveRetryMost)
                }
                continue
            }
            if ContinuousClock.now - lastRead >= lobby.readEvery(now: Int64(Date.now.timeIntervalSince1970)) {
                lastRead = .now
                await readLobby()
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Holds a live socket open until it closes or fails, or the task is cancelled. Each "new" runs `heard`;
    /// every 20 seconds a ping keeps the socket up and `pinged` runs. A ping the network didn't answer by
    /// the next one (the hub says "pong" to each, `lobby-hub.ts`), or one that couldn't be sent, ends it, and
    /// the caller opens another: a phone's socket can die without closing, as when it changes networks, and
    /// the room went on waiting for a "new" that never came.
    private func holdLive(_ host: String, scope: String? = nil, heard: @escaping @MainActor @Sendable () async -> Void,
                          pinged: @escaping @MainActor @Sendable () async -> Void = {},
                          said: @escaping @MainActor @Sendable (String) -> Void = { _ in }) async {
        guard let socket = try? await signedIn(host, { try $0.lobbyLive(scope: scope) }) else { return }
        socket.resume()
        let pongs = LobbyPongs()
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    while let message = try? await socket.receive() {
                        switch message {
                        case .string("new"): Task { await heard() }
                        case .string("pong"): pongs.heard()
                        case .string(let words): Task { await said(words) }
                        default: break
                        }
                    }
                }
                group.addTask {
                    var pings = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(for: NetworkLobby.liveCheck)
                        guard !Task.isCancelled, pongs.answered(pings) else { return }
                        do { try await socket.send(.string("ping")) } catch { return }
                        pings += 1
                        await pinged()
                    }
                }
                // The socket closed or failed: stop the pings, and let the caller go back to reading.
                await group.next()
                group.cancelAll()
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
        socket.cancel(with: .normalClosure, reason: nil)
    }

    /// Holds a lightweight `GET /lobby/live?scope=feed` WebSocket open while the app is active so Home learns
    /// of new posts, replies, stories, and deletes immediately instead of waiting on the 60 s poll timer.
    /// Ends (closing the socket) when the task is cancelled (backgrounding or switching networks).
    func keepFeedLive() async {
        var wait = NetworkLobby.liveRetry
        while !Task.isCancelled {
            guard lobbyLiveOn, let host = selectedHost else { return }
            let opened = ContinuousClock.now
            await holdLive(host, scope: "feed", heard: { await self.refreshFromFeedSignal() })
            guard !Task.isCancelled else { return }
            if ContinuousClock.now - opened >= NetworkLobby.liveSteady {
                wait = NetworkLobby.liveRetry
            } else {
                try? await Task.sleep(for: wait)
                wait = min(wait * 2, NetworkLobby.liveRetryMost)
            }
        }
    }

    /// Opens the selected network's chats: kept ones at once, and a first time when the network offers them. Only
    /// where the Keychain is this app's own, so tests that count requests never make a key.
    private func openChats(offered: Bool) {
        guard let membership = selected, membership.status == .approved, sharesSessions, NetworkStories.available else {
            if chats != nil { chats = nil }
            return
        }
        if let chats, chats.isFor(membership) { return }
        let kept = ChatStore(membership: membership)
        chats = offered || kept.exists ? NetworkChats(membership: membership, store: kept) { [weak self] work in
            guard let self else { throw CancellationError() }
            try await self.signedIn(membership.host, work)
        } : nil
    }

    /// Keeps chats read while the app is in front: at once, whenever the network's socket says "new", and
    /// every 30 seconds without one. Ends when the task is cancelled.
    func keepChatsFresh() async {
        while !Task.isCancelled {
            guard let chats, let host = selectedHost else { return }
            await chats.refresh()
            await holdLive(host, scope: "chats", heard: { await chats.refresh() }, pinged: { chats.tidy() }, said: { chats.hear($0) })
            guard !Task.isCancelled else { return }
            await chats.refresh()
            try? await Task.sleep(for: NetworkLobby.barPoll)
        }
    }

    /// Coalesces `"new"` signals from the feed hub so a burst of posts triggers at most one trailing refresh.
    private func refreshFromFeedSignal() async {
        guard !feedSignalRefreshing else {
            feedSignalAgain = true
            return
        }
        feedSignalRefreshing = true
        repeat {
            feedSignalAgain = false
            await refresh()
        } while feedSignalAgain && !Task.isCancelled
        feedSignalRefreshing = false
    }

    /// Reads the open room, one read at a time: asked again during one, it reads once more after it, so a
    /// burst of "new" costs two reads, not one each.
    private func readLobby() async {
        guard !lobbyReading else {
            lobbyReadAgain = true
            return
        }
        lobbyReading = true
        repeat {
            lobbyReadAgain = false
            await refreshLobby(here: true)
        } while lobbyReadAgain
        lobbyReading = false
    }

    /// Says a line in the selected network's Lobby, answering `reply` if given. It shows at once, marked
    /// sending, and lines go to the network one at a time, in the order they were said, so a quick run of
    /// them arrives in order.
    func sayInLobby(_ text: String, reply: NetworkLobbyQuote? = nil) {
        guard showsLobby, let fid = selected?.fid else { return }
        lobby.say(text, reply: reply, fid: fid, now: Int64(Date.now.timeIntervalSince1970))
        // The network stops showing you typing when the line comes, so the next one says so at once.
        lobbyTyped = nil
        sendLobbyLines(lobby)
    }

    /// Tells the others in the Lobby you're typing, at most every 4 seconds (`NetworkLobby.typingEvery`):
    /// the network shows you typing for 6. Quiet when it fails, as on a network from before typing.
    func typingInLobby() {
        guard showsLobby, let origin = selected else { return }
        let room = ObjectIdentifier(lobby)
        if let typed = lobbyTyped, typed.room == room, ContinuousClock.now - typed.at < NetworkLobby.typingEvery { return }
        lobbyTyped = (room, .now)
        Task {
            guard isSelected(origin), showsLobby, ObjectIdentifier(lobby) == room else { return }
            try? await signedIn(origin.host) { try await $0.typingInLobby() }
        }
    }

    /// A line that didn't go tries again.
    func retryInLobby(_ id: UUID) {
        lobby.retry(id)
        sendLobbyLines(lobby)
    }

    /// Sends the room's waiting lines, oldest first, one at a time. One that fails is marked and the rest
    /// still go to the original account even if another network is now on screen.
    private func sendLobbyLines(_ room: NetworkLobbyRoom) {
        guard !room.sending, let origin = selected else { return }
        let host = origin.host
        room.sending = true
        Task {
            while current(origin) != nil, room === lobby || pendingLobbies[host] === room,
                  let next = room.nextToSend, next.fid == origin.fid {
                room.markSending(next.id)
                do {
                    let line = try await signedIn(host) { try await $0.sayInLobby(next.text, reply: next.reply?.id) }
                    room.sent(next.id, as: line, now: Int64(Date.now.timeIntervalSince1970))
                } catch {
                    room.failed(next.id, error.localizedDescription)
                    if room === lobby { Platform.haptic(.problem) }
                }
            }
            room.sending = false
            if room.outgoing.isEmpty, pendingLobbies[host] === room {
                pendingLobbies[host] = nil
            }
        }
    }

    // MARK: Story replies

    /// Replies to someone's story: a post in the feed that quotes the story, so it carries the story's
    /// mark there (docs/NETWORK.md, Stories), and the story's author hears of it as a reply.
    func replyToStory(_ story: NetworkPost, text: String) async throws {
        guard showsStories, let membership = selected, membership.status == .approved else { throw NetworkError.notSignedIn }
        let handles = Dictionary(members.map { ($0.username.lowercased(), $0.fid) }, uniquingKeysWith: { first, _ in first })
        let message = try NetworkMessages.post(fid: membership.fid, text: text, handles: handles,
                                               embeds: [.post(fid: story.fid, hash: story.hash)], key: membership.signingKey)
        try await signedIn(membership.host) { try await $0.submit(message) }
        guard isSelected(membership) else { return }
        toast = "Sent"
        Task { if isSelected(membership) { await refreshFeed() } }
    }

    /// Sends a story reply in the background so the reply card dismisses at 0 ms.
    func replyToStoryInBackground(_ story: NetworkPost, text: String) {
        guard let origin = selected else { return }
        Task {
            guard isSelected(origin) else { return }
            do {
                try await replyToStory(story, text: text)
                Platform.haptic(.done)
            } catch {
                reportShown(error, on: origin)
                guard isSelected(origin) else { return }
                Platform.haptic(.problem)
                toast = "Couldn’t send reply"
            }
        }
    }

    /// Deletes one of your stories. It leaves the row here at once.
    func deleteStory(_ story: NetworkPost) async throws {
        guard let membership = selected, story.fid == membership.fid else { return }
        let message = try NetworkMessages.removal(fid: membership.fid, target: story.hash, key: membership.signingKey)
        try await signedIn(membership.host) { try await $0.submit(message) }
        stories = stories.compactMap { person in
            var person = person
            person.stories.removeAll { $0.hash.lowercased() == story.hash.lowercased() }
            return person.stories.isEmpty ? nil : person
        }
        toast = "Deleted"
        await refreshStories()
    }

    /// A page of who liked a post, newest first. Never cached: it follows likes as they come and go.
    func likers(of post: NetworkPost, cursor: String? = nil, limit: Int? = nil) async throws -> NetworkLikers {
        let hash = post.hash
        return try await signedIn { try await $0.likers(of: hash, cursor: cursor, limit: limit) }
    }

    /// Pages of who voted read at most, 1,000 voters, past any network this app is in.
    static let voterPages = 10

    /// Who voted in a poll, newest first, with the option each chose: page after page until the last, or
    /// `voterPages`. Never cached: it follows votes as they come and move.
    func voters(of post: NetworkPost) async throws -> [NetworkVoters.Voter] {
        let hash = post.hash
        var voters: [NetworkVoters.Voter] = []
        var seen = Set<UInt64>()
        var cursor: String?
        for _ in 0..<Self.voterPages {
            let after = cursor
            let page = try await signedIn { try await $0.voters(of: hash, cursor: after) }
            voters += page.voters.filter { seen.insert($0.fid).inserted }
            guard let next = page.next, next != cursor else { break }
            cursor = next
        }
        return voters
    }

    /// Who watched one of your stories, newest first.
    func storyViews(_ story: NetworkPost) async throws -> NetworkStoryViews {
        let hash = story.hash
        return try await signedIn { try await $0.views(of: hash) }
    }

    // MARK: Invites

    /// How long an invite made in the app works.
    static let inviteLifetime: TimeInterval = 7 * 24 * 60 * 60

    /// The selected network's invites that can still let someone in, newest first. Admins only.
    func openInvites() async throws -> [NetworkAdminInvite] {
        let now = Int64(Date.now.timeIntervalSince1970)
        return try await signedIn { try await $0.invites() }.filter { $0.isOpen(at: now) }
    }

    /// A one-use invite, for anyone, that works for 7 days.
    func makeInvite() async throws -> NetworkAdminInvite {
        let expires = Int64(Date.now.addingTimeInterval(Self.inviteLifetime).timeIntervalSince1970)
        return try await signedIn { try await $0.createInvite(expires: expires) }
    }

    func revokeInvite(_ code: String) async throws {
        try await signedIn { try await $0.revokeInvite(code) }
        toast = "Revoked the invite"
    }

    func setMuted(_ fid: UInt64, _ muted: Bool) async throws {
        try await signedIn { try await $0.mute(fid, muted) }
        bookmarks.invalidateResults()
        if let host = selectedHost {
            appliedFeeds[host] = nil
            appliedActivities[host] = nil
        }
        // The list is read every few minutes, so it changes here at once, and the next read brings it again.
        let mark = { if let index = self.members.firstIndex(where: { $0.fid == fid }) { self.members[index].muted = muted } }
        mark()
        slowReadAt = nil
        toast = "\(muted ? "Muted" : "Unmuted") \(handle(for: fid))"
        await refresh()
        // A read already under way when the mute went through can bring the list from before it.
        mark()
    }

    func report(_ post: NetworkPost, note: String) async throws {
        try await signedIn { try await $0.report(post.hash, note: note) }
        toast = "Reported"
    }

    func updateProfile(displayName: String, bio: String) async throws {
        guard let host = selectedHost else { return }
        let member = try await signedIn(host) { try await $0.updateProfile(displayName: displayName, bio: bio) }
        guard host == selectedHost else { return }
        await take(you: member, on: host)
    }

    /// Optimistically applies profile edits immediately so `NetworkProfileView` dismisses at 0 ms,
    /// reconciles with server truth on success, and rolls back with a toast on failure.
    func updateProfileInBackground(displayName: String, bio: String) {
        guard let origin = selected else { return }
        let host = origin.host
        let previous = you
        if var updated = you {
            updated.displayName = displayName
            updated.bio = bio
            you = updated
            if let index = members.firstIndex(where: { $0.fid == updated.fid }) {
                members[index].displayName = displayName
                members[index].bio = bio
            }
        }
        toast = "Saved"
        Task {
            guard current(origin) != nil else { return }
            do {
                let member = try await signedIn(host) { try await $0.updateProfile(displayName: displayName, bio: bio) }
                guard host == selectedHost else { return }
                await take(you: member, on: host)
                Platform.haptic(.done)
            } catch {
                reportShown(error, on: origin)
                guard isSelected(origin) else { return }
                Platform.haptic(.problem)
                if host == selectedHost, let previous {
                    await take(you: previous, on: host)
                }
                toast = "Couldn’t save profile"
            }
        }
    }

    /// You as the network just answered a change to your profile: `you`, and your row in the members list,
    /// which every post row reads, so a new name or picture shows at once. The poll's read skips members for
    /// `slowPollInterval`, so waiting for it left the old one for up to 10 minutes; reading the feed again
    /// here only made Save wait. A read already under way can bring the list from before the change, so
    /// the row is put right again once it's done, as `setMuted` does.
    private func take(you member: NetworkMember, on host: String) async {
        you = member
        let mark = {
            guard host == self.selectedHost, let index = self.members.firstIndex(where: { $0.fid == member.fid }) else { return }
            var updated = member
            updated.muted = self.members[index].muted
            if self.members[index] != updated { self.members[index] = updated }
        }
        mark()
        if let reading, reading.host == host {
            await reading.task.value
            mark()
        }
    }

    /// Pull to refresh on Members and Muted: the feed's read, with members and the network's name even if
    /// the last read had them a moment ago (the poll reads them every `slowPollInterval`).
    func refreshMembers() async {
        slowReadAt = nil
        await refresh()
        // A read already under way when this started may not have asked for them; one more does.
        if slowReadAt == nil { await refresh() }
    }

    /// Uploads a picture for this network.
    func setAvatar(_ image: NetworkImage) async throws {
        guard let host = selectedHost else { return }
        try await setAvatar(image, on: host)
    }

    /// Uploads a new avatar in the background so `NetworkProfileView` never traps the user while uploading.
    func setAvatarInBackground(_ image: NetworkImage) {
        guard let origin = selected else { return }
        let host = origin.host
        toast = "Picture updated"
        Task {
            guard current(origin) != nil else { return }
            do {
                try await setAvatar(image, on: host)
                Platform.haptic(.done)
            } catch {
                reportShown(error, on: origin)
                guard isSelected(origin) else { return }
                Platform.haptic(.problem)
                toast = "Couldn’t update picture"
            }
        }
    }

    /// The same for `host`, showing or not, as the first run's picture step does before it shows.
    func setAvatar(_ image: NetworkImage, on host: String) async throws {
        let (data, type) = (image.data, image.type)
        guard let origin = memberships.first(where: { $0.host == host }) else { throw NetworkError.notSignedIn }
        let avatar = try await signedIn(host) { try await $0.upload(data, type: type) }.id
        guard current(origin) != nil else { throw CancellationError() }
        let member = try await signedIn(host) { try await $0.setAvatar(avatar) }
        guard host == selectedHost else { return }
        await take(you: member, on: host)
    }

    // MARK: Post links

    /// A post link that arrived, until its network's screen opens the post. A link to a network this
    /// device isn't in waits here while Add Network runs, with the address filled in.
    private(set) var linkedPost: PostLink?

    /// An invite link that arrived, until Sign in takes it.
    private(set) var linkedInvite: InviteLink?

    /// A network address opened with `fatline://open?network=<host>` when this device isn't in it,
    /// until Sign in fills it and starts the passkey sign-in.
    private(set) var linkedSignInHost: String?

    /// A link is waiting for Sign in, to a network this device isn't in.
    var linkWaits: Bool {
        guard let host = linkedInvite?.host ?? linkedSignInHost else { return false }
        return !memberships.contains { $0.host == host && $0.status == .approved }
    }

    /// What a link asks the screens to do.
    enum LinkTarget: Equatable {
        /// Switched to the post's network, which opens it.
        case post
        /// Not a member there: Sign in, with the address or invite filled in.
        case join
        /// An invite or open link to a network this device is already in: switched to it.
        case network
        /// A browser asking to be signed in: the app asks first (`approveBrowser`). Nothing has changed.
        case browser(BrowserLink)
    }

    /// Takes a post's link, an invite's, a browser's, or a network open link: `fatline://open`,
    /// `https://<host>/p/<hash>`, `fatline://join`, `https://<host>/i/<code>`, or `https://<host>/w/<key>`.
    func open(_ url: URL) -> LinkTarget? {
        if let invite = InviteLink(url) {
            if memberships.contains(where: { $0.host == invite.host && $0.status == .approved }) {
                select(invite.host)
                return .network
            }
            linkedInvite = invite
            return .join
        }
        if let browser = BrowserLink(url) { return .browser(browser) }
        if let link = PostLink(url) {
            // Its message shows, and the post doesn't wait to open by surprise later.
            if turnedDown.contains(link.host) {
                select(link.host)
                return .network
            }
            linkedPost = link
            guard memberships.contains(where: { $0.host == link.host }) else { return .join }
            select(link.host)
            return .post
        }
        // `fatline://open?network=<host>` from a network's "Already Have It? Open Fatline": selects the
        // network if already in, or opens Sign in with the address filled and starts the passkey sign-in.
        if let host = Self.openNetworkHost(url) {
            if memberships.contains(where: { $0.host == host && $0.status == .approved }) {
                select(host)
                return .network
            }
            linkedSignInHost = host
            return .join
        }
        return nil
    }

    /// The host in `fatline://open?network=<host>` when no `post`, `web`, or `back` query item is present.
    private static func openNetworkHost(_ url: URL) -> String? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "fatline",
              parts.host?.lowercased() == "open",
              parts.path.isEmpty || parts.path == "/" else { return nil }
        let items = parts.queryItems ?? []
        if items.contains(where: { $0.name == "post" || $0.name == "web" || $0.name == "back" }) { return nil }
        guard let raw = items.first(where: { $0.name == "network" })?.value else { return nil }
        return NetworkMessages.host(from: raw)
    }

    /// The post a link asked for, when `host`'s screen is the one showing. It stays until
    /// `linkedPostOpened`, so a screen that goes away midway leaves it for the next.
    func linkedPost(in host: String) -> PostLink? {
        linkedPost?.host == host ? linkedPost : nil
    }

    /// The link's post showed, or turned out not to be there.
    func linkedPostOpened(_ link: PostLink) {
        if linkedPost == link { linkedPost = nil }
    }

    /// The invite a link brought, for Sign in to open in the sheet. Taking it clears it, so it runs once.
    func takeLinkedInvite() -> InviteLink? {
        defer { linkedInvite = nil }
        return linkedInvite
    }

    /// The network host a `fatline://open?network=<host>` link brought. Taking it clears it.
    func takeLinkedSignInHost() -> String? {
        defer { linkedSignInHost = nil }
        return linkedSignInHost
    }

    /// Sign in closed. A link to a network that still isn't joined is dropped, so it doesn't open
    /// later by surprise.
    func addNetworkClosed() {
        linkedInvite = nil
        linkedSignInHost = nil
        guard let link = linkedPost, !memberships.contains(where: { $0.host == link.host }) else { return }
        linkedPost = nil
    }

    /// The post a link opens: the post itself, or for a reply, the post it answers, as the feed does.
    func linkedThread(_ hash: String) async throws -> NetworkPost {
        let post = try await thread(hash).post
        guard let parent = post.parent else { return post }
        return try await thread(parent).post
    }

    // MARK: Browsers

    /// The membership a browser's link would be approved under, or why this device can't approve it.
    func membership(for link: BrowserLink) -> Result<NetworkMembership, BrowserLink.Problem> {
        turnedDown.contains(link.host) ? .failure(.notApproved) : link.membership(in: memberships)
    }

    /// What approves this device's network keys on a membership's network: its own device key.
    func signer(for membership: NetworkMembership) -> NetworkDeviceSigner? {
        membership.ownSigner
    }

    /// Approves a browser's key for this account on the link's network, once the person has said so.
    /// Returns where the account stands there: the browser is in, or waits for the admin as this
    /// device does.
    func approveBrowser(_ link: BrowserLink) async throws -> NetworkMembership.Status {
        let membership = try membership(for: link).get()
        guard let signer = signer(for: membership) else { throw BrowserLink.Problem.notMember }
        let status = try await NetworkClient.approveBrowser(link, signer: signer)
        // An invite in the link, or the admin, let this account in meanwhile: this device signs in too.
        if status == .approved, membership.status == .pending { await checkAgain(link.host) }
        return status
    }

    /// Signs a browser out of this account on the selected network for good, from its line in Activity.
    /// Activity's next read has it as signed out.
    func signOut(_ browser: NetworkBrowserNote) async throws {
        try await signedIn { try await $0.endKey(browser.key) }
    }

    /// The address that opens a post, for sharing with other members.
    func link(for post: NetworkPost) -> URL? {
        guard let host = selectedHost else { return nil }
        return NetworkMessages.origin(host).appending(path: "p/\(post.hash)")
    }

    func leave() async throws {
        guard let membership = selected else { return }
        try await signedIn(membership.host) { try await $0.leave() }
        // Leaving ended every session there already.
        if sharesSessions { await saved.forget(membership.host) }
        remove(membership.host)
    }

    /// Whether this device is the only way into its account on `host`: it has no passkey there, or
    /// the list can't be read. Signing out then leaves only a welcome-back link from the admin.
    func onlyWayIn(_ host: String) async -> Bool {
        guard let membership = memberships.first(where: { $0.host == host }) else { return false }
        // The Fatline passkey opens it, wherever else they are.
        if membership.fatlineLinked == true { return false }
        guard let kept = try? await passkeys(on: host) else { return true }
        return kept.isEmpty
    }

    /// Signs this device out of one network: its network key there ends for good, with its session and
    /// what it hears, and the network comes off this device. The member's other devices stay signed in,
    /// and this one can sign in again as on a new device. Doesn't wait on the network: a key this device
    /// forgets can't sign anything again, so when ending it fails (offline), its session ends as
    /// `forget` ends one, and the network's copy only waits to be dropped, as the web's Sign Out does.
    func signOut(of host: String) async {
        guard let membership = memberships.first(where: { $0.host == host }) else { return }
        do {
            let key = try membership.signingKey.publicKey.rawRepresentation.hex
            try await signedIn(host) { try await $0.endKey(key) }
        } catch {
            Self.endSessions([membership])
        }
        remove(host)
    }

    /// Ends every session and forgets local memberships. The networks still list this device.
    func forgetEverything() {
        if let push { Task { await pushWork { _ in await push.stopAll() } } }
        for membership in memberships {
            networkGone?(membership.host)
            ChatStore.forget(membership.host)
        }
        Self.endSessions(memberships)
        Self.forgetAll()
        appliedFeeds.removeAll()
        appliedActivities.removeAll()
        appliedStories.removeAll()
        storiesOnByHost.removeAll()
        NetworkAnswers.shared.forgetAll()
        memberships = []
        forgetSeen()
        select(nil)
    }

    private static func forgetAll() {
        NetworkBookmarks().forget()
        ShareDestination.sync([], selected: nil)
        // Chat keys and recovery codes outlast the app in the Keychain, so each network's go by name first.
        for membership in (try? NetworkKeychain.memberships.load()) ?? [] { ChatStore.forget(membership.host) }
        try? NetworkKeychain.memberships.remove()
        NetworkCheckedKeys.shared.forgetAll()
        KeptNetwork.shared.forgetAll()
        ChatStore.forgetAll()
        forgetPictures()
        ThumbHash.clearCache()
        NetworkDrafts.forgetAll()
        for key in [selectedKey, seenPostsKey, seenActivityKey, seenLikesKey, seenJoinsKey, notificationsAskedKey, firstPostTipKey, watchedYoursKey] { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Every downloaded picture, and what notifications told iOS of who wrote what. Neither can be cleared
    /// for one network, so the networks still here download their pictures again.
    private static func forgetPictures() {
        CastImages.forgetKept()
        PushPictureCache.clear()
        INInteraction.deleteAll()
    }

    /// What was seen in one network, or in all of them, so joining again shows no dots, as joining does.
    private func forgetSeen(_ host: String? = nil) {
        for keyPath in [\NetworkModel.newestPost, \.newestActivity, \.seenPosts, \.seenActivity, \.seenLikes, \.seenJoins] {
            if let host { self[keyPath: keyPath][host] = nil } else { self[keyPath: keyPath] = [:] }
        }
        if let host {
            let prefix = "\(host)/"
            readConversationOrder.removeAll { $0.hasPrefix(prefix) }
            readConversations = readConversations.filter { !$0.key.hasPrefix(prefix) }
            unseenActivity[host] = nil
            badgeClearedUpTo[host] = nil
            pendingPosts.removeAll { $0.host == host }
            storyQueues[host] = nil
            pendingLobbies[host] = nil
            if selectedHost == host { lobby = NetworkLobbyRoom() }
            unsentPosts.removeAll { $0.host == host }
            for key in preuploads.keys where key.host == host { preuploads.removeValue(forKey: key)?.cancel() }
        } else {
            readConversationOrder.removeAll()
            readConversations.removeAll()
            unseenActivity = [:]
            badgeClearedUpTo = [:]
            pendingPosts.removeAll()
            storyQueues.removeAll()
            pendingLobbies.removeAll()
            lobby = NetworkLobbyRoom()
            unsentPosts.removeAll()
            for task in preuploads.values { task.cancel() }
            preuploads.removeAll()
        }
        UserDefaults.standard.set(seenPosts, forKey: Self.seenPostsKey)
        UserDefaults.standard.set(seenActivity, forKey: Self.seenActivityKey)
        UserDefaults.standard.set(seenLikes, forKey: Self.seenLikesKey)
        UserDefaults.standard.set(seenJoins, forKey: Self.seenJoinsKey)
    }

    /// Takes a network off this device, for one that refused or is gone. Its session ends, but the
    /// network still lists this device.
    func forget(_ host: String) {
        Self.endSessions(memberships.filter { $0.host == host })
        remove(host)
    }

    private func remove(_ host: String) {
        if sharesSessions {
            bookmarks.forget(host)
            Self.forgetPictures()
        }
        // Leaving or forgetting ended the session there, which took its handle off the network too.
        if let push { Task { await pushWork { _ in await push.stop(host, tellNetwork: false) } } }
        networkGone?(host)
        appliedFeeds[host] = nil
        appliedActivities[host] = nil
        appliedStories[host] = nil
        storiesOnByHost[host] = nil
        NetworkAnswers.shared.forget(host: host)
        memberships.removeAll { $0.host == host }
        if sharesSessions { try? NetworkKeychain.memberships.save(memberships) }
        forgetSeen(host)
        KeptNetwork.shared.forget(host)
        ChatStore.forget(host)
        NetworkDrafts.forget(host)
        if selectedHost == host { select((opened.first ?? memberships.first)?.host) }
    }

    /// Ends these memberships' sessions on their networks, without waiting and whatever the answer,
    /// since they're being forgotten anyway. The tokens stop working even if a copy of one survives, so
    /// this goes to a network this build doesn't open too, as the last thing it hears.
    private static func endSessions(_ ending: [NetworkMembership]) {
        for membership in ending where membership.token != nil {
            var client = NetworkClient(membership: membership)
            client.approvals = .open
            Task { [client] in try? await client.endSession() }
        }
    }

    // MARK: Notifications

    /// Keeps each network told where this device hears from it. Only iPhone starts one so far.
    @ObservationIgnored private(set) var push: PushRegistrar?
    /// The device token iOS gave this launch.
    @ObservationIgnored private var pushToken: Data?
    /// iOS lets Fatline's notifications show. Until it does, no network is told anything.
    @ObservationIgnored private(set) var pushAllowed = false
    /// Push work runs one call at a time, so two never save over each other's targets.
    @ObservationIgnored private var pushQueue: Task<Void, Never>?
    /// A network left or forgotten on this device, for the badge.
    @ObservationIgnored var networkGone: ((String) -> Void)?
    /// The thread on screen, whose notifications don't show while it's open.
    @ObservationIgnored var threadOnScreen: (host: String, hash: String)?

    /// Nothing starts when this build has no push relay (`FATLINE_PUSH_RELAY`).
    func startPush(store: PushRegistrar.Store) {
        guard let relay = PushRelay.standard else { return }
        push = PushRegistrar(relay: relay, store: store) { [weak self] host, call in
            guard let self else { return }
            try await self.withClient(host) { client in
                switch call {
                case .set(let target): try await client.setPush(target)
                case .remove: try await client.removePush()
                }
            }
        }
        quietTurnedDown()
    }

    /// What iOS said this launch: the device token, and whether notifications may show. Either
    /// changing tells the networks.
    func pushReady(token: Data?, allowed: Bool) async {
        let changed = (token != nil && token != pushToken) || allowed != pushAllowed
        if let token { pushToken = token }
        pushAllowed = allowed
        if changed { await syncPush() }
    }

    /// Every network told where this device hears from it, as each launch does.
    func syncPush() async {
        await pushWork { model in
            guard let push = model.push, let token = model.pushToken, model.pushAllowed else { return }
            await push.sync(token: token, networks: model.opened)
        }
    }

    /// One network told again where this device hears from it, if it does.
    private func tellPush(_ host: String) async {
        await pushWork { model in
            guard let push = model.push, model.pushAllowed, push.targets.contains(where: { $0.host == host }),
                  let membership = model.memberships.first(where: { $0.host == host && $0.status == .approved }) else { return }
            try? await push.apply(membership, token: model.pushToken)
        }
    }

    func pushChoices(for host: String) -> PushChoices {
        memberships.first { $0.host == host }?.pushChoices ?? PushChoices()
    }

    /// New choices for one network, kept with it and told to the network. A network that can't be
    /// told keeps the choices it had.
    func setPushChoices(_ choices: PushChoices, for host: String) async throws {
        guard let saved = memberships.first(where: { $0.host == host }) else { return }
        var membership = saved
        membership.pushChoices = choices
        guard try update(membership) else { return }
        guard let push, pushAllowed, membership.status == .approved else { return }
        let failure: (any Error)?? = await pushWork { model in
            do {
                try await push.apply(membership, token: model.pushToken)
                return nil
            } catch {
                return error
            }
        }
        if let failure = failure ?? nil {
            if var current = memberships.first(where: { $0.host == host }) {
                current.pushChoices = saved.pushChoices
                _ = try? update(current)
            }
            throw failure
        }
    }

    /// After iOS's ask, for a request that's waiting: the join again with a handle, so the network
    /// can say "You're in." when it lets you in.
    func pushForWaiting(_ host: String) async {
        guard let push, let token = pushToken, pushAllowed,
              let membership = memberships.first(where: { $0.host == host && $0.status == .pending }),
              let signer = signer(for: membership),
              !push.targets.contains(where: { $0.host == host }),
              let target = try? await push.prepare(host: host, name: membership.title, token: token) else { return }
        if (try? await NetworkClient.addPush(target, to: membership, signer: signer)) == true {
            await pushWork { _ in try? push.keep(target) }
        } else {
            await push.discard(target)
        }
    }

    /// For Debug's test notification: whether iOS gave this launch a device token.
    var hasPushToken: Bool { pushToken != nil }

    /// For Debug's test notification: makes sure `host` has where this device hears from it, as each
    /// launch does, with a new handle if the relay forgot the old one. Answers the level it hears at.
    func ensurePush(_ host: String) async throws -> PushChoices.Level {
        guard PushRelay.standard != nil else { throw PushTestProblem.noRelay }
        guard let push else { throw PushTestProblem.noKeys }
        guard let membership = memberships.first(where: { $0.host == host }), membership.status == .approved else { throw PushTestProblem.notIn }
        let choices = membership.pushChoices ?? PushChoices()
        guard choices.hearsAnything(admin: membership.isAdmin) else { throw PushTestProblem.off }
        guard let token = pushToken else { throw PushRegistrar.Problem.noToken }
        let failure: (any Error)?? = await pushWork { _ in
            do {
                try await push.apply(membership, token: token, refresh: true)
                return nil
            } catch {
                return error
            }
        }
        if let failure = failure ?? nil { throw failure }
        return choices.level
    }

    /// Runs `work` after any push work before it.
    @discardableResult
    private func pushWork<Value: Sendable>(_ work: @escaping @MainActor (NetworkModel) async -> Value) async -> Value? {
        let previous = pushQueue
        let task = Task<Value?, Never> { [weak self] in
            await previous?.value
            guard let self else { return nil }
            return await work(self)
        }
        pushQueue = Task { _ = await task.value }
        return await task.value
    }

    // MARK: Opening from a notification

    /// A tapped notification's screen, in its network.
    struct NotificationOpening: Equatable, Hashable, Sendable {
        let host: String
        let target: PushTap.Target
    }

    /// Only the initial load joins this read. Pull-to-refresh and later visits always ask again.
    private struct NotificationRead {
        let member: NetworkMembership
        let opening: NotificationOpening
        // An interrupted navigation must not supply an old answer on a later visit.
        let started = ContinuousClock.now
        @MainActor var recent: Bool { started.duration(to: .now) < .seconds(NetworkModel.pollInterval) }
        let task: Task<(post: NetworkPost, replies: [NetworkPost]), Error>
    }
    @ObservationIgnored private var notificationRead: NotificationRead?

    private func cancelNotificationRead() {
        notificationRead?.task.cancel()
        notificationRead = nil
    }

    /// The screen a tapped notification asked for, until its network's screen opens it.
    private(set) var notificationOpening: NotificationOpening?

    /// Shows the notification's network and asks its screen to open the right place. False when this
    /// device isn't in that network any more.
    @discardableResult
    func open(_ tap: PushTap) -> Bool {
        guard let membership = memberships.first(where: { $0.host == tap.host }) else { return false }
        select(tap.host)
        guard !turnedDown.contains(tap.host) else { return true }
        let opening = NotificationOpening(host: tap.host, target: tap.target)
        if let read = notificationRead, read.opening == opening, read.recent, !read.task.isCancelled {
            notificationOpening = opening
            return true
        }
        cancelNotificationRead()
        // Overlap navigation with the same verified read the destination would start.
        // A kept thread already draws immediately and can refresh normally.
        if membership.status == .approved, case .thread(let hash, _) = tap.target,
           keptConversation(hash, post: nil) == nil {
            notificationRead = NotificationRead(member: membership, opening: opening, task: Task { [weak self] in
                guard let self, !Task.isCancelled, self.isSelected(membership) else { throw CancellationError() }
                return try await self.thread(hash)
            })
        }
        notificationOpening = opening
        // "You're in." arrived before this device asked again.
        if membership.status == .pending { Task { await checkAgain(tap.host) } }
        return true
    }

    func notificationOpening(in host: String) -> NotificationOpening? {
        notificationOpening?.host == host ? notificationOpening : nil
    }

    func notificationOpened(_ opening: NotificationOpening) {
        if notificationOpening == opening { notificationOpening = nil }
    }

    /// Sends the buffered speed timings and call stacks to the selected network (`POST /perf`), fire-and-forget,
    /// where the member shares diagnostics and the network keeps them. Otherwise they're thrown away, so
    /// nothing from before someone opts in is ever sent. A sharing member's call stacks wait for a network
    /// that keeps them. Skipped under XCTest.
    func flushPerf() {
        guard !Self.runningTests,
              let host = selectedHost,
              let membership = memberships.first(where: { $0.host == host && $0.status == .approved }) else { return }
        guard Diagnostics.go(to: membership) else { return PerfMetrics.shared.reset(keepingStacks: Diagnostics.shares) }
        let batch = PerfMetrics.shared.takeBatch()
        let stacks = PerfMetrics.shared.takeStacks()
        guard !batch.isEmpty || !stacks.isEmpty else { return }
        Task {
            // iOS may suspend us before a second request. Send rare diagnostics first.
            if !stacks.isEmpty {
                do { _ = try await signedIn(host) { try await $0.reportPerfStacks(stacks: stacks) } }
                catch { PerfMetrics.shared.detail(.stackSendFailed, stacks.count) }
            }
            if !batch.isEmpty { _ = try? await signedIn(host) { try await $0.reportPerf(samples: batch) } }
        }
    }

    /// Whether a notification is about the thread on screen, so it needn't show.
    func isShowing(_ tap: PushTap) -> Bool {
        guard let thread = tap.thread, let showing = threadOnScreen else { return false }
        return showing.host == tap.host && showing.hash == thread && selectedHost == tap.host
    }

    // MARK: Plumbing

    /// Adds a membership, or replaces one for the same host. Only joining adds.
    private func add(_ membership: NetworkMembership) throws {
        let next = try Self.adding(membership, to: memberships)
        // Saved before it's shown, so a Keychain that won't take it leaves nothing half done.
        try NetworkKeychain.memberships.save(next)
        if let old = memberships.first(where: { $0.host == membership.host }), old.fid != membership.fid {
            // A refused membership can be replaced directly, without a separate Leave.
            forgetSeen(old.host)
            NetworkDrafts.forget(old.host)
            KeptNetwork.shared.forget(old.host)
        }
        memberships = next
        if sharesSessions, membership.status == .approved {
            Task { await saved.remember(membership) }
        }
        // With no network showing, the first one added shows: there's no other screen to be on.
        if selectedHost == nil { select(membership.host) }
    }

    /// The memberships with `membership` added, or in place of one for its host that isn't in: waiting,
    /// refused, or signed out everywhere. One this device is in is never replaced by a different key:
    /// its network key, if the network lost it, is mended instead (`NetworkKeyRepair`).
    nonisolated static func adding(_ membership: NetworkMembership, to memberships: [NetworkMembership]) throws -> [NetworkMembership] {
        var list = memberships
        guard let index = list.firstIndex(where: { $0.host == membership.host }) else { return list + [membership] }
        let existing = list[index]
        if existing.status == .approved && existing.key != membership.key {
            throw NetworkError.server(status: 0, message: "You’re already in \(existing.title).")
        }
        list[index] = membership
        return list
    }

    /// Signs in, mending the network key once if the network no longer knows it: a new key, approved by
    /// this membership's device key, joined and signed in, one at a time however many reads failed.
    private func signInMending(_ membership: NetworkMembership) async throws -> NetworkMembership {
        try await NetworkKeyRepair.shared.signIn(membership, signer: signer(for: membership))
    }

    /// Saves what a sign-in came to: in place, or with a mended key in place of the old one, and then the
    /// network is told again where this device hears from it, since that goes with the network key.
    @discardableResult
    private func saveSignedIn(_ signedIn: NetworkMembership, replacing old: NetworkMembership) throws -> Bool {
        guard signedIn.key != old.key else { return try update(signedIn) }
        guard let index = memberships.firstIndex(where: { $0.host == old.host && $0.key == old.key }) else {
            // Another read mended it first.
            return memberships.contains { $0.host == signedIn.host && $0.key == signedIn.key }
        }
        var next = memberships
        next[index] = signedIn
        try NetworkKeychain.memberships.save(next)
        memberships = next
        let host = signedIn.host
        LaunchLog.record(.info, "Network key mended", scope: host)
        Task {
            await pushWork { model in
                guard let push = model.push, let token = model.pushToken, model.pushAllowed,
                      let joined = model.memberships.first(where: { $0.host == host && $0.status == .approved }) else { return }
                try? await push.apply(joined, token: token)
            }
        }
        return true
    }

    /// Merges the PQ seed and server-recorded flags from `moved` into the current membership for its host.
    private func applyPQMove(_ moved: NetworkMembership) {
        guard var current = memberships.first(where: { $0.host == moved.host && $0.key == moved.key }) else { return }
        if let seed = moved.pqSeed { current.pqSeed = seed }
        if moved.pqOn == true { current.pqOn = true }
        if let seed = moved.ownDevicePqSeed { current.ownDevicePqSeed = seed }
        if moved.devicePqOn == true { current.devicePqOn = true }
        _ = try? update(current)
    }

    /// Saves a change to a membership in place. Returns false, saving nothing, if it was forgotten while
    /// a request was under way, or forgotten and joined again with a new key, so it stays forgotten.
    @discardableResult
    private func update(_ membership: NetworkMembership) throws -> Bool {
        guard let index = memberships.firstIndex(where: { $0.host == membership.host && $0.key == membership.key }) else { return false }
        // Reads that shared one sign-in each save what it came to: the first writes the keychain, the rest find it there.
        guard membership != memberships[index] else { return true }
        if sharesSessions, membership.removed, !memberships[index].removed {
            Task { await saved.forget(membership.host) }
        } else if sharesSessions, membership.status == .approved, memberships[index].status != .approved {
            Task { await saved.remember(membership) }
        }
        memberships[index] = membership
        try NetworkKeychain.memberships.save(memberships)
        return true
    }

    /// Runs `work` signed in to a network, the selected one unless another is named, signing in
    /// again once if the session ended.
    func signedIn<Result: Sendable>(_ host: String? = nil, _ work: @Sendable (NetworkClient) async throws -> Result) async throws -> Result {
        guard var membership = memberships.first(where: { $0.host == (host ?? selectedHost) }) else { throw NetworkError.notSignedIn }
        try approvals.refuse(membership.host)
        if membership.token == nil || (membership.expires ?? 0) < Int64(Date.now.timeIntervalSince1970) + 60 {
            let old = membership
            membership = try await signInMending(old)
            guard try saveSignedIn(membership, replacing: old) else { throw NetworkError.notSignedIn }
        }
        guard membership.status == .approved else { throw membership.status == .refused ? NetworkError.refused : NetworkError.notSignedIn }
        do {
            return try await work(reporting(membership))
        } catch NetworkError.notSignedIn {
            let old = membership
            membership = try await signInMending(old)
            guard try saveSignedIn(membership, replacing: old) else { throw NetworkError.notSignedIn }
            guard membership.status == .approved else { throw NetworkError.refused }
            return try await work(reporting(membership))
        }
    }

    /// A client whose errors from the network go to its admin, on iPhone (NetworkErrorReports).
    private func reporting(_ membership: NetworkMembership) -> NetworkClient {
        var client = NetworkClient(membership: membership, transport: transport)
        client.approvals = approvals
        client.onError = { [weak self] failure in
            Task { @MainActor in
                guard let self, let member = self.current(membership) else { return }
                NetworkErrorReports.shared.report(failure, membership: member, transport: self.transport)
            }
        }
        return client
    }
}

/// Whether reads that couldn't reach a network add up to it being down. A failed read stays quiet and the
/// feed tries again soon. The banner shows once `reads` reads in a row have failed over `grace` seconds,
/// counted from when the first of them started, or from when the app last came forward if that's later.
///
/// One failed read never shows it, however long it took: the first after a launch, on a network still waking,
/// often drops, and one under way as iOS suspended the app comes back failed, its time counting the hours
/// away.
struct NetworkOutage {
    static let grace: TimeInterval = 8
    static let reads = 2
    static let retryAfter: Duration = .seconds(4)
    /// A failure this long after the last one starts a new outage, such as after the app was away.
    static let forgetAfter: TimeInterval = 120

    private var since: Date?
    private var last: Date?
    /// Failed reads in this outage.
    private(set) var count = 0

    /// Notes a read that started at `started` and failed at `now`, with the app in front since `inFrontSince`.
    /// True once the banner should show.
    mutating func failed(started: Date, now: Date = .now, inFrontSince: Date? = nil) -> Bool {
        let ongoing = last.map { now.timeIntervalSince($0) <= Self.forgetAfter } ?? false
        let from = inFrontSince.map { max(started, $0) } ?? started
        let since = ongoing ? self.since ?? from : from
        self.since = since
        count = ongoing ? count + 1 : 1
        last = now
        return count >= Self.reads && now.timeIntervalSince(since) >= Self.grace
    }

    /// How long reads have been failing, for the Launch Log.
    func lasted(now: Date = .now) -> TimeInterval { since.map { now.timeIntervalSince($0) } ?? 0 }
}

/// The live room's pongs heard, against the pings sent (`NetworkModel.holdLive`).
final class LobbyPongs: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func heard() { lock.withLock { count += 1 } }

    /// Whether every one of `pinged` pings has had its pong.
    func answered(_ pinged: Int) -> Bool { lock.withLock { count >= pinged } }
}

extension NetworkModel {
    /// History is visit-local. Recheck the identity and visibility after every suspended read.
    func memberPage(_ fid: UInt64, kind: MemberPosts.Kind, cursor: String?) async throws -> MemberPosts.Page {
        guard let account = selected, memberPostsOn, fid != 0, member(fid: fid)?.muted != true else {
            throw CancellationError()
        }
        let muted = members.filter(\.muted).map(\.fid)
        func checkVisit() throws {
            try Task.checkCancellation()
            guard memberPostsOn, selectedHost == account.host, ownFID == account.fid, selected?.key == account.key,
                  members.filter(\.muted).map(\.fid) == muted else { throw CancellationError() }
        }
        do {
            let page = try await signedIn(account.host) { client in
                try await client.memberPage(fid, kind: kind, cursor: cursor)
            }
            try checkVisit()
            return page
        } catch {
            try checkVisit()
            if case NetworkError.server(status: 404, message: _) = error {
                let info = try await signedIn(account.host) { try await $0.info() }
                try checkVisit()
                memberPostsOn = info.memberPosts == true
            }
            throw error
        }
    }
}
