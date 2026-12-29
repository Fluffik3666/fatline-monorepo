import XCTest
@testable import Fatline

/// Each joined network gets its own handle and is told it; forgotten handles are made again; leaving
/// cleans up. Against a stand-in relay, network, and store.
@MainActor
final class PushRegistrarTests: XCTestCase {
    /// A relay that hands out numbered handles and forgets the ones it's told to. Networks are asked
    /// together, so what it keeps is behind a lock.
    private final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var _known: Set<String> = []
        private var _made = 0
        private var _log: [String] = []
        private var _events: [String] = []
        var known: Set<String> { get { lock.withLock { _known } } set { lock.withLock { _known = newValue } } }
        var made: Int { lock.withLock { _made } }
        var log: [String] { get { lock.withLock { _log } } set { lock.withLock { _log = newValue } } }
        /// "start PUT", "end PUT", ...: when each request began and was answered.
        var events: [String] { get { lock.withLock { _events } } set { lock.withLock { _events = newValue } } }
        var down = false
        /// How long each answer takes, for requests that must overlap.
        var delay: Duration?

        var transport: NetworkClient.Transport {
            { request in
                let path = request.url!.path()
                let method = request.httpMethod!
                self.lock.withLock {
                    self._log.append("\(method) \(path)")
                    self._events.append("start \(method)")
                }
                if self.down { throw URLError(.notConnectedToInternet) }
                if let delay = self.delay { try await Task.sleep(for: delay) }
                let respond = { (status: Int, body: String) in
                    (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                defer { self.lock.withLock { self._events.append("end \(method)") } }
                let handle = String(path.dropFirst("/handles/".count))
                switch method {
                case "POST":
                    let made = self.lock.withLock {
                        self._made += 1
                        let made = String(format: "handle%016d", self._made)
                        self._known.insert(made)
                        return made
                    }
                    return respond(201, "{\"handle\":\"\(made)\",\"secret\":\"\(String(repeating: "s", count: 43))\"}")
                case "PUT":
                    return respond(self.lock.withLock { self._known.contains(handle) } ? 204 : 404, "")
                default:
                    _ = self.lock.withLock { self._known.remove(handle) }
                    return respond(204, "")
                }
            }
        }
    }

    /// The Keychain stand-in, counting how often it's read and written.
    private final class Saved: @unchecked Sendable {
        var targets: [PushTarget] = []
        var loads = 0
        var saves = 0
    }
    /// Where the iPhone is, which a test can move.
    private final class Clock: @unchecked Sendable { var zone = "America/New_York" }
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _made: [(host: String, call: PushRegistrar.NetworkCall)] = []
        var made: [(host: String, call: PushRegistrar.NetworkCall)] {
            get { lock.withLock { _made } }
            set { lock.withLock { _made = newValue } }
        }
        func add(_ host: String, _ call: PushRegistrar.NetworkCall) { lock.withLock { _made.append((host, call)) } }
        var refusing: Set<String> = []
    }

    private let relay = Relay()
    private let saved = Saved()
    private let calls = Calls()
    private let clock = Clock()
    private let token = Data(repeating: 7, count: 32)

    private func registrar() -> PushRegistrar {
        let saved = saved, calls = calls, clock = clock
        return PushRegistrar(relay: PushRelay(origin: URL(string: "https://push.example.net")!, transport: relay.transport),
                             app: "com.example.fatline.dev",
                             store: .init(load: { saved.loads += 1; return saved.targets }, save: { saved.saves += 1; saved.targets = $0 }),
                             zone: { clock.zone }) { host, call in
            if calls.refusing.contains(host) { throw NetworkError.server(status: 400, message: "No.") }
            calls.add(host, call)
        }
    }

    private func network(_ host: String, _ name: String? = nil, status: NetworkMembership.Status = .approved,
                         choices: PushChoices? = nil, admin: Bool = false) -> NetworkMembership {
        var membership = NetworkMembership(host: host, fid: 3, key: Data(repeating: 1, count: 32), issued: 0, approval: "", status: status, name: name)
        membership.pushChoices = choices
        membership.isAdmin = admin
        return membership
    }

