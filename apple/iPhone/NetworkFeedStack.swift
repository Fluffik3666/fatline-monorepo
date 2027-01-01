import SwiftUI

/// One conversation in the feed (docs/NETWORK.md, Conversations in the feed): the post, with its run as one
/// when its author threaded it; then one or two replies, or past two faces and "N replies" for the rest and
/// the newest, after its parent when that's another reply; joined by a line down the avatar column, only from
/// a post to a reply to it (`NetworkThread.lineAbove`). All shown replies use the same layout as the post.
struct NetworkFeedStack: View {
    let thread: NetworkThread
    /// Opens the post, with the reply that was tapped lit.
    let open: (_ lit: String?) -> Void
    /// Reply on a reply: opens that reply's own screen, answering it.
    var answer: (NetworkPost) -> Void = { _ in }

    var body: some View {
        let replies = thread.replies
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if thread.run.isEmpty || thread.post.hidden || thread.post.deleted {
                    row(thread.post, first: true, above: false, below: !replies.isEmpty)
                } else {
                    NetworkRunRow(post: thread.post, run: thread.run, open: { open(nil) }, answer: answer)
                        .threadLine(above: false, below: !replies.isEmpty)
                }
            }
            Group {
                if let behind = thread.behind, behind.count > 0 {
                    NetworkFacesRow(fids: behind.fids, count: behind.count) { open(nil) }
                } else if thread.behind == nil && thread.more {
                    NetworkShowMoreRow { open(nil) }
                }
            }
            .transition(.fatlineFold)
            ForEach(Array(replies.enumerated()), id: \.element.id) { index, reply in
                row(reply, first: false, above: thread.lineAbove(reply: index), below: thread.lineBelow(reply: index))
                    // A reply you deleted folds away as it fades, and the rows below close the gap (FatlineMotion).
                    .transition(.fatlineFold)
            }
        }
    }

    /// The line supplies the context except for a reply below a sibling.
    @ViewBuilder
    private func row(_ post: NetworkPost, first: Bool, above: Bool, below: Bool) -> some View {
        Group {
            if post.hidden {
                Button { open(nil) } label: { NetworkHiddenRow(post: post) }
                    .buttonStyle(FatlineRowPress())
            } else if post.deleted {
                Button { open(nil) } label: { NetworkDeletedRow() }
                    .buttonStyle(FatlineRowPress())
            } else if first {
                NetworkPostRow(post: post, place: .feed) { open(nil) }
            } else {
                NetworkPostRow(post: post, place: .stack, saysReplyingTo: !above && thread.namesParent(of: post),
                               open: { open(post.hash) }, reply: { answer(post) })
            }
        }
        .threadLine(above: above, below: below)
    }
}

/// A post and its run, its author's own replies continuing it, as one: one picture and name, then each post
/// as a paragraph 12 apart. Always whole: no cut or "Show more" on a post in the feed. Tapping it opens the
/// post, where each of its posts has its own Reply and Like. Under it, one Reply and Like for the whole:
/// Reply answers the run's last post, continuing the thread from its end; Like is the post's. Reply's count
/// is the replies to any of its posts but the run's own.
struct NetworkRunRow: View {
    let post: NetworkPost
    let run: [NetworkPost]
    let open: () -> Void
    /// Opens a post's own screen, answering it.
    let answer: (NetworkPost) -> Void

    @Environment(NetworkModel.self) private var model
    /// Held past a beat: the run tints as a row's menu does (`FatlineRowPress`).
    @State private var pressed = false
    /// Open beside the feed, in iPhone Duo's split.
    @Environment(\.fatlineRowLit) private var rowLit

    /// Each post in the run is a reply to the one before, so those don't count.
    private var replies: Int { max(0, NetworkLimits.total(([post] + run).map(\.replies)) - run.count) }

    var body: some View {
        // The whole run is the row, Reply and Like too, so the tint fills it; they take their own taps.
        VStack(alignment: .leading, spacing: 0) {
            posts
            NetworkFeedActions(replies: replies, post: post, reply: { answer(run.last ?? post) })
        }
        .contentShape(.rect)
        .fatlineRowButton(open, tint: $pressed)
        .accessibilityAction(named: "Open") { open() }
    }

