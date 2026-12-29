import Observation
import XCTest
@testable import Fatline

/// A screen holding a reply field reads only whether it's empty or @feedback, so typing
/// tells it nothing until one of those changes; the field, reading the text, hears every keystroke.
@MainActor
final class ReplyTextTests: XCTestCase {
    /// How many times a reader of `read` is told of a change while `type` runs.
    private func told(_ reply: ReplyText, reading read: @escaping (ReplyText) -> Void, typing texts: [String]) -> Int {
        final class Heard: @unchecked Sendable { var it = false }
        var count = 0
        for text in texts {
            let heard = Heard()
            withObservationTracking { read(reply) } onChange: { heard.it = true }
            reply.text = text
            if heard.it { count += 1 }
        }
        return count
    }

    func testTheScreenIsToldOnlyWhenEmptyOrFeedbackChanges() {
        let reply = ReplyText()
        let typed = ["S", "So", "Sou", "Soup", "Soup?", "", "@", "@feedback", "@feedback ", "@feedback hi"]
        let screen = told(reply, reading: { _ = $0.isEmpty; _ = $0.isFeedback }, typing: typed)
        // Empty to "S", "Soup?" to empty, empty to "@", "@" to "@feedback".
        XCTAssertEqual(screen, 4)
        XCTAssertTrue(reply.isFeedback)
        XCTAssertFalse(reply.isEmpty)
    }

    func testTheFieldIsToldOfEveryKeystroke() {
        let reply = ReplyText()
        let typed = ["S", "So", "Sou", "Soup"]
        XCTAssertEqual(told(reply, reading: { _ = $0.text }, typing: typed), typed.count)
    }

    func testStartingWithText() {
        let reply = ReplyText("@feedback the badge")
        XCTAssertFalse(reply.isEmpty)
        XCTAssertTrue(reply.isFeedback)
        XCTAssertTrue(ReplyText().isEmpty)
    }
}
