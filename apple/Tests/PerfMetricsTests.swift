import CryptoKit
import XCTest
@testable import Fatline

/// Anonymous client speed telemetry (`PerfMetrics.swift` + `POST /perf`).
final class PerfMetricsTests: XCTestCase {
    func testBuffersClampsAndDrainsBatches() {
        let metrics = PerfMetrics()
        metrics.record(.threadOpen, ms: -50, link: .wifi)
        metrics.record(.coldLaunchToFeed, ms: 900_000, link: .cellular)
        for i in 0..<120 {
            metrics.record(.imageFirstPaint, ms: i, link: .constrained)
        }
        let first = metrics.takeBatch(max: 50)
        let second = metrics.takeBatch(max: 50)
        let third = metrics.takeBatch(max: 50)
        XCTAssertEqual(first.count, 50)
        XCTAssertEqual(second.count, 50)
        XCTAssertEqual(third.count, 0, "Buffer caps at 100 newest samples")
        XCTAssertEqual(first.first?.ms, 20, "Oldest 22 samples dropped when exceeding maxBuffer")
        XCTAssertEqual(second.last?.ms, 119)
    }

    func testDeviceModelMatchesServerRegex() {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789,._-")
        XCTAssertTrue((1...24).contains(PerfMetrics.deviceModel.count))
        XCTAssertTrue(PerfMetrics.deviceModel.allSatisfy(allowed.contains))
    }

    func testReportPerfPostsExpectedJSONToPostPerf() async throws {
        let captured = PerfRequestCapture()
        let membership = NetworkMembership.testMember("perf.example")
        let client = NetworkClient(membership: membership, transport: { request in
            captured.set(path: request.url?.path, body: request.httpBody)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        })
        try await client.reportPerf(device: "iPhone16,1", samples: [
            PerfMetrics.Sample(metric: .coldLaunchToFeed, link: .cellular, ms: 280),
            PerfMetrics.Sample(metric: .sendToDismiss, link: .wifi, ms: 8),
        ])
        XCTAssertEqual(captured.path, "/api/v1/perf")
        let data = try XCTUnwrap(captured.body)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["device"] as? String, "iPhone16,1")
        let samples = try XCTUnwrap(json["samples"] as? [[String: Any]])
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[0]["metric"] as? String, "cold_launch_to_feed")
        XCTAssertEqual(samples[0]["link"] as? String, "cellular")
        XCTAssertEqual(samples[0]["ms"] as? Int, 280)
    }

    func testScrollHitchAccumulatorComputesMsPerSec() {
        var acc = ScrollHitchAccumulator()
        // 120 Hz frames (8.33 ms expected) over 2+ seconds with two 50 ms hitches (~83 ms excess / 2.08 s ≈ 40 ms/s)
        var t = 100.0
        var emitted: Int?
        for i in 0..<260 {
            let dt = (i == 50 || i == 150) ? 0.050 : (1.0 / 120.0)
            t += dt
            if let val = acc.step(timestamp: t, targetTimestamp: t + (1.0 / 120.0)) {
                emitted = val
                break
            }
        }
        XCTAssertNotNil(emitted)
        XCTAssertTrue((30...55).contains(emitted ?? -1), "Expected ~40 ms/s hitch rate, got \(String(describing: emitted))")
    }

    func testScrollHitchAccumulatorIgnoresProMotionDecelerationStepDowns() {
        var acc = ScrollHitchAccumulator()
        // Smooth ProMotion deceleration stepping 120 Hz -> 80 Hz -> 60 Hz -> 40 Hz -> 30 Hz
        let intervals = [1.0 / 120.0, 1.0 / 80.0, 1.0 / 60.0, 1.0 / 40.0, 1.0 / 30.0]
        var t = 200.0
        var emitted: Int?
        for i in 0..<200 {
            let interval = intervals[min(i / 25, intervals.count - 1)]
            t += interval
            if let val = acc.step(timestamp: t, targetTimestamp: t + interval) {
                emitted = val
                break
            }
        }
        XCTAssertEqual(emitted, 0, "Intentional ProMotion VRR step-downs must not count as scroll hitches")
    }

    func testScrollHitchAccumulatorDoesNotTimeThePauseBetweenScrolls() {
        // Two smooth 1.2 s scrolls at 120 Hz, 200 ms apart: under `gestureGapSeconds`, so without the run
        // loop saying `.tracking` ended, the pause counted as a ~190 ms hitch.
        func scroll(_ acc: inout ScrollHitchAccumulator, from start: Double) -> (end: Double, emitted: Int?) {
            var t = start
            var emitted: Int?
            for _ in 0..<144 {
                t += 1.0 / 120.0
                if let val = acc.step(timestamp: t, targetTimestamp: t + (1.0 / 120.0)) { emitted = val }
            }
            return (t, emitted)
        }
        var timed = ScrollHitchAccumulator()
        let first = scroll(&timed, from: 300)
        XCTAssertNil(first.emitted)
        XCTAssertEqual(timed.endGesture(), 0, "A scroll over half a second is a window of its own when it ends")
        XCTAssertNil(scroll(&timed, from: first.end + 0.2).emitted)
        XCTAssertEqual(timed.endGesture(), 0, "The pause before the second scroll isn't a hitch")

        var untold = ScrollHitchAccumulator()
        let alone = scroll(&untold, from: 300)
        let after = scroll(&untold, from: alone.end + 0.2)
        XCTAssertGreaterThan(after.emitted ?? 0, 50, "Without endGesture the pause still reads as a hitch, which is why the monitor watches `.tracking` end")
    }

    func testColdLaunchElapsedDropsOutliersAboveMaxColdLaunchMs() {
        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        metrics.recordColdLaunchElapsed(since: start, now: start.advanced(by: .milliseconds(250)))
        metrics.recordColdLaunchElapsed(since: start, now: start.advanced(by: .seconds(60)))
        let batch = metrics.takeBatch()
        XCTAssertEqual(batch.count, 1)
        XCTAssertEqual(batch[0].metric, .coldLaunchToFeed)
        XCTAssertEqual(batch[0].ms, 250)
    }

    func testImageFirstPaintSamplesOneInFive() {
        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        for _ in 0..<12 {
            metrics.recordImageFirstPaint(since: start, link: .wifi)
        }
        let batch = metrics.takeBatch()
        XCTAssertEqual(batch.count, 2)
        XCTAssertTrue(batch.allSatisfy { $0.metric == .imageFirstPaint })
    }

    func testNewMetricsRawValuesMatchServerAllowlist() {
        let expected: Set<String> = [
            "pre_main_ms", "scroll_hitch_live", "main_hang_ms",
            "mx_hang_p95", "mx_oom_exits", "mx_disk_writes_mb",
        ]
        let actual = Set(PerfMetric.allCases.map(\.rawValue))
        XCTAssertTrue(expected.isSubset(of: actual))
    }
}

