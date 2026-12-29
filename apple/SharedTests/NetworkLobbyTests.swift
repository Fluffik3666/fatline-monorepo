import XCTest
@testable import Fatline

/// The Lobby (NetworkLobby): what the app keeps of what a network sends, and how reads merge.
@MainActor
final class NetworkLobbyTests: XCTestCase {
    private func line(_ id: Int64, fid: UInt64 = 7, time: Int64 = 1000, text: String = "hello", ends: Int64? = nil) -> NetworkLobbyLine {
        NetworkLobbyLine(id: id, fid: fid, username: "quinn", avatar: nil, time: time, text: text, ends: ends ?? time + NetworkLobby.lineSeconds)
    }

    func testKeepsOnlyWhatAnHonestNetworkSends() {
        let page = NetworkLobbyPage(lines: [
            line(1),
            line(2, text: ""),
            line(3, text: String(repeating: "x", count: 281)),
            line(4, text: "two\nlines"),
            line(5, ends: 1000 + 2 * NetworkLobby.lineSeconds),
            line(6, ends: 1000 + 60 * 60),
            line(7, ends: 1000),
            line(8, ends: 1000 + 6 * 60 * 60),
            line(9, time: .min, ends: .max),
        ], here: [])
        XCTAssertEqual(NetworkLobby.kept(page).lines.map(\.id), [1, 6, 8], "a network still keeping lines an hour or six is honest too")
        XCTAssertEqual(NetworkLobby.lineSeconds, 24 * 60 * 60)
    }

    func testHomesBubbleShowsEveryoneButYou() {
        let quinn = NetworkLobbyPerson(fid: 7, username: "quinn")
        let you = NetworkLobbyPerson(fid: 9, username: "you")
        let pat = NetworkLobbyPerson(fid: 8, username: "pat")
        XCTAssertEqual(NetworkLobby.othersHere([quinn, you, pat], you: 9).map(\.fid), [7, 8], "in the room's order, without you")
        XCTAssertTrue(NetworkLobby.othersHere([you], you: 9).isEmpty, "just you, a minute after leaving: no bubble")
        XCTAssertEqual(NetworkLobby.othersHere([quinn], you: nil).map(\.fid), [7])
    }

    func testReturnSendsAndPastedBreaksBecomeSpaces() {
        XCTAssertTrue(NetworkLobby.typed("hi there", after: "hi ther") == ("hi there", false))
        XCTAssertTrue(NetworkLobby.typed("hi\n", after: "hi") == ("hi", true), "Return at the end sends")
        XCTAssertTrue(NetworkLobby.typed("h\ni", after: "hi") == ("hi", true), "Return mid-line sends the line whole")
        XCTAssertTrue(NetworkLobby.typed("hi a\n\nb", after: "hi ") == ("hi a b", false), "a paste's breaks become spaces")
        XCTAssertTrue(NetworkLobby.typed("hi\r\n", after: "hi") == ("hi", true))
    }

    func testReadsMergeByIDOldestFirstAndEndedLinesGo() {
        let room = NetworkLobbyRoom()
        room.take(NetworkLobbyPage(lines: [line(2, time: 1000), line(1, time: 900)], here: []), now: 1000)
        XCTAssertEqual(room.lines.map(\.id), [1, 2])
        XCTAssertEqual(room.lastID, 2)
        room.say("hello", fid: 7, now: 1100)
        room.markSending(room.outgoing[0].id)
        room.sent(room.outgoing[0].id, as: line(3, time: 1100), now: 1100)
        room.take(NetworkLobbyPage(lines: [line(3, time: 1100)], here: []), now: 1100)
        XCTAssertEqual(room.lines.map(\.id), [1, 2, 3], "a line sent here and read again is kept once")
        room.take(NetworkLobbyPage(lines: [], here: []), now: 900 + NetworkLobby.lineSeconds)
        XCTAssertEqual(room.lines.map(\.id), [2, 3], "the first line's time is up")
        XCTAssertTrue(room.loaded)
    }

    func testLinesSaidHereGoOneAtATimeInOrder() {
        let room = NetworkLobbyRoom()
        room.say("one", fid: 9, now: 1000)
        room.say("two", fid: 9, now: 1001)
        let first = room.nextToSend!
        XCTAssertEqual(first.text, "one")
        room.markSending(first.id)
        XCTAssertNil(room.nextToSend, "the second waits for the first")
        room.failed(first.id, "The network couldn’t be reached.")
        XCTAssertEqual(room.nextToSend?.text, "two", "a failed line doesn't hold up the rest")
        room.retry(first.id)
        XCTAssertEqual(room.outgoing.map(\.text), ["two", "one"], "a retry goes after what's waiting")
        room.discard(room.outgoing[1].id)
        XCTAssertEqual(room.outgoing.map(\.text), ["two"])
    }

