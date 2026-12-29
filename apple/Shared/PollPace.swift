import Foundation

/// How often an app in front checks its networks: each minute while it's been touched in the last five, then
/// every five until the next touch, which checks at once. A phone left on a stand, or a window left open all
/// day, otherwise reads the feed and Activity 1,440 times a day for no one. A notification while in front
/// still reads at once.
enum PollPace {
    /// How long after a touch the app counts as in use, and how far apart checks are once it isn't.
    static let idleAfter: TimeInterval = 5 * 60
    /// Checks come on the minute's tick, so one that's a few seconds short of due still goes.
    private static let slack: TimeInterval = 5

    /// Whether the minute's tick at `now` should check, given the last touch and the last check.
    static func isDue(now: Date, touched: Date, checked: Date) -> Bool {
        now.timeIntervalSince(touched) < idleAfter || now.timeIntervalSince(checked) >= idleAfter - slack
    }

    /// Whether a touch at `now` ends a stretch without one, so the app should check now rather than at the next tick.
    static func returns(now: Date, touched: Date) -> Bool {
        now.timeIntervalSince(touched) >= idleAfter
    }
}

/// The last check of a poll that SwiftUI restarts, kept across restarts. Its `.task(id:)` starts again on
/// every flick of `scenePhase`, and Control Center, Notification Center, a Face ID or passkey sheet or an
/// alert each make the app `.inactive` and `.active` again without leaving it: those restarts aren't
/// coming back, so the first check waits out the rest of the interval since the last one, rather than
/// reading everything again seconds after it did. Back from the background, a new key (another network,
/// one joined, the first touch after a while), or no check yet, it checks at once.
@MainActor
final class PollRestart {
    /// The feed and the other networks (`FatlineApp`).
    static let feed = PollRestart()
    /// The Lobby's dot (`NetworkHome`). Closing the room restarts it too, which needs no read: the room was live.
    static let lobbyBar = PollRestart()

    private var last: (key: AnyHashable, at: Date)?
    private var backgrounded = false

    /// The app left the screen. The next start checks at once.
    func wentToBackground() { backgrounded = true }

    /// A check for `key` finished at `at`.
    func checked(_ key: AnyHashable, at: Date) { last = (key, at) }

    /// How long a start for `key` at `now` waits before its first check, with `interval` between checks.
    /// `lastRead` is a read of the same thing made elsewhere, such as the open Lobby's own, which counts
    /// whatever the key: it's as fresh.
    func firstWait(_ key: AnyHashable, now: Date, interval: TimeInterval, lastRead: Date? = nil) -> TimeInterval {
        defer { backgrounded = false }
        guard !backgrounded else { return 0 }
        let mine = last.flatMap { $0.key == key ? $0.at : nil }
        guard let at = [mine, lastRead].compactMap(\.self).max() else { return 0 }
        return min(interval, max(0, interval - now.timeIntervalSince(at)))
    }
}
