import CryptoKit
import XCTest
@testable import Fatline

/// The one Fatline passkey: what goes to the account service, how long its session lasts here, and what the
/// password manager is told when a passkey opens nothing.
@MainActor
final class FatlineAccountTests: XCTestCase {
    private static let options = #"{"challenge":"q8H2kXv0dYbGmCw3sLr9Tg","rpId":"fatline.example","userVerification":"required","timeout":300000}"#
    private static let session = #"{"token":"tok-1","name":"ada","networks":[{"host":"pine.fatline.example","name":"Pine"},{"host":"HTTP://bad/","name":"Bad"}]}"#
    private static let makeOptions = """
    {"account":"acct-1","challenge":"q8H2kXv0dYbGmCw3sLr9Tg","rp":{"id":"fatline.example","name":"Fatline"},\
    "user":{"id":"AQID","name":"ada","displayName":"ada"},"pubKeyCredParams":[{"type":"public-key","alg":-7}],"timeout":300000}
    """
    private static let pass = #"{"pass":"AAECAwQFBgcICQoLDA0ODw"}"#
    private static let used = PasskeyAssertion(id: Data([9, 9]), clientDataJSON: Data("{}".utf8), authenticatorData: Data([1]), signature: Data([2]))
    private static let made = PasskeyMade(clientDataJSON: Data("{}".utf8), attestationObject: Data([3]), credentialID: Data([7, 7]))

    private final class Seen {
        var uses = 0
        var unknown: [Data] = []
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func account(_ server: FakeNetwork, _ seen: Seen, use: (() throws -> PasskeyAssertion)? = nil) -> FatlineAccount {
        FatlineAccount(FatlineAccountClient(domain: "fatline.example", transport: server.transport), sheet: .init(
            use: { _ in seen.uses += 1; return try use?() ?? Self.used },
            make: { _ in Self.made },
            unknown: { domain, id in
                XCTAssertEqual(domain, "fatline.example")
                seen.unknown.append(id)
            }), now: { seen.now })
    }

    private func refusal(_ work: () async throws -> Void) async -> FatlineAccountRefusal? {
        do { try await work(); return nil } catch { return error as? FatlineAccountRefusal }
    }

    func testThePlaceholderDomainTurnsItOff() {
        XCTAssertNil(FatlineAccountClient.usableDomain(nil))
        XCTAssertNil(FatlineAccountClient.usableDomain(""))
        XCTAssertNil(FatlineAccountClient.usableDomain("example.com"))
        XCTAssertEqual(FatlineAccountClient.usableDomain(" Fatline.Example "), "fatline.example")
    }

    func testSigningInSendsThePasskeysAnswerAndKeepsOnlyUsableHosts() async throws {
        let server = FakeNetwork([(200, Self.options), (200, Self.session)])
        let seen = Seen()
        let session = try await account(server, seen).signIn()
        XCTAssertEqual(server.sent.map { $0.url!.absoluteString },
                       ["https://account.fatline.example/app/options", "https://account.fatline.example/app/signin"])
        let passkey = try XCTUnwrap(try server.json(1)["passkey"] as? [String: String])
        XCTAssertEqual(passkey, Self.used.fields)
        XCTAssertEqual(session.name, "ada")
        XCTAssertEqual(session.networks, [.init(host: "pine.fatline.example", name: "Pine")])
    }

    func testOptionsForAnotherDomainAreRefusedBeforeTheSheet() async {
        let seen = Seen()
        let server = FakeNetwork([(200, Self.options.replacingOccurrences(of: "fatline.example", with: "evil.example"))])
        let refused = await refusal { _ = try await self.account(server, seen).signIn() }
        XCTAssertNotNil(refused)
        XCTAssertEqual(seen.uses, 0)
    }

    func testOneUseOfThePasskeyLastsUntilItEndsOrIsDropped() async throws {
        let round = [(200, Self.options), (200, Self.session)]
        let seen = Seen()
        let account = account(FakeNetwork(round + round + round), seen)
        _ = try await account.signIn()
        seen.now += FatlineAccount.life - 1
        _ = try await account.signIn()
        XCTAssertEqual(seen.uses, 1)
        seen.now += 2
        _ = try await account.signIn()
        XCTAssertEqual(seen.uses, 2)
        account.drop()
        _ = try await account.signIn()
        XCTAssertEqual(seen.uses, 3)
    }

