import XCTest
@testable import Fatline

/// A post's mentions, split out of its text the way a network stores them.
final class CastMentionsTests: XCTestCase {
    private let handles: [String: UInt64] = ["ada": 3, "v": 5650, "cleo.eth": 5650, "a-b": 9]

    private func mentions(_ draft: String) -> CastMentions { CastMentions(draft: draft, handles: handles) }

    func testAMentionLeavesTheTextAndKeepsItsPlace() {
        let found = mentions("Hi @ada and @cleo.eth!")
        XCTAssertEqual(found.text, "Hi  and !")
        XCTAssertEqual(found.fids, [3, 5650])
        XCTAssertEqual(found.positions, [3, 8])
    }

    func testPositionsCountBytesNotCharacters() {
        let found = mentions("Café ☕️ @ADA")
        XCTAssertEqual(found.text, "Café ☕️ ")
        XCTAssertEqual(found.fids, [3])
        XCTAssertEqual(found.positions, [UInt32("Café ☕️ ".utf8.count)])
    }

    func testPunctuationAfterANameStaysInTheText() {
        XCTAssertEqual(mentions("Thanks @ada.").text, "Thanks .")
        XCTAssertEqual(mentions("(@ada)").text, "()")
        XCTAssertEqual(mentions("@a-b- yes").text, "- yes")
        XCTAssertEqual(mentions("@ada's").fids, [3])
    }

    func testOnlyKnownWholeNamesAreMentions() {
        for draft in ["Hi @nobody", "mail me@ada", "@adax", "@ada.eth", "@ ada", "ada", "@"] {
            let found = mentions(draft)
            XCTAssertEqual(found.text, draft, draft)
            XCTAssertEqual(found.fids, [], draft)
        }
    }

    func testOnlySoManyMentionsAreMade() {
        let found = mentions(Array(repeating: "@ada", count: 12).joined(separator: " "))
        XCTAssertEqual(found.fids.count, 10)
        XCTAssertTrue(found.text.hasSuffix(" @ada @ada"))
    }
}
