import UIKit

/// The screen as it is, drawn by the app itself, for "Attach this screen" on an @feedback post. A network
/// that hides posts or names from screenshots (ScreenshotHiding) leaves members no way to show a bug, so the
/// app draws the screen the composer or the reply card opened over, hidden parts and all, and offers it as a
/// picture. Hiding stays on everywhere else: the picture goes only where the member puts it, a post on the
/// same network.
@MainActor
enum ScreenDrawing {
    /// The foreground window as it shows now, no more than `NetworkImage.maxSide` pixels on its long side,
    /// so it posts as drawn. Nil without a window on screen.
    ///
    /// Call it from an action, such as a tap, never from inside a view update (`onChange`): there the marks
    /// it lifts don't reach the screen, and the drawing leaves out what the network hides.
    static func now() -> UIImage? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })?
            .keyWindow else { return nil }
        let bounds = window.bounds
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(window.screen.scale, CGFloat(NetworkImage.maxSide) / max(bounds.width, bounds.height))
        // No transparency, so it posts as a JPEG.
        format.opaque = true
        return ScreenshotHiding.revealed {
            // The lifted marks go to the screen first, which draws what it shows: drawing after a screen
            // update instead came out black when called in the middle of one.
            CATransaction.flush()
            return UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
                _ = window.drawHierarchy(in: bounds, afterScreenUpdates: false)
            }
        }
    }
}
