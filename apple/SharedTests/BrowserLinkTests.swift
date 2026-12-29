import CryptoKit
import XCTest
@testable import Fatline

/// A browser's sign-in link: its address, the page's `fatline://open` button, the code both sides
/// show, how long it lasts, and the join the app sends for the browser's key (docs/NETWORK.md, Browsers).
final class BrowserLinkTests: XCTestCase {
    private let keyHex = "0x" + String(repeating: "c4", count: 32)
    private let now = Date(timeIntervalSince1970: 1_795_600_000)
    private var made: Int64 { Int64(now.timeIntervalSince1970) }

    private func link(_ text: String) -> BrowserLink? { URL(string: text).flatMap(BrowserLink.init) }

    // MARK: The two forms

    func testTheBrowsersOwnAddress() throws {
        let link = try XCTUnwrap(link("https://social.example.com/w/\(keyHex)?name=Chrome%20on%20Mac&t=\(made)"))
        XCTAssertEqual(link.host, "social.example.com")
        XCTAssertEqual(link.key, Data(repeating: 0xC4, count: 32))
        XCTAssertEqual(link.name, "Chrome on Mac")
        XCTAssertEqual(link.made, made)
        XCTAssertNil(link.invite)
        XCTAssertNil(link.inviteLink)
        XCTAssertEqual(self.link("https://Club.Example:8443/w/\(keyHex)?t=1")?.host, "club.example:8443")
    }

    func testThePagesButton() throws {
        let link = try XCTUnwrap(link("fatline://open?network=club.example%3A8443&web=\(keyHex)&name=Safari%20on%20Mac&t=\(made)&invite=CABIN-01"))
        XCTAssertEqual(link.host, "club.example:8443")
        XCTAssertEqual(link.key, Data(repeating: 0xC4, count: 32))
        XCTAssertEqual(link.name, "Safari on Mac")
        XCTAssertEqual(link.made, made)
        XCTAssertEqual(link.invite, "CABIN-01")
    }

