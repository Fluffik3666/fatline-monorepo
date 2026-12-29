import CoreGraphics
import CryptoKit
import ImageIO
import XCTest
@testable import Fatline

final class SharingTests: XCTestCase {
    private let key = Curve25519.Signing.PrivateKey()
    private var destination: ShareDestination {
        ShareDestination(host: "pine.example", title: "Pine", username: "june", fid: 35,
                         key: key.rawRepresentation, token: "example", expires: .max)
    }

    func testALikeIsAlwaysAHeart() throws {
        let target: (fid: UInt64, hash: String) = (3, "0x" + String(repeating: "ab", count: 20))
        for add in [true, false] {
            let signed = try NetworkMessages.like(add, fid: 35, target: target, key: key)
            let data = try XCTUnwrap(ProtobufFields(signed.bytes)?.bytes(1))
            let fields = try XCTUnwrap(ProtobufFields(data))
            XCTAssertEqual(fields.varint(1), add ? 3 : 4)
            let body = try XCTUnwrap(fields.bytes(7))
            XCTAssertEqual(ProtobufFields(body)?.varint(1), 1)
        }
    }

    func testAnOlderBuildsEmojiIsAHeart() throws {
        let row = #"{"hash":"x","fid":3,"time":12,"text":"Hello","mentions":[],"embeds":[],"replies":0,"likes":4,"liked":true,"reaction":32,"reactions":{"32":1,"33":2},"deleted":false}"#
        var state = LikeSummary(try JSONDecoder().decode(NetworkPost.self, from: Data(row.utf8)))
        XCTAssertTrue(state.liked)
        XCTAssertEqual(state.total, 4)
        state.toggle()
        XCTAssertFalse(state.liked)
        XCTAssertEqual(state.total, 3)
        state.toggle()
        XCTAssertTrue(state.liked)
        XCTAssertEqual(state.total, 4)
    }

    func testShareSignsLinkAndNoteForOneDestination() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.org/trails"))
        let message = try await destination.prepare(.init(link: url), note: "Want to go?")
        let data = try XCTUnwrap(ProtobufFields(message.bytes)?.bytes(1))
        let fields = try XCTUnwrap(ProtobufFields(data))
        XCTAssertEqual(fields.varint(2), 35)
        let body = try XCTUnwrap(ProtobufFields(try XCTUnwrap(fields.bytes(5))))
        XCTAssertEqual(body.bytes(4), Data("Want to go?".utf8))
        XCTAssertEqual(ProtobufFields(try XCTUnwrap(body.bytes(6)))?.bytes(1), Data(url.absoluteString.utf8))
        try await destination.post(message) { request in
            XCTAssertEqual(request.url?.absoluteString, "https://pine.example/api/v1/messages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "authorization"), "Bearer example")
            XCTAssertEqual(request.httpBody, message.bytes)
            return (Data(#"{"hash":"\#(message.hash)"}"#.utf8), 200)
        }
    }

    func testSharePhotoOnlySignsAnUploadFromItsDestination() async throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let photo = try XCTUnwrap(NetworkImage(cgImage: XCTUnwrap(context.makeImage()), orientation: .up))
        let message = try await destination.prepare(.init(image: photo), note: "") { request in
            XCTAssertEqual(request.url?.absoluteString, "https://pine.example/api/v1/media")
            XCTAssertEqual(request.httpBody, photo.data)
            XCTAssertNotNil(request.value(forHTTPHeaderField: "x-fatline-thumbhash"))
            return (Data(#"{"id":"abc","url":"https://pine.example/m/abc"}"#.utf8), 201)
        }
        XCTAssertNotNil(message.bytes.range(of: Data("https://pine.example/m/abc".utf8)))
        do {
            _ = try await destination.prepare(.init(image: photo), note: "") { _ in
                (Data(#"{"id":"abc","url":"https://elsewhere.example/m/abc"}"#.utf8), 201)
            }
            XCTFail("A network cannot replace the picture with an unrelated link")
        } catch PostingError.rejected { }
    }

    @MainActor
    func testRetryKeepsTheSameBytesWhenReselectingTheCheckedDestination() async throws {
        let message = try await destination.prepare(.init(text: "Retry"), note: "")
        var selection = ShareComposer.Selection(signed: message)
        XCTAssertFalse(selection.choose(destination.host, current: destination.host))
        XCTAssertEqual(selection.signed?.bytes, message.bytes)
        XCTAssertTrue(selection.choose("other.example", current: destination.host))
        XCTAssertNil(selection.signed)
    }

    func testSharedTextAndLongLinksAreNotLost() throws {
        let selection = ShareDestination.Payload(text: "These are the directions.")
        XCTAssertEqual(selection.content(note: "See you at noon.").text, "See you at noon.\n\nThese are the directions.")
        let long = "https://example.org/" + String(repeating: "x", count: 270)
        let link = ShareDestination.Payload(link: URL(string: long))
        XCTAssertNil(link.content(note: "").link)
        XCTAssertEqual(link.content(note: "").text, long)
    }
}
