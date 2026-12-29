import XCTest
@testable import Fatline

final class PreparedRowsTests: XCTestCase {
    func testOnlyDisplayChangesInvalidateRowsWithTheSamePostID() {
        func thread(_ text: String = "Read", title: String = "Page", likes: Int = 0) -> NetworkThread {
            let link = NetworkPost.Embed(type: "link", url: "https://example.com", preview: .init(title: title))
            let post = NetworkPost(hash: "post", fid: 1, time: 1, text: text, mentions: [], parent: nil,
                                   embeds: [link], replies: 0, likes: likes, liked: likes > 0, deleted: false)
            return NetworkThread(post: post, replies: [], more: false)
        }
        let cached = NetworkModel.precomputeRows(threads: [thread()], host: "example.com", members: [])
        let page = [thread(likes: 1), thread(title: "Changed"), thread("Different"), thread(title: "Changed")]
        let updated = NetworkModel.precomputeRows(threads: page, host: "example.com", memberIndex: [:], cached: cached)
        XCTAssertEqual(updated.count, 2)
        XCTAssertEqual(NetworkModel.precomputeRows(threads: [thread(likes: 2)], host: "example.com",
                                                  memberIndex: [:], cached: cached).count, 0)
    }
}
