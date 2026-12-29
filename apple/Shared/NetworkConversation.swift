import Foundation

/// What a post's screen shows once replies can answer replies, as X does and as the feed stacks them
/// (docs/NETWORK.md, Conversations in the feed). The screen opens one post: the conversation's own, or a
/// reply. Above a reply is what it answers. Under the open post is one stack per reply to it, oldest first:
/// that reply, then one or two replies under it, or past two its newest reply, after that one's parent when
/// it answers another reply, with faces and "N replies" for the rest. Only replies that reach the
/// conversation's post through replies that are here show, so a reply to someone you muted stays out with
/// them.
struct NetworkConversation {
    enum Row: Hashable, Identifiable {
        /// A post or reply, with the line coming in from the row above and going on to the row below.
        /// `replyingTo` when the line can't say what it answers: a reply opened in place under one that
        /// isn't what it answers nor the stack's own reply, which says "Replying to" whom.
        case post(NetworkPost, above: Bool, below: Bool, replyingTo: Bool = false)
        /// Faces and "N replies" in a stack, for the replies behind: opens them in place, under that reply.
        /// `fids` are whose, newest first, up to five. `open` while they show, when it says "Hide replies"
        /// and folds them.
        case more(NetworkPost, count: Int, fids: [UInt64], open: Bool = false)
        /// "Show more" above the open reply: shows the rest of the chain that leads to it.
        case earlier
        /// "Show more" under a reply's replies opened in place, past a page of them: the next page.
        case page(NetworkPost)

        var id: String {
            switch self {
            case .post(let post, _, _, _): post.id
            case .more(let post, _, _, _): "more " + post.id
            case .earlier: "earlier"
            case .page(let post): "page " + post.id
            }
        }
    }

    /// How many of a reply's replies open in place at a time.
    static let page = 10

    /// Opened in place: each reply whose faces row was tapped, and how many pages of its replies show.
    typealias Opened = [String: Int]

    /// Tapping a reply's faces row: opens a page of its replies, or folds them.
    static func toggled(_ opened: Opened, _ reply: String) -> Opened {
        var next = opened
        next[reply] = opened[reply] == nil ? 1 : nil
        return next
    }

    /// Tapping "Show more" under them: one more page.
    static func nextPage(_ opened: Opened, _ reply: String) -> Opened {
        var next = opened
        next[reply] = (opened[reply] ?? 0) + 1
        return next
    }

    /// The open post or reply.
    let focus: NetworkPost
    /// Above it: the conversation's post, "Show more" when the chain is longer, then what it answers.
    /// Empty when the conversation's post is open.
    let ancestors: [Row]
    /// Under it: a stack per reply to it, oldest first.
    let stacks: [[Row]]