private final class PerfRequestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var storedPath: String?
    private var storedBody: Data?
    var path: String? { lock.withLock { storedPath } }
    var body: Data? { lock.withLock { storedBody } }
    func set(path: String?, body: Data?) {
        lock.withLock { storedPath = path; storedBody = body }
    }
}

/// Launch phases and MetricKit call stacks (`PerfMetrics.launchPhase`, `PerfStack`).
final class PerfWhyTests: XCTestCase {
    func testLaunchPhasesGoOutOnceWithTheColdLaunch() {
        let metrics = PerfMetrics()
        metrics.launchPhase(.launchKeychainMs, ms: 12)
        metrics.launchPhase(.launchKeychainMs, ms: 99) // A second model's init: the first one's time stays.
        metrics.launchPhase(.launchKeptMs, ms: 30)
        let started = ContinuousClock.now
        metrics.modelInit(since: started)
        metrics.modelInit(since: started)
        metrics.modelInit(since: started)
        XCTAssertTrue(metrics.takeBatch().isEmpty, "Nothing goes until the feed draws")

        metrics.recordColdLaunchOnce(fromKept: true)
        metrics.launchPhase(.launchRootMs, ms: 500) // After the launch is recorded: dropped.
        metrics.recordColdLaunchOnce(fromKept: false)
        let sent = Dictionary(metrics.takeBatch().map { ($0.metric, $0.ms) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(sent[.launchKeychainMs], 12)
        XCTAssertEqual(sent[.launchKeptMs], 30)
        XCTAssertEqual(sent[.launchModelInits], 3)
        XCTAssertNotNil(sent[.launchModelMs])
        XCTAssertNil(sent[.launchRootMs])
    }

    func testDelayedSceneDoesNotInflateForegroundLaunchPhases() {
        let metrics = PerfMetrics()
        metrics.launchPhase(.launchRootMs, ms: PerfMetrics.maxColdLaunchMs)
        metrics.launchPhase(.launchFeedAppearMs, ms: 600_000)
        metrics.recordColdLaunchOnce()
        let sent = metrics.takeBatch().map(\.metric)
        XCTAssertTrue(sent.contains(.launchRootMs))
        XCTAssertFalse(sent.contains(.launchFeedAppearMs))
    }

    func testColdLaunchIsSplitByHowTheFeedCame() {
        let kept = PerfMetrics()
        kept.recordColdLaunchElapsed(since: .now - .milliseconds(400), split: .coldLaunchKept)
        XCTAssertEqual(kept.takeBatch().map(\.metric), [.coldLaunchToFeed, .coldLaunchKept])

        let late = PerfMetrics()
        late.recordColdLaunchElapsed(since: .now - .seconds(45), split: .coldLaunchBackground)
        XCTAssertTrue(late.takeBatch().isEmpty, "Past 30 s isn't a launch, split or not")
    }

    func testALaunchNobodyOpenedIsToldApartByWhenItsSceneConnects() {
        let opened = PerfMetrics()
        let start = ContinuousClock.now
        opened.finishedLaunching(now: start)
        opened.sceneConnected(now: start + .milliseconds(40))
        opened.recordColdLaunchOnce(fromKept: true)

        let quiet = PerfMetrics()
        quiet.finishedLaunching(now: start)
        quiet.sceneConnected(now: start + .seconds(9))
        quiet.sceneConnected(now: start + .seconds(10))
        quiet.launchPhase(.launchRootMs, ms: 9_000)
        quiet.launchPhase(.launchFeedAppearMs, ms: 9_100)
        quiet.recordColdLaunchOnce(fromKept: true)

        let done = expectation(description: "the frame after")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(opened.takeBatch().map(\.metric).contains(.coldLaunchKept))
        let late = quiet.takeBatch().map(\.metric)
        XCTAssertTrue(late.contains(.coldLaunchBackground))
        XCTAssertFalse(late.contains(.launchRootMs))
        XCTAssertFalse(late.contains(.launchFeedAppearMs))
        XCTAssertFalse(late.contains(.coldLaunchKept))
    }

    func testAPrewarmedLaunchSendsNoPreMainAndIsTimedFromFinishingLaunching() {
        let held = PerfMetrics(prewarmed: true)
        XCTAssertEqual(held.launchStart, held.launchAt, "Before didFinishLaunching, launchAt is all there is")
        let opened = held.launchAt + .seconds(20)
        held.finishedLaunching(now: opened)
        XCTAssertEqual(held.launchStart, opened, "Timed from when someone opened it, not from when iOS started it")
        held.recordColdLaunchOnce(fromKept: true)
        XCTAssertFalse(held.takeBatch().map(\.metric).contains(.preMainMs), "Its kernel start was before the tap")

        let tapped = PerfMetrics(prewarmed: false)
        tapped.finishedLaunching(now: tapped.launchAt + .seconds(20))
        XCTAssertEqual(tapped.launchStart, tapped.launchAt)
        tapped.recordColdLaunchOnce(fromKept: true)
        XCTAssertEqual(tapped.takeBatch().contains { $0.metric == .preMainMs }, tapped.preMainMs != nil)
    }

    func testCallStackKeepsTheBusiestPathOfTheBlamedThread() throws {
        let tree = """
        {"callStackPerThread": true, "callStacks": [
          {"threadAttributed": false, "callStackRootFrames": [
            {"binaryName": "libsystem_kernel.dylib", "binaryUUID": "11111111-2222-4333-8444-555555555555", "offsetIntoBinaryTextSegment": 16, "sampleCount": 9}]},
          {"threadAttributed": true, "callStackRootFrames": [
            {"binaryName": "Fatline", "binaryUUID": "0f8e9a6c-1b2d-4e3f-8a7b-6c5d4e3f2a1b", "offsetIntoBinaryTextSegment": 1715004, "sampleCount": 20, "subFrames": [
              {"binaryName": "Swift UI <Core>", "binaryUUID": "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE", "offsetIntoBinaryTextSegment": 20224, "sampleCount": 3},
              {"binaryName": "Security", "binaryUUID": "not a uuid", "offsetIntoBinaryTextSegment": 255, "sampleCount": 17, "subFrames": [
                {"offsetIntoBinaryTextSegment": 1, "sampleCount": 17}]}]}]}
        ]}
        """
        let stack = try XCTUnwrap(PerfStack(kind: .hang, ms: 812, tree: Data(tree.utf8)))
        XCTAssertEqual(stack.frames, "Fatline+1a2b3c\nSecurity+ff\n?+1")
        XCTAssertEqual(stack.images, "Fatline=0F8E9A6C-1B2D-4E3F-8A7B-6C5D4E3F2A1B")
        XCTAssertEqual(stack.ms, 812)
        XCTAssertNil(PerfStack(kind: .hang, ms: 1, tree: Data("{\"callStacks\": []}".utf8)))
        XCTAssertNil(PerfStack(kind: .hang, ms: 1, tree: Data("not json".utf8)))

        // What the network takes (network/src/server/perf.ts): every line one of its two shapes.
        let frame = try NSRegularExpression(pattern: #"^(?:\.\.\.|[A-Za-z0-9._?-]{1,48}\+[0-9a-f]{1,16})$"#)
        for line in stack.frames.split(separator: "\n").map(String.init) {
            XCTAssertNotNil(frame.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), line)
        }
    }

    func testALongCallStackKeepsItsTwoEnds() throws {
        var frame = #"{"binaryName": "Fatline", "offsetIntoBinaryTextSegment": 199}"#
        for depth in (0..<199).reversed() {
            frame = #"{"binaryName": "Fatline", "offsetIntoBinaryTextSegment": \#(depth), "subFrames": [\#(frame)]}"#
        }
        let tree = #"{"callStacks": [{"threadAttributed": true, "callStackRootFrames": [\#(frame)]}]}"#
        let lines = try XCTUnwrap(PerfStack(kind: .launch, ms: 2400, tree: Data(tree.utf8))).frames.split(separator: "\n")
        XCTAssertEqual(lines.count, PerfStack.headFrames + PerfStack.tailFrames + 1)
        XCTAssertEqual(lines.first, "Fatline+0")
        XCTAssertEqual(lines[PerfStack.headFrames], "...")
        XCTAssertEqual(lines.last, "Fatline+c7")
    }

    func testCallStacksWaitForTheNextFlushAndPostToPerfStacks() async throws {
        let metrics = PerfMetrics()
        let tree = Data(#"{"callStacks": [{"callStackRootFrames": [{"binaryName": "Fatline", "offsetIntoBinaryTextSegment": 10}]}]}"#.utf8)
        for ms in 0..<20 { metrics.add(try XCTUnwrap(PerfStack(kind: .hang, ms: ms, tree: tree))) }
        let batch = metrics.takeStacks()
        XCTAssertEqual(batch.map(\.ms), [8, 9, 10, 11], "The newest 12 are kept, and 4 go at a time")

        let captured = PerfRequestCapture()
        let membership = NetworkMembership.testMember("perf.example")
        let client = NetworkClient(membership: membership, transport: { request in
            captured.set(path: request.url?.path, body: request.httpBody)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
        })
        try await client.reportPerfStacks(device: "iPhone17,1", stacks: batch)
        XCTAssertEqual(captured.path, "/api/v1/perf/stacks")
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(captured.body)) as? [String: Any])
        let stacks = try XCTUnwrap(json["stacks"] as? [[String: Any]])
        XCTAssertEqual(stacks.count, 4)
        XCTAssertEqual(stacks[0]["kind"] as? String, "hang")
        XCTAssertEqual(stacks[0]["frames"] as? String, "Fatline+a")
        XCTAssertEqual(stacks[0]["images"] as? String, "")
    }

    func testWakeRequestSplitsRecordConnectionReuseAndProtocol() {
        XCTAssertEqual(
            PerfMetrics.wakeRequestSplits(for: HTTP.RequestMetrics(networkProtocol: "h3", reusedConnection: true)),
            [.feedRequestReused, .feedRequestH3]
        )
        XCTAssertEqual(
            PerfMetrics.wakeRequestSplits(for: HTTP.RequestMetrics(networkProtocol: "h3-29", reusedConnection: false)),
            [.feedRequestNew, .feedRequestH3]
        )
        XCTAssertEqual(
            PerfMetrics.wakeRequestSplits(for: HTTP.RequestMetrics(networkProtocol: "h2", reusedConnection: false)),
            [.feedRequestNew, .feedRequestH2]
        )
        XCTAssertEqual(
            PerfMetrics.wakeRequestSplits(for: HTTP.RequestMetrics(networkProtocol: "http/1.1", reusedConnection: true)),
            [.feedRequestReused, .feedRequestH1]
        )
        XCTAssertEqual(
            PerfMetrics.wakeRequestSplits(for: HTTP.RequestMetrics(networkProtocol: nil, reusedConnection: false)),
            [.feedRequestNew]
        )

        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        metrics.recordWakeFeedRequest(
            since: start,
            now: start.advanced(by: .milliseconds(310)),
            metrics: HTTP.RequestMetrics(networkProtocol: "h2", reusedConnection: false),
            serverMs: 92, unchanged: false,
            link: .wifi
        )
        let batch = metrics.takeBatch()
        XCTAssertEqual(batch, [
            PerfMetrics.Sample(metric: .feedRequest, link: .wifi, ms: 310),
            PerfMetrics.Sample(metric: .feedRequestFull, link: .wifi, ms: 310),
            PerfMetrics.Sample(metric: .feedRequestNew, link: .wifi, ms: 310),
            PerfMetrics.Sample(metric: .feedRequestH2, link: .wifi, ms: 310),
            PerfMetrics.Sample(metric: .feedServer, link: .wifi, ms: 92),
        ])
    }

    func testWakeWithUnchangedResponseNeedsNoTransportMetrics() {
        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        metrics.recordWakeFeedRequest(since: start, now: start.advanced(by: .milliseconds(133)),
                                      metrics: nil, serverMs: nil, unchanged: true, link: .cellular)
        XCTAssertEqual(metrics.takeBatch(), [
            PerfMetrics.Sample(metric: .feedRequest, link: .cellular, ms: 133),
            PerfMetrics.Sample(metric: .feedRequest304, link: .cellular, ms: 133),
        ])
    }

    func testEveryThreadMissHasOneDistinctSource() {
        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        for source in ThreadOpenSource.allCases {
            metrics.recordThreadOpen(since: start, now: start.advanced(by: .milliseconds(51)),
                                     fromKept: false, source: source, link: .wifi)
        }
        let sources = metrics.takeBatch().filter { $0.metric.rawValue.hasPrefix("thread_read_") }
        XCTAssertEqual(sources.count, ThreadOpenSource.allCases.count)
        XCTAssertEqual(Set(sources.map(\.metric)).count, sources.count)
    }

    func testThreadOpenSplitsKeptAndRead() {
        let metrics = PerfMetrics()
        let start = ContinuousClock.now
        metrics.recordThreadOpen(since: start, now: start.advanced(by: .milliseconds(18)), fromKept: true, source: .home, link: .wifi)
        metrics.recordThreadOpen(since: start, now: start.advanced(by: .milliseconds(260)), fromKept: false, source: .activity, link: .cellular)
        let batch = metrics.takeBatch()
        XCTAssertEqual(batch, [
            PerfMetrics.Sample(metric: .threadOpen, link: .wifi, ms: 18),
            PerfMetrics.Sample(metric: .threadOpenKept, link: .wifi, ms: 18),
            PerfMetrics.Sample(metric: .threadOpen, link: .cellular, ms: 260),
            PerfMetrics.Sample(metric: .threadOpenRead, link: .cellular, ms: 260),
            PerfMetrics.Sample(metric: .threadReadActivity, link: .cellular, ms: 260),
        ])
    }
}

extension PerfMetricsTests {
    func testDetailBudget() throws {
        let m = PerfMetrics(detailsEnabled: true)
        m.onThreshold = { XCTFail("Details should never request a flush") }
        for i in 0..<300 { m.detail(.feedWait, i) }
        XCTAssertTrue(m.takeBatch().isEmpty)
        m.onThreshold = nil
        for _ in 0..<50 { m.record(.threadReadNotification, ms: 600_000, link: .constrained) }
        let full = m.takeBatch()
        XCTAssertEqual(full.count, 50)
        XCTAssertTrue(full.allSatisfy { $0.metric == .threadReadNotification })
        XCTAssertLessThan(try JSONSerialization.data(withJSONObject: PerfMetrics.jsonBody(samples: full)).count, 8192)
        m.record(.feedRequest, ms: 12)
        XCTAssertEqual(m.takeBatch().map(\.ms), [12, 299])
        m.detail(.feedWait, 30)
        m.reset()
        m.record(.feedRequest, ms: 22)
        XCTAssertEqual(m.takeBatch().map(\.ms), [22])
        let off = PerfMetrics(detailsEnabled: false)
        off.detail(.feedWait, 30)
        off.record(.feedRequest, ms: 1)
        XCTAssertEqual(off.takeBatch().map(\.ms), [1])
    }

