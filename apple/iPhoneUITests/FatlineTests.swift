import UIKit
import XCTest

final class FatlineTests: XCTestCase {
    #if targetEnvironment(simulator)
    /// A row covered by the keyboard still shows through the glass. It must leave the hierarchy.
    @MainActor
    func testLobbyKeyboardReplacesTabs() throws {
        try XCTSkipUnless(_isDebugAssertConfiguration())
        let app = XCUIApplication()
        app.launchArguments = ["-FatlineProfile", "perf-saved-home", "-FatlineSeedHome", "YES",
                               "-FatlineSeedLobby", "YES"]
        app.launch()
        let chat = app.buttons["tab-chat"]
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        chat.tap()
        let field = app.textFields["network-lobby-text"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        // A simulator can expose an offscreen keyboard before it slides into view.
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 4))
        if !keyboard.frame.intersects(app.frame) { field.tap() }
        XCTAssertTrue(keyboard.frame.intersects(app.frame))
        XCTAssertTrue(chat.waitForNonExistence(timeout: 3))
        XCTAssertTrue(field.isHittable)

        // Send shows only with something to send.
        let send = app.buttons["network-lobby-send"]
        XCTAssertFalse(send.exists)
        field.typeText("Test this")
        XCTAssertTrue(send.waitForExistence(timeout: 2))

        // A light swipe down on the lines puts the keyboard away and keeps what's typed.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.01, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 40)))
        XCTAssertTrue(chat.waitForExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "Test this")
        XCTAssertTrue(send.exists)

        // So does the X, which shows only while typing.
        let close = app.buttons["network-lobby-hide-keyboard"]
        XCTAssertTrue(close.waitForNonExistence(timeout: 2))
        field.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 3))
        close.tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "Test this")
    }

    /// Tapping Home while on it goes to the top, from a little way down and from far down, tapped twice, and
    /// with a thumb that rolls as it taps. Sliding
    /// to another tab still goes there.
    @MainActor
    func testTappingHomeScrollsToTheTop() throws {
        try XCTSkipUnless(_isDebugAssertConfiguration())
        let app = XCUIApplication()
        app.launchArguments = ["-FatlineProfile", "perf-saved-home", "-FatlineSeedHome", "YES"]
        app.launch()
        let home = app.buttons["tab-home"]
        XCTAssertTrue(home.waitForExistence(timeout: 8))
        let first = app.staticTexts["Saved Home benchmark"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 4))
        let top = first.frame.minY
        let middle = home.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let taps: [(name: String, swipes: Int, tap: () -> Void)] = [
            ("a tap", 1, { home.tap() }),
            ("a tap from far down", 5, { home.tap() }),
            ("a double tap", 2, { home.doubleTap() }),
            ("a rolling thumb", 2, { middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 14, dy: 0))) }),
        ]
        for (name, swipes, tap) in taps {
            for _ in 0..<swipes { app.swipeUp(velocity: .fast) }
            XCTAssertFalse(first.exists && first.isHittable, "scrolled away before \(name)")
            tap()
            XCTAssertTrue(first.waitForExistence(timeout: 4), "back after \(name)")
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in MainActor.assumeIsolated { abs(first.frame.minY - top) < 2 } }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 4), .completed, "at \(first.frame.minY), not \(top), after \(name)")
        }
        app.swipeUp(velocity: .fast)
        let activity = app.buttons["tab-activity"]
        middle.press(forDuration: 0.05, thenDragTo: activity.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
        XCTAssertTrue(activity.isSelected, "a slide still changes tabs")
    }

    /// "Open Fatline" on a network's page, with another network already here: that network's Sign In, and no
    /// address to read or type. A build without a Fatline account domain still fills the address in.
    @MainActor
    func testOpenFatlineShowsNoAddress() throws {
        try XCTSkipUnless(_isDebugAssertConfiguration())
        let app = XCUIApplication()
        // Nothing listens there, so sign-in fails right away and leaves the page showing.
        app.launchArguments = ["-FatlineProfile", "perf-saved-home", "-FatlineSeedHome", "YES",
                               "-FatlineAccountServer", "http://localhost:1"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 8))
        app.open(try XCTUnwrap(URL(string: "fatline://open?network=localhost:1")))
        let signIn = app.buttons["network-sign-in"]
        let shown = signIn.waitForExistence(timeout: 8)
        attachScreenshot("Open Fatline", app: app)
        if !shown {
            // Only a build without a Fatline account domain may show the address, and it has no welcome either.
            app.launchArguments = ["-FatlineProfile", "first-run-test", "-FatlineForgetNetworks", "YES"]
            app.launch()
            try XCTSkipUnless(app.buttons["welcome-sign-in"].waitForExistence(timeout: 5), "This build has no Fatline account domain")
        }
        XCTAssertTrue(shown)
        XCTAssertTrue(app.staticTexts["sign-in-error"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.textFields["sign-in-address"].exists)
        XCTAssertTrue(signIn.isEnabled)
        // A fresh simulator asks about notifications over it.
        let notifications = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"]
        if notifications.waitForExistence(timeout: 2) { notifications.tap() }
        attachScreenshot("Open Fatline, failed", app: app)
        // The link opened it over what they were doing, so Back returns there.
        app.buttons["Back"].tap()
        XCTAssertTrue(signIn.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["tab-home"].isHittable)
    }
    #endif

    /// The first run with no network on this iPhone: one Sign in screen, disabled until an address
    /// is typed, and saying what's wrong with an invalid address.
    @MainActor
    func testFirstRunShowsSignIn() {
        let app = XCUIApplication()
        // A profile of its own with no networks, so the Simulator's own memberships are never touched.
        app.launchArguments += ["-FatlineProfile", "first-run-test", "-FatlineForgetNetworks", "YES"]
        app.launch()

        let field = app.textFields["sign-in-address"]
        // A build with a Fatline account domain opens on its welcome.
        let help = app.buttons["sign-in-help"]
        if !field.waitForExistence(timeout: 3), help.exists {
            attachScreenshot("Welcome", app: app)
            help.tap()
            let address = app.buttons["sign-in-use-address"]
            XCTAssertTrue(address.waitForExistence(timeout: 3))
            attachScreenshot("Missing a network", app: app)
            address.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Sign in"].exists)
        let signIn = app.buttons["sign-in-passkey"]
        XCTAssertTrue(signIn.exists)
        XCTAssertFalse(signIn.isEnabled)
        attachScreenshot("Sign in", app: app)

        field.tap()
        field.typeText("not an address")
        XCTAssertTrue(signIn.isEnabled)
        signIn.tap()
        let error = app.staticTexts["sign-in-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Enter your network’s address, such as social.example.com.")
        attachScreenshot("Sign in error", app: app)
    }

    @MainActor
    private func attachScreenshot(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
