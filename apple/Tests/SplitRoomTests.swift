import XCTest
@testable import Fatline

/// When iPhone Duo shows the feed beside a post. Sizes as iOS 27.2 reports them.
final class SplitRoomTests: XCTestCase {
    func testDuoOpenSplitsWithTheKeyboardDownOrUp() {
        XCTAssertTrue(NetworkHome.roomForSplit(CGSize(width: 867, height: 635), bottomInset: 34))
        XCTAssertTrue(NetworkHome.roomForSplit(CGSize(width: 867, height: 405), bottomInset: 264))
    }

    func testTallOrShortScreensDoNotSplit() {
        // Duo open and held upright, keyboard down and up: never wider than tall.
        XCTAssertFalse(NetworkHome.roomForSplit(CGSize(width: 669, height: 917), bottomInset: 34))
        XCTAssertFalse(NetworkHome.roomForSplit(CGSize(width: 669, height: 610), bottomInset: 341))
        // A large iPhone on its side.
        XCTAssertFalse(NetworkHome.roomForSplit(CGSize(width: 832, height: 419), bottomInset: 21))
    }
}
