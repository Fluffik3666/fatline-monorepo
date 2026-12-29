import Foundation

/// One conversation in a network's feed (`/feed?threads=1&stacks=2`): the post and its run, the author's own
/// replies continuing it; then one or two other replies, or past two the newest (after its parent when that's
/// another reply) with `behind` saying how many others and whose. An older network answers with `threads=1`'s
/// stacks: no run, and `more` instead of `behind`. The rules and every case: docs/NETWORK.md, Conversations
/// in the feed.
struct NetworkThread: Codable, Hashable, Identifiable, Sendable {
    let post: NetworkPost
    /// The post's author's replies continuing it, oldest first, shown with it as one.
    let run: [NetworkPost]
    /// 0 to 2, oldest first.
    let replies: [NetworkPost]
    /// Whether other replies are behind the shown ones.
    let more: Bool
    /// How many replies are behind the shown ones and whose, newest first. Nil from an older network, which
    /// says only `more`.
    let behind: Behind?

    struct Behind: Codable, Hashable, Sendable {
        let count: Int
        let fids: [UInt64]
    }

    var id: String { post.hash }

    init(post: NetworkPost, run: [NetworkPost] = [], replies: [NetworkPost], more: Bool, behind: Behind? = nil) {
        self.post = post
        self.run = run
        self.replies = replies
        self.more = more
        self.behind = behind
    }

    private enum CodingKeys: String, CodingKey { case post, run, replies, more, behind }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        post = try container.decode(NetworkPost.self, forKey: .post)
        run = try container.decodeIfPresent([NetworkPost].self, forKey: .run) ?? []
        replies = try container.decode([NetworkPost].self, forKey: .replies)
        more = try container.decode(Bool.self, forKey: .more)
        behind = try container.decodeIfPresent(Behind.self, forKey: .behind)
    }

    /// The most posts a run brings, and faces "N replies" shows, as the network sends them.
    static let runMost = 20
    static let facesMost = 5

    /// The same conversation with each of its posts changed by `change`: checked, hidden, or stripped.
    func mapping(_ change: (NetworkPost) -> NetworkPost) -> NetworkThread {
        NetworkThread(post: change(post), run: run.map(change), replies: replies.map(change), more: more, behind: behind)
    }

    /// Keep every copy in wire order, including Activity parents. Checking a single copy per
    /// hash could let a different, invalid copy of the same post through.
    static func copies(in threads: [NetworkThread], activity: [NetworkActivity.Item]) -> [NetworkPost] {
        var posts: [NetworkPost] = []
        let count = threads.reduce(0) { $0 + 1 + $1.run.count + $1.replies.count }
        posts.reserveCapacity(count + activity.count * 2)
        for thread in threads {
            posts.append(thread.post)
            posts.append(contentsOf: thread.run)
            posts.append(contentsOf: thread.replies)
        }
        for item in activity {
            posts.append(item.post)
            if let parent = item.parent { posts.append(parent) }
        }
        return posts
    }

    /// Walk a feed row without building a temporary array for every lookahead window.
    func forEachPost(_ visit: (NetworkPost) -> Void) {
        visit(post)
        run.forEach(visit)
        replies.forEach(visit)
    }

    /// Every post in it: the post, its run, and the shown replies.
    var allPosts: [NetworkPost] { [post] + run + replies }

    /// Whether the line comes down into the shown reply at `index` from the row above it. Into the
    /// first, always: from the post, or from faces or "Show more", which stand for the replies between.
    /// Into a later one only when it answers the one above: two replies to the post have no line between
    /// them, which would read as the second answering the first.
    func lineAbove(reply index: Int) -> Bool {
        guard replies.indices.contains(index) else { return false }
        return index == 0 || replies[index].parent == replies[index - 1].hash
    }

    /// Whether the line goes on from the shown reply at `index` into the row below it.
    func lineBelow(reply index: Int) -> Bool { lineAbove(reply: index + 1) }

    /// A full reply without a line can look like a fresh post. Only name a visible, matching
    /// parent in this stack. A placeholder can still carry its author's number.
    func namesParent(of reply: NetworkPost) -> Bool {
        guard !post.hidden, !post.deleted, !reply.hidden, !reply.deleted, let hash = reply.parent,
              let parent = hash == post.hash ? post : run.first(where: { $0.hash == hash }) else { return false }
        return !parent.hidden && !parent.deleted && parent.fid == reply.parentFid
    }

    /// A page as the network sent it: conversations, or from a network before them, its posts and
    /// replies, each its own item. Only what fits, from the first page's worth.
    static func page(items: [NetworkThread]?, posts: [NetworkPost]?) -> [NetworkThread] {
        guard let items else {
            return NetworkPost.kept(posts ?? [], limit: NetworkLimits.page).map { NetworkThread(post: $0, replies: [], more: false) }
        }
        return items.prefix(NetworkLimits.page).compactMap { item in
            guard item.post.fitsLimits, item.replies.count <= 2, item.replies.allSatisfy(\.fitsLimits),
                  item.run.count <= runMost, item.run.allSatisfy(\.fitsLimits) else { return nil }
            let behind = item.behind.map { Behind(count: min(max(0, $0.count), NetworkLimits.count), fids: Array($0.fids.prefix(facesMost))) }
            return NetworkThread(post: item.post, run: item.run, replies: item.replies, more: item.more, behind: behind)
        }
    }

    /// Every post in these conversations, newest first, as one flat list.
    static func posts(in threads: [NetworkThread]) -> [NetworkPost] {
        let count = threads.reduce(0) { $0 + 1 + $1.run.count + $1.replies.count }
        var seen = Set<String>(minimumCapacity: count)
        // A flat page needs no run or reply locations and commonly arrives in order.
        if count == threads.count {
            var posts: [NetworkPost] = []
            posts.reserveCapacity(count)
            for i in threads.indices where seen.insert(threads[i].post.hash).inserted {
                posts.append(threads[i].post)
            }
            posts.sort { ($0.time, $0.hash) > ($1.time, $1.hash) }
            return posts
        }
        // Sort only the keys and positions. Copy posts into the output once, in final order.
        enum Position { case root, run(Int), reply(Int) }
        struct Slot {
            let time: Int64
            let hash: String
            let thread: Int
            let position: Position
        }
        var slots: [Slot] = []
        slots.reserveCapacity(count)
        for i in threads.indices {
            func record(_ post: NetworkPost, _ position: Position) {
                if seen.insert(post.hash).inserted {
                    slots.append(Slot(time: post.time, hash: post.hash, thread: i, position: position))
                }
            }
            record(threads[i].post, .root)
            for j in threads[i].run.indices { record(threads[i].run[j], .run(j)) }
            for j in threads[i].replies.indices { record(threads[i].replies[j], .reply(j)) }
        }
        slots.sort { ($0.time, $0.hash) > ($1.time, $1.hash) }
        return slots.map { slot in
            switch slot.position {
            case .root: threads[slot.thread].post
            case .run(let index): threads[slot.thread].run[index]
            case .reply(let index): threads[slot.thread].replies[index]
            }
        }
    }

    /// `reply`, just sent to `parent`, in its conversation's stack by the feed's rules, and that stack on
    /// top, before the next feed read. A conversation that isn't in the feed waits for the next read. The
    /// author answering the end of their own run continues it.
    static func adding(_ reply: NetworkPost, to parent: NetworkPost, in threads: [NetworkThread]) -> [NetworkThread] {
        guard let index = threads.firstIndex(where: { $0.post.hash == parent.conversation }) else { return threads }
        let old = threads[index]
        var threads = threads
        threads.remove(at: index)
        let runEnd = old.run.last ?? old.post
        if reply.fid == old.post.fid, parent.hash == runEnd.hash, !old.post.deleted {
            return [NetworkThread(post: old.post, run: old.run + [reply], replies: old.replies, more: old.more, behind: old.behind)] + threads
        }
        let answersStack = parent.hash == old.post.hash || old.run.contains { $0.hash == parent.hash }
        let behindCount = old.behind?.count ?? (old.more ? 1 : 0)
        let shown: [NetworkPost]
        var moved: [NetworkPost]
        if behindCount == 0, old.replies.count < 2, answersStack || old.replies.contains(where: { $0.hash == parent.hash }) {
            // One or two other replies: all of them.
            shown = old.replies + [reply]
            moved = []
        } else {
            shown = (answersStack ? [] : [parent]) + [reply]
            moved = old.replies.filter { earlier in !shown.contains { $0.hash == earlier.hash } }
        }
        // Newest first, ahead of those behind already. An older network sends no `behind`, so its stack keeps
        // saying only `more`.
        moved.reverse()
        let behind = old.behind.map {
            Behind(count: NetworkLimits.total([$0.count, moved.count]), fids: Array(uniqued(moved.map(\.fid) + $0.fids).prefix(facesMost)))
        }
        return [NetworkThread(post: old.post, run: old.run, replies: shown, more: old.more || !moved.isEmpty, behind: behind)] + threads
    }

    private static func uniqued(_ fids: [UInt64]) -> [UInt64] {
        var seen: Set<UInt64> = []
        return fids.filter { seen.insert($0).inserted }
    }
}

