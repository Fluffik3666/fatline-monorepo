import XCTest
@testable import Fatline

/// N12: keys kept in a row go to UserDefaults together, not one whole-list write each.
final class CheckedKeysWriteTests: XCTestCase {
    private let key = "networkCheckedKeysTest" + UUID().uuidString.replacingOccurrences(of: "-", with: "")

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: key)
    }

    func testKeysKeptInARowAreWrittenTogetherAndReadBack() {
        let kept = NetworkCheckedKeys(defaultsKey: key)
        let watcher = DefaultsWriteWatcher(key: key)
        for index in 0..<50 { kept.keep("key-\(index)", fid: UInt64(100 + index)) }
        kept.finishWrites()
        XCTAssertLessThanOrEqual(watcher.writes, 2, "one write, or two if the first ran mid-way, not 50")
        XCTAssertGreaterThanOrEqual(watcher.writes, 1)
        XCTAssertEqual(kept.fid("key-7"), 107, "kept in memory at once")
        let next = NetworkCheckedKeys(defaultsKey: key)
        XCTAssertEqual(next.fid("key-49"), 149, "the next launch reads every one")
    }

    func testAKeyKeptAgainWritesNothing() {
        let kept = NetworkCheckedKeys(defaultsKey: key)
        kept.keep("key-1", fid: 3)
        kept.finishWrites()
        let watcher = DefaultsWriteWatcher(key: key)
        kept.keep("key-1", fid: 3)
        kept.finishWrites()
        XCTAssertEqual(watcher.writes, 0)
    }
}

/// Counts writes to one key of the standard defaults, by key-value observing.
private final class DefaultsWriteWatcher: NSObject {
    private let key: String
    private let lock = NSLock()
    private var count = 0
    var writes: Int { lock.withLock { count } }

    init(key: String) {
        self.key = key
        super.init()
        UserDefaults.standard.addObserver(self, forKeyPath: key, options: [.new], context: nil)
    }

    deinit { UserDefaults.standard.removeObserver(self, forKeyPath: key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        lock.withLock { count += 1 }
    }
}
