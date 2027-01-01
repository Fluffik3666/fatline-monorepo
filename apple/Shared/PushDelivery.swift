import Foundation

// What happens to a push between Apple and the screen: the notification extension opens the sealed
// note and writes the words, the badge counts unread replies and mentions, and a tap opens the right screen.
// The extension compiles this file too. docs/NETWORK.md, Who hears what.

/// What the notification extension shows for a push from the relay, which carries the handle as `h`
/// and the sealed note as `s`. Anything that doesn't open shows the relay's own fallback words.
struct PushDelivery: Equatable, Sendable {
    let title: String
    var subtitle = ""
    let body: String
    /// Stacks a network's notifications together: its host.
    let thread: String?
    /// Where a tap goes, written into the notification by the extension.
    let tap: PushTap?
    /// Who did it, when one person did: iOS shows their face where the app's icon would be.
    var person: PushPerson?
    /// The post's first picture at the network, for the notification to carry.
    var picture: URL?

    /// Replies and mentions count on the badge; new posts and the network's own news don't.
    var countsOnBadge: Bool { PushBadge.counts(tap) }

    static let fallback = PushDelivery(title: "Fatline", body: "Something new in a network.", thread: nil, tap: nil)

    static func make(userInfo: [AnyHashable: Any], targets: [PushTarget]) -> PushDelivery {
        guard let (target, note) = opened(userInfo: userInfo, targets: targets), note.kind != .seen else { return .fallback }
        let words = note.words(network: target.name)
        let person = note.isFromOnePerson
            ? PushPerson(id: "\(target.host)/\(note.fid)", host: target.host, name: note.username, isFeedback: note.fid == PushNote.feedbackFID,
                         face: link(note.face, host: target.host), conversation: "\(target.host)/\(note.thread ?? "")")
            : nil
        return PushDelivery(title: words.title, subtitle: words.subtitle, body: words.body, thread: target.host,
                            tap: PushTap(host: target.host, kind: note.kind, post: note.post, thread: note.thread, count: note.count,
                                         time: PushBadge.counts(kind: note.kind) ? note.time : nil),
                            person: person, picture: person == nil ? nil : link(note.picture, host: target.host))
    }

    /// The note a push from the relay carries, `h` the handle and `s` the sealed note, opened with the
    /// key of the target that has the handle, and that target. Nil when it doesn't open.
    static func opened(userInfo: [AnyHashable: Any], targets: [PushTarget]) -> (PushTarget, PushNote)? {
        guard let handle = userInfo["h"] as? String, let sealed = userInfo["s"] as? String,
              let target = targets.first(where: { $0.handle.handle == handle && $0.gone != true }),
              let note = PushNote.open(sealed, key: target.symmetricKey) else { return nil }
        return (target, note)
    }

    /// A note's path at the network this device saved, over HTTPS. A Debug build's local network is HTTP,
    /// as `NetworkMessages.origin` has it, which the extension doesn't build with.
    private static func link(_ path: String?, host: String) -> URL? {
        guard let path else { return nil }
        let local = host == "localhost" || host.hasPrefix("localhost:") || host == "127.0.0.1" || host.hasPrefix("127.0.0.1:")
        return URL(string: "\(local ? "http" : "https")://\(host)\(path)")
    }
}

/// Who a notification is from, as iOS's communication notifications want them.
struct PushPerson: Equatable, Sendable {
    /// The network's host and the FID: one person in one network.
    let id: String
    /// The network they did it in, which the notification shows as the group.
    let host: String
    /// Their username, or `!` and their FID.
    let name: String
    /// Feedback, whose face is the app's speech bubble.
    let isFeedback: Bool
    /// Their picture at the network. Without one, or when it doesn't load, their initials stand in.
    let face: URL?
    /// The network's host and the post the note belongs to, which iOS groups a conversation by.
    let conversation: String

    /// As `CastAvatar` writes them: the name's first two letters.
    var initials: String { String(name.filter(\.isLetter).prefix(2)).uppercased() }
}

/// Where a tapped notification goes. The extension writes it under one key, from the target it opened
/// the note with, so the host is always a network this device joined, never one a note names.
struct PushTap: Equatable, Hashable, Sendable {
    static let key = "fatline"

