import XCTest
@testable import Fatline

/// The drawer's and the Members screen's order: the most recently active first, you among them, and
/// those who haven't done anything yet last, by username.
final class RosterTests: XCTestCase {
    private func member(_ fid: UInt64, _ username: String, active: Int64?) -> NetworkMember {
        NetworkMember(fid: fid, username: username, displayName: "", bio: "", role: "member", joined: Int64(fid), muted: false, active: active)
    }

    func testMostRecentFirstThenNeverByUsername() {
        let members = [
            member(1, "ada", active: 100), member(2, "zoe", active: nil), member(3, "bea", active: 300),
            member(4, "cy", active: nil), member(5, "dev", active: 300), member(6, "eli", active: 200),
        ]
        XCTAssertEqual(members.roster().map(\.username), ["bea", "dev", "eli", "ada", "cy", "zoe"])
    }

    func testDecodesActiveAndItsAbsence() throws {
        let json = #"[{"fid":1,"username":"ada","displayName":"","bio":"","role":"member","joined":1,"muted":false,"active":1766000000},"#
            + #"{"fid":2,"username":"bea","displayName":"","bio":"","role":"member","joined":2,"muted":false}]"#
        let members = try JSONDecoder().decode([NetworkMember].self, from: Data(json.utf8))
        XCTAssertEqual(members.map(\.active), [1_766_000_000, nil])
    }

    func testLastActiveReadsAsTheFeedsTime() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(member(1, "ada", active: 9_970).lastActive(at: now), "Now")
        XCTAssertEqual(member(1, "ada", active: 10_000 - 7_200).lastActive(at: now), "2h")
        XCTAssertNil(member(1, "ada", active: nil).lastActive(at: now))
    }
}
