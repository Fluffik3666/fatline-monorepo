import CryptoKit
import XCTest
@testable import Fatline

@MainActor
final class NetworkSwitchTests: XCTestCase {
    private let a = "a-\(UUID().uuidString.lowercased()).example"
    private let b = "b-\(UUID().uuidString.lowercased()).example"
    private let root = NetworkPost(hash: "0x" + String(repeating: "ab", count: 20), fid: 9, time: 100,
                                   text: "Root", mentions: [], parent: nil, embeds: [], replies: 0, likes: 0, liked: false, deleted: false)

    private func make(_ transport: @escaping NetworkClient.Transport) -> NetworkModel {
        let memberships = [a, b].enumerated().map { i, host -> NetworkMembership in
            var membership = NetworkMembership(host: host, fid: UInt64(3 + i), key: Curve25519.Signing.PrivateKey().rawRepresentation,
                                               issued: 0, approval: "", status: .approved, token: "fake", expires: .max)
            membership.diagnostics = true
            return membership
        }
        return NetworkModel(memberships: memberships, transport: transport)
    }

    /// Hold A's first write until the test switches networks or changes its draft.
    private func delayed(status: Int = 200) -> (NetworkModel, RoutedNetwork, AsyncStream<Void>.Continuation) {
        let fake = RoutedNetwork(["POST messages": (status, #"{"hash":"0xab","message":"From the first network"}"#),
                                  "POST errors": (204, ""), "POST leave": (204, ""),
                                  "GET feed": (200, #"{"items":[],"posts":[]}"#)])
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let host = a
        let model = make { request in
            let answer = try await fake.transport(request)
            if request.url?.host == host, request.url?.lastPathComponent == "messages" {
                for await _ in stream { break }
            }
            return answer
        }
        return (model, fake, gate)
    }

    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the model", file: file, line: line)
        throw CancellationError()
    }

    private func hosts(_ fake: RoutedNetwork, path: String = "messages") -> [String] {
        fake.urls.compactMap { URL(string: $0) }.filter { $0.lastPathComponent == path }.compactMap(\.host)
    }

    func testNotificationStartsOneVerifiedReadBeforeTheScreenLoads() async throws {
        let route = "GET posts/\(root.hash)"
        let json = String(decoding: try JSONEncoder().encode(root), as: UTF8.self)
        let fake = RoutedNetwork([route: (200, #"{"post":\#(json),"replies":[]}"#)])
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let model = make { request in
            let response = try await fake.transport(request)
            for await _ in stream { break }
            return response
        }
        let tap = PushTap(host: b, kind: .reply, post: "reply", thread: root.hash, count: 1)
        XCTAssertTrue(model.open(tap))
        try await waitUntil { fake.count(route) == 1 }
        XCTAssertEqual(hosts(fake, path: root.hash), [b])
        XCTAssertTrue(model.open(tap), "A repeated delivery shares the pending read")
        let opening = try XCTUnwrap(model.notificationOpening(in: b))
        XCTAssertEqual(opening.target, .thread(root.hash, lit: "reply"))
        model.notificationOpened(opening)
        gate.finish()
        let result = try await model.thread(root.hash, openingNotification: true)
        XCTAssertTrue(result.post.hidden, "The unsigned post still goes through signature checks")
        XCTAssertEqual(fake.count(route), 1)
        XCTAssertNotNil(model.keptConversation(root.hash, post: nil))
        XCTAssertTrue(model.open(tap))
        _ = try await model.thread(root.hash, openingNotification: true)
        _ = try await model.thread(root.hash)
        XCTAssertEqual(fake.count(route), 3, "Kept opens and refreshes make one fresh read each")
    }

    func testSwitchCancelsAnUnclaimedNotificationRead() async throws {
        let route = "GET posts/\(root.hash)"
        let fake = RoutedNetwork([route: (200, "{}")])
        let stopped = expectation(description: "Read cancelled on switch")
        let model = make { request in
            let response = try await fake.transport(request)
            do { try await Task.sleep(for: .seconds(10)) }
            catch is CancellationError { stopped.fulfill(); throw CancellationError() }
            return response
        }
        XCTAssertTrue(model.open(PushTap(host: a, kind: .post, post: root.hash, thread: root.hash, count: 1)))
        try await waitUntil { fake.count(route) == 1 }
        model.select(b)
        await fulfillment(of: [stopped], timeout: 2)
        XCTAssertNil(model.keptConversation(root.hash, post: nil))
    }

    func testLeavingCancelsAnOpeningNotificationBeforeItsReplyCanBeKept() async throws {
        let route = "GET posts/\(root.hash)"
        let fake = RoutedNetwork([route: (200, "{}"), "POST leave": (204, "")])
        let model = make { request in
            let response = try await fake.transport(request)
            if request.httpMethod == "GET" { try await Task.sleep(for: .seconds(10)) }
            return response
        }
        XCTAssertTrue(model.open(PushTap(host: a, kind: .post, post: root.hash, thread: root.hash, count: 1)))
        try await waitUntil { fake.count(route) == 1 }
        // The main actor runs leave only once the screen has joined and suspended.
        let leaving = Task { try await model.leave() }
        do {
            _ = try await model.thread(root.hash, openingNotification: true)
            XCTFail("A read from the old network survived leaving")
        } catch is CancellationError {}
        try await leaving.value
        XCTAssertEqual(model.selectedHost, b)
        XCTAssertEqual(fake.count(route), 1)
        XCTAssertNil(model.keptConversation(root.hash, post: nil))
    }

    func testRepairedSigningKeyKeepsTheSameDevice() {
        let device = Curve25519.Signing.PrivateKey().rawRepresentation
        var original = NetworkMembership(host: a, fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 0, approval: "", status: .approved)
        original.ownDeviceKey = device
        var repaired = NetworkMembership(host: a, fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 1, approval: "", status: .approved)
        repaired.ownDeviceKey = device
        let model = NetworkModel(memberships: [repaired]) { _ in throw URLError(.notConnectedToInternet) }
        XCTAssertTrue(model.isSelected(original))
        original.ownDeviceKey = Curve25519.Signing.PrivateKey().rawRepresentation
        XCTAssertFalse(model.isSelected(original))
    }

    func testLobbyQueueSurvivesSwitchAndFailuresStayWithSender() async throws {
        let you = #"{"fid":3,"username":"ada","displayName":"Ada","bio":"","role":"member","joined":100,"muted":false}"#
        let fake = RoutedNetwork([
            "GET network": (200, #"{"name":"Pine Street","retention":"30 days","lobby":true,"you":\#(you)}"#),
            "GET members": (200, #"{"members":[\#(you)]}"#),
            "GET feed": (200, #"{"items":[],"posts":[]}"#),
            "GET activity": (200, #"{"items":[]}"#),
            "POST lobby": (400, #"{"message":"Try again"}"#),
            "POST leave": (204, "")
        ])
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let model = make { request in
            let response = try await fake.transport(request)
            if request.url?.lastPathComponent == "lobby" {
                for await _ in stream { break }
            }
            return response
        }
        defer { gate.finish(); KeptNetwork.shared.forget(a) }
        await model.refresh()
        XCTAssertTrue(model.showsLobby)
        let room = model.lobby
        model.sayInLobby("first")
        model.sayInLobby("second")
        try await waitUntil { fake.count("POST lobby") == 1 }
        model.select(b)
        XCTAssertTrue(model.lobby.outgoing.isEmpty)
        gate.finish()
        try await waitUntil { !room.sending }
        XCTAssertEqual(hosts(fake, path: "lobby"), [a, a])
        model.select(a)
        XCTAssertEqual(model.lobby.outgoing.map(\.text), ["first", "second"])
        XCTAssertNil(model.lobby.nextToSend)
        try await model.leave()
        XCTAssertTrue(model.lobby.outgoing.isEmpty)
    }

    func testQueuedVoteCannotFollowSelection() async throws {
        let (model, fake, gate) = delayed()
        defer { gate.finish() }
        let origin = try XCTUnwrap(model.selected)
        let first = Task { await model.vote(root, option: 0, on: origin) }
        try await waitUntil { fake.count("POST messages") == 1 }
        let second = Task { await model.vote(root, option: 1, on: origin) }
        await Task.yield()
        model.select(b)
        gate.finish()
        let sent = await (first.value, second.value)
        XCTAssertTrue(sent.0)
        XCTAssertFalse(sent.1)
        XCTAssertEqual(hosts(fake), [a])
        XCTAssertFalse(fake.sent.contains("GET feed"))
    }

    func testStoryBatchesOnTwoNetworksBothFinish() async throws {
        let (model, fake, gate) = delayed()
        defer { gate.finish() }
        model.shareStoriesInBackground(to: a, items: [.init(text: "one", image: nil), .init(text: "two", image: nil)])
        try await waitUntil { fake.count("POST messages") == 1 }
        model.select(b)
        model.shareStoriesInBackground(to: b, items: [.init(text: "three", image: nil)])
        try await waitUntil { model.pendingStory(for: b) == nil }
        XCTAssertEqual(model.pendingStory(for: a)?.remaining.count, 2)
        gate.finish()
        try await waitUntil { model.pendingStory(for: a) == nil }
        XCTAssertEqual(hosts(fake), [a, b, a])
    }

    func testRetrySendsOnlyTheRemainingStories() async throws {
        let ok = FakeNetwork.Answer(body: #"{"hash":"ok"}"#)
        let fake = FakeNetwork([ok, .init(error: URLError(.notConnectedToInternet)), ok])
        let model = make(fake.transport)
        model.shareStoriesInBackground(to: a, items: [.init(text: "one", image: nil), .init(text: "two", image: nil)])
        try await waitUntil { model.pendingStory(for: a)?.failure != nil }
        let failed = try XCTUnwrap(model.pendingStory(for: a))
        XCTAssertEqual(failed.remaining.map(\.text), ["two"])
        model.retryPendingStory(failed)
        model.retryPendingStory(failed)
        try await waitUntil { model.pendingStory(for: a) == nil }
        XCTAssertEqual(fake.sent.count, 3)
    }

    func testDiscardOnlyAdvancesTheFailedBatch() async throws {
        let fake = FakeNetwork([.init(error: URLError(.notConnectedToInternet)), .init(body: #"{"hash":"ok"}"#)])
        let model = make(fake.transport)
        model.shareStoriesInBackground(to: a, items: [.init(text: "one", image: nil)])
        model.shareStoriesInBackground(to: a, items: [.init(text: "two", image: nil)])
        try await waitUntil { model.pendingStory(for: a)?.failure != nil }
        let failed = try XCTUnwrap(model.pendingStory(for: a))
        XCTAssertEqual(fake.sent.count, 1)
        model.discardPendingStory(failed)
        model.discardPendingStory(failed)
        try await waitUntil { model.pendingStory(for: a) == nil }
        XCTAssertEqual(fake.sent.count, 2)
    }

    func testFailedReplyStaysOutOfHome() async throws {
        KeptNetwork.shared.save(.init(threads: [.init(post: root, replies: [], more: false)]), for: a)
        defer { KeptNetwork.shared.forget(a) }
        let model = make { _ in throw URLError(.notConnectedToInternet) }
        var preview: NetworkPost?
        do {
            try await model.post(to: a, text: "failed reply", parent: root) { preview = $0 }
            XCTFail("The offline reply should fail")
        } catch { XCTAssertEqual(error as? NetworkError, .unreachable) }
        XCTAssertEqual(preview?.text, "failed reply")
        XCTAssertEqual(model.posts, [root])
    }

    func testAFailureGoesToNoOneUnlessTheMemberSharesDiagnostics() async throws {
        Diagnostics.shares = false
        let (model, fake, gate) = delayed(status: 500)
        defer { NetworkDrafts.forget(a) }
        model.postInBackground(to: a, text: "old", link: nil, images: [], quote: nil, removedLinks: [])
        gate.finish()
        try await waitUntil { model.hasUnsent(for: a) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.count("POST errors"), 0)
    }

    func testLateFailurePreservesDraftAndReportsOnlyToOrigin() async throws {
        Diagnostics.shares = true
        defer { Diagnostics.shares = false }
        let (model, fake, gate) = delayed(status: 500)
        defer { gate.finish(); NetworkDrafts.forget(a) }
        model.postInBackground(to: a, text: "old", link: nil, images: [], quote: root, removedLinks: [])
        try await waitUntil { fake.count("POST messages") == 1 }
        NetworkDrafts.store(for: a).saveSoon("new")
        model.select(b)
        gate.finish()
        try await waitUntil { model.hasUnsent(for: a) && fake.count("POST errors") > 0 }
        XCTAssertEqual(hosts(fake, path: "errors"), [a])
        XCTAssertFalse(model.hasUnsent(for: b))
        let failed = try XCTUnwrap(model.takeUnsent(for: a))
        XCTAssertEqual(NetworkDrafts.nextFailed(on: a), failed.id)
        XCTAssertEqual(try NetworkDrafts.failedPost(failed.id, on: a).load(), "old https://\(a)/p/\(root.hash)")
        XCTAssertEqual(try NetworkDrafts.store(for: a).load(), "new")
    }

    func testLeavingClearsFailedSends() async throws {
        let fake = FakeNetwork([.init(error: URLError(.notConnectedToInternet)), .init(status: 204)])
        let model = make(fake.transport)
        model.postInBackground(to: a, text: "old", link: nil, images: [], quote: nil, removedLinks: [])
        try await waitUntil { model.hasUnsent(for: a) }
        try await model.leave()
        XCTAssertFalse(model.hasUnsent(for: a))
        XCTAssertNil(NetworkDrafts.nextFailed(on: a))
    }

    func testOnlyLastSelectedFeedPreparesRows() async throws {
        for host in [a, b] {
            KeptNetwork.shared.save(.init(threads: [.init(post: root, replies: [], more: false)]), for: host)
        }
        defer { for host in [a, b] { KeptNetwork.shared.forget(host) } }
        let model = make { _ in throw URLError(.notConnectedToInternet) }
        model.select(b)
        model.select(a)
        try await waitUntil { model.rowCache.count == 1 }
    }
}