    let host: String
    let kind: PushNote.Kind
    let post: String?
    let thread: String?
    let count: Int
    /// A reply's or mention's time, as Activity has it, so Activity read on another device up to it takes
    /// it out (`PushBadge.Read.activityUpTo`). Nil for anything else, and for notes that don't say.
    let time: Int64?

    enum Target: Equatable, Hashable, Sendable {
        /// A post and its replies, with one reply lit for a moment.
        case thread(String, lit: String?)
        /// The network's feed.
        case feed
        case activity
        /// The admin pages, in Safari.
        case manage
        /// The Lobby: the Chat tab.
        case lobby
        /// The Chat tab, where the newest chat is first.
        case chats
    }

    /// The plan's table: a reply opens the post with that reply lit, a mention the post it's in, a new
    /// post the post, an hour's new posts, "You're in.", a new device, and Debug's test the feed, requests and reports
    /// Manage Network, and a conversation in the Lobby the Lobby. A reply or mention without a post opens Activity.
    var target: Target {
        switch kind {
        case .reply, .mention:
            guard let thread else { return .activity }
            return .thread(thread, lit: post.flatMap { $0 == thread ? nil : $0 })
        case .post:
            guard count == 1, let thread else { return .feed }
            return .thread(thread, lit: nil)
        case .approved, .joined, .test, .device:
            return .feed
        case .request, .report:
            return .manage
        case .seen:
            return .activity
        case .lobby:
            return .lobby
        case .chat:
            return .chats
        }
    }

    var userInfo: [String: Any] {
        var info: [String: Any] = ["host": host, "kind": kind.rawValue, "count": count]
        if let post { info["post"] = post }
        if let thread { info["thread"] = thread }
        if let time { info["time"] = time }
        return [Self.key: info]
    }

    init(host: String, kind: PushNote.Kind, post: String?, thread: String?, count: Int, time: Int64? = nil) {
        self.host = host
        self.kind = kind
        self.post = post
        self.thread = thread
        self.count = count
        self.time = time
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let info = userInfo[Self.key] as? [String: Any], let host = info["host"] as? String, !host.isEmpty,
              let kind = (info["kind"] as? String).flatMap(PushNote.Kind.init) else { return nil }
        // `0x` and 40 lowercase hex digits, as every post's hash is.
        let hash = { (key: String) in
            (info[key] as? String).flatMap { text in
                text.count == 42 && text.hasPrefix("0x") && text.dropFirst(2).allSatisfy { $0.isHexDigit && ($0.isNumber || $0.isLowercase) } ? text : nil
            }
        }
        let time = (info["time"] as? NSNumber)?.int64Value
        self.init(host: host, kind: kind, post: hash("post"), thread: hash("thread"), count: max(1, info["count"] as? Int ?? 1),
                  time: time.flatMap { $0 >= 0 ? $0 : nil })
    }
}

/// A quiet push saying Activity was read on another device: which network, and up to what time. iOS
/// hands it to the app, which shows nothing and takes those replies and mentions out of Notification
/// Center (docs/NETWORK.md, Who hears what).
struct PushSeen: Equatable, Sendable {
    let host: String
    let time: Int64

    /// Nil for anything but a `seen` note that opens with one of this device's keys.
    static func make(userInfo: [AnyHashable: Any], targets: [PushTarget]) -> PushSeen? {
        guard let (target, note) = PushDelivery.opened(userInfo: userInfo, targets: targets), note.kind == .seen,
              let time = note.time else { return nil }
        return PushSeen(host: target.host, time: time)
    }
}

/// The badge: the replies and mentions still in Notification Center, in every network. Each leaves once
/// it's read, and the badge with it, so reading never leaves a count behind to climb from: Activity
/// takes its network's, a post on screen the notifications a tap would open it with, and a feed on
/// screen its new posts. One cleared from Notification Center comes off at the next notification, or
/// when the app comes forward. The extension counts what's there as each arrives; the app clears.
enum PushBadge {
    /// What was read.
    enum Read: Equatable, Sendable {
        /// The network's Activity was on screen: its replies and mentions.
        case activity(String)
        /// A post and its replies were on screen: every notification a tap would open them with.
        case thread(host: String, hash: String)
        /// The network's feed was on screen: its new posts.
        case posts(String)
        /// The network left this device: everything from it.
        case network(String)
        /// The network's Activity was read on another device up to `time`: its replies and mentions up to it.
        case activityUpTo(host: String, time: Int64)
        /// Each network's Activity was read up to its time, here or on another device.
        case seen([String: Int64])
    }

