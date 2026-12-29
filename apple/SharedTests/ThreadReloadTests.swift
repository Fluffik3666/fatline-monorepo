import XCTest
@testable import Fatline

/// A thread reads itself once after your own like or reply there, not again as the feed's read of
/// the same write changes `posts`; a feed read from after that reads it.
final class ThreadReloadTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    /// A like: the model reads the feed before the row's `liked` comes back, so that change comes while
    /// the like is still yours to read back.
    func testALikeReadsTheThreadOnce() {
        var reload = ThreadReload()
        XCTAssertTrue(reload.reloads(feedReadStarted: at(0)), "with nothing of yours going, the feed's change reads it")
        reload.wrote(at: at(1))
        XCTAssertFalse(reload.reloads(feedReadStarted: at(1.2)), "the feed's read after your like")
        XCTAssertTrue(reload.done(), "the like's own read goes")
        reload.read(at: at(1.6))
        XCTAssertFalse(reload.reloads(feedReadStarted: at(1.2)), "a late change from that same read")
        XCTAssertTrue(reload.reloads(feedReadStarted: at(61)), "the next poll's")
    }

    /// A reply: the thread reads itself as `post` returns, and the feed's read, started just after, can
    /// land once that's done.
    func testAReplyReadsTheThreadOnce() {
        var reload = ThreadReload()
        reload.wrote(at: at(1))
        XCTAssertTrue(reload.done())
        reload.read(at: at(2.5))
        XCTAssertFalse(reload.reloads(feedReadStarted: at(2.01)), "the feed's read the reply set off, landing after")
        XCTAssertTrue(reload.reloads(feedReadStarted: at(3)), "a feed read begun after the thread's read ended")
        XCTAssertTrue(reload.reloads(feedReadStarted: at(0.5)), "one from before the reply, never covered")
    }

    /// Quick like taps, or a like and a reply: only the last to be done reads, which is after all of them.
    func testARunOfWritesReadsOnceAfterTheLast() {
        var reload = ThreadReload()
        reload.wrote(at: at(1))
        reload.wrote(at: at(1.1))
        XCTAssertFalse(reload.done(), "the first tap's answer reads nothing")
        XCTAssertFalse(reload.reloads(feedReadStarted: at(1.5)))
        XCTAssertTrue(reload.done(), "the last one's reads")
        reload.read(at: at(2))
        XCTAssertEqual(reload.writes, 0)
        XCTAssertFalse(reload.reloads(feedReadStarted: at(1.05)), "covered from the first tap")
    }

    /// Another write while the read after one is under way: its own read still goes, after it.
    func testAWriteDuringTheReadGetsItsOwnRead() {
        var reload = ThreadReload()
        reload.wrote(at: at(1))
        XCTAssertTrue(reload.done())
        reload.wrote(at: at(1.5))
        reload.read(at: at(2))
        XCTAssertEqual(reload.writes, 1)
        XCTAssertFalse(reload.reloads(feedReadStarted: at(2.1)), "still yours to read back")
        XCTAssertTrue(reload.done(), "the second write reads after it")
        reload.read(at: at(3))
        XCTAssertEqual(reload.writes, 0)
    }

    /// A reply that didn't go reads nothing back and covers nothing.
    func testAFailedReplyCoversNothing() {
        var reload = ThreadReload()
        reload.wrote(at: at(1))
        reload.failed()
        XCTAssertEqual(reload.writes, 0)
        XCTAssertTrue(reload.reloads(feedReadStarted: at(1.5)))
    }
}
