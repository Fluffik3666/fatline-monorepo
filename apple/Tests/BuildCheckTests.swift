import XCTest
@testable import Fatline

/// Activity's pinned update row and its one on Activity's count, from a Debug build's `-FatlineNewerBuild`,
/// which stands in for the feed.
@MainActor
final class BuildCheckTests: XCTestCase {
    private let keys = ["FatlineNewerBuild", "pinnedBuildSeen", "newestBuildRead", "newestBuildReadAt"]

    override func setUp() { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }
    override func tearDown() { keys.forEach { UserDefaults.standard.removeObject(forKey: $0) } }

    private func check(ahead: Int) -> BuildCheck {
        let current = BuildCheck().current
        UserDefaults.standard.set(current + ahead, forKey: "FatlineNewerBuild")
        return BuildCheck(testFlight: URL(string: "https://testflight.apple.com/join/example"))
    }

    func testABuildWithNoTestFlightLinkOffersNothing() {
        UserDefaults.standard.set(BuildCheck().current + 99, forKey: "FatlineNewerBuild")
        let builds = BuildCheck(testFlight: nil)
        XCTAssertNil(builds.available)
        XCTAssertNil(builds.pinned)
    }

    func testOneBuildBehindPinsNothing() {
        let builds = check(ahead: 1)
        XCTAssertNotNil(builds.available)
        XCTAssertNil(builds.pinned)
        XCTAssertEqual(builds.activityCount, 0)
    }

    func testTwoBehindPinsTheRowAndCountsOneUntilActivityShowsIt() throws {
        let builds = check(ahead: 3)
        XCTAssertEqual(try XCTUnwrap(builds.pinned).count, 3)
        XCTAssertEqual(builds.activityCount, 1)
        builds.activitySeen()
        XCTAssertEqual(builds.activityCount, 0)
        XCTAssertNotNil(builds.pinned, "the row stays until the update")
        // Seen across launches, until a newer build comes.
        XCTAssertEqual(check(ahead: 3).activityCount, 0)
        XCTAssertEqual(check(ahead: 4).activityCount, 1)
    }

    func testTheRowsTimeIsWhenThisBuildWasFirstRead() throws {
        let first = try XCTUnwrap(check(ahead: 2).pinned).since
        XCTAssertEqual(try XCTUnwrap(check(ahead: 2).pinned).since, first)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(check(ahead: 3).pinned).since, first)
    }
}
