import CryptoKit
import Foundation

/// One network this device has joined or asked to join.
struct NetworkMembership: Codable, Hashable, Identifiable, Sendable {
    enum Status: String, Codable, Sendable { case approved, pending, refused }

    let host: String
    let fid: UInt64
    let key: Data
    let issued: Int64
    let approval: String
    var status: Status
    var token: String?
    var expires: Int64?
    var name: String?
    var isAdmin = false
    /// A link to the network's picture, or nil for its first letter.
    var icon: String?
    /// A link to its picture for dark mode, drawn in place of `icon` on a dark screen, or nil to draw
    /// `icon` there too.
    var iconDark: String?
    /// True once the network has let this account in, so a refusal after that reads as being removed.
    var wasApproved: Bool?
    /// What this device hears from the network. Nil is the default: all posts, and for an admin, join
    /// requests and reports.
    var pushChoices: PushChoices?
    /// What the network lets a screenshot show, as it last said, so a launch hides what it should
    /// before the network answers. Nil until it says.
    var screenshots: ScreenshotRule?
    /// This device's key for this network alone: it approves this device's network keys here
    /// (docs/NETWORK.md, Accounts).
    var ownDeviceKey: Data?
    /// The username the network gave this account as it let this device in.
    var username: String?
    /// Whether the network keeps accounts of its own and takes passkeys (`GET /` says
    /// `"accounts": true`), as it last said. Nil until it says.
    var accounts: Bool?
    /// Whether members can make passkeys there (`GET /` says `"passkeys": true`, or `"accounts": true`, which
    /// implies it), as it last said. Nil until it says.
    var passkeys: Bool?
    /// Whether the network sends Lobby alerts (`GET /network` says `"lobbyAlerts": true`), as it last said.
    /// Nil until it says, and for a network without them.
    var lobbyAlerts: Bool? = nil
    /// Whether the network keeps the diagnostics members choose to send (`GET /network` says
    /// `"diagnostics": true`), as it last said. Nil until it says, and for a network that keeps none.
    var diagnostics: Bool? = nil
    /// Whether this member's Fatline passkey signs in there (`GET /network` says `"fatlineLinked": true` in
    /// `you`), as it last said. Nil until it says.
    var fatlineLinked: Bool? = nil
    /// Whether the network turned its own passkeys off for the Fatline one (`"oldPasskeysOff": true`), as it
    /// last said. Nil until it says.
    var oldPasskeysOff: Bool? = nil
    /// Whether the network asks this member to set up their Fatline passkey before going on
    /// (`"setUpRequired": true`), as it last said. Nil until it says.
    var setUpRequired: Bool? = nil
    /// The 32-byte ML-DSA-65 seed kept beside `key`.
    var pqSeed: Data? = nil
    /// Whether the network has recorded this network key's ML-DSA-65 hash.
    var pqOn: Bool? = nil
    /// The 32-byte ML-DSA-65 seed kept beside `ownDeviceKey`.
    var ownDevicePqSeed: Data? = nil
    /// Whether the network has recorded this device key's ML-DSA-65 hash.
    var devicePqOn: Bool? = nil

    var id: String { host }
    /// Stable across token refreshes and repairs of this device's network signing key.
    var signInKey: Data { ownDeviceKey ?? key }
    /// The picture to draw: the dark mode one on a dark screen, where the network has one.
    func icon(dark: Bool) -> String? { dark ? iconDark ?? icon : icon }
    /// Whether this membership holds a device key of its own on this network.
    var hasOwnDevice: Bool { ownDeviceKey != nil }
    /// Whether members can make passkeys on this network, as it last said.
    var takesPasskeys: Bool { accounts == true || passkeys == true }
    /// What a screenshot of the network may show on this device. A network that hasn't let you in shows
    /// nothing of its own, and its admins see everything, so they can screenshot a bug.
    var screenshotRule: ScreenshotRule {
        status == .approved && !isAdmin ? screenshots ?? .allowed : .allowed
    }
    /// Refused after being let in: the admin removed this account. Only a member has a name for the
    /// network, which covers memberships saved before `wasApproved`.
    var removed: Bool { status == .refused && (wasApproved == true || name != nil) }
    /// Where a network that hasn't let you in stands, for menus and lists.
    var standing: String? {
        switch status {
        case .approved: nil
        case .pending: "Waiting"
        case .refused: removed ? "Removed" : "Not approved"
        }
    }
    var title: String { name ?? host }
    /// The name with the host beside it, for menus and Settings, so a network can't pass for another.
    var label: String { name.map { "\($0) · \(host)" } ?? host }

    /// The name a network gives itself, if the app shows it: at most 120 characters, nothing hidden or
    /// reversed, and not "Fatline", an address, or another network's name or address, so one
    /// network can't pass for another. Otherwise the app shows the host.
    static func acceptedName(_ given: String?, host: String, others: [NetworkMembership]) -> String? {
        guard let name = given?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty, name.count <= 120,
              !name.unicodeScalars.contains(where: hides) else { return nil }
        // Something like "net.example.com" reads as an address.
        if !name.contains(" "), name.contains("."), name.lowercased() != host { return nil }
        let fold = { (text: String) in text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }
        let taken = ["Fatline"] + others.filter { $0.host != host }.flatMap { [$0.title, $0.host] }
        return taken.contains { fold($0) == fold(name) } ? nil : name
    }

    /// Characters that show as nothing or reorder text: controls, format characters, and Hangul
    /// fillers. The zero-width joiner and non-joiner, and emoji tags, stay.
    private static func hides(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x200C || scalar.value == 0x200D || (0xE0020...0xE007F).contains(scalar.value) { return false }
        switch scalar.properties.generalCategory {
        case .control, .format: return true
        default: return [0x115F, 0x1160, 0x3164, 0xFFA0].contains(scalar.value)
        }
    }

    var signingKey: Curve25519.Signing.PrivateKey {
        get throws { try Curve25519.Signing.PrivateKey(rawRepresentation: key) }
    }
}

enum NetworkKeychain {
    static let memberships = KeychainValue<[NetworkMembership]>(account: "network-memberships-v1")
}

/// What a network server answers. See docs/NETWORK.md.
struct NetworkPost: Codable, Hashable, Identifiable, Sendable {
    struct Mention: Codable, Hashable, Sendable {
        let fid: UInt64
        let username: String
    }

    struct Quoted: Codable, Hashable, Sendable {
        let hash: String
        let fid: UInt64
        let text: String
        /// When it was sent. A network from before quotes showed it leaves it out.
        var time: Int64?
        /// Whom its text mentions, for checking it against `message`.
        var mentions: [Mention]?
        /// Its pictures, and nothing else. A network from before quotes showed them sends none.
        var embeds: [Embed]?
        /// The signed message, base64, which the app checks (NetworkSignatures).
        var message: String?
    }

    struct Embed: Codable, Hashable, Sendable {
        struct Preview: Codable, Hashable, Sendable {
            var title: String?
            /// May hold line breaks, as a post on X's text does.
            var description: String?
            var image: String?
            /// The picture's size in pixels. Nil from networks that don't send it.
            var width: Int?
            var height: Int?
        }

        let type: String
        var url: String?
        var hash: String?
        /// A quote's post, or for a link to a post on this network, that post. Nil when it's gone.
        var post: Quoted?
        // An image: its size, signed links to its display size and the file itself, and optional ThumbHash placeholder.
        var width: Int?
        var height: Int?
        var src: String?
        var full: String?
        struct Loop: Codable, Hashable, Sendable {
            var url: String?
            let bytes: Int
        }
        var thumbhash: String? = nil
        var loop: Loop? = nil
        /// A link: what the network read from the page, once it has.
        var preview: Preview?
    }

    let hash: String
    let fid: UInt64
    let time: Int64
    let text: String
    let mentions: [Mention]
    let parent: String?
    /// Who wrote the post a reply answers. A network from before replies showed in the feed sends none.
    var parentFid: UInt64?
    /// The post a reply's conversation started from. A network from before replies to replies sends
    /// none, and then it's the parent.
    var root: String? = nil
    var embeds: [Embed]
    let replies: Int
    let likes: Int
    let liked: Bool
    let deleted: Bool
    /// The signed message, base64, which the app checks (NetworkSignatures). None on a placeholder.
    var message: String? = nil
    /// A story (NetworkStories): from `GET /stories`, or a like on one in Activity. Never in the feed.
    var story: Bool? = nil
    /// A story's: whether you've watched it, and on your own, how many others have.
    var seen: Bool? = nil
    var views: Int? = nil
    /// The story a post replies to, which its signed message quotes (docs/NETWORK.md, Stories). The
    /// story isn't among `embeds`.
    var storyReply: StoryReply? = nil
    /// When a reply to a story, and each reply under it, goes with the story (Unix seconds). The network
    /// deletes it within the hour after. Nil on everything else, and from networks that don't send it.
    var ends: Int64? = nil
    /// A poll's options and votes (NetworkPolls), from a network that takes polls. Its `text` is still the
    /// whole post, question and numbered lines. None on a quoted post, in Activity, or on a placeholder.
    var poll: Poll? = nil
    /// Set here, never by the network: the post didn't check out, so it shows as "Post hidden" in its
    /// place, with nothing the network sent in it but where it sits (`NetworkCheck.hiding`).
    var hidden = false