    /// A notification from before notes carried their time is judged by when it came, this long after
    /// its post at most.
    static let deliveryLeeway: Int64 = 30

    /// Replies and mentions count; new posts and the network's own news don't.
    static func counts(_ tap: PushTap?) -> Bool { tap.map { counts(kind: $0.kind) } ?? false }
    static func counts(kind: PushNote.Kind) -> Bool { kind == .reply || kind == .mention }

    /// The badge for these notifications in Notification Center.
    static func count(_ delivered: [PushTap?]) -> Int { delivered.filter(counts).count }

    /// Whether `read` read this notification, which came at `delivered`, so it can leave Notification Center.
    static func isRead(_ tap: PushTap?, by read: Read, delivered: Date? = nil) -> Bool {
        guard let tap else { return false }
        switch read {
        case .activityUpTo(let host, let time):
            guard tap.host == host, counts(tap) else { return false }
            if let at = tap.time { return at <= time }
            return delivered.map { Int64($0.timeIntervalSince1970) - deliveryLeeway <= time } ?? false
        case .seen(let byHost):
            guard let time = byHost[tap.host] else { return false }
            return isRead(tap, by: .activityUpTo(host: tap.host, time: time), delivered: delivered)
        case .activity(let host): return tap.host == host && counts(tap)
        case .thread(let host, let hash):
            guard tap.host == host, case .thread(let opens, _) = tap.target else { return false }
            return opens == hash
        case .posts(let host): return tap.host == host && tap.kind == .post
        case .network(let host): return tap.host == host
        }
    }
}

/// Pictures the notification extension downloaded for an alert (`PushMedia.file`), handed to the app through
/// the shared App Group caches folder so tapping the alert skips a second download. Cleared when consumed
/// (`take`), pruned to `maxFiles` on write, and emptied by `NetworkModel.forgetEverything()`.
enum PushPictureCache {
    private static let maxFiles = 20

    nonisolated static func store(from file: URL, for url: URL, group: String? = PushKeychain.appGroup) {
        guard let dir = folder(group: group), let dest = path(for: url, in: dir) else { return }
        let files = FileManager.default
        try? files.createDirectory(at: dir, withIntermediateDirectories: true)
        try? files.removeItem(at: dest)
        try? files.copyItem(at: file, to: dest)
        prune(in: dir)
    }

    /// Returns the bytes the extension kept for `url` and removes the file, so `CastImages` promotes it
    /// into its own `URLCache` once decoded without keeping two copies on disk.
    nonisolated static func take(for url: URL, group: String? = PushKeychain.appGroup) -> Data? {
        guard let dir = folder(group: group), let dest = path(for: url, in: dir),
              let data = try? Data(contentsOf: dest) else { return nil }
        try? FileManager.default.removeItem(at: dest)
        return data.isEmpty ? nil : data
    }

    nonisolated static func clear(group: String? = PushKeychain.appGroup) {
        guard let dir = folder(group: group) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    /// Strips a network link's expiring `e` and `s` signature query, matching `CastImages.canonicalURL`.
    nonisolated static func canonical(_ url: URL) -> URL {
        guard url.path().hasPrefix("/media/"), url.query != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = parts.queryItems, !items.isEmpty,
              Set(items.map(\.name)) == ["e", "s"] else { return url }
        parts.query = nil
        return parts.url ?? url
    }

    nonisolated private static func folder(group: String?) -> URL? {
        guard let group,
              let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        return base.appending(path: "Library/Caches/PushPictures", directoryHint: .isDirectory)
    }

    nonisolated private static func path(for url: URL, in dir: URL) -> URL? {
        // FNV-1a 64-bit hex of the canonical URL string (avoids importing CryptoKit into the extension).
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in canonical(url).absoluteString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return dir.appending(path: String(hash, radix: 16))
    }

    nonisolated private static func prune(in dir: URL) {
        let files = FileManager.default
        guard let urls = try? files.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]),
              urls.count > maxFiles else { return }
        let sorted = urls.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for old in sorted.dropFirst(maxFiles) { try? files.removeItem(at: old) }
    }
}
