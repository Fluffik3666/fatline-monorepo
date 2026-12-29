import SwiftUI
import UIKit

// Pinching a story's picture: two fingers zoom it about the point between them and pan it
// while they're down, and it springs back when they lift. Only the picture moves; taps, the hold, the
// swipes and the reply stay as they are, since none of them takes two fingers.

/// Where the picture is while it's pinched: how big, and how far its center has moved, in points.
struct StoryZoom: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero

    static let none = StoryZoom()
}

/// The pinch's math, apart from the gesture, so it can be tested.
enum StoryPinchMath {
    /// As far in as a pinch goes.
    static let maxScale: CGFloat = 4

    /// The zoom that keeps the picture's point first under the fingers (`anchor`) under them now
    /// (`location`), at the pinch's `scale`, held between 1× and `maxScale`, and never moved so far that
    /// an edge of the picture comes inside the story (`size`). Points are in the story's own space,
    /// from its top left; the picture scales about its center.
    static func zoom(anchor: CGPoint, location: CGPoint, scale: CGFloat, size: CGSize) -> StoryZoom {
        let scale = min(max(scale, 1), maxScale)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let x = location.x - center.x - scale * (anchor.x - center.x)
        let y = location.y - center.y - scale * (anchor.y - center.y)
        return StoryZoom(scale: scale, offset: clamped(CGSize(width: x, height: y), scale: scale, size: size))
    }

    /// `offset` held to what a picture `scale` times the story's `size` can move and still cover it.
    static func clamped(_ offset: CGSize, scale: CGFloat, size: CGSize) -> CGSize {
        let room = CGSize(width: (scale - 1) * size.width / 2, height: (scale - 1) * size.height / 2)
        return CGSize(width: min(max(offset.width, -room.width), room.width),
                      height: min(max(offset.height, -room.height), room.height))
    }
}

/// The pinch itself, a UIKit recognizer as `StorySwipePan` is, so it can run beside the hold and the
/// taps: SwiftUI's `MagnifyGesture` gives no point between the fingers to zoom about.
struct StoryPinch: UIGestureRecognizerRepresentable {
    let enabled: Bool
    /// The story's size, for keeping the picture's edges outside it.
    let size: CGSize
    /// The fingers came down: the story pauses and its bars and buttons go.
    let began: () -> Void
    let changed: (StoryZoom) -> Void
    /// The fingers lifted, or the system took them.
    let ended: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPinchGestureRecognizer {
        let pinch = UIPinchGestureRecognizer()
        pinch.delegate = context.coordinator
        return pinch
    }

    func updateUIGestureRecognizer(_ recognizer: UIPinchGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPinchGestureRecognizer, context: Context) {
        let location = context.converter.localLocation
        switch recognizer.state {
        case .began:
            context.coordinator.anchor = location
            began()
        case .changed:
            // With one finger left the point between them jumps to it; hold still until it lifts.
            guard recognizer.numberOfTouches == 2, let anchor = context.coordinator.anchor else { return }
            changed(StoryPinchMath.zoom(anchor: anchor, location: location, scale: recognizer.scale, size: size))
        case .ended, .cancelled, .failed:
            context.coordinator.anchor = nil
            ended()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Where the fingers first came down, in the story's space.
        var anchor: CGPoint?

        /// Beside the hold, which the pinch ends by moving past its distance, and the taps, which a
        /// pinch's lift doesn't count as (`StoryViewer`).
        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}