    func testBothFormsAreTheSameLink() {
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=Chrome%20on%20Mac&t=\(made)&invite=CABIN-01"),
                       link("fatline://open?network=social.example.com&web=\(keyHex)&name=Chrome+on+Mac&t=\(made)&invite=CABIN-01"))
    }

    func testTheKeyIsLowercased() {
        let upper = "0x" + String(repeating: "C4", count: 32)
        XCTAssertEqual(link("https://social.example.com/w/\(upper)?t=1")?.key.hex, keyHex)
        XCTAssertEqual(link("fatline://open?network=social.example.com&web=\(upper)")?.key.hex, keyHex)
    }

    func testAnInviteLeadsToAddNetwork() throws {
        let link = try XCTUnwrap(link("https://club.example:8443/w/\(keyHex)?invite=CABIN-01"))
        let invite = try XCTUnwrap(link.inviteLink.flatMap(InviteLink.init))
        XCTAssertEqual(invite.host, "club.example:8443")
        XCTAssertEqual(invite.code, "CABIN-01")
        XCTAssertNil(self.link("https://club.example/w/\(keyHex)?invite=not%20a%20code")?.invite, "a bad code is left out, not sent")
    }

    func testAnythingElseIsntOne() {
        let bad = [
            "https://social.example.com/w/",
            "https://social.example.com/w/\(keyHex)/more",
            "https://social.example.com/x/\(keyHex)",
            "https://social.example.com/w/\(keyHex)#x",
            "https://social.example.com/w/\(keyHex.dropLast(2))",
            "https://social.example.com/w/\(keyHex)00",
            "https://social.example.com/w/\(keyHex.dropFirst(2))c4",
            "https://social.example.com/w/0X\(String(repeating: "c4", count: 32))",
            "https://social.example.com/w/0x\(String(repeating: "zz", count: 32))",
            "https://social.example.com/w/0x\(String(repeating: "４", count: 64))",
            "https://user@social.example.com/w/\(keyHex)",
            "ftp://social.example.com/w/\(keyHex)",
            "fatline://open?network=social.example.com",
            "fatline://open?web=\(keyHex)",
            "fatline://join?network=social.example.com&web=\(keyHex)",
            "fatline://open/more?network=social.example.com&web=\(keyHex)",
            "fatline://open?network=social.example.com/evil&web=\(keyHex)",
            "fatline://open?network=user@social.example.com&web=\(keyHex)",
            "fatline://open?network=social.example.com&web=0x1234",
        ]
        for text in bad { XCTAssertNil(link(text), text) }
    }

    func testPlainHTTPOnlyForThisMachine() {
        XCTAssertNil(link("http://social.example.com/w/\(keyHex)"))
        #if DEBUG
        XCTAssertEqual(link("fatline://open?network=localhost:8787&web=\(keyHex)")?.host, "localhost:8787")
        XCTAssertEqual(link("http://localhost:8787/w/\(keyHex)")?.host, "localhost:8787")
        #endif
    }

    /// A post's link and a browser's share `fatline://open`. Each stays its own.
    func testAPostsLinkIsStillAPostsLink() {
        let post = URL(string: "fatline://open?network=social.example.com&post=0x\(String(repeating: "ab", count: 20))")!
        XCTAssertNil(BrowserLink(post))
        XCTAssertNotNil(PostLink(post))
        XCTAssertNil(PostLink(URL(string: "fatline://open?network=social.example.com&web=\(keyHex)")!))
        XCTAssertNil(InviteLink(URL(string: "https://social.example.com/w/\(keyHex)")!))
    }

    // MARK: The browser's name

    func testANameIsOneTheWebAppMakes() {
        for name in ["Chrome on Mac", "Safari on Mac", "Firefox on Linux", "Edge on Windows", "Chrome on Chromebook", "Safari", "Edge",
                     "A browser", "A browser on Windows"] {
            XCTAssertEqual(BrowserLink.cleanName(name), name)
        }
        XCTAssertEqual(BrowserLink.cleanName("  Chrome on Mac \n"), "Chrome on Mac", "trimmed")
        // The whole set: five browsers, each alone or on one of four systems.
        let browsers = ["Chrome", "Safari", "Firefox", "Edge", "A browser"]
        let made = browsers + browsers.flatMap { browser in ["Mac", "Windows", "Chromebook", "Linux"].map { "\(browser) on \($0)" } }
        XCTAssertEqual(made.count, 25)
        for name in made { XCTAssertEqual(BrowserLink.cleanName(name), name) }
        // And the Mac app's, which signs in as a browser does.
        XCTAssertEqual(BrowserLink.cleanName("Fatline for Mac"), "Fatline for Mac")
        XCTAssertNil(BrowserLink.cleanName("Fatline for mac"))
    }

    func testAnyOtherNameShowsAsABrowser() {
        let bad = ["", "   ", String(repeating: "a", count: 65), "Chrome\non Mac", "Chrome\u{0}", "Chrome\u{7F}", "Chrome\u{85}on Mac",
                   "Chrome\u{2028}on Mac", "Chrome\u{2029}on Mac", "\u{202E}caM no emorhC", "Chro\u{200B}me",
                   // 33 characters, but 66 as the network counts them.
                   String(repeating: "😀", count: 33),
                   // Fit to show, as a name was once, but not the web app's: a sent link can say anything.
                   "Fatline", "Fatline · re-verify to keep posting", "Chrome on Mac ✓", "Chrome on Mac ☕️", "😀", "chrome on mac", "CHROME ON MAC",
                   "Chrome On Mac", "Chrome on mac", String(repeating: "a", count: 64), "Sam’s MacBook, signed in again to keep your posts safe today",
                   "Chrome on  Mac", "Chrome  on Mac", "Chrome on Mac on Windows", "Chrome on", "on Mac", "Mac", "Opera on Mac", "Chrome on iPhone",
                   "Chrome on Mac.", "Chrome\u{00A0}on Mac", "Сhrome on Mac", "A Browser", "a browser", "Chrome on Mac\nSafari on Mac"]
        for name in bad { XCTAssertNil(BrowserLink.cleanName(name), name.debugDescription) }
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=Fatline%20%C2%B7%20re-verify%20to%20keep%20posting")?.shownName, "A browser")
        XCTAssertEqual(link("fatline://open?network=social.example.com&web=\(keyHex)&name=chrome+on+mac")?.shownName, "A browser")
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)")?.shownName, "A browser")
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=")?.shownName, "A browser")
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=Chrome%0Aon%20Mac")?.shownName, "A browser")
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=%FF")?.shownName, "A browser")
        XCTAssertEqual(link("https://social.example.com/w/\(keyHex)?name=Chrome%20on%20Mac")?.shownName, "Chrome on Mac")
    }

    // MARK: How long it lasts

    /// As long as the browser keeps the key in it: it makes a new key and code every two minutes.
    func testALinkLastsTwoMinutes() {
        XCTAssertEqual(BrowserLink.maxAge, 120)
        XCTAssertEqual(BrowserLink.maxAhead, 60)
        func live(_ t: String?) -> Bool? {
            link("https://social.example.com/w/\(keyHex)" + (t.map { "?t=\($0)" } ?? ""))?.isLive(at: now)
        }
        XCTAssertEqual(live("\(made)"), true)
        XCTAssertEqual(live("\(made - 120)"), true)
        XCTAssertEqual(live("\(made - 121)"), false)
        XCTAssertEqual(live("\(made - 300)"), false, "five minutes was too long: the browser has a new key by then")
        XCTAssertEqual(live("\(made + 60)"), true, "a computer's clock a little ahead")
        XCTAssertEqual(live("\(made + 61)"), false)
        XCTAssertEqual(live(nil), false, "no time is too old")
        for bad in ["", "soon", "-1", "1.5", "\(made)000000", "+\(made)", "１７９５６０００００"] { XCTAssertEqual(live(bad), false, bad) }
    }

    // MARK: Who can approve

    private func signer(fid: UInt64 = 3) -> NetworkDeviceSigner {
        NetworkDeviceSigner(fid: fid, key: Curve25519.Signing.PrivateKey().rawRepresentation)
    }

    private func membership(_ host: String, _ status: NetworkMembership.Status, fid: UInt64 = 3, ownKey: Bool = true) -> NetworkMembership {
        var m = NetworkMembership(host: host, fid: fid, key: Data(), issued: 0, approval: "", status: status)
        if ownKey { m.ownDeviceKey = Data(repeating: 7, count: 32) }
        return m
    }

    func testOnlyAMemberOrSomeoneWaitingCanApprove() throws {
        let link = try XCTUnwrap(link("https://pine.example/w/\(keyHex)?t=\(made)"))
        func standing(_ memberships: [NetworkMembership]) -> Result<NetworkMembership, BrowserLink.Problem> {
            link.membership(in: memberships, now: now)
        }
        XCTAssertEqual(try standing([membership("oak.example", .approved), membership("pine.example", .approved)]).get().host, "pine.example")
        XCTAssertEqual(try standing([membership("pine.example", .pending)]).get().status, .pending)
        XCTAssertEqual(standing([]), .failure(.notMember))
        XCTAssertEqual(standing([membership("oak.example", .approved)]), .failure(.notMember))
        XCTAssertEqual(standing([membership("pine.example", .refused)]), .failure(.notMember))
        XCTAssertEqual(standing([membership("pine.example", .approved, ownKey: false)]), .failure(.notMember))
        // Too old comes first: a stale code says so wherever it's opened.
        XCTAssertEqual(link.membership(in: [], now: now.addingTimeInterval(120)).map(\.host), .failure(.notMember))
        XCTAssertEqual(link.membership(in: [], now: now.addingTimeInterval(121)), .failure(.expired))
        XCTAssertEqual(BrowserLink.Problem.expired.localizedDescription, "This code has expired. Reload the page on your computer and scan again.")
        XCTAssertEqual(BrowserLink.Problem.notMember.localizedDescription, "You’re not in this network on this iPhone.")
    }

    // MARK: The join for the browser's key

    func testApprovingSendsTheDevicesJoinForTheBrowsersKey() async throws {
        let server = FakeNetwork([(200, #"{"status":"approved"}"#)])
        let signer = signer()
        let link = try XCTUnwrap(link("https://pine.example/w/\(keyHex)?name=Chrome%20on%20Mac&t=\(made)&invite=CABIN-01"))
        let status = try await NetworkClient.approveBrowser(link, signer: signer, now: now, transport: server.transport)
        XCTAssertEqual(status, .approved)

        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(server.sent[0].httpMethod, "POST")
        XCTAssertEqual(server.sent[0].url?.absoluteString, "https://pine.example/api/v1/join")
        XCTAssertNil(server.sent[0].value(forHTTPHeaderField: "authorization"))
        let body = try server.json(0)
        XCTAssertEqual(Set(body.keys), ["fid", "deviceKey", "networkKey", "networkApproval", "label", "invite"],
                       "no push, no avatar, and no custody deviceApproval")
        XCTAssertEqual(body["fid"] as? Int, 3)
        XCTAssertEqual(body["deviceKey"] as? String, try signer.signingKey.publicKey.rawRepresentation.hex)
        XCTAssertEqual(body["networkKey"] as? String, keyHex)
        XCTAssertEqual(body["label"] as? String, "Chrome on Mac")
        XCTAssertEqual(body["invite"] as? String, "CABIN-01")

        // The approval checks out the way the app checks any network key's (NetworkSignatures): the
        // device key's signature of the network key text, for this host, account, key and time.
        let approval = try XCTUnwrap(body["networkApproval"] as? [String: Any])
        XCTAssertEqual(approval["issued"] as? Int, Int(made))
        let signature = try XCTUnwrap((approval["signature"] as? String).flatMap(Data.init(hex:)))
        XCTAssertEqual(signature.count, 64)
        let text = NetworkMessages.networkKeyText(host: "pine.example", fid: 3, networkKey: link.key, issued: made)
        XCTAssertEqual(text, "Fatline network key\nnetwork: pine.example\nfid: 3\nkey: \(keyHex)\nissued: \(made)")
        let deviceKey = try signer.signingKey.publicKey
        XCTAssertTrue(deviceKey.isValidSignature(signature, for: Data(text.utf8)))
        let elsewhere = NetworkMessages.networkKeyText(host: "oak.example", fid: 3, networkKey: link.key, issued: made)
        XCTAssertFalse(deviceKey.isValidSignature(signature, for: Data(elsewhere.utf8)), "an approval is for one network")
    }

    func testABrowserWithNoNameIsStillNamed() async throws {
        let server = FakeNetwork([(200, #"{"status":"pending"}"#)])
        let link = try XCTUnwrap(link("fatline://open?network=pine.example&web=\(keyHex)&t=\(made)"))
        let status = try await NetworkClient.approveBrowser(link, signer: signer(), now: now, transport: server.transport)
        XCTAssertEqual(status, .pending)
        let body = try server.json(0)
        XCTAssertEqual(body["label"] as? String, "A browser", "a key with no label reads as an app's own")
        XCTAssertNil(body["invite"])
    }

    func testTheNetworksWordsComeBack() async throws {
        let link = try XCTUnwrap(link("https://pine.example/w/\(keyHex)?t=\(made)"))
        func approve(_ status: Int, _ body: String) async -> Result<NetworkMembership.Status, NetworkError> {
            do {
                return .success(try await NetworkClient.approveBrowser(link, signer: signer(), now: now, transport: FakeNetwork([(status, body)]).transport))
            } catch {
                return .failure(error as? NetworkError ?? .unreachable)
            }
        }
        let refused = await approve(200, #"{"status":"refused"}"#)
        XCTAssertEqual(refused, .success(.refused))
        let clock = await approve(401, #"{"message":"Your device's clock is off. Check the time and try again."}"#)
        XCTAssertEqual(clock, .failure(.server(status: 401, message: "Your device's clock is off. Check the time and try again.")))
        let busy = await approve(429, #"{"message":"That's a lot of joins for one day. Try again tomorrow."}"#)
        XCTAssertEqual(busy, .failure(.server(status: 429, message: "That's a lot of joins for one day. Try again tomorrow.")))
        let broken = await approve(500, "oops")
        XCTAssertEqual(broken, .failure(.server(status: 500, message: "The network answered 500.")))
        let unreadable = await approve(200, #"{"status":"maybe"}"#)
        XCTAssertEqual(unreadable, .failure(.server(status: 0, message: "The network sent something Fatline couldn’t read.")))
    }

    func testReadsPQHashFromBothLinkFormsAndSendsItOnApprove() async throws {
        let pqHexUpper = "0x" + String(repeating: "AB", count: 32)
        let pqHexLower = pqHexUpper.lowercased()
        let web = try XCTUnwrap(link("https://pine.example/w/\(keyHex)?name=Chrome+on+Mac&t=\(made)&pq=\(pqHexUpper)"))
        XCTAssertEqual(web.pq?.hex, pqHexLower)

        let custom = try XCTUnwrap(link("fatline://open?network=pine.example&web=\(keyHex)&t=\(made)&pq=\(pqHexLower)"))
        XCTAssertEqual(custom.pq?.hex, pqHexLower)

        let badPq = try XCTUnwrap(link("https://pine.example/w/\(keyHex)?t=\(made)&pq=0x1234"))
        XCTAssertNil(badPq.pq)

        let devicePq = try PQKey.make()
        var pqSigner = signer()
        pqSigner.pqSeed = devicePq.seed
        pqSigner.pqOn = true
        let server = FakeNetwork([(200, #"{"status":"approved","pq":true}"#)])
        let status = try await NetworkClient.approveBrowser(web, signer: pqSigner, now: now, transport: server.transport)
        XCTAssertEqual(status, .approved)
        let body = try server.json(0)
        XCTAssertEqual(body["devicePqKey"] as? String, devicePq.publicKey.hex)
        let approval = try XCTUnwrap(body["networkApproval"] as? [String: Any])
        XCTAssertEqual(approval["pq"] as? String, pqHexLower)
        let pqText = NetworkMessages.networkKeyText(
            host: "pine.example", fid: pqSigner.fid, networkKey: web.key,
            issued: try XCTUnwrap(approval["issued"] as? Int64), pq: web.pq
        )
        XCTAssertTrue(PQKey.verify(
            try XCTUnwrap(Data(hex: try XCTUnwrap(approval["pqSignature"] as? String))),
            for: pqText, publicKey: devicePq.publicKey
        ))
    }
}