    func testEachJoinedNetworkGetsItsOwnHandleAndKey() async {
        await registrar().sync(token: token, networks: [network("pine.example", "Pine Street"), network("cabin.example", "Cabin"),
                                                        network("orchard.example", status: .pending)])
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example", "cabin.example"], "Only networks that let you in")
        XCTAssertEqual(saved.targets.map(\.name), ["Pine Street", "Cabin"])
        XCTAssertNotEqual(saved.targets[0].handle, saved.targets[1].handle)
        XCTAssertNotEqual(saved.targets[0].key, saved.targets[1].key)
        XCTAssertEqual(calls.made.map(\.host).sorted(), ["cabin.example", "pine.example"], "asked together, so in either order")
        XCTAssertEqual(calls.made.first { $0.host == "pine.example" }?.call, .set(saved.targets[0]))
    }

    /// #25: a launch reads the Keychain once and writes it once, and not at all when nothing changed,
    /// where each network read it twice and wrote it once.
    func testALaunchReadsAndWritesTheKeychainOnce() async {
        let registrar = registrar()
        let networks = [network("pine.example"), network("cabin.example"), network("orchard.example")]
        await registrar.sync(token: token, networks: networks)
        XCTAssertEqual(saved.targets.count, 3)
        XCTAssertEqual(saved.loads, 1)
        XCTAssertEqual(saved.saves, 1)
        saved.loads = 0
        saved.saves = 0
        await registrar.sync(token: token, networks: networks)
        XCTAssertEqual(saved.loads, 1)
        XCTAssertEqual(saved.saves, 0, "nothing changed, so nothing written")
        // Choosing on one network, the same as it was: read, not written.
        saved.loads = 0
        try? await registrar.apply(network("pine.example"), token: token)
        XCTAssertEqual(saved.loads, 1)
        XCTAssertEqual(saved.saves, 0)
    }

