import Foundation
import Network
import QuartzCore

/// Anonymous client speed telemetry (docs/NETWORK.md, Diagnostics): records user-felt timings, kernel
/// pre-main duration, live 120 Hz scroll hitches / main-thread hangs, and MetricKit summaries with Wi-Fi vs.
/// Cellular link tagging, batched to `POST /perf` on background.
/// Stores zero PII (no FID, username, or post content).
enum PerfMetric: String, Codable, CaseIterable, Sendable {
    case preMainMs = "pre_main_ms"
    case coldLaunchToFeed = "cold_launch_to_feed"
    case warmWakeToFresh = "warm_wake_to_fresh"
    case networkSwitch = "network_switch"
    case threadOpen = "thread_open"
    case storyOpen = "story_open"
    case sendToDismiss = "send_to_dismiss"
    case sendToAck = "send_to_ack"
    case imageFirstPaint = "image_first_paint"
    case scrollHitchLive = "scroll_hitch_live"
    case mainHangMs = "main_hang_ms"
    case mxLaunchP95 = "mx_launch_p95"
    case mxScrollHitch = "mx_scroll_hitch"
    case mxPeakMB = "mx_peak_mb"
    case mxHangP95 = "mx_hang_p95"
    case mxOomExits = "mx_oom_exits"
    case mxDiskWritesMB = "mx_disk_writes_mb"
    // Where a cold launch's time goes. Sent with `cold_launch_to_feed`, once a launch, so each has as many
    // samples as it does.
    /// `FatlineApp.init`, start to end.
    case launchAppInitMs = "launch_app_init_ms"
    /// The memberships' Keychain read in `NetworkModel.init`.
    case launchKeychainMs = "launch_keychain_ms"
    /// The kept feed's read and decode in `NetworkModel.init` (`KeptNetwork.load`).
    case launchKeptMs = "launch_kept_ms"
    /// The first `NetworkModel.init`, start to end.
    case launchModelMs = "launch_model_ms"
    /// How many times `NetworkModel.init` ran before the feed drew. More than 1 is work thrown away.
    case launchModelInits = "launch_model_inits"
    /// Launch to the root view's first task: the scene is up and the first frame built.
    case launchRootMs = "launch_root_ms"
    /// Launch to the kept feed's `onAppear`: its first rows are laid out.
    case launchFeedAppearMs = "launch_feed_appear_ms"
    /// `cold_launch_to_feed` again, by how the feed came: from the kept copy, or waiting on the first read.
    case coldLaunchKept = "cold_launch_kept"
    case coldLaunchRead = "cold_launch_read"
    /// `cold_launch_to_feed` again, when iOS started the app in the background (a quiet push) and someone
    /// opened it later: the time until then isn't a launch (`sceneConnected`).
    case coldLaunchBackground = "cold_launch_bg"
    // A feed read, split: `warm_wake_to_fresh` times only the read coming forward starts, and these the rest,
    // and where a wake's time goes.
    /// A feed read that isn't a wake's (the minute's poll, a pull, after posting): start to the feed shown.
    case feedRead = "feed_read"
    /// A wake's feed read, start to the feed's answer: the phone's part before sending, the trip, the network.
    case feedRequest = "feed_request"
    /// One extra timing per successful wake. A full response can contain the same posts as before.
    case feedRequestFull = "feed_request_full"
    case feedRequest304 = "feed_request_304"
    /// `feed_request` again, split by whether `URLSessionTaskMetrics` reused a connection or opened a new one.
    case feedRequestReused = "feed_request_reused"
    case feedRequestNew = "feed_request_new"
    /// `feed_request` again, split by the HTTP protocol `URLSessionTaskMetrics` negotiated (`h3`, `h2`, or HTTP/1.x).
    case feedRequestH3 = "feed_request_h3"
    case feedRequestH2 = "feed_request_h2"
    case feedRequestH1 = "feed_request_h1"
    /// A wake's feed read, the network's own part, from its `Server-Timing`.
    case feedServer = "feed_server"
    /// `thread_open` again, split by whether frame 0 drew from what the app already had or waited on the network.
    case threadOpenKept = "thread_open_kept"
    case threadOpenRead = "thread_open_read"
    case threadReadHome = "thread_read_home"
    case threadReadActivity = "thread_read_activity"
    case threadReadQuote = "thread_read_quote"
    case threadReadNotification = "thread_read_notification"
    case threadReadOther = "thread_read_other"
    case scrollHome = "scroll_home"
    case scrollActivity = "scroll_activity"
    case scrollThread = "scroll_thread"
    case scrollStories = "scroll_stories"
    case hitchImage = "hitch_image"
    case hitchLayout = "hitch_layout"
    case hitchFeed = "hitch_feed"
    case hitchMixed = "hitch_mixed"
    case hitchOther = "hitch_other"
    case feedDns = "feed_dns"
    case feedConnect = "feed_connect"
    case feedTls = "feed_tls"
    case feedWait = "feed_wait"
    case feedDownload = "feed_download"
    case imageHitPct = "image_hit_pct"
    case tapThread = "tap_thread"
    case hangParsed = "hang_parsed"
    case hangRejected = "hang_rejected"
    case stackSendFailed = "stack_send_failed"
}

