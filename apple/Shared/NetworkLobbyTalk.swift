import Foundation

/// A conversation in the Lobby, as `GET /lobby` without `here` sends it: two or more people said lines in the
/// last five minutes, none of them you (docs/NETWORK.md, Lobby).
struct NetworkLobbyTalk: Codable, Hashable, Sendable {
    /// The newest line: who said it and what.
    struct Line: Codable, Hashable, Sendable {
        let fid: UInt64
        let username: String
        let text: String
    }

    /// When the conversation's oldest line in those five minutes was said, by the network's clock.
    let since: Int64
    /// Up to three of the people talking, most recent first.
    let people: [NetworkLobbyPerson]
    let line: Line
}

/// Whether the banner shows for a conversation in the Lobby: once a conversation, at most once an hour,
/// never to someone in it or with the Lobby on screen. Members with Lobby alerts off see it too, since
/// it's inside the app.
struct NetworkLobbyTalkAlert: Equatable, Sendable {
    /// The last banner shown for one network: the conversation's `since` by the network's clock, and
    /// when it showed by the phone's. Each is compared only with its own clock.
    struct Shown: Codable, Equatable, Sendable {
        let since: Int64
        /// Seconds since 1970, on this phone.
        let at: TimeInterval
    }

    /// At most one banner this often for one network.
    static let every: TimeInterval = 60 * 60

    let talk: NetworkLobbyTalk?
    /// Your FID in that network.
    let you: UInt64?
    /// The Lobby is open, on the Chat tab or Home's stack.
    let lobbyOnScreen: Bool
    let now: Date
    /// The last banner shown for that network, or nil for none yet.
    let last: Shown?

    /// You're not one of the people talking, the Lobby isn't on screen, the conversation is newer than the
    /// last banner's, and an hour has gone by since that one showed.
    var shows: Bool {
        guard let talk, !lobbyOnScreen, !talk.people.contains(where: { $0.fid == you }) else { return false }
        guard let last else { return true }
        return talk.since > last.since && now.timeIntervalSince1970 - last.at >= Self.every
    }

    /// The banner shown now for `talk`, to keep for next time.
    var shown: Shown? { talk.map { Shown(since: $0.since, at: now.timeIntervalSince1970) } }

    // MARK: Kept

    private static let key = "networkLobbyTalkShown" + DevProfile.suffix

    /// The last banner shown for each network, by host, kept on this phone.
    static func lastShown(_ host: String, defaults: UserDefaults = .standard) -> Shown? {
        kept(defaults)[host]
    }

    static func keep(_ shown: Shown, for host: String, defaults: UserDefaults = .standard) {
        var all = kept(defaults)
        all[host] = shown
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    private static func kept(_ defaults: UserDefaults) -> [String: Shown] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Shown].self, from: $0) } ?? [:]
    }
}