    /// #25: the networks are asked together, not one after another.
    func testTheNetworksAreAskedTogether() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        relay.events = []
        relay.delay = .milliseconds(40)
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        XCTAssertEqual(relay.events, ["start PUT", "start PUT", "end PUT", "end PUT"], "both asked before either answered")
    }

    /// #25: forgetting every network drops each handle at the relay together, with one read and one write.
    func testStoppingAllDropsEveryHandleAtOnce() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        saved.loads = 0
        saved.saves = 0
        relay.events = []
        relay.delay = .milliseconds(40)
        await registrar.stopAll()
        XCTAssertTrue(saved.targets.isEmpty)
        XCTAssertTrue(relay.known.isEmpty)
        XCTAssertEqual(saved.loads, 1)
        XCTAssertEqual(saved.saves, 1)
        XCTAssertEqual(Array(relay.events.prefix(2)), ["start DELETE", "start DELETE"])
    }

    func testALaterLaunchOnlyRefreshes() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        relay.log = []
        calls.made = []
        await registrar.sync(token: token, networks: [network("pine.example", "Pine Street")])
        XCTAssertEqual(relay.log, ["PUT /handles/handle0000000000000001"])
        XCTAssertTrue(calls.made.isEmpty, "The network already has the handle")
        XCTAssertEqual(saved.targets.first?.name, "Pine Street", "A renamed network shows its new name")
    }

    func testAHandleTheRelayForgotIsMadeAgainAndTheNetworkTold() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        let key = saved.targets[0].key
        relay.known = []
        calls.made = []
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertEqual(saved.targets[0].handle.handle, "handle0000000000000002")
        XCTAssertEqual(saved.targets[0].key, key, "The key stays; only the handle changed")
        XCTAssertEqual(calls.made.first?.call, .set(saved.targets[0]))
    }

    func testANetworkNoLongerJoinedIsDroppedAtTheRelay() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        let cabin = try XCTUnwrap(saved.targets.first { $0.host == "cabin.example" }).handle.handle
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example"])
        XCTAssertTrue(relay.log.contains("DELETE /handles/\(cabin)"))
    }

    func testOneNetworkFailingDoesntStopTheOthers() async {
        calls.refusing = ["cabin.example"]
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("cabin.example"), network("pine.example")])
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example"], "Cabin is tried again next launch")
        relay.down = true
        await registrar.sync(token: token, networks: [network("cabin.example"), network("pine.example")])
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example"], "Not reaching the relay keeps what's saved")
    }

    func testAnotherTimeZoneTellsTheNetwork() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertEqual(saved.targets[0].zone, "America/New_York")
        XCTAssertEqual(saved.targets[0].pushFields["tz"] as? String, "America/New_York")
        calls.made = []
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertTrue(calls.made.isEmpty, "The same zone, so nothing to tell")
        clock.zone = "Europe/Lisbon"
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertEqual(saved.targets[0].zone, "Europe/Lisbon")
        XCTAssertEqual(calls.made.first?.call, .set(saved.targets[0]))
    }

    func testATargetSavedWithoutAZoneTellsTheNetworkOnce() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        saved.targets[0].zone = nil
        calls.made = []
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertEqual(saved.targets[0].zone, "America/New_York")
        XCTAssertEqual(calls.made.count, 1)
    }

    func testChoosingTellsTheNetwork() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        calls.made = []
        relay.log = []
        try await registrar.apply(network("pine.example", choices: PushChoices(level: .replies)), token: token)
        XCTAssertEqual(saved.targets[0].choices.level, .replies)
        XCTAssertEqual(calls.made.first?.call, .set(saved.targets[0]))
        XCTAssertTrue(relay.log.isEmpty, "The same handle, so the relay isn't asked")
    }

    func testChoicesMadeBeforeTheTokenGoAtTheNextLaunch() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        calls.made = []
        await registrar.sync(token: token, networks: [network("pine.example", choices: PushChoices(level: .replies))])
        XCTAssertEqual(calls.made.first?.call, .set(saved.targets[0]))
        XCTAssertEqual(saved.targets[0].choices.level, .replies)
    }

    func testOffForgetsTheHandleOnBothSides() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        calls.made = []
        try await registrar.apply(network("pine.example", choices: PushChoices(level: .off)), token: token)
        XCTAssertTrue(saved.targets.isEmpty)
        XCTAssertTrue(relay.known.isEmpty)
        XCTAssertEqual(calls.made.first?.call, .remove)
        relay.log = []
        await registrar.sync(token: token, networks: [network("pine.example", choices: PushChoices(level: .off))])
        XCTAssertTrue(relay.log.isEmpty, "Off stays off at the next launch")
        XCTAssertTrue(saved.targets.isEmpty)
    }

    func testAnAdminsOffStillHearsRequestsAndReports() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example", admin: true)])
        calls.made = []
        try await registrar.apply(network("pine.example", choices: PushChoices(level: .off), admin: true), token: token)
        XCTAssertEqual(saved.targets.first?.choices.level, .off)
        XCTAssertEqual(calls.made.first?.call, .set(saved.targets[0]), "The network sends only requests and reports")
        try await registrar.apply(network("pine.example", choices: PushChoices(level: .off, requests: false, reports: false), admin: true), token: token)
        XCTAssertTrue(saved.targets.isEmpty, "Nothing left to hear")
    }

    func testOnAgainAfterOffMakesANewHandle() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example", choices: PushChoices(level: .off))])
        XCTAssertTrue(saved.targets.isEmpty)
        try await registrar.apply(network("pine.example", choices: PushChoices(level: .all)), token: token)
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example"])
        XCTAssertEqual(calls.made.last?.call, .set(saved.targets[0]))
    }

    func testTurningOnWithoutATokenSaysSo() async {
        do {
            try await registrar().apply(network("pine.example"), token: nil)
            XCTFail("Expected noToken")
        } catch {
            XCTAssertEqual(error as? PushRegistrar.Problem, .noToken)
        }
    }

    func testAHandleTheNetworkWouldntTakeIsDroppedAtTheRelay() async {
        calls.refusing = ["pine.example"]
        await registrar().sync(token: token, networks: [network("pine.example")])
        XCTAssertTrue(saved.targets.isEmpty)
        XCTAssertTrue(relay.known.isEmpty, "No handle left at the relay with nobody to send to it")
    }

    func testAWaitingRequestKeepsTheHandleItsJoinCarried() async throws {
        let registrar = registrar()
        let target = try await registrar.prepare(host: "orchard.example", name: "orchard.example", token: token)
        XCTAssertTrue(saved.targets.isEmpty, "Kept only once the network has it")
        try registrar.keep(target)
        relay.log = []
        await registrar.sync(token: token, networks: [network("orchard.example", status: .pending)])
        XCTAssertEqual(saved.targets, [target])
        XCTAssertEqual(relay.log, ["PUT /handles/\(target.handle.handle)"], "Refreshed, so it doesn't age out while waiting")
        XCTAssertTrue(calls.made.isEmpty, "A waiting request has no session to tell")
        await registrar.sync(token: token, networks: [network("orchard.example", "Orchard")])
        XCTAssertEqual(saved.targets.first?.handle, target.handle, "Let in: the same handle, which the network already has")
        XCTAssertEqual(saved.targets.first?.name, "Orchard")
        XCTAssertTrue(calls.made.isEmpty)
    }

    func testAWaitingHandleTheRelayForgotGoes() async throws {
        let registrar = registrar()
        try registrar.keep(try await registrar.prepare(host: "orchard.example", name: "orchard.example", token: token))
        relay.known = []
        await registrar.sync(token: token, networks: [network("orchard.example", status: .pending)])
        XCTAssertTrue(saved.targets.isEmpty)
    }

    func testARefusedRequestsHandleGoes() async throws {
        let registrar = registrar()
        try registrar.keep(try await registrar.prepare(host: "orchard.example", name: "orchard.example", token: token))
        await registrar.sync(token: token, networks: [network("orchard.example", status: .refused)])
        XCTAssertTrue(saved.targets.isEmpty)
        XCTAssertTrue(relay.known.isEmpty)
    }

    func testNothingChangesWhenTheStoreCantBeRead() async {
        struct Locked: Error {}
        let registrar = PushRegistrar(relay: PushRelay(origin: URL(string: "https://push.example.net")!, transport: relay.transport),
                                      app: "com.example.fatline.dev",
                                      store: .init(load: { throw Locked() }, save: { _ in XCTFail("Saved over what couldn't be read") })) { _, _ in }
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertTrue(relay.log.isEmpty)
    }

    func testStoppingCleansUpBothSides() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        calls.made = []
        await registrar.stop("pine.example")
        await registrar.stop("cabin.example", tellNetwork: false)
        XCTAssertTrue(saved.targets.isEmpty)
        XCTAssertTrue(relay.known.isEmpty)
        XCTAssertEqual(calls.made.map(\.host), ["pine.example"])
        XCTAssertEqual(calls.made.first?.call, .remove)
    }

    func testANetworkThatTakesTheFatlinePasskeyIsToldOnceThatDevicesShow() async {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertNil(saved.targets[0].hearsDevices, "a server from before drops it, so it's told again")
        XCTAssertEqual(saved.targets[0].pushFields["devices"] as? Bool, true, "always sent")
        calls.made = []
        var pine = network("pine.example")
        pine.fatlineLinked = false
        await registrar.sync(token: token, networks: [pine])
        XCTAssertEqual(calls.made.map(\.call), [.set(saved.targets[0])])
        await registrar.sync(token: token, networks: [pine])
        XCTAssertEqual(calls.made.count, 1)
    }

    /// Signing in again somewhere this device's old handle still works would alert it about itself.
    func testAHandleTheRelayCouldntDropIsDroppedLater() async throws {
        let registrar = registrar()
        await registrar.sync(token: token, networks: [network("pine.example"), network("cabin.example")])
        relay.down = true
        await registrar.stop("pine.example", tellNetwork: false)
        await registrar.stopAll()
        XCTAssertTrue(registrar.targets.isEmpty)
        XCTAssertTrue(registrar.hasAny("pine.example"))
        XCTAssertEqual(relay.known.count, 2)
        relay.down = false
        await registrar.stop("pine.example", tellNetwork: false)
        XCTAssertFalse(registrar.hasAny("pine.example"))
        XCTAssertEqual(relay.known.count, 1)
        await registrar.sync(token: token, networks: [network("pine.example")])
        XCTAssertFalse(registrar.hasAny("cabin.example"), "the next launch gets the rest")
        XCTAssertEqual(saved.targets.map(\.host), ["pine.example"])
        XCTAssertEqual(relay.known, [saved.targets[0].handle.handle])
    }
}
