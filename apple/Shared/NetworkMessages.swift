import CryptoKit
import Foundation

/// What Fatline networks sign, as docs/NETWORK.md describes. Posts, replies, likes, and deletions are
/// Farcaster messages with no network field, signed by a key only that network knows.
enum NetworkMessages {
    /// Which app, version, and build this is, such as `iphone/0.4.0+58`, so a network can ask old builds to update
    /// and perf/error telemetry splits cleanly by TestFlight build.
    static let appHeader: String = {
        let platform = "iphone"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let build, !build.isEmpty, build != version {
            return "\(platform)/\(version)+\(build)"
        }
        return "\(platform)/\(version)"
    }()

    /// The longest post this app writes, in characters as people count them, and in bytes. A network says its
    /// own length in `GET /network` (`maxCharacters`); an older one doesn't, and takes `olderMaxCharacters`.
    static let maxCharacters = 1024
    static let olderMaxCharacters = 280
    static let maxTextBytes = 4096
    /// A story's text stays inside what older apps show (`NetworkLimits.textBytes`).
    static let maxStoryTextBytes = 1024
    /// A report's note (`POST /reports`).
    static let maxReportCharacters = 280

    /// How long a post can be on a network that says it takes `networkCharacters`, never longer than
    /// this app writes. Nil is a network from before the limit went up.
    static func characterLimit(network networkCharacters: Int?) -> Int {
        guard let networkCharacters else { return olderMaxCharacters }
        return min(max(networkCharacters, 0), maxCharacters)
    }
    /// A post's attachments, as docs/NETWORK.md has them: up to 10 pictures, and up to 2 links or quoted
    /// posts besides. An older network doesn't say how many pictures it takes in `GET /network`, and takes
    /// `olderMaxEmbeds` attachments in all.
    static let maxPictures = 10
    static let maxLinks = 2
    static let maxEmbeds = maxPictures + maxLinks
    static let olderMaxEmbeds = 2

    /// How many pictures a post can have on a network that says it takes `networkPictures`, never more
    /// than this app shows. Nil is a network from before the limit went up: two attachments in all, so
    /// one fewer picture beside a link.
    static func pictureLimit(network networkPictures: Int?, link: Bool) -> Int {
        guard let networkPictures else { return olderMaxEmbeds - (link ? 1 : 0) }
        return min(max(networkPictures, 0), maxPictures)
    }

    /// Whether a link card still fits beside `pictures` pictures. Always, where links have their own room.
    static func hasRoomForLink(pictures: Int, network networkPictures: Int?) -> Bool {
        networkPictures != nil || pictures < olderMaxEmbeds
    }

    /// What the composer says when a post can take no more pictures.
    static func pictureLimitText(network networkPictures: Int?) -> String {
        guard networkPictures != nil else { return "A post can have two attachments." }
        let limit = pictureLimit(network: networkPictures, link: false)
        if limit == 0 { return "Pictures are off on this network." }
        return limit == 1 ? "A post can have 1 picture." : "A post can have \(limit) pictures."
    }

    struct Uploaded: Decodable, Sendable {
        let id: String
        let url: String

        private static let idCharacters = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")

        /// Whether `url` is the network's own `https://<host>/m/<id>` address for this picture. A post
        /// carries it signed with the user's key, so a server mustn't choose a link of its own.
        func isOwnLink(on host: String) -> Bool {
            (1...64).contains(id.count) && id.allSatisfy(Self.idCharacters.contains) && url == "https://\(host)/m/\(id)"
        }
    }

    enum Embed: Equatable {
        case link(String)
        case post(fid: UInt64, hash: String)
        /// The mark that makes a post a poll (`NetworkPolls.mark`): a poll's one embed, and nothing else's.
        case poll
    }

    /// Characters as a person sees them, with each mention as @username. Swift counts these already.
    static func characterCount(_ text: String) -> Int { text.count }