    private var posts: some View {
        VStack(alignment: .leading, spacing: 0) {
            CastRow(cast: model.cast(for: post, underCards: true), handle: model.handle(for: post.fid),
                    topInset: FatlineStyle.postTop, bottomInset: 0, highlighted: pressed || rowLit, paintsBackground: false,
                    actionsBesideAvatar: true)
            if let poll = post.poll, NetworkModel.showsPollBars(post, underCards: true) {
                NetworkPollBars(post: post, poll: poll)
                    .padding(.leading, FatlineStyle.textColumn)
                    .padding(.trailing, FatlineStyle.gutter)
                    .padding(.top, FatlineStyle.castGap)
            }
            ForEach(run) { next in
                CastRow(cast: model.cast(for: next, underCards: true), handle: model.handle(for: next.fid),
                        topInset: FatlineStyle.groupGap, bottomInset: 0, highlighted: pressed || rowLit, paintsBackground: false,
                        continuation: true)
            }
        }
    }
}

/// In a stack, the replies behind the shown ones: up to five faces and "N replies" on the text column, with
/// the line dotted through the avatar column. On Home it opens the post. On a post's screen it opens them in
/// place, under the reply: `open` then, it says "Hide replies", and the line runs on solid into them.
struct NetworkFacesRow: View {
    let fids: [UInt64]
    let count: Int
    var open = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FatlineStyle.itemGap) {
                HStack(spacing: -FatlineStyle.faceOverlap) {
                    ForEach(fids, id: \.self) { fid in
                        NetworkMemberFace(fid: fid, size: FatlineStyle.faceSize)
                            .padding(FatlineStyle.faceRing)
                            .background { FatlineRowPaper().clipShape(.circle) }
                    }
                }
                .padding(.leading, -FatlineStyle.faceRing)
                Text(open ? "Hide replies" : count == 1 ? "1 reply" : "\(count) replies")
                    .font(FatlineStyle.postStrong)
                    .foregroundStyle(FatlineStyle.accentText)
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity, minHeight: FatlineStyle.showMoreHeight, alignment: .leading)
            .padding(.leading, FatlineStyle.textColumn)
            .contentShape(.rect)
        }
        .buttonStyle(FatlineRowPress())
        .overlay(alignment: .topLeading) {
            if open { NetworkSolidLine() } else { NetworkDottedLine() }
        }
        .accessibilityLabel(open ? "Hide replies" : count == 1 ? "1 more reply" : "\(count) more replies")
    }
}

/// The stack's line, solid, down the avatar column of a row with no avatar: a faces row whose replies
/// are open under it.
struct NetworkSolidLine: View {
    var body: some View {
        Rectangle()
            .fill(FatlineStyle.outline)
            .frame(width: FatlineStyle.threadLineWidth)
            .padding(.leading, NetworkThreadLine.x)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}

/// A member's face from the network's list, or their generated picture without one.
struct NetworkMemberFace: View {
    let fid: UInt64
    var size = FatlineStyle.faceSize

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let member = model.member(fid: fid)
        let url = model.selectedHost.flatMap { host in member?.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) } }
        CastAvatar(url: url, handle: model.handle(for: fid), size: size, initials: 1,
                   generated: GeneratedPicture(username: member?.username, fid: fid))
            .frame(width: size, height: size)
            .screenshotHiddenPicture(size: size)
            .accessibilityHidden(true)
    }
}

/// "Show more", on the text column, with the line dotted through it. The post's screen uses it too.
struct NetworkShowMoreRow: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("Show more")
                .font(FatlineStyle.postStrong)
                .foregroundStyle(FatlineStyle.accentText)
                .frame(maxWidth: .infinity, minHeight: FatlineStyle.showMoreHeight, alignment: .leading)
                .padding(.leading, FatlineStyle.textColumn)
                .contentShape(.rect)
        }
        .buttonStyle(FatlineRowPress())
        .overlay(alignment: .topLeading) { NetworkDottedLine() }
    }
}

/// The stack's line, dotted, down the avatar column of a "Show more" or faces row.
struct NetworkDottedLine: View {
    var body: some View {
        NetworkThreadLineShape()
            .stroke(FatlineStyle.outline, style: StrokeStyle(lineWidth: FatlineStyle.threadLineWidth, lineCap: .round,
                                                             dash: [0, FatlineStyle.threadLineWidth + FatlineStyle.threadLineGap]))
            .frame(width: FatlineStyle.threadLineWidth)
            .padding(.vertical, FatlineStyle.threadLineGap)
            .padding(.leading, NetworkThreadLine.x)
            .frame(maxHeight: .infinity)
            .accessibilityHidden(true)
    }
}

