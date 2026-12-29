import CryptoKit
import XCTest
@testable import Fatline

/// What the notification extension shows and where a tap goes: the network's saved name and the
/// app's words, the fallback for anything that doesn't open, and the table of taps.
final class PushDeliveryTests: XCTestCase {
    private let key = SymmetricKey(data: Data((0..<32).map { UInt8($0) }))
    private let root = "0x" + String(repeating: "a", count: 40)
    private let reply = "0x" + String(repeating: "b", count: 40)

    private var target: PushTarget {
        PushTarget(host: "pine.example", name: "Pine Street", relay: "https://push.example.net",
                   handle: PushHandle(handle: String(repeating: "h", count: 22), secret: String(repeating: "s", count: 43)),
                   key: key.withUnsafeBytes { Data($0) }, choices: PushChoices())
    }

    /// Seals as the network does.
    private func seal(_ fields: String, key: SymmetricKey? = nil) throws -> String {
        let box = try AES.GCM.seal(Data("{\"v\":1,\(fields)}".utf8), using: key ?? self.key)
        return try XCTUnwrap(box.combined).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func deliver(_ fields: String, handle: String? = nil, key: SymmetricKey? = nil) throws -> PushDelivery {
        let info: [AnyHashable: Any] = ["aps": ["alert": ["title": "Fatline"]], "h": handle ?? target.handle.handle,
                                        "s": try seal(fields, key: key)]
        return PushDelivery.make(userInfo: info, targets: [target])
    }

    func testAReplyShowsWhoTheSavedNameAndTheAppsWords() throws {
        let delivery = try deliver(#""kind":"reply","fid":4,"username":"helen","text":"Count me in","post":"\#(reply)","thread":"\#(root)""#)
        XCTAssertEqual(delivery.title, "helen")
        XCTAssertEqual(delivery.subtitle, "Pine Street")
        XCTAssertEqual(delivery.body, "Replied: Count me in")
        XCTAssertEqual(delivery.person, PushPerson(id: "pine.example/4", host: "pine.example", name: "helen", isFeedback: false, face: nil, conversation: "pine.example/\(root)"))
        XCTAssertEqual(delivery.person?.initials, "HE")
        XCTAssertNil(delivery.picture)
        XCTAssertEqual(delivery.thread, "pine.example", "Stacked by network")
        XCTAssertTrue(delivery.countsOnBadge)
        XCTAssertEqual(delivery.tap?.target, .thread(root, lit: reply), "The post, with the reply lit")
    }

    func testTheFaceAndThePictureComeFromTheSavedNetwork() throws {
        let signed = "e=1795900000&s=" + String(repeating: "s", count: 43), id = String(repeating: "a", count: 22)
        let delivery = try deliver(#""kind":"reply","fid":4,"username":"helen","text":"","pictures":1,"post":"\#(reply)","thread":"\#(root)","face":"/media/\#(id)/thumb?\#(signed)","picture":"/media/\#(id)/display?\#(signed)""#)
        XCTAssertEqual(delivery.body, "Replied with a picture")
        XCTAssertEqual(delivery.person?.face, URL(string: "https://pine.example/media/\(id)/thumb?\(signed)"))
        XCTAssertEqual(delivery.picture, URL(string: "https://pine.example/media/\(id)/display?\(signed)"))
        // A link that names another server is dropped: the note shows initials and the words alone.
        let elsewhere = try deliver(#""kind":"reply","fid":4,"username":"helen","text":"","pictures":1,"face":"https://evil.example/media/\#(id)/thumb?\#(signed)","picture":"//evil.example/a.png""#)
        XCTAssertNotNil(elsewhere.person)
        XCTAssertNil(elsewhere.person?.face)
        XCTAssertNil(elsewhere.picture)
        XCTAssertEqual(try deliver(#""kind":"reply","fid":0,"text":"Live""#).person?.isFeedback, true)
    }

    func testAnHoursPostsAreOneLineAndOpenTheFeed() throws {
        let delivery = try deliver(#""kind":"post","fid":4,"username":"mika","text":"Hike?","post":"\#(root)","thread":"\#(root)","count":3,"usernames":["mika","sana","dave"]"#)
        XCTAssertEqual(delivery.title, "Pine Street")
        XCTAssertEqual(delivery.subtitle, "")
        XCTAssertEqual(delivery.body, "3 new posts from mika, sana, and dave")
        XCTAssertNil(delivery.person, "Several people: the app's icon")
        XCTAssertFalse(delivery.countsOnBadge, "New posts aren't on the badge")
        XCTAssertEqual(delivery.tap?.target, .feed)
    }

    func testOneNewPostOpensThePost() throws {
        let delivery = try deliver(#""kind":"post","fid":4,"username":"mika","text":"Hike?","post":"\#(root)","thread":"\#(root)""#)
        XCTAssertEqual(delivery.tap?.target, .thread(root, lit: nil))
    }

    func testEachOtherKindGoesWhereThePlanSays() throws {
        XCTAssertEqual(try deliver(#""kind":"mention","fid":4,"username":"sana","text":"hi","post":"\#(root)","thread":"\#(root)""#).tap?.target,
                       .thread(root, lit: nil), "A mention in a post: the post")
        XCTAssertEqual(try deliver(#""kind":"mention","fid":4,"username":"sana","text":"hi","post":"\#(reply)","thread":"\#(root)""#).tap?.target,
                       .thread(root, lit: reply), "A mention in a reply: the post, with the reply lit")
        XCTAssertEqual(try deliver(#""kind":"reply","fid":4,"username":"helen","text":"hi","post":null,"thread":null"#).tap?.target,
                       .activity, "A reply with no post: Activity")
        XCTAssertEqual(try deliver(#""kind":"approved","fid":3,"username":"ada","text":"","pictures":0"#).tap?.target, .feed)
        XCTAssertEqual(try deliver(#""kind":"request","fid":5,"username":"dave","text":"","pictures":0"#).tap?.target, .manage)
        XCTAssertEqual(try deliver(#""kind":"joined","fid":7,"username":"sam","text":"","pictures":0"#).tap?.target, .feed)
        XCTAssertEqual(try deliver(#""kind":"report","fid":6,"username":"erin","text":"spam","post":"\#(root)","thread":"\#(root)""#).tap?.target, .manage)
        XCTAssertFalse(try deliver(#""kind":"approved","fid":3,"username":"ada","text":"","pictures":0"#).countsOnBadge)
    }

    func testAConversationInTheLobbyOpensTheLobby() throws {
        let delivery = try deliver(#""kind":"lobby","fid":8,"username":"ola","text":"anyone around?","usernames":["jun","ola"],"post":null,"thread":null"#)
        XCTAssertEqual(delivery.title, "jun and ola are talking")
        XCTAssertEqual(delivery.subtitle, "")
        XCTAssertEqual(delivery.body, "Pine Street’s Lobby: “anyone around?”")
        XCTAssertNil(delivery.person, "the app's icon, not one face")
        XCTAssertFalse(delivery.countsOnBadge)
        XCTAssertEqual(delivery.tap?.kind, .lobby)
        XCTAssertEqual(delivery.tap?.target, .lobby)
        XCTAssertEqual(delivery.tap.flatMap { PushTap(userInfo: $0.userInfo) }, delivery.tap, "the tap reads back")
    }

    func testANewDeviceNamesTheNetworkAndSaysWhatToDo() throws {
        let delivery = try deliver(#""kind":"device","fid":3,"username":"ada","text":"","pictures":0,"post":null,"thread":null"#)
        XCTAssertEqual(delivery.title, "Pine Street")
        XCTAssertEqual(delivery.body, "A new device signed in as you. Not you? Tell whoever runs this network.")
        XCTAssertNil(delivery.person, "not from you")
        XCTAssertFalse(delivery.countsOnBadge)
        XCTAssertEqual(delivery.tap?.target, .feed)
        XCTAssertEqual(delivery.tap.flatMap { PushTap(userInfo: $0.userInfo) }, delivery.tap)
    }

    func testANetworkThisDeviceLeftOpensNothing() throws {
        var left = target
        left.gone = true
        let sealed = try seal(#""kind":"reply","fid":4,"username":"helen","text":"hi""#)
        XCTAssertEqual(PushDelivery.make(userInfo: ["h": left.handle.handle, "s": sealed], targets: [left]), .fallback)
    }

    func testAnythingThatDoesntOpenShowsTheFallback() throws {
        let fields = #""kind":"reply","fid":4,"username":"helen","text":"hi""#
        XCTAssertEqual(try deliver(fields, handle: String(repeating: "x", count: 22)), .fallback, "A handle this phone doesn't have")
        XCTAssertEqual(try deliver(fields, key: SymmetricKey(size: .bits256)), .fallback, "Another key")
        XCTAssertEqual(PushDelivery.make(userInfo: ["h": target.handle.handle], targets: [target]), .fallback, "No note")
        XCTAssertEqual(PushDelivery.make(userInfo: ["h": target.handle.handle, "s": try seal(fields)], targets: []), .fallback,
                       "Locked since the phone started, so no keys")
        XCTAssertEqual(PushDelivery.fallback.title, "Fatline")
        XCTAssertEqual(PushDelivery.fallback.body, "Something new in a network.")
        XCTAssertNil(PushDelivery.fallback.tap)
    }

    func testATapReadsBackWhatTheExtensionWrote() throws {
        let tap = PushTap(host: "pine.example", kind: .reply, post: reply, thread: root, count: 1)
        XCTAssertEqual(PushTap(userInfo: tap.userInfo), tap)
    }

    func testATapIgnoresWhatTheExtensionDidntWrite() {
        XCTAssertNil(PushTap(userInfo: ["h": "handle", "s": "sealed"]), "The relay's payload alone opens nothing")
        XCTAssertNil(PushTap(userInfo: [PushTap.key: ["host": "pine.example", "kind": "like"]]))
        let odd = PushTap(userInfo: [PushTap.key: ["host": "pine.example", "kind": "reply", "post": "../admin", "thread": root.uppercased()]])
        XCTAssertNil(odd?.post, "Only real hashes")
        XCTAssertNil(odd?.thread)
        XCTAssertEqual(odd?.target, .activity)
    }

    /// Notification Center as it might stand: two replies and a mention in Pine Street, a reply in Cabin,
    /// an hour's posts, one post, and a note that didn't open.
    private var waiting: [PushTap?] {
        let other = "0x" + String(repeating: "c", count: 40)
        return [
            PushTap(host: "pine.example", kind: .reply, post: reply, thread: root, count: 1),
            PushTap(host: "pine.example", kind: .reply, post: other, thread: root, count: 1),
            PushTap(host: "pine.example", kind: .mention, post: other, thread: other, count: 1),
            PushTap(host: "cabin.example", kind: .reply, post: reply, thread: root, count: 1),
            PushTap(host: "pine.example", kind: .post, post: root, thread: root, count: 3),
            PushTap(host: "pine.example", kind: .post, post: root, thread: root, count: 1),
            nil,
        ]
    }

    private func left(after read: PushBadge.Read) -> Int {
        PushBadge.count(waiting.filter { !PushBadge.isRead($0, by: read) })
    }

    func testTheBadgeCountsTheRepliesAndMentionsWaiting() {
        XCTAssertEqual(PushBadge.count(waiting), 4, "Posts and a note that didn't open don't count")
    }

    func testReadingTakesNotificationsOffTheBadge() {
        XCTAssertEqual(left(after: .activity("pine.example")), 1, "Pine Street's Activity read its three; Cabin's reply waits")
        XCTAssertEqual(left(after: .thread(host: "pine.example", hash: root)), 2, "The post with both replies was opened")
        XCTAssertEqual(left(after: .thread(host: "cabin.example", hash: root)), 3, "The same hash in another network is another post")
        XCTAssertEqual(left(after: .posts("pine.example")), 4, "A feed on screen reads posts, not replies")
        XCTAssertEqual(left(after: .network("pine.example")), 1)
    }

    func testAThreadOnScreenReadsWhatATapWouldOpenItWith() {
        let read = PushBadge.Read.thread(host: "pine.example", hash: root)
        let one = PushTap(host: "pine.example", kind: .post, post: root, thread: root, count: 1)
        let hour = PushTap(host: "pine.example", kind: .post, post: root, thread: root, count: 3)
        let gone = PushTap(host: "pine.example", kind: .reply, post: reply, thread: nil, count: 1)
        XCTAssertTrue(PushBadge.isRead(one, by: read), "One new post opens that post")
        XCTAssertFalse(PushBadge.isRead(hour, by: read), "An hour's posts open the feed")
        XCTAssertFalse(PushBadge.isRead(gone, by: read), "A reply without its post opens Activity")
        XCTAssertFalse(PushBadge.isRead(nil, by: .network("pine.example")))
    }

    func testARepliesTimeRidesOnItsTapForActivityReadElsewhere() throws {
        let delivery = try deliver(#""kind":"reply","fid":4,"username":"helen","text":"Yes","post":"\#(reply)","thread":"\#(root)","time":1796000000"#)
        XCTAssertEqual(delivery.tap?.time, 1_796_000_000)
        XCTAssertEqual(PushTap(userInfo: try XCTUnwrap(delivery.tap).userInfo)?.time, 1_796_000_000, "Written into the notification, read back from it")
        XCTAssertNil(try deliver(#""kind":"post","fid":4,"username":"mika","text":"Hike?","post":"\#(root)","thread":"\#(root)","time":1796000000"#).tap?.time,
                     "Only replies and mentions carry it")
        XCTAssertNil(try deliver(#""kind":"mention","fid":4,"username":"helen","text":"Hi","post":"\#(reply)","thread":"\#(root)""#).tap?.time,
                     "A network from before it sends none")
    }

    func testAQuietSeenNoteSaysWhichNetworkAndHowFarAndNeverShows() throws {
        let fields = #""kind":"seen","fid":4,"username":"","text":"","pictures":0,"post":null,"thread":null,"time":1796000000"#
        let info: [AnyHashable: Any] = ["aps": ["content-available": 1], "h": target.handle.handle, "s": try seal(fields)]
        XCTAssertEqual(PushSeen.make(userInfo: info, targets: [target]), PushSeen(host: "pine.example", time: 1_796_000_000))
        XCTAssertEqual(PushDelivery.make(userInfo: info, targets: [target]), .fallback, "Were it ever shown, it says no more than the fallback")
        XCTAssertNil(PushSeen.make(userInfo: info, targets: []), "A handle this device doesn't have")
        let wrongKey = SymmetricKey(data: Data(repeating: 9, count: 32))
        XCTAssertNil(PushSeen.make(userInfo: ["h": target.handle.handle, "s": try seal(fields, key: wrongKey)], targets: [target]))
        let reply = ["h": target.handle.handle, "s": try seal(#""kind":"reply","fid":4,"username":"helen","text":"Yes","time":1796000000"#)]
        XCTAssertNil(PushSeen.make(userInfo: reply, targets: [target]), "Only a seen note")
        XCTAssertNil(PushSeen.make(userInfo: ["h": target.handle.handle, "s": try seal(#""kind":"seen","fid":4"#)], targets: [target]), "Without a time")
    }

    func testActivityReadElsewhereTakesItsNetworksRepliesAndMentionsUpToItsTime() {
        let read = PushBadge.Read.activityUpTo(host: "pine.example", time: 1_000)
        let at = { (kind: PushNote.Kind, time: Int64?) in PushTap(host: "pine.example", kind: kind, post: self.reply, thread: self.root, count: 1, time: time) }
        XCTAssertTrue(PushBadge.isRead(at(.reply, 1_000), by: read))
        XCTAssertTrue(PushBadge.isRead(at(.mention, 900), by: read))
        XCTAssertFalse(PushBadge.isRead(at(.reply, 1_001), by: read), "Newer than what was read")
        XCTAssertFalse(PushBadge.isRead(at(.post, 900), by: read), "New posts aren't Activity's")
        let cabin = PushTap(host: "cabin.example", kind: .reply, post: reply, thread: root, count: 1, time: 900)
        XCTAssertFalse(PushBadge.isRead(cabin, by: read), "Another network's")
        // One from before notes carried their time goes by when it came, a few seconds after its post.
        let untimed = at(.reply, nil)
        XCTAssertTrue(PushBadge.isRead(untimed, by: read, delivered: Date(timeIntervalSince1970: 1_000 + 30)))
        XCTAssertFalse(PushBadge.isRead(untimed, by: read, delivered: Date(timeIntervalSince1970: 1_000 + 31)))
        XCTAssertFalse(PushBadge.isRead(untimed, by: read), "Without either, it stays")
    }

    func testSeenByHostClearsEveryNetworksReadNotificationsAndLeavesNewerOnes() {
        let pineOld = PushTap(host: "pine.example", kind: .reply, post: reply, thread: root, count: 1, time: 900)
        let pineNew = PushTap(host: "pine.example", kind: .mention, post: reply, thread: root, count: 1, time: 1_050)
        let pinePost = PushTap(host: "pine.example", kind: .post, post: root, thread: root, count: 1, time: 900)
        let cabinOld = PushTap(host: "cabin.example", kind: .reply, post: reply, thread: root, count: 1, time: 500)
        let cabinUntimed = PushTap(host: "cabin.example", kind: .reply, post: reply, thread: root, count: 1, time: nil)
        let otherHost = PushTap(host: "oak.example", kind: .reply, post: reply, thread: root, count: 1, time: 100)
        let read = PushBadge.Read.seen(["pine.example": 1_000, "cabin.example": 600])
        XCTAssertTrue(PushBadge.isRead(pineOld, by: read))
        XCTAssertFalse(PushBadge.isRead(pineNew, by: read), "Newer than what was seen stays on the badge")
        XCTAssertFalse(PushBadge.isRead(pinePost, by: read), "New posts aren't Activity's")
        XCTAssertTrue(PushBadge.isRead(cabinOld, by: read), "Second network's read replies clear too")
        XCTAssertTrue(PushBadge.isRead(cabinUntimed, by: read, delivered: Date(timeIntervalSince1970: 620)),
                      "Untimed notifications clear within delivery leeway")
        XCTAssertFalse(PushBadge.isRead(otherHost, by: read), "A network not in seen stays")
        let delivered: [(PushTap?, Date)] = [
            (pineOld, Date(timeIntervalSince1970: 905)),
            (pineNew, Date(timeIntervalSince1970: 1_055)),
            (cabinOld, Date(timeIntervalSince1970: 505)),
            (cabinUntimed, Date(timeIntervalSince1970: 620)),
        ]
        let remaining = delivered.filter { !PushBadge.isRead($0.0, by: read, delivered: $0.1) }.map(\.0)
        XCTAssertEqual(PushBadge.count(remaining), 1, "Only the one unread reply remains on the badge")
    }

    func testChoicesKeptBeforeLobbyAlertsReadAsOff() throws {
        let kept = try JSONDecoder().decode(PushChoices.self, from: Data(#"{"level":"replies","requests":false,"reports":true}"#.utf8))
        XCTAssertEqual(kept, PushChoices(level: .replies, requests: false, reports: true, lobby: false))
        let chosen = PushChoices(level: .digest, lobby: true)
        XCTAssertEqual(try JSONDecoder().decode(PushChoices.self, from: JSONEncoder().encode(chosen)), chosen)
        XCTAssertFalse(PushChoices().lobby, "off until the member turns it on")
        let target = try JSONDecoder().decode(PushTarget.self, from: Data(#"""
            {"host":"pine.example","name":"Pine Street","relay":"https://push.example.net","handle":{"handle":"h","secret":"s"},
             "key":"AAAA","choices":{"level":"all","requests":true,"reports":true}}
            """#.utf8))
        XCTAssertFalse(target.choices.lobby, "a target the extension kept before reads too")
    }

    func testLobbyAlertsAloneAreSomethingToHear() {
        XCTAssertTrue(PushChoices(level: .off, lobby: true).hearsAnything(admin: false))
        XCTAssertFalse(PushChoices(level: .off, requests: false, reports: false, lobby: false).hearsAnything(admin: true))
    }

    func testOffHearsNothingUnlessAnAdminKeepsRequestsOrReports() {
        XCTAssertTrue(PushChoices().hearsAnything(admin: false))
        XCTAssertFalse(PushChoices(level: .off).hearsAnything(admin: false))
        XCTAssertTrue(PushChoices(level: .off).hearsAnything(admin: true))
        XCTAssertTrue(PushChoices(level: .off, requests: false).hearsAnything(admin: true))
        XCTAssertFalse(PushChoices(level: .off, requests: false, reports: false).hearsAnything(admin: true))
    }

    func testPushPictureCacheCanonicalizesMediaSignatures() {
        let signed1 = URL(string: "https://social.example.com/media/abc/display?e=1000&s=sig1")!
        let signed2 = URL(string: "https://social.example.com/media/abc/display?e=2000&s=sig2")!
        let external = URL(string: "https://pbs.twimg.com/media/X?name=small")!
        XCTAssertEqual(PushPictureCache.canonical(signed1), PushPictureCache.canonical(signed2))
        XCTAssertEqual(PushPictureCache.canonical(signed1).absoluteString, "https://social.example.com/media/abc/display")
        XCTAssertEqual(PushPictureCache.canonical(external), external, "Non-e/s queries stay intact")
    }
}
