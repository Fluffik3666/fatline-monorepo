import SwiftUI

/// A poll under its question: a bar per option with the faces of who chose
/// it and its count, from the start. The bars keep their outline until you vote; then yours fills darker,
/// its label and count semibold. Tapping a bar votes for it or moves your vote there; tapping yours does
/// nothing. Under the bars, the vote count opens who voted. It carries its own sheet, so every row that
/// shows a poll can open it.
struct NetworkPollBars: View {
    let post: NetworkPost
    let poll: NetworkPost.Poll
    /// As a bar is tapped, before the network has it, for a list that reads its own copy after (`voted`).
    var voting: () -> Void = {}
    /// After a vote goes through, for a list that holds its own copy of the post.
    var voted: () async -> Void = {}

    @Environment(NetworkModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The poll as tapped, shown until the network's answer replaces it.
    @State private var pending: NetworkPost.Poll?
    /// Taps so far, so only the last one's answer clears `pending`.
    @State private var taps = 0
    @State private var voters: NetworkVotersTarget?

    private var shown: NetworkPost.Poll { pending ?? poll }

    var body: some View {
        let shown = shown
        let total = NetworkPolls.total(shown)
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: FatlineStyle.itemGap) {
                ForEach(shown.options.indices, id: \.self) { index in
                    bar(index, in: shown, total: total)
                }
            }
            countLine(total, poll: shown)
                .padding(.top, FatlineStyle.itemGap)
        }
        .votersSheet($voters)
    }

    private func bar(_ index: Int, in poll: NetworkPost.Poll, total: Int) -> some View {
        let mine = poll.voted == index
        let count = poll.counts.indices.contains(index) ? poll.counts[index] : 0
        let share = total > 0 ? CGFloat(count) / CGFloat(total) : 0
        let shape = RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous)
        let weight = mine ? FatlineStyle.postStrong : FatlineStyle.post
        return Button { vote(index) } label: {
            HStack(spacing: FatlineStyle.itemGap) {
                Text(verbatim: poll.options[index])
                    .font(weight)
                    .foregroundStyle(FatlineStyle.ink)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                let faces = faces(index, in: poll)
                if !faces.isEmpty {
                    HStack(spacing: -FatlineStyle.faceOverlap) {
                        ForEach(faces, id: \.self) { fid in
                            NetworkMemberFace(fid: fid, size: FatlineStyle.faceSize)
                                .padding(FatlineStyle.faceRing)
                                .background { FatlineRowPaper().clipShape(.circle) }
                        }
                    }
                    .padding(.horizontal, -FatlineStyle.faceRing)
                }
                Text(count, format: .number)
                    .font(weight)
                    .monospacedDigit()
                    .foregroundStyle(FatlineStyle.ink)
                    .contentTransition(.numericText(value: Double(count)))
                    .frame(minWidth: FatlineStyle.pollCountWidth, alignment: .trailing)
            }
            .padding(.vertical, FatlineStyle.itemGap)
            .padding(.horizontal, FatlineStyle.groupGap)
            .frame(minHeight: FatlineStyle.pollBarHeight)
            .background(alignment: .leading) {
                GeometryReader { geometry in
                    shape
                        .fill(mine ? FatlineStyle.outline : FatlineStyle.quiet)
                        .frame(width: geometry.size.width * share)
                        .animation(reduceMotion ? nil : FatlineStyle.pollFill, value: share)
                }
            }
            .overlay {
                shape
                    .strokeBorder(FatlineStyle.outline, lineWidth: 1)
                    .opacity(poll.voted == nil ? 1 : 0)
                    .animation(reduceMotion ? nil : FatlineStyle.pollOutline, value: poll.voted == nil)
            }
            .clipShape(shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: poll.options[index]))
        .accessibilityValue(count == 1 ? "1 vote" : "\(count) votes")
        .accessibilityAddTraits(mine ? .isSelected : [])
        .accessibilityIdentifier("network-poll-option-\(index)")
    }

    /// Who chose an option, as faces: up to three others in the order the network sent them, and yours
    /// first on the one you chose, whether or not the network named you.
    private func faces(_ index: Int, in poll: NetworkPost.Poll) -> [UInt64] {
        let own = model.ownFID
        let sent = poll.fids.indices.contains(index) ? poll.fids[index] : []
        let others = Array(sent.filter { $0 != own }.prefix(FatlineStyle.pollFaces))
        guard poll.voted == index, let own else { return others }
        return [own] + others
    }

    /// "No votes yet", "1 vote" or "N votes", 13 on a 20 line. With a vote it opens who voted, with a
    /// 44-point target that doesn't move the rows around it.
    @ViewBuilder private func countLine(_ total: Int, poll: NetworkPost.Poll) -> some View {
        let words = Text(verbatim: NetworkPolls.countText(total))
            .font(FatlineStyle.meta)
            .monospacedDigit()
            .foregroundStyle(FatlineStyle.secondary)
            .frame(minHeight: FatlineStyle.metaLineHeight, alignment: .leading)
        if total > 0 {
            let reach = (FatlineStyle.buttonHitHeight - FatlineStyle.metaLineHeight) / 2
            Button { voters = NetworkVotersTarget(post: post, poll: poll) } label: {
                words
                    .padding(.vertical, reach)
                    .padding(.trailing, FatlineStyle.itemGap)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .padding(.vertical, -reach)
            .accessibilityHint("Shows who voted")
            .accessibilityIdentifier("network-poll-votes")
        } else {
            words
        }
    }

    /// A tick on a vote; a warning as one that didn't go through goes back, and
    /// Home's banner says why, as after a like.
    private func vote(_ index: Int) {
        let current = shown
        guard current.voted != index, let origin = model.selected else { return }
        Platform.haptic(.pick)
        pending = NetworkPolls.voting(current, option: index, fid: origin.fid)
        taps += 1
        let tap = taps
        voting()
        Task {
            let sent = await model.vote(post, option: index, on: origin)
            guard model.isSelected(origin) else { return }
            await voted()
            // Only the last tap's answer shows the poll as the network has it, as with likes.
            guard tap == taps else { return }
            pending = nil
            if !sent { Platform.haptic(.problem) }
        }
    }
}