/// Someone who joined, for a "sam joined" line in Activity. The network sends them beside each page that
/// asks, newest first: not you, nor anyone you muted, and only joins since it started showing them.
struct NetworkJoin: Codable, Hashable, Sendable {
    let fid: UInt64
    let username: String
    /// A signed link to their picture, as a member's is.
    let avatar: String?
    let time: Int64

    var fitsLimits: Bool {
        NetworkLimits.fits(username, NetworkLimits.usernameBytes) && NetworkLimits.fits(avatar, NetworkLimits.addressBytes)
    }

    /// The joins that fit, from the first page's worth.
    static func kept(_ joins: [NetworkJoin]) -> [NetworkJoin] {
        joins.prefix(NetworkLimits.page).filter(\.fitsLimits)
    }
}

/// The feed's first page as iPhone reads it.
struct NetworkFeedPage: Sendable {
    var threads: [NetworkThread]
}

// Validate before NetworkAnswers keeps the decoded page. A 304 can then reuse it
// directly. The fallback for older networks goes through the same limits.
extension NetworkFeedPage: Decodable {
    init(from decoder: Decoder) throws {
        struct Wire: Decodable {
            let items: [NetworkThread]?
            let posts: [NetworkPost]?
        }
        let page = try Wire(from: decoder)
        threads = NetworkThread.page(items: page.items, posts: page.posts)
    }
}
