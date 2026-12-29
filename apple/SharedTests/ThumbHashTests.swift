import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Fatline

/// ThumbHash placeholders (`ThumbHash.swift`): fast encode on upload, frame-0 decode on feed & story
/// pictures, and safe rejection of malformed hashes.
final class ThumbHashTests: XCTestCase {
    private func solidPNG(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = UInt8(Int(r) * Int(a) / 255)
            bytes[i + 1] = UInt8(Int(g) * Int(a) / 255)
            bytes[i + 2] = UInt8(Int(b) * Int(a) / 255)
            bytes[i + 3] = a
        }
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let image = try XCTUnwrap(bytes.withUnsafeMutableBytes { ptr in
            CGContext(data: ptr.baseAddress, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: space, bitmapInfo: info)?.makeImage()
        })
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func centerPixel(of image: CGImage) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        var rgba = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        rgba.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(data: ptr.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                      bytesPerRow: 4, space: space, bitmapInfo: info) else { return }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return (rgba[0], rgba[1], rgba[2], rgba[3])
    }

    func testRoundTripPreservesDominantColourAndAspectRatio() throws {
        let png = try solidPNG(width: 80, height: 40, r: 220, g: 40, b: 30)
        let encoded = try XCTUnwrap(ThumbHash.encode(data: png))
        XCTAssertTrue((7...48).contains(encoded.count), "Matches server THUMBHASH length")
        XCTAssertFalse(encoded.contains("+") || encoded.contains("/") || encoded.contains("="), "Unpadded base64url")
        let decoded = try XCTUnwrap(ThumbHash.decode(encoded))
        XCTAssertGreaterThan(decoded.width, decoded.height, "Landscape input decodes landscape")
        let pixel = centerPixel(of: decoded)
        XCTAssertGreaterThan(pixel.r, 170, "Red stays dominant")
        XCTAssertLessThan(pixel.g, 90)
        XCTAssertLessThan(pixel.b, 90)
    }

    func testRoundTripHandlesTransparency() throws {
        let png = try solidPNG(width: 32, height: 48, r: 30, g: 120, b: 220, a: 128)
        let encoded = try XCTUnwrap(ThumbHash.encode(data: png))
        let decoded = try XCTUnwrap(ThumbHash.decode(encoded))
        XCTAssertGreaterThan(decoded.height, decoded.width, "Portrait input decodes portrait")
        let pixel = centerPixel(of: decoded)
        XCTAssertLessThan(pixel.a, 200, "Alpha channel preserved")
    }

    func testMalformedHashesReturnNilWithoutCrashing() {
        XCTAssertNil(ThumbHash.decode(""))
        XCTAssertNil(ThumbHash.decode("abc"))
        XCTAssertNil(ThumbHash.decode("not valid base64!"))
        XCTAssertNil(ThumbHash.decode("AAAAAAA")) // Too short for AC payload
        XCTAssertNil(ThumbHash.encode(data: Data("not an image".utf8)))
    }

    func testUploadSendsThumbhashHeaderOnPostMedia() async throws {
        let png = try solidPNG(width: 32, height: 32, r: 40, g: 180, b: 90)
        let expected = try XCTUnwrap(ThumbHash.encode(data: png))
        let captured = HeaderCapture()
        let host = "thumbhash.example"
        let id = String(repeating: "a", count: 22)
        let membership = NetworkMembership.testMember(host)
        let client = NetworkClient(membership: membership, transport: { request in
            captured.set(request.value(forHTTPHeaderField: "x-fatline-thumbhash"))
            let body = #"{"id":"\#(id)","url":"https://\#(host)/m/\#(id)","width":32,"height":32,"thumbhash":"\#(expected)"}"#
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        _ = try await client.upload(png, type: "image/png")
        XCTAssertEqual(captured.value, expected)
    }
}

private final class HeaderCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?
    var value: String? { lock.withLock { stored } }
    func set(_ value: String?) { lock.withLock { stored = value } }
}
