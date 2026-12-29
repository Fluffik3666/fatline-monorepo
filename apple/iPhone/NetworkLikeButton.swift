import SwiftUI

/// The heart and its count. In a row both like, since the count sits 4 points from the heart, where a tap
/// meant for one would open who liked. On an opened post the count opens who liked. An emoji reaction an
/// older build sent shows as a heart.
struct NetworkLikeButton: View {
    let post: NetworkPost
    var inset: CGFloat = 0
    /// Whether the count opens who liked, rather than liking as the heart does.
    var opensLikers = false
    var liking: () -> Void = {}
    var liked: (@MainActor () async -> Void)?

    @Environment(NetworkModel.self) private var model
    @State private var pending: LikeSummary?
    @State private var sequence = 0
    @State private var bounces = 0
    @State private var people: NetworkLikersTarget?

    var body: some View {
        let summary = pending ?? LikeSummary(post)
        HStack(spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 0) {
                    Image(systemName: summary.liked ? "heart.fill" : "heart")
                        .font(FatlineStyle.actionGlyph)
                        .foregroundStyle(summary.liked ? FatlineStyle.action : FatlineStyle.tertiary)
                        .transaction(value: summary.liked) { $0.animation = nil }
                        .symbolEffect(.bounce.up, options: .nonRepeating, value: bounces)
                        .padding(.leading, FatlineStyle.groupGap)
                        .padding(.trailing, FatlineStyle.actionIconGap)
                    if !opensLikers, summary.total > 0 { count(summary.total) }
                }
                .frame(minWidth: opensLikers ? nil : FatlineStyle.actionSlotWidth, minHeight: FatlineStyle.buttonHitHeight, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(FatlinePress())
            .accessibilityLabel(summary.liked ? "Unlike" : "Like")
            .accessibilityValue(summary.total == 1 ? "1 like" : "\(summary.total) likes")
            if opensLikers, summary.total > 0 {
                Button { people = NetworkLikersTarget(post: post, count: summary.total) } label: {
                    count(summary.total)
                        .frame(minWidth: FatlineStyle.buttonHitHeight, minHeight: FatlineStyle.buttonHitHeight, alignment: .leading)
                        .contentShape(.rect)
                }
                .accessibilityLabel("Liked by, \(summary.total)")
                .buttonStyle(FatlinePress())
            }
        }
        // Keep the same icon position as Reply, including in the opened post.
        .padding(.leading, inset - FatlineStyle.groupGap)
        .frame(minWidth: FatlineStyle.actionSlotWidth, alignment: .leading)
        .likersSheet($people)
    }

    private func count(_ total: Int) -> some View {
        Text("\(total)")
            .monospacedDigit()
            .contentTransition(.numericText(value: Double(total)))
            .animation(FatlineStyle.countRoll, value: total)
    }

    private func toggle() {
        var summary = pending ?? LikeSummary(post)
        let wasLiked = summary.liked
        if !wasLiked {
            Platform.haptic(.pick)
            bounces += 1
        }
        summary.toggle()
        pending = summary
        sequence += 1
        let tap = sequence
        liking()
        Task {
            let sent = await model.toggleLike(post, liked: wasLiked, reread: liked)
            guard tap == sequence else { return }
            pending = nil
            if !sent { Platform.haptic(.problem) }
        }
    }
}
