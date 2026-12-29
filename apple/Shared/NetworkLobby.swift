import Foundation
import Observation

/// The Lobby (docs/NETWORK.md, Lobby): one standing chat room per network, text only, each line gone 24 hours
/// after it's sent. A line can answer another, which it quotes, and who's typing shows. On for every network
/// that has it. Lines aren't signed, as posts are, so nothing here is checked against a member's key; what's
/// kept is only what an honest network could send.
enum NetworkLobby {
    /// How long a line lasts, as the network keeps it for an app that says `lobby-24h`
    /// (`NetworkClient.featuresHeader`). A network not yet updated sends lines that last six hours or one.
    static let lineSeconds: Int64 = 24 * 60 * 60
    /// The open room reads this often when it's quiet, and counts you there.
    static let openPoll: Duration = .seconds(4)
    /// And this often while people are talking: for `busySeconds` after a line arrives or is sent here.
    /// Two of a member's phones in a busy room stay within the network's 120 reads a minute.
    static let busyPoll: Duration = .seconds(1)
    static let busySeconds: Int64 = 30
    /// With the live room open (`GET /lobby/live`), a read this often besides, which keeps you counted here
    /// (the network counts a minute) and catches anything a dropped socket missed, and a ping that keeps
    /// the socket up.
    static let liveCheck: Duration = .seconds(20)
    /// A live room that couldn't open, or closed soon after, waits this long to try again, twice as long
    /// each time after, up to `liveRetryMost`. The room reads as it would without one meanwhile.
    static let liveRetry: Duration = .seconds(2)
    static let liveRetryMost: Duration = .seconds(60)
    /// A live room open this long worked, so when it closes, as the network closes each after 15 minutes,
    /// another opens at once.
    static let liveSteady: Duration = .seconds(30)
    /// Home's bar asks this often while Home shows.
    static let barPoll: Duration = .seconds(30)
    /// A line, up to this many characters as a person sees them.
    static let maxCharacters = 280
    /// The most lines kept at once: the network sends at most the newest 200 a read.
    static let mostLines = 200
    /// The most faces kept as here: the network sends at most 50.
    static let mostHere = 50
    /// Someone shows as typing at most this long after a read said so, whatever end the network sent:
    /// the network keeps them typing six seconds after they last said they were.
    static let typingSeconds: Int64 = 6
    /// While the field changes, the app says you're typing at most this often.
    static let typingEvery: Duration = .seconds(4)

    /// What an honest network sends: one-line text within the limit, a line's end after it and no more
    /// than 24 hours on, names short enough to show, and no more than its limits. Anything else is left
    /// out. The end is the network's, so a network still keeping lines six hours shows them for six.
    static func kept(_ page: NetworkLobbyPage) -> NetworkLobbyPage {
        let lines = page.lines.suffix(mostLines).filter { line in
            // A line with a kind isn't one someone said, and this app draws none of those.
            line.kind == nil && fits(line.text)
                && line.time >= 0 && line.ends > line.time && line.ends - line.time <= lineSeconds
                && line.username.count <= 64
                && NetworkLimits.fits(line.avatar, NetworkLimits.addressBytes)
        }.map { line in
            // A quote that couldn't be a line shows as no quote: the line itself is still fine.
            var line = line
            if let reply = line.reply, !fits(reply.text) || reply.username.count > 64 || reply.id >= line.id { line.reply = nil }
            return line
        }
        let here = page.here.prefix(mostHere).filter { $0.username.count <= 64 && NetworkLimits.fits($0.avatar, NetworkLimits.addressBytes) }
        let typing = page.typing.map { typing in
            Array(typing.prefix(mostHere).filter { $0.username.count <= 64 && NetworkLimits.fits($0.avatar, NetworkLimits.addressBytes) })
        }
        return NetworkLobbyPage(lines: Array(lines), here: Array(here), typing: typing, talk: page.talk.flatMap(kept))
    }

    /// A conversation as an honest network sends it: one to three speakers with names short enough to show,
    /// and its newest line one line within the limit. Anything else is no conversation.
    private static func kept(_ talk: NetworkLobbyTalk) -> NetworkLobbyTalk? {
        let named = { (name: String) in !name.isEmpty && name.count <= 64 }
        guard talk.since >= 0, (1...3).contains(talk.people.count),
              talk.people.allSatisfy({ named($0.username) && NetworkLimits.fits($0.avatar, NetworkLimits.addressBytes) }),
              fits(talk.line.text), named(talk.line.username) else { return nil }
        return talk
    }

