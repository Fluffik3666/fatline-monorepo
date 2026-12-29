import SwiftUI

// One motion per container and no stagger, since these are seen often; what leaves frees its space as the
// rows below close it; and a picture from the network fades in where a cached one is simply there. The curves
// are in FatlineStyle.

extension AnyTransition {
    /// A row leaving, as a deleted post does: it folds up from its bottom edge as it fades, so the rows
    /// below, moving up on the same curve, close the gap with it. Arriving, it's there at once.
    static var fatlineFold: AnyTransition {
        .asymmetric(insertion: .identity,
                    removal: .modifier(active: FatlineFold(shown: 0), identity: FatlineFold(shown: 1)).combined(with: .opacity))
    }

    /// A row opened in place, under the rows below it (`fatlineInPlace()`): there at once, uncovered as
    /// they move down, so the replies' container opens with its replies already in it. Folding, it fades
    /// as they move up over it.
    static var fatlineInPlace: AnyTransition { .asymmetric(insertion: .identity, removal: .opacity) }
}

/// Shows the top `shown` of a view, from 0 to 1, without squashing what's in it. Whole, it adds nothing,
/// so a row at rest carries no mask to draw through.
struct FatlineFold: ViewModifier, Animatable {
    var shown: CGFloat

    nonisolated var animatableData: CGFloat {
        get { shown }
        set { shown = newValue }
    }

    func body(content: Content) -> some View {
        if shown < 1 {
            content.mask(alignment: .top) {
                Rectangle().scaleEffect(x: 1, y: max(shown, 0.001), anchor: .top)
            }
        } else {
            content
        }
    }
}

extension View {
    /// A row opened in place under a reply, or by "Show more": drawn under the rows below it, which
    /// uncover it as they move down and cover it as they move back (`fatlineInPlace`).
    func fatlineInPlace() -> some View {
        transition(.fatlineInPlace).zIndex(-1)
    }
}

extension CastImages {
    /// How a picture that wasn't there on its first frame comes in: fading over `pictureIn` from the
    /// network, at once when it was read from this iPhone's cache in a frame or so.
    static func arrival(since started: ContinuousClock.Instant) -> Animation? {
        ContinuousClock.now - started < FatlineStyle.pictureQuick ? nil : FatlineStyle.pictureIn
    }
}
