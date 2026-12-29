import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Fatline

/// A story's picture can be pinched, moved and shown whole before it goes, and goes drawn as the viewer shows
/// it.
final class StoryFrameTests: XCTestCase {
    /// An iPhone's screen, tall over wide.
    private let aspect = StoryFrame.storyAspect
    private let wide = CGSize(width: 1600, height: 1000)
    private let tall = CGSize(width: 900, height: 1600)

    /// Every story is framed at an iPhone's shape, whatever screen frames it (iPhone Duo open is wide).
    func testStoryAspectIsAnIPhoneScreen() {
        XCTAssertEqual(StoryFrame.storyAspect, 874.0 / 402, accuracy: 0.0001)
    }

    /// Phones, the Duo closed included, fill; the Duo open shows a card as tall as the space.
    func testCardOnlyWhereTheSpaceIsWide() {
        XCTAssertNil(StoryFrame.cardWidth(in: CGSize(width: 402, height: 874)), "an iPhone fills")
        XCTAssertNil(StoryFrame.cardWidth(in: CGSize(width: 375, height: 667)), "an iPhone SE fills")
        XCTAssertNil(StoryFrame.cardWidth(in: CGSize(width: 386, height: 682)), "the Duo closed fills")
        XCTAssertEqual(StoryFrame.cardWidth(in: CGSize(width: 892, height: 686)) ?? 0, 686 * 402 / 874.0, accuracy: 0.01, "the Duo open: a card")
        XCTAssertNotNil(StoryFrame.cardWidth(in: CGSize(width: 686, height: 976)), "the Duo open, upright: a card")
        XCTAssertNil(StoryFrame.cardWidth(in: .zero))
    }

    func testFillsTheStoryAsStoriesAlwaysHave() {
        let frame = StoryFrame(aspect: aspect)
        XCTAssertTrue(frame.fills)
        let shown = frame.rect(wide, width: 402)
        XCTAssertEqual(shown.height, 874, accuracy: 0.001, "a wide picture fills the story's height")
        XCTAssertEqual(shown.midX, 201, accuracy: 0.001)
        XCTAssertFalse(frame.leavesGap(wide))
    }

    func testTwoTapsShowTheWholePictureThenFillAgain() {
        let whole = StoryFrame(aspect: aspect).toggled(wide)
        XCTAssertTrue(whole.showsWhole(wide))
        let shown = whole.rect(wide, width: 402)
        XCTAssertEqual(shown.width, 402, accuracy: 0.001, "a wide picture shows edge to edge")
        XCTAssertEqual(shown.midY, 437, accuracy: 0.001, "centered")
        XCTAssertTrue(whole.leavesGap(wide), "the blurred copy shows above and below")
        XCTAssertTrue(whole.toggled(wide).fills)
    }

    func testAPictureTheStorysShapeHasNoWholeToShow() {
        let same = CGSize(width: 402, height: 874)
        XCTAssertEqual(StoryFrame(aspect: aspect).wholeZoom(same), 1, accuracy: 0.001)
    }

    func testPinchStopsAtTheWholePictureAndFourTimesFilling() {
        var frame = StoryFrame(aspect: aspect)
        frame.zoom = 0.01
        XCTAssertEqual(frame.clamped(tall).zoom, frame.wholeZoom(tall), accuracy: 0.0001)
        frame.zoom = 9
        XCTAssertEqual(frame.clamped(tall).zoom, StoryFrame.maxZoom)
    }

    func testAFilledPictureMovesOnlyAsFarAsKeepsTheStoryCovered() {
        var frame = StoryFrame(aspect: aspect)
        frame.x = -5
        frame.y = 5
        let moved = frame.clamped(wide)
        let shown = moved.rect(wide, width: 402)
        XCTAssertEqual(shown.maxX, 402, accuracy: 0.001, "its right edge stops at the story's")
        XCTAssertEqual(moved.y, 0, accuracy: 0.0001, "no room up or down when it fills the height")
        XCTAssertFalse(moved.leavesGap(wide))
    }

    func testASmallerPictureStaysInsideTheStory() {
        var frame = StoryFrame(aspect: aspect).toggled(wide)
        frame.y = -5
        let shown = frame.clamped(wide).rect(wide, width: 402)
        XCTAssertEqual(shown.minY, 0, accuracy: 0.001, "up to the story's top, no further")
    }

    /// A picture half red (left) and half blue (right).
    private func picture(_ size: CGSize) throws -> NetworkImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: size.width / 2, y: 0, width: size.width / 2, height: size.height))
        return try XCTUnwrap(NetworkImage(cgImage: try XCTUnwrap(context.makeImage()), orientation: .up))
    }

    /// The color at a point of a written picture, counted from its top left, 0 to 255.
    private func color(_ data: Data, x: Int, y: Int) throws -> (red: Int, green: Int, blue: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    private func size(_ data: Data) throws -> CGSize {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return CGSize(width: properties[kCGImagePropertyPixelWidth] as? Int ?? 0, height: properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    func testGoesDrawnAtTheStorysShapeWithTheWholePictureShowing() async throws {
        let picked = try picture(wide)
        let whole = StoryFrame(aspect: aspect).toggled(wide)
        let rendered = await StoryFrame.render(picked, frame: whole)
        let drawn = try XCTUnwrap(rendered)
        XCTAssertEqual(drawn.type, "image/jpeg")
        let written = try size(drawn.data)
        XCTAssertEqual(written.height / written.width, aspect, accuracy: 0.01, "the story's shape")
        XCTAssertLessThanOrEqual(max(written.width, written.height), CGFloat(NetworkImage.maxSide))
        let middle = Int(written.height / 2)
        let left = try color(drawn.data, x: 4, y: middle)
        let right = try color(drawn.data, x: Int(written.width) - 5, y: middle)
        XCTAssertGreaterThan(left.red, 200, "the picture's left edge shows")
        XCTAssertGreaterThan(right.blue, 200, "and its right edge")
        let top = try color(drawn.data, x: Int(written.width / 2), y: 4)
        XCTAssertLessThan(max(top.red, top.blue), 200, "above it, the darkened blur")
    }

    func testMovedLeftShowsMoreOfTheRight() async throws {
        let picked = try picture(wide)
        var frame = StoryFrame(aspect: aspect)
        frame.x = -5
        let rendered = await StoryFrame.render(picked, frame: frame.clamped(wide))
        let drawn = try XCTUnwrap(rendered)
        let written = try size(drawn.data)
        let middle = try color(drawn.data, x: Int(written.width / 2), y: Int(written.height / 2))
        XCTAssertGreaterThan(middle.blue, 200, "the story's middle is the picture's right half")
    }
}