/// Only categorical entry points. No route identifiers, post hashes or content.
enum ThreadOpenSource: Hashable, Sendable, CaseIterable {
    case home, activity, quote, notification, other

    var readMetric: PerfMetric {
        switch self {
        case .home: .threadReadHome
        case .activity: .threadReadActivity
        case .quote: .threadReadQuote
        case .notification: .threadReadNotification
        case .other: .threadReadOther
        }
    }
}

enum PerfLink: String, Codable, Sendable {
    case wifi
    case cellular
    case constrained
    case unknown
}

final class PerfMetrics: @unchecked Sendable {
    struct Sample: Codable, Equatable, Sendable {
        let metric: PerfMetric
        let link: PerfLink
        let ms: Int
    }

    static let shared = PerfMetrics()

    /// Maximum samples kept in memory before oldest are dropped. Cleared by `takeBatch` on flush or `reset()`.
    static let maxBuffer = 100
    /// Flush threshold during an active session; backgrounding flushes whatever is buffered.
    static let flushThreshold = 30
    static let maxBatch = 50
    static let maxMs = 600_000
    /// Discard cold launch timings over 30 s (e.g. user paused on sign-in or backgrounded before feed appeared).
    static let maxColdLaunchMs = 30_000

    private let lock = NSLock()
    private var samples: [Sample] = []
    private var currentLink: PerfLink = .unknown
    private var monitor: NWPathMonitor?
    private var started = false
    private var recordedColdLaunch = false
    /// What a launch's phases took, until `recordColdLaunchOnce` sends them. Cleared by it and `reset()`.
    private var launchPhases: [PerfMetric: Int] = [:]
    private var modelInits = 0
    private var launchedInBackground = false
    private var finishedLaunchingAt: ContinuousClock.Instant?
    private var sceneHasConnected = false
    /// Call stacks MetricKit reported (hangs, slow launches, crashes), until `takeStacks`. At most `maxStacks`.
    private var stacks: [PerfStack] = []
    static let maxStacks = 12
    private var imagePaintCounter = 0

    /// Keep 1 in N `image_first_paint` samples so avatars/photos don't crowd rarer metrics out of `app_perf`.
    static let imageFirstPaintSampleRate = 5

    /// Launch timestamp captured at `FatlineApp.init` for `cold_launch_to_feed`.
    let launchAt = ContinuousClock.now
    /// Kernel process start (`kp_proc.p_starttime`) to `PerfMetrics.init` in ms, for pre-main tracking.
    let preMainMs: Int?
    /// iOS started this process ahead of a tap and held it (`ActivePrewarm`, iOS 15 and later). Its kernel
    /// start is then from before anyone opened the app, so `pre_main_ms` isn't sent, and the launch is timed
    /// from `didFinishLaunching`.
    let prewarmed: Bool

    /// Optional hook fired when buffered samples hit `flushThreshold`.
    var onThreshold: (@Sendable () -> Void)?

    let detailsEnabled: Bool
    private var details: [Sample] = []
    // At most ceil(primary / 8) supplemental rows across all flushes, including brief sessions.
    private static let stride = 8
    private var credit = PerfMetrics.stride - 1

