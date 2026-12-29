import SwiftUI

/// A link the network read, in a quiet card. A wide picture goes across the top, over the title on two lines
/// and the site; a square or small picture, or none, makes one row; a post on X shows as a quoted post does
/// (`QuoteCard`). Clicking or tapping it opens the link.
struct NetworkLinkCard: View {
    let card: NetworkModel.LinkCard
    var highlighted = false

    var body: some View {
        Link(destination: card.url) {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(highlighted ? FatlineStyle.paper : FatlineStyle.quiet)
                .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                .foregroundStyle(FatlineStyle.ink)
                .contentShape(.rect(cornerRadius: FatlineStyle.cardRadius))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(card.title ?? host), \(host)")
    }

    private var host: String { card.url.host() ?? card.url.absoluteString }

    @ViewBuilder private var content: some View {
        if let post = card.xPost {
            XPostCard(post: post, host: host, highlighted: highlighted)
        } else if card.isWide, let image = card.image {
            VStack(alignment: .leading, spacing: 0) {
                QuotePicture(url: image, highlighted: highlighted, ratio: FatlineStyle.linkPictureRatio)
                VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                    if let words = card.title ?? card.description {
                        Text(verbatim: words)
                            .font(FatlineStyle.postStrong)
                            .lineSpacing(FatlineStyle.bodyLineSpacing)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(verbatim: host)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .lineLimit(1)
                }
                .padding(FatlineStyle.groupGap)
            }
        } else {
            LinkRow(card: card, host: host, highlighted: highlighted)
        }
    }
}

/// A link with a square or small picture, or none: the 56-point picture beside the title, two lines of
/// the description, and the site.
private struct LinkRow: View {
    let card: NetworkModel.LinkCard
    let host: String
    let highlighted: Bool
    @State private var loaded: (identity: String, image: CGImage)?

    private static let pictureSide: CGFloat = 56 // layout-ok: the card's picture
    private static let maxPixels = Int(pictureSide) * 2

    var body: some View {
        let identity = card.image.map(CastImages.identity)
        let shown = loaded.flatMap { $0.identity == identity ? $0.image : nil }
            ?? card.image.flatMap { CastImages.cached($0, maxPixels: Self.maxPixels) }
        HStack(spacing: FatlineStyle.groupGap) {
            if card.image != nil {
                ZStack {
                    Rectangle().fill(highlighted ? FatlineStyle.quiet : FatlineStyle.paper)
                    if let shown {
                        Image(decorative: shown, scale: 1).resizable().interpolation(.high).scaledToFill()
                    }
                }
                .frame(width: Self.pictureSide, height: Self.pictureSide)
                .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            }
            VStack(alignment: .leading, spacing: 2) { // layout-ok: a title and its lines read as one
                if let title = card.title {
                    Text(verbatim: title)
                        .font(FatlineStyle.bodyStrong)
                        .lineLimit(1)
                }
                if let description = card.description {
                    // Lines a post on X kept read as one paragraph here.
                    Text(verbatim: description.replacingOccurrences(of: "\n", with: " "))
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .lineLimit(2)
                }
                Text(verbatim: host)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(FatlineStyle.groupGap)
        .task(id: identity) {
            guard let url = card.image, let identity else { return }
            if let shown {
                // Kept, so the memory dropping it can't take it off screen (`CastImages.cached`).
                if loaded?.identity != identity { loaded = (identity, shown) }
                return
            }
            if let image = await CastImages.load(url, maxPixels: Self.maxPixels) {
                loaded = (identity, image)
            }
        }
    }
}

/// A post on X, as a quoted post is laid out (`QuoteCard`): the author's picture, name and handle on one
/// line, the text with its lines, cut at six, and the post's photo to the card's edges at 16:9. A post
/// with a photo doesn't say who wrote it with a picture, so the author's is made from the handle.
private struct XPostCard: View {
    let post: XPost
    let host: String
    let highlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                HStack(spacing: FatlineStyle.itemGap) {
                    CastAvatar(url: post.avatar, handle: post.handle, background: highlighted ? FatlineStyle.quiet : FatlineStyle.paper,
                               size: FatlineStyle.quoteAvatarSize, initials: 1, generatesFromHandle: true)
                        .accessibilityHidden(true)
                    Text("\(Text(verbatim: post.name).font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.ink))\(Text(verbatim: " @\(post.handle) · \(host)").foregroundStyle(FatlineStyle.secondary))")
                        .font(FatlineStyle.meta)
                        .lineLimit(1)
                }
                if let text = post.text {
                    Text(verbatim: text)
                        .font(FatlineStyle.post)
                        .lineSpacing(FatlineStyle.bodyLineSpacing)
                        .lineLimit(FatlineStyle.quoteLines)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(FatlineStyle.groupGap)
            if let photo = post.photo {
                QuotePicture(url: photo, highlighted: highlighted)
            }
        }
    }
}
