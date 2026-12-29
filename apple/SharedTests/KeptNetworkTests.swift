import XCTest
@testable import Fatline

/// Each network's feed and Activity kept between launches, so Home and Activity aren't empty while the
/// first read goes.
final class KeptNetworkTests: XCTestCase {
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appending(path: "KeptNetworkTests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func post(_ hash: String, text: String = "Dinner at 7?", parent: String? = nil) throws -> NetworkPost {
        let parent = parent.map { #""\#($0)""# } ?? "null"
        return try JSONDecoder().decode(NetworkPost.self, from: Data(#"{"hash":"\#(hash)","fid":4,"time":100,"text":"\#(text)","mentions":[],"parent":\#(parent),"embeds":[],"replies":0,"likes":1,"liked":false,"deleted":false,"message":"c2lnbmVk"}"#.utf8))
    }

    private func item(_ hash: String, kind: String = "reply") throws -> NetworkActivity.Item {
        let post = #"{"hash":"\#(hash)","fid":4,"time":100,"text":"Dinner at 7?","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":1,"liked":false,"deleted":false}"#
        let likes = kind == "like" ? #","likers":[{"fid":5,"username":"helen"}],"count":1,"time":120"# : ""
        return try JSONDecoder().decode(NetworkActivity.Item.self, from: Data(#"{"kind":"\#(kind)","post":\#(post),"parent":null\#(likes)}"#.utf8))
    }

    private let bob = NetworkMember(fid: 4, username: "bob", displayName: "Bob", bio: "", role: "member", joined: 1, muted: false)

    func testEachNetworkComesBackAsItWasKept() throws {
        let kept = KeptNetwork(folder: folder)
        let read = Date(timeIntervalSince1970: 1_795_000_000)
        let pine = KeptNetwork.Kept(items: [try item("0x01"), try item("0x02", kind: "like")], members: [bob],
                                    threads: [NetworkThread(post: try post("0x10"), replies: [try post("0x11", text: "Yes", parent: "0x10")], more: true)],
                                    joins: [NetworkJoin(fid: 6, username: "sam", avatar: nil, time: 90)], read: read)
        kept.save(pine, for: "pine.example")
        kept.save(.init(items: [try item("0x03")]), for: "localhost:8787")
        let back = kept.load("pine.example")
        XCTAssertEqual(back, pine)
        XCTAssertEqual(back.items[1].likers?.first?.username, "helen")
        XCTAssertEqual(back.members.map(\.handle), ["bob"], "names for the rows before the first read")
        XCTAssertEqual(back.shownThreads.map(\.post.hash), ["0x10"])
        XCTAssertEqual(back.shownThreads[0].replies.map(\.text), ["Yes"])
        XCTAssertEqual(back.shownThreads[0].more, true)
        XCTAssertEqual(back.joins.map(\.username), ["sam"])
        XCTAssertEqual(back.read, read, "for \"Showing posts from 5 minutes ago\"")
        XCTAssertEqual(kept.load("localhost:8787").items.map(\.post.hash), ["0x03"])
        XCTAssertEqual(kept.load("oak.example"), KeptNetwork.Kept(), "nothing kept yet")
    }

    /// #7: the copy built off the main actor is the same as one built on it, in memory while it's written
    /// and on disk after, the newest kept last.
    func testACopyBuiltWhileItsWrittenComesBackTheSame() throws {
        let kept = KeptNetwork(folder: folder)
        let threads = [NetworkThread(post: try post("0x10"), replies: [], more: false)]
        let built = KeptNetwork.Kept(members: [bob], threads: threads, storiesOn: true)
        XCTAssertNil(built.threads[0].post.message, "stripped as it's built")
        kept.saveAsync(for: "pine.example") { .init(members: [], threads: threads) }
        let bob = bob
        kept.saveAsync(for: "pine.example") { .init(members: [bob], threads: threads, storiesOn: true) }
        XCTAssertEqual(kept.load("pine.example"), built, "in memory while it's written")
        // A save waits for a write on its way, so after it the file holds the last copy.
        kept.save(kept.load("pine.example"), for: "pine.example")
        XCTAssertEqual(KeptNetwork(folder: folder).load("pine.example"), built, "and on disk")
    }

    /// So a launch or a switch reads stories beside the feed, not after the network says it has them.
    func testWhetherStoriesWereOnComesBack() throws {
        let kept = KeptNetwork(folder: folder)
        kept.save(.init(members: [bob], storiesOn: true), for: "pine.example")
        XCTAssertEqual(kept.load("pine.example").storiesOn, true)
        // A copy kept before it was saved still loads, with its feed, and stories wait for the network.
        let older = try JSONEncoder().encode(KeptNetwork.Kept(members: [bob]))
        XCTAssertFalse(String(decoding: older, as: UTF8.self).contains("storiesOn"))
        let back = try JSONDecoder().decode(KeptNetwork.Kept.self, from: older)
        XCTAssertNil(back.storiesOn)
        XCTAssertEqual(back.members.map(\.handle), ["bob"])
    }

    func testAPostThatDidntCheckOutComesBackHidden() throws {
        let kept = KeptNetwork(folder: folder)
        let reply = try post("0x11", text: "Made up", parent: "0x10")
        let threads = [NetworkThread(post: try post("0x10"), replies: [NetworkCheck.hiding(reply)], more: false)]
        kept.save(.init(threads: threads), for: "pine.example")
        let shown = kept.load("pine.example").shownThreads
        XCTAssertEqual(shown[0].replies.map(\.hidden), [true], "a post's coding leaves `hidden` out, so the kept list says it")
        XCTAssertEqual(shown[0].replies.map(\.text), [""])
        XCTAssertNil(shown[0].replies[0].message)
        XCTAssertEqual(shown[0].post.hidden, false)
        XCTAssertEqual(shown[0].post.text, "Dinner at 7?")
    }

    func testLeavingTakesOneNetworkAndStartingOverTakesThemAll() throws {
        let kept = KeptNetwork(folder: folder)
        kept.save(.init(items: [try item("0x01")], members: [bob]), for: "pine.example")
        kept.save(.init(items: [try item("0x02")]), for: "oak.example")
        kept.forget("pine.example")
        XCTAssertEqual(kept.load("pine.example"), KeptNetwork.Kept())
        XCTAssertEqual(kept.load("oak.example").items.count, 1)
        kept.forgetAll()
        XCTAssertEqual(kept.load("oak.example"), KeptNetwork.Kept())
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path()))
    }

    func testAFileThisBuildCantReadIsNone() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not a network".utf8).write(to: folder.appending(path: "pine.example.json"))
        XCTAssertEqual(KeptNetwork(folder: folder).load("pine.example"), KeptNetwork.Kept())
    }

    func testHotCacheServesWithoutDiskAfterSaveAndClearsOnForget() throws {
        let kept = KeptNetwork(folder: folder)
        kept.save(.init(members: [bob], storiesOn: true), for: "pine.example")
        try FileManager.default.removeItem(at: folder.appending(path: "pine.example.json"))
        XCTAssertEqual(kept.load("pine.example").members.map(\.handle), ["bob"], "Served from in-memory hot cache")
        kept.forget("pine.example")
        XCTAssertEqual(kept.load("pine.example"), KeptNetwork.Kept(), "Cleared on forget")
    }
}
