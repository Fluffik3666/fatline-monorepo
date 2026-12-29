import SwiftUI

/// The poll whose voters are showing, with its options and counts as the post shows them.
struct NetworkVotersTarget: Identifiable, Hashable {
    let post: NetworkPost
    let poll: NetworkPost.Poll

    var id: String { post.hash }
}

extension View {
    /// Shows who voted for `target`. A voter's row opens their card once the sheet has gone, so a second
    /// sheet doesn't open over a leaving one.
    func votersSheet(_ target: Binding<NetworkVotersTarget?>) -> some View {
        modifier(VotersSheetHost(target: target))
    }
}

private struct VotersSheetHost: ViewModifier {
    @Binding var target: NetworkVotersTarget?

    @Environment(\.openMember) private var openMember
    /// What to do once the sheet has gone.
    @State private var afterward: (() -> Void)?

    func body(content: Content) -> some View {
        content.sheet(item: $target, onDismiss: {
            afterward?()
            afterward = nil
        }) { shown in
            NetworkVotersSheet(post: shown.post, poll: shown.poll, openMember: { fid in
                afterward = { openMember?(fid) }
                target = nil
            })
        }
    }
}

/// Who voted: a section per option, in order, each with the option and its
/// count from the post, then who chose it, newest first, you first in yours. An option nobody chose shows
/// its header and count alone. Read when it opens and never kept, since votes move. Loading and failing
/// look as Liked by's do (`NetworkLikersSheet`).
struct NetworkVotersSheet: View {
    let post: NetworkPost
    let poll: NetworkPost.Poll
    let openMember: (UInt64) -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var voters: [NetworkVoters.Voter] = []
    @State private var loaded = false
    @State private var failure: String?

    var body: some View {
        let total = NetworkPolls.total(poll)
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: FatlineStyle.groupGap) {
                    if let failure, loaded {
                        Text(failure)
                            .font(FatlineStyle.body)
                            .foregroundStyle(FatlineStyle.danger)
                            .padding(.vertical, FatlineStyle.sectionGap)
                    }
                    ForEach(poll.options.indices, id: \.self) { index in
                        section(index)
                    }
                }
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.bottom, FatlineStyle.sectionGap)
            }
            .fatlineTitle(NetworkPolls.countText(total))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .background(FatlineStyle.paper.ignoresSafeArea())
        }
        .presentationDetents([.medium, .large])
        .task { await load() }
    }

    private func section(_ index: Int) -> some View {
        let count = poll.counts.indices.contains(index) ? poll.counts[index] : 0
        let chose = chosen(index)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: FatlineStyle.itemGap) {
                Text(verbatim: poll.options[index])
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(FatlineStyle.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(count, format: .number)
                    .font(FatlineStyle.meta)
                    .monospacedDigit()
                    .foregroundStyle(FatlineStyle.secondary)
            }
            .padding(.top, FatlineStyle.groupGap)
            .padding(.bottom, FatlineStyle.castGap)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            FatlineDivider()
            if !loaded {
                ForEach(0..<min(count, 3), id: \.self) { _ in skeletonRow }
            } else {
                ForEach(chose) { voter in row(voter) }
            }
        }
    }

    /// Who chose an option, newest first, you first. Your vote shows here as the poll has it, whether or
    /// not the network's list has caught up.
    private func chosen(_ index: Int) -> [NetworkVoters.Voter] {
        let own = model.ownFID
        let others = voters.filter { $0.option == index && $0.fid != own }
        guard let own, poll.voted == index else { return others }
        let you = voters.first { $0.fid == own }
            ?? NetworkVoters.Voter(fid: own, username: model.handle(for: own), avatar: model.member(fid: own)?.avatar, option: index, time: 0)
        return [you] + others
    }

    private func row(_ voter: NetworkVoters.Voter) -> some View {
        let isYou = voter.fid == model.ownFID
        let name = model.handle(for: voter.fid, named: voter.username)
        return Button { openMember(voter.fid) } label: {
            HStack(spacing: FatlineStyle.itemGap) {
                CastAvatar(url: voter.avatar.flatMap { link in model.selectedHost.flatMap { FeedCast.networkMediaURL(link, host: $0) } },
                           handle: name, size: FatlineStyle.voterFace, generated: GeneratedPicture(handle: name))
                    .frame(width: FatlineStyle.voterFace, height: FatlineStyle.voterFace)
                    .screenshotHiddenPicture(size: FatlineStyle.voterFace)
                    .accessibilityHidden(true)
                Text(verbatim: isYou ? "You" : name)
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: FatlineStyle.buttonHitHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows their profile")
    }

    private var skeletonRow: some View {
        HStack(spacing: FatlineStyle.itemGap) {
            Circle()
                .fill(FatlineStyle.quiet)
                .frame(width: FatlineStyle.voterFace, height: FatlineStyle.voterFace)
            Capsule()
                .fill(FatlineStyle.quiet)
                .frame(width: FatlineStyle.skeletonNameWidth, height: FatlineStyle.skeletonLineHeight)
            Spacer(minLength: 0)
        }
        .frame(minHeight: FatlineStyle.buttonHitHeight)
        .accessibilityHidden(true)
    }

    private func load() async {
        guard let origin = model.selected else { return }
        do {
            voters = try await model.voters(of: post)
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
            model.reportShown(error, on: origin)
        }
        loaded = true
    }
}
