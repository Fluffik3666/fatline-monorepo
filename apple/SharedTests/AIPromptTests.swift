import XCTest
@testable import Fatline

/// "Open in…" hands a post's words to an AI app's new chat as its prompt.
final class AIPromptTests: XCTestCase {
    private func prompt(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "q" }?.value
    }

    func testEachAppsNewChat() {
        XCTAssertEqual(AIPrompt.url(.claude, text: "hi").absoluteString, "https://claude.ai/new?q=hi")
        XCTAssertEqual(AIPrompt.url(.chatgpt, text: "hi").absoluteString, "https://chatgpt.com/?q=hi")
        XCTAssertEqual(AIPrompt.url(.grok, text: "hi").absoluteString, "https://grok.com/?q=hi")
    }

    /// What would end or split the query is escaped, so the whole post arrives as one prompt.
    func testTheWholePostArrives() {
        let text = "Is A&B = C? 50% off #today + tax\nSecond line, café 🎉"
        for app in AIApp.allCases {
            let url = AIPrompt.url(app, text: text)
            XCTAssertEqual(prompt(url), text, app.title)
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count, 1)
            XCTAssertNil(url.fragment)
        }
    }

    func testALongPostIsCut() {
        let text = String(repeating: "é", count: AIPrompt.maxCharacters + 500)
        XCTAssertEqual(prompt(AIPrompt.url(.claude, text: text))?.count, AIPrompt.maxCharacters)
    }

    /// Only posts with words, and never on a network that keeps posts out of screenshots.
    func testWhenItsOffered() {
        XCTAssertTrue(AIPrompt.offers(text: "hi", rule: .allowed))
        XCTAssertTrue(AIPrompt.offers(text: "hi", rule: .names))
        XCTAssertFalse(AIPrompt.offers(text: "hi", rule: .posts))
        XCTAssertFalse(AIPrompt.offers(text: "", rule: .allowed))
    }
}
