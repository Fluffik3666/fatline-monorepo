import CryptoKit
import XCTest
@testable import Fatline

/// Polls: the app reads and writes a poll's text and its two messages exactly as the
/// network does, from the network's own cases (network/test/poll-vectors.json).
final class NetworkPollTests: XCTestCase {
    private struct Vectors: Decodable {
        struct Text: Decodable {
            let name: String
            let text: String
            let positions: [UInt64]
            let valid: Bool
            let question: String?
            let options: [String]?
        }

        struct Target: Decodable {
            let fid: UInt64
            let hash: String
        }

        struct Message: Decodable {
            let name: String
            let key: String
            let fid: UInt64
            let time: TimeInterval
            let text: String?
            let options: [String]?
            let target: Target?
            let option: Int?
            let base64: String
        }

        let texts: [Text]
        let messages: [Message]
    }

    /// The network's cases. Fails, never skips, when the file isn't there.
    private func vectors() throws -> Vectors {
        let file = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../network/test/poll-vectors.json")
        let data = try Data(contentsOf: file)
        return try JSONDecoder().decode(Vectors.self, from: data)
    }

    func testEveryTextReadsAsTheNetworkReadsIt() throws {
        let texts = try vectors().texts
        XCTAssertGreaterThanOrEqual(texts.count, 20)
        for vector in texts {
            let read = NetworkPolls.read(vector.text, positions: vector.positions)
            if vector.valid {
                let read = try XCTUnwrap(read, vector.name)
                XCTAssertEqual(read.question, vector.question, vector.name)
                XCTAssertEqual(read.options, vector.options, vector.name)
                XCTAssertEqual(NetworkPolls.text(question: read.question, options: read.options), vector.text, vector.name)
            } else {
                XCTAssertNil(read, vector.name)
            }
        }
    }

    /// Whether two signed messages are the same byte for byte but for their signatures, which CryptoKit's
    /// Ed25519 makes afresh each time, and both signatures check out for the same key.
    private func assertSame(_ made: Data, _ expected: String, _ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let theirs = try XCTUnwrap(Data(base64Encoded: expected), name, file: file, line: line)
        let ours = try XCTUnwrap(ProtobufFields(made), name, file: file, line: line)
        let vector = try XCTUnwrap(ProtobufFields(theirs), name, file: file, line: line)
        XCTAssertEqual(ours.fields.filter { $0.number != 4 }.map(\.number), vector.fields.filter { $0.number != 4 }.map(\.number),
                       name, file: file, line: line)
        for number: UInt64 in [1, 2, 3, 5, 6, 7] {
            XCTAssertEqual(ours.all(number), vector.all(number), "\(name), field \(number)", file: file, line: line)
        }
        let signer = try Curve25519.Signing.PublicKey(rawRepresentation: XCTUnwrap(vector.bytes(6), file: file, line: line))
        let hash = try XCTUnwrap(vector.bytes(2), file: file, line: line)
        for signature in [ours.bytes(4), vector.bytes(4)] {
            XCTAssertTrue(signer.isValidSignature(try XCTUnwrap(signature, file: file, line: line), for: hash), name, file: file, line: line)
        }
    }

    func testBothMessagesAreMadeByteForByte() throws {
        let messages = try vectors().messages
        let poll = try XCTUnwrap(messages.first { $0.name == "poll" })
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: XCTUnwrap(Data(hex: poll.key)))
        let made = try NetworkMessages.poll(fid: poll.fid, question: XCTUnwrap(poll.text), options: XCTUnwrap(poll.options),
                                            handles: [:], key: key, date: Date(timeIntervalSince1970: poll.time))
        try assertSame(made.bytes, poll.base64, "poll")

