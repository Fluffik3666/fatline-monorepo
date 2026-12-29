import XCTest
@testable import Fatline

/// Links to a post: the page's `fatline://open` button and the post's own address.
final class PostLinkTests: XCTestCase {
    private let postHash = "0x" + String(repeating: "ab", count: 20)

    func testABuildsOwnSchemeReadsAsFatlines() throws {
        let own = try XCTUnwrap(URL(string: "fatline-dev://open?network=pine.example&post=0x1"))
        XCTAssertEqual(OwnScheme.plain(own, own: "fatline-dev").absoluteString, "fatline://open?network=pine.example&post=0x1")
        for other in ["https://pine.example/p/0x1", "fatline://open?network=pine.example"] {
            let url = try XCTUnwrap(URL(string: other))
            XCTAssertEqual(OwnScheme.plain(url, own: "fatline-dev"), url)
        }
    }

    func testThePagesButton() throws {
        let link = try XCTUnwrap(PostLink(URL(string: "fatline://open?network=social.example.com&post=\(postHash)")!))
        XCTAssertEqual(link.host, "social.example.com")
        XCTAssertEqual(link.hash, postHash)
    }

    func testThePostsOwnAddress() throws {
        let link = try XCTUnwrap(PostLink(URL(string: "https://social.example.com/p/\(postHash)")!))
        XCTAssertEqual(link.host, "social.example.com")
        XCTAssertEqual(link.hash, postHash)
        XCTAssertEqual(PostLink(URL(string: "https://Club.Example:8443/p/\(postHash.uppercased().replacingOccurrences(of: "0X", with: "0x"))")!)?.host, "club.example:8443")
    }

    func testAnEncodedAddressInTheButton() {
        XCTAssertEqual(PostLink(URL(string: "fatline://open?network=club.example%3A8443&post=\(postHash)")!)?.host, "club.example:8443")
    }

    func testAnythingElseIsntALink() {
        let bad = [
            "fatline://open?network=social.example.com",
            "fatline://open?post=\(postHash)",
            "fatline://elsewhere?network=social.example.com&post=\(postHash)",
            "fatline://open?network=social.example.com&post=0x1234",
            "fatline://open?network=social.example.com/evil&post=\(postHash)",
            "fatline://open?network=user@social.example.com&post=\(postHash)",
            "https://social.example.com/p/\(postHash)/more",
            "https://social.example.com/q/\(postHash)",
            "https://social.example.com/p/",
            "ftp://social.example.com/p/\(postHash)",
            "https://social.example.com/p/0x\(String(repeating: "zz", count: 20))",
        ]
        for text in bad { XCTAssertNil(PostLink(URL(string: text)!), text) }
    }

    func testPlainHTTPOnlyForThisMachine() {
        XCTAssertNil(PostLink(URL(string: "http://social.example.com/p/\(postHash)")!))
        #if DEBUG
        XCTAssertEqual(PostLink(URL(string: "fatline://open?network=localhost:8787&post=\(postHash)")!)?.host, "localhost:8787")
        #endif
    }
}
