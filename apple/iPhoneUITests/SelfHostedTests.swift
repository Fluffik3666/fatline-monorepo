#if targetEnvironment(simulator)
import notify
import XCTest

/// What someone does right after `network/deploy.sh`: claims the network they run, adds a second one from
/// inside the app, then signs in again from a phone that forgot both. It needs networks nobody has claimed,
/// so it only runs when told of them:
///
///     cd network
///     npx wrangler dev --port 8787 --persist-to "$(mktemp -d)" --var ADMIN_CODE:local-claim-code-2026
///     npx wrangler dev --port 8788 --persist-to "$(mktemp -d)" --var ADMIN_CODE:local-claim-code-2026
///     TEST_RUNNER_FATLINE_CLAIM=local-claim-code-2026@localhost:8787 \
///     TEST_RUNNER_FATLINE_CLAIM_SECOND=local-claim-code-2026@localhost:8788 \
///       xcodebuild test … -only-testing:iPhoneUITests/SelfHostedTests
final class SelfHostedTests: XCTestCase {
    @MainActor private var springboard: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.springboard") }

    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testClaimingNetworksThenSigningInAgain() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let first = environment["FATLINE_CLAIM"], let second = environment["FATLINE_CLAIM_SECOND"] else {
            throw XCTSkip("Set TEST_RUNNER_FATLINE_CLAIM and TEST_RUNNER_FATLINE_CLAIM_SECOND to CODE@host of networks nobody has claimed.")
        }
        Self.enrollFaceID()
        let app = XCUIApplication()
        app.launchArguments = ["-FatlineProfile", "self-hosted-test", "-FatlineForgetNetworks", "YES"]
        app.launch()
        // The code deploy.sh prints: scanning it opens this link, on an app that's just been installed.
        let claim = first.split(separator: "@")
        app.open(try XCTUnwrap(URL(string: "fatline://join?network=\(claim[1])&invite=\(claim[0])")))
        finishJoining(as: "ada", in: app)
        snap("Claimed")

        openAddNetwork(app)
        // A Fatline passkey an earlier run left here is offered at once.
        if springboard.otherElements["ASAuthorizationControllerContinueButton"].waitForExistence(timeout: 4) { closePasskey() }
        join(second, as: "ben", in: app)
        snap("Second network claimed")