    private enum CodingKeys: String, CodingKey {
        case hash, fid, time, text, mentions, parent, parentFid, root, embeds, replies, likes, liked, deleted, message, story, seen, views,
             storyReply, ends, poll
    }

    /// Whose story, and which: what its line in the feed opens while the story is live.
    struct StoryReply: Codable, Hashable, Sendable {
        let fid: UInt64
        let hash: String
    }

    var id: String { hash }
    /// The post at the top of this one's conversation, which opens with it.
    var conversation: String { root ?? parent ?? hash }
}

struct NetworkMember: Codable, Hashable, Identifiable, Sendable {
    let fid: UInt64
    let username: String
    var displayName: String
    var bio: String
    let role: String
    let joined: Int64
    /// Set here too, the moment a mute goes through, since the list is only read every few minutes.
    var muted: Bool
    /// A signed link to their picture's thumb size.
    var avatar: String?
    /// When they last posted, replied, liked or spoke in the Lobby, in seconds; nil if never, or from a
    /// network that doesn't send it.
    var active: Int64?
    /// In `GET /network`'s `you`, on networks that take Fatline passkeys: whether theirs is set up here.
    var fatlineLinked: Bool? = nil

    var id: UInt64 { fid }
    /// How a member shows: their username, bare. One without a username is "!" and their ID.
    var handle: String { username }
}

struct NetworkInfo: Codable, Sendable {
    let name: String
    /// A link to the network's picture, which changes with it, or nil.
    var icon: String?
    /// A link to its picture for dark mode, or nil if it has none or the network doesn't send one.
    var iconDark: String?
    /// How long the network keeps posts: "30 days" or "forever". For its welcome.
    var retention: String?
    /// How many pictures a post can have, besides 2 links or quoted posts. Nil from an older network, which
    /// takes 2 attachments in all.
    var maxPictures: Int?
    /// How many characters a post can have. Nil from an older network, which takes 280.
    var maxCharacters: Int?
    /// Whether the admin turned on feedback: a post that says @feedback is copied for them, and liked
    /// by FID 0, named feedback, as the receipt. Nil from servers without it.
    var feedback: Bool?
    /// Whether the network takes stories (NetworkStories). Left out by every other network.
    var stories: Bool?
    /// Whether the network has the Lobby (NetworkLobby). Left out by every other network.
    var lobby: Bool?
    /// Whether its Lobby has the live room, `GET /lobby/live`. Left out by networks without it.
    var lobbyLive: Bool?
    /// Whether it sends Lobby alerts, the `lobby` choice in `PUT /me/push`. Left out by networks without
    /// them.
    var lobbyAlerts: Bool? = nil
    /// Whether it takes end-to-end encrypted chats (NetworkChats). Left out by networks from before them.
    var chats: Bool? = nil
    /// Whether it keeps the diagnostics members choose to send (`Diagnostics`). Left out by networks that keep none.
    var diagnostics: Bool? = nil
    /// Whether the network's own passkeys are off, for the Fatline one. Left out by networks where they work.
    var oldPasskeysOff: Bool? = nil
    /// Whether this member has to set up their Fatline passkey before going on. Left out once they have, and by
    /// networks that don't ask.
    var setUpRequired: Bool? = nil
    /// Whether the network takes polls (NetworkPolls). Left out by networks that don't.
    var polls: Bool?
    /// Older networks show the fitted member card without requesting history.
    var memberPosts: Bool? = nil
    /// What a screenshot of the network may show: "allowed", "names" or "posts" (`ScreenshotRule`). Nil from
    /// servers that don't send it, which allow everything.
    var screenshots: String?
    let you: NetworkMember
}

struct NetworkActivity: Codable, Sendable {
    /// Someone who liked your post, as the network names them.
    struct Liker: Codable, Hashable, Sendable {
        let fid: UInt64
        let username: String
    }

    struct Item: Codable, Hashable, Identifiable, Sendable {
        let kind: String
        var post: NetworkPost
        /// For a reply, the post it answers. For a like on your reply, the post your reply answers. For a
        /// quote, your post it quotes.
        var parent: NetworkPost?
        /// For a like: up to 3 of the newest likers, newest first, how many liked the post, and when
        /// the newest like was.
        var likers: [Liker]?
        var count: Int?
        var time: Int64?

        var isLike: Bool { kind == "like" }
        /// A reply to one of your stories, whose `parent` is the story while it's live.
        var isStoryReply: Bool { kind == "storyReply" }
        /// When it happened: the newest like for a like, or the post's own time.
        var when: Int64 { isLike ? time ?? post.time : post.time }
        /// A post can be in the list once as a reply or mention and once for its likes. A like's row
        /// changes with each new like, so it's a new row then: kept, it showed the likers from before.
        var id: String { isLike ? "like \(post.hash) \(when) \(count ?? 0)" : "\(kind) \(post.hash)" }
    }

    let items: [Item]
    /// For an app that asks: the browsers signed in to your account lately, newest first. Nil from servers
    /// that don't send them.
    var browsers: [NetworkBrowserNote]?
    /// For an app that asks: who joined in the stretch the page covers, newest first. Nil from servers that
    /// don't send them.
    var joins: [NetworkJoin]?

    /// On the first page: the newest of Activity this member has had on screen on any device, by its time
    /// (`PUT /me/seen`'s `activity`). Nil from servers that don't send it.
    var seen: Int64?

    private enum CodingKeys: String, CodingKey { case items, browsers, joins, seen }

    init(items: [Item], browsers: [NetworkBrowserNote]? = nil, joins: [NetworkJoin]? = nil, seen: Int64? = nil) {
        self.items = items
        self.browsers = browsers
        self.joins = joins
        self.seen = seen
    }

    /// A list of browsers, or who joined, that can't be read is left out, rather than the whole of
    /// Activity.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([Item].self, forKey: .items)
        browsers = try? container.decodeIfPresent([NetworkBrowserNote].self, forKey: .browsers)
        joins = try? container.decodeIfPresent([NetworkJoin].self, forKey: .joins)
        seen = try? container.decodeIfPresent(Int64.self, forKey: .seen)
    }
}

/// A browser one of your devices signed in to your account on a network (`GET /activity?browsers=1`;
/// docs/NETWORK.md, Browsers), for its line in Activity on every device: "Chrome on Mac signed in".
/// One that was signed out since stays in the list, with when.
struct NetworkBrowserNote: Codable, Hashable, Identifiable, Sendable {
    /// The browser's network key, `0x` and 64 hex digits: what `DELETE /me/keys/{key}` signs out.
    let key: String
    /// The name it was approved with, which is the browser's own word for itself, or the word of
    /// whoever sent its link.
    var label: String?
    /// When a device approved it, in Unix seconds. Its line sits here among Activity's rows.
    let added: Int64
    /// When it was signed out for good, or nil while it can still sign in.
    var ended: Int64?

    var id: String { key }
    var isSignedIn: Bool { ended == nil }

    /// The name to show: the label when it's one the web app makes, by the rule the approving screen
    /// applies to a link's name (`BrowserLink.cleanName`), or "A browser". Never nothing, so a browser
    /// can't hide its line by what it calls itself, and never words of its own choosing.
    var name: String { label.flatMap(BrowserLink.cleanName) ?? BrowserLink.unnamed }

    /// A key is a key. One that isn't couldn't be signed out, and would go into an address as it came.
    var fitsLimits: Bool { BrowserLink.key(key) != nil }
}

extension NetworkBrowserNote {
    /// A label or an end that can't be read is left out, rather than the browser's line: it shows as
    /// "A browser", still signed in.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        key = try container.decode(String.self, forKey: .key)
        added = try container.decode(Int64.self, forKey: .added)
        label = try? container.decodeIfPresent(String.self, forKey: .label)
        ended = try? container.decodeIfPresent(Int64.self, forKey: .ended)
    }
}

extension NetworkActivity.Item {
    /// A like's own fields that can't be read are left out, so that like is dropped (`fitsLimits`)
    /// rather than the whole of Activity.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        post = try container.decode(NetworkPost.self, forKey: .post)
        parent = try container.decodeIfPresent(NetworkPost.self, forKey: .parent)
        likers = try? container.decodeIfPresent([NetworkActivity.Liker].self, forKey: .likers)
        count = try? container.decodeIfPresent(Int.self, forKey: .count)
        time = try? container.decodeIfPresent(Int64.self, forKey: .time)
    }

    /// Within what an honest network sends. A like names 1 to 3 likers, newest first, out of a count
    /// no smaller than that and no larger than a network's members.
    var fitsLimits: Bool {
        guard NetworkLimits.fits(kind, 16), post.fitsLimits, parent?.fitsLimits != false else { return false }
        guard isLike else { return true }
        guard let likers, let count, time != nil, (1...NetworkLimits.likers).contains(likers.count),
              (likers.count...NetworkLimits.members).contains(count) else { return false }
        return likers.allSatisfy { NetworkLimits.fits($0.username, NetworkLimits.usernameBytes) }
    }
}

