import XCTest
@testable import Fatline

/// Diagnostics go only when the member shares them and the network keeps them.
final class DiagnosticsTests: XCTestCase {
    func testGoOnlyWhenTheMemberSharesAndTheNetworkKeepsThem() {
        var membership = NetworkMembership.testMember("pine.example")
        XCTAssertFalse(Diagnostics.go(to: membership, shares: true), "the network hasn't said it keeps them")
        membership.diagnostics = true
        XCTAssertTrue(Diagnostics.go(to: membership, shares: true))
        XCTAssertFalse(Diagnostics.go(to: membership, shares: false))
    }

    func testAreOffUntilTurnedOn() {
        UserDefaults.standard.removeObject(forKey: Diagnostics.key)
        XCTAssertFalse(Diagnostics.shares)
    }

    /// iOS reports up to a day at once, so a report that began before the switch went on isn't used.
    func testReportsFromBeforeItWasTurnedOnAreLeftAlone() {
        defer { Diagnostics.shares = false }
        Diagnostics.shares = false
        XCTAssertFalse(Diagnostics.covers(Date()), "not shared")
        Diagnostics.shares = true
        XCTAssertFalse(Diagnostics.covers(Date(timeIntervalSinceNow: -3600)))
        XCTAssertTrue(Diagnostics.covers(Date(timeIntervalSinceNow: 1)))
    }

    func testStacksCanOutliveAReset() throws {
        let metrics = PerfMetrics()
        let tree = Data(#"{"callStacks":[{"threadAttributed":true,"callStackRootFrames":[{"binaryName":"Fatline","binaryUUID":"70B89F27-1634-3580-A695-57CDB41D7743","offsetIntoBinaryTextSegment":4096}]}]}"#.utf8)
        metrics.add(try XCTUnwrap(PerfStack(kind: .crash, ms: 0, tree: tree)))
        metrics.reset(keepingStacks: true)
        XCTAssertEqual(metrics.takeStacks().count, 1)
        metrics.add(try XCTUnwrap(PerfStack(kind: .crash, ms: 0, tree: tree)))
        metrics.reset()
        XCTAssertTrue(metrics.takeStacks().isEmpty)
    }

    func testAMembershipSavedBeforeThemStillReads() throws {
        let saved = try JSONEncoder().encode(NetworkMembership.testMember("pine.example"))
        XCTAssertNil(try JSONDecoder().decode(NetworkMembership.self, from: saved).diagnostics)
    }
}
