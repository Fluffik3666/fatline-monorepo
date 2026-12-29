import XCTest
@testable import Fatline

final class BuildFeedTests: XCTestCase {
    private func feed(_ build: Int, link: String = "https://testflight.apple.com/join/SnTSSbrE") -> Data {
        Data(#"{"build": \#(build), "link": "\#(link)"}"#.utf8)
    }

    func testANewerBuildIsOffered() {
        XCTAssertEqual(BuildFeed.offer(feed(10), current: 9, announced: 0)?.build, 10)
    }

    func testTheSameOrAnOlderBuildIsnt() {
        XCTAssertNil(BuildFeed.offer(feed(9), current: 9, announced: 0))
        XCTAssertNil(BuildFeed.offer(feed(8), current: 9, announced: 0))
    }

    func testABuildIsOfferedOnce() {
        XCTAssertNil(BuildFeed.offer(feed(10), current: 9, announced: 10))
        XCTAssertEqual(BuildFeed.offer(feed(11), current: 9, announced: 10)?.build, 11)
    }

    /// Activity's Open TestFlight stays after the alert's one offer, until this iPhone runs the build.
    func testANewerBuildStaysAvailableAfterItsOffer() {
        XCTAssertEqual(BuildFeed.newer(feed(10), than: 9)?.build, 10)
        XCTAssertNil(BuildFeed.newer(feed(10), than: 10))
        XCTAssertNil(BuildFeed.newer(feed(10, link: "https://example.com/join/SnTSSbrE"), than: 9))
    }

    func testOnlyATestFlightLinkIsOffered() {
        XCTAssertNil(BuildFeed.offer(feed(10, link: "https://example.com/join/SnTSSbrE"), current: 9, announced: 0))
        XCTAssertNil(BuildFeed.offer(feed(10, link: "http://testflight.apple.com/join/SnTSSbrE"), current: 9, announced: 0))
        XCTAssertNil(BuildFeed.offer(Data("not json".utf8), current: 9, announced: 0))
    }

    /// Activity's pinned row counts the builds between this one and the newest, and shows from two.
    func testBuildsBehindCountsFromTheNewest() throws {
        let newest = try XCTUnwrap(BuildFeed.newer(feed(66), than: 63))
        XCTAssertEqual(BuildFeed.behind(newest, current: 63), 3)
        XCTAssertEqual(BuildFeed.behind(newest, current: 66), 0)
        XCTAssertEqual(BuildFeed.behind(newest, current: 70), 0)
        XCTAssertEqual(BuildFeed.behind(nil, current: 63), 0)
        XCTAssertEqual(BuildsBehind(newest: newest, current: 54, since: .now).count, 12)
        XCTAssertEqual(BuildFeed.pinsFrom, 2)
    }

    /// The alert asks only while the new build is the one ahead; from two behind, the pinned row asks.
    func testTheAlertAsksOnlyOneBuildBehind() throws {
        let offer = try XCTUnwrap(BuildFeed.offer(feed(66), current: 65, announced: 0))
        XCTAssertTrue(BuildFeed.alerts(offer, current: 65))
        XCTAssertFalse(BuildFeed.alerts(offer, current: 64))
        XCTAssertFalse(BuildFeed.alerts(offer, current: 54))
    }

    /// The build feed file has to stay readable by the app.
    func testTheSiteFileDecodes() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../site/public/ios/latest.json")
        guard let data = try? Data(contentsOf: file) else { throw XCTSkip("The site isn't next to apple/ in the public repo.") }
        XCTAssertNotNil(try? JSONDecoder().decode(BuildFeed.self, from: data))
    }
}
