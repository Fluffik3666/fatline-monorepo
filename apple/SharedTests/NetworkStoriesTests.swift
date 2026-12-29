import CryptoKit
import XCTest
@testable import Fatline

/// Stories: what the app reads from a network that takes them, the row's
/// order, and that a story is signed as one and can't be passed off as a post, or a post as one.
final class NetworkStoriesTests: XCTestCase {
    private static let host = "pine.example"
    private static let you = #"{"fid":3,"username":"ada","displayName":"Ada","bio":"","role":"member","joined":1,"muted":false}"#
    private let now: Int64 = 1_794_400_000

    private func client(_ server: FakeNetwork) -> NetworkClient {
        let membership = NetworkMembership.testMember(Self.host)
        return NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero, answers: NetworkAnswers())
    }

    private func storyJSON(_ hash: String, fid: Int, time: Int64, text: String = "Tables are up.", seen: Bool = false,
                           story: Bool = true, views: Int? = nil) -> String {
        let extra = views.map { #","views":\#($0)"# } ?? ""
        return #"{"hash":"\#(hash)","fid":\#(fid),"time":\#(time),"parent":null,"parentFid":null,"root":null,"replies":0,"text":"\#(text)","mentions":[],"embeds":[],"likes":0,"liked":false,"deleted":false,"story":\#(story),"seen":\#(seen)\#(extra)}"#
    }

    private func person(_ fid: UInt64, newest: Int64, seen: [Bool]) -> NetworkStoryPerson {
        NetworkStoryPerson(fid: fid, username: "m\(fid)", stories: seen.enumerated().map { at, watched in
            var story = NetworkPost(hash: "0x\(fid)\(at)", fid: fid, time: newest - Int64(seen.count - 1 - at) * 60, text: "Hi",
                                    mentions: [], parent: nil, embeds: [], replies: 0, likes: 0, liked: false, deleted: false)
            story.story = true
            story.seen = watched
            return story
        })
    }

    // MARK: Reading

    func testTheNetworkSaysWhetherItTakesStories() throws {
        let on = try JSONDecoder().decode(NetworkInfo.self, from: Data(#"{"name":"Stories","stories":true,"you":\#(Self.you)}"#.utf8))
        XCTAssertEqual(on.stories, true)
        let off = try JSONDecoder().decode(NetworkInfo.self, from: Data(#"{"name":"Pine Street","you":\#(Self.you)}"#.utf8))
        XCTAssertNil(off.stories, "every other network leaves it out")
    }

    func testStoriesAreReadByPersonAndAnUnchangedReadComesFromTheKeptCopy() async throws {
        let body = #"{"people":[{"fid":3,"username":"ada","avatar":null,"stories":[\#(storyJSON("0xa", fid: 3, time: now, seen: true, views: 2))]},{"fid":7,"username":"helen","avatar":"https://pine.example/media/h/thumb","stories":[\#(storyJSON("0xb", fid: 7, time: now - 60)),\#(storyJSON("0xc", fid: 7, time: now, text: "Bring a bag."))]}]}"#
        let server = FakeNetwork([.init(body: body, etag: "\"s1\""), .init(status: 304)])
        let client = client(server)
        let people = try await client.stories()
        XCTAssertEqual(server.sent.first?.url?.absoluteString, "https://pine.example/api/v1/stories")
        XCTAssertEqual(people.map(\.fid), [3, 7])
        XCTAssertEqual(people[0].stories.first?.views, 2)
        XCTAssertEqual(people[1].stories.map(\.text), ["Tables are up.", "Bring a bag."])
        XCTAssertTrue(people[1].stories.allSatisfy { $0.isStory && !$0.isSeen })
        XCTAssertEqual(people[1].avatar, "https://pine.example/media/h/thumb")

        let again = try await client.stories()
        XCTAssertEqual(server.sent[1].value(forHTTPHeaderField: "if-none-match"), "\"s1\"")
        XCTAssertEqual(again, people)
    }

    func testAPersonsPostsThatArentStoriesOrArentTheirsAreLeftOut() async throws {
        let body = #"{"people":[{"fid":7,"username":"helen","stories":[\#(storyJSON("0xb", fid: 7, time: now, story: false)),\#(storyJSON("0xc", fid: 8, time: now)),\#(storyJSON("0xd", fid: 7, time: now))]},{"fid":9,"username":"theo","stories":[\#(storyJSON("0xe", fid: 9, time: now, story: false))]}]}"#
        let reader = client(FakeNetwork([.init(body: body, etag: "stories"), .init(status: 304)]))
        let people = try await reader.stories()
        let cached = try await reader.storiesTagged()
        XCTAssertTrue(cached.unchanged)
        XCTAssertEqual(cached.value, people)
        XCTAssertEqual(people.map(\.fid), [7], "someone left with none is dropped")
        XCTAssertEqual(people.first?.stories.map(\.hash), ["0xd"])
    }

    func testWatchingAndWhoWatched() async throws {
        let views = #"{"viewers":[{"fid":7,"username":"helen","avatar":null,"time":1794400100,"liked":true},{"fid":8,"username":"theo","time":1794400050,"liked":false}],"count":2}"#
        let server = FakeNetwork([(204, ""), (200, views)])
        let client = client(server)
        try await client.markSeen("0xabc")
        XCTAssertEqual(server.sent[0].httpMethod, "POST")
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/stories/0xabc/seen")
        let read = try await client.views(of: "0xabc")
        XCTAssertEqual(server.sent[1].url?.path(), "/api/v1/stories/0xabc/views")
        XCTAssertEqual(read.count, 2)
        XCTAssertEqual(read.viewers.map(\.username), ["helen", "theo"])
        XCTAssertEqual(read.viewers.map(\.liked), [true, false])
    }

    // MARK: The row

    func testTheRowIsYouThenUnseenByNewestThenSeen() {
        let people = [
            person(5, newest: now - 300, seen: [true]),
            person(6, newest: now - 100, seen: [true, false]),
            person(3, newest: now - 500, seen: [true]),
            person(7, newest: now - 50, seen: [true]),
            person(8, newest: now - 200, seen: [false]),
        ]
        XCTAssertEqual(NetworkStories.ordered(people, you: 3).map(\.fid), [3, 6, 8, 7, 5])
        XCTAssertEqual(NetworkStories.ordered(people, you: 4).map(\.fid), [6, 8, 7, 5, 3], "with none of yours, nobody comes first")
    }

    func testWatchingHereMovesSomeoneAmongTheSeenBeforeTheNetworkSays() {
        let people = [person(6, newest: now - 100, seen: [false]), person(7, newest: now - 50, seen: [true])]
        XCTAssertEqual(NetworkStories.ordered(people, you: 3).map(\.fid), [6, 7])
        let watched = NetworkStories.ordered(people, you: 3, seen: ["0x60"])
        XCTAssertEqual(watched.map(\.fid), [7, 6])
        XCTAssertTrue(watched[1].stories[0].isSeen)
    }

    func testWatchingStartsAtTheFirstStoryYouHaventSeen() {
        XCTAssertEqual(NetworkStories.start(of: person(6, newest: now, seen: [true, true, false, false])), 2)
        XCTAssertEqual(NetworkStories.start(of: person(6, newest: now, seen: [true, true])), 0, "all seen: from the first")
    }

    func testWatchingUnseenStoriesStopsBeforeAlreadySeenPeople() {
        let row = NetworkStories.ordered([
            person(3, newest: now - 500, seen: [false]),
            person(5, newest: now - 300, seen: [true]),
            person(6, newest: now - 100, seen: [true, false]),
            person(7, newest: now - 50, seen: [true]),
            person(8, newest: now - 200, seen: [false]),
        ], you: 3)
        // Row order: [3 (you), 6 (unseen), 8 (unseen), 7 (seen), 5 (seen)].
        XCTAssertEqual(row.map(\.fid), [3, 6, 8, 7, 5])

        // Tapping an unseen person plays only unseen others, then closes instead of replaying seen ones.
        let unseen = NetworkStories.watching(6, in: row, you: 3)
        XCTAssertEqual(unseen.map(\.fid), [6, 8])
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: unseen), .person(1, story: 0))
        XCTAssertEqual(StorySwipe.landing(next: true, from: 1, in: unseen), .close, "after the last unseen person, return to feed")

        // Tapping the second unseen person also stops after them without replaying seen ones.
        XCTAssertEqual(NetworkStories.watching(8, in: row, you: 3).map(\.fid), [6, 8])

        // Explicitly tapping an already-seen person opens just their stories from the start, then closes.
        let seen = NetworkStories.watching(7, in: row, you: 3)
        XCTAssertEqual(seen.map(\.fid), [7])
        XCTAssertEqual(NetworkStories.start(of: seen[0]), 0)
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: seen), .close)

        // Your own story plays alone even when unseen.
        XCTAssertEqual(NetworkStories.watching(3, in: row, you: 3).map(\.fid), [3])

        // Someone not in the row returns empty.
        XCTAssertTrue(NetworkStories.watching(99, in: row, you: 3).isEmpty)
    }

    func testYourStoriesLightUntilYouWatchThemHere() {
        // The network sends your own as seen; here they're new until watched on this iPhone.
        let people = [person(3, newest: now, seen: [true, true, true]), person(7, newest: now, seen: [true])]
        let marked = NetworkStories.markingYours(people, you: 3, watched: ["0x30", "0x31"])
        XCTAssertEqual(marked[0].stories.map(\.isSeen), [true, true, false], "the one you just shared is new")
        XCTAssertTrue(marked[0].hasUnseen, "so your ring lights")
        XCTAssertEqual(NetworkStories.start(of: marked[0]), 2, "and opens on it, not your oldest")
        XCTAssertEqual(marked[1], people[1], "nobody else's change")
        let all = NetworkStories.markingYours(people, you: 3, watched: ["0x30", "0x31", "0x32"])
        XCTAssertFalse(all[0].hasUnseen, "watched them all: a hairline again")
        XCTAssertEqual(NetworkStories.markingYours(people, you: nil, watched: []), people, "signed out: as the network sent them")
    }

    func testYourWatchedStoriesAreKeptWhileTheyreLive() {
        let watched = ["0xa": now - NetworkStories.lifetime + 60, "0xb": now - NetworkStories.lifetime]
        XCTAssertEqual(NetworkStories.keptWatched(watched, at: now), ["0xa": now - NetworkStories.lifetime + 60])
    }

    func testAStoryEnds24HoursAfterItsTime() {
        let people = [person(6, newest: now, seen: [false, false]), person(7, newest: now - NetworkStories.lifetime, seen: [false])]
        let live = NetworkStories.live(people, at: now + 30)
        XCTAssertEqual(live.map(\.fid), [6], "someone whose stories all ended leaves the row")
        XCTAssertEqual(live[0].stories.count, 2)
        XCTAssertEqual(NetworkStories.live(people, at: now + NetworkStories.lifetime - 30)[0].stories.count, 1)
    }

    func testAStorysTextIsOneLineOf140Characters() {
        XCTAssertEqual(NetworkStories.text("  Bring a bag.  "), "Bring a bag.")
        XCTAssertNil(NetworkStories.text("Two\nlines"))
        XCTAssertNotNil(NetworkStories.text(String(repeating: "é", count: 140)))
        XCTAssertNil(NetworkStories.text(String(repeating: "a", count: 141)))
    }

    // MARK: Signing

    func testAStoryIsSignedAsOneAndChecksOut() throws {
        let key = Curve25519.Signing.PrivateKey()
        let image = "https://\(Self.host)/m/Ab9_-x"
        let message = try NetworkMessages.story(fid: 3, text: "Tables are up.", image: image, key: key,
                                                date: Date(timeIntervalSince1970: TimeInterval(now)))
        let signed = try XCTUnwrap(SignedNetworkPost(message: message.bytes))
        XCTAssertTrue(signed.story)
        XCTAssertEqual(String(decoding: signed.text, as: UTF8.self), "Tables are up.")
        XCTAssertEqual(signed.embeds, [.url(image)])
        XCTAssertNil(signed.parent)

        var shown = NetworkPost(hash: message.hash, fid: 3, time: now, text: "Tables are up.", mentions: [], parent: nil,
                                embeds: [NetworkPost.Embed(type: "image", url: image)], replies: 0, likes: 0, liked: false, deleted: false,
                                message: message.bytes.base64EncodedString())
        XCTAssertFalse(shown.says(signed, host: Self.host), "a story the network shows as a post doesn't check out")
        shown.story = true
        XCTAssertTrue(shown.says(signed, host: Self.host))

        // A picture alone, and a line alone.
        XCTAssertNotNil(try NetworkMessages.story(fid: 3, text: "", image: image, key: key))
        XCTAssertNotNil(try NetworkMessages.story(fid: 3, text: "Bring a bag.", image: nil, key: key))
        XCTAssertThrowsError(try NetworkMessages.story(fid: 3, text: "  ", image: nil, key: key), "nothing to show")
        XCTAssertThrowsError(try NetworkMessages.story(fid: 3, text: "Two\nlines", image: nil, key: key))
    }

    func testAPostIsntAStoryAndAnyOtherParentURLIsRefused() throws {
        let key = Curve25519.Signing.PrivateKey()
        let post = try NetworkMessages.post(fid: 3, text: "Hello", handles: [:], key: key)
        let signed = try XCTUnwrap(SignedNetworkPost(message: post.bytes))
        XCTAssertFalse(signed.story)
        var shown = NetworkPost(hash: post.hash, fid: 3, time: signed.time, text: "Hello", mentions: [], parent: nil, embeds: [],
                                replies: 0, likes: 0, liked: false, deleted: false, message: post.bytes.base64EncodedString())
        XCTAssertTrue(shown.says(signed, host: Self.host))
        shown.story = true
        XCTAssertFalse(shown.says(signed, host: Self.host), "a post the network passes off as a story doesn't check out")

        func sign(_ build: (inout Protobuf) -> Void) throws -> SignedNetworkPost? {
            var body = Protobuf()
            build(&body)
            return SignedNetworkPost(message: try SnapchainMessage.sign(type: 1, field: 5, body: body.data, fid: 3, key: key, network: nil).bytes)
        }
        XCTAssertNil(try sign { $0.bytes(4, Data("Hi".utf8)); $0.bytes(7, Data("https://example.com/channel".utf8)) },
                     "a channel's parent_url isn't a story")
        XCTAssertNil(try sign { $0.bytes(4, Data("Hi".utf8)); $0.bytes(7, Data("fatline:story ".utf8)) })
        XCTAssertNil(try sign { body in
            var fids = Protobuf()
            fids.packed(12)
            var positions = Protobuf()
            positions.packed(0)
            body.bytes(2, fids.data)
            body.bytes(4, Data("Hi".utf8))
            body.bytes(5, positions.data)
            body.bytes(7, Data(NetworkStories.mark.utf8))
        }, "a story mentions nobody")
        XCTAssertNil(try sign { body in
            var image = Protobuf()
            image.bytes(1, Data("https://pine.example/m/a".utf8))
            body.bytes(6, image.data)
            body.bytes(6, image.data)
            body.bytes(7, Data(NetworkStories.mark.utf8))
        }, "a story has one picture at most")
        XCTAssertNotNil(try sign { $0.bytes(4, Data("Hi".utf8)); $0.bytes(7, Data(NetworkStories.mark.utf8)) })
    }

    func testAReplyToAStoryChecksOutOnlyAgainstTheStoryItQuotes() throws {
        let key = Curve25519.Signing.PrivateKey()
        let story = "0x" + String(repeating: "ab", count: 20)
        let message = try NetworkMessages.post(fid: 3, text: "Best commute in the city.", handles: [:],
                                               embeds: [.post(fid: 7, hash: story)], key: key)
        let signed = try XCTUnwrap(SignedNetworkPost(message: message.bytes))
        var shown = NetworkPost(hash: message.hash, fid: 3, time: signed.time, text: "Best commute in the city.", mentions: [],
                                parent: nil, embeds: [], replies: 0, likes: 0, liked: false, deleted: false,
                                message: message.bytes.base64EncodedString())
        XCTAssertTrue(shown.says(signed, host: Self.host), "without its mark, as an older app reads it: the story is left out, not added")
        shown.storyReply = .init(fid: 7, hash: story.uppercased().replacingOccurrences(of: "0X", with: "0x"))
        XCTAssertTrue(shown.says(signed, host: Self.host))
        shown.storyReply = .init(fid: 8, hash: story)
        XCTAssertFalse(shown.says(signed, host: Self.host), "someone else's story")
        shown.storyReply = .init(fid: 7, hash: "0x" + String(repeating: "cd", count: 20))
        XCTAssertFalse(shown.says(signed, host: Self.host), "another story")

        let plain = try NetworkMessages.post(fid: 3, text: "Hello", handles: [:], key: key)
        var marked = NetworkPost(hash: plain.hash, fid: 3, time: signed.time, text: "Hello", mentions: [], parent: nil, embeds: [],
                                 replies: 0, likes: 0, liked: false, deleted: false, message: plain.bytes.base64EncodedString())
        marked.storyReply = .init(fid: 7, hash: story)
        XCTAssertFalse(marked.says(try XCTUnwrap(SignedNetworkPost(message: plain.bytes)), host: Self.host),
                       "a network can't put a post under a story")
    }

    // MARK: Activity

    @MainActor func testAReplyToYourStoryComesWithStoriesAndKeepsItsMark() async throws {
        let story = storyJSON("0xs", fid: 3, time: now, seen: true)
        let reply = #"{"hash":"0xr","fid":7,"time":\#(now + 60),"parent":null,"parentFid":null,"root":null,"replies":0,"text":"Saving me a plant?","mentions":[],"embeds":[],"likes":0,"liked":false,"deleted":false,"storyReply":{"fid":3,"hash":"0xs"}}"#
        let item = #"{"kind":"storyReply","post":\#(reply),"parent":\#(story)}"#
        let page = #"{"items":[\#(item)],"next":null}"#
        let server = FakeNetwork([(200, page), (200, page)])
        let client = client(server)
        let items = try await client.activity(stories: true)
        XCTAssertEqual(server.sent[0].url?.query(), "storyreplies=1")
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(items[0].isStoryReply)
        XCTAssertEqual(items[0].post.storyReply, .init(fid: 3, hash: "0xs"))
        XCTAssertEqual(NetworkActivityList.action(items[0]), " replied to your story")

        let without = try await client.activity()
        XCTAssertNil(server.sent[1].url?.query())
        XCTAssertTrue(without.isEmpty, "a network that sent one anyway: it's left out")
    }

    func testALikeOnYourStoryComesOnlyWhenAskedFor() async throws {
        let story = storyJSON("0xs", fid: 3, time: now, seen: true)
        let like = #"{"kind":"like","post":\#(story),"parent":null,"likers":[{"fid":7,"username":"helen"}],"count":1,"time":\#(now + 60)}"#
        let page = #"{"items":[\#(like)],"next":null}"#
        let server = FakeNetwork([(200, page), (200, page)])
        let client = client(server)
        let items = try await client.activity(likes: true, quotes: true, stories: true)
        XCTAssertEqual(server.sent[0].url?.query(), "likes=1&quotes=1&stories=1&storyreplies=1")
        XCTAssertEqual(items.count, 1)
        XCTAssertTrue(items[0].post.isStory)
        XCTAssertEqual(NetworkLikeRow.header(names: ["helen"], count: 1, reply: false, story: true).map(\.text).joined(),
                       "helen liked your story")

        let without = try await client.activity(likes: true, quotes: true)
        XCTAssertEqual(server.sent[1].url?.query(), "likes=1&quotes=1")
        XCTAssertTrue(without.isEmpty, "a network that sent one anyway: it's left out")
    }
}

