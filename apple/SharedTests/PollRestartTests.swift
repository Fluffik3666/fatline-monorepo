import XCTest
@testable import Fatline

/// A poll restarted by a blip of `.inactive` doesn't read again seconds after it did.
@MainActor
final class PollRestartTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testTheFirstStartChecksAtOnce() {
        XCTAssertEqual(PollRestart().firstWait("pine", now: start, interval: 60), 0)
    }

    func testABlipWaitsOutTheRestOfTheMinute() {
        let restart = PollRestart()
        restart.checked("pine", at: start)
        XCTAssertEqual(restart.firstWait("pine", now: start + 2, interval: 60), 58)
        XCTAssertEqual(restart.firstWait("pine", now: start + 75, interval: 60), 0, "a minute on, it's due")
    }

    func testComingBackFromTheBackgroundChecksAtOnce() {
        let restart = PollRestart()
        restart.checked("pine", at: start)
        restart.wentToBackground()
        XCTAssertEqual(restart.firstWait("pine", now: start + 2, interval: 60), 0)
        XCTAssertEqual(restart.firstWait("pine", now: start + 3, interval: 60), 57, "only the first start after it")
    }

    func testAnotherKeyChecksAtOnce() {
        let restart = PollRestart()
        restart.checked("pine", at: start)
        XCTAssertEqual(restart.firstWait("oak", now: start + 2, interval: 60), 0, "another network, or the first touch after a while")
    }

    func testAClockThatWentBackWaitsNoMoreThanTheInterval() {
        let restart = PollRestart()
        restart.checked("pine", at: start)
        XCTAssertEqual(restart.firstWait("pine", now: start - 600, interval: 60), 60)
    }

    func testTheOpenRoomsOwnReadCountsAsClosingItRestartsTheBar() {
        let restart = PollRestart()
        restart.checked("pine", at: start)
        XCTAssertEqual(restart.firstWait("pine", now: start + 600, interval: 30, lastRead: start + 590), 20)
        XCTAssertEqual(restart.firstWait("pine", now: start + 600, interval: 30, lastRead: nil), 0)
    }
}

/// #23: a live Lobby socket whose ping went unanswered is given up on, so the room opens another.
final class LobbyPongsTests: XCTestCase {
    func testAPingWithoutItsPongEndsTheSocket() {
        let pongs = LobbyPongs()
        XCTAssertTrue(pongs.answered(0), "nothing sent yet")
        XCTAssertFalse(pongs.answered(1))
        pongs.heard()
        XCTAssertTrue(pongs.answered(1))
        XCTAssertFalse(pongs.answered(2))
    }
}
