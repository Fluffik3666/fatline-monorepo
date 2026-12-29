import ImageIO
import UIKit
import XCTest
@testable import Fatline

/// #19: a camera picture drawn upright straight from its pixels and written once, as UIKit would show it,
/// and the story composer's full-size pictures decoded off the main actor, a few kept.
final class CameraPictureTests: XCTestCase {
    /// A small picture with a different color in each corner and the rest grey, `width` by `height`.
    private func corners(width: Int, height: Int) throws -> CGImage {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // Core Graphics' y goes up: the first is the top left as the picture shows.
        let marks: [(CGFloat, CGFloat, CGFloat, CGPoint)] = [
            (1, 0, 0, CGPoint(x: 0, y: height - 1)), (0, 1, 0, CGPoint(x: width - 1, y: height - 1)),
            (0, 0, 1, CGPoint(x: 0, y: 0)), (1, 1, 0, CGPoint(x: width - 1, y: 0)),
        ]
        for (red, green, blue, at) in marks {
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(origin: at, size: CGSize(width: 1, height: 1)))
        }
        return try XCTUnwrap(context.makeImage())
    }

    /// The picture's pixels, top row first, each as red, green, blue.
    private func pixels(_ image: CGImage) throws -> [[UInt8]] {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try XCTUnwrap(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
                                              bytesPerRow: image.width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return stride(from: 0, to: bytes.count, by: 4).map { Array(bytes[$0..<($0 + 3)]) }
    }

    /// How UIKit shows the picture turned as `orientation` says.
    private func asUIKitShowsIt(_ image: CGImage, _ orientation: UIImage.Orientation) throws -> CGImage {
        let turned = UIImage(cgImage: image, scale: 1, orientation: orientation)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let drawn = UIGraphicsImageRenderer(size: turned.size, format: format).image { context in
            context.cgContext.interpolationQuality = .none
            turned.draw(at: .zero)
        }
        return try XCTUnwrap(drawn.cgImage)
    }

    func testEveryTurnIsDrawnAsUIKitShowsIt() throws {
        let image = try corners(width: 4, height: 2)
        let orientations: [UIImage.Orientation] = [.up, .upMirrored, .down, .downMirrored, .left, .leftMirrored, .right, .rightMirrored]
        for orientation in orientations {
            let ours = try XCTUnwrap(NetworkImage.upright(image, orientation: CGImagePropertyOrientation(orientation), side: 100))
            let theirs = try asUIKitShowsIt(image, orientation)
            XCTAssertEqual(ours.width, theirs.width, "\(orientation.rawValue)")
            XCTAssertEqual(ours.height, theirs.height, "\(orientation.rawValue)")
            XCTAssertEqual(try pixels(ours), try pixels(theirs), "orientation \(orientation.rawValue)")
        }
    }

    /// A portrait photo as the camera gives it (its pixels lying on their side, turned `.right`) comes out
    /// upright at the network's 2,048 on its long side, as a JPEG with nothing but the picture in it.
    func testAPortraitPhotoIsUprightAtTheNetworksSize() throws {
        let image = try corners(width: 4032, height: 3024)
        let ready = try XCTUnwrap(NetworkImage(cgImage: image, orientation: .right))
        XCTAssertEqual(ready.type, "image/jpeg")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(ready.data as CFData, nil))
        let written = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(written.width, 1536)
        XCTAssertEqual(written.height, 2048)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(properties[kCGImagePropertyOrientation], "upright, so nothing to turn")
        XCTAssertEqual(max(ready.thumbnail.width, ready.thumbnail.height), 640)
    }

    /// The composer's picture filling the sheet is decoded at its own size (nothing smaller is as sharp
    /// there), and only the last three shown are kept.
    @MainActor
    func testStoryPreviewsDecodeAtFullSizeAndKeepAFew() async throws {
        let picture = try XCTUnwrap(NetworkImage(cgImage: try corners(width: 1200, height: 900), orientation: .up))
        let previews = StoryPreviews()
        let ids = (0..<4).map { _ in UUID() }
        for id in ids { await previews.load(id, data: picture.data) }
        let first = previews.image(ids[3])
        XCTAssertEqual(first?.width, 1200)
        XCTAssertEqual(first?.height, 900)
        XCTAssertNil(previews.image(ids[0]), "the oldest of four goes")
        XCTAssertEqual(previews.images.count, StoryPreviews.kept)
        // Shown again, one is kept longer than the rest.
        await previews.load(ids[1], data: picture.data)
        await previews.load(ids[0], data: picture.data)
        XCTAssertNotNil(previews.image(ids[1]))
        XCTAssertNil(previews.image(ids[2]))
        previews.forget(ids[1])
        XCTAssertNil(previews.image(ids[1]), "a picture removed goes at once")
    }
}
