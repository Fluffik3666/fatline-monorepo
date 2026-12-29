import Foundation
import QuartzCore
import UIKit

/// Pure accumulator for live scroll hitch measurement (`ms/s`), unit-tested without UIKit.
struct ScrollHitchAccumulator: Sendable {
    /// Frames exceeding their expected display interval by more than 2 ms count as hitches.
    static let toleranceSeconds: Double = 0.002
    /// Minimum active scroll window before emitting one `scroll_hitch_live` sample.
    static let flushWindowSeconds: Double = 2.0
    /// Gaps larger than 300 ms between `.tracking` ticks mean a new scroll gesture began.
    static let gestureGapSeconds: Double = 0.300

    private var lastTimestamp: Double?
    private var lastExpectedDuration: Double = 1.0 / 60.0
    private var scrollSeconds: Double = 0
    private var hitchSeconds: Double = 0
    private var worst: Double = 0
    private var context: PerfMetric = .hitchOther
    private(set) var completed: (metric: PerfMetric, ms: Int)?

    /// Feeds one `CADisplayLink` tick from `.tracking` mode; returns a `ms/s` sample when a scroll window completes.
    mutating func step(timestamp: Double, targetTimestamp: Double, work: ScrollWork = []) -> Int? {
        let currentExpected = targetTimestamp - timestamp
        let validCurrentExpected = (currentExpected > 0.004 && currentExpected < 0.05) ? currentExpected : nil
        defer {
            lastTimestamp = timestamp
            if let validCurrentExpected {
                lastExpectedDuration = validCurrentExpected
            }
        }
        guard let prev = lastTimestamp else { return nil }
        let actual = timestamp - prev
        if actual <= 0 || actual > Self.gestureGapSeconds {
            // New scroll gesture: flush any prior meaningful window (> 0.5 s) and reset.
            return flushIfReady(minSeconds: 0.5)
        }
        scrollSeconds += actual
        // On ProMotion (120 Hz) deceleration, iOS intentionally steps down refresh rate
        // (8.33 ms -> 12.5 ms -> 16.67 ms -> 25 ms -> 33.3 ms). Using max(last, current)
        // avoids counting intentional VRR step-downs as hitches while still catching real drops.
        let expected = max(lastExpectedDuration, validCurrentExpected ?? lastExpectedDuration)
        let excess = actual - expected
        if excess > Self.toleranceSeconds {
            hitchSeconds += excess
            if excess > worst {
                worst = excess
                context = work.metric
            }
        }
        if scrollSeconds >= Self.flushWindowSeconds {
            return flushIfReady(minSeconds: Self.flushWindowSeconds)
        }
        return nil
    }

    /// The run loop left `.tracking`: the scroll is over. The next one's first frame comes after however long
    /// you paused, up to `gestureGapSeconds` of which would count as one long hitch, so a window ends here,
    /// as it does at a gap.
    mutating func endGesture() -> Int? {
        lastTimestamp = nil
        return flushIfReady(minSeconds: 0.5)
    }

    private mutating func flushIfReady(minSeconds: Double) -> Int? {
        completed = worst > 0 ? (context, Int((worst * 1000).rounded())) : nil
        worst = 0
        guard scrollSeconds >= minSeconds else {
            scrollSeconds = 0
            hitchSeconds = 0
            return nil
        }
        let msPerSec = Int(((hitchSeconds / scrollSeconds) * 1000.0).rounded())
        scrollSeconds = 0
        hitchSeconds = 0
        return msPerSec
    }
}

struct ScrollWork: OptionSet, Sendable {
    let rawValue: UInt8
    static let image = Self(rawValue: 1)
    static let layout = Self(rawValue: 2)
    static let feed = Self(rawValue: 4)

    var metric: PerfMetric {
        switch self {
        case .image: .hitchImage
        case .layout: .hitchLayout
        case .feed: .hitchFeed
        case []: .hitchOther
        default: .hitchMixed
        }
    }
}

/// Owned by the main-thread monitor. No timers or per-frame locks.
@MainActor
final class ScrollDetails {
    private let metrics: PerfMetrics
    private var accumulator = ScrollHitchAccumulator()
    private var tracking = false
    private var work: ScrollWork = []
    private var hits = 0
    private var probes = 0
    private var tap: (ThreadOpenSource, ContinuousClock.Instant)?
    var screen: PerfMetric? {
        didSet { if tracking && screen != oldValue { windowScreen = nil } }
    }
    private var windowScreen: PerfMetric?

    init(_ metrics: PerfMetrics) { self.metrics = metrics }

