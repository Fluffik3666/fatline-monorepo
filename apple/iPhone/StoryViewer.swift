import SwiftUI

/// What to watch: people from the row, snapshotted so the order holds while you watch, and where to
/// start. `hash` opens one story, as a like in Activity does.
struct StoryWatch: Identifiable {
    let id = UUID()
    let people: [NetworkStoryPerson]
    let start: UInt64
    var hash: String? = nil
}

/// Watching stories full screen, always dark like the picture viewer, zooming out of the ring tapped. Each
/// story shows for 5 seconds, a picture's once it's loaded; tap the right two thirds for the next, the left
/// third for the one before, hold to pause, and swipe down to close. Swipe left for the next person and right
/// for the one before, as Instagram's cube turns (`StoryCube`). It plays on through the row. Yours shows
/// who's seen it, and More deletes it; on someone else's, More reports it, as a post's Report does, and a
/// Reply field beside Like answers it with a post in the feed. Swiping up on someone else's story lifts Reply
/// with the finger and lets go into the reply card, paused, with the keyboard up.
struct StoryViewer: View {
    let people: [NetworkStoryPerson]
    let host: String
    /// The person showing, which the row zooms back into on close.
    @Binding var current: UInt64

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var person: Int
    @State private var index: Int
    /// How far the story showing has played. Only the bars read it, so its animation redraws them and
    /// not the whole viewer.
    @State private var clock = StoryClock()
    @State private var holding = false
    @State private var pressStarted: Date?
    /// Two fingers on the picture (StoryPinch): it pauses and hides the bars as a hold does.
    @State private var pinching = false
    /// Where the pinch has the picture; back to `.none` once the fingers lift.
    @State private var zoom = StoryZoom.none
    /// When the last pinch lifted, so its lift isn't taken for a tap.
    @State private var pinchLifted: Date?
    /// The picture loaded for the story showing, with its address, so moving on never shows the last one's
    /// for a frame, and one already in memory shows on the first frame, with no spinner (`shownPicture`).
    @State private var picture: (url: URL, image: CGImage)?
    /// The address of a picture that couldn't be loaded.
    @State private var pictureFailed: URL?
    /// Your stories deleted while watching, which leave at once.
    @State private var deleted: Set<String> = []
    /// Likes shown before the network has them, by story.
    @State private var liked: [String: Bool] = [:]
    /// Likes from the heart so far: each bounces it once. Taps so far, so only the last one's failure flips
    /// the heart back.
    @State private var likeBounces = 0
    @State private var likeTaps = 0
    @State private var confirmingDelete = false
    @State private var showingMore = false
    @State private var reporting = false
    @State private var reportNote = ""
    @State private var showingViewers = false
    @State private var views: NetworkStoryViews?
    @State private var problem: Problem?
    /// Writing a reply: the story waits, dimmed, under the reply card.
    @State private var replying = false
    /// What's typed, apart from the viewer, so a keystroke redraws the card and not the story under it.
    /// Kept while the card is put away, until the story changes.
    @State private var replyText = ReplyText()
    @State private var sending = false
    @State private var replyFailure: String?
    @FocusState private var replyFocused: Bool
    /// A swipe between people: how far it's turned, and who's beside. A class, so a drag's frames
    /// redraw only the faces' turn (`StoryCubeTurn`), not the whole viewer, as `clock` does for the bars.
    @State private var swipe = StorySwipeDrag()
    /// A swipe under way, from its first move until it settles: the story waits, and the people either
    /// side are drawn.
    @State private var swiping = false
    /// A drag up under way, lifting Reply toward the reply card: the story waits.
    @State private var lifting = false
    /// The story each person was left on, by fid, which swiping or tapping back returns to.
    @State private var left: [UInt64: Int] = [:]
    /// Stories shown since the viewer opened, by hash, which a swipe to their person skips: `people` is
    /// a snapshot, and the model forgets its own marks once the network says so too.
    @State private var watched: Set<String> = []

    private struct Problem {
        var title = "Something went wrong"
        let message: String
    }

    init(people: [NetworkStoryPerson], host: String, current: Binding<UInt64>, hash: String? = nil) {
        self.people = people
        self.host = host
        _current = current
        let start = people.firstIndex { $0.fid == current.wrappedValue } ?? 0
        _person = State(initialValue: start)
        let stories = people.indices.contains(start) ? people[start] : nil
        let opened = hash.flatMap { hash in stories?.stories.firstIndex { $0.hash.lowercased() == hash.lowercased() } }
        _index = State(initialValue: opened ?? stories.map(NetworkStories.start) ?? 0)
    }

    private func stories(_ at: Int) -> [NetworkPost] {
        people.indices.contains(at) ? people[at].stories.filter { !deleted.contains($0.hash.lowercased()) } : []
    }

    private var story: NetworkPost? {
        let shown = stories(person)
        return shown.indices.contains(index) ? shown[index] : nil
    }

    private var isYours: Bool { story?.fid == model.ownFID }
    /// How long a reply can be on the story's network, as it says. 280 until it says, or if it never will.
    private var replyLimit: Int { NetworkMessages.characterLimit(network: host == model.selectedHost ? model.maxCharacters : nil) }
    private var paused: Bool {
        holding || pinching || swiping || lifting || confirmingDelete || showingMore || reporting || showingViewers || replying || problem != nil
    }

    var body: some View {
        dialogs(playback(cube))
    }

    private var cube: some View {
        StoryCube(swipe: swipe, faces: faces)
            // No swipe while writing a reply, and no drag up to reply on yours or mid-swipe.
            .gesture(StorySwipePan(enabled: !replying && !pinching, up: !swiping && story != nil && !isYours,
                                   moved: swipeMoved, ended: swipeEnded, movedUp: liftMoved, endedUp: liftEnded))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { swipe.width = $0 }
            // Black between the faces as they turn.
            .background(.black)
            .environment(\.colorScheme, .dark)
            // The bars take the status bar's place, whose dark text wouldn't read over a picture.
            .statusBarHidden()
            .accessibilityAction(.escape) { dismiss() }
            .accessibilityAction(named: "Next story") { advance() }
            .accessibilityAction(named: "Previous story") { back() }
    }

    /// What plays, and when it stops.
    private func playback(_ content: some View) -> some View {
        content
            // A settle running as the viewer goes would hold it (the display link keeps its target).
            .onDisappear { swipe.settle.stop() }
            .task(id: story?.hash) { await play() }
            .onChange(of: story?.hash) { replyText.text = "" }
            // The bar stops where it got to while paused (StoryClock), and plays on from there.
            .onChange(of: paused) { _, paused in
                if paused { clock.pause() } else { clock.resume() }
            }
            .task(id: isYours ? story?.hash : nil) { await loadViews() }
            .onChange(of: person) { _, person in
                if people.indices.contains(person) { current = people[person].fid }
            }
    }

