import Foundation
import Observation

/// Offers each newer TestFlight build once, and keeps the newest until this iPhone runs it. From two builds
/// behind, Activity pins a row with the count instead of the alert (`BuildFeed.pinsFrom`).
@MainActor @Observable
final class BuildCheck {
    private(set) var offered: BuildFeed?
    /// The feed's build while it's newer than this one, offered or not. Nil on the newest build.
    private(set) var available: BuildFeed?
    let current = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0
    /// When this iPhone first read `available`'s build, for the pinned row's time.
    private var since = Date.now
    /// The newest build Activity has shown pinned. One newer adds one to Activity's count.
    private var seenBuild = UserDefaults.standard.integer(forKey: seenKey)
    private var lastCheck = Date.distantPast
    private static let announcedKey = "announcedBuild"
    private static let seenKey = "pinnedBuildSeen"
    private static let newestKey = "newestBuildRead"
    private static let newestSinceKey = "newestBuildReadAt"

    /// This build's TestFlight join link: the `FATLINE_TESTFLIGHT_URL` build setting, as
    /// `FatlineTestFlightURL` in Info.plist. Nil when the build sets none, and then nothing offers an
    /// update: the build isn't on TestFlight.
    static let testFlight: URL? = {
        guard let address = Bundle.main.object(forInfoDictionaryKey: "FatlineTestFlightURL") as? String,
              let link = URL(string: address.trimmingCharacters(in: .whitespaces)), link.scheme == "https", link.host()?.isEmpty == false
        else { return nil }
        return link
    }()

    /// `testFlight` is this build's own link; tests pass one, since a build from the public settings has none.
    init(testFlight: URL? = BuildCheck.testFlight) {
        #if DEBUG
        // `-FatlineNewerBuild 99` acts as if build 99 were out: the alert, and Activity's
        // pinned row when that's two or more past this build, since a Debug build never reads the feed.
        let newer = UserDefaults.standard.integer(forKey: "FatlineNewerBuild")
        if newer > 0, let link = testFlight {
            available = BuildFeed(build: newer, link: link)
            note(available)
        }
        #endif
    }

    /// Activity's pinned row, from `BuildFeed.pinsFrom` builds behind. Nil nearer.
    var pinned: BuildsBehind? {
        guard let available, BuildFeed.behind(available, current: current) >= BuildFeed.pinsFrom else { return nil }
        return BuildsBehind(newest: available, current: current, since: since)
    }

    /// One on Activity's count while the pinned row holds a build Activity hasn't shown yet.
    var activityCount: Int {
        guard let pinned, pinned.newest.build > seenBuild else { return 0 }
        return 1
    }

    /// Activity is showing: the pinned row's build comes off its count. The row stays until the update.
    func activitySeen() {
        guard let pinned, pinned.newest.build > seenBuild else { return }
        seenBuild = pinned.newest.build
        UserDefaults.standard.set(seenBuild, forKey: Self.seenKey)
    }

    /// Called at launch and whenever the app comes forward, because people leave it open for days.
    func runIfDue() async {
        // Tests launch the app, and an alert would stop them.
        #if !DEBUG
        guard Self.testFlight != nil,
              let address = Bundle.main.object(forInfoDictionaryKey: "FatlineBuildFeed") as? String,
              let feed = URL(string: address), feed.scheme == "https",
              Date.now.timeIntervalSince(lastCheck) >= 24 * 60 * 60
        else { return }
        lastCheck = .now
        let request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return }
        available = BuildFeed.newer(data, than: current)
        note(available)
        guard let offer = BuildFeed.offer(data, current: current, announced: UserDefaults.standard.integer(forKey: Self.announcedKey))
        else { return }
        UserDefaults.standard.set(offer.build, forKey: Self.announcedKey)
        // Further behind, Activity's pinned row asks instead, and keeps asking.
        if BuildFeed.alerts(offer, current: current) { offered = offer }
        #endif
    }

    func dismiss() { offered = nil }

    /// Keeps when this iPhone first read the feed's newest build, across launches, for the row's time.
    private func note(_ feed: BuildFeed?) {
        guard let feed else { return }
        let defaults = UserDefaults.standard
        if defaults.integer(forKey: Self.newestKey) == feed.build, let at = defaults.object(forKey: Self.newestSinceKey) as? Date {
            since = at
        } else {
            since = .now
            defaults.set(feed.build, forKey: Self.newestKey)
            defaults.set(since, forKey: Self.newestSinceKey)
        }
    }
}
