import SwiftUI

/// What every drawing of a network's mark shares: its letter and its picture.
enum NetworkMarkImage {
    static func letter(_ name: String) -> String {
        String(name.first.map(String.init) ?? "?").uppercased()
    }

    /// One size for every mark, so they share a cached copy: sharp at 76 points on a Retina screen.
    static let iconPixels = 256
    /// The app switcher's larger mark (SwitcherCover): sharp at 120 points at 3x.
    static let switcherPixels = 384

    /// A network's picture link, if it's one the app will load: HTTPS on a public host.
    static func iconURL(_ link: String?) -> URL? {
        #if DEBUG && targetEnvironment(simulator)
        // A network run on this Mac, for screenshots with a logo.
        if let link, link.hasPrefix("http://localhost:") { return URL(string: link) }
        #endif
        return link.flatMap(FeedCast.imageURL)
    }

    /// The picture, if a mark on screen has loaded it already: at `pixels`, or else the usual size.
    @MainActor static func cached(_ icon: String?, pixels: Int = iconPixels) -> CGImage? {
        iconURL(icon).flatMap { url in
            CastImages.cached(url, maxPixels: pixels) ?? CastImages.cached(url, maxPixels: iconPixels)
        }
    }
}

/// A network's mark: its picture, its picture for dark mode on a dark screen where it has one, or its
/// first letter on a rounded square until the picture loads or when it has none.
struct NetworkMark: View {
    let name: String
    var icon: String? = nil
    /// The network's picture for dark mode, drawn in place of `icon` on a dark screen.
    var iconDark: String? = nil
    var size = FatlineStyle.avatarSize
    var dot = false
    /// False draws the letter quietly, as for a network that isn't the one showing.
    var filled = true
    /// How large a copy of the picture to draw, for a mark larger than 76 points.
    var pixels = NetworkMarkImage.iconPixels
    /// The picture, already loaded by whoever draws the mark, for a mark that must show it at once.
    var ready: CGImage? = nil

    /// The picture this mark loaded, with the icon it's for, so a mark that moves to another network
    /// never draws the last one's while the new one loads.
    @State private var loaded: (icon: String, image: CGImage)?
    @Environment(\.colorScheme) private var colorScheme

    /// The picture's link for this screen: the dark mode one on a dark screen, where there is one.
    private var shown: String? { colorScheme == .dark ? iconDark ?? icon : icon }

    private var picture: CGImage? {
        (loaded?.icon == shown ? loaded?.image : nil) ?? ready ?? NetworkMarkImage.cached(shown, pixels: pixels)
    }

    var body: some View {
        Group {
            if let picture {
                // In full color in a toolbar button too, where the system would draw it as a template.
                Image(decorative: picture, scale: 1)
                    .renderingMode(.original)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: size * FatlineStyle.markRadiusRatio, style: .continuous))
            } else {
                // Drawn as an image: the top bar gives a button with text in it a capsule, and a picture round glass.
                Image(size: CGSize(width: size, height: size)) { context in
                    let tile = CGRect(x: 0, y: 0, width: size, height: size)
                    context.fill(Path(roundedRect: tile, cornerRadius: size * FatlineStyle.markRadiusRatio, style: .continuous),
                                 with: .color(filled ? FatlineStyle.action : FatlineStyle.quiet))
                    let letter = Text(verbatim: NetworkMarkImage.letter(name))
                        .font(.custom("Inter-SemiBold", fixedSize: size * FatlineStyle.markLetterRatio)) // The tile doesn't grow with Dynamic Type, so neither does its letter.
                        .foregroundStyle(filled ? FatlineStyle.actionInk : FatlineStyle.ink)
                    context.draw(letter, at: CGPoint(x: tile.midX, y: tile.midY))
                }
                .renderingMode(.original)
            }
        }
        .unreadDot(dot, inset: -3) // layout-ok: the dot sits over the mark's corner
        .accessibilityHidden(true)
        .task(id: shown) {
            guard let icon = shown, let url = NetworkMarkImage.iconURL(icon) else { loaded = nil; return }
            // Already in memory at this size, as when the switcher opens: kept, with nothing to load.
            // Only this size: the 256 px copy `cached` falls back to would leave a larger mark soft.
            if let hit = CastImages.cached(url, maxPixels: pixels) {
                loaded = (icon, hit)
                return
            }
            guard let image = await CastImages.load(url, maxPixels: pixels) else { return }
            loaded = (icon, image)
            // The switcher's menu draws from the cache, so it has the picture next time it opens.
        }
    }
}

extension View {
    /// The unread dot at the top trailing corner, `inset` in from it: ink for news, or `color`, such as
    /// the mention green for someone in the Lobby.
    func unreadDot(_ shown: Bool, inset: CGFloat, color: Color = FatlineStyle.ink) -> some View {
        overlay(alignment: .topTrailing) {
            if shown {
                Circle()
                    .fill(color)
                    .frame(width: FatlineStyle.unreadDot, height: FatlineStyle.unreadDot)
                    .padding(FatlineStyle.unreadRing / 2)
                    .background(FatlineStyle.paper, in: .circle)
                    .padding(inset)
                    .accessibilityHidden(true)
            }
        }
    }
}
