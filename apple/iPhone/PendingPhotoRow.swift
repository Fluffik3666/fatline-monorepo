import ImageIO
import SwiftUI

/// A photo post on its way: a full-brightness row at the top of Home on frame 0 after the composer closes,
/// quiet inline status in the timestamp slot ("Sending…" / "Sending 2 of 3…" / "Not sent"), a 3 pt hairline
/// progress bar tucked along the photo's bottom edge, and inline Retry / Delete pills on failure.
struct PendingPhotoRow: View {
    let pending: NetworkModel.PendingPost
    let avatarURL: URL?
    let handle: String
    let retry: () -> Void
    let delete: () -> Void

    @State private var previews: [CGImage] = []

    var body: some View {
        HStack(alignment: .top, spacing: FatlineStyle.avatarGap) {
            CastAvatar(url: avatarURL, handle: handle)
                .padding(.top, FatlineStyle.avatarTopInset)
            VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                HStack(alignment: .firstTextBaseline, spacing: FatlineStyle.avatarGap) {
                    Text(verbatim: handle)
                        .font(FatlineStyle.postStrong)
                        .foregroundStyle(FatlineStyle.ink)
                        .lineLimit(1)
                    Text(verbatim: pending.statusText)
                        .font(pending.failure != nil ? FatlineStyle.metaStrong : FatlineStyle.meta)
                        .foregroundStyle(pending.failure != nil ? FatlineStyle.danger : FatlineStyle.secondary)
                        .lineLimit(1)
                }
                if !pending.text.isEmpty {
                    Text(verbatim: pending.text)
                        .font(FatlineStyle.post)
                        .foregroundStyle(FatlineStyle.ink)
                        .lineSpacing(FatlineStyle.bodyLineSpacing)
                }
                photos
                if let problem = pending.failure {
                    Text(verbatim: problem)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                    HStack(spacing: FatlineStyle.itemGap) {
                        Button(action: retry) {
                            Text("Retry")
                                .font(FatlineStyle.metaStrong)
                                .foregroundStyle(FatlineStyle.actionInk)
                                .padding(.horizontal, FatlineStyle.rowPadding)
                                .frame(height: FatlineStyle.compactButtonHeight)
                                .background(FatlineStyle.action, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        }
                        .buttonStyle(FatlinePress())
                        Button(action: delete) {
                            Text("Delete")
                                .font(FatlineStyle.metaStrong)
                                .foregroundStyle(FatlineStyle.ink)
                                .padding(.horizontal, FatlineStyle.rowPadding)
                                .frame(height: FatlineStyle.compactButtonHeight)
                                .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        }
                        .buttonStyle(FatlinePress())
                    }
                    .padding(.top, FatlineStyle.avatarTopInset)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, FatlineStyle.postTop)
        .padding(.bottom, FatlineStyle.rowPadding)
        .padding(.horizontal, FatlineStyle.screenGutter)
        .task(id: pending.id) {
            if previews.isEmpty {
                previews = pending.images.compactMap { Self.thumbnail(from: $0.data) }
            }
        }
    }

    @ViewBuilder private var photos: some View {
        if previews.count == 1, let first = previews.first {
            let ratio = max(CGFloat(first.width) / CGFloat(max(first.height, 1)), FatlineStyle.singlePictureTallest)
            Color.clear
                .aspectRatio(ratio, contentMode: .fit)
                .overlay {
                    Image(decorative: first, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
                .overlay(alignment: .bottom) { progressBar }
                .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                .frame(maxWidth: (FatlineStyle.singlePictureHeight * ratio).rounded(), alignment: .leading)
        } else if previews.count > 1 {
            ScrollView(.horizontal) {
                HStack(spacing: FatlineStyle.itemGap) {
                    ForEach(previews.indices, id: \.self) { idx in
                        let img = previews[idx]
                        let height = FatlineStyle.pictureRowHeight
                        let ratio = min(max(CGFloat(img.width) / CGFloat(max(img.height, 1)), FatlineStyle.pictureRowTallest), FatlineStyle.pictureRowWidest)
                        Color.clear
                            .frame(width: (height * ratio).rounded(), height: height)
                            .overlay {
                                Image(decorative: img, scale: 1)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            }
                            .overlay(alignment: .bottom) {
                                if idx == 0 { progressBar }
                            }
                            .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }

    /// 3 pt hairline bar tucked along the bottom edge of the photo clip.
    private var progressBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.black.opacity(0.22))
                Rectangle()
                    .fill(pending.failure != nil ? FatlineStyle.danger : FatlineStyle.pictureInk)
                    .frame(width: geo.size.width * CGFloat(pending.failure != nil ? 1.0 : max(0.08, min(1.0, pending.progress))))
                    .animation(.easeOut(duration: 0.2), value: pending.progress)
            }
        }
        .frame(height: 3) // layout-ok: hairline progress bar inside photo clip
    }

    private nonisolated static func thumbnail(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 960,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