/// The most an honest network sends, from docs/NETWORK.md, checked as each answer arrives. A post
/// or member past them is dropped and lists are cut short, so a server can't have the app lay out
/// megabytes of text or start thousands of downloads.
enum NetworkLimits {
    /// A post's text, 4,096 bytes.
    static let textBytes = 4096
    static let mentions = 10
    static let linkBytes = 256
    /// Signed picture links and the network's icon, which run longer than links in posts.
    static let addressBytes = 2048
    /// Previews are 300 characters at most, which is at most this many bytes.
    static let previewBytes = 1200
    static let hashBytes = 128
    static let usernameBytes = 64
    static let displayNameBytes = 512
    static let bioBytes = 2048
    /// A page of the feed or of activity.
    static let page = 100
    static let replies = 1000
    static let members = 10_000
    /// The newest likers a like in Activity names.
    static let likers = 3
    /// The browsers a network tells of in Activity.
    static let browsers = 10
    /// Any one count a network sends, such as a post's replies, so adding a few up can't overflow.
    static let count = 1_000_000
    /// Any time a network sends, in Unix seconds, up to the end of the year 9999.
    static let times: ClosedRange<Int64> = 0...253_402_300_799

    static func fits(_ text: String?, _ bytes: Int) -> Bool { (text?.utf8.count ?? 0) <= bytes }

    /// Counts a network sent, added up. Each is held to `count` first, since one from a feed kept on disk
    /// before this was checked, or a poll's, can be any number, and an overflow would end the app.
    static func total(_ counts: some Sequence<Int>) -> Int { counts.reduce(0) { $0 + min(max(0, $1), count) } }
}

extension NetworkPost {
    var fitsLimits: Bool {
        // Pictures and links are counted apart, as the network counts them.
        let pictures = embeds.filter { $0.type == "image" }.count
        return NetworkLimits.fits(text, NetworkLimits.textBytes) && NetworkLimits.fits(hash, NetworkLimits.hashBytes)
            && NetworkLimits.fits(parent, NetworkLimits.hashBytes) && NetworkLimits.fits(storyReply?.hash, NetworkLimits.hashBytes)
            && NetworkLimits.times.contains(time) && [replies, likes].allSatisfy { (0...NetworkLimits.count).contains($0) }
            && mentions.count <= NetworkLimits.mentions
            && mentions.allSatisfy { NetworkLimits.fits($0.username, NetworkLimits.usernameBytes) }
            && pictures <= NetworkMessages.maxPictures && embeds.count - pictures <= NetworkMessages.maxLinks
            && embeds.allSatisfy(\.fitsLimits)
    }

    /// The posts that fit, from the first `limit`.
    static func kept(_ posts: [NetworkPost], limit: Int) -> [NetworkPost] {
        posts.prefix(limit).filter(\.fitsLimits)
    }
}

extension NetworkPost.Embed {
    var fitsLimits: Bool {
        NetworkLimits.fits(type, 16) && NetworkLimits.fits(url, NetworkLimits.linkBytes) && NetworkLimits.fits(hash, NetworkLimits.hashBytes)
            && NetworkLimits.fits(post?.text, NetworkLimits.textBytes) && NetworkLimits.fits(post?.hash, NetworkLimits.hashBytes)
            && (post?.embeds ?? []).count <= NetworkMessages.maxPictures
            && (post?.embeds ?? []).allSatisfy { $0.post == nil && $0.fitsLimits }
            && NetworkLimits.fits(src, NetworkLimits.addressBytes) && NetworkLimits.fits(full, NetworkLimits.addressBytes)
            && NetworkLimits.fits(loop?.url, NetworkLimits.addressBytes)
            && (loop.map { (1...10_485_760).contains($0.bytes) } ?? true)
            && NetworkLimits.fits(preview?.title, NetworkLimits.previewBytes)
            && NetworkLimits.fits(preview?.description, NetworkLimits.previewBytes)
            && NetworkLimits.fits(preview?.image, NetworkLimits.addressBytes)
    }
}

extension NetworkMember {
    var fitsLimits: Bool {
        NetworkLimits.fits(username, NetworkLimits.usernameBytes) && NetworkLimits.fits(displayName, NetworkLimits.displayNameBytes)
            && NetworkLimits.fits(bio, NetworkLimits.bioBytes) && NetworkLimits.fits(role, 16)
            && NetworkLimits.fits(avatar, NetworkLimits.addressBytes)
    }
}

/// An error the app is about to show from a network, as it goes to the admin: the words, and when it came
/// from a request, which one and the status the network answered.
struct NetworkFailure: Equatable, Sendable {
    let message: String
    var request: String? = nil
    var status: Int? = nil
}

enum NetworkError: LocalizedError, Equatable {
    case server(status: Int, message: String)
    /// Past one of the network's limits for the day (UTC), in the network's words. Asking again can't
    /// help until midnight UTC.
    case dailyLimit(message: String)
    case unreachable
    case refused
    case notSignedIn

    var errorDescription: String? {
        switch self {
        case .server(_, let message), .dailyLimit(let message): message
        case .unreachable: "Couldn’t reach the network."
        case .refused: "You’re not a member of this network."
        case .notSignedIn: "Sign in to this network again."
        }
    }

    /// What the network answered, for the errors that are its own words: the status and the message.
    var answered: (status: Int, message: String)? {
        switch self {
        case .server(let status, let message): (status, message)
        case .dailyLimit(let message): (429, message)
        case .unreachable, .refused, .notSignedIn: nil
        }
    }

    /// Midnight UTC after `now`, when a network's daily limits start over.
    static func dailyLimitEnds(after now: Date = .now) -> Date {
        Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 86_400).rounded(.down) * 86_400 + 86_400)
    }
}

/// An invite as the admin's list has it.
struct NetworkAdminInvite: Decodable, Hashable, Sendable, Identifiable {
    let code: String
    let usesLeft: Int?
    let expires: Int64?
    let revoked: Int64?
    /// Who it's for, as the admin wrote it.
    let note: String?

    var id: String { code }

    /// Whether it can still let someone in.
    func isOpen(at now: Int64) -> Bool {
        revoked == nil && (expires.map { $0 > now } ?? true) && (usesLeft.map { $0 > 0 } ?? true)
    }

    /// Its link, made here from the network's address rather than taken from the network's answer.
    func link(host: String) -> URL {
        NetworkMessages.origin(host).appending(path: "i/\(code)")
    }
}

/// Talks to one network's server as this device.
/// Network reads kept in memory with their ETags, by address, for `If-None-Match`. An unchanged feed
/// then costs the network one database row and sends nothing back. A network's answers name the
/// viewer and change at least each hour, as its picture links do.
final class NetworkAnswers: @unchecked Sendable {
    struct Kept: @unchecked Sendable {
        let etag: String
        let data: Data
        let decoded: Any?

        init(etag: String, data: Data, decoded: Any? = nil) {
            self.etag = etag
            self.data = data
            self.decoded = decoded
        }
    }

    /// What clears it: a page asked again replaces its own entry, an answer that isn't a 200 or 304 drops
    /// it, the least recently used go past `limit`, and a network that comes off this device takes its
    /// entries with it (`forget(host:)`, from `NetworkModel.remove`), as forgetting everything takes all.
    static let shared = NetworkAnswers()
    /// Each network's feed and activity, plus the threads opened lately.
    static let limit = 64

    private let lock = NSLock()
    private var kept: [String: Kept] = [:]
    /// A read that started before sign-out must not repopulate the cache after it was cleared.
    final class Lifetime: Sendable {
        let host: String
        init(_ host: String) { self.host = host }
    }
    private var lifetimes: [String: Lifetime] = [:]

    func lifetime(for host: String) -> Lifetime {
        lock.withLock {
            if let current = lifetimes[host] { return current }
            let current = Lifetime(host)
            lifetimes[host] = current
            return current
        }
    }

    func isCurrent(_ lifetime: Lifetime) -> Bool {
        lock.withLock { lifetimes[lifetime.host] === lifetime }
    }

    // Retain the last foreground feed within the same 64-entry budget. Thread pages can
    // otherwise evict its validator, turning the next unchanged wake into a full download.
    // A new foreground feed releases the old one back to ordinary LRU eviction.
    private var foregroundAddress: String?

    /// Least recently used first.
    private var order: [String] = []

    func answer(_ address: String, foreground: Bool = false) -> Kept? {
        lock.withLock {
            if foreground { foregroundAddress = address }
            guard let found = kept[address] else { return nil }
            order.removeAll { $0 == address }
            order.append(address)
            return found
        }
    }

