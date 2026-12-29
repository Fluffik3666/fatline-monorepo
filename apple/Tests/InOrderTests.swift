import XCTest
@testable import Fatline

/// Picked pictures are made ready a few at a time and handed back in the order picked.
@MainActor
final class InOrderTests: XCTestCase {
    func testResultsComeBackInOrderAFewAtATime() async {
        let running = Counter()
        // The first takes longest, so later ones finish first and wait their turn.
        let delays = [60, 10, 30, 5, 20, 1]
        var handed: [Int?] = []
        await InOrder.run(Array(delays.indices), atOnce: 3, load: { index -> Int? in
            running.started()
            try? await Task.sleep(for: .milliseconds(delays[index]))
            running.finished()
            return index == 4 ? nil : index
        }, each: { handed.append($0) })
        XCTAssertEqual(handed, [0, 1, 2, 3, nil, 5], "in the order picked, a picture that can't be read too")
        XCTAssertEqual(running.most, 3, "three at once, not one, and not all six")
    }

    func testCancellingStopsStartingMore() async {
        let running = Counter()
        let task = Task {
            await InOrder.run(Array(0..<10), atOnce: 2, load: { _ -> Int in
                running.started()
                try? await Task.sleep(for: .milliseconds(30))
                running.finished()
                return 0
            }, each: { _ in })
        }
        try? await Task.sleep(for: .milliseconds(10))
        task.cancel()
        await task.value
        XCTAssertLessThanOrEqual(running.total, 4, "the two running, and at most two started as they ended")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private var peak = 0
    private var count = 0
    var most: Int { lock.withLock { peak } }
    var total: Int { lock.withLock { count } }
    func started() { lock.withLock { now += 1; count += 1; peak = max(peak, now) } }
    func finished() { lock.withLock { now -= 1 } }
}