    func note(_ signal: ScrollWork) {
        if metrics.detailsEnabled && tracking { work.formUnion(signal) }
    }

    func frame(_ timestamp: Double, _ target: Double) {
        if !tracking { windowScreen = screen }
        tracking = true
        let sample = accumulator.step(timestamp: timestamp, targetTimestamp: target, work: work)
        work = []
        if let sample { emit(sample) }
    }

    func end() {
        tracking = false
        work = []
        if let sample = accumulator.endGesture() { emit(sample) }
    }

    private func emit(_ sample: Int) {
        metrics.record(.scrollHitchLive, ms: sample)
        guard metrics.detailsEnabled else { return }
        if let windowScreen { metrics.detail(windowScreen, sample) }
        windowScreen = screen
        if let worst = accumulator.completed { metrics.detail(worst.metric, worst.ms) }
    }

    func cacheLookup(hit: Bool) {
        guard metrics.detailsEnabled else { return }
        probes += 1
        if hit { hits += 1 }
        if probes == 32 {
            metrics.detail(.imageHitPct, (hits * 100 + 16) / 32)
            hits = 0
            probes = 0
        }
    }

    func tapped(_ source: ThreadOpenSource) {
        if metrics.detailsEnabled { tap = (source, .now) }
    }

    func appeared(_ source: ThreadOpenSource) {
        defer { tap = nil }
        guard let tap, tap.0 == source else { return }
        let elapsed = tap.1.duration(to: .now)
        if elapsed < .seconds(5) { metrics.detail(.tapThread, PerfMetrics.milliseconds(elapsed)) }
    }

    func resign() {
        tap = nil
        end()
    }
}

/// Zero-idle-overhead live 120 Hz scroll hitch & >250 ms main-thread hang monitor on real phones.
/// - `CADisplayLink` is added ONLY to `.tracking` RunLoopMode, so it consumes 0% CPU when not scrolling.
/// - `CFRunLoopObserver` watches main-thread run loop turns and records `main_hang_ms` when a turn >= 250 ms.
@MainActor
final class HitchMonitor: NSObject {
    static let shared = HitchMonitor()
    private static let hangThresholdMs = 250

    private var started = false
    private var displayLink: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var trackingObserver: CFRunLoopObserver?
    let details = ScrollDetails(.shared)
    private var turnStart: ContinuousClock.Instant?
    /// Whether the app is in front, kept from UIKit's notices: asking `UIApplication.shared.applicationState`
    /// on both ends of every run-loop turn costs too much while scrolling.
    private var isActive = false

    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        guard !started else { return }
        started = true
        isActive = UIApplication.shared.applicationState == .active
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(becameActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(resignedActive), name: UIApplication.willResignActiveNotification, object: nil)

        let link = CADisplayLink(target: self, selector: #selector(onScrollFrame(_:)))
        // `.tracking` fires ONLY while a UIScrollView is actively dragging/decelerating.
        link.add(to: .main, forMode: .tracking)
        displayLink = link
        // Told only when `.tracking` itself ends, so the pause before the next scroll isn't timed as a frame.
        let tracking = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, CFRunLoopActivity.exit.rawValue, true, 0) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.onScrollEnded()
            }
        }
        if let tracking {
            CFRunLoopAddObserver(CFRunLoopGetMain(), tracking, CFRunLoopMode(rawValue: RunLoop.Mode.tracking.rawValue as CFString))
            trackingObserver = tracking
        }

        let activities: CFRunLoopActivity = [.afterWaiting, .beforeWaiting]
        let obs = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities.rawValue, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                self?.onRunLoop(activity)
            }
        }
        if let obs {
            CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
            observer = obs
        }
    }

    @objc private func becameActive() { isActive = true }
    @objc private func resignedActive() {
        isActive = false
        details.resign()
    }

    @objc private func onScrollFrame(_ link: CADisplayLink) {
        details.frame(link.timestamp, link.targetTimestamp)
    }

    private func onScrollEnded() {
        details.end()
    }

    private func onRunLoop(_ activity: CFRunLoopActivity) {
        // Ignore turns while backgrounded or transitioning through system sheets so we don't log false hangs.
        guard isActive else {
            turnStart = nil
            return
        }
        if activity == .afterWaiting {
            turnStart = .now
        } else if activity == .beforeWaiting, let start = turnStart {
            turnStart = nil
            let elapsed = start.duration(to: .now)
            let ms = Int((Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15).rounded())
            if ms >= Self.hangThresholdMs && ms <= 60_000 {
                PerfMetrics.shared.record(.mainHangMs, ms: ms)
            }
        }
    }
}
