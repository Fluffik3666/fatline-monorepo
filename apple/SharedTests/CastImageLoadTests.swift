import ImageIO
import os
import UniformTypeIdentifiers
import XCTest
@testable import Fatline

/// `CastImages.load` against a stub server that answers only when a test says so, so a test can cancel
/// callers while a download is under way and see whether the system stopped it.
@MainActor
final class CastImageLoadTests: XCTestCase {
    private var kept: URLSession?

    override func setUp() async throws {
        kept = CastImages.session
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldPicture.self]
        configuration.urlCache = nil
        CastImages.session = URLSession(configuration: configuration, delegate: CastImages.Redirects(), delegateQueue: nil)
    }

    override func tearDown() async throws {
        CastImages.session.invalidateAndCancel()
        if let kept { CastImages.session = kept }
    }

    func testACancelledSoleCallerStopsTheDownload() async throws {
        let url = Self.link()
        let caller = Task { await CastImages.load(url, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(url)
        caller.cancel()
        try await HeldPicture.waitUntilStopped(url)
        // Lets a download that wrongly kept going finish, so a failure fails here rather than hangs.
        HeldPicture.answer(url, with: try Self.picture())
        let picture = await caller.value
        XCTAssertNil(picture)
        XCTAssertNil(CastImages.cached(url, maxPixels: 32))
        try await waitUntilFinished(url)

        // The next caller starts a new download, rather than waiting on the one that stopped.
        let next = Task { await CastImages.load(url, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(url, times: 2)
        HeldPicture.answer(url, with: try Self.picture())
        let loaded = await next.value
        XCTAssertNotNil(loaded)
        XCTAssertNotNil(CastImages.cached(url, maxPixels: 32))
        try await waitUntilFinished(url)
    }

    func testASecondCallerKeepsTheDownloadGoing() async throws {
        let url = Self.link()
        let first = Task { await CastImages.load(url, maxPixels: 32) }
        let second = Task { await CastImages.load(url, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(url)
        // Both callers have joined before one leaves.
        try await waitUntil { CastImages.callersWaiting(url, maxPixels: 32) == 2 }
        XCTAssertEqual(CastImages.downloadWaiters(url), 1, "one decode and one download for both")
        first.cancel()
        let cancelled = await first.value
        XCTAssertNil(cancelled, "a cancelled caller gets nothing, at once")

        HeldPicture.answer(url, with: try Self.picture())
        let loaded = await second.value
        XCTAssertNotNil(loaded)
        XCTAssertEqual(HeldPicture.stops(url), 1, "the download finished, rather than being stopped early")
        XCTAssertEqual(HeldPicture.starts(url), 1, "one download for both callers")
        try await waitUntilFinished(url)
    }

    func testACallerAtAnotherSizeKeepsTheSharedDownloadGoing() async throws {
        let url = Self.link()
        let small = Task { await CastImages.load(url, maxPixels: 16) }
        let large = Task { await CastImages.load(url, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(url)
        // Both decodes have joined the single shared download before one leaves.
        try await waitUntil { CastImages.downloadWaiters(url) == 2 }
        XCTAssertEqual(CastImages.callersWaiting(url, maxPixels: 16), 1)
        XCTAssertEqual(CastImages.callersWaiting(url, maxPixels: 32), 1)
        small.cancel()
        let cancelled = await small.value
        XCTAssertNil(cancelled)
        try await waitUntil { CastImages.downloadWaiters(url) == 1 && CastImages.callersWaiting(url, maxPixels: 16) == 0 }
        XCTAssertEqual(HeldPicture.stops(url), 0, "the shared download stays open while another size waits")

        XCTAssertTrue(HeldPicture.answer(url, with: try Self.picture()))
        let loaded = await large.value
        XCTAssertEqual(loaded?.width, 32)
        XCTAssertEqual(HeldPicture.starts(url), 1)
        XCTAssertNil(CastImages.cached(url, maxPixels: 16), "the cancelled size wasn't decoded")
        try await waitUntilFinished(url)
    }

    func testAFailedDownloadLeavesNothingInFlight() async throws {
        let url = Self.link()
        let caller = Task { await CastImages.load(url, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(url)
        HeldPicture.answer(url, with: Data(), status: 404)
        let picture = await caller.value
        XCTAssertNil(picture)
        try await waitUntilFinished(url)
    }

    func testAViewersPictureIsKeptApartFromTheFeeds() async throws {
        let shown = Self.link()
        let viewer = Task { await CastImages.load(shown, maxPixels: 32, for: .viewer) }
        try await HeldPicture.waitUntilStarted(shown)
        HeldPicture.answer(shown, with: try Self.picture())
        let viewed = await viewer.value
        XCTAssertNotNil(viewed)
        XCTAssertEqual(CastImages.kept(shown, maxPixels: 32), .viewer, "not in the feed's memory, where it could push rows out")
        XCTAssertNotNil(CastImages.cached(shown, maxPixels: 32), "it still serves anyone asking for it")

        let row = Self.link()
        let feed = Task { await CastImages.load(row, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(row)
        HeldPicture.answer(row, with: try Self.picture())
        let fed = await feed.value
        XCTAssertNotNil(fed)
        XCTAssertEqual(CastImages.kept(row, maxPixels: 32), .feed)
        XCTAssertEqual(CastImages.viewerMemoryLimit, 40_000_000)
    }

    func testStoryPrewarmWaitsBehindRowsAndTheViewerReusesIt() async throws {
        XCTAssertEqual(CastImages.Use.storyPrewarm.priority, .utility)
        XCTAssertLessThan(CastImages.Use.storyPrewarm.decodePriority.rawValue, CastImages.Use.feed.decodePriority.rawValue)
        let url = Self.link()
        let ahead = Task { await CastImages.load(url, maxPixels: 32, for: .storyPrewarm) }
        try await HeldPicture.waitUntilStarted(url)
        HeldPicture.answer(url, with: try Self.picture())
        let warmed = await ahead.value
        XCTAssertNotNil(warmed)
        XCTAssertEqual(CastImages.kept(url, maxPixels: 32), .viewer)
        let opened = await CastImages.load(url, maxPixels: 32, for: .viewer)
        XCTAssertTrue(warmed === opened)
        XCTAssertEqual(HeldPicture.starts(url), 1)
    }

    func testTappingAStoryPromotesItsQueuedDecodeWithoutDownloadingTwice() async throws {
        let queue = CastImages.decoding
        let url = Self.link()
        queue.isSuspended = true
        defer { queue.isSuspended = false }
        let ahead = Task { await CastImages.load(url, maxPixels: 32, for: .storyPrewarm) }
        try await HeldPicture.waitUntilStarted(url)
        HeldPicture.answer(url, with: try Self.picture())
        try await waitUntil { queue.operations.contains { $0.queuePriority == .low } }
        let pending = try XCTUnwrap(queue.operations.first { $0.queuePriority == .low })
        let viewer = Task { await CastImages.load(url, maxPixels: 32, for: .viewer) }
        try await waitUntil { pending.queuePriority == .veryHigh }
        queue.isSuspended = false
        let image = await viewer.value
        let warmed = await ahead.value
        XCTAssertNotNil(image)
        XCTAssertTrue(image === warmed)
        XCTAssertEqual(HeldPicture.starts(url), 1)
    }

    func testAViewersDecodeGoesAheadOfTheFeedsWaiting() async throws {
        let queue = CastImages.decoding
        let slots = queue.maxConcurrentOperationCount
        // One gate per slot, and one for the operation that takes the slot the viewer's decode leaves.
        let gates = (0...slots).map { _ in DispatchSemaphore(value: 0) }
        defer { gates.forEach { $0.signal() } }
        let busy = OSAllocatedUnfairLock(initialState: 0)
        for gate in gates.prefix(slots) {
            queue.addOperation {
                busy.withLock { $0 += 1 }
                gate.wait()
            }
        }
        try await waitUntil { busy.withLock { $0 } == slots }

        let data = try Self.picture()
        let done = OSAllocatedUnfairLock(initialState: [String]())
        for n in 1...3 {
            Task.detached {
                _ = await CastImages.decodeAside(data, maxPixels: 16)
                done.withLock { $0.append("feed \(n)") }
            }
        }
        try await waitUntil { queue.operationCount == slots + 3 }
        // Queued last, behind the feed's three.
        Task.detached {
            _ = await CastImages.decodeAside(data, maxPixels: 16, for: .viewer)
            done.withLock { $0.append("viewer") }
        }
        try await waitUntil { queue.operationCount == slots + 4 }
        // Below the viewer's decode and above the feed's, so the feed's still wait once the viewer's is done.
        let after = gates[slots]
        let holder = BlockOperation { after.wait() }
        holder.queuePriority = .high
        queue.addOperation(holder)

        gates[0].signal()
        try await waitUntil { !done.withLock { $0 }.isEmpty }
        XCTAssertEqual(done.withLock { $0 }, ["viewer"], "the one slot that came free went to the viewer's decode")

        gates.forEach { $0.signal() }
        try await waitUntil { done.withLock { $0 }.count == 4 }
        XCTAssertEqual(CastImages.Use.viewer.priority, .userInitiated)
        XCTAssertEqual(CastImages.Use.feed.priority, .utility)
    }

    // MARK: Helpers

    /// A picture link no other test asks for, so nothing is cached for it yet.
    private static func link() -> URL {
        URL(string: "https://pictures.example/media/\(UUID().uuidString)/display")!
    }

    func testViewerOnlyReusesRowAsFinalWhenItFitsBelowTheLimit() async throws {
        for width in [640, 768, 1280] {
            let url = Self.link()
            let key = CastImages.identity(url)
            XCTAssertNil(CastImages.viewerCopy(identity: key))
            let task = Task { await CastImages.load(url, maxPixels: 768) }
            try await HeldPicture.waitUntilStarted(url)
            HeldPicture.answer(url, with: try Self.picture(width: width))
            let loaded = await task.value
            let hit = try XCTUnwrap(CastImages.viewerCopy(identity: key))
            XCTAssertTrue(hit.image === loaded)
            XCTAssertEqual(hit.full, width < 768)
        }
    }

    private static func picture(width: Int = 64) throws -> Data {
        let color = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 64))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func waitUntilFinished(_ url: URL) async throws {
        try await waitUntil {
            CastImages.downloadWaiters(url) == 0 && CastImages.callersWaiting(url, maxPixels: 16) == 0
                && CastImages.callersWaiting(url, maxPixels: 32) == 0
        }
    }

    func testADownloadAheadKeepsThePictureOnDiskSoItOpensWithoutTheNetwork() async throws {
        // URLCache owns its SQLite files and can keep them open after the test returns.
        // Clear responses through the cache and reuse one bounded test directory.
        let folder = URL.cachesDirectory.appending(path: "FatlineTests-download-ahead")
        let cache = URLCache(memoryCapacity: 0, diskCapacity: 10_000_000, directory: folder)
        defer { cache.removeAllCachedResponses() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HeldPicture.self]
        configuration.urlCache = cache
        CastImages.session.invalidateAndCancel()
        CastImages.session = URLSession(configuration: configuration, delegate: CastImages.Redirects(), delegateQueue: nil)

        let url = Self.link()
        let ahead = Task { await CastImages.download(url) }
        try await HeldPicture.waitUntilStarted(url)
        HeldPicture.answer(url, with: try Self.picture())
        await ahead.value
        XCTAssertNil(CastImages.cached(url, maxPixels: 32), "not decoded until it's shown")
        let shown = await CastImages.load(url, maxPixels: 32, for: .viewer)
        XCTAssertNotNil(shown)
        XCTAssertEqual(HeldPicture.starts(url), 1, "opened from disk")

        let broken = Self.link()
        let tried = Task { await CastImages.download(broken) }
        try await HeldPicture.waitUntilStarted(broken)
        HeldPicture.answer(broken, with: Data("not a picture".utf8))
        await tried.value
        let retry = Task { await CastImages.load(broken, maxPixels: 32) }
        try await HeldPicture.waitUntilStarted(broken, times: 2)
        HeldPicture.answer(broken, with: try Self.picture())
        let fixed = await retry.value
        XCTAssertNotNil(fixed, "what didn't read as a picture wasn't kept")
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await HeldPicture.waitUntil(condition, file: file, line: line)
    }
}

/// Holds each picture request until a test answers it, and counts the requests the system started and
/// stopped. The system stops one when it finishes and when its task is cancelled.
final class HeldPicture: URLProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var started: [URL: Int] = [:]
        var stopped: [URL: Int] = [:]
        var held: [URL: HeldPicture] = [:]
    }

    private static let state = OSAllocatedUnfairLock(initialState: State())

    /// The thread the system loads on, which answers have to come on.
    private var thread: Thread?
    private var answer: (data: Data, status: Int)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        thread = Thread.current
        Self.state.withLock {
            $0.started[url, default: 0] += 1
            $0.held[url] = self
        }
    }

    override func stopLoading() {
        guard let url = request.url else { return }
        Self.state.withLock {
            $0.stopped[url, default: 0] += 1
            if $0.held[url] === self { $0.held[url] = nil }
        }
    }

    @discardableResult
    static func answer(_ url: URL, with data: Data, status: Int = 200) -> Bool {
        guard let held = state.withLock({ $0.held.removeValue(forKey: url) }), let thread = held.thread else { return false }
        held.answer = (data, status)
        held.perform(#selector(deliver), on: thread, with: nil, waitUntilDone: false, modes: [RunLoop.Mode.common.rawValue])
        return true
    }

    @objc private func deliver() {
        guard let answer, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
                                             headerFields: ["content-type": "image/png", "content-length": "\(answer.data.count)"]) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    static func starts(_ url: URL) -> Int { state.withLock { $0.started[url] ?? 0 } }
    static func stops(_ url: URL) -> Int { state.withLock { $0.stopped[url] ?? 0 } }

    @MainActor static func waitUntilStarted(_ url: URL, times: Int = 1, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil({ starts(url) >= times }, file: file, line: line)
    }

    @MainActor static func waitUntilStopped(_ url: URL, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil({ stops(url) >= 1 }, file: file, line: line)
    }

    private struct TimedOut: Error {}

    /// Checks every 10 ms, for up to 5 seconds.
    @MainActor static func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out", file: file, line: line)
        throw TimedOut()
    }
}
