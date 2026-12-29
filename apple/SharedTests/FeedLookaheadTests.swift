import XCTest
@testable import Fatline

@MainActor
final class FeedLookaheadTests: XCTestCase {
    func testOneScanPerBurstAndNoRestartOfAnOverlappingDownload() async {
        let a = URL(string: "https://example.com/a")!
        let b = URL(string: "https://example.com/b")!
        let started = expectation(description: "first download")
        let moved = expectation(description: "new window")
        let finished = expectation(description: "second download")
        var resume: CheckedContinuation<Void, Never>?
        var loads: [URL] = []
        let ahead = FeedLookahead { picture in
            loads.append(picture.url)
            if loads.count == 1 {
                await withCheckedContinuation { resume = $0; started.fulfill() }
                XCTAssertFalse(Task.isCancelled)
            } else {
                finished.fulfill()
            }
        }
        for _ in 0..<20 {
            ahead.schedule { XCTFail("scanned a superseded window"); return [] }
        }
        ahead.schedule { [(a, 128)] }
        await fulfillment(of: [started], timeout: 5)
        ahead.schedule { moved.fulfill(); return [(a, 128), (b, 128)] }
        await fulfillment(of: [moved], timeout: 5)
        resume?.resume()
        await fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(loads, [a, b])
        ahead.cancel()
    }

    func testSwitchCancelsOutstandingAndPendingWork() async {
        let started = expectation(description: "started")
        let stopped = expectation(description: "stopped")
        let ahead = FeedLookahead { _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { stopped.fulfill() }
        }
        ahead.schedule { [(URL(string: "https://example.com/a")!, 128)] }
        await fulfillment(of: [started], timeout: 5)
        ahead.schedule { XCTFail("scanned after switching"); return [] }
        ahead.cancel()
        await fulfillment(of: [stopped], timeout: 5)
    }
}