    init(prewarmed: Bool = ProcessInfo.processInfo.environment["ActivePrewarm"] == "1",
         detailsEnabled: Bool = HTTP.detailsEnabled) {
        self.detailsEnabled = detailsEnabled
        preMainMs = Self.processPreMainMilliseconds()
        self.prewarmed = prewarmed
    }

    /// Where this launch is timed from: `launchAt`, or for a prewarmed one `didFinishLaunching`, which
    /// comes once someone opens it. `launchAt` until that's known.
    var launchStart: ContinuousClock.Instant {
        guard prewarmed else { return launchAt }
        return lock.withLock { finishedLaunchingAt } ?? launchAt
    }

    /// Reads the kernel's process-creation timestamp (`KERN_PROC_PID`) to measure true icon-tap → `App.init` pre-main ms.
    static func processPreMainMilliseconds(nowEpoch: TimeInterval = Date().timeIntervalSince1970) -> Int? {
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        let result = mib.withUnsafeMutableBufferPointer { buf in
            sysctl(buf.baseAddress, UInt32(buf.count), &kinfo, &size, nil, 0)
        }
        guard result == 0 else { return nil }
        let startTv = kinfo.kp_proc.p_starttime
        let startEpoch = TimeInterval(startTv.tv_sec) + TimeInterval(startTv.tv_usec) / 1_000_000.0
        let deltaMs = Int(((nowEpoch - startEpoch) * 1000.0).rounded())
        // Guard against wall-clock NTP jumps or long-lived test hosts.
        guard (0...10_000).contains(deltaMs) else { return nil }
        return deltaMs
    }

    /// Hardware model identifier (e.g. `iPhone16,1` or `arm64`), sanitized to the server's regex.
    static let deviceModel: String = {
        var sys = utsname()
        uname(&sys)
        let raw = withUnsafePointer(to: &sys.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
        }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789,._-")
        let clean = String(raw.filter(allowed.contains).prefix(24))
        return clean.isEmpty ? "unknown" : clean
    }()