    func testShortFlushesShareOneBudget() {
        let m = PerfMetrics(detailsEnabled: true)
        var extras = 0
        for i in 1...100 {
            m.record(.feedRequest, ms: i)
            m.detail(.feedWait, i)
            extras += m.takeBatch().count - 1
            XCTAssertEqual(extras, (i + 7) / 8)
        }
    }

    func testNetworkPhaseGaps() {
        let t = Date.now
        XCTAssertNil(HTTP.Phases.interval(nil, t))
        XCTAssertNil(HTTP.Phases.interval(t, t.addingTimeInterval(-1)))
        XCTAssertEqual(HTTP.Phases.interval(t, t.addingTimeInterval(0.031)), 31)
    }

    func testWideStackFitsBothServerFields() throws {
        var children: [[String: Any]] = []
        for i in 0..<110 {
            children = [["binaryName": String(i) + String(repeating: "x", count: 48),
                         "binaryUUID": UUID().uuidString, "offsetIntoBinaryTextSegment": UInt64.max, "subFrames": children]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["callStacks": [["callStackRootFrames": children]]])
        let stack = try XCTUnwrap(PerfStack(kind: .hang, ms: 500, tree: data))
        XCTAssertLessThanOrEqual(stack.frames.utf8.count, 6000)
        XCTAssertLessThanOrEqual(stack.images.utf8.count, 3000)
        XCTAssertTrue(stack.frames.hasPrefix("109"))
        XCTAssertTrue(stack.frames.split(separator: "\n").last!.hasPrefix("0x"))
    }

    @MainActor
    func testScrollDetailAndCacheWindows() {
        let m = PerfMetrics(detailsEnabled: true)
        let d = ScrollDetails(m)
        d.screen = .scrollHome
        d.frame(0, 0.01)
        d.note(.image)
        d.note(.feed)
        for i in 3...65 { d.frame(Double(i)/100, Double(i+1)/100) }
        d.end()
        for i in 0..<32 { d.cacheLookup(hit: i < 24) }
        d.tapped(.home)
        d.appeared(.activity)
        for _ in 0..<16 { m.record(.feedRead, ms: 1) }
        let batch = m.takeBatch().filter { $0.metric != .feedRead }
        XCTAssertEqual(batch.map(\.metric), [.scrollHitchLive, .scrollHome, .hitchMixed, .imageHitPct])
        XCTAssertEqual(batch.map(\.ms), [31, 31, 20, 75])
        d.tapped(.home)
        d.appeared(.home)
        d.frame(1, 1.01)
        d.screen = .scrollThread
        for i in 101...165 { d.frame(Double(i)/100, Double(i+1)/100) }
        d.end()
        for _ in 0..<8 { m.record(.feedRead, ms: 1) }
        XCTAssertEqual(m.takeBatch().filter { $0.metric != .feedRead }.map(\.metric), [.scrollHitchLive, .tapThread])
    }
}