    /// One line's text as a network may send it: something, within the limit, on one line.
    private static func fits(_ text: String) -> Bool {
        !text.isEmpty && text.count <= maxCharacters && !text.contains(where: \.isNewline)
    }

    /// Who's typing, as the line over their dots says: "quinn is typing", "quinn and pat are typing",
    /// or "quinn and 2 others are typing".
    static func typingLine(_ people: [NetworkLobbyPerson]) -> String {
        switch people.count {
        case 0: ""
        case 1: "\(people[0].username) is typing"
        case 2: "\(people[0].username) and \(people[1].username) are typing"
        default: "\(people[0].username) and \(people.count - 1) others are typing"
        }
    }

    /// How a line's time shows: "now", "12m", "2h", or once it's within 15 minutes of going, "8m left".
    static func age(_ line: NetworkLobbyLine, now: Int64) -> String {
        let left = line.ends - now
        if left <= 60 { return "going" }
        if left <= 15 * 60 { return "\(left / 60)m left" }
        let age = now - line.time
        return age < 60 ? "now" : age < 60 * 60 ? "\(age / 60)m" : "\(age / (60 * 60))h"
    }

    /// Lines near their end fade: full until 15 minutes are left, then 0.7, then 0.4 in the last five.
    static func opacity(_ line: NetworkLobbyLine, now: Int64) -> Double {
        let left = line.ends - now
        return left <= 5 * 60 ? 0.4 : left <= 15 * 60 ? 0.7 : 1
    }

    /// Lines from one person this close together share a run: one name and face for them all.
    static let runGap: Int64 = 5 * 60

    /// The lines as the room shows them: runs of one person's lines, each within `runGap` of the last.
    static func runs(_ lines: [NetworkLobbyLine]) -> [NetworkLobbyRun] {
        var runs: [[NetworkLobbyLine]] = []
        for line in lines {
            if let last = runs.last?.last, last.fid == line.fid, line.time - last.time <= runGap {
                runs[runs.count - 1].append(line)
            } else {
                runs.append([line])
            }
        }
        return runs.map(NetworkLobbyRun.init)
    }

    /// Who's in the Lobby for Home: everyone here but you, who may still count for a few minutes after
    /// leaving the room. Away people count too.
    static func othersHere(_ here: [NetworkLobbyPerson], you: UInt64?) -> [NetworkLobbyPerson] {
        here.filter { $0.fid != you }
    }

    /// The faces in the top bar: everyone in but you on Home and Activity, and in the room itself you too,
    /// last. The network lists whoever it heard from last first, which changes with every read, so these go
    /// by member number, open rooms before away: a face moves only when someone comes or goes.
    static func barFaces(_ here: [NetworkLobbyPerson], you: UInt64?, withYou: Bool) -> [NetworkLobbyPerson] {
        let others = othersHere(here, you: you)
        let steady = [false, true].flatMap { away in
            others.filter { ($0.away == true) == away }.sorted { $0.fid < $1.fid }
        }
        return withYou ? steady + here.filter { $0.fid == you } : steady
    }

    /// What the field keeps after an edit, and whether the edit was Return. A line is one line (the
    /// network turns breaks into spaces), but the field grows to wrap a long one, so it takes Return as a
    /// break: a lone break typed into what was there sends it, and breaks that come any other way, pasted
    /// with text, become spaces.
    static func typed(_ new: String, after old: String) -> (text: String, send: Bool) {
        guard new.contains(where: \.isNewline) else { return (new, false) }
        if new.count == old.count + 1 && new.filter({ !$0.isNewline }) == old { return (old, true) }
        return (new.split(whereSeparator: \.isNewline).joined(separator: " "), false)
    }
}

/// One person's lines in a row, none more than `NetworkLobby.runGap` after the one before.
struct NetworkLobbyRun: Identifiable, Equatable {
    let lines: [NetworkLobbyLine]

    var id: Int64 { lines[0].id }
    var first: NetworkLobbyLine { lines[0] }
    var person: NetworkLobbyPerson { NetworkLobbyPerson(fid: first.fid, username: first.username, avatar: first.avatar) }
}

/// One line in the Lobby, as `GET /lobby` sends it.
struct NetworkLobbyLine: Codable, Hashable, Identifiable, Sendable {
    let id: Int64
    let fid: UInt64
    let username: String
    /// A signed link to their picture's thumb size.
    var avatar: String?
    let time: Int64
    let text: String
    let ends: Int64
    /// The line it answers, while that's still there and its author isn't muted. Older networks never send
    /// one.
    var reply: NetworkLobbyQuote? = nil
    /// Nil for a line someone said. A network sends other kinds only to an app whose `fatline-features` asks
    /// for them, which this one doesn't; `kept` leaves out any that come.
    var kind: String? = nil
}