    /// Starts observing the active network path for Wi-Fi vs. Cellular tagging. Safe to call once; skipped under XCTest.
    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let shouldStart = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { [weak self] path in
            let next: PerfLink
            if path.isConstrained {
                next = .constrained
            } else if path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet) {
                next = .wifi
            } else if path.usesInterfaceType(.cellular) {
                next = .cellular
            } else {
                next = .unknown
            }
            self?.lock.withLock { self?.currentLink = next }
        }
        mon.start(queue: DispatchQueue(label: "tech.fatline.perf.path", qos: .utility))
        lock.withLock { monitor = mon }
    }

    /// One phase of this launch, in ms. The first value for a phase is kept; nothing once the launch is recorded.
    func launchPhase(_ metric: PerfMetric, ms: Int) {
        lock.withLock {
            guard !recordedColdLaunch, launchPhases[metric] == nil else { return }
            launchPhases[metric] = ms
        }
    }

    func launchPhase(_ metric: PerfMetric, since start: ContinuousClock.Instant) {
        launchPhase(metric, ms: Self.milliseconds(start.duration(to: .now)))
    }

    /// One phase measured from `launchAt`.
    func launchPhaseSinceLaunch(_ metric: PerfMetric) {
        launchPhase(metric, since: launchStart)
    }

    /// `NetworkModel.init` ran: how long, and that it did. Only the first one's time is a phase.
    func modelInit(since start: ContinuousClock.Instant) {
        let first = lock.withLock { () -> Bool in
            guard !recordedColdLaunch else { return false }
            modelInits += 1
            return modelInits == 1
        }
        if first { launchPhase(.launchModelMs, since: start) }
    }

    /// The app delegate finished launching (`FatlineAppDelegate`).
    func finishedLaunching(now: ContinuousClock.Instant = .now) {
        lock.withLock { if finishedLaunchingAt == nil { finishedLaunchingAt = now } }
    }

    /// The first scene connected. When someone opens the app that's right after it finishes launching; when
    /// iOS starts it in the background, as for a quiet push, no scene connects until someone opens it, and
    /// the time until then isn't a launch. `UIApplication.applicationState` can't tell the two apart: as the
    /// app finishes launching it says background either way.
    func sceneConnected(now: ContinuousClock.Instant = .now) {
        lock.withLock {
            guard !sceneHasConnected else { return }
            sceneHasConnected = true
            if let finishedLaunchingAt, finishedLaunchingAt.duration(to: now) > Self.backgroundStartGap { launchedInBackground = true }
        }
    }

    /// A scene that connects later than this after launching finished wasn't part of the launch.
    static let backgroundStartGap: Duration = .seconds(2)

    /// Records `pre_main_ms`, the launch's phases, and `cold_launch_to_feed` once per app launch, waiting for
    /// Core Animation's transaction commit on iOS so the timestamp reflects the first actually rendered feed
    /// frame. `fromKept` says the feed drew from the kept copy, not this launch's first read.
    func recordColdLaunchOnce(fromKept: Bool = false) {
        let first = lock.withLock { () -> (phases: [PerfMetric: Int], inits: Int, background: Bool)? in
            guard !recordedColdLaunch else { return nil }
            recordedColdLaunch = true
            defer { launchPhases = [:] }
            return (launchPhases, modelInits, launchedInBackground)
        }
        guard let first else { return }
        if let preMainMs, !prewarmed {
            record(.preMainMs, ms: preMainMs)
        }
        let start = launchStart
        for (metric, ms) in first.phases.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            // Waiting for a scene after a quiet push can take minutes. Apply the
            // same bound as the total launch to phases measured from process startup.
            if metric == .launchRootMs || metric == .launchFeedAppearMs {
                guard !first.background, (0...Self.maxColdLaunchMs).contains(ms) else { continue }
            }
            record(metric, ms: ms)
        }
        if first.inits > 0 { record(.launchModelInits, ms: first.inits) }
        let split: PerfMetric = first.background ? .coldLaunchBackground : (fromKept ? .coldLaunchKept : .coldLaunchRead)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                self?.recordColdLaunchElapsed(since: start, split: split)
            }
            CATransaction.commit()
        }
    }

    func recordColdLaunchElapsed(since start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now, split: PerfMetric? = nil) {
        let ms = Self.milliseconds(start.duration(to: now))
        guard (0...Self.maxColdLaunchMs).contains(ms) else { return }
        record(.coldLaunchToFeed, ms: ms)
        if let split { record(split, ms: ms) }
    }

    static func milliseconds(_ elapsed: Duration) -> Int {
        Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
    }

    /// Which connection-reuse and protocol splits apply to a wake's feed request.
    static func wakeRequestSplits(for metrics: HTTP.RequestMetrics) -> [PerfMetric] {
        var result: [PerfMetric] = [metrics.reusedConnection ? .feedRequestReused : .feedRequestNew]
        if let proto = metrics.networkProtocol?.lowercased(), !proto.isEmpty {
            if proto == "h3" || proto.hasPrefix("h3-") {
                result.append(.feedRequestH3)
            } else if proto == "h2" {
                result.append(.feedRequestH2)
            } else {
                result.append(.feedRequestH1)
            }
        }
        return result
    }

    /// Records a wake's feed request duration, its connection-reuse and protocol splits, and the network's `Server-Timing`.
    func recordWakeFeedRequest(since start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now,
                               metrics: HTTP.RequestMetrics?, serverMs: Int?, unchanged: Bool, link: PerfLink? = nil) {
        let ms = Self.milliseconds(start.duration(to: now))
        record(.feedRequest, ms: ms, link: link)
        record(unchanged ? .feedRequest304 : .feedRequestFull, ms: ms, link: link)
        if let metrics {
            for split in Self.wakeRequestSplits(for: metrics) {
                record(split, ms: ms, link: link)
            }
        }
        if let serverMs { record(.feedServer, ms: serverMs, link: link) }
        if detailsEnabled, let phases = metrics?.phases {
            detail(.feedDns, phases.dns, link: link)
            detail(.feedConnect, phases.connect, link: link)
            detail(.feedTls, phases.tls, link: link)
            detail(.feedWait, phases.wait, link: link)
            detail(.feedDownload, phases.download, link: link)
        }
    }

    /// Records `thread_open` alongside whether the screen drew immediately from a kept copy or waited on a read.
    func recordThreadOpen(since start: ContinuousClock.Instant, now: ContinuousClock.Instant = .now,
                          fromKept: Bool, source: ThreadOpenSource, link: PerfLink? = nil) {
        let ms = Self.milliseconds(start.duration(to: now))
        record(.threadOpen, ms: ms, link: link)
        record(fromKept ? .threadOpenKept : .threadOpenRead, ms: ms, link: link)
        if !fromKept { record(source.readMetric, ms: ms, link: link) }
    }

    /// Keeps a call stack for the next `takeStacks`. Past `maxStacks`, the oldest goes.
    func add(_ stack: PerfStack) {
        lock.withLock {
            stacks.append(stack)
            if stacks.count > Self.maxStacks { stacks.removeFirst(stacks.count - Self.maxStacks) }
        }
    }

    /// Drains up to `limit` call stacks for a `POST /perf/stacks`.
    func takeStacks(max limit: Int = 4) -> [PerfStack] {
        lock.withLock {
            let n = min(limit, stacks.count)
            let batch = Array(stacks.prefix(n))
            stacks.removeFirst(n)
            return batch
        }
    }

    func recordImageFirstPaint(since start: ContinuousClock.Instant, link: PerfLink? = nil) {
        let keep = lock.withLock { () -> Bool in
            imagePaintCounter += 1
            return imagePaintCounter % Self.imageFirstPaintSampleRate == 0
        }
        guard keep else { return }
        record(.imageFirstPaint, since: start, link: link)
    }

    func record(_ metric: PerfMetric, since start: ContinuousClock.Instant, link: PerfLink? = nil) {
        let elapsed = start.duration(to: .now)
        let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
        record(metric, ms: ms, link: link)
    }

    func record(_ metric: PerfMetric, ms: Int, link: PerfLink? = nil) {
        let clamped = min(Self.maxMs, max(0, ms))
        let (shouldFlush, hook) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?) in
            let sample = Sample(metric: metric, link: link ?? currentLink, ms: clamped)
            samples.append(sample)
            if samples.count > Self.maxBuffer {
                samples.removeFirst(samples.count - Self.maxBuffer)
            }
            return (samples.count >= Self.flushThreshold, onThreshold)
        }
        if shouldFlush { hook?() }
    }

    /// One pending observation per detail. Repeated cache probes cannot crowd out a rare diagnostic.
    /// Only primary observations trigger a flush, and they always get first claim on a batch.
    func detail(_ metric: PerfMetric, _ value: Int?, link: PerfLink? = nil) {
        guard detailsEnabled, let value else { return }
        lock.withLock {
            let sample = Sample(metric: metric, link: link ?? currentLink, ms: min(Self.maxMs, max(0, value)))
            if let i = details.firstIndex(where: { $0.metric == metric }) {
                details[i] = sample
            } else if metric == .hangParsed || metric == .hangRejected || metric == .stackSendFailed {
                details.insert(sample, at: 0)
            } else {
                details.append(sample)
            }
        }
    }

    /// Drains up to `max` buffered samples for a `POST /perf` flush.
    func takeBatch(max limit: Int = maxBatch) -> [Sample] {
        lock.withLock {
            guard !samples.isEmpty else { return [] }
            let capacity = min(Self.maxBatch, max(0, limit))
            let n = min(capacity, samples.count)
            var batch = Array(samples.prefix(n))
            samples.removeFirst(n)
            credit += n
            let extra = min(credit / Self.stride, capacity - n, details.count)
            credit = min(Self.stride - 1, credit - extra * Self.stride)
            if extra > 0 {
                batch.append(contentsOf: details.prefix(extra))
                details.removeFirst(extra)
            }
            return batch
        }
    }

    /// Throws away what's buffered. `keepingStacks` leaves the call stacks, which are the app's and not one network's.
    func reset(keepingStacks: Bool = false) {
        lock.withLock {
            samples.removeAll()
            details.removeAll()
            credit = Self.stride - 1
            imagePaintCounter = 0
            if !keepingStacks { stacks.removeAll() }
        }
    }

    static func jsonBody(device: String = deviceModel, samples: [Sample]) -> [String: Any] {
        [
            "device": device,
            "samples": samples.map { ["metric": $0.metric.rawValue, "link": $0.link.rawValue, "ms": $0.ms] },
        ]
    }
}