        let vote = try XCTUnwrap(messages.first { $0.name == "vote" })
        let target = try XCTUnwrap(vote.target)
        let voteKey = try Curve25519.Signing.PrivateKey(rawRepresentation: XCTUnwrap(Data(hex: vote.key)))
        let cast = try NetworkMessages.vote(fid: vote.fid, target: (target.fid, target.hash), option: XCTUnwrap(vote.option),
                                            key: voteKey, date: Date(timeIntervalSince1970: vote.time))
        try assertSame(cast.bytes, vote.base64, "vote")
    }

    func testAPollReadsBackWithItsOptionsAndAnOptionsMentionStaysText() throws {
        let key = Curve25519.Signing.PrivateKey()
        let message = try NetworkMessages.poll(fid: 3, question: "Where, @alice?", options: ["Tartine", "@alice's"],
                                               handles: ["alice": 12], key: key)
        let signed = try XCTUnwrap(SignedNetworkPost(message: message.bytes))
        XCTAssertEqual(signed.poll, ["Tartine", "@alice's"])
        XCTAssertEqual(signed.mentions, [12], "only the question's @name is a mention")
        XCTAssertEqual(signed.embeds, [], "the mark isn't among a poll's attachments")
        XCTAssertEqual(signed.shownText(usernames: [12: "alice"]), "Where, @alice?\n\n1. Tartine\n2. @alice's")
    }

    func testAPollThatBreaksTheRulesIsntWritten() {
        let key = Curve25519.Signing.PrivateKey()
        func refused(_ question: String, _ options: [String]) -> Bool {
            (try? NetworkMessages.poll(fid: 3, question: question, options: options, handles: [:], key: key)) == nil
        }
        XCTAssertTrue(refused("Lunch?", ["Only one"]))
        XCTAssertTrue(refused("Lunch?", ["A", "B", "C", "D", "E"]))
        XCTAssertTrue(refused("   ", ["A", "B"]), "a question needs words or a mention")
        XCTAssertTrue(refused("Lunch?", ["A", String(repeating: "x", count: 41)]))
        XCTAssertTrue(refused("Lunch?", ["A", " B"]))
        XCTAssertTrue(refused("Lunch?", ["A", "B\tC"]))
        XCTAssertTrue(refused(String(repeating: "x", count: 1020), ["A", "B"]), "the whole text keeps a post's length")
        XCTAssertFalse(refused("Lunch?", ["A", String(repeating: "x", count: 40)]))
        XCTAssertThrowsError(try NetworkMessages.post(fid: 3, text: "Hi", handles: [:], embeds: [.poll], key: key),
                             "only a poll writes the mark")
        XCTAssertThrowsError(try NetworkMessages.vote(fid: 3, target: (3, "0x" + String(repeating: "ab", count: 20)), option: 4, key: key))
    }

    func testAVoteMovesTheCountsAndYourFace() {
        let empty = NetworkPost.Poll(options: ["A", "B", "C"], counts: [0, 0, 0], fids: [[], [], []], voted: nil)
        let first = NetworkPolls.voting(empty, option: 1, fid: 7)
        XCTAssertEqual(first.counts, [0, 1, 0])
        XCTAssertEqual(first.fids, [[], [7], []])
        XCTAssertEqual(first.voted, 1)

        let full = NetworkPost.Poll(options: ["A", "B"], counts: [2, 6], fids: [[3, 7], [1, 2, 4, 5]], voted: 0)
        let moved = NetworkPolls.voting(full, option: 1, fid: 7)
        XCTAssertEqual(moved.counts, [1, 7])
        XCTAssertEqual(moved.fids, [[3], [7, 1, 2, 4]], "you first, four kept")
        XCTAssertEqual(moved.voted, 1)
        XCTAssertEqual(NetworkPolls.voting(moved, option: 1, fid: 7), moved, "tapping yours does nothing")
        XCTAssertEqual(NetworkPolls.voting(moved, option: 5, fid: 7), moved, "no such option")
    }

    func testTheCountLineAndTheQuestionOfAShownText() {
        XCTAssertEqual(NetworkPolls.countText(0), "No votes yet")
        XCTAssertEqual(NetworkPolls.countText(1), "1 vote")
        XCTAssertEqual(NetworkPolls.countText(12), "12 votes")
        XCTAssertEqual(NetworkPolls.question(ofShown: "Lunch, @alice?\n\n1. A\n2. B"), "Lunch, @alice?")
        XCTAssertEqual(NetworkPolls.question(ofShown: "No block"), "No block")
    }

    func testWhoVotedKeepsOnlyWhatAnHonestNetworkSends() throws {
        let json = #"{"voters":[{"fid":1,"username":"alice","avatar":null,"option":0,"time":5},{"fid":1,"username":"alice","option":1,"time":4},{"fid":2,"username":"bob","option":4,"time":3},{"fid":3,"username":"carol","option":3,"time":2}],"next":null}"#
        let page = try JSONDecoder().decode(NetworkVoters.self, from: Data(json.utf8)).kept
        XCTAssertEqual(page.voters.map(\.fid), [1, 3], "each person once, and only options a poll can have")
        XCTAssertNil(page.next)
    }

    func testAPostAndTheNetworkSayPolls() throws {
        let post = #"{"hash":"0xab","fid":1,"time":1,"text":"Q\n\n1. A\n2. B","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false,"poll":{"options":["A","B"],"counts":[1,0],"fids":[[2],[]],"voted":null}}"#
        let decoded = try JSONDecoder().decode(NetworkPost.self, from: Data(post.utf8))
        XCTAssertEqual(decoded.poll, NetworkPost.Poll(options: ["A", "B"], counts: [1, 0], fids: [[2], []], voted: nil))
        let plain = #"{"hash":"0xab","fid":1,"time":1,"text":"Hi","mentions":[],"parent":null,"embeds":[],"replies":0,"likes":0,"liked":false,"deleted":false}"#
        XCTAssertNil(try JSONDecoder().decode(NetworkPost.self, from: Data(plain.utf8)).poll)
    }
}
