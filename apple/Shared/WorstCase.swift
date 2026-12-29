import Foundation

#if DEBUG
/// The worst-case seed: a Debug build opened with `-FatlineWorstCase YES` puts these stacks on top of any
/// network's Home, for looking at rows against the data that breaks them: the longest usernames a network
/// takes, an emoji-first name, 5-digit counts, a post at the 1,024-character limit, a stack of 20 replies,
/// and pictures that never load. Opening one shows its conversation from here, so the 20 replies open in
/// place too. Nothing is sent: a like or a reply on one goes to the network, which doesn't know it.
enum WorstCase {
    static let isOn = UserDefaults.standard.bool(forKey: "FatlineWorstCase")

    /// Its people, by FIDs no network gives out this soon.
    private static let first: UInt64 = 9_000_000
    static let widest = first + 1, emoji = first + 2, longest = first + 3, noPicture = first + 4
    private static let repliers = (first + 10)...(first + 29)

    /// Whether `hash` is one of the seed's posts.
    static func owns(_ hash: String) -> Bool { hash.hasPrefix("0xworst") }

    /// Its people: 20 characters of the widest letters, the most a network's own username takes; an older
    /// member's name that starts with emoji; another 20; one whose picture never loads; and those
    /// who answer.
    static func members(host: String?) -> [NetworkMember] {
        let person = { (fid: UInt64, name: String, avatar: String?) in
            NetworkMember(fid: fid, username: name, displayName: name, bio: "", role: "member", joined: 0, muted: false, avatar: avatar)
        }
        return [
            person(widest, String(repeating: "w", count: 20), nil),
            person(emoji, "🦄🌈unicorn-rainbow.eth", nil),
            person(longest, String(repeating: "m", count: 20), nil),
            person(noPicture, "no-picture-anywhere", host.map { missing($0, "thumb") }),
        ] + repliers.enumerated().map { index, fid in person(fid, index.isMultiple(of: 3) ? "replier-\(index + 1)-long-nm" : "r\(index + 1)", nil) }
    }

    /// The stacks, newest first: on top of the feed while the seed is on.
    static func threads(host: String?) -> [NetworkThread] {
        if let kept = built[host ?? ""] { return kept.threads }
        return build(host).threads
    }

    /// One of its conversations, opened.
    static func thread(_ hash: String, host: String?) -> (post: NetworkPost, replies: [NetworkPost])? {
        let seed = built[host ?? ""] ?? build(host)
        return seed.conversations[hash]
    }

    /// `threads` without the seed's, for keeping on disk.
    static func stripped(_ threads: [NetworkThread]) -> [NetworkThread] { threads.filter { !owns($0.post.hash) } }

    private struct Seed {
        let threads: [NetworkThread]
        let conversations: [String: (post: NetworkPost, replies: [NetworkPost])]
    }

    nonisolated(unsafe) private static var built: [String: Seed] = [:]

