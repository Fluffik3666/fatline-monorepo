import CryptoKit
import XCTest
@testable import Fatline

final class FeedPreparationTests: XCTestCase {
    private func thread(_ id: Int, likes: Int = 0, title: String = "Page") -> NetworkThread {
        let link = NetworkPost.Embed(type: "link", url: "https://example.com/\(id)", preview: .init(title: title))
        let post = NetworkPost(hash: "post-\(id)", fid: 1, time: 1, text: "Read https://example.com/\(id)",
                               mentions: [], parent: nil, embeds: [link], replies: 0, likes: likes, liked: likes > 0, deleted: false)
        return NetworkThread(post: post, replies: [], more: false)
    }

    @MainActor
    func testPreviewCardsExcludeOnlyLocalPostLinksAndInsecureURLs() {
        let membership = NetworkMembership(host: "pine.example", fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation,
                                           issued: 0, approval: "", status: .approved, token: "token", expires: .max)
        let server = FakeNetwork([FakeNetwork.Answer]())
        let model = NetworkModel(memberships: [membership], transport: server.transport)
        let hash = "0x" + String(repeating: "a", count: 40)
        let other = "https://oak.example/p/\(hash)"
        let article = "https://pine.example/article"
        var post = thread(1).post
        post.embeds = ["https://pine.example/p/\(hash)", other, article, "http://oak.example/"].map {
            NetworkPost.Embed(type: "link", url: $0, preview: .init(title: "Page"))
        }
        XCTAssertEqual(model.linkCards(for: post).map(\.url.absoluteString), [other, article])
        XCTAssertNil(model.quotedEmbed(of: post))
    }

    func testRefreshOnlyBuildsMissingRows() {
        let feed = (0..<50).map { thread($0) }
        let cached = NetworkModel.precomputeRows(threads: feed, host: "example.com", members: [])
        XCTAssertEqual(cached.count, 50)
        var changed = feed
        changed[0] = thread(0, likes: 1)
        func missing() -> Int {
            NetworkModel.precomputeRows(threads: changed, host: "example.com", members: [], cached: cached).count
        }
        XCTAssertEqual(missing(), 0)
        changed[1] = thread(1, title: "Updated preview")
        XCTAssertEqual(missing(), 1)
        changed.append(thread(50))
        XCTAssertEqual(missing(), 2)

        // Opt in to timing the same refresh with and without the prior page.
        guard ProcessInfo.processInfo.environment["FATLINE_BENCH_ROWS"] == "1" else { return }
        for warm in [false, true] {
            let start = ContinuousClock.now
            for _ in 0..<100 {
                _ = NetworkModel.precomputeRows(threads: changed, host: "example.com", members: [], cached: warm ? cached : .init())
            }
            print("Feed preparation warm=\(warm) duration=\(ContinuousClock.now - start)")
        }
    }
}