    func testAReadThatBringsALineStillSendingShowsItOnce() {
        let room = NetworkLobbyRoom()
        room.take(NetworkLobbyPage(lines: [line(1)], here: []), now: 1000)
        room.say("hi all", fid: 9, now: 1010)
        let said = room.outgoing[0]
        room.markSending(said.id)
        room.take(NetworkLobbyPage(lines: [line(2, fid: 9, time: 1010, text: "hi all")], here: []), now: 1011)
        XCTAssertTrue(room.outgoing.isEmpty, "the read brought it, so it shows as the network's")
        room.sent(said.id, as: line(2, fid: 9, time: 1010, text: "hi all"), now: 1011)
        XCTAssertEqual(room.lines.map(\.id), [1, 2])
        room.failed(said.id, "late")
        XCTAssertTrue(room.outgoing.isEmpty, "an answer for a line already shown changes nothing")
    }

    func testALineThatTimedOutButLandedStopsShowingAsFailed() {
        let room = NetworkLobbyRoom()
        room.say("did it go", fid: 9, now: 1000)
        room.say("did it go", fid: 9, now: 1001)
        let first = room.outgoing[0]
        room.markSending(first.id)
        room.failed(first.id, "The network couldn’t be reached.")
        room.take(NetworkLobbyPage(lines: [line(5, fid: 9, time: 1000, text: "did it go")], here: []), now: 1040)
        XCTAssertEqual(room.outgoing.count, 1, "the network had it after all; the same words still waiting to go stay")
        XCTAssertEqual(room.outgoing[0].state, .waiting)
    }

    func testSendDoesNotSkipAnInterveningLine() {
        let room = NetworkLobbyRoom()
        room.take(NetworkLobbyPage(lines: [line(1)], here: []), now: 1000)
        room.say("hello", fid: 9, now: 1001)
        room.sent(room.outgoing[0].id, as: line(3, fid: 9, time: 1001), now: 1001)
        XCTAssertEqual(room.readThrough, 1)
        room.take(NetworkLobbyPage(lines: [line(2), line(3, fid: 9, time: 1001)], here: []), now: 1002)
        XCTAssertEqual(room.lines.map(\.id), [1, 2, 3])
        XCTAssertEqual(room.readThrough, 3)
    }

    func testOneDeliveryClearsOnlyOneMatchingAttempt() {
        let room = NetworkLobbyRoom()
        for time in 1000...1002 {
            room.say("yes", reply: time == 1000 ? NetworkLobbyQuote(line(1)) : nil, fid: 9, now: Int64(time))
            let id = room.outgoing.last!.id
            room.markSending(id)
            room.failed(id, "Offline")
        }
        let pending = room.outgoing
        let delivery = line(5, fid: 9, time: 1001, text: "yes")
        room.take(NetworkLobbyPage(lines: [delivery], here: []), now: 1010)
        XCTAssertEqual(room.outgoing, [pending[0], pending[2]])
        room.say("yes", fid: 9, now: 1011)
        let id = room.outgoing.last!.id
        room.markSending(id)
        room.sent(id, as: line(6, fid: 9, time: 1011, text: "yes"), now: 1011)
        XCTAssertEqual(room.outgoing, [pending[0], pending[2]])
    }

    func testTheRoomReadsFasterWhilePeopleTalk() {
        let room = NetworkLobbyRoom()
        XCTAssertEqual(room.readEvery(now: 5000), NetworkLobby.openPoll, "quiet")
        room.take(NetworkLobbyPage(lines: [line(1, time: 100)], here: []), now: 5000)
        XCTAssertEqual(room.readEvery(now: 5000), NetworkLobby.openPoll, "an old line isn't talk")
        room.take(NetworkLobbyPage(lines: [line(2, time: 4995)], here: []), now: 5000)
        XCTAssertEqual(room.readEvery(now: 5010), NetworkLobby.busyPoll, "a fresh line is")
        XCTAssertEqual(room.readEvery(now: 5000 + NetworkLobby.busySeconds), NetworkLobby.openPoll, "and it quiets down")
        room.say("me too", fid: 9, now: 6000)
        XCTAssertEqual(room.readEvery(now: 6001), NetworkLobby.busyPoll, "saying something is talk too")
    }

