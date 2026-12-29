import CryptoKit
import XCTest
@testable import Fatline

/// Accounts a network keeps itself, and passkeys (docs/NETWORK.md, Accounts and Passkeys): the texts a
/// device key signs match the network's own byte for byte, the requests carry what the routes take, and
/// a membership keeps its own device key beside an older member's.
final class NetworkAccountsTests: XCTestCase {
    /// Made by network/src/protocol/approvals.ts (`accountText`, `deviceText`) and @noble/curves'
    /// Ed25519 from the seed 0x01…0x20, so both sides sign the same bytes.
    private enum Vector {
        static let seed = Data(hex: "0x0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20")!
        static let publicKey = "0x79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664"
        static let account = "Fatline account\nnetwork: social.example.com\nusername: ada\nkey: 0x79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664\nissued: 1778000000"
        static let accountSignature = "0x4f52700c05c3f235d0200021e43b4c4cb59f902a0b173ac0ca01a4a744d6d6dea963c4a882a6a167b44bdd3e9511bfd05dac8545e1afe5ecc4a50276bedd4e09"
        static let device = "Fatline device\nnetwork: friends.example.com\nkey: 0x79b5562e8fe654f94078b112e8a98ba7901f853ae695bed7e0e3910bad049664\nrequest: q8H2kXv0dYbGmCw3sLr9Tg"
        static let deviceSignature = "0x33c52ecc044bef3bb5cb4c08c5234a0b7f7fe5ce6961cb9968f7a2de0ee8a8a9d1ae4035386cc1e61f745658b36f6241618b0b71750cb8464a2746c035d0e20d"
    }

