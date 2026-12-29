import CryptoKit
import XCTest
@testable import Fatline

@MainActor
final class MemberPostsTests: XCTestCase {
    private let path = "GET members/4/posts"
    private let you = #"{"fid":3,"username":"ada","displayName":"Ada","bio":"","role":"member","joined":100,"muted":false,"ownAvatar":false}"#

    private func setupNetwork(enabled: Bool = true) async -> (NetworkModel, RoutedNetwork) {
        let fake = RoutedNetwork([
            "GET feed": (200, #"{"items":[],"posts":[]}"#),
            "GET activity": (200, #"{"items":[]}"#),
            "GET network": (200, #"{"name":"Cabin","you":\#(you),"memberPosts":\#(enabled)}"#),
            "GET members": (200, #"{"members":[\#(you)]}"#),
            path: (200, #"{"posts":[],"next":null}"#),
        ])
        var membership = NetworkMembership(host: "history-\(UUID().uuidString.lowercased()).example", fid: 3,
            key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 0, approval: "", status: .approved, token: "test", expires: .max)
        membership.pqOn = true
        let model = NetworkModel(memberships: [membership], transport: fake.transport)
        await model.refresh()
        XCTAssertEqual(fake.count(path), 0)
        return (model, fake)
    }

    func testOlderServerAndLateResponse() async throws {
        let (old, server) = await setupNetwork(enabled: false)
        do {
            _ = try await old.memberPage(4, kind: .posts, cursor: nil)
            XCTFail()
        } catch is CancellationError {}
        XCTAssertEqual(server.count(path), 0)

        let (model, fake) = await setupNetwork()
        fake.delays[path] = .milliseconds(200)
        let task = Task { try await model.memberPage(4, kind: .replies, cursor: "before") }
        for _ in 0..<50 where fake.count(path) == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(fake.urls.contains { $0.hasSuffix("members/4/posts?kind=replies&cursor=before") })
        model.select(nil)
        do {
            _ = try await task.value
            XCTFail()
        } catch is CancellationError {}
    }

    func testGoneAndRollback() async throws {
        let (model, fake) = await setupNetwork()
        fake.routes[path] = (404, #"{"code":"no-member"}"#)
        do {
            _ = try await model.memberPage(4, kind: .posts, cursor: nil)
            XCTFail()
        } catch MemberPosts.Failure.gone {}
        XCTAssertTrue(model.memberPostsOn)
        fake.routes[path] = (404, "{}")
        fake.routes["GET network"] = (200, #"{"name":"Cabin","you":\#(you)}"#)
        do {
            _ = try await model.memberPage(4, kind: .posts, cursor: nil)
            XCTFail()
        } catch NetworkError.server(status: 404, message: _) {}
        XCTAssertFalse(model.memberPostsOn)
        XCTAssertEqual(fake.count("GET network"), 2)
    }

    func testFiltersAndVerifiesBeforeShowing() async throws {
        func row(_ hash: String, fid: UInt64 = 4, parent: String? = nil) -> NetworkPost {
            NetworkPost(hash: hash, fid: fid, time: 1, text: "Text", mentions: [], parent: parent,
                        embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
        }
        var story = row("story")
        story.story = true
        var quote = row("quote")
        quote.embeds = [.init(type: "post", post: .init(hash: "waiting", fid: 5, text: "Hidden"))]
        let rows = MemberPosts.candidates([row("wrong", fid: 5), story, row("reply", parent: "parent"), row("bad"),
                                          row("first"), row("waiting"), quote], fid: 4, kind: .posts)
        XCTAssertEqual(rows.map(\.hash), ["bad", "first", "waiting", "quote"])
        let (model, fake) = await setupNetwork()
        let json = String(decoding: try JSONEncoder().encode(rows), as: UTF8.self)
        fake.routes[path] = (200, #"{"posts":\#(json),"next":"more"}"#)
        let unsigned = try await model.memberPage(4, kind: .posts, cursor: nil)
        XCTAssertTrue(unsigned.posts.isEmpty)

        var tab = MemberPosts()
        let check = NetworkCheck(posts: ["bad"], unchecked: ["waiting"])
        tab.accept(.init(rows, next: "more", check: check), reset: true)
        XCTAssertTrue(tab.pending)
        XCTAssertNil(tab.next)
        XCTAssertEqual(tab.rows.map(\.hash), ["first", "quote"])
        XCTAssertNil(tab.rows.last?.embeds.first?.post)
        tab.accept(.init(rows, next: "more", check: NetworkCheck(posts: ["bad"])), reset: false)
        XCTAssertEqual(tab.rows.map(\.hash), ["first", "waiting", "quote"])
        XCTAssertEqual(tab.next, "more")
        tab.accept(.init([quote, row("last")], next: "more", check: .none), reset: false)
        XCTAssertEqual(tab.rows.map(\.hash), ["first", "waiting", "quote", "last"])
        XCTAssertNil(tab.next)
    }
}