extension NetworkStoriesTests {
    // MARK: Swiping between people

    func testSwipingLeftLandsOnTheNextPersonsFirstStoryYouHaventSeen() {
        let people = [person(5, newest: now, seen: [false, false]), person(6, newest: now, seen: [true, false, false]),
                      person(7, newest: now, seen: [true, true])]
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: people), .person(1, story: 1))
        XCTAssertEqual(StorySwipe.landing(next: true, from: 1, in: people), .person(2, story: 0), "all seen: their first")
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: people, seen: ["0x61"]), .person(1, story: 2),
                       "one watched here counts, though the snapshot hasn't caught up")
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: people, left: [6: 0]), .person(1, story: 1),
                       "left doesn't matter going forward")
    }

    func testSwipingRightLandsOnThePersonBeforeWhereYouLeftThem() {
        let people = [person(5, newest: now, seen: [true, false, false]), person(6, newest: now, seen: [false])]
        XCTAssertEqual(StorySwipe.landing(next: false, from: 1, in: people, left: [5: 2]), .person(0, story: 2))
        XCTAssertEqual(StorySwipe.landing(next: false, from: 1, in: people, left: [5: 0]), .person(0, story: 0),
                       "swiped away on their first")
        XCTAssertEqual(StorySwipe.landing(next: false, from: 1, in: people), .person(0, story: 1),
                       "not watched yet: where they start")
        XCTAssertEqual(StorySwipe.landing(next: false, from: 1, in: people, left: [5: 9]), .person(0, story: 1),
                       "a story that's gone since: where they start")
    }

    func testSwipingPastTheEndsClosesOrStays() {
        let people = [person(5, newest: now, seen: [false]), person(6, newest: now, seen: [false])]
        XCTAssertEqual(StorySwipe.landing(next: true, from: 1, in: people), .close, "past the last person, as the last tap")
        XCTAssertEqual(StorySwipe.landing(next: false, from: 0, in: people), .stay, "before the first, it springs back")
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: [people[0]]), .close, "one person alone")
        var emptied = people
        emptied[1].stories = []
        XCTAssertEqual(StorySwipe.landing(next: true, from: 0, in: emptied), .close, "nobody left with a story")
    }

    func testOnlyAMostlyAcrossDragSwipesAndOnlyAFarOrFastOneTurns() {
        XCTAssertTrue(StorySwipe.isAcross(CGSize(width: -30, height: 12)))
        XCTAssertFalse(StorySwipe.isAcross(CGSize(width: 10, height: 30)), "down is the system's close")
        XCTAssertFalse(StorySwipe.isAcross(CGSize(width: 20, height: -20)), "a diagonal isn't across")

        let width: CGFloat = 400
        XCTAssertEqual(StorySwipe.turn(translation: -60, predicted: -80, width: width), 0, "short and slow: springs back")
        XCTAssertEqual(StorySwipe.turn(translation: -60, predicted: -420, width: width), 1, "a flick left: the next person")
        XCTAssertEqual(StorySwipe.turn(translation: 220, predicted: 230, width: width), -1, "a slow drag past half: the one before")
        XCTAssertEqual(StorySwipe.turn(translation: -220, predicted: 300, width: width), 0, "flicked back the way it came")
        XCTAssertEqual(StorySwipe.turn(translation: -220, predicted: -300, width: 0), 0, "no width yet")
        XCTAssertEqual(StorySwipe.turn(translation: -60, predicted: StorySwipe.projected(-60, velocity: -100), width: width), 0,
                       "a slow short drag carries on only a little")
        XCTAssertEqual(StorySwipe.turn(translation: -60, predicted: StorySwipe.projected(-60, velocity: -1500), width: width), 1,
                       "a fast short one turns")

        XCTAssertEqual(StorySwipe.offset(-500, width: width, open: true), -400, "never past a whole turn")
        XCTAssertEqual(StorySwipe.offset(-120, width: width, open: true), -120, "with the finger")
        XCTAssertEqual(StorySwipe.offset(100, width: width, open: false), 48.35, accuracy: 0.01, "stretched with nobody that way")
    }

    /// A drag up on someone else's story lifts Reply, slowing as it goes, and opens the reply once it's
    /// past 72 points or flicked, not when it's short and slow or flicked back down.
    func testSwipingUpLiftsReplyAndOnlyAFarOrFastOneOpensIt() {
        XCTAssertTrue(StorySwipe.isUp(CGSize(width: 8, height: -30)))
        XCTAssertFalse(StorySwipe.isUp(CGSize(width: 8, height: 30)), "down is the system's close")
        XCTAssertFalse(StorySwipe.isUp(CGSize(width: -30, height: -12)), "mostly across swipes between people")
        XCTAssertFalse(StorySwipe.isUp(CGSize(width: 20, height: -20)) && StorySwipe.isAcross(CGSize(width: 20, height: -20)),
                       "never both")

        XCTAssertEqual(StorySwipe.lifted(20), 0, "never down")
        XCTAssertEqual(StorySwipe.lifted(-10), -9.6, accuracy: 0.1, "about with the finger at first")
        XCTAssertLessThan(abs(StorySwipe.lifted(-72)), 72, "slower by the threshold")
        XCTAssertLessThan(abs(StorySwipe.lifted(-1000)), StorySwipe.replyLiftReach, "never past its reach")
        XCTAssertLessThan(StorySwipe.lifted(-200), StorySwipe.lifted(-100), "further up for a longer drag")

        XCTAssertEqual(StorySwipe.liftProgress(0), 0)
        XCTAssertEqual(StorySwipe.liftProgress(-36), 0.5)
        XCTAssertEqual(StorySwipe.liftProgress(-200), 1, "dims no darker than the reply's")

        XCTAssertFalse(StorySwipe.opensReply(translation: -40, velocity: -50), "short and slow: falls back")
        XCTAssertTrue(StorySwipe.opensReply(translation: -80, velocity: 0), "past 72 points")
        XCTAssertTrue(StorySwipe.opensReply(translation: -24, velocity: -600), "a flick up")
        XCTAssertFalse(StorySwipe.opensReply(translation: -90, velocity: 400), "flicked back down")
        XCTAssertFalse(StorySwipe.opensReply(translation: 30, velocity: -600), "a drag that ended below where it began")
    }

    /// Past the first or last person the faces stretch less the further the finger goes, never a whole
    /// screen, and a stretch caught as it springs back is picked up where it is.
    func testTheEndsStretchLikeAScrollViewsEdge() {
        let width: CGFloat = 400
        let near = StorySwipe.rubberBand(50, width: width), far = StorySwipe.rubberBand(400, width: width)
        XCTAssertLessThan(near, 50, "held back")
        XCTAssertLessThan(far - StorySwipe.rubberBand(350, width: width), near - StorySwipe.rubberBand(0, width: width),
                          "each further point stretches less")
        XCTAssertLessThan(StorySwipe.rubberBand(100_000, width: width), width, "never a whole screen")
        XCTAssertEqual(StorySwipe.rubberBand(-80, width: width), -StorySwipe.rubberBand(80, width: width), "either way")
        XCTAssertEqual(StorySwipe.rubberBand(80, width: 0), 0, "no width yet")
        for raw: CGFloat in [-300, -40, 0, 25, 260] {
            XCTAssertEqual(StorySwipe.unstretched(StorySwipe.rubberBand(raw, width: width), width: width), raw, accuracy: 0.01)
        }
        XCTAssertEqual(StorySwipe.stretchRate(0, width: width), StorySwipe.rubberBandStiffness, accuracy: 0.0001)
        XCTAssertLessThan(StorySwipe.stretchRate(300, width: width), StorySwipe.stretchRate(30, width: width), "slower further out")
    }

    /// The settle starts at the finger's speed and comes to rest where it's going, never past it.
    func testTheSettleCarriesTheFingersSpeedAndStopsWhereItsGoing() {
        let width: CGFloat = 400
        // A turn to the next person from a third of the way, finger still.
        let still = StorySwipe.settled(from: -130, to: -width, velocity: 0, time: 0.05).x
        let thrown = StorySwipe.settled(from: -130, to: -width, velocity: -1200, time: 0.05).x
        XCTAssertLessThan(thrown, still, "a flick gets further in the same time")
        XCTAssertEqual(StorySwipe.settled(from: -130, to: -width, velocity: -1200, time: 0).x, -130, "it starts where the finger left it")
        let end = StorySwipe.settled(from: -130, to: -width, velocity: -1200, time: 2)
        XCTAssertTrue(end.done)
        XCTAssertEqual(end.x, -width)
        // A hard flick would pass the next person's face: it stops there instead.
        var time = 0.0
        while time < 1 {
            let now = StorySwipe.settled(from: -130, to: -width, velocity: -6000, time: time)
            XCTAssertGreaterThanOrEqual(now.x, -width, "never past where it's going")
            if now.done { break }
            time += 1.0 / 120
        }
        XCTAssertLessThan(time, 1, "and it's over")
        // A spring back from a stretch, released moving away: out a little, then home.
        let away = StorySwipe.settled(from: 40, to: 0, velocity: 300, time: 0.03).x
        XCTAssertGreaterThan(away, 40, "it carries on the way it was going for a moment")
        XCTAssertTrue(StorySwipe.settled(from: 40, to: 0, velocity: 300, time: 1.5).done)
        XCTAssertTrue(StorySwipe.settled(from: 0, to: 0, velocity: 500, time: 0).done, "already there")
    }

    /// A reply to a story says how long it has left, as the web does (time.ts, goneIn).
    func testGoneInRoundsHoursThenMinutesThenNothing() {
        XCTAssertNil(NetworkStories.goneIn(ends: nil, now: 1000))
        XCTAssertEqual(NetworkStories.goneIn(ends: 1000 + 3 * 3600 - 10, now: 1000), "gone in 3h")
        XCTAssertEqual(NetworkStories.goneIn(ends: 1000 + 40 * 60, now: 1000), "gone in 40m")
        XCTAssertEqual(NetworkStories.goneIn(ends: 1020, now: 1000), "gone in 1m")
        XCTAssertNil(NetworkStories.goneIn(ends: 1000, now: 1000))
    }
}