    private func verifies(_ signature: String, _ text: String, by key: Data) throws -> Bool {
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: key)
        return publicKey.isValidSignature(try XCTUnwrap(Data(hex: signature)), for: Data(text.utf8))
    }

    func testAdminLinksStayOnTheNetworkOrigin() async throws {
        let host = "admin-link.example"
        let membership = NetworkMembership(host: host, fid: 1, key: Data(), issued: 1, approval: "", status: .approved, token: "session")
        for (origin, allowed) in [("https://admin-link.example", true), ("https://admin-link.example:443", true),
                                  ("https://elsewhere.example", false), ("http://admin-link.example", false),
                                  ("https://admin-link.example:8443", false), ("https://user@admin-link.example", false)] {
            let link = origin + "/admin/login?token=fixture"
            let server = FakeNetwork([(200, #"{"url":"\#(link)"}"#)])
            let client = NetworkClient(membership: membership, transport: server.transport)
            do {
                let opened = try await client.adminLink()
                XCTAssertTrue(allowed)
                XCTAssertEqual(opened.absoluteString, link)
            } catch NetworkError.server(let status, _) {
                XCTAssertEqual(status, 0)
                XCTAssertFalse(allowed)
            }
        }
    }

    // MARK: What's signed

    func testTheSignedTextsMatchTheNetworksOwn() throws {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Vector.seed)
        let publicKey = key.publicKey.rawRepresentation
        XCTAssertEqual(publicKey.hex, Vector.publicKey)
        XCTAssertEqual(NetworkMessages.deviceText(host: "friends.example.com", deviceKey: publicKey, request: "q8H2kXv0dYbGmCw3sLr9Tg"),
                       Vector.device)
        // The network's signatures over those bytes check out here, and this app's do there.
        XCTAssertTrue(try verifies(Vector.deviceSignature, Vector.device, by: publicKey))
        XCTAssertTrue(try verifies(try key.signature(for: Data(Vector.device.utf8)).hex, Vector.device, by: publicKey))
    }

    // MARK: The network's root

    func testTheRootSaysWhetherTheNetworkKeepsAccounts() async throws {
        let server = FakeNetwork([(200, #"{"fatline":"network","version":1,"accounts":true}"#), (200, #"{"fatline":"network","version":1}"#)])
        let keeps = try await NetworkClient.keepsAccounts(host: "demo.example", transport: server.transport)
        XCTAssertTrue(keeps)
        let older = try await NetworkClient.keepsAccounts(host: "demo.example", transport: server.transport)
        XCTAssertFalse(older)
        XCTAssertEqual(server.sent[0].url?.absoluteString, "https://demo.example/api/v1/")
    }

    func testAnAccountsDeviceJoinsWithNoCustodyApprovalAndKeepsItsKey() async throws {
        let device = Curve25519.Signing.PrivateKey()
        let signer = NetworkDeviceSigner(fid: 1_000_000_000_007, key: device.rawRepresentation)
        let server = FakeNetwork([(200, #"{"status":"approved"}"#)])
        let joined = try await NetworkClient.joinTellingPush(host: "demo.example", signer: signer, push: nil,
                                                             transport: server.transport).membership
        XCTAssertEqual(joined.status, .approved)
        XCTAssertEqual(joined.fid, 1_000_000_000_007)
        XCTAssertEqual(joined.ownDeviceKey, device.rawRepresentation, "the device key is this network's alone, so it goes with the membership")
        let body = try server.json(0)
        XCTAssertNil(body["deviceApproval"], "no custody deviceApproval is sent")
        XCTAssertEqual(body["fid"] as? UInt64, 1_000_000_000_007)
        XCTAssertEqual(body["deviceKey"] as? String, device.publicKey.rawRepresentation.hex)
        let approval = try XCTUnwrap(body["networkApproval"] as? [String: Any])
        let networkKey = try XCTUnwrap(Data(hex: try XCTUnwrap(body["networkKey"] as? String)))
        let text = NetworkMessages.networkKeyText(host: "demo.example", fid: 1_000_000_000_007, networkKey: networkKey,
                                                  issued: try XCTUnwrap(approval["issued"] as? Int64))
        XCTAssertTrue(try verifies(try XCTUnwrap(approval["signature"] as? String), text, by: device.publicKey.rawRepresentation))
        XCTAssertEqual(joined.ownSigner?.fid, 1_000_000_000_007)
    }

    func testAMembershipSavedBeforeAccountsStillReads() throws {
        let saved = #"[{"host":"pine.example","fid":3,"key":"AQID","issued":1,"approval":"0x01","status":"approved","isAdmin":false}]"#
        let memberships = try JSONDecoder().decode([NetworkMembership].self, from: Data(saved.utf8))
        XCTAssertEqual(memberships.first?.host, "pine.example")
        XCTAssertNil(memberships.first?.ownDeviceKey)
        XCTAssertNil(memberships.first?.accounts)
        // And one with its own key keeps it through a save.
        var own = memberships[0]
        own.ownDeviceKey = Data(repeating: 7, count: 32)
        own.username = "ada"
        own.accounts = true
        let again = try JSONDecoder().decode(NetworkMembership.self, from: JSONEncoder().encode(own))
        XCTAssertEqual(again.ownDeviceKey, own.ownDeviceKey)
        XCTAssertEqual(again.username, "ada")
        XCTAssertEqual(again.accounts, true)
    }

    func testABrowserIsApprovedWithTheMembershipsOwnKey() throws {
        let link = try XCTUnwrap(BrowserLink(URL(string: "https://demo.example/w/0x\(String(repeating: "ab", count: 32))?name=Chrome&t=\(Int(Date.now.timeIntervalSince1970))")!))
        var own = NetworkMembership(host: "demo.example", fid: 1_000_000_000_007, key: Data(), issued: 0, approval: "", status: .approved)
        own.ownDeviceKey = Data(repeating: 7, count: 32)
        XCTAssertEqual(link.membership(in: [own]).map(\.host), .success("demo.example"))
        own.ownDeviceKey = nil
        XCTAssertEqual(link.membership(in: [own]), .failure(.notMember))
    }

    // MARK: Passkeys

    func testSigningInWithAPasskeySendsTheAnswerAndTheNewKeysOwnSignature() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let server = FakeNetwork([
            (200, #"{"challenge":"q8H2kXv0dYbGmCw3sLr9Tg","rpId":"demo.example","userVerification":"required","timeout":300000}"#),
            (200, #"{"fid":1000000000007,"username":"ada","role":"member"}"#),
        ])
        let options = try await NetworkClient.passkeySignInOptions(host: "demo.example", deviceKey: key.publicKey.rawRepresentation,
                                                                   transport: server.transport)
        XCTAssertEqual(try server.json(0)["deviceKey"] as? String, key.publicKey.rawRepresentation.hex)
        let assertion = PasskeyAssertion(id: Data([0xfb, 0xff, 1]), clientDataJSON: Data("{}".utf8), authenticatorData: Data([1, 2, 3]),
                                         signature: Data([0x30, 0x45]))
        let account = try await NetworkClient.passkeySignIn(host: "demo.example", challenge: options.challenge, assertion: assertion,
                                                            deviceKey: key, transport: server.transport)
        XCTAssertEqual(account.fid, 1_000_000_000_007)
        XCTAssertEqual(server.sent[1].url?.path(), "/api/v1/passkeys/signin")
        let body = try server.json(1)
        XCTAssertEqual(body["id"] as? String, "-_8B", "bytes go as base64url without padding")
        XCTAssertEqual(body["clientDataJSON"] as? String, "e30")
        XCTAssertEqual(body["authenticatorData"] as? String, "AQID")
        XCTAssertEqual(body["signature"] as? String, "MEU")
        XCTAssertEqual(body["deviceKey"] as? String, key.publicKey.rawRepresentation.hex)
        let text = NetworkMessages.deviceText(host: "demo.example", deviceKey: key.publicKey.rawRepresentation, request: "q8H2kXv0dYbGmCw3sLr9Tg")
        XCTAssertTrue(try verifies(try XCTUnwrap(body["deviceSignature"] as? String), text, by: key.publicKey.rawRepresentation))
    }

    /// The app's own sheet serves the build's `FATLINE_ASSOCIATED_DOMAIN`, as its entitlements name it.
    func testTheOwnPasskeySheetServesTheAssociatedDomain() {
        let wild = "*.example.com"
        XCTAssertTrue(NetworkClient.ownPasskeySheetServes("social.example.com", domain: wild))
        XCTAssertTrue(NetworkClient.ownPasskeySheetServes("Social.Example.COM", domain: wild))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("example.com", domain: wild), "a wildcard is for the domain's hosts")
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("social.example.com:8787", domain: wild))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("badexample.com", domain: wild))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("social.example.net", domain: wild))
        XCTAssertTrue(NetworkClient.ownPasskeySheetServes("social.example.com", domain: "social.example.com"))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("other.social.example.com", domain: "social.example.com"))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("social.example.com", domain: nil))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("social.example.com", domain: ""))
        XCTAssertFalse(NetworkClient.ownPasskeySheetServes("social.example.com", domain: "*."))
    }

    func testAPasskeyForAnotherHostIsntAsked() async throws {
        let server = FakeNetwork([(200, #"{"challenge":"q8H2kXv0dYbGmCw3sLr9Tg","rpId":"evil.example","userVerification":"required","timeout":1}"#)])
        do {
            _ = try await NetworkClient.passkeySignInOptions(host: "demo.example", deviceKey: Data(repeating: 1, count: 32), transport: server.transport)
            XCTFail("a passkey belongs to the network's own host")
        } catch {}
    }

    func testMakingAPasskeySendsWhatTheSheetMade() async throws {
        var membership = NetworkMembership(host: "demo.example", fid: 1_000_000_000_007, key: Data(), issued: 0, approval: "", status: .approved)
        membership.token = "session"
        let server = FakeNetwork([
            (200, #"{"challenge":"AAEC","rp":{"id":"demo.example","name":"Stories"},"user":{"id":"BwgJ","name":"ada","displayName":"ada"},"pubKeyCredParams":[{"type":"public-key","alg":-7}],"excludeCredentials":[{"type":"public-key","id":"AQ"}],"authenticatorSelection":{"residentKey":"required","userVerification":"required"},"attestation":"none","timeout":300000}"#),
            (201, #"{"id":"AQ","added":1778000000,"label":null}"#),
            (200, #"{"passkeys":[{"id":"AQ","label":null,"added":1778000000,"used":null,"synced":true}]}"#),
            (204, ""),
        ])
        let client = NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero, answers: NetworkAnswers())
        let options = try await client.passkeyOptions()
        XCTAssertEqual(options.rp.id, "demo.example")
        XCTAssertEqual(options.excludeCredentials?.map(\.id), ["AQ"])
        let kept = try await client.addPasskey(PasskeyMade(clientDataJSON: Data("{}".utf8), attestationObject: Data([0xa3])))
        XCTAssertEqual(kept.id, "AQ")
        XCTAssertEqual(try server.json(1)["clientDataJSON"] as? String, "e30")
        XCTAssertEqual(try server.json(1)["attestationObject"] as? String, "ow")
        let list = try await client.passkeys()
        XCTAssertEqual(list.map(\.id), ["AQ"])
        try await client.removePasskey("AQ")
        XCTAssertEqual(server.sent[3].httpMethod, "DELETE")
        XCTAssertEqual(server.sent[3].url?.path(), "/api/v1/passkeys/AQ")
        XCTAssertEqual(server.sent[3].value(forHTTPHeaderField: "authorization"), "Bearer session")
    }

    // MARK: Post-quantum sign-in

    func testFeaturesHeaderIncludesPQ() {
        let features = Set((NetworkClient.featuresHeader ?? "").split(separator: ",").map(String.init))
        XCTAssertTrue(features.contains("pq"))
    }

    func testPasskeySignInJoinAndSessionCarryPQFieldsAndRecordAnswers() async throws {
        let deviceKey = Curve25519.Signing.PrivateKey()
        let devicePq = try PQKey.make()
        let server = FakeNetwork([
            (200, #"{"fid":1000000000007,"username":"ada","role":"member","pq":true}"#),
            (200, #"{"status":"approved","pq":true}"#),
            (200, #"{"token":"tok","expires":1999999999,"pq":true}"#),
        ])
        let assertion = PasskeyAssertion(id: Data([1, 2]), clientDataJSON: Data("{}".utf8),
                                         authenticatorData: Data([3, 4]), signature: Data([5, 6]))
        let account = try await NetworkClient.passkeySignIn(
            host: "demo.example", challenge: "chal-1", assertion: assertion,
            deviceKey: deviceKey, devicePqKey: devicePq, transport: server.transport
        )
        XCTAssertEqual(account.pq, true)
        let signinBody = try server.json(0)
        XCTAssertEqual(signinBody["devicePqKey"] as? String, devicePq.publicKey.hex)
        let devicePqText = NetworkMessages.deviceText(
            host: "demo.example", deviceKey: deviceKey.publicKey.rawRepresentation,
            request: "chal-1", pq: devicePq.hash
        )
        XCTAssertTrue(PQKey.verify(
            try XCTUnwrap(Data(hex: try XCTUnwrap(signinBody["devicePqSignature"] as? String))),
            for: devicePqText, publicKey: devicePq.publicKey
        ))

        let membership = try await NetworkClient.joinWithDeviceKey(
            host: "demo.example", fid: account.fid, username: account.username,
            deviceKey: deviceKey, devicePqKey: devicePq, devicePqOn: account.pq == true,
            transport: server.transport
        )
        XCTAssertEqual(membership.pqSeed?.count, PQKey.seedBytes)
        XCTAssertEqual(membership.pqOn, true)
        XCTAssertEqual(membership.ownDevicePqSeed, devicePq.seed)
        XCTAssertEqual(membership.devicePqOn, true)

        let joinBody = try server.json(1)
        XCTAssertEqual(joinBody["devicePqKey"] as? String, devicePq.publicKey.hex)
        let approval = try XCTUnwrap(joinBody["networkApproval"] as? [String: Any])
        let netPq = try PQKey(seed: XCTUnwrap(membership.pqSeed))
        XCTAssertEqual(approval["pq"] as? String, netPq.hash.hex)
        let netKeyData = try XCTUnwrap(Data(hex: try XCTUnwrap(joinBody["networkKey"] as? String)))
        let netPqText = NetworkMessages.networkKeyText(
            host: "demo.example", fid: account.fid, networkKey: netKeyData,
            issued: try XCTUnwrap(approval["issued"] as? Int64), pq: netPq.hash
        )
        XCTAssertTrue(PQKey.verify(
            try XCTUnwrap(Data(hex: try XCTUnwrap(approval["pqSignature"] as? String))),
            for: netPqText, publicKey: devicePq.publicKey
        ))

        let sessionBody = try server.json(2)
        XCTAssertEqual(sessionBody["pqKey"] as? String, netPq.publicKey.hex)
        let sessionText = NetworkMessages.sessionText(
            host: "demo.example", fid: account.fid,
            issued: try XCTUnwrap(sessionBody["issued"] as? Int64),
            nonce: try XCTUnwrap(sessionBody["nonce"] as? String)
        )
        XCTAssertTrue(PQKey.verify(
            try XCTUnwrap(Data(hex: try XCTUnwrap(sessionBody["pqSignature"] as? String))),
            for: sessionText, publicKey: netPq.publicKey
        ))
    }

    func testJoinOmitsNetworkApprovalPqWhenDevicePqIsNotOnServer() async throws {
        let device = Curve25519.Signing.PrivateKey()
        let devicePq = try PQKey.make()
        let signer = NetworkDeviceSigner(fid: 7, key: device.rawRepresentation, pqSeed: devicePq.seed, pqOn: false)
        let server = FakeNetwork([(200, #"{"status":"approved"}"#)])
        let joined = try await NetworkClient.joinTellingPush(
            host: "demo.example", signer: signer, push: nil, transport: server.transport
        ).membership
        XCTAssertNil(joined.pqOn)
        XCTAssertNil(joined.devicePqOn)
        let body = try server.json(0)
        let approval = try XCTUnwrap(body["networkApproval"] as? [String: Any])
        XCTAssertNil(approval["pq"], "networkApproval.pq is only sent when the server has the device's PQ hash")
    }

    func testMendKeyTakesNewNetworkPQAndKeepsDevicePQ() throws {
        var old = NetworkMembership(
            host: "demo.example", fid: 7, key: Data(repeating: 1, count: 32), issued: 1, approval: "0x01",
            status: .approved, ownDeviceKey: Data(repeating: 2, count: 32),
            pqSeed: Data(repeating: 3, count: 32), pqOn: false,
            ownDevicePqSeed: Data(repeating: 4, count: 32), devicePqOn: true
        )
        let fresh = NetworkMembership(
            host: "demo.example", fid: 7, key: Data(repeating: 5, count: 32), issued: 2, approval: "0x02",
            status: .approved, token: "t", expires: 9,
            pqSeed: Data(repeating: 6, count: 32), pqOn: true
        )
        old.mendKey(from: fresh)
        XCTAssertEqual(old.pqSeed, Data(repeating: 6, count: 32))
        XCTAssertEqual(old.pqOn, true)
        XCTAssertEqual(old.ownDevicePqSeed, Data(repeating: 4, count: 32))
        XCTAssertEqual(old.devicePqOn, true)
    }

    func testTheWebPageHandsBackOnlyAPasskeysAnswer() throws {
        let answer = try XCTUnwrap(PasskeyAssertion(callback: URL(string: "fatline://signedin?network=friends.example.com%3A8443&id=AQ&clientDataJSON=Ag&authenticatorData=Aw&signature=BA")!))
        XCTAssertEqual([answer.id, answer.clientDataJSON, answer.authenticatorData, answer.signature], [1, 2, 3, 4].map { Data([$0]) })
        for wrong in ["fatline://signedin?network=friends.example.com&fid=3&username=ada",
                      "fatline://joined?id=AQ&clientDataJSON=Ag&authenticatorData=Aw&signature=BA",
                      "https://signedin?id=AQ&clientDataJSON=Ag&authenticatorData=Aw&signature=BA"] {
            XCTAssertNil(PasskeyAssertion(callback: URL(string: wrong)!), wrong)
        }
    }
}
