import CryptoKit
import XCTest
@testable import Fatline

/// The phone's side of the relay and of a network's `/me/push`, against stand-ins that record what
/// was sent (docs/NETWORK.md).
final class PushRelayTests: XCTestCase {
    private let handle = PushRelay.Handle(handle: String(repeating: "h", count: 22), secret: String(repeating: "s", count: 43))
    /// The Simulator's tokens are 80 bytes, a phone's 32.
    private let token = Data((0..<80).map { UInt8($0) })

    private func relay(_ server: FakeNetwork) -> PushRelay {
        PushRelay(origin: URL(string: "https://push.example.net")!, transport: server.transport)
    }

    private let standardRelay = PushRelay(origin: URL(string: "https://push.example.net")!)

    private func answer(_ handle: PushRelay.Handle) -> String {
        "{\"handle\":\"\(handle.handle)\",\"secret\":\"\(handle.secret)\"}"
    }

    // MARK: The relay

    func testRegisteringSendsTheTokenAsHexAndKeepsTheHandle() async throws {
        let server = FakeNetwork([(201, answer(handle))])
        let got = try await relay(server).register(token: token, environment: .sandbox, app: "com.example.fatline.dev")
        XCTAssertEqual(got, handle)
        XCTAssertEqual(server.sent[0].httpMethod, "POST")
        XCTAssertEqual(server.sent[0].url?.absoluteString, "https://push.example.net/handles")
        XCTAssertEqual(server.sent[0].value(forHTTPHeaderField: "content-type"), "application/json")
        XCTAssertNil(server.sent[0].value(forHTTPHeaderField: "authorization"))
        let body = try server.json(0)
        XCTAssertEqual(body["token"] as? String, PushRelay.hex(token))
        XCTAssertEqual((body["token"] as? String)?.count, 160)
        XCTAssertEqual(body["env"] as? String, "sandbox")
        XCTAssertEqual(body["app"] as? String, "com.example.fatline.dev")
    }

    func testAHandleThatCouldReachAnotherPathIsRefused() async throws {
        for bad in [PushRelay.Handle(handle: "../../admin/xxxxxxxxxxx", secret: handle.secret),
                    PushRelay.Handle(handle: String(repeating: "h", count: 21), secret: handle.secret),
                    PushRelay.Handle(handle: handle.handle, secret: "short")] {
            let server = FakeNetwork([(201, answer(bad))])
            do {
                _ = try await relay(server).register(token: token, app: "com.example.fatline")
                XCTFail("Took \(bad)")
            } catch {
                XCTAssertEqual(error as? PushRelay.Problem, .unreadable)
            }
            // And a saved one like it is never put in a path.
            let refreshed = try await relay(FakeNetwork([FakeNetwork.Answer]())).refresh(bad, token: token)
            XCTAssertFalse(refreshed)
        }
    }

    func testTheRelaysWordsComeBackWhenItSaysNo() async throws {
        let server = FakeNetwork([(400, "{\"message\":\"Invalid registration.\"}")])
        do {
            _ = try await relay(server).register(token: Data(), app: "com.example.fatline")
            XCTFail("Registered")
        } catch {
            XCTAssertEqual(error as? PushRelay.Problem, .refused(status: 400, message: "Invalid registration."))
        }
    }

    func testRefreshingSendsTheSecretAndSaysWhenTheHandleIsGone() async throws {
        let server = FakeNetwork([(204, ""), (404, "{\"message\":\"No such handle.\"}")])
        let relay = relay(server)
        let first = try await relay.refresh(handle, token: token)
        let second = try await relay.refresh(handle, token: token)
        XCTAssertTrue(first)
        XCTAssertFalse(second)
        XCTAssertEqual(server.sent[0].httpMethod, "PUT")
        XCTAssertEqual(server.sent[0].url?.path(), "/handles/\(handle.handle)")
        XCTAssertEqual(server.sent[0].value(forHTTPHeaderField: "authorization"), "Bearer \(handle.secret)")
        XCTAssertEqual(try server.json(0)["token"] as? String, PushRelay.hex(token))
    }