    private func dialogs(_ content: some View) -> some View {
        content
            .confirmationDialog("Delete this story?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete story", role: .destructive, action: delete)
            } message: {
                Text("It’s gone for everyone.")
            }
            .sheet(isPresented: $showingViewers) {
                if let story { StoryViewersSheet(story: story, views: views, host: host) }
            }
            .alert("Report this story?", isPresented: $reporting) {
                TextField("Note", text: $reportNote, prompt: Text("Optional note"))
                Button("Cancel", role: .cancel) {}
                Button("Report", action: report)
            } message: {
                Text("The admin of \(model.selected?.title ?? "this network") will see it.")
            }
            .alert(problem?.title ?? "", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }), presenting: problem) { _ in
                Button("OK", role: .cancel) {}
            } message: { problem in
                Text(problem.message)
            }
    }

    // MARK: What shows

    /// The person showing, and while a swipe's under way, where a swipe either way lands, each drawn
    /// whole: story, bars, name, and Reply. Keyed by person, so the one swiped to stays as it was drawn.
    private var faces: [StoryCubeFace<some View>] {
        var shown = [(side: 0, person: person, index: index)]
        if swiping {
            for next in [false, true] {
                if case .person(let to, let at) = landing(next: next) { shown.append((next ? 1 : -1, to, at)) }
            }
        }
        return shown.map { item in
            StoryCubeFace(id: people.indices.contains(item.person) ? people[item.person].fid : 0, side: item.side,
                          content: face(item.person, at: item.index, live: item.side == 0))
        }
    }

    /// One person's story as it shows. Only the person showing (`live`) takes taps, and plays. On a wide
    /// screen (iPhone Duo open), a card at the story's shape over a blur of it (`StoryCard`).
    private func face(_ at: Int, at index: Int, live: Bool) -> some View {
        let shown = stories(at)
        let story = shown.indices.contains(index) ? shown[index] : nil
        let tap: ((Bool) -> Void)? = live ? { next in tapBeside(next: next) } : nil
        return StoryCard(tap: tap,
                         backdrop: { width in backdrop(story, width: width) },
                         face: { storyFace(at, index: index, story: story, live: live) })
    }

    private func storyFace(_ at: Int, index: Int, story: NetworkPost?, live: Bool) -> some View {
        GeometryReader { geometry in
            ZStack {
                if let story { content(story, size: geometry.size, zoom: live ? zoom : .none, pinching: live && pinching) }
                if live { touches(size: geometry.size, story: story) }
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) { header(at, index: index, story: story, live: live).modifier(StoryChrome(hidden: holding || pinching)) }
        .overlay(alignment: .bottom) {
            if let story {
                controls(story, live: live)
                    .modifier(StoryLift(drag: swipe, live: live))
                    .modifier(StoryChrome(hidden: (holding || pinching) && !replying))
            }
        }
        .background(story?.embeds.isEmpty == false ? FatlineStyle.paper : FatlineStyle.storyPaper)
    }

    /// Behind a card: the story's picture blurred and darkened, as the composer draws a picture smaller
    /// than the story, or its ground darkened when it has none.
    @ViewBuilder private func backdrop(_ story: NetworkPost?, width: CGFloat) -> some View {
        let shade = Color.black.opacity(StoryFrame.backdropShade)
        if let story, let url = pictureURL(story), let picture = shownPicture(url) {
            Color.clear
                .overlay {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: StoryFrame.backdropBlur * width, opaque: true)
                }
                .overlay { shade }
                .clipped()
                .accessibilityHidden(true)
        } else {
            (story?.embeds.isEmpty == false ? FatlineStyle.paper : FatlineStyle.storyPaper)
                .overlay { shade }
        }
    }

    /// A tap beside the card: left of it is back, right of it is on, as the card's own thirds.
    private func tapBeside(next: Bool) {
        if replying || swiping { return }
        if next { advance() } else { back() }
    }

    /// Tap left for back, right for next; hold anywhere to pause; pinch a picture to zoom in. While
    /// writing a reply, the story dims, and a tap on it puts the reply away; a drag up toward it dims the
    /// story as it goes.
    @ViewBuilder private func touches(size: CGSize, story: NetworkPost?) -> some View {
        let width = size.width
        Color.clear
            .contentShape(.rect)
            .onLongPressGesture(minimumDuration: 0.2, maximumDistance: FatlineStyle.groupGap, perform: {}) { pressing in
                if pressing { pressStarted = .now }
                holding = pressing
            }
            .simultaneousGesture(SpatialTapGesture().onEnded { tap in
                if replying || swiping || pinching { return }
                // A hold that ended isn't a tap, and nor is a pinch's lift.
                if let pressStarted, Date.now.timeIntervalSince(pressStarted) > 0.3 { return }
                if let pinchLifted, Date.now.timeIntervalSince(pinchLifted) < 0.3 { return }
                if tap.location.x < width / 3 { back() } else { advance() }
            })
            // Only a picture that's showing zooms: not a text story, a placeholder or one that failed.
            .gesture(StoryPinch(enabled: !replying && !swiping && !lifting && story.flatMap(zoomablePicture) != nil,
                                size: size, began: pinchBegan, changed: { zoom = $0 }, ended: pinchFinished))
            .accessibilityHidden(true)
        StoryDim(drag: swipe, replying: replying, cancel: cancelReply)
    }

    /// The picture a pinch can zoom: the story's, once it has loaded.
    private func zoomablePicture(_ story: NetworkPost) -> CGImage? {
        pictureURL(story).flatMap(shownPicture)
    }

    private func pinchBegan() {
        // The pinch moved past the hold's distance, or will: it pauses the story itself.
        holding = false
        pinching = true
        Platform.haptic(.tap)
    }

    private func pinchFinished() {
        pinching = false
        pinchLifted = .now
        withAnimation(FatlineStyle.storyChromeIn) { zoom = .none }
    }

    /// `pinching`: the caption goes with the bars while two fingers zoom the picture.
    @ViewBuilder private func content(_ story: NetworkPost, size: CGSize, zoom: StoryZoom, pinching: Bool) -> some View {
        if let url = pictureURL(story) {
            ZStack {
                if let picture = shownPicture(url) {
                    Image(decorative: picture, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        // What's shown, zoomed about its center and moved, but never past its own edges.
                        .scaleEffect(zoom.scale)
                        .offset(zoom.offset)
                        .frame(width: size.width, height: size.height)
                        .clipped()
                        .accessibilityLabel("Picture")
                } else if pictureFailed == url {
                    Text("Picture unavailable")
                        .font(FatlineStyle.body)
                        .foregroundStyle(FatlineStyle.secondary)
                } else {
                    if let placeholder = pictureThumbhash(story).flatMap(ThumbHash.decode) {
                        Image(decorative: placeholder, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: size.width, height: size.height)
                            .clipped()
                            .accessibilityHidden(true)
                    }
                    ProgressView()
                }
            }
            .frame(width: size.width, height: size.height)
            .id(url)
            .overlay(alignment: .bottom) {
                if !story.text.isEmpty {
                    Text(verbatim: story.text)
                        .font(FatlineStyle.body)
                        .foregroundStyle(FatlineStyle.storyText)
                        .multilineTextAlignment(.center)
                        .padding(.vertical, FatlineStyle.itemGap)
                        .padding(.horizontal, FatlineStyle.groupGap)
                        .background(FatlineStyle.storyCaption, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        .padding(.horizontal, 2 * FatlineStyle.gutter)
                        // Above the like and Seen by, clear of them.
                        .padding(.bottom, FatlineStyle.tabBarInset + FatlineStyle.tabBarHeight + 2 * FatlineStyle.sectionGap)
                        .modifier(StoryChrome(hidden: pinching))
                }
            }
        } else {
            Text(verbatim: story.text)
                .font(FatlineStyle.display)
                .foregroundStyle(FatlineStyle.storyText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2 * FatlineStyle.gutter)
                .frame(width: size.width, height: size.height)
                .background(FatlineStyle.storyPaper)
        }
    }

    /// One bar a story over a face, name, and time, with More and Close.
    private func header(_ at: Int, index: Int, story: NetworkPost?, live: Bool) -> some View {
        let isYours = story?.fid == model.ownFID
        return VStack(spacing: FatlineStyle.castGap) {
            HStack(spacing: FatlineStyle.castGap) {
                StoryBars(hashes: stories(at).map(\.hash), index: index, clock: live ? clock : nil)
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .accessibilityElement()
            .accessibilityLabel("Story \(index + 1) of \(stories(at).count)")
            HStack(spacing: FatlineStyle.itemGap) {
                if people.indices.contains(at), let story {
                    let who = people[at]
                    let handle = model.handle(for: who.fid, named: who.username)
                    CastAvatar(url: avatar(who), handle: handle, size: FatlineStyle.activityAvatarSize, generated: GeneratedPicture(handle: handle))
                        .accessibilityHidden(true)
                    Text(verbatim: isYours ? "You" : handle)
                        .font(FatlineStyle.bodyStrong)
                        .lineLimit(1)
                    TimelineView(.everyMinute) { context in
                        Text(verbatim: FeedCast.shortAge(of: Date(timeIntervalSince1970: TimeInterval(story.time)), at: context.date))
                            .font(FatlineStyle.body)
                            .opacity(0.72)
                    }
                    Spacer(minLength: 0)
                    // Yours: Delete, which asks first. Someone else's: Report.
                    Button { if isYours { confirmingDelete = true } else { showingMore = true } } label: {
                        Image(systemName: "ellipsis")
                            .font(FatlineStyle.bigGlyph)
                            .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("story-more")
                    // A dialog rather than a Menu, so the story can stay paused while it's up.
                    .confirmationDialog("More", isPresented: live ? $showingMore : .constant(false), titleVisibility: .hidden) {
                        Button("Report…", action: startReport)
                    }
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(FatlineStyle.bigGlyph)
                        .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("story-close")
                .demoTarget("story.close") { dismiss() }
            }
            .frame(height: FatlineStyle.buttonHitHeight)
            .padding(.leading, FatlineStyle.gutter)
            // Close's glyph on the gutter, inside its 44-point target.
            .padding(.trailing, FatlineStyle.gutter - FatlineStyle.groupGap)
        }
        .foregroundStyle(FatlineStyle.storyText)
        .padding(.top, FatlineStyle.itemGap)
        // A fade behind the bars and name, so they read over a bright picture.
        .background {
            if let story, pictureURL(story) != nil {
                LinearGradient(colors: [PictureViewer.glassTint, .clear], startPoint: .top, endPoint: .bottom)
                    .padding(.bottom, -FatlineStyle.sectionGap)
                    .ignoresSafeArea(edges: .top)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Like at the bottom right, where Compose sits, with Reply filling the rest of the row; on yours,
    /// the eye at the bottom left instead. Writing a reply, its card rides above the keyboard.
    @ViewBuilder private func controls(_ story: NetworkPost, live: Bool) -> some View {
        if replying, live {
            StoryReplyCard(reply: replyText, focused: $replyFocused, who: model.handle(for: story.fid),
                           network: model.selected?.title ?? "this network", limit: replyLimit,
                           failure: replyFailure, sending: sending, send: sendReply)
                // Up from where Reply was as the keyboard rises, which carries it the rest of the way.
                .transition(.opacity.combined(with: .offset(y: FatlineStyle.sectionGap)))
        } else {
            HStack(alignment: .bottom, spacing: FatlineStyle.itemGap) {
                if story.fid == model.ownFID {
                    seenBy(story, views: live ? views : nil)
                    Spacer(minLength: 0)
                } else {
                    replyField(story)
                    likeButton(story)
                }
            }
            .padding(.horizontal, FatlineStyle.tabBarInset)
            .padding(.bottom, FatlineStyle.tabBarInset)
            .ignoresSafeArea(.container, edges: .bottom)
            .transition(.opacity)
        }
    }

    /// "Reply to devon", a glass capsule as tall as Like and on its center line, as the reply capsule
    /// under an opened post is. Tapping it pauses the story and opens the card.
    private func replyField(_ story: NetworkPost) -> some View {
        let who = model.handle(for: story.fid)
        return Button { startReply() } label: {
            Text(verbatim: "Reply to \(who)")
                .font(FatlineStyle.body)
                .foregroundStyle(FatlineStyle.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, FatlineStyle.sectionGap)
                .frame(height: FatlineStyle.tabBarHeight)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .storyGlass(in: .capsule, flat: swiping)
        .accessibilityLabel("Reply to \(who)’s story")
        .accessibilityIdentifier("story-reply-field")
    }

    private func likeButton(_ story: NetworkPost) -> some View {
        let on = liked[story.hash.lowercased()] ?? story.liked
        return Button { like(story) } label: {
            Image(systemName: on ? "heart.fill" : "heart")
                .font(FatlineStyle.composeGlyph)
                .foregroundStyle(on ? FatlineStyle.storyLiked : FatlineStyle.storyText)
                // Fills at once, then bounces, as in the feed (`FatlineActionSlot`): under the glass's
                // release it cross-faded first.
                .transaction(value: on) { $0.animation = nil }
                .symbolEffect(.bounce.up, options: .nonRepeating, value: likeBounces)
                .frame(width: FatlineStyle.tabBarHeight, height: FatlineStyle.tabBarHeight)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .storyGlass(in: .circle, flat: swiping)
        .accessibilityLabel(on ? "Unlike" : "Like")
        .accessibilityIdentifier("story-like")
        .demoTarget("story.like") { if !on { like(story) } }
    }

    /// An eye and how many watched, then a pink heart and how many liked it once someone has, which opens the
    /// list with who and who liked it. With no views yet, the eye alone, a circle the size of Like's.
    private func seenBy(_ story: NetworkPost, views: NetworkStoryViews?) -> some View {
        let count = views?.count ?? story.views ?? 0
        return Button { showingViewers = true } label: {
            HStack(spacing: FatlineStyle.groupGap) {
                HStack(spacing: FatlineStyle.itemGap) {
                    Image(systemName: "eye")
                        .font(FatlineStyle.composeGlyph)
                        .frame(width: FatlineStyle.glassGlyphBox, height: FatlineStyle.glassGlyphBox)
                    if count > 0 {
                        Text(verbatim: "\(count)")
                            .font(FatlineStyle.bodyStrong)
                            .monospacedDigit()
                    }
                }
                if story.likes > 0 {
                    HStack(spacing: FatlineStyle.itemGap) {
                        Image(systemName: "heart.fill")
                            .font(FatlineStyle.composeGlyph)
                            .foregroundStyle(FatlineStyle.storyLiked)
                            .frame(width: FatlineStyle.glassGlyphBox, height: FatlineStyle.glassGlyphBox)
                        Text(verbatim: "\(story.likes)")
                            .font(FatlineStyle.bodyStrong)
                            .monospacedDigit()
                    }
                }
            }
            .foregroundStyle(FatlineStyle.storyText)
            .padding(.horizontal, FatlineStyle.glassGlyphInset)
            .frame(height: FatlineStyle.tabBarHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .storyGlass(in: .capsule, flat: swiping)
        .accessibilityLabel(count == 0 ? "No views yet" : "Seen by \(count)\(story.likes > 0 ? ", \(story.likes) liked it" : ""). Opens the list")
        .accessibilityIdentifier("story-seen-by")
    }

    // MARK: Playing

    private func play() async {
        guard let story else { return }
        clock.reset()
        model.markSeen(story)
        watched.insert(story.hash.lowercased())
        // The next story's picture loads beside this one's, not after it.
        preloadNext()
        if let url = pictureURL(story), picture?.url != url {
            let started = ContinuousClock.now
            pictureFailed = nil
            var loaded = CastImages.cached(url, maxPixels: CastImages.feedPicturePixels)
            if loaded == nil { loaded = await CastImages.load(url, maxPixels: CastImages.feedPicturePixels, for: .viewer) }
            // Checked before it shows: a story tapped past while its picture loaded would otherwise put
            // that picture over the one showing now.
            if Task.isCancelled { return }
            if let loaded {
                picture = (url, loaded)
                PerfMetrics.shared.record(.storyOpen, since: started)
            } else {
                pictureFailed = url
            }
        }
        // The bar animates itself (StoryClock); this only wakes when the story should be over, and
        // while paused, a few times a second to see whether it's playing again.
        clock.start(paused: paused)
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(clock.running ? max(clock.remaining, 0) : 0.1))
            if Task.isCancelled { return }
            if clock.running, clock.remaining <= 0 {
                advance()
                return
            }
        }
    }

    /// The next pictures load while this one shows: the next story's, which `advance()` goes to, and
    /// the next person's first unseen, which a swipe left goes to. Often they're the same.
    private func preloadNext() {
        var next: [NetworkPost] = []
        if index + 1 < stories(person).count { next.append(stories(person)[index + 1]) }
        if case .person(let to, let at) = landing(next: true) { next.append(stories(to)[at]) }
        for url in Set(next.compactMap(pictureURL)) {
            Task { _ = await CastImages.load(url, maxPixels: CastImages.feedPicturePixels, for: .viewer) }
        }
    }

    /// Moving on empties the bar at once, so the next story's first frame doesn't show this one's fill.
    /// Not in `onChange(of: story)`: that could run after the next story's `play()` had started its clock.
    private func advance() {
        if index + 1 < stories(person).count {
            clock.reset()
            index += 1
        } else if case .person(let to, let at) = landing(next: true) {
            show(to, at: at)
        } else {
            dismiss()
        }
    }

    private func back() {
        if index > 0 {
            clock.reset()
            index -= 1
        } else if person > 0, !stories(person - 1).isEmpty {
            // Back to the person before where you left them: their last story once watched through, or where
            // a swipe left them.
            let count = stories(person - 1).count
            show(person - 1, at: left[people[person - 1].fid].flatMap { $0 < count ? $0 : nil } ?? count - 1)
        } else {
            clock.start(paused: paused)
        }
    }

    /// Moves to another person, keeping where this one was left.
    private func show(_ to: Int, at: Int) {
        if people.indices.contains(person) { left[people[person].fid] = index }
        person = to
        index = at
        clock.reset()
    }

    /// Where a swipe lands from the person showing, over the stories still here, counting the ones
    /// watched since the viewer opened as seen.
    private func landing(next: Bool) -> StorySwipe.Landing {
        let shown = deleted.isEmpty ? people : people.indices.map { at in
            var them = people[at]
            them.stories = stories(at)
            return them
        }
        return StorySwipe.landing(next: next, from: person, in: shown, left: left, seen: watched)
    }

    // MARK: Swiping between people

    /// Whether there's someone a swipe that way (1 the next person, -1 the one before) turns to.
    private func opens(_ side: Int) -> Bool {
        if case .person = landing(next: side > 0) { return true }
        return false
    }

    /// The faces follow the finger 1:1, stretched past the first and last person (`rubberBand`). Only a
    /// drag across gets here (`StorySwipePan`). One that starts while the last swipe settles catches the
    /// faces where they are and carries on from there, the turn not yet made.
    private func swipeMoved(_ translation: CGFloat) {
        if swipe.across == nil {
            swipe.across = true
            swipe.base = 0
            if swipe.settle.running {
                swipe.settle.stop()
                let side = swipe.x < 0 ? 1 : -1
                swipe.base = opens(side) ? swipe.x : StorySwipe.unstretched(swipe.x, width: swipe.width)
            }
        }
        guard swipe.across == true, !replying else { return }
        if !swiping {
            swiping = true
            holding = false
        }
        let raw = swipe.base + translation
        let side = raw < 0 ? 1 : -1
        if swipe.side != side { swipe.side = side }
        swipe.x = StorySwipe.offset(raw, width: swipe.width, open: opens(side))
    }

    /// Turns to the person swiped to, closes past the last, or springs back, as does a drag the system
    /// took (`velocity` nil). A turn goes on far or fast enough, by where the finger's speed would carry
    /// it; the settle starts at that speed.
    private func swipeEnded(_ translation: CGFloat, velocity: CGFloat?) {
        defer { swipe.across = nil }
        guard swipe.across == true, swiping else { return }
        let raw = swipe.base + translation
        let predicted = velocity.map { StorySwipe.projected(raw, velocity: $0) } ?? 0
        let turn = StorySwipe.turn(translation: raw, predicted: predicted, width: swipe.width)
        // The faces' own speed: the finger's, or less for a stretch.
        let side = raw < 0 ? 1 : -1
        let speed = (velocity ?? 0) * (opens(side) ? 1 : StorySwipe.stretchRate(raw, width: swipe.width))
        switch turn == 0 ? .stay : landing(next: turn > 0) {
        case .person(let to, let at):
            settle(to: -CGFloat(turn) * swipe.width, speed: speed) {
                // The face swiped to is where the person showing was; it takes its place unanimated.
                var quiet = Transaction()
                quiet.disablesAnimations = true
                withTransaction(quiet) {
                    show(to, at: at)
                    settled()
                }
            }
        case .close:
            settle(to: 0, speed: speed) { settled() }
            dismiss()
        case .stay:
            settle(to: 0, speed: speed) { settled() }
        }
    }

    /// The faces run on from where the finger left them to `to`, frame by frame, so a finger can catch them.
    private func settle(to: CGFloat, speed: CGFloat, done: @escaping () -> Void) {
        let from = swipe.x
        swipe.settle.run(step: { time in
            let now = StorySwipe.settled(from: from, to: to, velocity: speed, time: time)
            swipe.x = now.x
            return now.done
        }, done: done)
    }

    private func settled() {
        swipe.x = 0
        swipe.side = 0
        swiping = false
    }

    // MARK: Swiping up to reply

    /// Reply and Like rise with the finger (`StoryLift`), the story dimming as they go (`StoryDim`). Only
    /// a drag up on someone else's story gets here (`StorySwipePan`).
    private func liftMoved(_ translation: CGFloat) {
        if !lifting {
            lifting = true
            holding = false
        }
        swipe.lift = min(translation, 0)
    }

    /// Far or fast enough, it lets go into the reply card with the keyboard; short of that, or when the
    /// system took the touch (`velocity` nil), Reply falls back and the story plays on.
    private func liftEnded(_ translation: CGFloat, velocity: CGFloat?) {
        guard lifting else { return }
        if let velocity, StorySwipe.opensReply(translation: translation, velocity: velocity) {
            startReply()
        } else {
            lifting = false
            withAnimation(FatlineStyle.storyLiftBack) { swipe.lift = 0 }
        }
    }

    private func loadViews() async {
        guard let story, isYours else { return }
        views = nil
        views = try? await model.storyViews(story)
    }

    /// A tick and a bounce on like, neither on unlike; a warning as a like that didn't go through flips back.
    private func like(_ story: NetworkPost) {
        let key = story.hash.lowercased()
        let was = liked[key] ?? story.liked
        liked[key] = !was
        if !was {
            likeBounces += 1
            Platform.haptic(.pick)
        }
        likeTaps += 1
        let tap = likeTaps
        Task {
            let sent = await model.toggleLike(story, liked: was)
            guard !sent, tap == likeTaps else { return }
            liked[key] = was
            Platform.haptic(.problem)
        }
    }

    private func delete() {
        guard let story else { return }
        Task {
            do {
                try await model.deleteStory(story)
                Platform.haptic(.done)
                deleted.insert(story.hash.lowercased())
                if stories(person).isEmpty {
                    dismiss()
                } else {
                    index = min(index, stories(person).count - 1)
                }
            } catch {
                Platform.haptic(.problem)
                problem = Problem(message: error.localizedDescription)
            }
        }
    }

    /// The card comes up with the keyboard, the story dimming behind it, rather than all at once.
    private func startReply() {
        replyFailure = nil
        withAnimation(FatlineStyle.storyReplyIn) {
            replying = true
            // From where a drag up left Reply, so the card rises out of it.
            swipe.lift = 0
            lifting = false
        }
        replyFocused = true
    }

    /// Puts the reply away, keeping what was typed for this story, and the story plays on. Away faster
    /// than it came.
    private func cancelReply() {
        replyFocused = false
        withAnimation(FatlineStyle.storyReplyOut) { replying = false }
    }

    /// Posts the reply in the background so the card dismisses at 0 ms and the story plays on immediately.
    private func sendReply() {
        guard let story, !sending else { return }
        let text = replyText.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Platform.haptic(.tap)
        replyFailure = nil
        replyText.text = ""
        cancelReply()
        model.replyToStoryInBackground(story, text: text)
    }

    private func startReport() {
        reportNote = ""
        reporting = true
    }

    /// As a post's Report: the network has it, or the alert says why not. The Reported toast shows under
    /// the viewer, so a tap says it went.
    private func report() {
        guard let story else { return }
        let note = String(reportNote.trimmingCharacters(in: .whitespacesAndNewlines).prefix(NetworkMessages.maxReportCharacters))
        Task {
            do {
                try await model.report(story, note: note)
                Platform.haptic(.done)
            } catch {
                Platform.haptic(.problem)
                problem = Problem(title: "Couldn’t report the story", message: error.localizedDescription)
            }
        }
    }

    private func pictureURL(_ story: NetworkPost) -> URL? {
        model.cast(for: story).pictures.first?.url
    }

    private func pictureThumbhash(_ story: NetworkPost) -> String? {
        model.cast(for: story).pictures.first?.thumbhash
    }

    /// The story's picture: the one loaded for it, or one already in memory, as a picture `preloadNext`
    /// fetched is, so it draws on the story's first frame rather than after `play()` starts.
    private func shownPicture(_ url: URL) -> CGImage? {
        if let picture, picture.url == url { return picture.image }
        return CastImages.cached(url, maxPixels: CastImages.feedPicturePixels)
    }

    private func avatar(_ person: NetworkStoryPerson) -> URL? {
        let link = person.avatar ?? model.member(fid: person.fid)?.avatar
        return link.flatMap { FeedCast.networkMediaURL($0, host: host) }
    }
}

/// How far the story showing has played, from 0 to 1, by the clock rather than by ticks: `filled` is set to
/// where it stands and animated linearly to 1 over what's left, so the bar moves on every frame the screen
/// draws with no wakes, and a pause sets it where it got to. A class, so `StoryViewer` can move it without
/// reading it: only `StoryBars` does.
@MainActor @Observable
private final class StoryClock {
    /// How full the bar showing is drawn.
    var filled: Double = 0
    /// How far it had played when it last started or paused.
    @ObservationIgnored private var played: Double = 0
    /// When it last started playing; nil while it waits or is paused.
    @ObservationIgnored private var since: Date?
    /// The story's picture is in and it has begun, so a resume plays it; before then it waits.
    @ObservationIgnored private var begun = false

    var running: Bool { since != nil }

    /// What's left to play, in seconds; while paused, all of it.
    var remaining: TimeInterval {
        let left = (1 - played) * NetworkStories.showSeconds
        guard let since else { return left }
        return left - Date.now.timeIntervalSince(since)
    }

    /// Empty and waiting, for a story that's just come up.
    func reset() {
        since = nil
        begun = false
        played = 0
        show(0)
    }

    /// From the start, playing unless `paused`.
    func start(paused: Bool) {
        reset()
        begun = true
        if !paused { run() }
    }

    func pause() {
        guard let since else { return }
        played = min(played + Date.now.timeIntervalSince(since) / NetworkStories.showSeconds, 1)
        self.since = nil
        show(played)
    }

    func resume() {
        guard begun, since == nil else { return }
        run()
    }

    private func run() {
        since = .now
        withAnimation(.linear(duration: max((1 - played) * NetworkStories.showSeconds, 0))) { filled = 1 }
    }

    /// Sets the bar at once, ending the animation it was in.
    private func show(_ value: Double) {
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) { filled = value }
    }
}

/// The reply card: whose story, the reply, and Post, which says where it goes. Its corners and Post's
/// are concentric, as the opened post's reply card is. Its own view, reading the text, so typing
/// redraws it alone.
private struct StoryReplyCard: View {
    @Bindable var reply: ReplyText
    var focused: FocusState<Bool>.Binding
    let who: String
    /// The network's name, whose feed the reply shows in.
    let network: String
    let limit: Int
    let failure: String?
    let sending: Bool
    let send: () -> Void

    var body: some View {
        let count = NetworkMessages.characterCount(reply.text)
        let empty = reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            Text("Replying to \(Text(verbatim: who).font(FatlineStyle.metaStrong))’s story")
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
                .lineLimit(1)
            if let failure {
                Text(failure)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TextField("Reply", text: $reply.text, prompt: Text("Your reply").foregroundStyle(FatlineStyle.secondary), axis: .vertical)
                .font(FatlineStyle.body)
                .lineSpacing(FatlineStyle.bodyLineSpacing)
                .lineLimit(1...5)
                .foregroundStyle(FatlineStyle.storyText)
                .focused(focused)
                .accessibilityIdentifier("story-reply-text")
            HStack(spacing: FatlineStyle.itemGap) {
                // A reply goes when the story does.
                Text(verbatim: "In \(network)’s feed until the story ends")
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if count >= limit - 30 {
                    Text("\(count) / \(limit)")
                        .font(FatlineStyle.meta)
                        .monospacedDigit()
                        .foregroundStyle(count > limit ? FatlineStyle.danger : FatlineStyle.secondary)
                }
                Button(sending ? "Posting…" : "Post", action: send)
                    .buttonStyle(FatlinePrimaryButton(compact: true, minWidth: FatlineStyle.postPillWidth))
                    .disabled(empty || count > limit || sending)
                    .accessibilityIdentifier("story-reply-post")
            }
            .padding(.top, FatlineStyle.castGap)
        }
        .padding(FatlineStyle.groupGap)
        .glassEffect(.regular.tint(PictureViewer.glassTint), in: RoundedRectangle(cornerRadius: FatlineStyle.glassCardRadius, style: .continuous))
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.bottom, FatlineStyle.itemGap)
    }
}

/// One bar a story: those before the one showing full, the one showing as far as it's played, or
/// empty on a person a swipe is turning to (no `clock`). The fill is scaled across, not laid out, so it
/// moves without a layout pass.
private struct StoryBars: View {
    let hashes: [String]
    let index: Int
    let clock: StoryClock?

    var body: some View {
        ForEach(Array(hashes.enumerated()), id: \.element) { at, _ in
            bar(at < index ? 1 : at == index ? clock?.filled ?? 0 : 0)
        }
    }

    private func bar(_ filled: Double) -> some View {
        Rectangle()
            .fill(FatlineStyle.storyText.opacity(0.4))
            .overlay {
                Rectangle()
                    .fill(FatlineStyle.storyText)
                    .scaleEffect(x: filled, anchor: .leading)
            }
            .clipShape(.capsule)
            .frame(height: FatlineStyle.storyBar)
    }
}

private extension View {
    /// The story's glass, or while swiping between people (`flat`) a flat tint the same colour: glass
    /// turned in 3D draws as dark blobs, and even `Glass.identity` drew out of place.
    @ViewBuilder func storyGlass(in shape: some Shape, flat: Bool) -> some View {
        if flat {
            background(PictureViewer.glassTint, in: shape)
        } else {
            glassEffect(.regular.tint(PictureViewer.glassTint).interactive(), in: shape)
        }
    }
}

/// Reply and Like rising with a drag up toward the reply card, on the person showing. Reads the drag in
/// its own body, so a drag's frames redraw only this offset, as `StoryCubeTurn` does for a swipe.
private struct StoryLift: ViewModifier {
    let drag: StorySwipeDrag
    let live: Bool

    func body(content: Content) -> some View {
        content.offset(y: live ? StorySwipe.lifted(drag.lift) : 0)
    }
}

/// The story dimmed under the reply card, and toward it as a drag up lifts Reply. Its own view, reading
/// the drag, so a drag's frames redraw it alone. Under the card, a tap on it puts the reply away.
private struct StoryDim: View {
    let drag: StorySwipeDrag
    let replying: Bool
    let cancel: () -> Void

    var body: some View {
        Color.black
            .opacity(FatlineStyle.storyReplyDim * (replying ? 1 : StorySwipe.liftProgress(drag.lift)))
            .contentShape(.rect)
            .allowsHitTesting(replying)
            .onTapGesture(perform: cancel)
            .accessibilityHidden(true)
    }
}

/// The bars, name and buttons, or the controls at the bottom, gone while a finger holds the story, as
/// Instagram's are, so the picture shows whole. They go once the hold is a hold, not on a tap's touch,
/// and come back as the finger lifts.
private struct StoryChrome: ViewModifier {
    let hidden: Bool

    func body(content: Content) -> some View {
        content
            .opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .animation(hidden ? FatlineStyle.storyChromeOut : FatlineStyle.storyChromeIn, value: hidden)
    }
}

/// A swipe between people under way. A class, so a drag's frames redraw only `StoryCubeTurn`.
@MainActor @Observable
private final class StorySwipeDrag {
    /// How far the faces have turned, in points: toward the next person below zero.
    var x: CGFloat = 0
    /// Who's beside the person showing: 1 the next, -1 the one before, 0 nobody.
    var side = 0
    /// The viewer's width: a whole turn.
    var width: CGFloat = 0
    /// A drag up toward the reply card: how far the finger has moved, in points, below zero.
    var lift: CGFloat = 0
    /// Decided on a drag's first move: across swipes between people; down is the system's close.
    @ObservationIgnored var across: Bool?
    /// Where the drag picked the faces up, in the finger's points: 0, or where a settle was caught.
    @ObservationIgnored var base: CGFloat = 0
    /// Turning or springing back after the finger lifts, which a drag catches.
    @ObservationIgnored let settle = StorySettle()
}

/// Runs a settle on the screen's frames, handing `step` the seconds since it began until it says it's
/// done. Not a SwiftUI animation, whose value in flight can't be read, so a finger couldn't catch it.
@MainActor
private final class StorySettle: NSObject {
    private var link: CADisplayLink?
    private var began: CFTimeInterval = 0
    private var step: ((Double) -> Bool)?
    private var done: (() -> Void)?

    var running: Bool { link != nil }

    func run(step: @escaping (Double) -> Bool, done: @escaping () -> Void) {
        stop()
        self.step = step
        self.done = done
        began = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// Stops where it is, without `done`.
    func stop() {
        link?.invalidate()
        link = nil
        step = nil
        done = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard let step else { return }
        if step(link.targetTimestamp - began) {
            let done = self.done
            stop()
            done?()
        }
    }
}

/// The swipe between people, a pan that begins only for a drag across, or up toward the reply (`up`), so
/// a drag down is left to the zoom transition's close, which waits for it to fail. A SwiftUI
/// `DragGesture` took every drag, and swiping down stopped closing.
private struct StorySwipePan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    /// Whether a drag up may begin, toward the reply.
    let up: Bool
    /// How far across the finger has moved.
    let moved: (CGFloat) -> Void
    /// How far across it went and how fast it was going, in points a second, as it lifted; nil
    /// velocity when the system took the touch.
    let ended: (CGFloat, CGFloat?) -> Void
    /// For a drag up: how far down the finger has moved, below zero.
    let movedUp: (CGFloat) -> Void
    /// For a drag up: how far down it went and how fast, as it lifted; nil velocity as for `ended`.
    let endedUp: (CGFloat, CGFloat?) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = enabled
        context.coordinator.allowsUp = up
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        if context.coordinator.up {
            let down = recognizer.translation(in: nil).y
            switch recognizer.state {
            case .began, .changed: movedUp(down)
            case .ended: endedUp(down, recognizer.velocity(in: nil).y)
            case .cancelled, .failed: endedUp(down, nil)
            default: break
            }
            return
        }
        // In the window's space, so the face turning under the finger doesn't move what it measures.
        let across = recognizer.translation(in: nil).x
        switch recognizer.state {
        case .began, .changed: moved(across)
        case .ended: ended(across, recognizer.velocity(in: nil).x)
        case .cancelled, .failed: ended(across, nil)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// Whether a drag up may begin, as the viewer last said.
        var allowsUp = false
        /// Whether the drag under way goes up, decided as it begins.
        var up = false

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
            let moved = pan.translation(in: nil)
            let size = CGSize(width: moved.x, height: moved.y)
            up = StorySwipe.isUp(size)
            return StorySwipe.isAcross(size) || (up && allowsUp)
        }

        /// A pan further out, as the zoom close is, waits to see whether this one goes across.
        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            guard other is UIPanGestureRecognizer, let view = recognizer.view, let outer = other.view, outer !== view else { return false }
            return view.isDescendant(of: outer)
        }
    }
}

/// One person's story as a face of the cube: `side` 0 for the person showing, 1 the next, -1 the one
/// before.
private struct StoryCubeFace<Content: View>: Identifiable {
    let id: UInt64
    let side: Int
    let content: Content
}

/// The people as faces of a cube, as Instagram's: the person showing turns away about the edge it
/// shares with the one coming in. With Reduce Motion, the one coming in fades in over it instead.
private struct StoryCube<Content: View>: View {
    let swipe: StorySwipeDrag
    let faces: [StoryCubeFace<Content>]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The screen's safe area, which each face lays out over and gets back as padding: a turned face has
    /// none of its own, and its story stopped short of the screen's top and bottom. Not the bottom: the
    /// controls sit up from the screen's edge already, and the keyboard's comes through on its own.
    @State private var insets = EdgeInsets()

    var body: some View {
        ZStack {
            ForEach(faces.filter { $0.side == 0 || $0.side == swipe.side }) { face in
                face.content
                    .safeAreaPadding(insets)
                    .allowsHitTesting(face.side == 0)
                    .modifier(StoryCubeTurn(swipe: swipe, side: face.side, fades: reduceMotion))
            }
        }
        .ignoresSafeArea(.container)
        .onGeometryChange(for: EdgeInsets.self) { proxy in
            var insets = proxy.safeAreaInsets
            insets.bottom = 0
            return insets
        } action: { insets = $0 }
    }
}

/// Where one face sits as the cube turns: moved over by the drag and turned about its shared edge, so
/// the two faces meet there, the far edges going back and darker. With Reduce Motion, the face coming in
/// fades in over the one showing. Only this reads the drag, so only it redraws.
private struct StoryCubeTurn: ViewModifier {
    let swipe: StorySwipeDrag
    let side: Int
    let fades: Bool

    func body(content: Content) -> some View {
        let width = max(swipe.width, 1)
        let shift = CGFloat(side) * width + swipe.x
        let turned = min(abs(shift) / width, 1)
        if fades {
            content.opacity(side == 0 ? 1 : 1 - turned)
        } else {
            content
                .overlay {
                    Color.black.opacity(turned * StorySwipe.shade).ignoresSafeArea().allowsHitTesting(false)
                }
                .modifier(StoryCubeProjection(shift: shift))
        }
    }
}

/// A face moved over by `shift` and turned that share of a quarter turn about the edge it shares with
/// the face beside it, seen from in front of the screen's middle. The shared edge stays in the screen,
/// so the two faces meet there with no gap; `rotation3DEffect` turned them inside out, with one.
private struct StoryCubeProjection: GeometryEffect {
    var shift: CGFloat

    var animatableData: CGFloat {
        get { shift }
        set { shift = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        guard size.width > 0 else { return ProjectionTransform() }
        let turned = shift / size.width
        // Right of where it rests, a face turns about its leading edge; left of it, about its trailing edge.
        let hinge = turned > 0 ? 0 : size.width
        var eye = CATransform3DIdentity
        eye.m34 = -1 / (size.width * StorySwipe.depth)
        let steps = [
            CATransform3DMakeTranslation(-hinge, -size.height / 2, 0),
            CATransform3DMakeRotation(turned * StorySwipe.turnDegrees * .pi / 180, 0, 1, 0),
            CATransform3DMakeTranslation(hinge + shift - size.width / 2, 0, 0),
            eye,
            CATransform3DMakeTranslation(size.width / 2, size.height / 2, 0),
        ]
        return ProjectionTransform(steps.dropFirst().reduce(steps[0], CATransform3DConcat))
    }
}

/// Who watched your story, newest first, likers marked with a heart.
private struct StoryViewersSheet: View {
    let story: NetworkPost
    let views: NetworkStoryViews?
    let host: String

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var loaded: NetworkStoryViews?

    var body: some View {
        let shown = loaded ?? views
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if shown == nil {
                        ForEach(0..<min(max(story.views ?? 3, 1), 6), id: \.self) { index in
                            if index > 0 { FatlineDivider(inset: FatlineStyle.gutter).padding(.leading, FatlineStyle.avatarSize + FatlineStyle.avatarGap) }
                            PersonSkeletonRow()
                        }
                    } else if let shown, shown.viewers.isEmpty {
                        Text("Nobody has seen it yet.")
                            .font(FatlineStyle.body)
                            .foregroundStyle(FatlineStyle.secondary)
                            .padding(FatlineStyle.sectionGap)
                    }
                    ForEach(shown?.viewers ?? []) { viewer in
                        if viewer.id != shown?.viewers.first?.id { FatlineDivider(inset: FatlineStyle.gutter).padding(.leading, FatlineStyle.avatarSize + FatlineStyle.avatarGap) }
                        row(viewer)
                    }
                }
            }
            .fatlineTitle(shown.map { "Seen by \($0.count)" } ?? "Seen by")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .background(FatlineStyle.paper.ignoresSafeArea())
        }
        .presentationDetents([.medium, .large])
        // Dark, as the viewer under it is.
        .environment(\.colorScheme, .dark)
        .task { loaded = try? await model.storyViews(story) }
    }

    private func row(_ viewer: NetworkStoryViews.Viewer) -> some View {
        let name = model.handle(for: viewer.fid, named: viewer.username)
        return HStack(spacing: FatlineStyle.avatarGap) {
            CastAvatar(url: viewer.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) }, handle: name,
                       generated: GeneratedPicture(handle: name))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: name)
                    .font(FatlineStyle.bodyStrong)
                    .lineLimit(1)
                Text(verbatim: FeedCast.shortAge(of: Date(timeIntervalSince1970: TimeInterval(viewer.time)), at: .now))
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if viewer.liked {
                Image(systemName: "heart.fill")
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.storyLiked)
                    .accessibilityLabel("Liked it")
            }
        }
        .foregroundStyle(FatlineStyle.ink)
        .padding(.horizontal, FatlineStyle.gutter)
        .frame(minHeight: FatlineStyle.listRowHeight)
        .accessibilityElement(children: .combine)
    }
}