    /// `focus` is the open post's hash. One that isn't here, say deleted since, opens the conversation's
    /// post instead. `lit` is a reply to show even when it isn't the newest in its stack, as when the feed
    /// or a notification opened it. `wholeChain` shows every reply between the post and the open reply.
    /// `opened` are the stacks whose replies show in place: all of them, oldest first, a page at a time,
    /// and always as far as `lit`, so a reply you just sent there shows.
    init(root: NetworkPost, replies: [NetworkPost], focus: String, lit: String? = nil, wholeChain: Bool = false,
         opened: Opened = [:]) {
        // Keep offsets while walking and sorting. A post includes its attachments and poll,
        // so sorting the posts themselves copies much more than their positions.
        var index = [String: Int](minimumCapacity: replies.count)
        var children: [String: [Int]] = [:]
        for i in replies.indices {
            let reply = replies[i]
            guard let parent = reply.parent, reply.hash != root.hash, index[reply.hash] == nil else { continue }
            index[reply.hash] = i
            children[parent, default: []].append(i)
        }
        func earlier(_ a: Int, _ b: Int) -> Bool {
            (replies[a].time, replies[a].hash) < (replies[b].time, replies[b].hash)
        }

        // Only the focus needs an ancestry check. If it reaches the root, so does every
        // child below it. Each hash has one parent, so a detached cycle cannot be reached.
        func ancestry(of i: Int) -> [Int]? {
            var chain: [Int] = []
            var cursor = i
            while let parent = replies[cursor].parent {
                if parent == root.hash { return chain }
                guard let next = index[parent], chain.count < index.count else { return nil }
                chain.append(next)
                cursor = next
            }
            return nil
        }
        let open: NetworkPost
        if let i = index[focus], let chain = ancestry(of: i) {
            open = replies[i]
            let first = Row.post(root, above: false, below: true)
            if chain.count > 1 && !wholeChain {
                ancestors = [first, .earlier, .post(replies[chain[0]], above: true, below: true)]
            } else {
                ancestors = [first] + chain.reversed().map { .post(replies[$0], above: true, below: true) }
            }
        } else {
            open = root
            ancestors = []
        }
        self.focus = open

        func descendants(_ hash: String) -> [Int] {
            var found = children[hash] ?? []
            var cursor = 0
            while cursor < found.count {
                if let next = children[replies[found[cursor]].hash] { found.append(contentsOf: next) }
                cursor += 1
            }
            found.sort(by: earlier)
            return found
        }

        stacks = (children[open.hash] ?? []).sorted(by: earlier).map { i in
            let reply = replies[i]
            let under = descendants(reply.hash).lazy.map { replies[$0] }
            guard let newest = under.last else { return [.post(reply, above: false, below: false)] }
            var rows: [Row] = [.post(reply, above: false, below: true)]
            // The line joins a reply to the one above it only when it answers it, as in the feed
            // (`NetworkThread.lineAbove`); the first under the reply, or under its faces, always.
            func joined(_ index: Int) -> Bool {
                index == 0 || under[index].parent == under[index - 1].hash
            }
            // One or two: all of them, oldest first.
            if under.count <= 2 {
                return rows + under.indices.map { index in
                    .post(under[index], above: joined(index), below: index + 1 < under.count && joined(index + 1))
                }
            }
            let litIndex = lit.flatMap { target in under.firstIndex { $0.hash == target } }
            let last = litIndex.map { under[$0] } ?? newest
            let between = last.parent == reply.hash ? nil : last.parent.flatMap { index[$0] }.map { replies[$0] }
            let hiddenCount = under.count - (between == nil ? 1 : 2)
            var fids: [UInt64] = []
            for post in under.reversed() where post.hash != last.hash && post.hash != between?.hash {
                if !fids.contains(post.fid) { fids.append(post.fid) }
                if fids.count == NetworkThread.facesMost { break }
            }
            if let pages = opened[reply.hash] {
                let reach = litIndex.map { $0 + 1 } ?? 0
                let count = min(under.count, max(max(pages, 1) * Self.page, reach))
                let more = count < under.count
                rows.append(.more(reply, count: hiddenCount, fids: fids, open: true))
                let page = under.prefix(count)
                rows += page.indices.map { index in
                    let above = joined(index)
                    let below = index + 1 < count ? joined(index + 1) : more
                    return .post(page[index], above: above, below: below, replyingTo: !above && page[index].parent != reply.hash)
                }
                if more { rows.append(.page(reply)) }
                return rows
            }
            rows.append(.more(reply, count: hiddenCount, fids: fids))
            if let between { rows.append(.post(between, above: true, below: true)) }
            rows.append(.post(last, above: true, below: false))
            return rows
        }
    }

    /// Only animate a removal when a previously live reply has no live copy left.
    /// Unchanged and append-only pages need one pass and no temporary set.
    static func lostReply(from old: [NetworkPost], to new: [NetworkPost]) -> Bool {
        // For the one or two previews on first open, a direct search stays cheap.
        if old.count <= 2 {
            return old.contains { was in
                !was.deleted && !new.contains { $0.hash == was.hash && !$0.deleted }
            }
        }
        for i in old.indices where !old[i].deleted {
            if i < new.count, !new[i].deleted, old[i].hash == new[i].hash { continue }
            var live = Set<String>(minimumCapacity: new.count)
            for reply in new where !reply.deleted { live.insert(reply.hash) }
            return old[i...].contains { !$0.deleted && !live.contains($0.hash) }
        }
        return false
    }

    /// Visible posts other than the open one that can have a reply draft.
    var draftTargets: [NetworkPost] {
        var posts: [NetworkPost] = []
        posts.reserveCapacity(ancestors.count + stacks.count)
        func collect(_ rows: [Row]) {
            for case .post(let post, _, _, _) in rows where post.hash != focus.hash && !post.deleted && !post.hidden {
                posts.append(post)
            }
        }
        collect(ancestors)
        for stack in stacks { collect(stack) }
        return posts
    }
}
