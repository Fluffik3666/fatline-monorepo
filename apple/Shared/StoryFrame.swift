import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// How a picture sits in its story, as its member framed it in the story composer: pinched bigger or smaller
/// and moved. The story is `aspect` tall for each unit of width: `storyAspect`, an iPhone's screen, whatever
/// screen frames it. `zoom` is against filling the story, which is 1; `x` and `y` move the picture's center
/// from the story's, both in story widths.
///
/// A framed picture goes to the network drawn as the viewer will show it (`render`), so the network,
/// the web and older builds need nothing new. One left filling the story goes as it was picked.
struct StoryFrame: Equatable, Sendable {
    var aspect: Double
    var zoom: Double = 1
    var x: Double = 0
    var y: Double = 0

    /// The shape every story is framed for, tall over wide: an iPhone's screen, 402 × 874, whatever the
    /// screen framing or showing it. Wider screens show it as a card (`cardWidth`), so a story framed on
    /// iPhone Duo open still fills a phone.
    static let storyAspect: Double = 874.0 / 402.0
    /// Under this, tall over wide, a space shows the story as a card at its own shape instead of filling:
    /// iPhone Duo open, either way up (about 0.77 and 1.42), and the composer's sheet there (about 1).
    /// The Duo closed and an iPhone SE, about 1.77, fill as every iPhone does.
    static let cardBelow = 1.5

    /// The story's width as a card as tall as `size`, centered in it; nil where the story fills `size`.
    static func cardWidth(in size: CGSize) -> CGFloat? {
        guard size.width > 0, size.height / size.width < cardBelow else { return nil }
        return size.height / storyAspect
    }

    /// As close as a pinch goes: four times filling the story.
    static let maxZoom = 4.0
    /// The blurred copy behind a picture smaller than the story: 32 points on a 402-point story, and darkened
    /// to 70%.
    static let backdropBlur = 0.08
    static let backdropShade = 0.3

    init(aspect: Double) {
        self.aspect = aspect
    }

    /// As stories have always been: filling the story, centered.
    var fills: Bool { abs(zoom - 1) < 0.001 && abs(x) < 0.0005 && abs(y) < 0.0005 }

    /// The picture's scale, in story widths per picture pixel, when it just fills the story.
    private func fillScale(_ picture: CGSize) -> Double {
        max(1 / picture.width, aspect / picture.height)
    }

    /// The zoom that shows the whole picture, edge to edge on its long side. 1 when it's the story's shape.
    func wholeZoom(_ picture: CGSize) -> Double {
        guard picture.width > 0, picture.height > 0 else { return 1 }
        return min(1 / picture.width, aspect / picture.height) / fillScale(picture)
    }

    /// Whether the whole picture shows, pinched out as far as it goes.
    func showsWhole(_ picture: CGSize) -> Bool { zoom <= wholeZoom(picture) + 0.001 }

    /// The whole picture, centered, or filling the story: the double-tap's two ends.
    func toggled(_ picture: CGSize) -> StoryFrame {
        var next = StoryFrame(aspect: aspect)
        if !showsWhole(picture) { next.zoom = wholeZoom(picture) }
        return next
    }

    /// Kept between showing the whole picture and four times filling, and moved no further than keeps a
    /// picture larger than the story covering it, or a smaller one inside it.
    func clamped(_ picture: CGSize) -> StoryFrame {
        guard picture.width > 0, picture.height > 0 else { return self }
        var next = self
        next.zoom = min(Self.maxZoom, max(wholeZoom(picture), zoom))
        let scale = fillScale(picture) * next.zoom
        let roomX = abs(picture.width * scale - 1) / 2
        let roomY = abs(picture.height * scale - aspect) / 2
        next.x = min(roomX, max(-roomX, x))
        next.y = min(roomY, max(-roomY, y))
        return next
    }

    /// Where the picture sits in a story `width` wide, from its top left corner.
    func rect(_ picture: CGSize, width: Double) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return .zero }
        let scale = fillScale(picture) * zoom * width
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        let center = CGPoint(x: width / 2 + x * width, y: width * aspect / 2 + y * width)
        return CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    /// Whether the picture leaves part of the story bare, where the blurred copy shows.
    func leavesGap(_ picture: CGSize) -> Bool {
        let shown = rect(picture, width: 1)
        let tolerance = 0.0005
        return shown.minX > tolerance || shown.minY > tolerance
            || shown.maxX < 1 - tolerance || shown.maxY < aspect - tolerance
    }

    /// Made once and kept: Core Image's context is costly to make and safe to share.
    private static let blurContext = CIContext(options: [.cacheIntermediates: false])

    /// The story as one picture, as the viewer shows it: the picture where it was framed, over a blurred
    /// and darkened copy of itself wherever it leaves the story bare. Up to `NetworkImage.maxSide` on the
    /// long side, less when the picture would only be stretched, and written as any picture is (upright,
    /// JPEG, nothing but pixels). Nil if the picture can't be read or drawn; the caller sends it as picked.
    @concurrent static func render(_ image: NetworkImage, frame: StoryFrame) async -> NetworkImage? {
        guard frame.aspect > 0,
              let source = CGImageSourceCreateWithData(image.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let picture = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        let pictureSize = CGSize(width: picture.width, height: picture.height)
        let side = Double(NetworkImage.maxSide)
        var width = frame.aspect >= 1 ? side / frame.aspect : side
        // No bigger than the picture's own pixels reach, down to half the network's longest side.
        let stretch = frame.rect(pictureSize, width: width).width / pictureSize.width
        if stretch > 1 { width /= min(stretch, 2) }
        let pixelWidth = max(1, Int(width.rounded()))
        let pixelHeight = max(1, Int((width * frame.aspect).rounded()))
        width = Double(pixelWidth)
        let space = picture.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)
            ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        let height = Double(pixelHeight)
        // Core Graphics counts y up from the bottom; the frame counts it down from the top.
        func flipped(_ rect: CGRect) -> CGRect {
            CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
        }
        if frame.leavesGap(pictureSize) {
            let filling = StoryFrame(aspect: frame.aspect).rect(pictureSize, width: width)
            if let backdrop = blurred(picture, filling: filling, story: CGSize(width: width, height: height), space: space) {
                context.draw(backdrop, in: CGRect(x: 0, y: 0, width: width, height: height))
            } else {
                context.draw(picture, in: flipped(filling))
            }
            context.setFillColor(gray: 0, alpha: backdropShade)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        context.draw(picture, in: flipped(frame.rect(pictureSize, width: width)))
        guard let drawn = context.makeImage() else { return nil }
        return NetworkImage(cgImage: drawn, orientation: .up)
    }

    /// The picture filling the story, blurred, drawn small (an eighth of the story) since a blur needs no
    /// detail, and scaled back up by the caller.
    private static func blurred(_ picture: CGImage, filling: CGRect, story: CGSize, space: CGColorSpace) -> CGImage? {
        let shrink = 1.0 / 8
        let small = CGRect(x: 0, y: 0, width: max(1, (story.width * shrink).rounded()), height: max(1, (story.height * shrink).rounded()))
        let place = CGAffineTransform(scaleX: filling.width * shrink / Double(picture.width), y: filling.height * shrink / Double(picture.height))
            .concatenating(CGAffineTransform(translationX: filling.minX * shrink, y: (story.height - filling.maxY) * shrink))
        let output = CIImage(cgImage: picture)
            .transformed(by: place)
            .clampedToExtent()
            .applyingGaussianBlur(sigma: backdropBlur * small.width)
            .cropped(to: small)
        return blurContext.createCGImage(output, from: small, format: .RGBA8, colorSpace: space)
    }
}
