import CryptoKit
import ImageIO
import XCTest
@testable import Fatline

/// Stands in for a network the model reads, answering by route rather than in order, since the model's
/// reads go out together. Keeps each request's method and path, in the order they arrived.
final class RoutedNetwork: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [String] = []
    private var happened: [String] = []
    private var addresses: [String] = []
    /// Answers by "METHOD path", the path without `/api/v1/` or the query.
    var routes: [String: (status: Int, body: String)]
    /// How long a route takes to answer, for requests that must overlap or must not.
    var delays: [String: Duration] = [:]

    init(_ routes: [String: (status: Int, body: String)]) { self.routes = routes }

    /// "GET feed", "PATCH me", ...: what was asked, oldest first.
    var sent: [String] { lock.withLock { asked } }

    func count(_ route: String) -> Int { sent.filter { $0 == route }.count }

    /// "start POST messages", "end POST messages", ...: when each request began and was answered.
    var events: [String] { lock.withLock { happened } }

    /// Each request's whole address, host and query too, oldest first.
    var urls: [String] { lock.withLock { addresses } }

    /// Forgets what was asked so far, so a test counts only what follows.
    func reset() { lock.withLock { asked = []; happened = []; addresses = [] } }

    var transport: NetworkClient.Transport {
        { [self] request in
            let path = request.url!.path.replacingOccurrences(of: "/api/v1/", with: "")
            let route = "\(request.httpMethod ?? "GET") \(path)"
            let (answer, delay) = lock.withLock {
                asked.append(route)
                addresses.append(request.url!.absoluteString)
                happened.append("start \(route)")
                return (routes[route] ?? (404, #"{"error":"not here"}"#), delays[route])
            }
            if let delay { try await Task.sleep(for: delay) }
            lock.withLock { happened.append("end \(route)") }
            return (Data(answer.body.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: nil)!)
        }
    }
}

/// How many requests the model's work sends, through its transport seam (`NetworkModel(memberships:transport:)`).
@MainActor
final class NetworkModelRequestTests: XCTestCase {
    /// A host of its own for each test, so nothing kept on disk or in `NetworkAnswers.shared` is shared.
    private let host = "requests-\(UUID().uuidString.prefix(8).lowercased()).example"

    private func member(_ fid: Int, _ username: String, name: String, bio: String = "", role: String = "member") -> String {
        #"{"fid":\#(fid),"username":"\#(username)","displayName":"\#(name)","bio":"\#(bio)","role":"\#(role)","joined":100,"muted":false,"avatar":null,"ownAvatar":false}"#
    }

    private func network(you: String) -> RoutedNetwork {
        RoutedNetwork([
            "GET feed": (200, #"{"items":[],"posts":[]}"#),
            "GET activity": (200, #"{"items":[]}"#),
            "GET network": (200, #"{"name":"Pine Street","retention":"30 days","you":\#(you)}"#),
            "GET members": (200, #"{"members":[\#(member(3, "ada", name: "Ada")),\#(member(4, "bo", name: "Bo"))]}"#),
            "GET stories": (200, #"{"people":[]}"#),
        ])
    }

    private func model(_ fake: RoutedNetwork) -> NetworkModel {
        var membership = NetworkMembership.testMember(host)
        // Already on post-quantum keys: otherwise the first read starts a detached `POST /me/pq`
        // (`NetworkPQMove`), which lands among the requests these tests count.
        membership.pqOn = true
        return NetworkModel(memberships: [membership], transport: fake.transport)
    }

    func testTheFirstReadAsksForMembers() async {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        XCTAssertEqual(fake.count("GET members"), 1)
        XCTAssertEqual(fake.count("GET network"), 1)
        XCTAssertEqual(model.members.map(\.displayName), ["Ada", "Bo"])
    }

    /// A read under way as iOS suspended the app is called off when the app comes back, and a fresh one
    /// goes, rather than the feed waiting out its timeout and its failure putting up the banner.
    func testAReadFromBeforeTheAppCameBackIsCalledOff() async {
        let fake = network(you: member(3, "ada", name: "Ada"))
        fake.delays["GET feed"] = .seconds(30)
        let model = model(fake)
        model.appInFront = true
        let stale = Task { await model.refresh() }
        while fake.count("GET feed") == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        model.appInFront = false
        try? await Task.sleep(for: .milliseconds(5))
        model.appInFront = true
        fake.delays["GET feed"] = nil
        await model.refresh()
        XCTAssertEqual(fake.count("GET feed"), 2)
        XCTAssertNotNil(model.lastRead, "the fresh read went through")
        XCTAssertNil(model.problem)
        await stale.value
        XCTAssertNil(model.problem, "the one called off says nothing")
    }

    /// Your new name shows in rows at once (they read the members list), with one request. The feed's read
    /// skips members inside `slowPollInterval`, which would leave your old name for up to 10 minutes.
    func testSavingYourProfileChangesYourRowAtOnceWithOneRequest() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["PATCH me"] = (200, member(3, "ada", name: "Ada Lovelace", bio: "Engines"))
        fake.reset()
        try await model.updateProfile(displayName: "Ada Lovelace", bio: "Engines")
        XCTAssertEqual(fake.sent, ["PATCH me"])
        XCTAssertEqual(model.you?.displayName, "Ada Lovelace")
        XCTAssertEqual(model.member(fid: 3)?.displayName, "Ada Lovelace")
        XCTAssertEqual(model.member(fid: 3)?.bio, "Engines")
        XCTAssertEqual(model.member(fid: 4)?.displayName, "Bo", "nobody else changes")
    }

    /// A quick like then unlike go out one after the other, in that order, and the post is read back once,
    /// after the last. Sent at once, they could arrive the other way round.
    func testQuickLikeTapsGoOutInOrderWithOneReadAfterTheLast() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["POST messages"] = (200, #"{"hash":"0xab"}"#)
        fake.delays["POST messages"] = .milliseconds(40)
        let post = try JSONDecoder().decode(NetworkPost.self, from: Data(#"{"hash":"0x0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}"#.utf8))
        fake.reset()
        async let like = model.toggleLike(post, liked: false)
        try await Task.sleep(for: .milliseconds(5))
        async let unlike = model.toggleLike(post, liked: true)
        let sent = await (like, unlike)
        XCTAssertTrue(sent.0)
        XCTAssertTrue(sent.1)
        XCTAssertNil(model.problem)
        XCTAssertEqual(fake.events, ["start POST messages", "end POST messages", "start POST messages", "end POST messages",
                                     "start GET feed", "end GET feed"])
    }

    func testAThreadLikeReadsOnlyTheCopiesShowingAndReadsThemTogether() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let hash = "0x" + String(repeating: "ab", count: 20)
        let body = #"{"hash":"\#(hash)","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}"#
        let post = try JSONDecoder().decode(NetworkPost.self, from: Data(body.utf8))
        fake.routes["POST messages"] = (200, #"{"hash":"0xab"}"#)
        fake.routes["GET posts/\(hash)"] = (200, #"{"post":\#(body),"replies":[]}"#)
        let model = model(fake)
        await model.refresh()
        fake.reset()
        let read: @MainActor () async -> Void = { _ = try? await model.thread(hash) }
        let liked = await model.toggleLike(post, liked: false, reread: read)
        XCTAssertTrue(liked)
        XCTAssertEqual(fake.sent, ["POST messages", "GET posts/\(hash)"])

        fake.routes["GET feed"] = (200, #"{"posts":[\#(body)]}"#)
        await model.refresh()
        fake.reset()
        fake.delays["GET feed"] = .milliseconds(100)
        let unliked = await model.toggleLike(post, liked: true, reread: read)
        XCTAssertTrue(unliked)
        XCTAssertEqual(fake.sent.sorted(), ["GET feed", "GET posts/\(hash)", "POST messages"])
        let starts = try XCTUnwrap(fake.events.firstIndex(of: "start GET posts/\(hash)"))
        XCTAssertGreaterThan(starts, try XCTUnwrap(fake.events.firstIndex(of: "end POST messages")))
        XCTAssertLessThan(starts, try XCTUnwrap(fake.events.firstIndex(of: "end GET feed")))
    }

    /// A like the network turns down says so, so the row flips its heart back with a warning, and reads
    /// nothing back.
    func testALikeThatFailsSaysSo() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["POST messages"] = (500, #"{"error":"down"}"#)
        let post = try JSONDecoder().decode(NetworkPost.self, from: Data(#"{"hash":"0x0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}"#.utf8))
        fake.reset()
        var reload = ThreadReload()
        reload.wrote()
        let sent = await model.toggleLike(post, liked: false) {
            if reload.done() { reload.read() }
        }
        XCTAssertEqual(reload.writes, 0)
        XCTAssertFalse(sent)
        XCTAssertNotNil(model.problem)
        XCTAssertFalse(fake.events.contains("start GET feed"))
    }

    /// #22: a quoted post or a notification's post that the feed has opens with no request first.
    func testAPostTheFeedHasIsThereToOpenWithNoRequest() async {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let hash = "0x" + String(repeating: "ab", count: 20)
        fake.routes["GET feed"] = (200, #"{"posts":[{"hash":"\#(hash)","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}]}"#)
        let model = model(fake)
        await model.refresh()
        fake.reset()
        XCTAssertEqual(model.feedPost(hash.uppercased().replacingOccurrences(of: "0X", with: "0x"))?.hash, hash, "whatever the hash's case")
        XCTAssertNil(model.feedPost("0x" + String(repeating: "cd", count: 20)), "one the feed hasn't is asked for, as before")
        XCTAssertEqual(fake.sent, [])
    }

    /// #22: the feed's read after your like says when it started, after the like, so a thread that reads
    /// itself after the like knows that change holds nothing new (`ThreadReload`).
    func testTheFeedsReadAfterALikeSaysWhenItStarted() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let hash = "0x" + String(repeating: "ab", count: 20)
        // Unsigned, so it shows hidden (NetworkSignatures), which keeps its count of replies: a reply
        // landing beside the like is what changes it here.
        func feed(replies: Int) -> String {
            #"{"posts":[{"hash":"\#(hash)","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":\#(replies),"likes":0,"liked":false,"deleted":false}]}"#
        }
        fake.routes["GET feed"] = (200, feed(replies: 0))
        let model = model(fake)
        XCTAssertEqual(model.threadsReadStarted, .distantFuture, "nothing read yet")
        await model.refresh()
        let firstRead = model.threadsReadStarted
        XCTAssertLessThan(firstRead, .now)
        fake.routes["POST messages"] = (200, #"{"hash":"0xab"}"#)
        fake.routes["GET feed"] = (200, feed(replies: 1))
        let tapped = Date.now
        let sent = await model.toggleLike(try XCTUnwrap(model.feedPost(hash)), liked: false)
        XCTAssertTrue(sent)
        XCTAssertEqual(model.feedPost(hash)?.replies, 1, "the feed's read after the like changed it")
        XCTAssertGreaterThanOrEqual(model.threadsReadStarted, tapped)
        XCTAssertLessThan(model.threadsReadStarted, .now)
    }

    func testDelayedActivityCannotRestoreAnOlderFeedAfterALike() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let hash = "0x" + String(repeating: "ab", count: 20)
        func feed(_ replies: Int) -> String {
            #"{"posts":[{"hash":"\#(hash)","fid":4,"time":100,"text":"Soup Sunday?","mentions":[],"parent":null,"embeds":[],"replies":\#(replies),"likes":0,"liked":false,"deleted":false}]}"#
        }
        fake.routes["GET feed"] = (200, feed(0))
        fake.routes["POST messages"] = (200, #"{"hash":"0xab"}"#)
        let (activity, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        var membership = NetworkMembership.testMember(host)
        membership.pqOn = true
        let model = NetworkModel(memberships: [membership]) { request in
            let answer = try await fake.transport(request)
            if request.url?.lastPathComponent == "activity" {
                for await _ in activity { break }
            }
            return answer
        }
        let poll = Task { await model.refresh() }
        for _ in 0..<200 {
            if model.feedPost(hash) != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let post = try XCTUnwrap(model.feedPost(hash))
        XCTAssertEqual(post.replies, 0)
        fake.routes["GET feed"] = (200, feed(1))
        let sent = await model.toggleLike(post, liked: false)
        XCTAssertTrue(sent)
        XCTAssertEqual(model.feedPost(hash)?.replies, 1)
        let newer = model.threadsReadStarted
        gate.finish()
        await poll.value
        XCTAssertEqual(model.feedPost(hash)?.replies, 1)
        XCTAssertEqual(model.threadsReadStarted, newer)
        XCTAssertEqual(fake.count("GET feed"), 2)
    }

    func testActivityTimesUpdateTheRosterWithoutEvictingCasts() async {
        let ada = member(3, "ada", name: "Ada")
        let fake = network(you: ada)
        let model = model(fake)
        await model.refresh()
        let post = NetworkPost(hash: "one", fid: 4, time: 100, text: "A post", mentions: [],
                               parent: nil, embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
        _ = model.cast(for: post)
        XCTAssertEqual(model.rowCache.count, 1)
        func update(_ name: String, active: Int) async {
            let bo = member(4, name, name: "Bo").dropLast()
            fake.routes["GET members"] = (200, #"{"members":[\#(ada),\#(bo),"active":\#(active)}]}"#)
            await model.refreshMembers()
        }
        await update("bo", active: 200)
        XCTAssertEqual(model.member(fid: 4)?.active, 200)
        XCTAssertEqual(model.rowCache.count, 1)
        await update("bea", active: 201)
        XCTAssertEqual(model.member(fid: 4)?.handle, "bea")
        XCTAssertEqual(model.rowCache.count, 0)
    }

    /// #4: removing a passkey counts as a write on its network, so the banner reads the list at once after
    /// it, even if the network turned it down; another network's count stays.
    func testRemovingAPasskeyCountsAsAWrite() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        XCTAssertNil(model.passkeyWrites[host])
        fake.routes["DELETE passkeys/abc"] = (204, "")
        try await model.removePasskey("abc", on: host)
        XCTAssertEqual(model.passkeyWrites[host], 1)
        fake.routes["DELETE passkeys/abc"] = (500, #"{"error":"down"}"#)
        try? await model.removePasskey("abc", on: host)
        XCTAssertEqual(model.passkeyWrites[host], 2)
        XCTAssertNil(model.passkeyWrites["other.example"])
        XCTAssertEqual(fake.count("DELETE passkeys/abc"), 2)
    }

    /// #8: a network not showing has its Activity asked as its first read will ask it once chosen, with
    /// stories when it last took them, so that read's ETag matches and an unchanged page is a 304.
    func testAnotherNetworksActivityIsAskedAsItsFirstReadWillAskIt() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let others = ["stories-\(UUID().uuidString.prefix(8).lowercased()).example", "plain-\(UUID().uuidString.prefix(8).lowercased()).example"]
        KeptNetwork.shared.save(KeptNetwork.Kept(storiesOn: true), for: others[0])
        KeptNetwork.shared.save(KeptNetwork.Kept(storiesOn: false), for: others[1])
        defer { for other in others { KeptNetwork.shared.forget(other) } }
        let memberships = ([host] + others).map {
            NetworkMembership.testMember($0)
        }
        let model = NetworkModel(memberships: memberships, transport: fake.transport)
        await model.checkOthers()
        let activity = { (host: String) in fake.urls.filter { $0.contains(host) && $0.contains("/activity") } }
        XCTAssertEqual(activity(others[0]).count, 1)
        XCTAssertTrue(activity(others[0])[0].contains("storyreplies=1"), "it took stories when last read")
        XCTAssertEqual(activity(others[1]).count, 1)
        XCTAssertFalse(activity(others[1])[0].contains("storyreplies"), "it didn't")
        XCTAssertTrue(activity(host).isEmpty, "the network showing isn't one of the others")
        // Chosen, its first read asks the very same address.
        for other in others {
            model.select(other)
            await model.refresh()
            let asked = activity(other)
            XCTAssertEqual(asked.count, 2, other)
            XCTAssertEqual(asked.first, asked.last, "the same address, so the kept ETag goes with it")
        }
    }

    private func browserSignedIn(at added: Int64, seen: Int64? = nil) -> String {
        let key = "0x" + String(repeating: String(format: "%x", added % 16), count: 64)
        return #"{"items":[],"browsers":[{"key":"\#(key)","label":"Chrome on Mac","added":\#(added),"ended":null}]\#(seen.map { ",\"seen\":\($0)" } ?? "")}"#
    }

    /// Activity read on the web: the network's `seen` takes the dot and count away here, and hands the
    /// time to Notification Center's clearing, once.
    func testActivityReadOnAnotherDeviceIsReadHere() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        fake.routes["GET activity"] = (200, browserSignedIn(at: 1_000))
        let model = model(fake)
        var cleared: [Int64] = []
        model.activityReadElsewhere = { host, time in
            XCTAssertEqual(host, self.host)
            cleared.append(time)
        }
        await model.refresh()
        XCTAssertFalse(model.hasNewActivity, "the first look counts as seen")
        fake.routes["GET activity"] = (200, browserSignedIn(at: 2_000))
        await model.refresh()
        XCTAssertEqual(model.newActivityCount, 1)
        fake.routes["GET activity"] = (200, browserSignedIn(at: 2_000, seen: 2_000))
        await model.refresh()
        XCTAssertFalse(model.hasNewActivity, "read on another device")
        XCTAssertEqual(cleared, [2_000])
        await model.refresh()
        XCTAssertEqual(cleared, [2_000], "only when it moves")
        XCTAssertEqual(fake.count("PUT me/seen"), 0, "what the network said isn't told back to it")
    }

    /// Activity on screen tells the network how far, so the member's other devices count it read; only
    /// when it moved, and never what the network said already.
    func testActivityOnScreenTellsTheNetworkOnceItMoves() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        fake.routes["GET activity"] = (200, browserSignedIn(at: 1_000))
        fake.routes["PUT me/seen"] = (204, "")
        let model = model(fake)
        await model.refresh()
        _ = try await model.activity()
        for _ in 0..<200 where fake.count("PUT me/seen") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(fake.count("PUT me/seen"), 1)
        _ = try await model.activity()
        fake.routes["GET activity"] = (200, browserSignedIn(at: 3_000, seen: 3_000))
        _ = try await model.activity()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(fake.count("PUT me/seen"), 1, "nothing new, then only what another device read")
        fake.routes["GET activity"] = (200, browserSignedIn(at: 4_000, seen: 3_000))
        _ = try await model.activity()
        for _ in 0..<200 where fake.count("PUT me/seen") == 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(fake.count("PUT me/seen"), 2)
    }

    /// The composer has closed and the post goes from the model; Sent says when it's in, and the feed is read
    /// after it.
    func testAPostFromAClosedComposerGoesAndSaysSent() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["POST messages"] = (200, #"{"hash":"0xab"}"#)
        fake.reset()
        model.postInBackground(to: host, text: "Soup at six", link: nil, images: [], quote: nil, removedLinks: [])
        for _ in 0..<200 where fake.count("GET feed") == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(Array(fake.sent.prefix(2)), ["POST messages", "GET feed"], "sent, then the feed read after it")
        XCTAssertEqual(model.toast, "Sent")
        XCTAssertFalse(model.hasUnsent(for: host))
    }

    /// A text-only post that doesn't go waits for the composer whole, saying why, and its text is the
    /// draft again. (Posts with pictures stay inline in `pendingPosts` with Retry / Delete.)
    func testAPostThatDoesntGoWaitsForTheComposerWhole() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["POST messages"] = (500, #"{"error":"down"}"#)
        let removed: Set<URL> = [URL(string: "https://example.com/soup")!]
        model.postInBackground(to: host, text: "Soup at six https://example.com/soup", link: nil, images: [], quote: nil,
                               removedLinks: removed)
        for _ in 0..<200 where !model.hasUnsent(for: host) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.takeUnsent(for: "elsewhere.example"), "only the composer on its own network takes it")
        let unsent = try XCTUnwrap(model.takeUnsent(for: host))
        XCTAssertEqual(unsent.text, "Soup at six https://example.com/soup")
        XCTAssertEqual(unsent.removedLinks, removed)
        XCTAssertFalse(unsent.problem.isEmpty)
        XCTAssertFalse(model.hasUnsent(for: host), "taken once")
        XCTAssertEqual(try NetworkDrafts.failedPost(unsent.id, on: host).load(), "Soup at six https://example.com/soup")
        XCTAssertNotEqual(model.toast, "Sent")
        NetworkDrafts.forget(host)
    }

    /// A link's card that never went is due again: your own post's, past the first two minutes, with a link
    /// to a page and no card yet.
    func testOnlyYourOwnPostsWithNoCardAreDueOne() {
        let now = Date(timeIntervalSince1970: 10_000)
        let link = NetworkPost.Embed(type: "link", url: "https://x.com/ada/status/1")
        let carded = NetworkPost.Embed(type: "link", url: "https://example.com", preview: .init(title: "Soup"))
        // A link to a post on this network that was deleted since.
        let gone = NetworkPost.Embed(type: "link", url: "https://pine.example/p/0x" + String(repeating: "ab", count: 20))
        let picture = NetworkPost.Embed(type: "image", width: 1, height: 1, src: "https://example.com/a")
        func post(_ hash: String, fid: UInt64 = 3, age: Int64 = 600, deleted: Bool = false, _ embeds: [NetworkPost.Embed]) -> NetworkPost {
            NetworkPost(hash: hash, fid: fid, time: 10_000 - age, text: "Soup", mentions: [], parent: nil, embeds: embeds,
                        replies: 0, likes: 0, liked: false, deleted: deleted)
        }
        let due = NetworkModel.missingPreviews([
            post("0x1", [picture, link]), post("0x2", fid: 4, [link]), post("0x3", age: 60, [link]), post("0x4", [carded]),
            post("0x5", [gone, link, carded]), post("0x8", [gone]), post("0x6", [picture]), post("0x7", deleted: true, [link]),
        ], fid: 3, host: "pine.example", now: now)
        XCTAssertEqual(due.map(\.hash), ["0x1", "0x5"])
        XCTAssertEqual(due.map(\.links), [["https://x.com/ada/status/1"], ["https://x.com/ada/status/1"]], "only the links with no card")
    }

    /// Pictures an older build kept in Caches move out of it once, and backups leave them out.
    func testPicturesMoveOutOfCaches() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let caches = root.appending(path: "Caches"), support = root.appending(path: "Support")
        try files.createDirectory(at: caches.appending(path: "Pictures"), withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: caches.appending(path: "Pictures/Cache.db"))
        let folder = Platform.pictureFolder(in: support, from: caches)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: "Cache.db")), Data("kept".utf8))
        XCTAssertFalse(files.fileExists(atPath: caches.appending(path: "Pictures").path))
        XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        // Again, as each launch does, and with nothing to move.
        XCTAssertEqual(Platform.pictureFolder(in: support, from: caches), folder)
        XCTAssertTrue(files.fileExists(atPath: folder.appending(path: "Cache.db").path))
        XCTAssertTrue(files.fileExists(atPath: Platform.pictureFolder(in: root.appending(path: "New"), from: caches).path))
    }

    private static func png() -> Data? {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(red: 0.2, green: 0.4, blue: 0.3, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        guard let image = context?.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Pulling Members or Muted down reads members, even a moment after the last read did.
    func testPullingMembersDownReadsMembersAgain() async {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let model = model(fake)
        await model.refresh()
        fake.routes["GET members"] = (200, #"{"members":[\#(member(3, "ada", name: "Ada")),\#(member(4, "bo", name: "Bo")),\#(member(5, "cy", name: "Cy"))]}"#)
        fake.reset()
        await model.refresh()
        XCTAssertEqual(fake.count("GET members"), 0, "the poll's read skips members inside slowPollInterval")
        await model.refreshMembers()
        XCTAssertEqual(fake.count("GET members"), 1)
        XCTAssertEqual(model.members.map(\.displayName), ["Ada", "Bo", "Cy"])
    }

    /// Reconciling Notification Center with `seenActivity`: `note` notifies PushCenter when the network's
    /// `seen` arrives even if `seenActivity` was already at or past it, and `markActivitySeen` clears after a read.
    func testActivitySeenClearsBadgeOnNoteAndMarkActivitySeen() async {
        let fake = network(you: member(3, "ada", name: "Ada"))
        fake.routes["GET activity"] = (200, browserSignedIn(at: 1_500, seen: 1_500))
        let model = model(fake)
        var cleared: [(String, Int64)] = []
        model.activityReadElsewhere = { cleared.append(($0, $1)) }
        await model.refresh()
        XCTAssertEqual(cleared.last?.0, host)
        XCTAssertEqual(cleared.last?.1, 1_500)
        // A newer entry arrives; reading Activity clears Notification Center up to the newer time.
        fake.routes["GET activity"] = (200, browserSignedIn(at: 1_600, seen: 1_500))
        await model.refresh()
        XCTAssertEqual(model.newActivityCount, 1)
        cleared.removeAll()
        model.markActivitySeen()
        XCTAssertEqual(model.newActivityCount, 0)
        XCTAssertEqual(cleared.last?.0, host)
        XCTAssertEqual(cleared.last?.1, 1_600)
    }

    /// Speculative pre-upload while typing: picking a photo starts `POST /media` immediately so tapping
    /// Post reuses the finished upload instead of uploading a second time.
    func testPreuploadReusesUploadWhenPosting() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let mediaId = String(repeating: "a", count: 22)
        fake.routes["POST media"] = (200, #"{"id":"\#(mediaId)","url":"https://\#(host)/m/\#(mediaId)","width":1,"height":1}"#)
        fake.routes["POST messages"] = (200, #"{"hash":"0x\#(String(repeating: "1", count: 40))"}"#)
        let model = model(fake)
        await model.refresh()
        let png = try XCTUnwrap(Self.png())
        let image = try XCTUnwrap(NetworkImage(data: png))
        model.preupload(image, to: host)
        try await model.post(to: host, text: "With preuploaded photo", images: [image])
        XCTAssertEqual(fake.count("POST media"), 1, "Reused the speculative pre-upload instead of uploading twice")
        XCTAssertEqual(fake.count("POST messages"), 1)
    }

    /// Posting with pictures adds a PendingPost on frame 0, reconciles once sent, and keeps failed posts for
    /// inline Retry or Delete.
    func testPendingPhotoPostTracksRetryAndDelete() async throws {
        let fake = network(you: member(3, "ada", name: "Ada"))
        let mediaId = String(repeating: "b", count: 22)
        fake.routes["POST media"] = (200, #"{"id":"\#(mediaId)","url":"https://\#(host)/m/\#(mediaId)","width":1,"height":1}"#)
        fake.routes["POST messages"] = (500, #"{"message":"Offline"}"#)
        let model = model(fake)
        await model.refresh()
        let image = try XCTUnwrap(NetworkImage(data: try XCTUnwrap(Self.png())))

        model.postInBackground(to: host, text: "Photo post", link: nil, images: [image], quote: nil, removedLinks: [])
        XCTAssertEqual(model.pendingPosts(for: host).count, 1, "Added on frame 0")
        let pendingId = try XCTUnwrap(model.pendingPosts(for: host).first?.id)

        for _ in 0..<100 where model.pendingPosts(for: host).first?.failure == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.pendingPosts(for: host).first?.statusText, "Not sent")

        // Retry succeeds and clears the pending row.
        fake.routes["POST messages"] = (200, #"{"hash":"0x\#(String(repeating: "2", count: 40))"}"#)
        model.retryPending(pendingId)
        for _ in 0..<100 where !model.pendingPosts(for: host).isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.pendingPosts(for: host).isEmpty, "Reconciled after retry")

        // Delete removes a failed row immediately.
        fake.routes["POST messages"] = (500, #"{"message":"Offline"}"#)
        model.postInBackground(to: host, text: "Drop me", link: nil, images: [image], quote: nil, removedLinks: [])
        let dropId = try XCTUnwrap(model.pendingPosts(for: host).first?.id)
        model.deletePending(dropId)
        XCTAssertTrue(model.pendingPosts(for: host).isEmpty)
    }
}

/// The reads that find a session ending as the app comes back share one sign-in.
final class NetworkSignInSharingTests: XCTestCase {
    func testReadsSigningInTogetherShareOneSession() async throws {
        let fake = RoutedNetwork(["POST session": (200, #"{"token":"token-2","expires":4102444800}"#)])
        let slow = fake.transport
        let transport: NetworkClient.Transport = { request in
            try await Task.sleep(for: .milliseconds(50))
            return try await slow(request)
        }
        let membership = NetworkMembership(host: "pine.example", fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 0,
                                           approval: "", status: .approved)
        let repair = NetworkKeyRepair()
        let tokens = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<5 { group.addTask { try await repair.signIn(membership, signer: nil, transport: transport).token } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        XCTAssertEqual(fake.count("POST session"), 1)
        XCTAssertEqual(tokens, Array(repeating: "token-2", count: 5))
        // Once it's done, the next sign-in asks afresh.
        _ = try await repair.signIn(membership, signer: nil, transport: transport)
        XCTAssertEqual(fake.count("POST session"), 2)
    }
}
