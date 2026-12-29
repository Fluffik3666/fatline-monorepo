import CoreGraphics
import Foundation
import ImageIO
import Observation
import UIKit

/// The story composer's pictures at full size, for the one filling the sheet. A picture is decoded off the
/// main actor as it comes to show, at its own size (it fills the sheet, which is larger than it on a phone,
/// so nothing smaller would be as sharp), and only the last few shown are kept. The strip's thumbnail stands
/// in for the moment a decode takes.
///
/// What clears it: a picture removed or shared (`forget`), more than `kept` shown (the oldest goes),
/// and the composer closing, which lets this go.
@MainActor @Observable
final class StoryPreviews {
    /// The one showing, the one before it, and the next, so going back and forth in the strip is sharp at once.
    static let kept = 3

    private(set) var images: [UUID: CGImage] = [:]
    @ObservationIgnored private var order: [UUID] = []
    @ObservationIgnored private var loading: Set<UUID> = []

    func image(_ id: UUID) -> CGImage? { images[id] }

    /// Decodes the picture `id`'s bytes away from the main actor, if it isn't kept or on its way.
    func load(_ id: UUID, data: Data) async {
        if images[id] != nil {
            touch(id)
            return
        }
        guard loading.insert(id).inserted else { return }
        defer { loading.remove(id) }
        guard let image = await Self.decode(data) else { return }
        images[id] = image
        touch(id)
        while order.count > Self.kept {
            images[order.removeFirst()] = nil
        }
    }

    func forget(_ id: UUID) {
        images[id] = nil
        order.removeAll { $0 == id }
    }

    private func touch(_ id: UUID) {
        order.removeAll { $0 == id }
        order.append(id)
    }

    /// The picture's pixels, decoded now, here, rather than when it's first drawn on the main thread.
    @concurrent nonisolated static func decode(_ data: Data) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}

extension CGImagePropertyOrientation {
    /// The same turn as UIKit names it, one for one, as Apple's documentation maps them.
    init(_ orientation: UIImage.Orientation) {
        self = switch orientation {
        case .up: .up
        case .upMirrored: .upMirrored
        case .down: .down
        case .downMirrored: .downMirrored
        case .left: .left
        case .leftMirrored: .leftMirrored
        case .right: .right
        case .rightMirrored: .rightMirrored
        @unknown default: .up
        }
    }
}