    /// A post, or a reply when `parent` is set. `handles` maps a lowercase username to a member's FID.
    static func post(fid: UInt64, text: String, handles: [String: UInt64], embeds: [Embed] = [],
                     parent: (fid: UInt64, hash: String)? = nil, key: Curve25519.Signing.PrivateKey,
                     date: Date = .now) throws -> SnapchainMessage {
        let mentions = CastMentions(draft: text, handles: handles)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || !embeds.isEmpty), characterCount(text) <= maxCharacters,
              mentions.text.utf8.count <= maxTextBytes, embeds.count <= maxEmbeds else {
            throw PostingError.invalidCast
        }
        var fids = Protobuf()
        mentions.fids.forEach { fids.packed($0) }
        var positions = Protobuf()
        mentions.positions.forEach { positions.packed(UInt64($0)) }

        // Field order, and the packed lists written even when empty, match the Farcaster SDK.
        var body = Protobuf()
        body.bytes(2, fids.data)
        if let parent { body.bytes(3, try castId(fid: parent.fid, hash: parent.hash)) }
        if !mentions.text.isEmpty { body.bytes(4, Data(mentions.text.utf8)) }
        body.bytes(5, positions.data)
        for embed in embeds {
            var encoded = Protobuf()
            switch embed {
            case .link(let url):
                guard url.hasPrefix("https://"), url.utf8.count <= 256 else { throw PostingError.invalidCast }
                encoded.bytes(1, Data(url.utf8))
            case .post(let fid, let hash):
                encoded.bytes(2, try castId(fid: fid, hash: hash))
            case .poll:
                // Only `poll` writes the mark, with the text it needs.
                throw PostingError.invalidCast
            }
            body.bytes(6, encoded.data)
        }
        return try SnapchainMessage.sign(type: 1, field: 5, body: body.data, fid: fid, key: key, date: date, network: nil)
    }

    #if !FATLINE_SHARE
    /// A poll (NetworkPolls): the question, with its mentions taken out as `post` takes them, then a blank
    /// line and the options as numbered lines, so an @name in an option stays text. Its one embed is the
    /// mark. Fields in the order the network's `makePoll` writes them.
    static func poll(fid: UInt64, question: String, options: [String], handles: [String: UInt64],
                     key: Curve25519.Signing.PrivateKey, date: Date = .now) throws -> SnapchainMessage {
        let mentions = CastMentions(draft: question, handles: handles)
        guard !mentions.fids.isEmpty || !NetworkPolls.isBlank(mentions.text),
              let text = NetworkPolls.text(question: mentions.text, options: options),
              let shown = NetworkPolls.text(question: question, options: options), characterCount(shown) <= maxCharacters,
              text.utf8.count <= maxTextBytes,
              NetworkPolls.read(text, positions: mentions.positions.map(UInt64.init)) != nil else { throw PostingError.invalidCast }
        var fids = Protobuf()
        mentions.fids.forEach { fids.packed($0) }
        var positions = Protobuf()
        mentions.positions.forEach { positions.packed(UInt64($0)) }
        var mark = Protobuf()
        mark.bytes(1, Data(NetworkPolls.mark.utf8))

        var body = Protobuf()
        body.bytes(2, fids.data)
        body.bytes(4, Data(text.utf8))
        body.bytes(5, positions.data)
        body.bytes(6, mark.data)
        return try SnapchainMessage.sign(type: 1, field: 5, body: body.data, fid: fid, key: key, date: date, network: nil)
    }

    /// A story (NetworkStories): one line of text, one picture this network has (`https://<host>/m/<id>`),
    /// or both, marked as a story in `parent_url` (7). Fields 4, 6, and 7 in that order, with no mentions,
    /// as the network's `makeStory` writes them.
    static func story(fid: UInt64, text: String, image: String?, key: Curve25519.Signing.PrivateKey,
                      date: Date = .now) throws -> SnapchainMessage {
        guard let line = NetworkStories.text(text), !line.isEmpty || image != nil, line.utf8.count <= maxStoryTextBytes else {
            throw PostingError.invalidCast
        }
        var body = Protobuf()
        if !line.isEmpty { body.bytes(4, Data(line.utf8)) }
        if let image {
            guard image.hasPrefix("https://"), image.contains("/m/"), image.utf8.count <= 256 else { throw PostingError.invalidCast }
            var embed = Protobuf()
            embed.bytes(1, Data(image.utf8))
            body.bytes(6, embed.data)
        }
        body.bytes(7, Data(NetworkStories.mark.utf8))
        return try SnapchainMessage.sign(type: 1, field: 5, body: body.data, fid: fid, key: key, date: date, network: nil)
    }

    static func removal(fid: UInt64, target: String, key: Curve25519.Signing.PrivateKey) throws -> SnapchainMessage {
        guard let hash = Data(hex: target.lowercased()), hash.count == 20 else { throw PostingError.invalidCast }
        var body = Protobuf()
        body.bytes(1, hash)
        return try SnapchainMessage.sign(type: 2, field: 6, body: body.data, fid: fid, key: key, network: nil)
    }

    static func like(_ add: Bool, fid: UInt64, target: (fid: UInt64, hash: String), key: Curve25519.Signing.PrivateKey) throws -> SnapchainMessage {
        var body = Protobuf()
        body.integer(1, 1)
        body.bytes(2, try castId(fid: target.fid, hash: target.hash))
        return try SnapchainMessage.sign(type: add ? 3 : 4, field: 7, body: body.data, fid: fid, key: key, network: nil)
    }

    /// A vote for `option` (from 0) in a poll: a like's shape with type `NetworkPolls.voteBase` plus the
    /// option. Always added: a vote is moved by a newer one, never taken back.
    static func vote(fid: UInt64, target: (fid: UInt64, hash: String), option: Int, key: Curve25519.Signing.PrivateKey,
                     date: Date = .now) throws -> SnapchainMessage {
        guard (0..<NetworkPolls.maxOptions).contains(option) else { throw PostingError.invalidCast }
        var body = Protobuf()
        body.integer(1, NetworkPolls.voteBase + UInt64(option))
        body.bytes(2, try castId(fid: target.fid, hash: target.hash))
        return try SnapchainMessage.sign(type: 3, field: 7, body: body.data, fid: fid, key: key, date: date, network: nil)
    }

    #endif

    private static func castId(fid: UInt64, hash: String) throws -> Data {
        guard let bytes = Data(hex: hash.lowercased()), bytes.count == 20 else { throw PostingError.invalidCast }
        var id = Protobuf()
        id.integer(1, fid)
        id.bytes(2, bytes)
        return id.data
    }

    /// What a device key signs to approve a network key for one network. With `pq`, the PQ text signed by the
    /// device's ML-DSA-65 key.
    static func networkKeyText(host: String, fid: UInt64, networkKey: Data, issued: Int64, pq: Data? = nil) -> String {
        var lines = ["Fatline network key", "network: \(host)", "fid: \(fid)", "key: \(networkKey.hex)"]
        if let pq { lines.append("pq: \(pq.hex)") }
        lines.append("issued: \(issued)")
        return lines.joined(separator: "\n")
    }

    /// What both halves of a key (Ed25519 and ML-DSA-65) sign to attach an ML-DSA-65 key to it (`POST /me/pq`).
    static func pqKeyText(host: String, key: Data, pq: Data, issued: Int64) -> String {
        ["Fatline pq", "network: \(host)", "key: \(key.hex)", "pq: \(pq.hex)", "issued: \(issued)"].joined(separator: "\n")
    }

    /// What a network key signs to get a session token.
    static func sessionText(host: String, fid: UInt64, issued: Int64, nonce: String) -> String {
        ["Fatline session", "network: \(host)", "fid: \(fid)", "issued: \(issued)", "nonce: \(nonce)"].joined(separator: "\n")
    }

    /// A network's host from what someone typed: `friends.example.com`, `https://friends.example.com`,
    /// or, in Debug builds, `localhost:8787` over plain HTTP for testing a local server.
    static func host(from typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let url = URLComponents(string: text), let name = url.host, !name.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/",
              // `host` comes percent-decoded, so `%40` or a space could name one host and reach another, or none.
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }) else { return nil }
        let local = name == "localhost" || name == "127.0.0.1"
        #if DEBUG
        guard url.scheme == "https" || (url.scheme == "http" && local) else { return nil }
        #else
        guard url.scheme == "https", !local else { return nil }
        #endif
        return (url.port.map { "\(name):\($0)" } ?? name).lowercased()
    }

    /// Where requests go for a host.
    static func origin(_ host: String) -> URL {
        let local = host == "localhost" || host.hasPrefix("localhost:") || host == "127.0.0.1" || host.hasPrefix("127.0.0.1:")
        return URL(string: "\(local ? "http" : "https")://\(host)")!
    }
}
