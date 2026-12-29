import XCTest
@testable import Fatline

/// The feed one conversation a stack (docs/NETWORK.md, Conversations in the feed). The network decides what
/// each stack holds and network/test/threads.test.ts checks it; this is the app's side.
final class NetworkThreadsTests: XCTestCase {
    private func post(_ hash: String, _ time: Int64, parent: String? = nil, root: String? = nil, fid: UInt64 = 1) -> NetworkPost {
        NetworkPost(hash: hash, fid: fid, time: time, text: hash, mentions: [], parent: parent, parentFid: parent.map { _ in 1 }, root: root,
                    embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
    }

    func testVerificationReceivesEachCopyInOrderEvenWhenHashesRepeat() {
        let root = post("root", 1)
        let next = post("next", 2, parent: "root")
        let reply = post("reply", 3, parent: "next")
        let other = post("reply", 4, parent: "next")
        let thread = NetworkThread(post: root, run: [next], replies: [reply], more: false)
        let activity = [NetworkActivity.Item(kind: "reply", post: other, parent: next),
                        NetworkActivity.Item(kind: "mention", post: root)]
        var visited: [NetworkPost] = []
        thread.forEachPost { visited.append($0) }
        XCTAssertEqual(visited, [root, next, reply])
        XCTAssertEqual(NetworkThread.copies(in: [thread], activity: activity), [root, next, reply, other, next, root])
        XCTAssertEqual(NetworkThread.copies(in: [], activity: []), [])
    }

    func testAThreadOpenedFromAnywhereDrawsTheCopyTheAppHas() {
        let feedThread = NetworkThread(post: post("0xR", 1), replies: [post("0xa", 2, parent: "0xR", root: "0xR")], more: true)
        let kept = { (hash: String, opened: NetworkPost?, read: (root: NetworkPost, replies: [NetworkPost])?, activity: [NetworkActivity.Item]) in
            NetworkModel.keptConversation(hash, post: opened, threads: [feedThread], read: read, activity: activity)
        }
        // The feed's thread, by its post or one of its replies.
        XCTAssertEqual(kept("0xr", nil, nil, [])?.root.hash, "0xR")
        XCTAssertEqual(kept("0xa", nil, nil, [])?.replies.map(\.hash), ["0xa"])
        // Read before this run, then the post opened when it's the conversation's own.
        let earlier = (root: post("0xO", 1), replies: [post("0xb", 3, parent: "0xO", root: "0xO")])
        XCTAssertEqual(kept("0xO", nil, earlier, [])?.replies.map(\.hash), ["0xb"])
        XCTAssertEqual(kept("0xP", post("0xP", 1), nil, [])?.root.hash, "0xP")
        XCTAssertNil(kept("0xP", post("0xc", 2, parent: "0xP", root: "0xP"), nil, []), "a reply alone isn't the conversation's post")
        // Activity: a reply to your post brings your post, with every reply to it Activity has.
        let mine = post("0xM", 1, fid: 3)
        let activity = [
            NetworkActivity.Item(kind: "reply", post: post("0xd", 5, parent: "0xM", root: "0xM"), parent: mine),
            NetworkActivity.Item(kind: "reply", post: post("0xe", 4, parent: "0xM", root: "0xM"), parent: mine),
            NetworkActivity.Item(kind: "reply", post: post("0xf", 6, parent: "0xd", root: "0xM"), parent: post("0xd", 5, parent: "0xM", root: "0xM")),
        ]
        let fromActivity = kept("0xM", nil, nil, activity)
        XCTAssertEqual(fromActivity?.root.hash, "0xM")
        XCTAssertEqual(fromActivity?.replies.map(\.hash), ["0xe", "0xd"], "oldest first, and only the ones answering it")
        let fromActivityReply = kept("0xd", nil, nil, activity)
        XCTAssertEqual(fromActivityReply?.root.hash, "0xM", "a reply hash in Activity still finds its root post")
        XCTAssertEqual(fromActivityReply?.replies.map(\.hash), ["0xe", "0xd"])
        XCTAssertNil(kept("0xZ", nil, nil, activity))
    }

    func testFeedHitSkipsHistoryAndMissingFocusedReplyFallsBack() {
        let root = post("R", 1)
        let continuation = post("A", 2, parent: "R", root: "R")
        let reply = post("B", 3, parent: "A", root: "R")
        let feed = NetworkThread(post: root, run: [continuation], replies: [], more: true)
        var reads = 0
        func history() -> (root: NetworkPost, replies: [NetworkPost])? {
            reads += 1
            return (root, [continuation, reply])
        }
        func open(_ hash: String, _ required: String?) -> [String]? {
            NetworkModel.keptConversation(hash, post: nil, threads: [feed], read: history(),
                                          activity: [], required: required)?.replies.map(\.hash)
        }
        XCTAssertEqual(open("R", "A"), ["A"])
        XCTAssertEqual(open("a", nil), ["A"])
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(open("R", "B"), ["A", "B"])
        XCTAssertEqual(reads, 1)
        XCTAssertNil(open("R", "absent"))
    }

    func testAPageReadsConversationsWithTheirRoots() throws {
        let json = """
        { "items": [{ "post": { "hash": "R", "fid": 1, "time": 1, "text": "", "mentions": [], "parent": null, "parentFid": null, "root": null,
                                "embeds": [], "replies": 1, "likes": 0, "liked": false, "deleted": true },
                      "replies": [{ "hash": "a", "fid": 2, "time": 2, "text": "Hi", "mentions": [], "parent": "x", "parentFid": 3, "root": "R",
                                    "embeds": [], "replies": 0, "likes": 0, "liked": false, "deleted": false }],
                      "more": true }],
          "next": null }
        """
        struct Page: Decodable { let items: [NetworkThread]?; let posts: [NetworkPost]? }
        let page = try JSONDecoder().decode(Page.self, from: Data(json.utf8))
        let threads = NetworkThread.page(items: page.items, posts: page.posts)
        XCTAssertEqual(threads.map(\.id), ["R"])
        XCTAssertEqual(threads[0].replies.map(\.conversation), ["R"])
        XCTAssertTrue(threads[0].more)
        XCTAssertTrue(threads[0].post.deleted)
    }

    func testAPageReadsARunAndWhatsBehind() throws {
        let json = """
        { "items": [{ "post": { "hash": "R", "fid": 1, "time": 1, "text": "", "mentions": [], "parent": null, "parentFid": null, "root": null,
                                "embeds": [], "replies": 1, "likes": 0, "liked": false, "deleted": false },
                      "run": [{ "hash": "r1", "fid": 1, "time": 2, "text": "And", "mentions": [], "parent": "R", "parentFid": 1, "root": "R",
                                "embeds": [], "replies": 0, "likes": 0, "liked": false, "deleted": false }],
                      "replies": [],
                      "more": true,
                      "behind": { "count": 9, "fids": [2, 3, 4, 5, 6, 7] } }],
          "next": null }
        """
        struct Page: Decodable { let items: [NetworkThread]?; let posts: [NetworkPost]? }
        let page = try JSONDecoder().decode(Page.self, from: Data(json.utf8))
        let thread = try XCTUnwrap(NetworkThread.page(items: page.items, posts: page.posts).first)
        XCTAssertEqual(thread.run.map(\.hash), ["r1"])
        XCTAssertEqual(thread.behind, NetworkThread.Behind(count: 9, fids: [2, 3, 4, 5, 6]), "faces stop at 5")
        XCTAssertEqual(thread.allPosts.map(\.hash), ["R", "r1"])
    }

    func testAnOlderNetworkSendsEachPostAndReplyAsItsOwn() {
        let threads = NetworkThread.page(items: nil, posts: [post("a", 2, parent: "R"), post("R", 1)])
        XCTAssertEqual(threads.map(\.id), ["a", "R"])
        XCTAssertTrue(threads.allSatisfy { $0.replies.isEmpty && !$0.more })
        XCTAssertEqual(post("a", 2, parent: "R").conversation, "R", "without a root, the parent is the conversation")
    }

    func testPostsAreEveryPostInTheStacksNewestFirst() {
        let threads = [
            NetworkThread(post: post("R", 1), replies: [post("a", 5, parent: "R", root: "R")], more: true),
            NetworkThread(post: post("S", 4), replies: [], more: false),
        ]
        XCTAssertEqual(NetworkThread.posts(in: threads).map(\.hash), ["a", "S", "R"])
    }

    func testFlatFeedKeepsFirstCopyAndBreaksTimeTiesByHash() {
        let posts = [post("a", 5), post("d", 4), post("c", 5), post("a", 9)]
        let threads = posts.map { NetworkThread(post: $0, replies: [], more: false) }
        XCTAssertEqual(NetworkThread.posts(in: threads), [posts[2], posts[0], posts[1]])
    }

    func testFeedKeepsFirstCopyAcrossRunsAndRepliesAndBreaksTimeTiesByHash() {
        let first = post("b", 5)
        let threads = [
            NetworkThread(post: post("a", 5), run: [first], replies: [post("c", 5)], more: false),
            NetworkThread(post: post("d", 4), replies: [post("b", 9)], more: false),
        ]
        XCTAssertEqual(NetworkThread.posts(in: threads), [post("c", 5), first, post("a", 5), post("d", 4)])
    }

    private let none = NetworkThread.Behind(count: 0, fids: [])

    func testAReplyJustSentMovesItsStackToTheTopAndASecondReplyShowsBoth() {
        let root = post("R", 1)
        let threads = [
            NetworkThread(post: post("S", 4), replies: [], more: false, behind: none),
            NetworkThread(post: root, replies: [post("a", 3, parent: "R", root: "R", fid: 2)], more: false, behind: none),
        ]
        let after = NetworkThread.adding(post("b", 5, parent: "R", root: "R", fid: 3), to: root, in: threads)
        XCTAssertEqual(after.map(\.id), ["R", "S"])
        XCTAssertEqual(after[0].replies.map(\.hash), ["a", "b"])
        XCTAssertEqual(after[0].behind, none)
        XCTAssertFalse(after[0].more)
    }

    func testAThirdReplyPutsTheOthersBehindItsFacesNewestFirst() {
        let root = post("R", 1)
        let threads = [NetworkThread(post: root, replies: [post("a", 3, parent: "R", root: "R", fid: 2),
                                                           post("b", 4, parent: "R", root: "R", fid: 3)],
                                     more: false, behind: none)]
        let after = NetworkThread.adding(post("c", 5, parent: "R", root: "R", fid: 4), to: root, in: threads)
        XCTAssertEqual(after[0].replies.map(\.hash), ["c"])
        XCTAssertEqual(after[0].behind, NetworkThread.Behind(count: 2, fids: [3, 2]))
        XCTAssertTrue(after[0].more)
    }

    func testTheAuthorAnsweringTheEndOfTheirRunContinuesIt() {
        let root = post("R", 1)
        let r1 = post("r1", 2, parent: "R", root: "R")
        let threads = [NetworkThread(post: root, run: [r1], replies: [post("a", 3, parent: "R", root: "R", fid: 2)], more: false, behind: none)]
        let after = NetworkThread.adding(post("r2", 5, parent: "r1", root: "R"), to: r1, in: threads)
        XCTAssertEqual(after[0].run.map(\.hash), ["r1", "r2"])
        XCTAssertEqual(after[0].replies.map(\.hash), ["a"])
    }

    func testAStackFromANetworkBeforeFeedDensity2KeepsSayingOnlyMore() {
        let root = post("R", 1)
        let threads = [NetworkThread(post: root, replies: [post("a", 3, parent: "R", root: "R", fid: 2)], more: true)]
        let after = NetworkThread.adding(post("b", 5, parent: "R", root: "R", fid: 3), to: root, in: threads)
        XCTAssertEqual(after[0].replies.map(\.hash), ["b"])
        XCTAssertNil(after[0].behind)
        XCTAssertTrue(after[0].more)
    }

    func testAReplyToAReplyBringsItsParent() {
        let a = post("a", 3, parent: "R", root: "R")
        let threads = [NetworkThread(post: post("R", 1), replies: [a], more: false)]
        let after = NetworkThread.adding(post("b", 5, parent: "a", root: "R"), to: a, in: threads)
        XCTAssertEqual(after[0].replies.map(\.hash), ["a", "b"])
        XCTAssertFalse(after[0].more, "nothing is hidden: a still shows")
    }

    /// The line in a stack, as `R` then each shown reply with `^` when it comes in from above and `v` when
    /// it goes on below.
    private func lines(_ thread: NetworkThread) -> String {
        (["R" + (thread.replies.isEmpty ? "" : "v")] + thread.replies.indices.map { index in
            thread.replies[index].hash + (thread.lineAbove(reply: index) ? "^" : "") + (thread.lineBelow(reply: index) ? "v" : "")
        }).joined(separator: " ")
    }

    func testTheLineJoinsOnlyAReplyToWhatItAnswers() {
        // The second of two replies to the post, joined to the first by the line, would read as answering it.
        let siblings = NetworkThread(post: post("R", 1), replies: [post("a", 2, parent: "R", root: "R"), post("b", 3, parent: "R", root: "R")],
                                     more: false, behind: none)
        XCTAssertEqual(lines(siblings), "Rv a^ b", "two replies to the post: no line between them")
        let chain = NetworkThread(post: post("R", 1), replies: [post("a", 2, parent: "R", root: "R"), post("b", 3, parent: "a", root: "R")],
                                  more: false, behind: none)
        XCTAssertEqual(lines(chain), "Rv a^v b^", "b answers a: the line joins them")
        let run = NetworkThread(post: post("R", 1), run: [post("r", 2, parent: "R", root: "R")],
                                replies: [post("a", 3, parent: "R", root: "R", fid: 2), post("b", 4, parent: "r", root: "R", fid: 3)],
                                more: false, behind: none)
        XCTAssertEqual(lines(run), "Rv a^ b", "b answers the run, not a")
        let behind = NetworkThread(post: post("R", 1), replies: [post("c", 5, parent: "R", root: "R")], more: true,
                                   behind: .init(count: 2, fids: [2, 3]))
        XCTAssertEqual(lines(behind), "Rv c^", "from faces, which stand for the replies between, the line comes in")
        let deep = NetworkThread(post: post("R", 1), replies: [post("a", 2, parent: "R", root: "R"), post("c", 4, parent: "a", root: "R")],
                                 more: true, behind: .init(count: 1, fids: [2]))
        XCTAssertEqual(lines(deep), "Rv a^v c^")
    }

    func testReplyLabelRequiresMatchingVisibleParent() {
        let root = post("R", 1)
        let part = post("part", 2, parent: "R")
        var reply = post("b", 3, parent: "R", fid: 2)
        let stack = NetworkThread(post: root, run: [part], replies: [reply], more: false)
        XCTAssertTrue(stack.namesParent(of: reply))
        XCTAssertTrue(stack.namesParent(of: post("c", 4, parent: "part")))
        XCTAssertFalse(stack.namesParent(of: post("c", 4, parent: "missing")))
        var hidden = root
        hidden.hidden = true
        let placeholder = NetworkThread(post: hidden, run: [part], replies: [reply], more: false)
        XCTAssertFalse(placeholder.namesParent(of: reply))
        XCTAssertFalse(placeholder.namesParent(of: post("c", 4, parent: "part")))
        reply.parentFid = 3
        XCTAssertFalse(stack.namesParent(of: reply))
        reply.parentFid = nil
        XCTAssertFalse(stack.namesParent(of: reply))
    }

    func testASecondReplyJustSentToThePostHasNoLineFromTheFirst() {
        let first = NetworkThread(post: post("R", 1), replies: [post("a", 2, parent: "R", root: "R")], more: false, behind: none)
        let sent = post("b", 3, parent: "R", root: "R", fid: 2)
        let stack = NetworkThread.adding(sent, to: post("R", 1), in: [first])[0]
        XCTAssertEqual(lines(stack), "Rv a^ b")
    }

    func testAReplyToAConversationNotInTheFeedWaitsForTheRead() {
        let threads = [NetworkThread(post: post("S", 4), replies: [], more: false)]
        XCTAssertEqual(NetworkThread.adding(post("b", 5, parent: "R", root: "R"), to: post("R", 1), in: threads), threads)
    }

    // MARK: Who joined

    private func join(_ fid: UInt64, _ time: Int64) -> NetworkJoin {
        NetworkJoin(fid: fid, username: "m\(fid)", avatar: nil, time: time)
    }

    func testAPageReadsItsJoinsAndAnOlderNetworkSendsNone() throws {
        struct Page: Decodable { let joins: [NetworkJoin]? }
        let page = try JSONDecoder().decode(Page.self, from: Data("""
        { "items": [], "joins": [{ "fid": 7, "username": "sam", "avatar": null, "time": 1700000000 }], "next": null }
        """.utf8))
        XCTAssertEqual(page.joins, [NetworkJoin(fid: 7, username: "sam", avatar: nil, time: 1_700_000_000)])
        XCTAssertNil(try JSONDecoder().decode(Page.self, from: Data(#"{ "items": [], "next": null }"#.utf8)).joins)
    }

    func testAJoinPastWhatANetworkCanSendIsDropped() {
        let long = NetworkJoin(fid: 9, username: String(repeating: "x", count: NetworkLimits.usernameBytes + 1), avatar: nil, time: 1)
        XCTAssertEqual(NetworkJoin.kept([join(1, 2), long]).map(\.fid), [1])
        XCTAssertEqual(NetworkJoin.kept((0..<200).map { join(UInt64($0), 1) }).count, NetworkLimits.page)
    }
}