    func keep(_ address: String, etag: String, data: Data, decoded: Any? = nil, lifetime: Lifetime? = nil) {
        lock.withLock {
            if let lifetime, lifetimes[lifetime.host] !== lifetime { return }
            kept[address] = Kept(etag: etag, data: data, decoded: decoded)
            order.removeAll { $0 == address }
            order.append(address)
            while order.count > Self.limit {
                let oldest = order.first == foregroundAddress ? 1 : 0
                kept[order.remove(at: oldest)] = nil
            }
        }
    }

    func forget(_ address: String) {
        lock.withLock {
            kept[address] = nil
            order.removeAll { $0 == address }
        }
    }

    /// Every answer kept from `host`, for whichever account asked.
    func forget(host: String) {
        lock.withLock {
            lifetimes[host] = nil
            if let foregroundAddress, Self.host(of: foregroundAddress).map(String.init) == host { self.foregroundAddress = nil }
            let gone = Set(kept.keys.filter { Self.host(of: $0).map(String.init) == host })
            for address in gone { kept[address] = nil }
            order.removeAll { gone.contains($0) }
        }
    }

    func forgetAll() {
        lock.withLock {
            lifetimes.removeAll()
            foregroundAddress = nil
            kept = [:]
            order = []
        }
    }

    /// The host in an address `NetworkClient` keeps answers under: "fid@host/path?query".
    private static func host(of address: String) -> Substring? {
        guard let at = address.firstIndex(of: "@") else { return nil }
        return address[address.index(after: at)...].prefix { $0 != "/" }
    }
}

