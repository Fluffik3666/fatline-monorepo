import CryptoKit
import XCTest
@testable import Fatline

/// Which networks a build opens: the list, what stands in for it when it can't be had, and what a network that
/// isn't approved keeps.
@MainActor
final class ApprovedNetworksTests: XCTestCase {
    /// Serves the list, and counts how often it's asked for.
    private final class List: @unchecked Sendable {
        private let lock = NSLock()
        private var _status = 200
        private var _body = #"{"networks":[]}"#
        private var _asks: [URLRequest] = []
        private var _down = false
        private var _saved: ApprovedNetworks.Answer?
        var asks: [URLRequest] { lock.withLock { _asks } }
        var saved: ApprovedNetworks.Answer? { lock.withLock { _saved } }

        func answer(_ hosts: [String]) { answer(body: "{\"networks\":[\(hosts.map { "\"\(ApprovedNetworks.hash($0))\"" }.joined(separator: ","))]}") }
        func answer(_ status: Int = 200, body: String) { lock.withLock { (_status, _body, _down) = (status, body, false) } }
        func goDown() { lock.withLock { _down = true } }

        var transport: NetworkClient.Transport {
            { request in
                let (status, body, down) = self.lock.withLock {
                    self._asks.append(request)
                    return (self._status, self._body, self._down)
                }
                if down { throw URLError(.timedOut) }
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }

        var store: ApprovedNetworks.Store {
            .init(load: { self.saved }, save: { answer in self.lock.withLock { self._saved = answer } })
        }
    }

    private let address = URL(string: "https://list.example/networks")!
    private let ours = "pine.ours.example", outside = "book.example.com"

    private func networks(_ list: List, wait: Duration = .seconds(5)) -> ApprovedNetworks {
        ApprovedNetworks(list: address, domain: "ours.example", store: list.store, wait: wait, transport: list.transport)
    }

    private func membership(_ host: String) -> NetworkMembership {
        NetworkMembership(host: host, fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 0, approval: "",
                          status: .approved, token: "fake", expires: .max)
    }

    func testTheHashIsOfTheAddressAlone() {
        XCTAssertEqual(ApprovedNetworks.hash("book.example.com"), "94c17d4ad30e7736909d7ef11a5096a4b584a76708e9aa80d4a502e35f0bca7a")
    }

    func testOnlyAnHTTPSAddressIsAList() {
        XCTAssertEqual(ApprovedNetworks.address("https://list.example/networks"), address)
        for set in [nil, "", " ", "$(FATLINE_APPROVED_NETWORKS)", "http://list.example/networks", "https:", "list.example"] {
            XCTAssertNil(ApprovedNetworks.address(set), set ?? "nil")
        }
    }

    func testABuildWithNoListOpensEverythingAndAsksNothing() async throws {
        let list = List()
        let open = ApprovedNetworks(list: nil, domain: "ours.example", store: list.store, transport: list.transport)
        await open.askIfDue()
        try await open.check(adding: outside)
        XCTAssertEqual(open.state(outside), .approved)
        XCTAssertTrue(list.asks.isEmpty)
    }

    func testOurOwnDomainNeedsNoListAndLookalikesDo() async {
        let list = List(), approved = networks(list)
        for listed in [false, true] {
            if listed { await approved.askIfDue() }
            for host in ["ours.example", ours, "a.b.ours.example", "pine.ours.example:8443"] {
                XCTAssertEqual(approved.state(host), .approved, host)
            }
            for host in ["evilours.example", "ours.example.com", "ours.example.evil.com", "pine-ours.example"] {
                XCTAssertEqual(approved.state(host), listed ? .notApproved : .unknown, host)
            }
        }
    }

    func testADebugBuildOpensThisComputer() async {
        let list = List(), approved = networks(list)
        await approved.askIfDue()
        for host in ["localhost", "localhost:8787", "127.0.0.1:8787", "mini.local", "mini.local:8787"] {
            XCTAssertEqual(approved.state(host), .approved, host)
        }
        for host in ["localhost.example.com", "notlocal"] { XCTAssertEqual(approved.state(host), .notApproved, host) }
    }

    func testTheListDecidesByWholeAddress() async {
        let list = List(), approved = networks(list)
        XCTAssertEqual(approved.state(outside), .unknown)
        list.answer([outside])
        await approved.askIfDue()
        XCTAssertEqual(approved.state(outside), .approved)
        XCTAssertEqual(approved.state(outside + ":8443"), .notApproved)
        XCTAssertEqual(approved.state("www." + outside), .notApproved)
        let request = list.asks[0]
        XCTAssertEqual(request.url, address)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertNil(request.httpBody)
        XCTAssertTrue((request.allHTTPHeaderFields ?? [:]).isEmpty)
    }

    func testABadAnswerKeepsTheLastList() async {
        let list = List(), approved = networks(list)
        list.answer([outside])
        await approved.askIfDue()
        let hash = ApprovedNetworks.hash("other.example")
        let bad: [(Int, String)] = [(500, #"{"networks":[]}"#), (304, #"{"networks":[]}"#), (200, "<html>"), (200, "{}"), (200, "[]"),
                                    (200, #"{"networks":null}"#), (200, "{\"networks\":[\"\(hash)\",\"\(hash.dropLast())\"]}"),
                                    (200, "{\"networks\":[\"\(hash.dropLast())g\"]}"), (200, "{\"networks\":[\"\(hash)\",7]}"),
                                    (200, "{\"networks\":[]}" + String(repeating: " ", count: ApprovedNetworks.mostBytes))]
        for (status, body) in bad {
            list.answer(status, body: body)
            await approved.askIfDue(now: .now + 7200)
            XCTAssertEqual(approved.state(outside), .approved, "\(status) \(body.prefix(60))")
        }
        list.goDown()
        await approved.askIfDue(now: .now + 7200)
        XCTAssertEqual(approved.state(outside), .approved)
        XCTAssertEqual(list.asks.count, bad.count + 2)
        // Nor does the first answer ever, when it's bad, turn anything down.
        XCTAssertNil(ApprovedNetworks.read(Data("{}".utf8), status: 200))
    }

    func testAnEmptyListTurnsDownOnlyOutsideNetworks() async {
        let list = List(), approved = networks(list)
        await approved.askIfDue()
        XCTAssertEqual(approved.state(outside), .notApproved)
        XCTAssertEqual(approved.state(ours), .approved)
    }

    func testAsksAgainAfterAnHourAndKeepsTheListAcrossLaunches() async {
        let list = List(), approved = networks(list)
        list.answer([outside])
        await approved.askIfDue()
        await approved.askIfDue()
        XCTAssertEqual(list.asks.count, 1)
        // A new launch with the list down still has it.
        list.goDown()
        let later = networks(list)
        XCTAssertEqual(later.state(outside), .approved)
        await later.askIfDue()
        XCTAssertEqual(list.asks.count, 1)
        await later.askIfDue(now: .now + 3601)
        XCTAssertEqual(list.asks.count, 2)
        XCTAssertEqual(later.state(outside), .approved)
        // One kept from another address doesn't decide for this one.
        let moved = ApprovedNetworks(list: URL(string: "https://other.example/networks")!, domain: nil, store: list.store, transport: list.transport)
        XCTAssertEqual(moved.state(outside), .unknown)
    }

    func testAddingAsksOnceMoreBeforeTurningDown() async throws {
        let list = List(), approved = networks(list)
        await approved.askIfDue()
        do {
            try await approved.check(adding: outside)
            XCTFail("Let in")
        } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
        XCTAssertEqual(list.asks.count, 2)
        // Approved a moment ago: it works at once, and isn't asked for again.
        list.answer([outside])
        try await approved.check(adding: outside)
        try await approved.check(adding: outside)
        try await approved.check(adding: ours)
        XCTAssertEqual(list.asks.count, 3)
    }

    func testAddingWithNoListEverIsUncheckedAndWaitsNoLongerThanItSays() async throws {
        let list = List()
        list.goDown()
        let approved = networks(list)
        do {
            try await approved.check(adding: outside)
            XCTFail("Let in")
        } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .unchecked) }
        try await approved.check(adding: ours)
        // One already here isn't turned down for it.
        XCTAssertNoThrow(try approved.refuse(outside))

        let slow = ApprovedNetworks(list: address, domain: nil, store: list.store, wait: .milliseconds(50)) { _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        }
        let started = ContinuousClock.now
        do {
            try await slow.check(adding: outside)
            XCTFail("Let in")
        } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .unchecked) }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    // MARK: In the app

    /// What a network under test answers. Anything it's asked shows in `urls`.
    private func fake() -> RoutedNetwork { RoutedNetwork([:]) }

    func testNothingGoesToANetworkBeingAddedThatIsNotApproved() async throws {
        let list = List(), fake = fake()
        let model = NetworkModel(memberships: [], approvals: networks(list), transport: fake.transport)
        for down in [false, true] {
            if down { list.goDown() }
            do {
                _ = try await model.signInWithPasskey(host: outside) { _ in throw CancellationError() }
                XCTFail("Went on")
            } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
            do {
                _ = try await model.signInWithFatline(host: outside) { _ in XCTFail("Asked for a pass"); return "" }
                XCTFail("Went on")
            } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
            do {
                _ = try await model.startFatlineJoin(host: outside) { _ in XCTFail("Asked for a pass"); return "" }
                XCTFail("Went on")
            } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
        }
        XCTAssertTrue(fake.urls.isEmpty)
        XCTAssertTrue(model.memberships.isEmpty)
    }

    func testOneTurnedDownStaysHereWithItsKeysAndComesBack() async throws {
        let list = List(), fake = fake()
        list.answer([outside])
        let approved = networks(list)
        await approved.askIfDue()
        let (there, here) = (membership(outside), membership(ours))
        let model = NetworkModel(memberships: [there, here], approvals: approved, transport: fake.transport)
        XCTAssertEqual(model.selectedHost, outside)
        XCTAssertTrue(model.turnedDown.isEmpty)

        // Turned down while it's showing: it stays, and it stays put.
        list.answer([])
        try? await model.checkApproval(adding: "elsewhere.example")
        XCTAssertEqual(model.turnedDown, [outside])
        XCTAssertEqual(model.selectedHost, outside)
        XCTAssertEqual(model.memberships, [there, here])
        XCTAssertEqual(model.memberships.first?.key, there.key)
        XCTAssertEqual(model.opened, [here])

        // Nothing is read from it, by any way in.
        let before = fake.urls.count
        await model.refresh()
        do {
            _ = try await model.withClient(outside) { try await $0.info() }
            XCTFail("Went on")
        } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
        XCTAssertEqual(fake.urls.count, before)
        model.select(ours)
        await model.checkOthers()
        XCTAssertFalse(fake.urls.contains { $0.contains(outside) })
        // It can still be chosen.
        model.select(outside)
        XCTAssertEqual(model.selected, there)

        // A launch opens on one that's approved, and one with nothing else on it.
        XCTAssertEqual(NetworkModel(memberships: [there, here], approvals: approved, transport: fake.transport).selectedHost, ours)
        XCTAssertEqual(NetworkModel(memberships: [there], approvals: approved, transport: fake.transport).selectedHost, outside)

        // Approved again.
        list.answer([outside])
        try await model.checkApproval(adding: outside)
        XCTAssertTrue(model.turnedDown.isEmpty)
        XCTAssertEqual(model.opened, [there, here])
    }

    func testAMemberIsNeverLockedOutByAnOutage() async {
        let list = List()
        list.goDown()
        let model = NetworkModel(memberships: [membership(outside), membership(ours)], approvals: networks(list), transport: fake().transport)
        await model.checkApprovals()
        XCTAssertTrue(model.turnedDown.isEmpty)
        XCTAssertEqual(model.opened.count, 2)
        XCTAssertEqual(model.selectedHost, outside)
    }

    @MainActor
    func testRemovingOneShowsOneThatOpensAndAPostLinkDoesNotWait() async throws {
        let list = List(), approved = networks(list)
        await approved.askIfDue()
        let second = "two.ours.example"
        let model = NetworkModel(memberships: [membership(outside), membership(ours), membership(second)], approvals: approved, transport: fake().transport)
        XCTAssertEqual(model.selectedHost, ours)
        model.forget(ours)
        XCTAssertEqual(model.selectedHost, second)

        let post = try XCTUnwrap(URL(string: "https://\(outside)/p/0x\(String(repeating: "ab", count: 20))"))
        XCTAssertNotNil(PostLink(post))
        XCTAssertEqual(model.open(post), .network)
        XCTAssertEqual(model.selectedHost, outside)
        XCTAssertNil(model.linkedPost)
    }

    func testABrowserIsNotSignedInToOne() async throws {
        let list = List(), approved = networks(list)
        await approved.askIfDue()
        let model = NetworkModel(memberships: [membership(outside)], approvals: approved, transport: fake().transport)
        let key = "0x" + String(repeating: "ab", count: 32)
        let link = try XCTUnwrap(BrowserLink(URL(string: "fatline://open?network=\(outside)&web=\(key)&t=\(Int(Date.now.timeIntervalSince1970))")!))
        XCTAssertEqual(model.membership(for: link), .failure(.notApproved))
    }

    func testTheClientItselfRefuses() async {
        let list = List(), fake = fake(), approved = networks(list)
        await approved.askIfDue()
        var client = NetworkClient(membership: membership(outside), transport: fake.transport)
        client.approvals = approved
        do {
            _ = try await client.info()
            XCTFail("Went on")
        } catch { XCTAssertEqual(error as? NetworkApprovalProblem, .notApproved(host: outside)) }
        XCTAssertThrowsError(try client.lobbyLive())
        XCTAssertTrue(fake.urls.isEmpty)
    }
}
