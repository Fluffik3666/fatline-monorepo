import SwiftUI

/// Faces in rings at the top of a network's feed, yours first, scrolling with the feed. A ring you haven't
/// seen is drawn in `action`, one you've seen is a hairline. Yours lights until you watch a new one here
/// (NetworkStories.markingYours) and always carries a +: with no story it shares one, and with one live the
/// face watches yours and the + adds another. Shown on every network that takes stories, with only your face
/// when nobody has one. Who's in the Lobby shows in the top bar instead (`LobbyFacesButton`).
struct NetworkStoriesRow: View {
    let people: [NetworkStoryPerson]
    let you: UInt64?
    let host: String
    /// For the viewer's zoom out of the ring tapped.
    let zoom: Namespace.ID
    /// Watches from this person on through the row.
    let watch: (UInt64) -> Void
    /// Your face with no live story: Compose in Story mode.
    let add: () -> Void

    @Environment(NetworkModel.self) private var model
    @State private var showingPendingFailure = false

    private var yours: NetworkStoryPerson? { people.first { $0.fid == you } }
    private var others: [NetworkStoryPerson] { people.filter { $0.fid != you } }
    private var pendingStory: NetworkModel.PendingStory? { model.pendingStory(for: host) }

    var body: some View {
        ScrollView(.horizontal) {
            // Lazy, so rings past the edge build and load their faces only as they scroll in.
            LazyHStack(alignment: .top, spacing: FatlineStyle.itemGap) {
                yourRing
                ForEach(others) { person in
                    Button {
                        Platform.haptic(.tap)
                        watch(person.fid)
                    } label: {
                        StoryRing(url: avatar(person), handle: model.handle(for: person.fid, named: person.username),
                                  name: model.handle(for: person.fid, named: person.username), unseen: person.hasUnseen)
                    }
                    .buttonStyle(FatlinePress(scale: FatlineStyle.ringPressScale))
                    .matchedTransitionSource(id: person.fid, in: zoom)
                    .accessibilityLabel("\(model.handle(for: person.fid, named: person.username))’s story, \(person.hasUnseen ? "new" : "seen")")
                    .accessibilityIdentifier("story-\(person.username)")
                    .demoTarget("story.\(person.username)") { watch(person.fid) }
                }
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .padding(.vertical, FatlineStyle.groupGap)
        }
        .scrollIndicators(.hidden)
        // A scroll view runs under the safe area's edges; this row stops at them, so on iPhone Duo the
        // rings past the edge are cut there rather than drawn under the vertical bar. Nothing changes on
        // an iPhone, whose safe area has no side edges.
        .clipShape(.rect)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Stories")
    }

    /// Yours: a pending ring while sharing/failed, your story when you have one live, or else a + to share
    /// one.
    @ViewBuilder private var yourRing: some View {
        let handle = model.you?.handle ?? you.map { model.handle(for: $0) } ?? ""
        let url = model.you?.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) }
        if let pending = pendingStory {
            if let problem = pending.failure {
                Button {
                    Platform.haptic(.tap)
                    showingPendingFailure = true
                } label: {
                    StoryRing(url: url ?? yours.flatMap { avatar($0) }, handle: handle, name: "Failed",
                              unseen: nil, pending: .failed)
                }
                .buttonStyle(FatlinePress(scale: FatlineStyle.ringPressScale))
                .accessibilityLabel("Story failed to share")
                .accessibilityIdentifier("story-pending-failed")
                .confirmationDialog("Couldn’t share story", isPresented: $showingPendingFailure, titleVisibility: .visible) {
                    Button("Retry") { model.retryPendingStory(pending) }
                    Button("Discard", role: .destructive) { model.discardPendingStory(pending) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(verbatim: problem)
                }
            } else {
                StoryRing(url: url ?? yours.flatMap { avatar($0) }, handle: handle, name: "Sharing…",
                          unseen: nil, pending: .uploading)
                    .accessibilityLabel("Sharing story")
                    .accessibilityIdentifier("story-pending-uploading")
            }
        } else if let yours, let you {
            Button {
                Platform.haptic(.tap)
                watch(you)
            } label: {
                StoryRing(url: url ?? avatar(yours), handle: handle, name: "You", unseen: yours.hasUnseen, plus: true)
            }
            .buttonStyle(FatlinePress(scale: FatlineStyle.ringPressScale))
            .matchedTransitionSource(id: you, in: zoom)
            .accessibilityLabel("Your story")
            .accessibilityIdentifier("story-yours")
            // The + takes the face's lower-right quarter, a 44-point target ending where the badge does.
            .overlay(alignment: .topLeading) {
                Button {
                    Platform.haptic(.tap)
                    add()
                } label: {
                    Color.clear
                        .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .offset(x: FatlineStyle.profilePictureSize + FatlineStyle.unreadRing - FatlineStyle.buttonHitHeight,
                        y: FatlineStyle.profilePictureSize + FatlineStyle.unreadRing - FatlineStyle.buttonHitHeight)
                .accessibilityLabel("Add to your story")
                .accessibilityIdentifier("story-add")
            }
        } else {
            Button {
                Platform.haptic(.tap)
                add()
            } label: {
                StoryRing(url: url, handle: handle, name: "You", unseen: nil, plus: true)
            }
            .buttonStyle(FatlinePress(scale: FatlineStyle.ringPressScale))
            .accessibilityLabel("Add to your story")
            .accessibilityIdentifier("story-add")
        }
    }

    /// The picture the network sent with their stories, or else the members list's.
    private func avatar(_ person: NetworkStoryPerson) -> URL? {
        let link = person.avatar ?? model.member(fid: person.fid)?.avatar
        return link.flatMap { FeedCast.networkMediaURL($0, host: host) }
    }
}

/// One face in the row, with its name under it. `unseen` nil is yours with no story: no ring. `plus`
/// is yours, which always has a +. `pending` draws a spinning dashed ring or failure ring.
private struct StoryRing: View {
    enum PendingState { case uploading, failed }