    func testRemovingCountsGoneAsDone() async throws {
        let server = FakeNetwork([(204, ""), (404, ""), (401, "{\"message\":\"Wrong secret.\"}")])
        let relay = relay(server)
        try await relay.remove(handle)
        try await relay.remove(handle)
        XCTAssertEqual(server.sent[0].httpMethod, "DELETE")
        XCTAssertNil(server.sent[0].httpBody)
        do {
            try await relay.remove(handle)
            XCTFail("Removed with a wrong secret")
        } catch {
            XCTAssertEqual(error as? PushRelay.Problem, .refused(status: 401, message: "Wrong secret."))
        }
    }

    func testNotReachingTheRelayIsItsOwnProblem() async throws {
        let relay = PushRelay(origin: URL(string: "https://push.example.net")!) { _ in throw URLError(.notConnectedToInternet) }
        do {
            _ = try await relay.register(token: token, app: "com.example.fatline")
            XCTFail("Registered")
        } catch {
            XCTAssertEqual(error as? PushRelay.Problem, .unreachable)
        }
    }

    func testTheRelayAddressHasNoTrailingSlash() {
        XCTAssertEqual(PushRelay(origin: URL(string: "https://push.example.net/")!).address, "https://push.example.net")
    }

    /// `FATLINE_PUSH_RELAY`: an https address, or no relay and no push.
    func testTheBuildSettingNamesTheRelay() {
        XCTAssertEqual(PushRelay.relay(from: "https://push.example.net")?.address, "https://push.example.net")
        XCTAssertEqual(PushRelay.relay(from: " https://push.example.net/ ")?.address, "https://push.example.net")
        for none in [nil, "", " ", "http://push.example.net", "push.example.net", "https://"] {
            XCTAssertNil(PushRelay.relay(from: none), none ?? "nil")
        }
    }

    // MARK: The network

    private func target(_ choices: PushChoices = PushChoices()) -> PushTarget {
        PushTarget.make(host: "pine.example.net", name: "Pine Street", relay: standardRelay, handle: handle, choices: choices)
    }

    func testEachNetworkGetsItsOwnKey() {
        let one = target(), two = target()
        XCTAssertEqual(one.key.count, 32)
        XCTAssertNotEqual(one.key, two.key)
        XCTAssertEqual(one.symmetricKey.bitCount, 256)
    }