/// Where a deleted post or reply was: an empty dashed circle where a post row has its avatar, so a stack's
/// line meets it, and one line.
struct NetworkDeletedRow: View {
    /// Where the circle's top sits: under a stack's line, or a screen's own post.
    var top = NetworkThreadLine.avatarTop

    var body: some View {
        HStack(spacing: FatlineStyle.avatarGap) {
            Circle()
                .strokeBorder(FatlineStyle.outline, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                .accessibilityHidden(true)
            Text("This post was deleted")
                .font(FatlineStyle.post)
                .foregroundStyle(FatlineStyle.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.top, top)
        .padding(.bottom, FatlineStyle.rowPadding)
        .contentShape(.rect)
    }
}

/// Where a post or reply that doesn't check out was (NetworkSignatures): the problem banner's mark where
/// the avatar goes, so the line meets it, and what happened. Nothing the network sent shows, not even whose.
struct NetworkHiddenRow: View {
    let post: NetworkPost
    /// Where the mark's top sits: under a stack's line, or a screen's own post.
    var top = NetworkThreadLine.avatarTop

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let what = post.parent == nil ? "post" : "reply"
        // Top-aligned, as the problem banner is, so a detail that wraps grows the row downward.
        HStack(alignment: .top, spacing: FatlineStyle.avatarGap) {
            Image(systemName: "exclamationmark")
                .font(FatlineStyle.markGlyph)
                .foregroundStyle(FatlineStyle.actionInk)
                .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                .background(FatlineStyle.action, in: .circle)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) { // layout-ok: the problem banner's two lines
                Text(post.parent == nil ? "Post hidden" : "Reply hidden")
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(FatlineStyle.ink)
                Text("\(model.selected?.title ?? "This network")’s server sent a \(what) that doesn’t check out.")
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.top, top)
        .padding(.bottom, FatlineStyle.rowPadding)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// Where the line runs in a row: down the middle of the avatar column, stopping short of each avatar,
/// whose top is where CastRow puts it.
enum NetworkThreadLine {
    static let x = FatlineStyle.gutter + (FatlineStyle.avatarSize - FatlineStyle.threadLineWidth) / 2
    static let avatarTop = FatlineStyle.postTop + FatlineStyle.avatarTopInset
}

private struct NetworkThreadLineShape: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// Where a row's part of the line runs: from its top to just above the avatar, and from just under it
/// to the row's bottom.
struct NetworkThreadLineSpec: Equatable {
    var above: Bool
    var below: Bool
    var avatarTop: CGFloat
}

extension EnvironmentValues {
    /// The line a row is on, for a row that paints its own background (NetworkPostRow), which draws the
    /// line over that background and under its content, so pictures swiped into the avatar's column
    /// cover it.
    @Entry var networkThreadLine: NetworkThreadLineSpec?
}

/// A row's part of the line, in the avatar's column.
struct NetworkThreadLineView: View {
    let spec: NetworkThreadLineSpec

    var body: some View {
        ZStack(alignment: .topLeading) {
            if spec.above, spec.avatarTop > FatlineStyle.threadLineGap {
                Rectangle()
                    .frame(width: FatlineStyle.threadLineWidth, height: spec.avatarTop - FatlineStyle.threadLineGap)
            }
            if spec.below {
                Rectangle()
                    .frame(width: FatlineStyle.threadLineWidth)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, spec.avatarTop + FatlineStyle.avatarSize + FatlineStyle.threadLineGap)
            }
        }
        .foregroundStyle(FatlineStyle.outline)
        .padding(.leading, NetworkThreadLine.x)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension View {
    /// The stack's line in this row: from its top to just above the avatar, and from just under the
    /// avatar to its bottom, where the next row's picks it up. `avatarTop` is where the row's avatar
    /// starts: a feed row's, or an opened post's, whose avatar sits on the row's padding. Behind the row,
    /// so a row of pictures swiped under the avatar's column covers it; a row with a background of its
    /// own draws it over that background from `networkThreadLine`.
    func threadLine(above: Bool, below: Bool, avatarTop: CGFloat = NetworkThreadLine.avatarTop) -> some View {
        let spec = NetworkThreadLineSpec(above: above, below: below, avatarTop: avatarTop)
        return background(alignment: .topLeading) { NetworkThreadLineView(spec: spec) }
            .environment(\.networkThreadLine, spec)
    }
}
