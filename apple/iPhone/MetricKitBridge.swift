import Foundation
import MetricKit

/// Subscribes to iOS's daily `MXMetricPayload` summaries on real devices (launch time, 120 Hz scroll hitch
/// ratio, peak memory, hangs, foreground OOM/watchdog exits, and logical disk writes) and its
/// `MXDiagnosticPayload` call stacks, and forwards them into `PerfMetrics`.
final class MetricKitBridge: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = MetricKitBridge()
    private let lock = NSLock()
    private var started = false

    func start() {
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let shouldStart = lock.withLock { () -> Bool in
            guard !started else { return false }
            started = true
            return true
        }
        if shouldStart { MXMetricManager.shared.add(self) }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads where Diagnostics.covers(payload.timeStampBegin) {
            // Prefer extended launch (through first usable frame) when available, else time-to-first-draw.
            if let launch = payload.applicationLaunchMetrics?.histogrammedExtendedLaunch ?? payload.applicationLaunchMetrics?.histogrammedTimeToFirstDraw,
               let p95 = Self.p95Milliseconds(from: launch) {
                PerfMetrics.shared.record(.mxLaunchP95, ms: p95, link: .unknown)
            }
            if let ratio = payload.animationMetrics?.scrollHitchTimeRatio {
                // `scrollHitchTimeRatio` is already expressed in milliseconds-per-second (ms/s).
                let msPerSec = Int(max(0, ratio.value).rounded())
                PerfMetrics.shared.record(.mxScrollHitch, ms: msPerSec, link: .unknown)
            }
            if let peak = payload.memoryMetrics?.peakMemoryUsage {
                let mb = Int(peak.converted(to: .megabytes).value.rounded())
                PerfMetrics.shared.record(.mxPeakMB, ms: mb, link: .unknown)
            }
            if let hangs = payload.applicationResponsivenessMetrics?.histogrammedApplicationHangTime,
               let hangP95 = Self.p95Milliseconds(from: hangs) {
                PerfMetrics.shared.record(.mxHangP95, ms: hangP95, link: .unknown)
            }
            if let fg = payload.applicationExitMetrics?.foregroundExitData {
                let oomOrWatchdog = fg.cumulativeMemoryResourceLimitExitCount + fg.cumulativeAppWatchdogExitCount
                PerfMetrics.shared.record(.mxOomExits, ms: oomOrWatchdog, link: .unknown)
            }
            if let writes = payload.diskIOMetrics?.cumulativeLogicalWrites {
                let mb = Int(writes.converted(to: .megabytes).value.rounded())
                PerfMetrics.shared.record(.mxDiskWritesMB, ms: mb, link: .unknown)
            }
        }
    }

    /// Hangs, slow launches, crashes and runaway CPU, each with the call stack that says where: the longest
    /// few of each go to `PerfMetrics` for `POST /perf/stacks` (`PerfStack`). iOS sends these soon after
    /// they happen, or at the next launch.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads where Diagnostics.covers(payload.timeStampBegin) {
            let hangs = (payload.hangDiagnostics ?? []).map { (Self.milliseconds($0.hangDuration), $0.callStackTree) }
            let launches = (payload.appLaunchDiagnostics ?? []).map { (Self.milliseconds($0.launchDuration), $0.callStackTree) }
            let cpu = (payload.cpuExceptionDiagnostics ?? []).map { (Self.milliseconds($0.totalCPUTime), $0.callStackTree) }
            let crashes = (payload.crashDiagnostics ?? []).map { (0, $0.callStackTree) }
            for (kind, found) in [(PerfStack.Kind.hang, hangs), (.launch, launches), (.cpu, cpu), (.crash, crashes)] {
                for (ms, tree) in found.sorted(by: { $0.0 > $1.0 }).prefix(Self.stacksPerKind) {
                    if let stack = PerfStack(kind: kind, ms: ms, tree: tree.jsonRepresentation()) {
                        PerfMetrics.shared.add(stack)
                        if kind == .hang { PerfMetrics.shared.detail(.hangParsed, ms, link: .unknown) }
                    } else if kind == .hang {
                        PerfMetrics.shared.detail(.hangRejected, ms, link: .unknown)
                    }
                }
            }
        }
    }

    /// The most call stacks of one kind taken from one payload: the longest.
    private static let stacksPerKind = 3

    private static func milliseconds(_ duration: Measurement<UnitDuration>) -> Int {
        Int(duration.converted(to: .milliseconds).value.rounded())
    }

    /// Computes approximate p95 (ms) from a MetricKit `MXHistogram<UnitDuration>`.
    private static func p95Milliseconds(from histogram: MXHistogram<UnitDuration>) -> Int? {
        var buckets: [(endMs: Double, count: Int)] = []
        var total = 0
        let enumerator = histogram.bucketEnumerator
        while let bucket = enumerator.nextObject() as? MXHistogramBucket<UnitDuration> {
            let endMs = bucket.bucketEnd.converted(to: .milliseconds).value
            let count = bucket.bucketCount
            buckets.append((endMs, count))
            total += count
        }
        guard total > 0 else { return nil }
        let target = Int((Double(total) * 0.95).rounded(.up))
        var seen = 0
        for bucket in buckets.sorted(by: { $0.endMs < $1.endMs }) {
            seen += bucket.count
            if seen >= target { return Int(bucket.endMs.rounded()) }
        }
        return buckets.last.map { Int($0.endMs.rounded()) }
    }
}
