import CryptoKit
import XCTest
@testable import Fatline

/// Polling sends the last ETag, a 304 keeps the posts already read, and a thread follows `next` back.
final class NetworkAnswersTests: XCTestCase {
    private func client(_ server: FakeNetwork, answers: NetworkAnswers) -> NetworkClient {
        let membership = NetworkMembership.testMember("pine.example")
        return NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero, answers: answers)
    }

    private func post(_ hash: String, time: Int64, parent: String? = nil) -> String {
        #"{"hash":"\#(hash)","fid":3,"time":\#(time),"text":"hi","mentions":[],"parent":\#(parent.map { "\"\($0)\"" } ?? "null"),"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}"#
    }

    private func feed(_ hashes: [String]) -> String {
        #"{"posts":[\#(hashes.enumerated().map { post($0.element, time: Int64(100 - $0.offset)) }.joined(separator: ","))],"next":null}"#
    }

    func testOnlyTheVisibleFeedGetsPriorityAndRetriesALostSocketImmediately() async throws {
        let server = FakeNetwork([
            .init(error: URLError(.networkConnectionLost)), .init(body: feed([])),
            .init(body: feed([])), .init(body: #"{"invites":[]}"#)
        ])
        var ordinary = client(server, answers: NetworkAnswers())
        ordinary.transport = { request in
            XCTAssertEqual(HTTP.currentMetrics?.foregroundFeed, server.sent.count < 2)
            return try await server.transport(request)
        }
        var visible = ordinary
        visible.foregroundFeed = true
        visible.retryDelay = .seconds(2)
        let start = ContinuousClock.now
        _ = try await visible.feed()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        _ = try await ordinary.feed()
        _ = try await visible.invites()
        XCTAssertEqual(server.sent.map(\.networkServiceType), [.default, .default, .default, .default])
    }

    func testActivityReusesValidatedPagesForTheSameQueryOnly() async throws {
        let valid = post("ok", time: 42)
        let invalid = post(String(repeating: "x", count: 129), time: 42)
        let body = #"{"items":[{"kind":"quote","post":\#(valid)},{"kind":"mention","post":\#(invalid)}],"seen":-1}"#
        let server = FakeNetwork([
            .init(body: body, etag: "quotes"), .init(body: body, etag: "plain"),
            .init(status: 304), .init(status: 304), .init(body: #"{"items":[],"seen":42}"#, etag: "next")
        ])
        let reader = client(server, answers: NetworkAnswers())
        for unchanged in [false, true] {
            let full = try await reader.activityPageTagged(quotes: true)
            let plain = try await reader.activityPageTagged()
            XCTAssertEqual(full.unchanged, unchanged)
            XCTAssertEqual(plain.unchanged, unchanged)
            XCTAssertEqual(full.value.items.map(\.post.hash), ["ok"])
            XCTAssertNil(full.value.seen)
            XCTAssertTrue(plain.value.items.isEmpty)
        }
        XCTAssertEqual(server.sent[2].value(forHTTPHeaderField: "if-none-match"), "quotes")
        XCTAssertEqual(server.sent[3].value(forHTTPHeaderField: "if-none-match"), "plain")
        let updated = try await reader.activityPageTagged(quotes: true)
        XCTAssertTrue(updated.value.items.isEmpty)
        XCTAssertEqual(updated.value.seen, 42)
    }

    func testAPollSendsTheLastETagAndA304KeepsThePosts() async throws {
        let server = FakeNetwork([
            .init(body: feed(["0x01", "0x02"]), etag: #""v1""#),
            .init(status: 304, etag: #""v1""#),
        ])
        let client = client(server, answers: NetworkAnswers())
        let first = try await client.feed()
        let second = try await client.feed()
        XCTAssertEqual(first.map(\.hash), ["0x01", "0x02"])
        XCTAssertEqual(second, first)
        XCTAssertNil(server.sent[0].value(forHTTPHeaderField: "if-none-match"))
        XCTAssertEqual(server.sent[1].value(forHTTPHeaderField: "if-none-match"), #""v1""#)
    }

    func testAReadSaysHowLongTheNetworkTookOnA200AndA304() async throws {
        let server = FakeNetwork([
            .init(body: #"{"items":[]}"#, etag: #""v1""#, serverTiming: "app;dur=41.6"),
            .init(status: 304, etag: #""v1""#, serverTiming: "cache;desc=hit, app;dur=7"),
            .init(status: 304, etag: #""v1""#),
        ])
        let client = client(server, answers: NetworkAnswers())
        let first = try await client.threadsTagged()
        let second = try await client.threadsTagged()
        let third = try await client.threadsTagged()
        XCTAssertEqual(first.serverMs, 42)
        XCTAssertEqual(second.serverMs, 7)
        XCTAssertTrue(second.unchanged)
        XCTAssertNil(third.serverMs, "a network from before it said")
        XCTAssertNil(NetworkClient.serverMilliseconds("app;desc=no-duration"))
        XCTAssertNil(NetworkClient.serverMilliseconds("db;dur=3"))
    }

    func testAReadCarriesRequestMetricsFromTheHTTPTransport() async throws {
        let membership = NetworkMembership.testMember("pine.example")
        let client = NetworkClient(membership: membership, transport: { request in
            HTTP.currentMetrics?.set(HTTP.RequestMetrics(networkProtocol: "h3", reusedConnection: false))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["etag": #""v1""#, "server-timing": "app;dur=19"])!
            return (Data(#"{"items":[]}"#.utf8), response)
        }, retryDelay: .zero, answers: NetworkAnswers())
        let read = try await client.threadsTagged()
        XCTAssertEqual(read.serverMs, 19)
        XCTAssertEqual(read.requestMetrics, HTTP.RequestMetrics(networkProtocol: "h3", reusedConnection: false))
    }

    func testUnchangedThreadPageKeepsOnlyValidPosts() async throws {
        let count = ProcessInfo.processInfo.environment["FATLINE_BENCH_ROWS"] == "1" ? 100 : 1
        let items = (0..<NetworkLimits.page).map { i in
            let root = post("r\(i)", time: Int64(i))
            let first = post("a\(i)", time: Int64(i + 1), parent: "r\(i)")
            let second = post("b\(i)", time: Int64(i + 2), parent: "r\(i)")
            return #"{"post":\#(root),"replies":[\#(first),\#(second)],"more":false}"#
        }
        let page = #"{"items":[\#(items.joined(separator: ","))]}"#
        let bad = page.replacingOccurrences(of: #""hash":"r0""#, with: #""hash":"\#(String(repeating: "x", count: 129))""#)
        let server = FakeNetwork([.init(body: bad, etag: "v1")] + Array(repeating: .init(status: 304), count: count * 9))
        let client = client(server, answers: NetworkAnswers())
        let first = try await client.threadsTagged()
        XCTAssertEqual(first.value.threads.count, NetworkLimits.page - 1)
        var durations: [Double] = []
        for _ in 0..<9 {
            var last = first
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<count { last = try await client.threadsTagged() }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            durations.append(Double(elapsed) / Double(count) / 1e6)
            XCTAssertTrue(last.unchanged)
            XCTAssertEqual(last.value.threads, first.value.threads)
        }
        if count > 1 { print("Median unchanged Home read in ms", durations.sorted()[4]) }
    }

    func testANewETagReplacesTheKeptOne() async throws {
        let server = FakeNetwork([
            .init(body: feed(["0x01"]), etag: #""v1""#),
            .init(body: feed(["0x03", "0x01"]), etag: #""v2""#),
            .init(status: 304),
        ])
        let client = client(server, answers: NetworkAnswers())
        _ = try await client.feed()
        let changed = try await client.feed()
        let again = try await client.feed()
        XCTAssertEqual(changed.map(\.hash), ["0x03", "0x01"])
        XCTAssertEqual(again, changed)
        XCTAssertEqual(server.sent[2].value(forHTTPHeaderField: "if-none-match"), #""v2""#)
    }

    func testA304WithNothingKeptIsAnError() async {
        let server = FakeNetwork([.init(status: 304)])
        do {
            _ = try await client(server, answers: NetworkAnswers()).feed()
            XCTFail("A 304 with nothing kept should fail")
        } catch {
            XCTAssertNotNil(error as? NetworkError)
        }
    }

    func testAnAnswerWithoutAnETagIsntKept() async throws {
        let server = FakeNetwork([.init(body: feed(["0x01"])), .init(body: feed(["0x01"]))])
        let client = client(server, answers: NetworkAnswers())
        _ = try await client.feed()
        _ = try await client.feed()
        XCTAssertNil(server.sent[1].value(forHTTPHeaderField: "if-none-match"))
    }

    func testOtherAccountsAndPagesKeepTheirOwnETags() async throws {
        let answers = NetworkAnswers()
        let server = FakeNetwork([
            .init(body: feed(["0x01"]), etag: #""feed""#),
            .init(body: #"{"items":[]}"#, etag: #""activity""#),
            .init(status: 304),
            .init(status: 304),
        ])
        let client = client(server, answers: answers)
        _ = try await client.feed()
        _ = try await client.activity()
        _ = try await client.activity()
        _ = try await client.feed()
        XCTAssertEqual(server.sent[2].value(forHTTPHeaderField: "if-none-match"), #""activity""#)
        XCTAssertEqual(server.sent[3].value(forHTTPHeaderField: "if-none-match"), #""feed""#)
    }

    func testSignOutDiscardsAnOutstandingReadEvenIfTheHostIsRejoined() async throws {
        let answers = NetworkAnswers()
        let other = answers.lifetime(for: "oak.example")
        var reader = client(FakeNetwork([FakeNetwork.Answer]()), answers: answers)
        let body = Data(feed(["0x01"]).utf8)
        reader.transport = { request in
            answers.forget(host: "pine.example")
            _ = answers.lifetime(for: "pine.example")
            return (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["etag": "old"])!)
        }
        do {
            _ = try await reader.feed()
            XCTFail("A read from before sign-out should be discarded")
        } catch is CancellationError {}
        XCTAssertTrue(answers.isCurrent(other))
        let lifetime = answers.lifetime(for: "pine.example")
        answers.forgetAll()
        answers.keep("3@pine.example/feed?", etag: "late", data: body, lifetime: lifetime)
        XCTAssertNil(answers.answer("3@pine.example/feed?"))
        XCTAssertFalse(answers.isCurrent(other))
    }

    func testForegroundFeedValidatesAfterThreadChurnAndStillAcceptsAnUpdate() async throws {
        let answers = NetworkAnswers()
        let server = FakeNetwork([
            .init(body: feed(["older"]), etag: "v1"), .init(status: 304),
            .init(body: feed(["newer"]), etag: "v2")
        ])
        var reader = client(server, answers: answers)
        reader.foregroundFeed = true
        let first = try await reader.feedTagged()
        for index in 0..<NetworkAnswers.limit { answers.keep("page \(index)", etag: "tag", data: Data()) }
        XCTAssertNil(answers.answer("page 0"))
        XCTAssertNotNil(answers.answer("page 1"))
        let same = try await reader.feedTagged()
        XCTAssertTrue(same.unchanged)
        XCTAssertEqual(same.value, first.value)
        XCTAssertEqual(server.sent[1].value(forHTTPHeaderField: "if-none-match"), "v1")
        let changed = try await reader.feedTagged()
        XCTAssertFalse(changed.unchanged)
        XCTAssertEqual(changed.value.map(\.hash), ["newer"])
        XCTAssertEqual(changed.etag, "v2")
    }

    func testForegroundReservationMovesAndRespectsSignOut() {
        let answers = NetworkAnswers()
        let old = "3@pine.example/feed?"
        let new = "4@oak.example/feed?"
        for address in [old, new] {
            _ = answers.answer(address, foreground: true)
            answers.keep(address, etag: "v1", data: Data())
        }
        for index in 0..<NetworkAnswers.limit { answers.keep("page \(index)", etag: "tag", data: Data()) }
        XCTAssertNil(answers.answer(old))
        XCTAssertNotNil(answers.answer(new))
        answers.forget(host: "oak.example")
        XCTAssertNil(answers.answer(new))
    }

    func testWakeUnknownAuthorsIncludeJoinsActivityAndParents() {
        let member = NetworkMember(fid: 1, username: "one", displayName: "", bio: "", role: "member", joined: 0, muted: false)
        func item(_ fid: UInt64) -> NetworkPost {
            NetworkPost(hash: "p", fid: fid, time: 1, text: "hi", mentions: [], parent: nil,
                        embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
        }
        func needsRead(_ posts: [NetworkPost], joins: [NetworkJoin] = [], activity: [NetworkActivity.Item] = []) -> Bool {
            NetworkModel.hasUnknownAuthor(posts: posts, joins: joins, activity: activity, members: [1: member], lookedUp: [2])
        }
        XCTAssertFalse(needsRead([item(1), item(2)]))
        XCTAssertTrue(needsRead([item(3)]))
        XCTAssertTrue(needsRead([], joins: [NetworkJoin(fid: 3, username: "three", avatar: nil, time: 1)]))
        XCTAssertTrue(needsRead([], activity: [.init(kind: "like", post: item(3))]))
        XCTAssertTrue(needsRead([], activity: [.init(kind: "reply", post: item(1), parent: item(3))]))
        XCTAssertFalse(needsRead([], activity: [.init(kind: "reply", post: item(1), parent: item(2))]))
    }

    func testOnlyTheLatestAnswersAreKept() {
        let answers = NetworkAnswers()
        for index in 0...NetworkAnswers.limit { answers.keep("page \(index)", etag: "\(index)", data: Data()) }
        XCTAssertNil(answers.answer("page 0"))
        XCTAssertEqual(answers.answer("page \(NetworkAnswers.limit)")?.etag, "\(NetworkAnswers.limit)")
    }

    // MARK: Threads

    func testRepeatedThreadPagesKeepTheNewestRawLimitBeforeFiltering() async throws {
        let root = post("root", time: 1)
        let invalid = post(String(repeating: "x", count: 129), time: 2)
        let recent = (0..<(NetworkLimits.replies - 2)).map { post("r\($0)", time: Int64($0 + 5)) }.joined(separator: ",")
        let older = [post("outside", time: 1), invalid, post("inside", time: 3)].joined(separator: ",")
        let server = FakeNetwork([
            .init(body: #"{"post":\#(root),"replies":[\#(recent)],"next":"older"}"#, etag: "a"),
            .init(body: #"{"post":\#(root),"replies":[\#(older)]}"#, etag: "b"),
            .init(status: 304), .init(status: 304),
            .init(body: #"{"post":\#(root),"replies":[\#(invalid)]}"#, etag: "c"),
            .init(status: 304)
        ])
        let reader = client(server, answers: NetworkAnswers())
        for _ in 0..<2 {
            let page = try await reader.thread("root")
            XCTAssertEqual(page.replies.count, NetworkLimits.replies - 1)
            XCTAssertEqual(page.replies.first?.hash, "inside")
            XCTAssertEqual(page.replies.last?.hash, "r\(NetworkLimits.replies - 3)")
        }
        XCTAssertEqual(server.sent[2].value(forHTTPHeaderField: "if-none-match"), "a")
        XCTAssertEqual(server.sent[3].value(forHTTPHeaderField: "if-none-match"), "b")
        for _ in 0..<2 {
            let page = try await reader.thread("root")
            XCTAssertTrue(page.replies.isEmpty)
        }
    }

    func testThreadPropagatesAnOlderPageFailure() async throws {
        let root = post("0xr", time: 1)
        let server = FakeNetwork([
            .init(body: #"{"post":\#(root),"replies":[],"next":"older"}"#),
            .init(status: 500, body: #"{"message":"No more replies"}"#),
        ])
        do {
            _ = try await client(server, answers: NetworkAnswers()).thread("0xr")
            XCTFail("An incomplete thread should not replace the last good copy")
        } catch {
            XCTAssertEqual(error as? NetworkError, .server(status: 500, message: "No more replies"))
        }
    }

    func testAThreadFollowsNextForOlderReplies() async throws {
        let root = post("0xr", time: 1)
        let newer = [post("0x3", time: 30, parent: "0xr"), post("0x4", time: 40, parent: "0xr")].joined(separator: ",")
        let older = [post("0x1", time: 10, parent: "0xr"), post("0x2", time: 20, parent: "0xr")].joined(separator: ",")
        let server = FakeNetwork([
            .init(body: #"{"post":\#(root),"replies":[\#(newer)],"next":"older"}"#),
            .init(body: #"{"post":\#(root),"replies":[\#(older)],"next":null}"#),
        ])
        let thread = try await client(server, answers: NetworkAnswers()).thread("0xr")
        XCTAssertEqual(thread.replies.map(\.hash), ["0x1", "0x2", "0x3", "0x4"])
        XCTAssertEqual(server.sent.count, 2)
        XCTAssertEqual(URLComponents(url: server.sent[1].url!, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "cursor", value: "older")])
    }

    func testAThreadStopsAtACursorItSawBefore() async throws {
        let root = post("0xr", time: 1)
        let reply = post("0x1", time: 10, parent: "0xr")
        let looping = #"{"post":\#(root),"replies":[\#(reply)],"next":"same"}"#
        let server = FakeNetwork([.init(body: looping), .init(body: looping), .init(body: looping)])
        let thread = try await client(server, answers: NetworkAnswers()).thread("0xr")
        XCTAssertEqual(server.sent.count, 2)
        XCTAssertEqual(thread.replies.count, 2)
    }

    func testAThreadFromBeforePagesReadsOnce() async throws {
        let root = post("0xr", time: 1)
        let server = FakeNetwork([.init(body: #"{"post":\#(root),"replies":[\#(post("0x1", time: 10, parent: "0xr"))]}"#)])
        let thread = try await client(server, answers: NetworkAnswers()).thread("0xr")
        XCTAssertEqual(thread.replies.map(\.hash), ["0x1"])
        XCTAssertEqual(server.sent.count, 1)
    }

    /// I4: a network that comes off this device takes its kept answers with it, and only its own.
    func testForgettingANetworkForgetsOnlyItsAnswers() {
        let answers = NetworkAnswers()
        answers.keep("3@pine.example/feed?threads=1", etag: "a", data: Data())
        answers.keep("7@pine.example/activity?likes=1", etag: "b", data: Data())
        answers.keep("3@pine.example.org/feed?threads=1", etag: "c", data: Data())
        answers.keep("3@oak.example/feed?threads=1", etag: "d", data: Data())
        answers.forget(host: "pine.example")
        XCTAssertNil(answers.answer("3@pine.example/feed?threads=1"))
        XCTAssertNil(answers.answer("7@pine.example/activity?likes=1"), "whichever account asked")
        XCTAssertEqual(answers.answer("3@pine.example.org/feed?threads=1")?.etag, "c", "a host that only starts the same stays")
        XCTAssertEqual(answers.answer("3@oak.example/feed?threads=1")?.etag, "d")
        answers.forgetAll()
        XCTAssertNil(answers.answer("3@oak.example/feed?threads=1"))
    }
}
