import Foundation

/// The newest TestFlight build, as the address in Info.plist's `FatlineBuildFeed` serves it.
/// Empty unless the build sets `FATLINE_BUILD_FEED` (Signing.xcconfig), and then the app never asks.
struct BuildFeed: Decodable, Equatable {
    let build: Int
    let link: URL

    /// The feed's build when it's newer than `build`, for the alert and Activity's pinned row. The link
    /// has to be TestFlight's, because they send people there.
    static func newer(_ data: Data, than build: Int) -> BuildFeed? {
        guard let feed = try? JSONDecoder().decode(BuildFeed.self, from: data),
              feed.build > build,
              feed.link.scheme == "https", feed.link.host() == "testflight.apple.com"
        else { return nil }
        return feed
    }

    /// The feed's build when it's newer than this one and hasn't been offered before, for the alert.
    static func offer(_ data: Data, current: Int, announced: Int) -> BuildFeed? {
        newer(data, than: max(current, announced))
    }

    /// From this many builds behind, Activity pins a row with the count, which opens TestFlight.
    static let pinsFrom = 2

    /// How many builds `current` is behind `newest`. The feed offers every build, one number each, so the
    /// difference counts them.
    static func behind(_ newest: BuildFeed?, current: Int) -> Int {
        guard let newest else { return 0 }
        return max(0, newest.build - current)
    }

    /// Whether the alert asks about `offer`: only while it's one build ahead. Further behind, Activity's
    /// pinned row asks, and goes on asking until the iPhone updates.
    static func alerts(_ offer: BuildFeed, current: Int) -> Bool {
        behind(offer, current: current) < pinsFrom
    }
}

/// Activity's pinned row: TestFlight's newest build, the one this iPhone runs, and since when it has known
/// of the newest, for the row's time.
struct BuildsBehind: Equatable {
    let newest: BuildFeed
    let current: Int
    let since: Date

    var count: Int { BuildFeed.behind(newest, current: current) }
}