    let url: URL?
    let handle: String
    let name: String
    let unseen: Bool?
    var plus = false
    var pending: PendingState? = nil

    @Environment(\.displayScale) private var displayScale
    @State private var spinning = false

    var body: some View {
        VStack(spacing: FatlineStyle.castGap) {
            CastAvatar(url: url, handle: handle, size: FatlineStyle.storyFace, generated: GeneratedPicture(handle: handle))
                .frame(width: FatlineStyle.profilePictureSize, height: FatlineStyle.profilePictureSize)
                .overlay {
                    switch pending {
                    case .uploading:
                        Circle()
                            .strokeBorder(FatlineStyle.action, style: StrokeStyle(lineWidth: FatlineStyle.storyRing, dash: [6, 4]))
                            .rotationEffect(.degrees(spinning ? 360 : 0))
                            .onAppear {
                                guard !Platform.reduceMotion else { return }
                                withAnimation(.linear(duration: 4).repeatForever(autoreverses: false)) {
                                    spinning = true
                                }
                            }
                    case .failed:
                        Circle().strokeBorder(FatlineStyle.danger, lineWidth: FatlineStyle.storyRing)
                    case nil:
                        switch unseen {
                        case true?: Circle().strokeBorder(FatlineStyle.action, lineWidth: FatlineStyle.storyRing)
                        case false?: Circle().strokeBorder(FatlineStyle.outline, lineWidth: 1 / displayScale)
                        case nil: EmptyView()
                        }
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if plus { plusBadge }
                }
            Text(verbatim: name)
                .font(FatlineStyle.meta)
                .foregroundStyle(pending == .failed ? FatlineStyle.danger : (unseen == true ? FatlineStyle.ink : FatlineStyle.secondary))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: FatlineStyle.profilePictureSize)
        }
        .contentShape(.rect)
    }

    /// The + on your face's corner, hanging past it as an Activity row's badge does.
    private var plusBadge: some View {
        Image(systemName: "plus")
            .font(FatlineStyle.badgeGlyph)
            .foregroundStyle(FatlineStyle.paper)
            .frame(width: FatlineStyle.badgeSize, height: FatlineStyle.badgeSize)
            .background(FatlineStyle.ink, in: .circle)
            .padding(FatlineStyle.unreadRing)
            .background(FatlineStyle.paper, in: .circle)
            // The badge's corner on the ring's, so it hangs past the face by the overhang.
            .offset(x: FatlineStyle.unreadRing, y: FatlineStyle.unreadRing)
            .accessibilityHidden(true)
    }
}