/// The line a line answers, as it quotes it: who said it and what.
struct NetworkLobbyQuote: Codable, Hashable, Sendable {
    let id: Int64
    let fid: UInt64
    let username: String
    let text: String
}

extension NetworkLobbyQuote {
    /// A reply to `line`, quoting it.
    init(_ line: NetworkLobbyLine) {
        self.init(id: line.id, fid: line.fid, username: line.username, text: line.text)
    }
}

/// Someone typing a line in the Lobby, until `until` in Unix seconds unless they say so again.
struct NetworkLobbyTyping: Codable, Hashable, Identifiable, Sendable {
    let fid: UInt64
    let username: String
    var avatar: String?
    var until: Int64

    var id: UInt64 { fid }
    var person: NetworkLobbyPerson { NetworkLobbyPerson(fid: fid, username: username, avatar: avatar) }
}

/// Someone with the room open, or who left it in the last five minutes.
struct NetworkLobbyPerson: Codable, Hashable, Identifiable, Sendable {
    let fid: UInt64
    let username: String
    var avatar: String?
    /// True for someone who left the room, or stopped reading it, in the last five minutes: still counted
    /// as in (docs/NETWORK.md, Lobby). Older networks never send it.
    var away: Bool? = nil

    var id: UInt64 { fid }
}

/// `GET /lobby`: the last 24 hours' lines after the one asked for, oldest first, who's here, and who of them
/// is typing. Older networks send no `typing`.
struct NetworkLobbyPage: Codable, Sendable {
    var lines: [NetworkLobbyLine]
    var here: [NetworkLobbyPerson]
    var typing: [NetworkLobbyTyping]? = nil
    /// A conversation going on, in a read without `here`: two or more people talking in the last five
    /// minutes, none of them you. Older networks never send it.
    var talk: NetworkLobbyTalk? = nil
}

/// A line said on this phone that the network hasn't answered for yet. It shows at once, under the rest,
/// marked sending; lines go one at a time, in the order they were said. One that fails stays, marked, to
/// try again or delete.
struct NetworkLobbyOutgoing: Identifiable, Hashable, Sendable {
    enum State: Hashable, Sendable {
        case waiting
        case sending
        /// What the network or the connection said.
        case failed(String)
    }

    let id = UUID()
    let fid: UInt64
    let text: String
    /// The line it answers, quoted while it goes.
    var reply: NetworkLobbyQuote? = nil
    let time: Int64
    var state = State.waiting
}

/// One network's Lobby. NetworkModel keeps it across switches only while it has outgoing lines.
@MainActor @Observable
final class NetworkLobbyRoom {
    private(set) var lines: [NetworkLobbyLine] = []
    private(set) var here: [NetworkLobbyPerson] = []
    /// Who's typing, but you, each until the end the network sent or `NetworkLobby.typingSeconds` after
    /// the read, whichever is sooner. The room hides them then on its own (`typing(now:)`).
    private(set) var typing: [NetworkLobbyTyping] = []
    /// The conversation the last read said was going on, for the banner (`NetworkLobbyTalkAlert`). Only
    /// the bar's reads, which don't open the room, are used for it.
    private(set) var talk: NetworkLobbyTalk?
    /// Read at least once, so an empty room says it's empty rather than loading.
    private(set) var loaded = false
    /// Lines said here that the network hasn't answered for, oldest first.
    private(set) var outgoing: [NetworkLobbyOutgoing] = []
    /// When a line last arrived or was said here, in Unix seconds, so the room reads faster while people talk.
    private(set) var lastActivity: Int64 = 0
    /// Whether lines are going to the network now, so only one run sends them, in order (`NetworkModel`).
    var sending = false
    /// When a read last landed, the bar's or the open room's, so the bar needn't read again at once as the
    /// room closes (`PollRestart`). Nothing draws it.
    @ObservationIgnored private(set) var readAt: Date?

    /// Only a page proves we've seen the lines through this ID. A send can jump over someone else's line.
    @ObservationIgnored private(set) var readThrough: Int64 = 0
    /// The newest visible line, including our own sends.
    var lastID: Int64 { lines.last?.id ?? 0 }
    /// The newest line, for Home's bar.
    var newest: NetworkLobbyLine? { lines.last }
    /// The next line to send, once the one before it has been answered for.
    var nextToSend: NetworkLobbyOutgoing? {
        outgoing.contains { $0.state == .sending } ? nil : outgoing.first { $0.state == .waiting }
    }

