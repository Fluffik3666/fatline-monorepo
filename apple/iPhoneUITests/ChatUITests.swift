import XCTest

/// Two people's encrypted chat through the real app and a real network, end to end. Run `npm run demo:phone` in
/// `network`, then pass the two `-FatlineJoin` values it prints, each with Cabin alone:
///
///     TEST_RUNNER_FATLINE_CHAT_FRANK="localhost:8787=…/frank-cabin.json"
///     TEST_RUNNER_FATLINE_CHAT_GINA="localhost:8787=…/gina-cabin.json"
final class ChatUITests: XCTestCase {
    private let words = "meet at the old bridge"

    @MainActor
    func testTwoPeopleChat() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let frank = environment["FATLINE_CHAT_FRANK"], let gina = environment["FATLINE_CHAT_GINA"] else {
            throw XCTSkip("Set the two TEST_RUNNER_ values above.")
        }
        continueAfterFailure = false
        // Frank's phone makes its key, which anyone writing to him needs.
        var app = open("chat-frank", joining: frank)
        XCTAssertTrue(app.buttons["new-chat"].waitForExistence(timeout: 20), app.debugDescription)
        snap("Empty")

        app = open("chat-gina", joining: gina)
        XCTAssertTrue(app.buttons["new-chat"].waitForExistence(timeout: 20))
        app.buttons["new-chat"].tap()
        let pick = app.buttons["new-chat-frank"]
        XCTAssertTrue(pick.waitForExistence(timeout: 10), app.debugDescription)
        pick.tap()
        snap("Picking")
        app.buttons["new-chat-start"].tap()
        say(words, in: app)
        snap("Sent")
        let ginas = safetyCode(app)

        // Back as Frank, with what his phone kept.
        app = open("chat-frank", joining: nil)
        let row = app.buttons.matching(identifier: "chat-row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), app.debugDescription)
        snap("Unread")
        row.tap()
        XCTAssertTrue(app.staticTexts[words].waitForExistence(timeout: 10), app.debugDescription)
        say("see you there", in: app)
        snap("Answered")
        XCTAssertEqual(safetyCode(app), ginas, "both phones show one code")
        app.buttons["safety-verify"].tap()
        snap("Verified")

        app = open("chat-gina", joining: nil)
        app.buttons.matching(identifier: "chat-row").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["see you there"].waitForExistence(timeout: 15), app.debugDescription)
        snap("Read")
    }

    /// The app as one person, on the Chat tab. `joining` starts them over.
    @MainActor private func open(_ profile: String, joining: String?) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        app.launchArguments = ["-FatlineProfile", profile] + (joining.map { ["-FatlineForgetNetworks", "YES", "-FatlineJoin", $0] } ?? [])
        app.launch()
        let chat = app.buttons["tab-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 30), app.debugDescription)
        // A one-time intro can come up over the tabs.
        let later = app.buttons["Not now"]
        if later.waitForExistence(timeout: 4) { later.tap() }
        chat.tap()
        return app
    }

    @MainActor private func say(_ text: String, in app: XCUIApplication) {
        let field = app.textFields["chat-field"].exists ? app.textFields["chat-field"] : app.textViews["chat-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        field.tap()
        field.typeText(text)
        app.buttons["chat-send"].tap()
        XCTAssertTrue(app.staticTexts[text].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Not sent. Tap to try again."].waitForExistence(timeout: 4), app.debugDescription)
    }

    @MainActor private func safetyCode(_ app: XCUIApplication) -> String {
        app.buttons["chat-safety"].tap()
        let code = app.descendants(matching: .any)["safety-code"]
        XCTAssertTrue(code.waitForExistence(timeout: 10), app.debugDescription)
        snap("Code")
        return code.label
    }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