    func testPuttingPushSendsTheRelayHandleKeyAndChoices() async throws {
        let server = FakeNetwork([(204, "")])
        var membership = NetworkMembership(host: "pine.example.net", fid: 3, key: Data(repeating: 1, count: 32), issued: 0,
                                           approval: "", status: .approved)
        membership.token = "session"
        let client = NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero)
        let target = target(PushChoices(level: .replies, requests: false, reports: true))
        try await client.setPush(target)
        XCTAssertEqual(server.sent[0].httpMethod, "PUT")
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/me/push")
        XCTAssertEqual(server.sent[0].value(forHTTPHeaderField: "authorization"), "Bearer session")
        let body = try server.json(0)
        XCTAssertEqual(body["relay"] as? String, "https://push.example.net")
        XCTAssertEqual(body["handle"] as? String, handle.handle)
        XCTAssertEqual(body["key"] as? String, target.key.hex)
        XCTAssertEqual((body["key"] as? String)?.count, 66, "0x and 64 hex digits, as the network checks")
        XCTAssertEqual(body["level"] as? String, "replies")
        XCTAssertEqual(body["requests"] as? Bool, false)
        XCTAssertEqual(body["reports"] as? Bool, true)
        XCTAssertEqual(body["tz"] as? String, TimeZone.current.identifier, "Where this iPhone is, for when summaries go")
        XCTAssertNil(body["secret"], "The network never gets the relay's secret")
    }

    func testTheNetworkHearsLobbyOnlyWhenItsOn() {
        XCTAssertNil(target().pushFields["lobby"], "off is left out, which a network reads as off and an older one ignores")
        XCTAssertEqual(target(PushChoices(lobby: true)).pushFields["lobby"] as? Bool, true)
    }

    func testANewDeviceHearsTwiceADay() {
        XCTAssertEqual(PushChoices().level, .digest)
        XCTAssertEqual(PushChoices.Level.allCases.first, .digest, "First in Settings")
        XCTAssertEqual(PushChoices.Level.digest.title, "Twice a day")
        XCTAssertEqual(target().pushFields["level"] as? String, "digest")
    }

    func testAJoinsPushCarriesTheTimeZone() {
        let fields = PushTarget.make(host: "pine.example.net", name: "Pine Street", relay: standardRelay, handle: handle,
                                     zone: "Asia/Kolkata").joinFields
        XCTAssertEqual(fields["tz"] as? String, "Asia/Kolkata")
        XCTAssertNil(fields["level"], "A join leaves the level to the network: twice a day")
    }

    func testATargetSavedBeforeSummariesStillReads() throws {
        // As the Keychain holds an older one: no zone.
        var old = try JSONSerialization.jsonObject(with: JSONEncoder().encode(target())) as! [String: Any]
        old["zone"] = nil
        let read = try JSONDecoder().decode(PushTarget.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(read.zone)
        XCTAssertNil(read.joinFields["tz"])
    }

    func testSeenSendsThePostsTime() async throws {
        let server = FakeNetwork([(204, "")])
        var membership = NetworkMembership(host: "pine.example.net", fid: 3, key: Data(repeating: 1, count: 32), issued: 0,
                                           approval: "", status: .approved)
        membership.token = "session"
        try await NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero).setSeen(1_795_000_000)
        XCTAssertEqual(server.sent[0].httpMethod, "PUT")
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/me/seen")
        XCTAssertEqual(try server.json(0)["time"] as? Int, 1_795_000_000)
    }

    func testActivitySeenSendsActivitysTime() async throws {
        let server = FakeNetwork([(204, "")])
        var membership = NetworkMembership(host: "pine.example.net", fid: 3, key: Data(repeating: 1, count: 32), issued: 0,
                                           approval: "", status: .approved)
        membership.token = "session"
        try await NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero).setActivitySeen(1_795_000_000)
        XCTAssertEqual(server.sent[0].httpMethod, "PUT")
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/me/seen")
        XCTAssertEqual(try server.json(0)["activity"] as? Int, 1_795_000_000)
        XCTAssertNil(try server.json(0)["time"], "posts' seen is apart")
    }

    func testRemovingPush() async throws {
        let server = FakeNetwork([(204, "")])
        var membership = NetworkMembership(host: "pine.example.net", fid: 3, key: Data(repeating: 1, count: 32), issued: 0,
                                           approval: "", status: .approved)
        membership.token = "session"
        try await NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero).removePush()
        XCTAssertEqual(server.sent[0].httpMethod, "DELETE")
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/me/push")
    }

    func testAJoinGoesAgainWithoutPushWhenTheNetworkWontUseTheRelay() async throws {
        let signer = NetworkDeviceSigner(fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation)
        let server = FakeNetwork([(400, "{\"message\":\"This network doesn't send notifications through that relay.\",\"code\":\"unknown-relay\"}"),
                             (200, "{\"status\":\"pending\"}")])
        let joined = try await NetworkClient.joinTellingPush(host: "pine.example.net", signer: signer, push: target(), transport: server.transport).membership
        XCTAssertEqual(joined.status, .pending)
        XCTAssertEqual(server.sent.count, 2)
        let first = try server.json(0), second = try server.json(1)
        XCTAssertEqual((first["push"] as? [String: Any])?["handle"] as? String, handle.handle)
        XCTAssertNil((first["push"] as? [String: Any])?["level"], "A join's push is only where, not what")
        XCTAssertNil(second["push"])
    }
}