    private static func build(_ host: String?) -> Seed {
        let now = Int64(Date.now.timeIntervalSince1970)
        var count = 0
        func post(_ fid: UInt64, _ text: String, ago: Int64, parent: NetworkPost? = nil, root: NetworkPost? = nil,
                  embeds: [NetworkPost.Embed] = [], replies: Int = 0, likes: Int = 0, liked: Bool = false) -> NetworkPost {
            count += 1
            return NetworkPost(hash: String(format: "0xworst%033d", count), fid: fid, time: now - ago, text: text, mentions: [],
                               parent: parent?.hash, parentFid: parent?.fid, root: (root ?? parent).map { $0.root ?? $0.hash },
                               embeds: embeds, replies: replies, likes: likes, liked: liked, deleted: false)
        }
        let picture = { (shape: (Int, Int)) in
            NetworkPost.Embed(type: "image", width: shape.0, height: shape.1, src: host.map { missing($0, "display") },
                              full: host.map { missing($0, "full") })
        }

        // A post at the limit, liked 12,345 times, with 21 replies: one answering it and 19 under that
        // one, two answering others, the newest 100 characters with no space to break at.
        let limit = post(widest, Self.limitText, ago: 60, replies: 21, likes: 12_345, liked: true)
        let top = post(emoji, "🦄 Emoji first. " + String(repeating: "A reply long enough to be a full post in the stack. ", count: 4),
                       ago: 3_000, parent: limit, replies: 17, likes: 10_000)
        var under: [NetworkPost] = []
        for (index, fid) in repliers.prefix(18).enumerated() {
            let answers = index == 4 ? under[2] : index == 9 ? under[7] : top
            let text = index.isMultiple(of: 2) ? "ok" : "Short, but not the shortest: \(index + 1) of 19 under the first reply, with a few words."
            under.append(post(fid, text, ago: 2_000 - Int64(index * 90), parent: answers, root: limit, likes: index * 7))
        }
        under.append(post(longest, String(repeating: "x", count: 100), ago: 90, parent: top, root: limit, likes: 99_999))
        // And a second answer to the post, so its screen has a stack under the 20 for them to push down.
        let below = post(noPicture, "A second answer to the post: on its screen it moves down as the replies above open.",
                         ago: 1_000, parent: limit, likes: 1)
        let behind = (Array(under.dropLast()) + [below]).sorted { $0.time > $1.time }
        var fids: [UInt64] = []
        for reply in behind where !fids.contains(reply.fid) && fids.count < NetworkThread.facesMost { fids.append(reply.fid) }
        let stackOf20 = NetworkThread(post: limit, replies: [top, under.last!], more: true, behind: .init(count: behind.count, fids: fids))

        // A picture that never loads, under an emoji-first name and a 5-digit like count; and a row of
        // two where one never loads.
        let lost = post(emoji, "🦄🌈 The picture below never loads.", ago: 120, embeds: [picture((1200, 900))], likes: 99_999)
        let row = post(noPicture, "Two pictures, neither of which loads, and no picture of me either.", ago: 180,
                       embeds: [picture((900, 1200)), picture((1600, 900))], replies: 2, likes: 1_234)

        // Two short replies to the same post, by the longest names: no line between them.
        let siblingsPost = post(longest, "Two answers to this, neither to the other.", ago: 240, replies: 2, likes: 3)
        let answerA = post(widest, String(repeating: "w", count: 100), ago: 230, parent: siblingsPost, likes: 12_345)
        let answerB = post(emoji, "🦄 me too", ago: 220, parent: siblingsPost)
        let siblings = NetworkThread(post: siblingsPost, replies: [answerA, answerB], more: false, behind: .init(count: 0, fids: []))

        // A run of three by the widest name, and a reply to its last post.
        let runPost = post(widest, "A thread, 1 of 3. " + String(repeating: "Words that run on. ", count: 10), ago: 300, replies: 1, likes: 42)
        let run2 = post(widest, "2 of 3. " + String(repeating: "More words. ", count: 12), ago: 299, parent: runPost)
        let run3 = post(widest, "3 of 3.", ago: 298, parent: run2, root: runPost, replies: 1)
        let runReply = post(longest, "👍", ago: 290, parent: run3, root: runPost)
        let runThread = NetworkThread(post: runPost, run: [run2, run3], replies: [runReply], more: false, behind: .init(count: 0, fids: []))

        let seed = Seed(
            threads: [stackOf20, NetworkThread(post: lost, replies: [], more: false, behind: .init(count: 0, fids: [])),
                      NetworkThread(post: row, replies: [], more: false, behind: .init(count: 0, fids: [])), siblings, runThread],
            conversations: [
                limit.hash: (limit, [top, below] + under),
                lost.hash: (lost, []),
                row.hash: (row, []),
                siblingsPost.hash: (siblingsPost, [answerA, answerB]),
                runPost.hash: (runPost, [run2, run3, runReply]),
            ])
        built[host ?? ""] = seed
        return seed
    }

    /// A picture the network never had: its links answer 404.
    private static func missing(_ host: String, _ size: String) -> String {
        let local = host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1")
        return "\(local ? "http" : "https")://\(host)/media/worstcasemissing000000/\(size)?e=1&s=x"
    }

    /// 1,024 characters as people count them, the most a post takes: words, a run with no space to break
    /// at, emoji, and line breaks.
    static let limitText: String = {
        let start = "👋🏽 The longest post a network takes, 1,024 characters.\n\nNo space to break at: "
            + String(repeating: "abcdefghij", count: 8) + "\n\n"
        let words = "Rows should keep their shape however much is in them, with Reply and Like under every one. "
        var text = start
        while text.count < 1_024 { text += words }
        return String(text.prefix(1_023)) + "."
    }()
}
#endif