    func testAPassIsForThisDeviceKeyAndNetwork() async throws {
        let server = FakeNetwork([(200, Self.options), (200, Self.session), (200, Self.pass)])
        let pass = try await account(server, Seen()).pass(host: "pine.fatline.example", deviceKey: Data(repeating: 0xab, count: 32), purpose: .signin)
        XCTAssertEqual(pass, "AAECAwQFBgcICQoLDA0ODw")
        XCTAssertEqual(server.sent[2].value(forHTTPHeaderField: "authorization"), "Bearer tok-1")
        XCTAssertEqual(try server.json(2) as? [String: String],
                       ["host": "pine.fatline.example", "deviceKey": String(repeating: "ab", count: 32), "purpose": "signin"])
    }

    func testASessionTheServiceEndedIsStartedAgainOnce() async throws {
        let out = (401, #"{"error":"Sign in again.","code":"signed-out"}"#)
        let round = [(200, Self.options), (200, Self.session)]
        let seen = Seen()
        let pass = try await account(FakeNetwork(round + [out] + round + [(200, Self.pass)]), seen)
            .pass(host: "pine.fatline.example", deviceKey: Data(count: 32), purpose: .signin)
        XCTAssertFalse(pass.isEmpty)
        XCTAssertEqual(seen.uses, 2)

        let again = Seen()
        let refused = await refusal {
            _ = try await self.account(FakeNetwork(round + [out] + round + [out]), again)
                .pass(host: "pine.fatline.example", deviceKey: Data(count: 32), purpose: .signin)
        }
        XCTAssertEqual(refused?.code, "signed-out")
        XCTAssertEqual(again.uses, 2)
    }

    func testOnlyAPasskeyNoAccountHasIsReported() async {
        for (status, code, told) in [(401, "unknown", true), (401, "refused", false), (401, "copied", false),
                                     (401, "too-late", false), (503, "down", false)] {
            let seen = Seen()
            let server = FakeNetwork([(200, Self.options), (status, #"{"error":"No.","code":"\#(code)"}"#)])
            let refused = await refusal { _ = try await self.account(server, seen).signIn() }
            XCTAssertEqual(refused?.code, code)
            XCTAssertEqual(seen.unknown, told ? [Self.used.id] : [], code)
            if told { XCTAssertEqual(refused?.message, "That passkey isn’t in use. Try again.") }
        }
        let seen = Seen()
        let offline = FakeNetwork([.init(body: Self.options), .init(error: URLError(.notConnectedToInternet))])
        let refused = await refusal { _ = try await self.account(offline, seen).signIn() }
        XCTAssertEqual(refused?.code, "unreachable")
        XCTAssertEqual(seen.unknown, [])
    }

    func testClosingTheSheetReportsAndSendsNothing() async {
        let seen = Seen()
        let server = FakeNetwork([(200, Self.options)])
        do {
            _ = try await account(server, seen, use: { throw PasskeySheet.Problem.cancelled }).signIn()
            XCTFail("it was closed")
        } catch { XCTAssertEqual(error as? PasskeySheet.Problem, .cancelled) }
        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(seen.unknown, [])
    }

    func testMakingAnAccountStartsASession() async throws {
        let server = FakeNetwork([(200, Self.makeOptions), (200, Self.session), (200, Self.pass)])
        let seen = Seen()
        let account = account(server, seen)
        _ = try await account.create(name: "ada")
        XCTAssertEqual(try server.json(0)["name"] as? String, "ada")
        let body = try server.json(1)
        XCTAssertEqual(body["account"] as? String, "acct-1")
        XCTAssertEqual((body["passkey"] as? [String: String])?["attestationObject"], "Aw")
        _ = try await account.pass(host: "pine.fatline.example", deviceKey: Data(count: 32), purpose: .link)
        XCTAssertEqual(seen.uses, 0, "making it was the one use")
    }

    /// A passkey is hidden only when the service surely made nothing: after any other answer the account may exist.
    func testANewPasskeyIsReportedOnlyWhenNothingWasMade() async {
        for (code, told) in [("too-late", true), ("refused", true), ("made", false), ("down", false)] {
            let seen = Seen()
            let server = FakeNetwork([(200, Self.makeOptions), (400, #"{"error":"No.","code":"\#(code)"}"#)])
            let refused = await refusal { _ = try await self.account(server, seen).create(name: "ada") }
            XCTAssertEqual(refused?.code, code)
            XCTAssertEqual(seen.unknown, told ? [Data([7, 7])] : [], code)
        }
    }

    // MARK: The network's side

    func testANetworkGetsThePassAndTheNewKeysSignatureOverIt() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let server = FakeNetwork([(200, #"{"fid":7,"username":"ada","role":"member"}"#)])
        let account = try await NetworkClient.fatlineSignIn(host: "demo.example", pass: "the-pass", deviceKey: key, transport: server.transport)
        XCTAssertEqual(account.fid, 7)
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/fatline-account/signin")
        let body = try server.json(0)
        XCTAssertEqual(body["pass"] as? String, "the-pass")
        let text = NetworkMessages.deviceText(host: "demo.example", deviceKey: key.publicKey.rawRepresentation, request: "the-pass")
        let signature = try XCTUnwrap(Data(hex: try XCTUnwrap(body["deviceSignature"] as? String)))
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data(text.utf8)))
    }

    func testOnlyANetworkThatSaysSoTakesIt() async {
        for (body, takes, off) in [(#"{"accounts":true,"fatlineAccount":true}"#, true, false), (#"{"accounts":true}"#, false, false),
                                   (#"{"accounts":true,"fatlineAccount":true,"oldPasskeysOff":true}"#, true, true), ("no", false, false)] {
            let model = NetworkModel(memberships: [], transport: FakeNetwork([(200, body)]).transport)
            let flags = await model.passkeyFlags("demo.example")
            XCTAssertEqual(flags?.fatlineAccount == true, takes)
            XCTAssertEqual(flags?.oldPasskeysOff == true, off)
        }
    }

    func testTheNetworksOwnPasskeyIsTriedWheneverTheFatlineOneCantWork() {
        let tries = SignInScreen.triesOwnPasskey
        XCTAssertTrue(tries(PasskeySheet.Problem.nonePresent))
        for code in ["no-network", "unknown", "unreachable", "refused", "copied", nil] {
            XCTAssertTrue(tries(FatlineAccountRefusal(status: 0, code: code, message: "")), code ?? "429 or 500")
        }
        for code in ["fatline-not-member", "fatline-account-down", "fatline-account-off", "fatline-unknown"] {
            XCTAssertTrue(tries(NetworkRefusal(status: 503, code: code, message: "")), code)
        }
        XCTAssertFalse(tries(PasskeySheet.Problem.cancelled), "closing a sheet brings no other")
        XCTAssertFalse(tries(NetworkRefusal(status: 429, code: nil, message: "")), "the network itself said no")
        XCTAssertFalse(tries(URLError(.timedOut)))
    }

    // MARK: Picking a network

    private func list(_ account: [(String, String)], saved: [(String, String?)] = [], here: Set<String> = []) -> [NetworkChoice] {
        NetworkChoice.list(account: account.map { .init(host: $0.0, name: $0.1) }, saved: saved.compactMap { SavedNetwork(host: $0.0, name: $0.1) },
                           here: here, serves: { $0.hasSuffix(".example") })
    }

    func testTheListIsTheirAccountsOldestFirstThenSavedOnes() {
        let choices = list([("pine.example", "Pine"), ("elm.example", "Elm Street"), ("far.test", "Far")],
                           saved: [("elm.example", "Old name"), ("oak.test", nil)])
        XCTAssertEqual(choices.map(\.host), ["pine.example", "elm.example", "oak.test"], "no other domain's from the account, and each once")
        XCTAssertEqual(choices.map(\.name), ["Pine", "Elm Street", nil], "the account's name wins")
        XCTAssertEqual(choices[2].title, "oak.test")
    }

    func testTheListLeavesOutWhatsHereAlready() {
        XCTAssertEqual(list([("pine.example", "Pine"), ("elm.example", "Elm")], saved: [("oak.test", "Oak")],
                            here: ["pine.example", "oak.test"]).map(\.host), ["elm.example"])
        XCTAssertTrue(list([("pine.example", "Pine")], here: ["pine.example"]).isEmpty)
    }

    func testTwoThatReadTheSameShowTheirAddresses() {
        let choices = list([("a.example", "The Pines"), ("b.example", "the pinés"), ("c.example", "Elm")])
        XCTAssertEqual(NetworkChoice.alike(choices), ["a.example", "b.example"])
    }

    func testOnlyNotBeingAMemberTakesANetworkOffTheList() {
        XCTAssertTrue(NetworkChoice.notTheirs(FatlineAccountRefusal(status: 403, code: "no-network", message: "")))
        XCTAssertTrue(NetworkChoice.notTheirs(NetworkRefusal(status: 403, code: "fatline-not-member", message: "")))
        for problem: any Error in [URLError(.timedOut), NetworkRefusal(status: 503, code: "fatline-account-down", message: ""),
                                   FatlineAccountRefusal(status: 0, code: "unreachable", message: ""), PasskeySheet.Problem.cancelled] {
            XCTAssertFalse(NetworkChoice.notTheirs(problem), "\(problem)")
        }
    }

    func testANetworksPicturesAreOnlyItsOwn() {
        let look = NetworkLook(name: "Pine", icon: "/api/v1/media/a.png", iconDark: "https://evil.example/b.png").on("pine.example")
        XCTAssertEqual(look.icon, "https://pine.example/api/v1/media/a.png")
        XCTAssertNil(look.iconDark)
        XCTAssertNil(NetworkLook(name: nil, icon: "http://pine.example/a.png").on("pine.example").icon)
        XCTAssertNil(NetworkLook(name: nil, icon: "//evil.example/a.png").on("pine.example").icon)
    }

    // MARK: Joining with an invite

    func testTheJoinPassIsAskedForOnceWhateverTheUsername() async throws {
        let taken = (409, #"{"error":"@ada is taken.","code":"username-taken"}"#)
        let server = FakeNetwork([(200, #"{"joinPass":"seat-1","name":"ada"}"#), taken, (403, #"{"error":"Stop here."}"#)])
        let model = NetworkModel(memberships: [], transport: server.transport)
        var asked: [Data] = []
        let started = try await model.startFatlineJoin(host: "elm.example") { asked.append($0); return "the-pass" }
        XCTAssertNil(started.signedIn)
        let joining = try XCTUnwrap(started.joining)
        XCTAssertEqual(try server.json(0)["pass"] as? String, "the-pass")

        for name in ["ada", " Ada2 "] {
            do {
                _ = try await model.finishFatlineJoin(joining, invite: "INVITE12", username: name)
                XCTFail("it was refused")
            } catch { XCTAssertNotNil(error as? NetworkRefusal, "\(error)") }
        }
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(server.sent.map { $0.url!.path() }, ["/api/v1/fatline-account/check", "/api/v1/accounts", "/api/v1/accounts"])
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: asked[0])
        for (index, name) in [(1, "ada"), (2, "ada2")] {
            let body = try server.json(index)
            XCTAssertEqual(body["invite"] as? String, "INVITE12")
            XCTAssertEqual(body["username"] as? String, name)
            XCTAssertEqual((body["fatline"] as? [String: String])?["joinPass"], "seat-1")
            XCTAssertEqual(body["deviceKey"] as? String, asked[0].hex, "the key the seat was given to")
            let text = NetworkMessages.accountText(host: "elm.example", username: name, deviceKey: asked[0],
                                                   issued: try XCTUnwrap(body["issued"] as? Int64))
            let signature = try XCTUnwrap(Data(hex: try XCTUnwrap(body["signature"] as? String)))
            XCTAssertTrue(key.isValidSignature(signature, for: Data(text.utf8)))
        }
    }

    func testAnInviteIsReadFromWhateverWasCopied() {
        for text in ["https://elm.example/i/INVITE12", "INVITE12@elm.example", " https://elm.example/i/INVITE12\n"] {
            let parsed = NetworkModel.parse(text)
            XCTAssertEqual(parsed.host, "elm.example", text)
            XCTAssertEqual(parsed.invite, "INVITE12", text)
            XCTAssertNotNil(InviteLink(host: parsed.host ?? "", code: parsed.invite ?? ""), text)
        }
        XCTAssertNil(NetworkModel.parse("https://elm.example").invite)
        XCTAssertNil(NetworkModel.parse("see you there").invite)
        XCTAssertNil(InviteLink(host: "elm.example", code: ""))
    }

    func testSomeoneWithTheFatlinePasskeyCanGetBackIn() async {
        var membership = NetworkMembership.testMember("linked.example")
        membership.fatlineLinked = true
        let server = FakeNetwork([(200, #"{"passkeys":[]}"#)])
        let only = await NetworkModel(memberships: [membership], transport: server.transport).onlyWayIn("linked.example")
        XCTAssertFalse(only)
        XCTAssertEqual(server.sent.count, 0)
    }

    func testOldPasskeysAreReportedOnceAndAgainWhenTheyreBack() async throws {
        let suite = "old-passkeys-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var told: [[Data]] = []
        let reports = OldPasskeyReports(defaults: defaults) { _, _, accepted in told.append(accepted) }
        let kept = { [NetworkPasskey(id: "BwcH", label: nil, added: 1, used: nil)] }
        var membership = NetworkMembership.testMember("old.example")

        await reports.update(membership) { XCTFail("nothing was turned off"); return [] }
        XCTAssertEqual(told, [])
        membership.oldPasskeysOff = true
        await reports.update(membership, kept: kept)
        await reports.update(membership, kept: kept)
        XCTAssertEqual(told, [[]])
        membership.oldPasskeysOff = nil
        await reports.update(membership) { throw URLError(.timedOut) }
        await reports.update(membership, kept: kept)
        await reports.update(membership, kept: kept)
        XCTAssertEqual(told, [[], [Data([7, 7, 7])]])
    }

    // MARK: Set Up, for someone already in a network

    private func member(_ host: String, linked: Bool?) -> NetworkMembership {
        var membership = NetworkMembership.testMember(host)
        membership.fatlineLinked = linked
        membership.ownDeviceKey = Curve25519.Signing.PrivateKey().rawRepresentation
        membership.username = "ada"
        return membership
    }

    private static func info(linked: Bool?) -> String {
        let said = linked.map { #","fatlineLinked":\#($0)"# } ?? ""
        return #"{"name":"Pine","you":{"fid":7,"username":"ada","displayName":"","bio":"","role":"member","joined":1,"muted":false\#(said)}}"#
    }

    /// Answers by what's asked rather than in order.
    @MainActor private final class Networks {
        var linked: [String: Bool]
        var refuse: Set<String> = []
        private(set) var links: [String] = []

        init(_ linked: [String: Bool]) { self.linked = linked }

        var transport: NetworkClient.Transport {
            { request in
                let (status, body) = await self.answer(request.url!)
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }

        private func answer(_ url: URL) -> (Int, String) {
            let host = url.host()!
            guard url.path().hasSuffix("/fatline-account/link") else { return (200, FatlineAccountTests.info(linked: linked[host])) }
            links.append(host)
            if refuse.contains(host) { return (503, #"{"error":"No.","code":"fatline-account-down"}"#) }
            linked[host] = true
            return (200, #"{"fatlineLinked":true}"#)
        }
    }

    func testSetUpIsOnlyForANetworkThatTakesItAndHasNone() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "set-up-\(UUID().uuidString)"))
        let host = try XCTUnwrap(NetworkClient.associatedDomain).replacingOccurrences(of: "*.", with: "pine.")
        try XCTSkipUnless(NetworkClient.ownPasskeySheetServes(host))
        let setUp = FatlineSetUp(account: account(FakeNetwork([(200, Self.options)]), Seen()), defaults: defaults)
        XCTAssertTrue(setUp.isDue(member(host, linked: false)))
        XCTAssertFalse(setUp.isDue(member(host, linked: true)))
        XCTAssertFalse(setUp.isDue(member(host, linked: nil)), "a network with the switch off says nothing")
        XCTAssertFalse(setUp.isDue(member("pine.elsewhere.test", linked: false)))
        XCTAssertFalse(FatlineSetUp(account: nil, defaults: defaults).isDue(member(host, linked: false)))

        XCTAssertFalse(setUp.asked)
        setUp.ask()
        XCTAssertTrue(FatlineSetUp(account: nil, defaults: defaults).asked, "once per install")
    }

    func testRequiredSetUpIsPutOffOnlyAfterItFails() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "set-up-\(UUID().uuidString)"))
        let host = try XCTUnwrap(NetworkClient.associatedDomain).replacingOccurrences(of: "*.", with: "pine.")
        try XCTSkipUnless(NetworkClient.ownPasskeySheetServes(host))
        var asked = member(host, linked: false)
        let server = FakeNetwork([(200, Self.options), (200, Self.options), (200, Self.options)])
        let setUp = FatlineSetUp(account: account(server, Seen(), use: { throw PasskeySheet.Problem.cancelled }), defaults: defaults)
        XCTAssertFalse(setUp.isRequired(asked), "the network hasn't said so")
        asked.setUpRequired = true
        XCTAssertTrue(setUp.isRequired(asked))
        var linked = asked
        linked.fatlineLinked = true
        XCTAssertFalse(setUp.isRequired(linked))

        let model = NetworkModel(memberships: [asked], transport: Networks([host: false]).transport)
        setUp.continueForNow(host)
        XCTAssertTrue(setUp.isRequired(asked), "nothing has failed")
        await setUp.run(host, model: model)
        XCTAssertFalse(setUp.canContinue, "closing the sheet isn't failing")
        await setUp.run(host, model: model)
        XCTAssertTrue(setUp.canContinue, "but nobody is locked out")
        XCTAssertFalse(setUp.showing, "the required screen says it, not the sheet")

        setUp.continueForNow(host)
        XCTAssertFalse(setUp.isRequired(asked))
        XCTAssertTrue(setUp.asked, "so the row shows")
        XCTAssertFalse(FatlineSetUp(account: account(server, Seen()), defaults: defaults).isRequired(asked), "kept across launches")
        XCTAssertFalse(setUp.isRequired(asked, now: .now.addingTimeInterval(86_000)))
        XCTAssertTrue(setUp.isRequired(asked, now: .now.addingTimeInterval(86_401)), "a day later it asks again")
        XCTAssertTrue(setUp.isRequired(asked, now: .now.addingTimeInterval(-3_600)), "a clock set back doesn't stretch it")
    }

    func testWhatTheNetworkRequiresIsRead() throws {
        let said = #"{"name":"Pine","setUpRequired":true,"you":{"fid":7,"username":"ada","displayName":"","bio":"","role":"member","joined":1,"muted":false,"fatlineLinked":false}}"#
        XCTAssertEqual(try JSONDecoder().decode(NetworkInfo.self, from: Data(said.utf8)).setUpRequired, true)
        XCTAssertNil(try JSONDecoder().decode(NetworkInfo.self, from: Data(Self.info(linked: false).utf8)).setUpRequired)
    }

    func testSetUpMakesOnePasskeyAndLinksOnlyNetworksThatTakeIt() async throws {
        let domain = try XCTUnwrap(NetworkClient.associatedDomain).replacingOccurrences(of: "*.", with: "")
        let (pine, elm, oak, ash) = ("pine.\(domain)", "elm.\(domain)", "oak.\(domain)", "ash.\(domain)")
        try XCTSkipUnless(NetworkClient.ownPasskeySheetServes(pine))
        let networks = Networks([pine: false, elm: false, ash: false])
        networks.refuse = [ash]
        let model = NetworkModel(memberships: [member(pine, linked: false), member(ash, linked: false), member(elm, linked: nil), member(oak, linked: nil)],
                                 transport: networks.transport)
        // No passkey here: made at once, with the username from this network, and used for each pass.
        let server = FakeNetwork([(200, Self.options), (200, Self.makeOptions), (200, Self.session), (200, Self.pass), (200, Self.pass), (200, Self.pass)])
        let seen = Seen()
        let account = account(server, seen, use: { throw PasskeySheet.Problem.nonePresent })
        try await FatlineSetUp.setUp(pine, model: model, account: account)

        XCTAssertEqual(server.sent.map { $0.url!.lastPathComponent }, ["options", "options", "create", "pass", "pass", "pass"])
        XCTAssertEqual(try server.json(1)["name"] as? String, "ada")
        XCTAssertEqual(networks.links, [pine, ash, elm], "oak has the switch off")
        XCTAssertEqual(model.memberships.map(\.fatlineLinked), [true, false, true, nil])
        XCTAssertEqual(try server.json(3)["purpose"] as? String, "link")
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: try XCTUnwrap(model.memberships[0].ownDeviceKey)).publicKey
        XCTAssertEqual(try server.json(3)["deviceKey"] as? String, key.rawRepresentation.map { String(format: "%02x", $0) }.joined())
    }

    /// The account service takes no `!7`, which is how a network says someone has no username.
    func testSomeoneWithNoUsernameCanSetUp() {
        var none = member("pine.example", linked: false), shown = member("elm.example", linked: false)
        none.username = nil
        shown.username = "!\(shown.fid)"
        let model = NetworkModel(memberships: [none, shown, member("oak.example", linked: false)], transport: Networks([:]).transport)
        XCTAssertEqual(model.passkeyName(on: "pine.example"), "member-\(none.fid)")
        XCTAssertEqual(model.passkeyName(on: "elm.example"), "member-\(shown.fid)")
        XCTAssertEqual(model.passkeyName(on: "oak.example"), "ada")
        XCTAssertNil(model.passkeyName(on: "ash.example"))
    }

    func testOnlyALinkToANetworkThatsNotHereWaits() throws {
        let model = NetworkModel(memberships: [member("pine.example", linked: true)], transport: Networks([:]).transport)
        XCTAssertFalse(model.linkWaits)
        _ = model.open(try XCTUnwrap(URL(string: "fatline://open?network=pine.example")))
        XCTAssertFalse(model.linkWaits)
        _ = model.open(try XCTUnwrap(URL(string: "fatline://open?network=elm.example")))
        XCTAssertTrue(model.linkWaits)
        XCTAssertEqual(model.takeLinkedSignInHost(), "elm.example")
        XCTAssertFalse(model.linkWaits)
    }

    func testClosingThePasskeySheetMakesNothing() async throws {
        let server = FakeNetwork([(200, Self.options)])
        let model = NetworkModel(memberships: [member("pine.example", linked: false)], transport: Networks([:]).transport)
        do {
            try await FatlineSetUp.setUp("pine.example", model: model,
                                         account: account(server, Seen(), use: { throw PasskeySheet.Problem.cancelled }))
            XCTFail("it was closed")
        } catch { XCTAssertEqual(error as? PasskeySheet.Problem, .cancelled) }
        XCTAssertEqual(server.sent.count, 1)
    }

    func testTryingAgainUsesThePasskeyAlreadyMade() async throws {
        let host = "pine.example"
        let networks = Networks([host: false])
        networks.refuse = [host]
        let model = NetworkModel(memberships: [member(host, linked: false)], transport: networks.transport)
        let server = FakeNetwork([(200, Self.options), (200, Self.makeOptions), (200, Self.session), (200, Self.pass), (200, Self.pass)])
        let account = account(server, Seen(), use: { throw PasskeySheet.Problem.nonePresent })
        do {
            try await FatlineSetUp.setUp(host, model: model, account: account)
            XCTFail("the network is down")
        } catch { XCTAssertEqual((error as? NetworkRefusal)?.code, "fatline-account-down") }
        XCTAssertEqual(model.memberships[0].fatlineLinked, false)
        networks.refuse = []
        try await FatlineSetUp.setUp(host, model: model, account: account)
        XCTAssertEqual(server.sent.filter { $0.url!.path().hasSuffix("create") }.count, 1)
        XCTAssertEqual(model.memberships[0].fatlineLinked, true)
    }
}
