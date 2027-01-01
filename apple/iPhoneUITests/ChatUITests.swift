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

        // An event, which Gina answers, and messages that disappear.
        app.buttons["Done"].tap()
        app.buttons["chat-add"].tap()
        app.buttons["Event"].tap()
        let name = app.textFields["event-name"]
        XCTAssertTrue(name.waitForExistence(timeout: 5))
        name.tap()
        name.typeText("Dinner")
        app.buttons["event-send"].tap()
        XCTAssertTrue(app.buttons["event-yes"].waitForExistence(timeout: 10), app.debugDescription)
        springboardAllow()
        snap("Event")
        // A poll, voted in.
        app.buttons["chat-add"].tap()
        app.buttons["Poll"].tap()
        let question = app.textFields["poll-question"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.tap()
        question.typeText("Coffee or tea?")
        for (index, choice) in ["Coffee", "Tea"].enumerated() {
            app.textFields["poll-choice-\(index)"].tap()
            app.textFields["poll-choice-\(index)"].typeText(choice)
        }
        app.buttons["poll-send"].tap()
        XCTAssertTrue(app.buttons["poll-option-0"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["poll-option-0"].tap()
        XCTAssertTrue(app.staticTexts["1 voted"].waitForExistence(timeout: 5), app.debugDescription)
        snap("Poll")
        app.buttons["chat-details"].tap()
        XCTAssertTrue(app.navigationBars["Chat settings"].waitForExistence(timeout: 5))
        snap("Details")
        app.buttons["Done"].tap()

        app = open("chat-gina", joining: nil)
        app.buttons.matching(identifier: "chat-row").firstMatch.tap()
        XCTAssertTrue(app.staticTexts["see you there"].waitForExistence(timeout: 15), app.debugDescription)
        let maybe = app.buttons["event-maybe"]
        XCTAssertTrue(maybe.waitForExistence(timeout: 10), app.debugDescription)
        maybe.tap()
        springboardAllow()
        XCTAssertTrue(app.staticTexts["Maybe: you"].waitForExistence(timeout: 5), app.debugDescription)
        snap("Read")

        // A photo from the library the simulator comes with.
        app.buttons["chat-add"].tap()
        app.buttons["Photos"].tap()
        let photo = app.scrollViews.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        if photo.waitForExistence(timeout: 15) {
            // The picker is another process, which XCTest can see and not tap by element.
            photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            app.navigationBars.buttons["Add"].firstMatch.tap()
            XCTAssertTrue(app.buttons["chat-photo"].waitForExistence(timeout: 15), app.debugDescription)
            snap("Photo")
        } else { snap("No photos to pick") }

        // Backups, from Settings: a code to save, once.
        app = open("chat-gina", joining: nil, settings: true)
        app.buttons["network-settings-chats"].tap()
        XCTAssertTrue(app.buttons["backup-start"].waitForExistence(timeout: 5), app.debugDescription)
        snap("Chat settings")
        app.buttons["backup-start"].tap()
        XCTAssertTrue(app.buttons["recovery-saved"].waitForExistence(timeout: 15), app.debugDescription)
        snap("Recovery code")
        app.buttons["recovery-saved"].tap()
        XCTAssertTrue(app.buttons["Show recovery code"].waitForExistence(timeout: 5))
    }

    /// The app as one person, on the Chat tab. `joining` starts them over.
    @MainActor private func open(_ profile: String, joining: String?, settings: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        app.launchArguments = ["-FatlineProfile", profile] + (joining.map { ["-FatlineForgetNetworks", "YES", "-FatlineJoin", $0] } ?? [])
        app.launch()
        let chat = app.buttons["tab-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 30), app.debugDescription)
        // A one-time intro can come up over the tabs.
        let later = app.buttons["Not now"]
        if later.waitForExistence(timeout: 4) { later.tap() }
        if settings {
            app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS 'Networks, Members and Settings'")).firstMatch.tap()
            let row = app.buttons["settings"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.tap()
            XCTAssertTrue(app.buttons["network-settings-chats"].waitForExistence(timeout: 5), app.debugDescription)
        } else { chat.tap() }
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

    /// The system asks about notifications the first time someone's going to something.
    @MainActor private func springboardAllow() {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    @MainActor private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