    /// Who's typing now, as the room shows them.
    func typing(now: Int64) -> [NetworkLobbyPerson] {
        typing.filter { $0.until > now }.map(\.person)
    }

    /// How long the open room waits between reads: a second while people are talking, else four.
    func readEvery(now: Int64) -> Duration {
        now - lastActivity < NetworkLobby.busySeconds ? NetworkLobby.busyPoll : NetworkLobby.openPoll
    }

    /// Retain the queue and known message IDs across a switch, but ask for fresh presence on return.
    func leaveScreen() {
        here = []
        typing = []
        talk = nil
        readAt = nil
    }

    /// A read's lines join those kept, by id, oldest first; lines past their end go. A line still showing
    /// as sending that the read brings shows once, as the network's; so does one marked failed, whose
    /// answer was lost on the way though the network had it, so trying again doesn't say it twice.
    func take(_ page: NetworkLobbyPage, now: Int64) {
        let kept = NetworkLobby.kept(page)
        readAt = Date(timeIntervalSince1970: TimeInterval(now))
        readThrough = max(readThrough, kept.lines.map(\.id).max() ?? 0)
        if kept.talk != talk { talk = kept.talk }
        let arrived = merge(kept, now: now)
        // A read has no local IDs. Each new line can account for at most one matching attempt.
        for line in arrived where !outgoing.isEmpty {
            func matches(_ said: NetworkLobbyOutgoing) -> Bool {
                said.fid == line.fid && said.text == line.text && said.reply?.id == line.reply?.id
            }
            if let index = outgoing.firstIndex(where: { $0.state == .sending && matches($0) })
                ?? outgoing.firstIndex(where: { $0.state != .waiting && matches($0) }) {
                outgoing.remove(at: index)
            }
        }
    }

    private func merge(_ kept: NetworkLobbyPage, now: Int64) -> [NetworkLobbyLine] {
        var byID = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var arrived: [NetworkLobbyLine] = []
        for line in kept.lines {
            if byID.updateValue(line, forKey: line.id) == nil { arrived.append(line) }
        }
        let merged = byID.values.filter { $0.ends > now }.sorted { $0.id < $1.id }.suffix(NetworkLobby.mostLines)
        if Array(merged) != lines { lines = Array(merged) }
        if kept.here != here { here = kept.here }
        // Someone whose line just came has stopped typing it, whatever the network said. A page with no
        // `typing`, your own line's answer (`sent`), leaves the rest as they were.
        let typers = (kept.typing ?? typing).filter { typer in !arrived.contains { $0.fid == typer.fid } }.map { typer in
            var typer = typer
            typer.until = min(typer.until, now + NetworkLobby.typingSeconds)
            return typer
        }
        if typers != typing { typing = typers }
        if arrived.contains(where: { $0.time > now - NetworkLobby.busySeconds }) { lastActivity = now }
        loaded = true
        return arrived
    }

    /// A line said here, answering `reply` if given: it shows at once, waiting its turn.
    func say(_ text: String, reply: NetworkLobbyQuote? = nil, fid: UInt64, now: Int64) {
        outgoing.append(NetworkLobbyOutgoing(fid: fid, text: text, reply: reply, time: now))
        lastActivity = now
    }

    func markSending(_ id: UUID) {
        guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
        outgoing[index].state = .sending
    }

    /// The network has the line: it joins the rest, by id, and stops showing as sending.
    func sent(_ id: UUID, as line: NetworkLobbyLine, now: Int64) {
        outgoing.removeAll { $0.id == id }
        let page = NetworkLobbyPage(lines: [line], here: here)
        _ = merge(NetworkLobby.kept(page), now: now)
    }

    /// The line didn't go. It stays, marked, unless a read already brought it.
    func failed(_ id: UUID, _ message: String) {
        guard let index = outgoing.firstIndex(where: { $0.id == id }) else { return }
        outgoing[index].state = .failed(message)
    }

    /// A failed line tries again, after any still waiting.
    func retry(_ id: UUID) {
        guard let index = outgoing.firstIndex(where: { $0.id == id }), case .failed = outgoing[index].state else { return }
        var line = outgoing.remove(at: index)
        line.state = .waiting
        outgoing.append(line)
    }

    /// A failed line, let go.
    func discard(_ id: UUID) {
        outgoing.removeAll { $0.id == id && $0.state != .sending }
    }
}