struct NetworkClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    let membership: NetworkMembership
    /// Hears each error this client is about to throw for an answer from the network, so the app can tell
    /// the network's admin (NetworkErrorReports). Not for not reaching it, a session that ended, being
    /// removed, or an old build. Nil, as in tests, tells no one.
    var onError: (@Sendable (NetworkFailure) -> Void)? = nil
    /// How requests go out: the shared HTTP session, or a stand-in in tests.
    var transport: Transport = { try await HTTP.loadResponse($0) }
    /// Set only on the copy fetching the visible page, never on the other networks' polls.
    var foregroundFeed = false
    /// How long a read that dropped waits before going again.
    var retryDelay: Duration = .seconds(2)
    /// Reads kept with their ETag, so asking again sends `If-None-Match` and an unchanged page comes
    /// back as a `304` with nothing in it.
    var answers: NetworkAnswers = .shared
    /// The last word on whether this build may talk to the network. Whoever adds one asks sooner.
    var approvals: ApprovedNetworks = .shared

    private var base: URL { NetworkMessages.origin(membership.host).appending(path: "api/v1") }

    // MARK: Joining and signing in

    /// Asks to join, with the key the network took for this device (`NetworkDeviceSigner`), which then goes
    /// with the membership, since it's this network's alone.
    /// `push` is where this device hears from the network, so a waiting request hears it's in. A
    /// network that won't use that relay turns the join down having changed nothing, so it goes again
    /// without `push`.
    /// Returns the membership, and whether the network took `push`.
    static func joinTellingPush(host: String, signer: NetworkDeviceSigner, push: PushTarget?,
                                transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> (membership: NetworkMembership, pushTaken: Bool) {
        let key = Curve25519.Signing.PrivateKey()
        let pqKey = try PQKey.make()
        let issued = Int64(Date.now.timeIntervalSince1970)
        let text = NetworkMessages.networkKeyText(host: host, fid: signer.fid, networkKey: key.publicKey.rawRepresentation, issued: issued)
        let approval = try signer.signingKey.signature(for: Data(text.utf8)).hex
        var membership = NetworkMembership(host: host, fid: signer.fid, key: key.rawRepresentation, issued: issued,
                                           approval: approval, status: .pending)
        membership.ownDeviceKey = signer.key
        membership.pqSeed = pqKey.seed
        membership.ownDevicePqSeed = signer.pqSeed
        if signer.pqOn { membership.devicePqOn = true }
        let body = try joinBody(host: host, signer: signer, networkKey: key.publicKey.rawRepresentation,
                                networkPqHash: pqKey.hash, issued: issued, approval: approval)
        let client = NetworkClient(membership: membership, transport: transport)
        let (status, pq, taken) = try await client.sendJoin(body, push: push)
        membership.status = status
        if pq { membership.pqOn = true }
        return (membership, taken)
    }

    /// For a request that's waiting: the join again, with the same network key and `push`, so the
    /// network can say "You're in." once it lets you in (docs/NETWORK.md, "A join's push"). The key's
    /// approval is signed afresh, since the network takes one made in the last few minutes. True when the
    /// network took `push`.
    static func addPush(_ push: PushTarget, to membership: NetworkMembership, signer: NetworkDeviceSigner,
                        transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> Bool {
        let key = try membership.signingKey.publicKey.rawRepresentation
        let issued = Int64(Date.now.timeIntervalSince1970)
        let text = NetworkMessages.networkKeyText(host: membership.host, fid: signer.fid, networkKey: key, issued: issued)
        let approval = try signer.signingKey.signature(for: Data(text.utf8)).hex
        let body = try joinBody(host: membership.host, signer: signer, networkKey: key, networkPqHash: nil, issued: issued, approval: approval)
        return try await NetworkClient(membership: membership, transport: transport).sendJoin(body, push: push).pushTaken
    }

    /// Approves a key a browser holds (docs/NETWORK.md, Browsers): the join this device sends for
    /// itself, with the browser's key as the network key, which this device's key signs for, and the
    /// browser's name as `label`. Nothing about this device changes, and no `push` goes, since the
    /// browser isn't where this device hears from the network. Returns where the account stands there.
    /// What the network turns down is thrown in its own words, a `401` too: for a join it means a
    /// clock that's off or a device signed out, not a session that ended.
    static func approveBrowser(_ link: BrowserLink, signer: NetworkDeviceSigner, now: Date = .now,
                               transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkMembership.Status {
        let issued = Int64(now.timeIntervalSince1970)
        let text = NetworkMessages.networkKeyText(host: link.host, fid: signer.fid, networkKey: link.key, issued: issued)
        let approval = try signer.signingKey.signature(for: Data(text.utf8)).hex
        var body = try joinBody(host: link.host, signer: signer, networkKey: link.key, networkPqHash: link.pq, issued: issued, approval: approval)
        body["label"] = link.shownName
        if let invite = link.invite { body["invite"] = invite }
        let nobody = NetworkMembership(host: link.host, fid: signer.fid, key: Data(), issued: 0, approval: "", status: .pending)
        let (data, response) = try await NetworkClient(membership: nobody, transport: transport).send("POST", "join", json: body, token: nil)
        struct Answer: Decodable { let status: NetworkMembership.Status?; let message: String? }
        let answer = try? JSONDecoder().decode(Answer.self, from: data)
        guard (200..<300).contains(response.statusCode) else {
            throw NetworkError.server(status: response.statusCode, message: answer?.message ?? "The network answered \(response.statusCode).")
        }
        guard let status = answer?.status else { throw unreadable }
        return status
    }

    /// A join's body (docs/NETWORK.md, Accounts).
    /// Sends `devicePqKey` and `networkApproval.pqSignature` whenever the device has an ML-DSA-65 seed,
    /// and `networkApproval.pq` only when the server has this device's PQ hash and a network PQ hash is given.
    private static func joinBody(host: String, signer: NetworkDeviceSigner, networkKey: Data, networkPqHash: Data?,
                                 issued: Int64, approval: String) throws -> [String: Any] {
        var networkApproval: [String: Any] = ["issued": issued, "signature": approval]
        var body: [String: Any] = [
            "fid": signer.fid,
            "deviceKey": try signer.signingKey.publicKey.rawRepresentation.hex,
            "networkKey": networkKey.hex,
        ]
        if let seed = signer.pqSeed {
            let devicePq = try PQKey(seed: seed)
            let sentNetworkPq = signer.pqOn ? networkPqHash : nil
            let pqText = NetworkMessages.networkKeyText(host: host, fid: signer.fid, networkKey: networkKey,
                                                        issued: issued, pq: sentNetworkPq)
            networkApproval["pqSignature"] = try devicePq.sign(pqText).hex
            if let sentNetworkPq { networkApproval["pq"] = sentNetworkPq.hex }
            body["devicePqKey"] = devicePq.publicKey.hex
        }
        body["networkApproval"] = networkApproval
        return body
    }

    /// What the network turns down is thrown as a `NetworkRefusal`, with its code and words, so a caller
    /// can tell the network's own answers (a device signed out, an unknown network key, refused) from
    /// anything else that answers with a status, such as a page in front of the network.
    func sendJoin(_ body: [String: Any], push: PushTarget?) async throws -> (status: NetworkMembership.Status, pq: Bool, pushTaken: Bool) {
        if let push {
            do {
                let answer = try await postJoin(body.merging(["push": push.joinFields]) { $1 })
                return (answer.status, answer.pq, true)
            } catch let refusal as NetworkRefusal where refusal.status == 400 {}
        }
        let answer = try await postJoin(body)
        return (answer.status, answer.pq, false)
    }

    private func postJoin(_ body: [String: Any]) async throws -> (status: NetworkMembership.Status, pq: Bool) {
        struct Answer: Decodable { let status: NetworkMembership.Status; let pq: Bool? }
        let (data, response) = try await send("POST", "join", json: body, token: nil)
        guard (200..<300).contains(response.statusCode) else { throw NetworkRefusal(status: response.statusCode, data: data) }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw Self.unreadable }
        return (answer.status, answer.pq == true)
    }

    /// Signs in once approved. Returns the membership with its new token, or its new status.
    func signIn() async throws -> NetworkMembership {
        var updated = membership
        let issued = Int64(Date.now.timeIntervalSince1970)
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).hex
        let text = NetworkMessages.sessionText(host: membership.host, fid: membership.fid, issued: issued, nonce: nonce)
        let signature = try membership.signingKey.signature(for: Data(text.utf8)).hex
        var body: [String: Any] = [
            "fid": membership.fid, "networkKey": try membership.signingKey.publicKey.rawRepresentation.hex,
            "issued": issued, "nonce": nonce, "signature": signature,
        ]
        if let pqSeed = membership.pqSeed {
            let pqKey = try PQKey(seed: pqSeed)
            body["pqKey"] = pqKey.publicKey.hex
            body["pqSignature"] = try pqKey.sign(text).hex
        }
        let (data, response) = try await send("POST", "session", json: body, token: nil)
        let status = response.statusCode
        switch status {
        case 200:
            struct Session: Decodable { let token: String; let expires: Int64; let pq: Bool? }
            let session = try JSONDecoder().decode(Session.self, from: data)
            updated.status = .approved
            updated.wasApproved = true
            updated.token = session.token
            updated.expires = session.expires
            if session.pq == true { updated.pqOn = true }
        case 202: updated.status = .pending
        default:
            let refusal = NetworkRefusal(status: status, data: data)
            // Only the network's own refusal ends a membership: a page in front of it can answer 403 too.
            if refusal.isRefused {
                updated.status = .refused
            } else {
                // A 401 keeps the network's code and words: a clock that's off, an unknown network key
                // (`NetworkKeyRepair`), or a device signed out are different things to do.
                throw refusal
            }
        }
        return updated
    }

    // MARK: Reading

    /// The network's name is held to 64 characters by `NetworkMembership.acceptedName`.
    func info() async throws -> NetworkInfo {
        var info: NetworkInfo = try await call("GET", "network")
        guard info.you.fitsLimits else { throw Self.unreadable }
        if !NetworkLimits.fits(info.icon, NetworkLimits.addressBytes) { info.icon = nil }
        if info.icon == nil || !NetworkLimits.fits(info.iconDark, NetworkLimits.addressBytes) { info.iconDark = nil }
        return info
    }

    struct Tagged<Value: Sendable>: Sendable {
        let value: Value
        let etag: String?
        let unchanged: Bool
        /// How long the network took to answer, from its `Server-Timing`; nil from one that doesn't say.
        var serverMs: Int? = nil
        /// Protocol and connection-reuse facts from `URLSessionTaskMetrics`, when the request ran through `HTTP`.
        var requestMetrics: HTTP.RequestMetrics? = nil
    }

    /// The milliseconds in a `Server-Timing` header's `app` entry (`app;dur=42`), or nil.
    nonisolated static func serverMilliseconds(_ header: String?) -> Int? {
        guard let header else { return nil }
        for entry in header.split(separator: ",") {
            let parts = entry.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.first == "app" else { continue }
            for part in parts.dropFirst() where part.hasPrefix("dur=") {
                if let ms = Double(part.dropFirst(4)), ms.isFinite, ms >= 0 { return Int(ms.rounded()) }
            }
        }
        return nil
    }

    typealias ActivityPageValue = (items: [NetworkActivity.Item], browsers: [NetworkBrowserNote], joins: [NetworkJoin],
                                   seen: Int64?)

    /// Posts and replies, newest first. A network from before replies showed in the feed ignores the
    /// question and sends posts alone.
    func feed() async throws -> [NetworkPost] {
        try await feedTagged().value
    }

    func feedTagged() async throws -> Tagged<[NetworkPost]> {
        struct Page: Decodable { let posts: [NetworkPost] }
        return try await readTagged("feed", query: [URLQueryItem(name: "replies", value: "1")]) { (page: Page) in
            NetworkPost.kept(page.posts, limit: NetworkLimits.page)
        }
    }

    /// The feed one conversation an item, as iPhone shows it (docs/NETWORK.md, Conversations in the feed).
    /// `stacks=2` asks for a post's run and the replies behind; an older network ignores it, answering with
    /// `threads=1`'s stacks. One that doesn't know threads ignores both and answers as `feed()` does, each
    /// post and reply its own item. Who joined is in Activity (`activityPage(joins:)`), not here.
    func threads() async throws -> NetworkFeedPage {
        try await threadsTagged().value
    }

    func threadsTagged() async throws -> Tagged<NetworkFeedPage> {
        try await readTagged("feed", query: [
            URLQueryItem(name: "threads", value: "1"),
            URLQueryItem(name: "stacks", value: "2"),
            URLQueryItem(name: "replies", value: "1")
        ]) { (page: NetworkFeedPage) in page }
    }

    /// A post and its replies, oldest first. Replies come a page at a time, newest page first (200 to
    /// a page since round seven), so this follows `next` back for the older ones, up to the limit.
    func thread(_ hash: String) async throws -> (post: NetworkPost, replies: [NetworkPost]) {
        struct Wire: Decodable { let post: NetworkPost; let replies: [NetworkPost]; let next: String? }
        struct Page: Sendable {
            let post: NetworkPost
            let replies: [NetworkPost]
            let next: String?
            let allFit: Bool

            init(_ wire: Wire) {
                post = wire.post
                next = wire.next
                replies = wire.replies.count > NetworkLimits.replies ? Array(wire.replies.suffix(NetworkLimits.replies)) : wire.replies
                allFit = replies.allSatisfy(\.fitsLimits)
            }
        }
        func page(_ query: [URLQueryItem]) async throws -> Page {
            let result = try await readTagged("posts/\(hash)", query: query) { (wire: Wire) in Page(wire) }
            return result.value
        }
        let first = try await page([])
        guard first.post.fitsLimits else { throw Self.unreadable }
        // A 304 on a complete, valid page can return the same array without copying any posts.
        let limit = NetworkLimits.replies
        if first.next == nil || first.replies.count == limit {
            return (first.post, first.allFit ? first.replies : first.replies.filter(\.fitsLimits))
        }
        var pages = [first]
        var count = first.replies.count
        var seen: Set<String> = []
        while count < limit, let cursor = pages.last?.next, seen.insert(cursor).inserted {
            let older = try await page([URLQueryItem(name: "cursor", value: cursor)])
            guard !older.replies.isEmpty else { break }
            pages.append(older)
            count += older.replies.count
        }
        // Enforce the raw limit before dropping invalid posts, including on a partial oldest page.
        var replies: [NetworkPost] = []
        replies.reserveCapacity(min(count, limit))
        for page in pages.reversed() {
            count -= page.replies.count
            let included = page.replies.suffix(limit - count)
            if page.allFit { replies.append(contentsOf: included) }
            else { replies.append(contentsOf: included.lazy.filter(\.fitsLimits)) }
        }
        return (first.post, replies)
    }

    /// Replies to you and mentions of you, newest first. With `likes`, likes on your posts and replies
    /// too, one item a post, placed by its newest like. Only iPhone shows likes so far, so only it asks.
    /// With `likes` and `quotes`, likes on your posts and posts quoting yours too. A network from before
    /// quotes leaves those out. With `likes` and `stories`, likes on your live stories too, whose post
    /// says `"story": true`; without it, none come.
    func activity(likes: Bool = false, quotes: Bool = false, stories: Bool = false) async throws -> [NetworkActivity.Item] {
        try await activityPage(likes: likes, quotes: quotes, stories: stories).items
    }

    /// Activity as `activity` reads it, and with `browsers`, the browsers signed in to this account in the
    /// last 30 days, signed-out ones too, newest first. With `joins`, who joined, newest first. A network
    /// that doesn't know one of them leaves it out.
    func activityPage(likes: Bool = false, quotes: Bool = false, stories: Bool = false,
                      browsers: Bool = false, joins: Bool = false) async throws -> ActivityPageValue {
        try await activityPageTagged(likes: likes, quotes: quotes, stories: stories,
                                     browsers: browsers, joins: joins).value
    }

    func activityPageTagged(likes: Bool = false, quotes: Bool = false, stories: Bool = false,
                            browsers: Bool = false, joins: Bool = false) async throws -> Tagged<ActivityPageValue> {
        // Replies to your stories come with `stories`, whatever `likes` says.
        let asked: [(name: String, on: Bool)] = [("likes", likes), ("quotes", quotes), ("stories", likes && stories),
                                                 ("storyreplies", stories),
                                                 ("browsers", browsers), ("joins", joins)]
        let query = asked.filter(\.on).map { URLQueryItem(name: $0.name, value: "1") }
        return try await readTagged("activity", query: query) { (page: NetworkActivity) in
            let items = page.items.prefix(NetworkLimits.page).filter {
                $0.fitsLimits && (likes || !$0.isLike) && (quotes || $0.kind != "quote") && (stories && $0.isLike || !$0.post.isStory)
                    && (stories || !$0.isStoryReply)
            }
            return (
                items,
                browsers ? (page.browsers ?? []).prefix(NetworkLimits.browsers).filter(\.fitsLimits) : [],
                joins ? NetworkJoin.kept(page.joins ?? []) : [],
                page.seen.flatMap { $0 >= 0 ? $0 : nil }
            )
        }
    }

    // MARK: Stories

    /// Live stories by person, you first (`GET /stories`). Kept with its ETag, so a poll that finds
    /// nothing new costs the network one row. Only where the network says `"stories": true`.
    func stories() async throws -> [NetworkStoryPerson] {
        try await storiesTagged().value
    }

    func storiesTagged() async throws -> Tagged<[NetworkStoryPerson]> {
        struct Page: Decodable { let people: [NetworkStoryPerson] }
        return try await readTagged("stories") { (page: Page) in NetworkStories.kept(page.people) }
    }

    // MARK: Lobby

    /// `GET /lobby`: the last 24 hours' lines after `after`, and who's here. `here` counts you among them,
    /// for the open room; Home's bar asks without it. Only where the network says `"lobby": true`.
    func lobby(after: Int64, here: Bool) async throws -> NetworkLobbyPage {
        var query = [URLQueryItem(name: "after", value: String(after))]
        if here { query.append(URLQueryItem(name: "here", value: "1")) }
        return try await call("GET", "lobby", query: query)
    }

    /// `POST /lobby`: one line, gone in 24 hours, answering line `reply` if given.
    func sayInLobby(_ text: String, reply: Int64? = nil) async throws -> NetworkLobbyLine {
        var body: [String: Any] = ["text": text]
        if let reply { body["reply"] = reply }
        return try await call("POST", "lobby", json: body)
    }

    /// `POST /lobby/typing`: you're typing a line, for the next six seconds or until it comes.
    func typingInLobby() async throws {
        try await expectNoContent("POST", "lobby/typing")
    }

    /// `GET /lobby/live`: the Lobby's live room (default) or Home feed listener (`scope: "feed"`), a WebSocket
    /// that says "new" whenever the room or feed changes, and "pong" to a "ping". Only where the network says
    /// `"lobbyLive": true`. Not started: the caller resumes it, and cancels it when the screen or app closes.
    func lobbyLive(scope: String? = nil) throws -> URLSessionWebSocketTask {
        try approvals.refuse(membership.host)
        guard let token = membership.token else { throw NetworkError.notSignedIn }
        // Chats have a socket of their own, which works with the Lobby off.
        let chats = scope == "chats"
        var address = URLComponents(url: base.appending(path: chats ? "chats/live" : "lobby/live"), resolvingAgainstBaseURL: false)!
        if let scope, !chats { address.queryItems = [URLQueryItem(name: "scope", value: scope)] }
        address.scheme = address.scheme == "http" ? "ws" : "wss"
        var request = URLRequest(url: address.url!)
        Self.identify(&request)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        return URLSession.shared.webSocketTask(with: request)
    }

    // MARK: Chats

    /// `PUT /chats/key`: the key this device's messages are sealed for.
    func setChatKey(_ key: ChatKey, now: Int64) async throws {
        let signer = try membership.signingKey
        let text = ChatCrypto.keyText(host: membership.host, fid: membership.fid, key: signer.publicKey.rawRepresentation.hex, chat: key.publicKey, issued: now)
        try await expectNoContent("PUT", "chats/key", json: ["chat": key.publicKey.base64URL, "issued": now,
                                                             "signature": try signer.signature(for: Data(text.utf8)).hex])
    }

    /// `GET /chats/keys`: these members' devices that can read chats, as the network lists them. Not checked here.
    func chatDevices(_ fids: [UInt64]) async throws -> [UInt64: [ChatDevice]] {
        struct Answer: Decodable {
            struct Member: Decodable { let fid: UInt64; let devices: [ChatDevice] }
            let members: [Member]
        }
        let answer: Answer = try await call("GET", "chats/keys", query: [URLQueryItem(name: "fids", value: fids.map(String.init).joined(separator: ","))])
        return Dictionary(answer.members.map { ($0.fid, $0.devices) }, uniquingKeysWith: { first, _ in first })
    }

    struct ChatPage: Decodable, Sendable {
        let messages: [SealedChatMessage]
        let more: Bool
    }

    /// `GET /chats/messages`: what was sealed for this device after `after`.
    func chatMessages(after: Int64) async throws -> ChatPage {
        try await call("GET", "chats/messages", query: [URLQueryItem(name: "after", value: String(after))])
    }

    /// `POST /chats/messages`, with what `ChatCrypto.seal` made. `quiet` notifies nobody, for a reaction or an unsend.
    /// `keep` is how long the network holds it for devices that haven't read it, or nil for its 30 days.
    func sendChat(_ sealed: [String: any Sendable], quiet: Bool, keep: Int64? = nil) async throws {
        struct Answer: Decodable { let seq: Int64 }
        var body: [String: Any] = sealed
        if let keep { body["keep"] = keep }
        if quiet { body["quiet"] = true }
        let _: Answer = try await call("POST", "chats/messages", json: body)
    }

    /// `POST /chats/{chat}/typing`. Kept nowhere, so one that fails is nobody's to fix.
    func typingInChat(_ chat: String) async throws {
        try await expectNoContent("POST", "chats/\(chat)/typing", quiet: [404, 405])
    }

    /// `POST /chats/files`: a sealed file, and the ID the network gave it.
    func putChatFile(_ sealed: Data, keep: Int64?) async throws -> String {
        struct Answer: Decodable { let id: String }
        let answer: Answer = try await call("POST", "chats/files", query: keep.map { [URLQueryItem(name: "keep", value: String($0))] } ?? [],
                                            bytes: sealed, contentType: "application/octet-stream")
        return answer.id
    }

    func chatFile(_ id: String) async throws -> Data { try await chatBytes("chats/files/\(id)") }
    func chatBackup() async throws -> Data { try await chatBytes("chats/backup") }

    private func chatBytes(_ path: String) async throws -> Data {
        guard let token = membership.token else { throw NetworkError.notSignedIn }
        let (data, response) = try await send("GET", path, token: token)
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        return data
    }

    func putChatBackup(_ sealed: Data) async throws {
        guard let token = membership.token else { throw NetworkError.notSignedIn }
        let (data, response) = try await send("PUT", "chats/backup", bytes: sealed, token: token)
        guard response.statusCode == 204 else { throw Self.error(status: response.statusCode, data: data) }
    }

    func deleteChatBackup() async throws { try await expectNoContent("DELETE", "chats/backup") }

    /// You watched a story, for its author's Seen by. Your own records nothing.
    func markSeen(_ hash: String) async throws {
        // A story can end while it's on screen, and its 404 "That story has ended." is no one's fault.
        try await expectNoContent("POST", "stories/\(hash)/seen", quiet: [404])
    }

    /// Who liked a post, newest first: a page of Liked by, or with `limit` just the newest few.
    func likers(of hash: String, cursor: String? = nil, limit: Int? = nil) async throws -> NetworkLikers {
        var query: [URLQueryItem] = []
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        let page: NetworkLikers = try await call("GET", "posts/\(hash)/likes", query: query)
        return page.kept
    }

    /// A page of who voted in a poll, newest first, with the option each chose (`GET /posts/{hash}/votes`).
    func voters(of hash: String, cursor: String? = nil) async throws -> NetworkVoters {
        let query = cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
        let page: NetworkVoters = try await call("GET", "posts/\(hash)/votes", query: query)
        return page.kept
    }

    /// Who watched one of your stories, newest first, and whether each liked it.
    func views(of hash: String) async throws -> NetworkStoryViews {
        let views: NetworkStoryViews = try await call("GET", "stories/\(hash)/views")
        return views.kept
    }

    /// How a network key that signed a post was approved (`GET /keys/{key}`), so the app can check the
    /// post back to its author's custody address.
    func keyApproval(_ key: String) async throws -> NetworkKeyApproval {
        try await call("GET", "keys/\(key)")
    }

    func members() async throws -> [NetworkMember] {
        struct Members: Decodable, Sendable { let members: [NetworkMember] }
        let members: Members = try await call("GET", "members")
        return members.members.prefix(NetworkLimits.members).filter(\.fitsLimits)
    }

    // MARK: Changing

    /// With `readsLinks`, this app reads the post's links itself and sends what it found
    /// (`sendPreviews`), so the network reads none of them.
    func submit(_ message: SnapchainMessage, readsLinks: Bool = false) async throws {
        struct Answer: Decodable { let hash: String }
        let _: Answer = try await call("POST", "messages", bytes: message.bytes,
                                       headers: readsLinks ? [Self.previewsHeader: "app"] : [:])
    }

    static let previewsHeader = "fatline-previews"

    /// What this app read from one of a post's links, with the picture uploaded first.
    struct LinkPreviewUpload: Equatable, Sendable {
        let url: String
        var title: String?
        var description: String?
        /// An uploaded picture's ID.
        var image: String?

        var isEmpty: Bool { title == nil && description == nil && image == nil }
    }

    /// The previews of a post's own links, which only its author can send.
    func sendPreviews(_ hash: String, _ previews: [LinkPreviewUpload]) async throws {
        let list: [[String: String]] = previews.map { preview in
            var item = ["url": preview.url]
            if let title = preview.title { item["title"] = title }
            if let description = preview.description { item["description"] = description }
            if let image = preview.image { item["image"] = image }
            return item
        }
        try await expectNoContent("PUT", "posts/\(hash)/previews", json: ["previews": list])
    }

    func adminLink() async throws -> URL {
        struct Answer: Decodable { let url: String }
        let answer: Answer = try await call("POST", "admin-link")
        let origin = NetworkMessages.origin(membership.host)
        let defaultPort = origin.scheme == "https" ? 443 : 80
        guard let url = URL(string: answer.url), url.scheme?.lowercased() == origin.scheme,
              url.host()?.lowercased() == origin.host()?.lowercased(),
              (url.port ?? defaultPort) == (origin.port ?? defaultPort),
              url.user() == nil, url.password() == nil else {
            throw NetworkError.server(status: 0, message: "The network sent a link somewhere else.")
        }
        return url
    }

    func leave() async throws {
        try await expectNoContent("POST", "leave")
    }

    /// `POST /errors`: one line the app showed, for the network's admin. Its own failure tells no one.
    func reportError(_ failure: NetworkFailure) async throws {
        var body: [String: Any] = ["message": failure.message]
        if let request = failure.request { body["request"] = request }
        if let status = failure.status { body["status"] = status }
        try await expectNoContent("POST", "errors", json: body)
    }

    /// `POST /perf`: anonymous client speed telemetry (docs/NETWORK.md, Diagnostics).
    func reportPerf(device: String = PerfMetrics.deviceModel, samples: [PerfMetrics.Sample]) async throws {
        guard !samples.isEmpty else { return }
        try await expectNoContent("POST", "perf", json: PerfMetrics.jsonBody(device: device, samples: samples))
    }

    /// `POST /perf/stacks`: the call stacks behind hangs and slow launches (`PerfStack`). A network that
    /// doesn't take them answers 404, and they're dropped.
    func reportPerfStacks(device: String = PerfMetrics.deviceModel, stacks: [PerfStack]) async throws {
        guard !stacks.isEmpty else { return }
        try await expectNoContent("POST", "perf/stacks", json: PerfStack.jsonBody(device: device, stacks: stacks))
    }

    /// Ends the session this token belongs to, and no other. The device keeps its keys.
    func endSession() async throws {
        try await expectNoContent("DELETE", "session")
    }

    /// `DELETE /me/keys/{key}`: ends one of this account's own keys here for good, which signs out the
    /// browser that holds it. A key the network says isn't a live one of yours (`no-own-key`) was ended
    /// already, as from another device, which is what was asked.
    func endKey(_ key: String) async throws {
        if membership.token == nil { throw NetworkError.notSignedIn }
        guard BrowserLink.key(key) != nil else { throw Self.unreadable }
        let path = "me/keys/\(key.lowercased())"
        let (data, response) = try await send("DELETE", path, token: membership.token)
        struct Code: Decodable { let code: String? }
        if response.statusCode == 404, (try? JSONDecoder().decode(Code.self, from: data))?.code == "no-own-key" { return }
        guard (200..<300).contains(response.statusCode) else {
            throw told(Self.error(status: response.statusCode, data: data), "DELETE", path)
        }
    }

    func mute(_ fid: UInt64, _ muted: Bool) async throws {
        try await expectNoContent(muted ? "PUT" : "DELETE", "mutes/\(fid)")
    }

    func report(_ hash: String, note: String) async throws {
        try await expectNoContent("POST", "reports", json: ["post": hash, "note": note])
    }

    // MARK: Notifications

    /// `PUT /me/push`: where and what this device hears, for the network key this session signed in with.
    func setPush(_ target: PushTarget) async throws {
        try await expectNoContent("PUT", "me/push", json: target.pushFields)
    }

    /// `DELETE /me/push`: this device hears nothing more from this network.
    func removePush() async throws {
        try await expectNoContent("DELETE", "me/push")
    }

    /// `POST /me/push/test`: a test notification to this device, sent at once, and what the relay said.
    /// A network whose server is older than test notifications answers 404 without the `no-push` code.
    func testPush() async throws -> PushTestAnswer {
        if membership.token == nil { throw NetworkError.notSignedIn }
        let (data, response) = try await send("POST", "me/push/test", token: membership.token)
        struct Code: Decodable { let code: String? }
        if response.statusCode == 404, (try? JSONDecoder().decode(Code.self, from: data))?.code != "no-push" {
            throw NetworkError.server(status: 404, message: "This network can’t send test notifications yet.")
        }
        guard response.statusCode == 200 else { throw Self.error(status: response.statusCode, data: data) }
        guard let answer = try? JSONDecoder().decode(PushTestAnswer.self, from: data) else { throw Self.unreadable }
        return answer
    }

    /// `PUT /me/seen`: the newest post this member has had on screen, by its time, so twice-a-day
    /// summaries leave out what was read, on whichever device.
    func setSeen(_ time: Int64) async throws {
        try await expectNoContent("PUT", "me/seen", json: ["time": time])
    }

    /// `PUT /me/seen` with `activity`: the newest of Activity this member has had on screen, by its time, so
    /// it counts read on their other devices, and leaves their Notification Center. A network that doesn't
    /// know `activity` answers 400.
    func setActivitySeen(_ time: Int64) async throws {
        try await expectNoContent("PUT", "me/seen", json: ["activity": time])
    }

    func updateProfile(displayName: String, bio: String) async throws -> NetworkMember {
        try Self.fitting(await call("PATCH", "me", json: ["displayName": displayName, "bio": bio]))
    }

    /// An uploaded picture's ID.
    func setAvatar(_ avatar: String) async throws -> NetworkMember {
        try Self.fitting(await call("PATCH", "me", json: ["avatar": avatar]))
    }

    private static func fitting(_ member: NetworkMember) throws -> NetworkMember {
        guard member.fitsLimits else { throw unreadable }
        return member
    }

    typealias Uploaded = NetworkMessages.Uploaded

    func upload(_ data: Data, type: String) async throws -> Uploaded {
        let thumbhash = ThumbHash.encode(data: data)
        let headers = thumbhash.map { ["x-fatline-thumbhash": $0] } ?? [:]
        let uploaded: Uploaded = try await call("POST", "media", bytes: data, contentType: type, headers: headers)
        guard uploaded.isOwnLink(on: membership.host) else {
            throw NetworkError.server(status: 0, message: "The network sent a picture link that isn’t its own.")
        }
        return uploaded
    }

    func invites() async throws -> [NetworkAdminInvite] {
        struct Invites: Decodable, Sendable { let invites: [NetworkAdminInvite] }
        let answer: Invites = try await call("GET", "admin/invites")
        return answer.invites
    }

    /// One use, by anyone, until `expires`.
    func createInvite(expires: Int64) async throws -> NetworkAdminInvite {
        try await call("POST", "admin/invites", json: ["uses": 1, "expires": expires])
    }

    func revokeInvite(_ code: String) async throws {
        guard InviteLink.isCode(code) else { return }
        try await expectNoContent("DELETE", "admin/invites/\(code)")
    }

    // MARK: Requests

    /// `quiet`: statuses that are an expected answer here, not a fault, so they throw without reaching `onError`.
    func expectNoContent(_ method: String, _ path: String, json: [String: Any]? = nil, quiet: Set<Int> = []) async throws {
        if membership.token == nil { throw NetworkError.notSignedIn }
        let (data, response) = try await send(method, path, json: json, token: membership.token)
        guard (200..<300).contains(response.statusCode) else {
            let error = Self.error(status: response.statusCode, data: data)
            throw quiet.contains(response.statusCode) ? error : told(error, method, path)
        }
    }

    /// `error`, once `onError` has heard it, when it's one the network's admin should: the network said
    /// something went wrong, or sent what the app couldn't read. A session that ended is signed in again,
    /// a removed member and an old build can't report, and an error about reporting would go round.
    func told(_ error: NetworkError, _ method: String, _ path: String) -> NetworkError {
        guard let onError, path != "errors", let (status, message) = error.answered, status != 426 else { return error }
        onError(NetworkFailure(message: message, request: "\(method) /\(path)", status: status == 0 ? nil : status))
        return error
    }

    func call<Answer: Decodable>(_ method: String, _ path: String, query: [URLQueryItem] = [], json: [String: Any]? = nil,
                                         bytes: Data? = nil, contentType: String? = nil, headers: [String: String] = [:],
                                         signedIn: Bool = true) async throws -> Answer {
        try await performCall(method, path, query: query, json: json, bytes: bytes, contentType: contentType,
                              headers: headers, signedIn: signedIn) { (answer: Answer) in answer }.answer
    }

    /// Keep the validated page alongside the ETag. Every option affecting validation must be
    /// in the query, since a 304 reuses the value for that account, path and query verbatim.
    private func readTagged<Wire: Decodable, Value: Sendable>(_ path: String, query: [URLQueryItem] = [],
                                                             validate: (Wire) -> Value) async throws -> Tagged<Value> {
        let result = try await performCall("GET", path, query: query, json: nil, bytes: nil, contentType: nil,
                                           headers: [:], signedIn: true, validate: validate)
        return Tagged(value: result.answer, etag: result.etag, unchanged: result.unchanged, serverMs: result.serverMs,
                      requestMetrics: result.requestMetrics)
    }

    private func performCall<Wire: Decodable, Answer>(_ method: String, _ path: String, query: [URLQueryItem], json: [String: Any]?,
                                                bytes: Data?, contentType: String?, headers: [String: String],
                                                signedIn: Bool, validate: (Wire) -> Answer) async throws -> (answer: Answer, etag: String?, unchanged: Bool, serverMs: Int?, requestMetrics: HTTP.RequestMetrics?) {
        if signedIn && membership.token == nil { throw NetworkError.notSignedIn }
        // A signed-in read is kept by its address, for this account on this network.
        let address = method == "GET" && signedIn ? "\(membership.fid)@\(membership.host)/\(path)?\(query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&"))" : nil
        let lifetime = address.map { _ in answers.lifetime(for: membership.host) }
        // Keep Home on the same connection pool as polls and Activity. A separate
        // network service type split the pool, so prioritize only the task.
        let visible = foregroundFeed && method == "GET" && path == "feed"
        let kept = address.flatMap { answers.answer($0, foreground: visible) }
        var headers = headers
        if let kept { headers["if-none-match"] = kept.etag }
        let metricsBox = HTTP.MetricsBox(foregroundFeed: visible)
        let (sent, response) = try await HTTP.$currentMetrics.withValue(metricsBox) {
            try await send(method, path, query: query, json: json, bytes: bytes, contentType: contentType,
                           headers: headers, token: signedIn ? membership.token : nil)
        }
        if let lifetime, !answers.isCurrent(lifetime) { throw CancellationError() }
        let requestMetrics = metricsBox.get()
        let serverMs = Self.serverMilliseconds(response.value(forHTTPHeaderField: "server-timing"))
        if response.statusCode == 304, let kept {
            // Unchanged since the kept copy: return the already-decoded value without running JSONDecoder again.
            if let cached = kept.decoded as? Answer {
                return (cached, kept.etag, true, serverMs, requestMetrics)
            }
            let answer = validate(try decodeAnswer(from: kept.data, address: address, method: method, path: path))
            if let address {
                answers.keep(address, etag: kept.etag, data: kept.data, decoded: answer, lifetime: lifetime)
            }
            return (answer, kept.etag, true, serverMs, requestMetrics)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw told(Self.error(status: response.statusCode, data: sent), method, path)
        }
        let answer = validate(try decodeAnswer(from: sent, address: address, method: method, path: path))
        let etag = response.statusCode == 200 ? response.value(forHTTPHeaderField: "etag") : nil
        if let address, let etag {
            answers.keep(address, etag: etag, data: sent, decoded: answer, lifetime: lifetime)
        }
        return (answer, etag, false, serverMs, requestMetrics)
    }

    private func decodeAnswer<Answer: Decodable>(from data: Data, address: String?, method: String, path: String) throws -> Answer {
        do {
            return try JSONDecoder().decode(Answer.self, from: data)
        } catch {
            if let address { answers.forget(address) }
            throw told(Self.unreadable, method, path)
        }
    }

    static let unreadable = NetworkError.server(status: 0, message: "The network sent something Fatline couldn’t read.")

    static let appHeader = NetworkMessages.appHeader

    /// What this app can show that older builds can't, so a network sends it only to apps that can.
    static let featuresHeader: String? = {
        // `left-farcaster`, a kept token: this build takes a network's word for every member's keys, so no
        // network asks it to update (docs/NETWORK.md, App versions). `lobby-24h`: this build takes a
        // Lobby line's end as the network sends it, up to a day, so it gets lines that last 24 hours
        // (`NetworkLobby.kept`); `lobby-6h` still gets six hours from a network not yet updated.
        // It doesn't ask for the Lobby's other kinds of line, so a network sends it none
        // (`NetworkLobbyLine.kind`).
        "left-farcaster,lobby-6h,lobby-24h,pq"
    }()

    /// Names the app on a request to a network, and what it can show (`featuresHeader`).
    static func identify(_ request: inout URLRequest) {
        request.setValue(appHeader, forHTTPHeaderField: "fatline-app")
        if let featuresHeader { request.setValue(featuresHeader, forHTTPHeaderField: "fatline-features") }
    }

    func send(_ method: String, _ path: String, query: [URLQueryItem] = [], json: [String: Any]? = nil, bytes: Data? = nil,
                      contentType: String? = nil, headers: [String: String] = [:], token: String?) async throws -> (Data, HTTPURLResponse) {
        try approvals.refuse(membership.host)
        let url = base.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query), cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: bytes.map { $0.count > HTTP.largeBody ? 120 : 30 } ?? 30)
        request.httpMethod = method
        Self.identify(&request)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let bytes {
            request.setValue(contentType ?? "application/octet-stream", forHTTPHeaderField: "content-type")
            request.httpBody = bytes
        }
        let sentAt = Date.now
        do {
            return try await deliver(request)
        } catch {
            // A request the app called off, such as when a screen closes, isn't the network being down.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            Self.log(.failed, "Couldn’t reach", request, error, since: sentAt, host: membership.host)
            throw NetworkError.unreachable
        }
    }

    /// Errors where a request never got to the network, as the first one after the app comes back often doesn't.
    private static let dropped: Set<URLError.Code> = [.networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
                                                      .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .dataNotAllowed]

    /// Sends a read once more, shortly, if it dropped on the way. Writes go once, since the first may have arrived.
    private func deliver(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let sentAt = Date.now
        do {
            return try await transport(request)
        } catch let error as URLError where request.httpMethod == "GET" && Self.dropped.contains(error.code) {
            Self.log(.info, "Sent again", request, error, since: sentAt, host: membership.host)
            // A socket lost during suspension can be replaced immediately. Keep the grace
            // period for the network itself coming back, and never issue a cancelled retry.
            if HTTP.currentMetrics?.foregroundFeed != true || error.code != .networkConnectionLost {
                try await Task.sleep(for: retryDelay)
            }
            try Task.checkCancellation()
            return try await transport(request)
        }
    }

    /// Not reaching a network, for Debug's Launch Log: the request, iOS's own error code and how long it
    /// took, since the banner says "Couldn’t reach the network." for all of them. Only the path's first
    /// part goes in, never a post's hash.
    private static func log(_ outcome: LaunchEvent.Outcome, _ title: String, _ request: URLRequest, _ error: any Error,
                            since sentAt: Date, host: String) {
        let path = request.url.map { Array($0.pathComponents.drop(while: { $0 != "v1" }).dropFirst().prefix(1)) }?.first ?? ""
        let code = (error as? URLError).map { "URLError \($0.code.rawValue)" } ?? String(describing: type(of: error))
        let seconds = Date.now.timeIntervalSince(sentAt)
        let detail = "\(request.httpMethod ?? "GET") \(path) · \(code) after \(seconds.formatted(.number.precision(.fractionLength(1)))) s"
        Task { @MainActor in LaunchLog.record(outcome, title, detail, scope: host) }
    }

    static func error(status: Int, data: Data) -> NetworkError {
        struct Problem: Decodable { let message: String?; let status: String?; let code: String? }
        let problem = try? JSONDecoder().decode(Problem.self, from: data)
        if status == 401 { return .notSignedIn }
        if status == 403, problem?.status == "refused" { return .refused }
        if status == 429, problem?.code == "daily-limit", let message = problem?.message { return .dailyLimit(message: message) }
        return .server(status: status, message: problem?.message ?? "The network answered \(status).")
    }
}
