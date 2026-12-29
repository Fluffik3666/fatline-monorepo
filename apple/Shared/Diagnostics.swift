import Foundation

/// Share Diagnostics, in Settings: speed timings, crash and hang call stacks, and errors, sent to help improve
/// the app. Off until someone turns it on, and even then they go only to a network that keeps them
/// (docs/NETWORK.md, Diagnostics).
enum Diagnostics {
    static let key = "shareDiagnostics" + DevProfile.suffix

    private static let sinceKey = "shareDiagnosticsSince" + DevProfile.suffix

    /// The member's choice, for every network on this device.
    static var shares: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            UserDefaults.standard.set(newValue ? Date() : nil, forKey: sinceKey)
            // What was measured under the last choice goes with it.
            PerfMetrics.shared.reset()
        }
    }

    /// Whether a report iOS made of a time starting at `start` may be used. iOS reports up to a day at once,
    /// so one that began before the member turned this on is left alone.
    static func covers(_ start: Date) -> Bool {
        guard shares, let since = UserDefaults.standard.object(forKey: sinceKey) as? Date else { return false }
        return start >= since
    }

    /// Whether diagnostics go to `membership`'s network: the member shares them, and it keeps them.
    static func go(to membership: NetworkMembership, shares: Bool = Diagnostics.shares) -> Bool {
        shares && membership.diagnostics == true
    }
}
