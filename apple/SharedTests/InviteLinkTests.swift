import XCTest
@testable import Fatline

/// Links to an invite: the invite page's `fatline://join` button, the invite's own address, and the
/// same pasted into Add Network; and who an invite is for, as the admin types it.
final class InviteLinkTests: XCTestCase {
    func testTheInvitesOwnAddress() throws {
        let link = try XCTUnwrap(InviteLink(URL(string: "https://social.example.com/i/7KQ4M2XHPR")!))
        XCTAssertEqual(link.host, "social.example.com")
        XCTAssertEqual(link.code, "7KQ4M2XHPR")
        XCTAssertEqual(link.typed, "7KQ4M2XHPR@social.example.com")
        XCTAssertEqual(InviteLink(URL(string: "https://Club.Example:8443/i/CABIN-01")!)?.host, "club.example:8443")
    }

    func testThePagesButton() throws {
        let link = try XCTUnwrap(InviteLink(URL(string: "fatline://join?network=club.example%3A8443&invite=CABIN-01")!))
        XCTAssertEqual(link.host, "club.example:8443")
        XCTAssertEqual(link.code, "CABIN-01")
    }

    func testAnythingElseIsntAnInvite() {
        let bad = [
            "https://social.example.com/i/",
            "https://social.example.com/i/CODE/more",
            "https://social.example.com/p/CODE",
            "https://social.example.com/i/CODE?x=1",
            "https://social.example.com/i/CODE#x",
            "https://social.example.com/i/BAD%20CODE",
            "https://social.example.com/i/\(String(repeating: "A", count: 129))",
            "ftp://social.example.com/i/CODE",
            "fatline://join?network=social.example.com",
            "fatline://join?invite=CODE",
            "fatline://open?network=social.example.com&invite=CODE",
            "fatline://join?network=social.example.com/evil&invite=CODE",
            "fatline://join?network=user@social.example.com&invite=CODE",
        ]
        for text in bad { XCTAssertNil(InviteLink(URL(string: text)!), text) }
    }

    @MainActor
    func testAddNetworkTakesAPastedLink() {
        XCTAssertTrue(NetworkModel.parse("  https://social.example.com/i/7KQ4M2XHPR ") == ("social.example.com", "7KQ4M2XHPR"))
        XCTAssertTrue(NetworkModel.parse("7KQ4M2XHPR@social.example.com") == ("social.example.com", "7KQ4M2XHPR"))
        XCTAssertTrue(NetworkModel.parse("social.example.com") == ("social.example.com", nil))
        XCTAssertTrue(NetworkModel.parse("BAD CODE@social.example.com") == (nil, nil))
    }

    func testAnInvitesLinkIsMadeFromTheNetworksAddress() {
        let invite = NetworkAdminInvite(code: "CABIN-01", usesLeft: 1, expires: 2_000_000_000, revoked: nil, note: nil)
        XCTAssertEqual(invite.link(host: "social.example.com").absoluteString, "https://social.example.com/i/CABIN-01")
        XCTAssertTrue(invite.isOpen(at: 1_900_000_000))
        XCTAssertFalse(invite.isOpen(at: 2_000_000_000), "expired")
        let used = NetworkAdminInvite(code: "CABIN-02", usesLeft: 0, expires: nil, revoked: nil, note: "Jordan")
        XCTAssertFalse(used.isOpen(at: 0))
    }
}