        // A phone that forgot them, as a new one would: the address alone, and the passkey saved last.
        app.terminate()
        app.launch()
        submit(String(second.split(separator: "@").last ?? ""), in: app)
        signInOnTheWeb(app)
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 20), app.debugDescription)
        snap("Signed in again")
    }

    /// One passkey for all your networks, end to end: joins networks that only take their own passkeys, then once
    /// they take the Fatline one, sets it up, and signs in again on an iPhone that forgot them all. Run it twice,
    /// restarting the networks with `FATLINE_ACCOUNT` on in between, in a build with a Fatline account domain:
    ///
    ///     TEST_RUNNER_FATLINE_ONE_PASSKEY=join|use
    ///     TEST_RUNNER_FATLINE_NETWORKS="<code>@localhost:8791 <code>@localhost:8792 <code>@localhost:8793"
    ///     TEST_RUNNER_FATLINE_ACCOUNT=http://localhost:8790
    ///
    /// The first two networks get `FATLINE_ACCOUNT` on, and the third never does.
    @MainActor
    func testOnePasskey() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let step = environment["FATLINE_ONE_PASSKEY"], let server = environment["FATLINE_ACCOUNT"],
              let claims = environment["FATLINE_NETWORKS"]?.split(separator: " ").map(String.init), claims.count == 3 else {
            throw XCTSkip("Set the three TEST_RUNNER_ values above.")
        }
        let hosts = claims.map { String($0.split(separator: "@").last ?? "") }
        Self.enrollFaceID()
        let app = XCUIApplication()
        let profile = ["-FatlineProfile", "one-passkey-test", "-FatlineAccountServer", server]
        guard step == "use" else {
            app.launchArguments = profile + ["-FatlineForgetNetworks", "YES"]
            app.launch()
            for claim in claims {
                if claim != claims.first {
                    openAddNetwork(app)
                    // A Fatline passkey an earlier run left here is offered at once. The account server has never
                    // heard of it, so using it takes it out of Passwords.
                    let left = springboard.otherElements["ASAuthorizationControllerContinueButton"]
                    if left.waitForExistence(timeout: 4) { confirmPasskey("Left from before") }
                }
                join(claim, as: "ada", in: app)
            }
            XCTAssertFalse(app.buttons["set-up"].waitForExistence(timeout: 3), "no network takes it yet")
            return
        }

        // On the third network, which doesn't take it: nothing is asked.
        app.launchArguments = profile + ["-fatlineSetUpAsked-one-passkey-test", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["set-up"].waitForExistence(timeout: 6), "the switch is off there")
        snap("Switch off")
        show(hosts[0], app)
        let setUp = app.buttons["set-up"]
        XCTAssertTrue(setUp.waitForExistence(timeout: 15), app.debugDescription)
        snap("Set up")
        app.buttons["set-up-later"].tap()
        let row = app.buttons["set-up-row"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        snap("Set up row")
        row.tap()
        confirmPasskey("Make passkey")
        XCTAssertTrue(row.waitForNonExistence(timeout: 15), app.debugDescription)
        snap("Set up")
        // The second was linked with it, and the third left alone.
        for host in hosts[1...] {
            show(host, app)
            XCTAssertFalse(row.waitForExistence(timeout: 6), host)
            XCTAssertFalse(setUp.exists, host)
        }

        // A new iPhone: one use of the passkey lists both, and the second opens with no other.
        app.launchArguments = profile + ["-FatlineForgetNetworks", "YES"]
        app.terminate()
        app.launch()
        let signIn = app.buttons["welcome-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 8), app.debugDescription)
        signIn.tap()
        confirmPasskey("Use the Fatline passkey")
        let choices = hosts.map { app.buttons["network-choice-\($0)"] }
        XCTAssertTrue(choices[0].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(choices[1].exists)
        Thread.sleep(forTimeInterval: 1)
        snap("Your networks")
        choices[1].tap()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 20), app.debugDescription)
        openAddNetwork(app)
        XCTAssertTrue(choices[0].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(choices[1].exists, "it's here already")
        Thread.sleep(forTimeInterval: 1)
        snap("Add a network")
        choices[0].tap()
        XCTAssertTrue(choices[0].waitForNonExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 5))
        openAddNetwork(app)
        XCTAssertTrue(app.buttons["sign-in-help"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        snap("Nothing left to add")
    }

    /// An invite tapped inside the app opens Add Network there, from a post and from a member's card, and one to a
    /// network already here only shows it. Runs after `testClaimingNetworksThenSigningInAgain`, which leaves @ben
    /// signed in to the second network:
    ///
    ///     TEST_RUNNER_FATLINE_TAPPED="<invite to the first>@localhost:8787 <any code>@localhost:8788"
    @MainActor
    func testInvitesTappedInTheAppOpenHere() throws {
        guard let invites = ProcessInfo.processInfo.environment["FATLINE_TAPPED"]?.split(separator: " "), invites.count == 2 else {
            throw XCTSkip("Set TEST_RUNNER_FATLINE_TAPPED as above.")
        }
        let links = invites.map { invite in
            let parts = invite.split(separator: "@")
            return "http://\(parts[1])/i/\(parts[0])"
        }
        Self.enrollFaceID()
        let app = XCUIApplication()
        // An account server makes networks on localhost ones the app can join itself.
        app.launchArguments = ["-FatlineProfile", "self-hosted-test", "-FatlineAccountServer", "http://localhost:1"]
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 10))
        for link in links {
            app.buttons["compose"].firstMatch.tap()
            let text = app.textViews["network-post-text"].exists ? app.textViews["network-post-text"] : app.textFields["network-post-text"]
            XCTAssertTrue(text.waitForExistence(timeout: 5), app.debugDescription)
            text.typeText("Join us \(link)")
            app.buttons["network-post"].tap()
            XCTAssertTrue(text.waitForNonExistence(timeout: 10))
        }
        Thread.sleep(forTimeInterval: 2)
        snap("Posts with invites")
        let joined = app.links.matching(NSPredicate(format: "label CONTAINS %@", String(invites[1].split(separator: "@")[0]))).firstMatch
        XCTAssertTrue(joined.waitForExistence(timeout: 10), app.debugDescription)
        joined.tap()
        XCTAssertTrue(app.descendants(matching: .any)["network-toast"].waitForExistence(timeout: 4), app.debugDescription)
        snap("Already in it")
        XCTAssertEqual(app.state, .runningForeground)
        let invite = NSPredicate(format: "label CONTAINS %@", String(invites[0].split(separator: "@")[0]))
        let page = app.webViews.textFields["Username"]
        app.links.matching(invite).firstMatch.tap()
        XCTAssertTrue(page.waitForExistence(timeout: 20), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        snap("From a post")

        // The same post, on its author's card, which closes to make way.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.links.matching(invite).firstMatch.waitForExistence(timeout: 10))
        app.staticTexts["ben"].firstMatch.tap()
        let card = app.descendants(matching: .any)["member-card"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        snap("Card")
        // One to the network showing closes the card, so what it says can be seen.
        let here = NSPredicate(format: "label CONTAINS %@", String(invites[1].split(separator: "@")[0]))
        try XCTUnwrap(app.links.matching(here).allElementsBoundByIndex.last { $0.isHittable }, app.debugDescription).tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 5), app.debugDescription)
        app.staticTexts["ben"].firstMatch.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        let onCard = app.links.matching(invite).allElementsBoundByIndex.last { $0.isHittable }
        try XCTUnwrap(onCard, app.debugDescription).tap()
        XCTAssertTrue(page.waitForExistence(timeout: 20), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        snap("From a card")
    }

    /// An invite to a network that takes the Fatline passkey, after `testOnePasskey`, where someone else is @ada:
    /// one Face ID, then another username without a second. Give it `TEST_RUNNER_FATLINE_ACCOUNT` as there, and
    /// `TEST_RUNNER_FATLINE_INVITE`, an invite to a fourth network as CODE@host.
    @MainActor
    func testJoiningWithTheFatlinePasskey() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let server = environment["FATLINE_ACCOUNT"], let invite = environment["FATLINE_INVITE"]?.split(separator: "@"), invite.count == 2 else {
            throw XCTSkip("Set the two TEST_RUNNER_ values above.")
        }
        Self.enrollFaceID()
        let app = XCUIApplication()
        app.launchArguments = ["-FatlineProfile", "one-passkey-test", "-FatlineAccountServer", server]
        app.launch()
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 10))
        app.open(try XCTUnwrap(URL(string: "fatline://join?network=\(invite[1])&invite=\(invite[0])")))
        // Closing the passkey sheet keeps the invite, with the web for someone who won't use the passkey here.
        closePasskey()
        let accept = app.buttons["invite-join"]
        XCTAssertTrue(accept.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(app.buttons["invite-join-web"].exists)
        Thread.sleep(forTimeInterval: 1)
        snap("Invite kept")
        accept.tap()
        confirmPasskey("Use the Fatline passkey")
        XCTAssertTrue(app.buttons["invite-join-web"].waitForNonExistence(timeout: 15), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        snap("Invite")
        accept.tap()
        let username = app.textFields["join-username"]
        XCTAssertTrue(username.waitForExistence(timeout: 15), app.debugDescription)
        type("ada2", in: username, app)
        Thread.sleep(forTimeInterval: 1)
        snap("Pick a username")
        app.buttons["join-renamed"].tap()
        XCTAssertTrue(username.waitForNonExistence(timeout: 20), app.debugDescription)
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 10))
        snap("Joined with the invite")
    }

    /// Set up on a network that's live, with an account made for it, in two runs: `join` while it takes only its own
    /// passkeys, then `use` once it takes the Fatline one. The account server is the build's own. `signin` instead of
    /// `join` is for an account this simulator already has a passkey for. `refused`, after `use`, is for a clone of the
    /// simulator made before it: a second device that still offers the old passkey. `leave` signs in, then takes the account off the network.
    ///
    ///     TEST_RUNNER_FATLINE_LIVE=join|signin|use|refused|leave TEST_RUNNER_FATLINE_INVITE=<code>@demo.example.com TEST_RUNNER_FATLINE_NAME=<username>
    @MainActor
    func testSetUpOnALiveNetwork() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let step = environment["FATLINE_LIVE"], let invite = environment["FATLINE_INVITE"], let name = environment["FATLINE_NAME"] else {
            throw XCTSkip("Set the three TEST_RUNNER_ values above.")
        }
        Self.enrollFaceID()
        let app = XCUIApplication()
        let profile = ["-FatlineProfile", "live-test"]
        let home = app.buttons["tab-home"], setUp = app.buttons["set-up"], row = app.buttons["set-up-row"]
        if step != "use" {
            app.launchArguments = profile + ["-FatlineForgetNetworks", "YES"]
            app.launch()
            if springboard.otherElements["ASAuthorizationControllerContinueButton"].waitForExistence(timeout: 4) { closePasskey() }
            submit(step == "join" ? invite : String(invite.split(separator: "@").last ?? ""), in: app)
            if step == "join" { makePasskeyOnTheWeb(as: name, in: app) }
            confirmPasskey("Use passkey")
            if step == "refused" {
                let words = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Use your Fatline passkey' OR label == 'No Fatline passkey on this iPhone.'")).firstMatch
                XCTAssertTrue(words.waitForExistence(timeout: 20), app.debugDescription)
                XCTAssertFalse(home.exists)
                snap("Old passkey refused")
                return
            }
            XCTAssertTrue(home.waitForExistence(timeout: 20), app.debugDescription)
            if step == "leave" {
                app.buttons["network-title"].tap()
                app.buttons["settings"].tap()
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.waitForExistence(timeout: 10), app.debugDescription)
                let leave = app.buttons["network-leave"]
                for _ in 0..<4 where !leave.isHittable { app.swipeUp() }
                leave.tap()
                let sure = app.buttons["Leave"].firstMatch
                XCTAssertTrue(sure.waitForExistence(timeout: 5), app.debugDescription)
                snap("Leaving")
                sure.tap()
                XCTAssertTrue(leave.waitForNonExistence(timeout: 20), app.debugDescription)
                snap("Left")
                return
            }
            // `signin` works before and after the network takes the Fatline one, and after it, asks them to set that up.
            let asked = setUp.waitForExistence(timeout: 6)
            if step == "join" { XCTAssertFalse(asked || row.exists, "it doesn't take the Fatline passkey yet") }
            snap(asked ? "Member, asked" : "Member")
            return
        }
        // Asked afresh, though an earlier run on this simulator was too.
        app.launchArguments = profile + ["-fatlineSetUpAsked-live-test", "NO"]
        app.launch()
        XCTAssertTrue(home.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(setUp.waitForExistence(timeout: 20), app.debugDescription)
        Thread.sleep(forTimeInterval: 1)
        snap("Asked")
        setUp.tap()
        confirmPasskey("Passkey")
        XCTAssertTrue(app.staticTexts["You’re set up"].waitForExistence(timeout: 20), app.debugDescription)
        snap("Set up")
        XCTAssertFalse(setUp.exists || row.waitForExistence(timeout: 5), app.debugDescription)
        // A new iPhone: the one passkey finds the network and lets them in.
        app.terminate()
        app.launchArguments = profile + ["-FatlineForgetNetworks", "YES"]
        app.launch()
        let signIn = app.buttons["welcome-sign-in"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 8), app.debugDescription)
        signIn.tap()
        confirmPasskey("Use the Fatline passkey")
        let choice = app.buttons["network-choice-\(invite.split(separator: "@").last ?? "")"]
        if choice.waitForExistence(timeout: 8) {
            snap("Your networks")
            choice.tap()
        }
        XCTAssertTrue(home.waitForExistence(timeout: 20), app.debugDescription)
        snap("Signed in again")
    }

    /// A network that requires the Fatline passkey, in three runs, restarting it in between: `join` with
    /// `FATLINE_ACCOUNT` off, `need` with it and `SET_UP_REQUIRED` on, then `old` with `MIN_IPHONE_BUILD=99999`.
    ///
    ///     TEST_RUNNER_FATLINE_REQUIRED=join|need|old
    /// An invite to another network first, with a space between, checks that one still opens.
    ///
    ///     TEST_RUNNER_FATLINE_INVITE=<code>@localhost:8794 TEST_RUNNER_FATLINE_ACCOUNT=http://localhost:8790
    @MainActor
    func testRequiredSetUp() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let step = environment["FATLINE_REQUIRED"], let server = environment["FATLINE_ACCOUNT"], let invite = environment["FATLINE_INVITE"] else {
            throw XCTSkip("Set the three TEST_RUNNER_ values above.")
        }
        Self.enrollFaceID()
        let app = XCUIApplication()
        let profile = ["-FatlineProfile", "required-test", "-FatlineAccountServer", server]
        let home = app.buttons["tab-home"], setUp = app.buttons["set-up-required"], later = app.buttons["set-up-continue"]
        switch step {
        case "join":
            app.launchArguments = profile + ["-FatlineForgetNetworks", "YES"]
            app.launch()
            let invites = invite.split(separator: " ").map(String.init)
            for (index, invite) in invites.enumerated() {
                if index > 0 { openAddNetwork(app) }
                if index > 0, springboard.otherElements["ASAuthorizationControllerContinueButton"].waitForExistence(timeout: 4) { closePasskey() }
                // The other network may keep its members between runs, so a new name there.
                join(invite, as: index < invites.count - 1 ? "guest\(Int.random(in: 1000...9999))" : "ada", in: app)
            }
        case "need":
            // An earlier run today may have put it off.
            app.launchArguments = profile + ["-fatlineSetUpLater-required-test", "{}"]
            app.launch()
            XCTAssertTrue(setUp.waitForExistence(timeout: 20), app.debugDescription)
            XCTAssertFalse(later.isHittable, "only after it fails")
            XCTAssertFalse(home.isHittable)
            Thread.sleep(forTimeInterval: 1)
            snap("Required")
            if invite.contains(" ") {
                app.buttons["set-up-switch"].tap()
                let other = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'localhost'")).firstMatch
                XCTAssertTrue(other.waitForExistence(timeout: 5), app.debugDescription)
                Thread.sleep(forTimeInterval: 1)
                snap("Switch network")
                other.tap()
                XCTAssertTrue(setUp.waitForNonExistence(timeout: 5), app.debugDescription)
                XCTAssertTrue(home.isHittable, app.debugDescription)
                show(String(invite.split(separator: "@").last ?? ""), app)
                XCTAssertTrue(setUp.waitForExistence(timeout: 15), app.debugDescription)
            }
            // iOS says "closed" when it can't make one, too, so the second close lets them on.
            for _ in 0..<2 {
                setUp.tap()
                closePasskey()
                XCTAssertTrue(wait(for: setUp, toBeEnabled: 5))
            }
            XCTAssertTrue(later.isHittable, app.debugDescription)
            Thread.sleep(forTimeInterval: 1)
            snap("Didn't work")
            later.tap()
            XCTAssertTrue(setUp.waitForNonExistence(timeout: 5))
            // The Lobby's welcome waited for it.
            let welcome = app.buttons["Not now"]
            if welcome.waitForExistence(timeout: 4) { welcome.tap() }
            XCTAssertTrue(app.staticTexts["The Lobby is open"].waitForNonExistence(timeout: 5))
            XCTAssertTrue(home.isHittable, app.debugDescription)
            XCTAssertTrue(app.buttons["set-up-row"].waitForExistence(timeout: 5), app.debugDescription)
            snap("Continued")
            // It stays away for the day, and an app that hasn't put it off asks at once.
            app.terminate()
            app.launchArguments = profile
            app.launch()
            XCTAssertTrue(app.buttons["set-up-row"].waitForExistence(timeout: 15), app.debugDescription)
            XCTAssertFalse(setUp.exists)
            app.launchArguments = profile + ["-fatlineSetUpLater-required-test", "{}"]
            app.terminate()
            app.launch()
            XCTAssertTrue(setUp.waitForExistence(timeout: 15), app.debugDescription)
            setUp.tap()
            confirmPasskey("Passkey")
            XCTAssertTrue(setUp.waitForNonExistence(timeout: 20), app.debugDescription)
            XCTAssertTrue(home.isHittable, app.debugDescription)
            snap("Set up")
        default:
            app.launchArguments = profile
            app.launch()
            let alert = app.alerts["Update Fatline"]
            XCTAssertTrue(alert.waitForExistence(timeout: 20), app.debugDescription)
            snap("Update")
            alert.buttons["Later"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
            XCTAssertFalse(alert.waitForExistence(timeout: 8), "once each time the app comes forward")
            snap("After Later")
        }
    }

    @MainActor
    private func openDrawerNetworks(_ app: XCUIApplication) {
        // A fresh simulator asks about notifications over the feed, and a cover may still be closing.
        let allow = springboard.alerts.buttons["Allow"]
        if allow.waitForExistence(timeout: 2) { allow.tap() }
        let networks = app.buttons["drawer-networks"]
        for _ in 0..<3 where !networks.isHittable {
            app.buttons["network-title"].tap()
            _ = networks.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(networks.isHittable, app.debugDescription)
        networks.tap()
    }

    @MainActor
    private func openAddNetwork(_ app: XCUIApplication) {
        openDrawerNetworks(app)
        let add = app.buttons["drawer-add-network"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), app.debugDescription)
        add.tap()
    }

    /// Switches to a network already on this iPhone.
    @MainActor
    private func show(_ host: String, _ app: XCUIApplication) {
        openDrawerNetworks(app)
        let network = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", host)).firstMatch
        XCTAssertTrue(network.waitForExistence(timeout: 5), app.debugDescription)
        network.tap()
    }

    /// The invite's page, then the network's sign-in page, then its Home.
    @MainActor
    private func join(_ claim: String, as name: String, in app: XCUIApplication) {
        submit(claim, in: app)
        finishJoining(as: name, in: app)
    }

    @MainActor
    private func finishJoining(as name: String, in app: XCUIApplication) {
        makePasskeyOnTheWeb(as: name, in: app)
        signInOnTheWeb(app)
        XCTAssertTrue(app.buttons["tab-home"].waitForExistence(timeout: 20), app.debugDescription)
    }

    /// The join page, up to its way back to the app.
    @MainActor
    private func makePasskeyOnTheWeb(as name: String, in app: XCUIApplication) {
        // A network that takes the Fatline passkey asks first whether they have one.
        let username = app.webViews.textFields["Username"], new = webButton("I’m new to Fatline", app)
        _ = username.waitForExistence(timeout: 10)
        let fatline = !username.exists && new.exists
        if fatline {
            snap("Join page, first")
            new.tap()
        }
        XCTAssertTrue(username.waitForExistence(timeout: 20), app.debugDescription)
        type(name, in: username, app)
        snap("Join page")
        // The button, with the keyboard still up: it has to stay clear of it.
        let create = webButton(fatline ? "Create passkey" : "Create a passkey", app)
        XCTAssertTrue(wait(for: create, toBeEnabled: 5))
        create.tap()
        confirmPasskey("Create passkey")
        let back = app.webViews.links[fatline ? "Open Fatline" : "Back to Fatline"]
        XCTAssertTrue(back.waitForExistence(timeout: 20), app.debugDescription)
        snap("Joined")
        back.tap()
    }

    @MainActor
    private func submit(_ address: String, in app: XCUIApplication) {
        let field = app.textFields["sign-in-address"]
        // A build with a Fatline account domain opens on its welcome.
        let help = app.buttons["sign-in-help"]
        if !field.waitForExistence(timeout: 3), help.exists {
            help.tap()
            let address = app.buttons["sign-in-use-address"]
            XCTAssertTrue(address.waitForExistence(timeout: 3))
            address.tap()
        }
        XCTAssertTrue(field.waitForExistence(timeout: 10), app.debugDescription)
        type(address, in: field, app)
        app.buttons["sign-in-passkey"].tap()
    }

    /// A tap just after a screen appears can come before it takes the keyboard.
    @MainActor
    private func type(_ text: String, in field: XCUIElement, _ app: XCUIApplication) {
        for _ in 0..<3 {
            field.tap()
            if app.keyboards.firstMatch.waitForExistence(timeout: 3) { break }
        }
        field.typeText(text)
    }

    /// A button on the network's page. The page comes from the network, so an older one's capitals may differ.
    @MainActor
    private func webButton(_ label: String, _ app: XCUIApplication) -> XCUIElement {
        app.webViews.buttons.matching(NSPredicate(format: "label ==[c] %@", label)).firstMatch
    }

    /// The network's own sign-in page, which a network off the build's associated domain uses.
    @MainActor
    private func signInOnTheWeb(_ app: XCUIApplication) {
        let signIn = webButton("Sign in with passkey", app)
        XCTAssertTrue(signIn.waitForExistence(timeout: 20), app.debugDescription)
        snap("Sign-in page")
        signIn.tap()
        confirmPasskey("Use passkey")
    }

    /// The system's passkey sheet, then a face it knows.
    @MainActor
    private func confirmPasskey(_ name: String) {
        let go = springboard.otherElements["ASAuthorizationControllerContinueButton"].buttons.firstMatch
        let shown = go.waitForExistence(timeout: 15)
        snap(name)
        XCTAssertTrue(shown, springboard.debugDescription)
        // The sheet ignores taps for a moment after it comes up.
        for _ in 0..<5 where go.exists {
            Thread.sleep(forTimeInterval: 1)
            if go.exists { go.tap() }
            Thread.sleep(forTimeInterval: 1)
            notify_post("com.apple.BiometricKit_Sim.pearl.match")
            _ = go.waitForNonExistence(timeout: 2)
        }
    }

    @MainActor
    private func closePasskey() {
        let go = springboard.otherElements["ASAuthorizationControllerContinueButton"].buttons.firstMatch
        XCTAssertTrue(go.waitForExistence(timeout: 15), springboard.debugDescription)
        let close = springboard.buttons["close"].firstMatch
        for _ in 0..<5 where go.exists {
            Thread.sleep(forTimeInterval: 1)
            if close.exists { close.tap() }
            _ = go.waitForNonExistence(timeout: 2)
        }
        XCTAssertFalse(go.exists, springboard.debugDescription)
    }

    private static func enrollFaceID() {
        var token: Int32 = 0
        notify_register_check("com.apple.BiometricKit.enrollmentChanged", &token)
        notify_set_state(token, 1)
        notify_post("com.apple.BiometricKit.enrollmentChanged")
        notify_cancel(token)
    }

    @MainActor
    private func wait(for element: XCUIElement, toBeEnabled seconds: TimeInterval) -> Bool {
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == true"), object: element)
        return XCTWaiter.wait(for: [enabled], timeout: seconds) == .completed
    }

    @MainActor
    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