    func testOnePersonsLinesCloseTogetherShareARun() {
        let lines = [
            line(1, fid: 7, time: 1000), line(2, fid: 7, time: 1100),
            line(3, fid: 8, time: 1200),
            line(4, fid: 7, time: 1300),
            line(5, fid: 7, time: 1300 + NetworkLobby.runGap + 1),
        ]
        XCTAssertEqual(NetworkLobby.runs(lines).map { $0.lines.map(\.id) }, [[1, 2], [3], [4], [5]],
                       "a run ends when someone else speaks, or after five quiet minutes")
        XCTAssertTrue(NetworkLobby.runs([]).isEmpty)
    }

    func testAgeSaysHowLongIsLeftNearTheEnd() {
        let said = line(1, time: 1000)
        XCTAssertEqual(NetworkLobby.age(said, now: 1010), "now")
        XCTAssertEqual(NetworkLobby.age(said, now: 1000 + 12 * 60), "12m")
        XCTAssertEqual(NetworkLobby.age(said, now: 1000 + 2 * 60 * 60 + 59 * 60), "2h")
        XCTAssertEqual(NetworkLobby.age(said, now: said.ends - 8 * 60), "8m left")
        XCTAssertEqual(NetworkLobby.opacity(said, now: said.ends - 8 * 60), 0.7)
        XCTAssertEqual(NetworkLobby.opacity(said, now: said.ends - 60), 0.4)
    }

