import XCTest
@testable import Fatline

/// A post's screen with replies to replies (docs/NETWORK.md, Conversations in the feed). Rows read like this:
/// `a<R` is a replying to R. A row is its hash, `^` when the line comes in from above, `v` when it goes on
/// below, `@` when it says "Replying to" whom; `+a(2)` is faces and "2 replies" opening a, `-a` the same row
/// saying "Hide replies" with a's replies open in place, `>a` "Show more" for their next page, and `...` the
/// rest of the chain above.
final class NetworkConversationTests: XCTestCase {
    private func post(_ hash: String, _ time: Int64, _ parent: String? = nil) -> NetworkPost {
        NetworkPost(hash: hash, fid: 1, time: time, text: hash, mentions: [], parent: parent, parentFid: parent.map { _ in 1 },
                    root: parent.map { _ in "R" }, embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
    }

    func testDraftTargetsIncludeAncestorsButSkipFocusAndHiddenReplies() {
        let root = post("R", 0)
        var hidden = post("d", 4, "a")
        hidden.hidden = true
        let thread = NetworkConversation(root: root, replies: [post("a", 1, "R"), post("b", 2, "a"), hidden], focus: "a")
        XCTAssertEqual(thread.draftTargets.map(\.hash), ["R", "b"])
    }

    func testRemovalUsesLiveHashesRegardlessOfOrder() {
        let posts = (1...10).map { post(String($0), Int64($0)) }
        XCTAssertFalse(NetworkConversation.lostReply(from: posts, to: posts.reversed()))
        XCTAssertFalse(NetworkConversation.lostReply(from: posts, to: posts + posts))
        XCTAssertTrue(NetworkConversation.lostReply(from: posts, to: Array(posts.dropLast())))
        XCTAssertTrue(NetworkConversation.lostReply(from: [posts[0]], to: []))
        XCTAssertFalse(NetworkConversation.lostReply(from: [], to: posts))
        let tombstone = NetworkPost(hash: "1", fid: 1, time: 1, text: "", mentions: [], parent: "R", embeds: [],
                                    replies: 0, likes: 0, liked: false, deleted: true)
        let removed = [tombstone] + posts.dropFirst()
        XCTAssertTrue(NetworkConversation.lostReply(from: posts, to: removed))
        XCTAssertFalse(NetworkConversation.lostReply(from: removed, to: Array(posts.dropFirst())))
        XCTAssertFalse(NetworkConversation.lostReply(from: posts, to: removed + [posts[0]]))
    }

    private func read(_ rows: [NetworkConversation.Row]) -> String {
        rows.map { row in
            switch row {
            case .post(let post, let above, let below, let replyingTo):
                post.hash + (above ? "^" : "") + (below ? "v" : "") + (replyingTo ? "@" : "")
            case .more(let post, let count, _, let open): open ? "-\(post.hash)" : "+\(post.hash)(\(count))"
            case .earlier: "..."
            case .page(let post): ">" + post.hash
            }
        }.joined(separator: " ")
    }

    /// Posts as `a<R b<a`, oldest first, then what the screen shows: its stacks, ` / ` between them.
    private func screen(_ posts: String, focus: String = "R", lit: String? = nil, wholeChain: Bool = false,
                        opened: NetworkConversation.Opened = [:]) -> (above: String, stacks: String) {
        var replies: [NetworkPost] = []
        for (index, item) in posts.split(separator: " ").enumerated() {
            let parts = item.split(separator: "<").map(String.init)
            replies.append(post(parts[0], Int64(index + 2), parts[1]))
        }
        let conversation = NetworkConversation(root: post("R", 1), replies: replies, focus: focus, lit: lit, wholeChain: wholeChain,
                                               opened: opened)
        return (read(conversation.ancestors), conversation.stacks.map(read).joined(separator: " / "))
    }

    func testRepliesToThePostAreEachTheirOwnStackOldestFirst() {
        XCTAssertEqual(screen("a<R b<R").stacks, "a / b")
        XCTAssertEqual(screen("").stacks, "")
    }

    func testRepeatedHashesAndDetachedCyclesCannotRepeatRows() {
        XCTAssertEqual(screen("a<R b<a a<b a<R").stacks, "av b^")
        XCTAssertEqual(screen("a<R x<y y<x", focus: "x").stacks, "a")
    }

    func testFullLengthChainKeepsTheRootAndParent() {
        let n = NetworkLimits.replies
        let replies = (1...n).map { post("r\($0)", Int64($0), $0 == 1 ? "R" : "r\($0 - 1)") }
        let root = post("R", 0)
        let deep = NetworkConversation(root: root, replies: replies, focus: "r\(n)")
        XCTAssertEqual(deep.ancestors.map(\.id), ["R", "earlier", "r\(n - 1)"])
        let whole = NetworkConversation(root: root, replies: replies, focus: "r\(n)", wholeChain: true)
        XCTAssertEqual(whole.ancestors.map(\.id), ["R"] + replies.dropLast().map(\.hash))
    }

    func testAChainOfThreeShowsWhole() {
        XCTAssertEqual(screen("a<R b<a").stacks, "av b^")
    }

    func testTheLineJoinsOnlyAReplyToWhatItAnswers() {
        // A second reply to the same post, joined to the first by the line, would read as answering it.
        XCTAssertEqual(screen("a<R b<a c<a").stacks, "av b^ c", "two answers to a: no line between them")
        XCTAssertEqual(screen("a<R b<a c<b").stacks, "av b^v c^", "c answers b: the line joins them")
        XCTAssertEqual(screen("a<R b<a c<b d<a e<b", opened: ["a": 1]).stacks, "av -a b^v c^ d e@",
                       "opened in place, oldest first: e answers b, not d above it, so it says whom")
    }

    func testALongerChainKeepsTheNewestAndItsParentWithTheRestBehindFaces() {
        // Under the post a stack starts at the reply, and one or two under it show whole.
        XCTAssertEqual(screen("a<R b<a c<b").stacks, "av b^v c^")
        XCTAssertEqual(screen("a<R b<a c<b d<c").stacks, "av +a(1) c^v d^")
        XCTAssertEqual(screen("a<R b<a c<b d<c e<d").stacks, "av +a(2) d^v e^")
    }

    func testPastTwoOnlyTheNewestBranchShows() {
        XCTAssertEqual(screen("a<R b<a c<a").stacks, "av b^ c", "two replies to one reply both show, with no line between")
        XCTAssertEqual(screen("a<R b<a c<b d<a").stacks, "av +a(2) d^", "the newest is on the short branch")
        XCTAssertEqual(screen("a<R b<a d<a c<b").stacks, "av +a(1) b^v c^", "the newest is on the deep branch")
    }

    func testALitReplyShowsInItsStackInTheNewestOnesPlace() {
        XCTAssertEqual(screen("a<R b<a c<a d<a", lit: "b").stacks, "av +a(2) b^")
        XCTAssertEqual(screen("a<R b<a c<b d<a", lit: "c").stacks, "av +a(1) b^v c^")
        XCTAssertEqual(screen("a<R b<R", lit: "a").stacks, "a / b", "a reply to the post is already showing")
    }

    func testAReplyFromActivityShowsUnderThePostItAnswers() {
        // One member (c) answered your reply (b) two levels down, and another (d) answered them. With your
        // reply lit, c's stays behind; lit itself, it shows under yours.
        XCTAssertEqual(screen("a<R b<a c<b d<c", lit: "b").stacks, "av +a(2) b^", "what Activity did")
        XCTAssertEqual(screen("a<R b<a c<b d<c", lit: "c").stacks, "av +a(1) b^v c^")
    }

    func testAReplyOpensWithWhatItAnswersAboveIt() {
        let opened = screen("a<R b<a c<b", focus: "b")
        XCTAssertEqual(opened.above, "Rv a^v")
        XCTAssertEqual(opened.stacks, "c")
        XCTAssertEqual(screen("a<R b<a", focus: "a").above, "Rv")
    }

    func testADeepReplyShowsThePostShowMoreAndItsParentAbove() {
        XCTAssertEqual(screen("a<R b<a c<b d<c", focus: "d").above, "Rv ... c^v")
        XCTAssertEqual(screen("a<R b<a c<b d<c", focus: "d", wholeChain: true).above, "Rv a^v b^v c^v")
    }

    func testAReplyToSomeoneNotHereStaysOutWithEverythingUnderIt() {
        // m was muted, so the network left it out; x answers m and y answers x.
        XCTAssertEqual(screen("a<R x<m y<x").stacks, "a")
    }

    func testAMissingReplyOpensThePost() {
        let conversation = NetworkConversation(root: post("R", 1), replies: [post("a", 2, "R")], focus: "gone")
        XCTAssertEqual(conversation.focus.hash, "R")
        XCTAssertTrue(conversation.ancestors.isEmpty)
    }

    func testAReplyJustSentIsTheNewestUnderWhatItAnswers() {
        XCTAssertEqual(screen("a<R b<R c<a").stacks, "av c^ / b", "a reply on a reply joins that reply's stack")
        XCTAssertEqual(screen("a<R b<R c<R").stacks, "a / b / c", "a reply to the post is a stack at the end")
    }

    // Faces open the replies behind in place, and fold them.

    func testFacesOpenEveryReplyUnderTheReplyInPlaceOldestFirst() {
        let posts = "a<R b<a c<b d<a e<c"
        XCTAssertEqual(screen(posts).stacks, "av +a(2) c^v e^")
        XCTAssertEqual(screen(posts, opened: ["a": 1]).stacks, "av -a b^v c^ d e@",
                       "the line joins only a reply to what it answers, and e, under d but answering c, says whom")
        XCTAssertEqual(screen(posts + " f<R", opened: ["a": 1]).stacks, "av -a b^v c^ d e@ / f", "other stacks stay as they were")
    }

    func testOpeningAndFoldingGoBackToTheStackAsItWas() {
        let posts = "a<R b<a c<b d<c"
        let open = NetworkConversation.toggled([:], "a")
        XCTAssertEqual(open, ["a": 1])
        XCTAssertEqual(screen(posts, opened: open).stacks, "av -a b^v c^v d^")
        let folded = NetworkConversation.toggled(open, "a")
        XCTAssertEqual(folded, [:])
        XCTAssertEqual(screen(posts, opened: folded).stacks, "av +a(1) c^v d^")
    }

    func testPastAPageShowMoreOpensTheNext() {
        let count = NetworkConversation.page + 3
        let posts = (["a<R"] + (1...count).map { "r\($0)<a" }).joined(separator: " ")
        let first = screen(posts, opened: ["a": 1]).stacks.split(separator: " ")
        XCTAssertEqual(first.count, 2 + NetworkConversation.page + 1, "the reply, Hide replies, a page, Show more")
        XCTAssertEqual(first.suffix(2), ["r\(NetworkConversation.page)v", ">a"], "the line goes on into Show more")
        XCTAssertEqual(first[2], "r1^", "the first comes down from Hide replies, and the rest, all answering a, have no line between")
        let next = NetworkConversation.nextPage(["a": 1], "a")
        XCTAssertEqual(next, ["a": 2])
        let all = screen(posts, opened: next).stacks.split(separator: " ")
        XCTAssertEqual(all.count, 2 + count, "every reply, and no Show more")
        XCTAssertEqual(all.last, "r\(count)")
    }

    func testAnOpenedStackShowsAsFarAsTheLitOrSentReply() {
        let count = NetworkConversation.page + 3
        let posts = (["a<R"] + (1...count).map { "r\($0)<a" }).joined(separator: " ")
        let stack = screen(posts, lit: "r\(count)", opened: ["a": 1]).stacks.split(separator: " ")
        XCTAssertEqual(stack.last, "r\(count)", "a reply just sent there is never behind Show more")
    }

    func testAStackWithNothingBehindIgnoresBeingOpened() {
        XCTAssertEqual(screen("a<R b<a c<b", opened: ["a": 1]).stacks, "av b^v c^")
    }
}