/// iPhone Duo open: the story at its own shape, as tall as the screen, centered in the safe area (left
/// of the vertical bar), over `backdrop`; taps beside it go back on the left and on on the right. Half
/// open, it centers past the fold instead, its name, time and reply field with it, so none of it bends.
/// Where the screen is tall, as on every iPhone and the Duo closed, the story fills it.
private struct StoryCard<Backdrop: View, Face: View>: View {
    let tap: ((Bool) -> Void)?
    @ViewBuilder let backdrop: (CGFloat) -> Backdrop
    @ViewBuilder let face: () -> Face

    var body: some View {
        GeometryReader { geometry in
            let insets = geometry.safeAreaInsets
            // The safe area's width, the screen's height: the face runs to the top and bottom edges.
            let space = CGSize(width: geometry.size.width, height: geometry.size.height + insets.top + insets.bottom)
            if let width = StoryFrame.cardWidth(in: space) {
                // Where the card's space starts: past the fold when there's room there, else the edge.
                let start = pastFold(geometry).flatMap { geometry.size.width - $0 >= width ? $0 : nil } ?? 0
                HStack(spacing: 0) {
                    beside(next: false)
                        .frame(width: start + (geometry.size.width - start - width) / 2)
                    face().frame(width: width)
                    beside(next: true)
                }
                .background { backdrop(width).ignoresSafeArea() }
            } else {
                face()
            }
        }
    }

    /// Half open, where the fold ends from the leading edge; nil open flat, closed, and before iOS 27.1.
    private func pastFold(_ geometry: GeometryProxy) -> CGFloat? {
        #if compiler(>=6.4)
        guard #available(iOS 27.1, *) else { return nil }
        let fold = geometry.reservedRegions(kind: .division).first { $0.isActive && $0.frame.height > $0.frame.width }
        guard let end = fold?.frame.maxX, end > 0, end < geometry.size.width else { return nil }
        return end
        #else
        return nil
        #endif
    }

    private func beside(next: Bool) -> some View {
        Color.clear
            .contentShape(.rect)
            .onTapGesture { tap?(next) }
            .accessibilityHidden(true)
    }
}