    func testAReplyKeepsAQuoteOnlyAnHonestNetworkCouldSend() throws {
        let asked = line(3, text: "who's bringing chairs?")
        var answer = line(4, fid: 9, text: "I've got four")
        answer.reply = NetworkLobbyQuote(asked)
        var odd = line(5, fid: 9, text: "odd")
        odd.reply = NetworkLobbyQuote(id: 9, fid: 7, username: "quinn", text: "from the future")
        var long = line(6, fid: 9, text: "long")
        long.reply = NetworkLobbyQuote(id: 3, fid: 7, username: "quinn", text: String(repeating: "x", count: 281))
        let kept = NetworkLobby.kept(NetworkLobbyPage(lines: [asked, answer, odd, long], here: []))
        XCTAssertEqual(kept.lines.map(\.id), [3, 4, 5, 6], "a bad quote leaves the line")
        XCTAssertEqual(kept.lines[1].reply, NetworkLobbyQuote(id: 3, fid: 7, username: "quinn", text: "who's bringing chairs?"))
        XCTAssertNil(kept.lines[2].reply, "a line can only answer one before it")
        XCTAssertNil(kept.lines[3].reply)
        let decoded = try JSONDecoder().decode(NetworkLobbyLine.self, from: Data(#"{"id":1,"fid":7,"username":"quinn","time":1,"text":"hi","ends":2}"#.utf8))
        XCTAssertNil(decoded.reply, "a network from before replies sends none")
        let page = try JSONDecoder().decode(NetworkLobbyPage.self, from: Data(#"{"lines":[],"here":[]}"#.utf8))
        XCTAssertNil(page.typing, "nor typing")
    }

    func testAReplyGoesWithItsQuote() {
        let room = NetworkLobbyRoom()
        let asked = line(3, text: "who's bringing chairs?")
        room.say("I've got four", reply: NetworkLobbyQuote(asked), fid: 9, now: 1000)
        XCTAssertEqual(room.outgoing[0].reply?.id, 3, "it quotes the line while it goes")
    }

    func testWhosTypingGoesAtTheirEndOrWhenTheirLineComes() {
        let room = NetworkLobbyRoom()
        let quinn = NetworkLobbyTyping(fid: 7, username: "quinn", avatar: nil, until: 1003)
        let pat = NetworkLobbyTyping(fid: 8, username: "pat", avatar: nil, until: 1000 + 60)
        room.take(NetworkLobbyPage(lines: [], here: [], typing: [quinn, pat]), now: 1000)
        XCTAssertEqual(room.typing(now: 1001).map(\.fid), [7, 8])
        XCTAssertEqual(room.typing(now: 1003).map(\.fid), [8], "at the end the network sent")
        XCTAssertEqual(room.typing(now: 1000 + NetworkLobby.typingSeconds).map(\.fid), [], "and never long after the read, whatever it said")
        room.take(NetworkLobbyPage(lines: [], here: [], typing: [quinn, pat]), now: 1001)
        room.sent(UUID(), as: line(1, fid: 9, time: 1001, text: "mine"), now: 1001)
        XCTAssertEqual(room.typing(now: 1002).map(\.fid), [7, 8], "your own line's answer leaves them typing")
        room.take(NetworkLobbyPage(lines: [line(2, fid: 7, time: 1002, text: "done")], here: [], typing: [quinn, pat]), now: 1002)
        XCTAssertEqual(room.typing(now: 1003).map(\.fid), [8], "quinn's line came")
        room.take(NetworkLobbyPage(lines: [], here: [], typing: []), now: 1003)
        XCTAssertTrue(room.typing(now: 1003).isEmpty)
    }

    // MARK: Linger and talk

    func testAPageWithTalkAndAwayReadsAsTheNetworkSendsIt() throws {
        let json = #"""
        {"lines":[],"here":[{"fid":7,"username":"quinn"},{"fid":8,"username":"pat","away":true}],
         "talk":{"since":1766070000,"people":[{"fid":8,"username":"ola","avatar":null},{"fid":7,"username":"jun"}],
                 "line":{"fid":8,"username":"ola","text":"anyone around for the game tonight?"}}}
        """#
        let page = NetworkLobby.kept(try JSONDecoder().decode(NetworkLobbyPage.self, from: Data(json.utf8)))
        XCTAssertEqual(page.here.map(\.away), [nil, true])
        let talk = try XCTUnwrap(page.talk)
        XCTAssertEqual(talk.since, 1766070000)
        XCTAssertEqual(talk.people.map(\.username), ["ola", "jun"])
        XCTAssertEqual(talk.line, NetworkLobbyTalk.Line(fid: 8, username: "ola", text: "anyone around for the game tonight?"))
        let old = try JSONDecoder().decode(NetworkLobbyPage.self, from: Data(#"{"lines":[],"here":[{"fid":7,"username":"quinn"}]}"#.utf8))
        XCTAssertNil(old.talk, "a network from before sends no talk")
        XCTAssertNil(old.here[0].away, "nor away")
    }

    func testATalkOnlyAnHonestNetworkCouldSendIsKept() {
        let jun = NetworkLobbyPerson(fid: 7, username: "jun"), ola = NetworkLobbyPerson(fid: 8, username: "ola")
        let line = NetworkLobbyTalk.Line(fid: 8, username: "ola", text: "hi")
        func kept(_ talk: NetworkLobbyTalk) -> NetworkLobbyTalk? { NetworkLobby.kept(NetworkLobbyPage(lines: [], here: [], talk: talk)).talk }
        XCTAssertNotNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, jun], line: line)))
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [], line: line)), "no one talking")
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, jun, ola, jun], line: line)), "more than three")
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, NetworkLobbyPerson(fid: 9, username: String(repeating: "x", count: 65))], line: line)))
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, jun], line: .init(fid: 8, username: "ola", text: "two\nlines"))))
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, jun], line: .init(fid: 8, username: "ola", text: ""))))
        XCTAssertNil(kept(NetworkLobbyTalk(since: 1000, people: [ola, jun], line: .init(fid: 8, username: "", text: "hi"))))
        XCTAssertNil(kept(NetworkLobbyTalk(since: -1, people: [ola, jun], line: line)))
    }

    func testTheRoomKeepsTheLatestTalkAndLeavingClearsIt() {
        let room = NetworkLobbyRoom()
        let talk = NetworkLobbyTalk(since: 1000, people: [NetworkLobbyPerson(fid: 8, username: "ola"), NetworkLobbyPerson(fid: 7, username: "jun")],
                                    line: .init(fid: 8, username: "ola", text: "hi"))
        room.take(NetworkLobbyPage(lines: [], here: [], talk: talk), now: 1000)
        XCTAssertEqual(room.talk, talk)
        room.take(NetworkLobbyPage(lines: [], here: []), now: 1030)
        XCTAssertNil(room.talk, "each read says what's going on now")
        room.take(NetworkLobbyPage(lines: [], here: [], talk: talk), now: 1060)
        room.leaveScreen()
        XCTAssertNil(room.talk)
    }

    func testTheBarsFacesKeepTheirPlaces() {
        let you = NetworkLobbyPerson(fid: 9, username: "frank")
        let quinn = NetworkLobbyPerson(fid: 7, username: "quinn")
        let pat = NetworkLobbyPerson(fid: 8, username: "pat", away: true)
        let ola = NetworkLobbyPerson(fid: 12, username: "ola")
        let home = { NetworkLobby.barFaces($0, you: 9, withYou: false).map(\.fid) }
        let room = { NetworkLobby.barFaces($0, you: 9, withYou: true).map(\.fid) }
        XCTAssertEqual(home([ola, you, quinn, pat]), [7, 12, 8], "by member number, pat after them, who left a few minutes ago")
        XCTAssertEqual(home([quinn, ola, you, pat]), [7, 12, 8], "whoever the network heard from last, nobody moves")
        XCTAssertEqual(room([you, ola, quinn, pat]), [7, 12, 8, 9], "in the room, you too, last")
        XCTAssertEqual(room([you]), [9], "alone there, your own face")
        XCTAssertEqual(home([you]), [], "just you, a minute after leaving: Home's title is back")
        XCTAssertEqual(NetworkLobby.othersHere([you, quinn, pat], you: 9).map(\.fid), [7, 8], "away people still count as in for Chat's dot")
    }

    // MARK: The banner (NetworkLobbyTalkAlert)

    private let talk = NetworkLobbyTalk(since: 5000, people: [NetworkLobbyPerson(fid: 8, username: "ola"), NetworkLobbyPerson(fid: 7, username: "jun")],
                                        line: .init(fid: 8, username: "ola", text: "anyone around?"))

    private func alert(_ talk: NetworkLobbyTalk?, you: UInt64 = 9, onScreen: Bool = false, now: TimeInterval = 100_000,
                       last: NetworkLobbyTalkAlert.Shown? = nil) -> NetworkLobbyTalkAlert {
        NetworkLobbyTalkAlert(talk: talk, you: you, lobbyOnScreen: onScreen, now: Date(timeIntervalSince1970: now), last: last)
    }

    func testTheBannerShowsForAConversationYoureNotIn() {
        XCTAssertTrue(alert(talk).shows, "none shown yet")
        XCTAssertFalse(alert(nil).shows, "no conversation")
        XCTAssertFalse(alert(talk, you: 7).shows, "you're one of the people talking")
    }

    func testTheBannerNeverShowsWithTheLobbyOnScreen() {
        XCTAssertFalse(alert(talk, onScreen: true).shows)
    }

    func testTheBannerShowsOnceAConversation() {
        let last = NetworkLobbyTalkAlert.Shown(since: 5000, at: 100_000 - 2 * 60 * 60)
        XCTAssertFalse(alert(talk, last: last).shows, "this conversation already had its banner")
        let older = NetworkLobbyTalkAlert.Shown(since: 4000, at: 100_000 - 2 * 60 * 60)
        XCTAssertTrue(alert(talk, last: older).shows, "a newer conversation")
    }

    func testTheBannerShowsAtMostOnceAnHour() {
        let recent = NetworkLobbyTalkAlert.Shown(since: 4000, at: 100_000 - 59 * 60)
        XCTAssertFalse(alert(talk, last: recent).shows, "a newer conversation, but within the hour")
        let hourAgo = NetworkLobbyTalkAlert.Shown(since: 4000, at: 100_000 - 60 * 60)
        XCTAssertTrue(alert(talk, last: hourAgo).shows)
    }

    func testTheLastBannerIsKeptForEachNetwork() throws {
        let suite = "NetworkLobbyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(NetworkLobbyTalkAlert.lastShown("pine.example", defaults: defaults))
        let shown = try XCTUnwrap(alert(talk).shown)
        XCTAssertEqual(shown, NetworkLobbyTalkAlert.Shown(since: 5000, at: 100_000))
        NetworkLobbyTalkAlert.keep(shown, for: "pine.example", defaults: defaults)
        NetworkLobbyTalkAlert.keep(.init(since: 10, at: 20), for: "cabin.example", defaults: defaults)
        XCTAssertEqual(NetworkLobbyTalkAlert.lastShown("pine.example", defaults: defaults), shown)
        XCTAssertEqual(NetworkLobbyTalkAlert.lastShown("cabin.example", defaults: defaults), .init(since: 10, at: 20))
    }

    func testTheTypingLineNamesWhosTyping() {
        let people = ["quinn", "pat", "frank"].enumerated().map { NetworkLobbyPerson(fid: UInt64($0.offset), username: $0.element, avatar: nil) }
        XCTAssertEqual(NetworkLobby.typingLine(Array(people.prefix(1))), "quinn is typing")
        XCTAssertEqual(NetworkLobby.typingLine(Array(people.prefix(2))), "quinn and pat are typing")
        XCTAssertEqual(NetworkLobby.typingLine(people), "quinn and 2 others are typing")
    }
}
