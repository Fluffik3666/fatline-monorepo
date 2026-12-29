import XCTest
@testable import Fatline

@MainActor final class LibraryTests: XCTestCase {
    func testSavedOrderUndoAndScope() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = NetworkBookmarks(defaults: defaults)
        func member(_ host: String, _ fid: UInt64) -> NetworkMembership {
            NetworkMembership(host: host, fid: fid, key: Data(), issued: 0, approval: "", status: .approved)
        }
        list.select(member("pine.example", 1))
        list.toggle("one")
        let stale = try XCTUnwrap(list.change?.id)
        list.toggle("two")
        list.undo(stale)
        XCTAssertEqual(list.hashes, ["two", "one"])
        list.toggle("one")
        XCTAssertEqual(list.hashes, ["two"])
        list.undo(try XCTUnwrap(list.change?.id))
        list.select(member("pine.example", 2))
        XCTAssertTrue(list.hashes.isEmpty)
        list.select(member("elm.example", 1))
        XCTAssertTrue(list.hashes.isEmpty)
        let restored = NetworkBookmarks(defaults: defaults)
        restored.select(member("pine.example", 1))
        XCTAssertEqual(restored.hashes, ["two", "one"])
        restored.forget("pine.example")
        restored.select(member("pine.example", 1))
        XCTAssertTrue(restored.hashes.isEmpty)
    }

    func testRecentSearchesAreKeptPerMemberAndForgotten() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func member(_ host: String, _ fid: UInt64) -> NetworkMembership {
            NetworkMembership(host: host, fid: fid, key: Data(), issued: 0, approval: "", status: .approved)
        }
        let list = NetworkBookmarks(defaults: defaults)
        list.remember(search: "before anyone")
        XCTAssertTrue(list.searches.isEmpty)
        list.select(member("pine.example", 1))
        for term in ["bikes", "lobby", " Bikes ", "", "one", "two", "three", "four"] { list.remember(search: term) }
        XCTAssertEqual(list.searches, ["four", "three", "two", "one", "Bikes"])
        list.forget(search: "two")
        XCTAssertEqual(list.searches, ["four", "three", "one", "Bikes"])
        list.select(member("pine.example", 2))
        XCTAssertTrue(list.searches.isEmpty)
        let restored = NetworkBookmarks(defaults: defaults)
        restored.select(member("pine.example", 1))
        XCTAssertEqual(restored.searches, ["four", "three", "one", "Bikes"])
        restored.forget("pine.example")
        restored.select(member("pine.example", 1))
        XCTAssertTrue(restored.searches.isEmpty)
    }

    func testFiltersAreTheFieldsTokens() {
        var filters = PostFilters()
        XCTAssertTrue(filters.isEmpty)
        filters.text = "  "
        XCTAssertTrue(filters.isEmpty)
        filters.tokens = [.saved, .author(7), .media]
        XCTAssertEqual(filters.author, 7)
        XCTAssertTrue(filters.media && filters.saved)
        XCTAssertEqual(filters.tokens, [.author(7), .media, .saved])
        XCTAssertFalse(filters.isEmpty)
        filters.tokens.removeAll { $0 == .media }
        XCTAssertFalse(filters.media)
        filters.tokens = [.author(7), .author(9)]
        XCTAssertEqual(filters.author, 9)
        filters.tokens = []
        XCTAssertTrue(filters.isEmpty)
    }

    func testMotionIsBoundToThisNetworkAndPicture() throws {
        let base = "https://pine.example/media/123/"
        var image = NetworkPost.Embed(type: "image", url: "https://pine.example/m/123",
                                      src: base + "poster", full: base + "original",
                                      loop: .init(url: base + "loop", bytes: 100))
        func motion() -> FeedCast.Motion? { FeedCast.Motion(image, host: "pine.example") }
        XCTAssertEqual(motion()?.bytes, 100)
        image.loop?.url = "https://elm.example/media/123/loop"
        XCTAssertNil(motion())
        image.loop?.url = "https://pine.example/media/456/loop"
        XCTAssertNil(motion())
        image.loop?.url = nil
        XCTAssertEqual(motion()?.original.absoluteString, base + "original")
        image.loop = .init(bytes: -1)
        XCTAssertNil(motion())
    }
}
