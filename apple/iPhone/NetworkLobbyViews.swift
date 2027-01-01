import SwiftUI
import Synchronization

/// The Lobby's glass circle in the top bar of iPhone Duo's split, beside Compose. Everywhere else the Lobby
/// is the Chat tab. On networks without stories, the circle grows into up to three overlapping faces while
/// anyone else is in. On a network that has a Lobby (`NetworkModel.showsLobby`).
struct NetworkLobbyButton: View {
    let open: () -> Void

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let others = model.showsStories ? [] : NetworkLobby.othersHere(model.lobby.here, you: model.ownFID)
        Button(action: open) {
            if !others.isEmpty {
                HStack(spacing: -FatlineStyle.faceOverlap) {
                    ForEach(Array(others.prefix(3).enumerated()), id: \.element.id) { index, person in
                        LobbyFace(person: person, size: FatlineStyle.faceSize)
                            .overlay { Circle().strokeBorder(FatlineStyle.paper, lineWidth: FatlineStyle.faceRing) }
                            .zIndex(Double(3 - index))
                    }
                }
                .padding(.horizontal, FatlineStyle.castGap)
                .frame(minWidth: FatlineStyle.toolbarMark, minHeight: FatlineStyle.toolbarMark)
            } else {
                // Small, in the mark's square, so the circle stays the mark's round size.
                Image(systemName: "bubble.left")
                    .imageScale(.small)
                    .frame(width: FatlineStyle.toolbarMark, height: FatlineStyle.toolbarMark)
            }
        }
        .accessibilityLabel(others.isEmpty ? "Lobby" : "Lobby, \(others.count) here")
        .accessibilityIdentifier("network-lobby")
    }
}

/// Who's in the Lobby, where the title goes in Home's, Activity's and the Lobby's bar: up to five faces in a
/// glass capsule as tall as the bar's buttons, then how many more, and no words. A tap on Home and Activity
/// opens the room, and in the room shows everyone.
struct LobbyFacesButton: View {
    /// `NetworkLobby.barFaces`, never empty.
    let people: [NetworkLobbyPerson]
    let tap: () -> Void

    /// 28 across, so one face alone is a 44 circle with 8 all round.
    static let face: CGFloat = 28
    static let mostFaces = 5

    var body: some View {
        // On the narrowest screen (320 across, Display Zoom) five and a count don't fit between the buttons.
        ViewThatFits(in: .horizontal) {
            button(faces: Self.mostFaces)
            button(faces: Self.mostFaces - 1)
        }
    }

    private func button(faces: Int) -> some View {
        let shown = Array(people.prefix(faces))
        let more = people.count - shown.count
        return Button {
            Platform.haptic(.tap)
            tap()
        } label: {
            HStack(spacing: -FatlineStyle.activityAvatarOverlap) {
                ForEach(shown) { person in
                    LobbyFace(person: person, size: Self.face)
                        .clipShape(FaceBeforeAnother(followed: more > 0 || person.id != shown.last?.id))
                        .transition(.scale.combined(with: .opacity))
                }
                if more > 0 {
                    Text(verbatim: "+\(more)")
                        .font(FatlineStyle.metaStrong)
                        .foregroundStyle(FatlineStyle.ink)
                        .fixedSize()
                        .padding(.horizontal, FatlineStyle.castGap)
                        .frame(minWidth: Self.face, minHeight: Self.face)
                        .background(FatlineStyle.quiet, in: .capsule)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.horizontal, FatlineStyle.itemGap)
            .frame(height: FatlineStyle.buttonHitHeight)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel(people.count == 1 ? "\(people[0].username) is in the Lobby" : "\(people.count) people are in the Lobby")
        .accessibilityIdentifier("lobby-faces")
    }
}

/// A face's circle, less a bite where the next one overlaps it, `faceRing` wider all round, so the glass
/// shows between them. A paper ring drawn there came out gray: glass makes fills on it translucent.
private struct FaceBeforeAnother: Shape {
    let followed: Bool

    func path(in rect: CGRect) -> Path {
        let face = Path(ellipseIn: rect)
        guard followed else { return face }
        let next = rect.offsetBy(dx: rect.width - FatlineStyle.activityAvatarOverlap, dy: 0)
        return face.subtracting(Path(ellipseIn: next.insetBy(dx: -FatlineStyle.faceRing, dy: -FatlineStyle.faceRing)))
    }
}

/// The Lobby's live dot, in `mention` green, on the Chat tab. A ring grows from it to `LobbyLiveDot.pulse`
/// and fades, every 1.6 seconds; none under Reduce Motion. `ring` draws paper around it, so it reads over an
/// icon.
struct LobbyLiveDot: View {
    let size: CGFloat
    var ring: CGFloat = 0

    /// How far the pulse grows past the dot.
    static let pulse: CGFloat = 6
    static let pulseTime: TimeInterval = 1.6

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(FatlineStyle.mention)
            .frame(width: size, height: size)
            .background {
                if ring > 0 { Circle().fill(FatlineStyle.paper).padding(-ring) }
            }
            .background {
                if !reduceMotion {
                    Circle()
                        .fill(FatlineStyle.mention)
                        .keyframeAnimator(initialValue: 0.0, repeating: true) { circle, grown in
                            circle
                                .padding(-Self.pulse * grown)
                                .opacity(1 - grown)
                        } keyframes: { _ in
                            LinearKeyframe(1, duration: Self.pulseTime, timingCurve: .easeOut)
                        }
                }
            }
            .accessibilityHidden(true)
    }
}

/// A member's face in the Lobby, from the picture link the room sent, or their generated picture.
struct LobbyFace: View {
    let person: NetworkLobbyPerson
    var size = FatlineStyle.activityAvatarSize

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let url = model.selectedHost.flatMap { host in person.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) } }
        CastAvatar(url: url, handle: person.username, size: size, generated: GeneratedPicture(username: person.username, fid: person.fid))
            .frame(width: size, height: size)
    }
}

/// The Lobby: the faces of who's here, you last, where its title goes (`LobbyFacesButton`), a tap on them
/// opening Here now, the last 24 hours' lines as bubbles, and a glass field. Its bar is Home's and
/// Activity's, without Search, so switching tabs moves nothing. Others' lines sit on the left under their
/// name, a run of them sharing one name and face; yours sit on the right in ink. A line you say shows at
/// once, faded while it goes. Lines fade in their last 15 minutes and go at their end. Swipe a line right, or
/// hold it, to answer it: the answer quotes it, and a tap on the quote shows the line. Who's typing shows as
/// dots under the rest. The room stays fresh while it shows (`NetworkModel.keepLobbyFresh`), which counts you
/// there.
struct NetworkLobbyView: View {
    @Environment(NetworkModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.drawerTabRoom) private var tabRoom
    /// The Chat tab, where the field sits over the app's tab row until the keyboard takes the row away.
    var inTab = false
    /// The line the next one answers, shown over the field until it's sent or let go.
    @State private var replying: NetworkLobbyQuote?
    @State private var position = ScrollPosition(edge: .bottom)
    /// Whether the room keeps to its newest line: true while you're at the bottom, so it stays there as
    /// the bars settle on opening, the keyboard comes and goes, the field grows and lines arrive; false
    /// once you scroll up, until you scroll back down.
    @State private var following = true
    /// Whether a finger, a fling or an animated scroll is moving the room: `following` waits for it to stop.
    @State private var scrolling = false
    @State private var showingHere = false
    /// What the swipe that put the keyboard away does to the room as the finger lifts.
    @State private var swipe = LobbySwipe()
    @FocusState private var focused: Bool
    /// The field's glass and the X's, so the X comes out of the field and goes back into it.
    @Namespace private var glass

    var body: some View {
        let room = model.lobby
        let you = model.ownFID
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: FatlineStyle.groupGap) {
                    pill
                    if room.loaded && room.lines.isEmpty && room.outgoing.isEmpty {
                        Text("Nobody’s said anything yet.")
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                    }
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        let now = Int64(context.date.timeIntervalSince1970)
                        let runs = NetworkLobby.runs(room.lines.filter { $0.ends > now })
                        // Lines still going join your last run when it's the newest, as more of the same run.
                        let joining = !room.outgoing.isEmpty && runs.last?.first.fid == you
                        let actions = LobbyLineActions(reply: reply, show: { id in show(id, proxy) })
                        VStack(spacing: FatlineStyle.groupGap) {
                            ForEach(runs) { run in
                                if run.first.fid == you {
                                    let joined = joining && run.id == runs.last?.id
                                    VStack(spacing: FatlineStyle.castGap) {
                                        LobbyYourRun(run: run, now: now, ends: !joined, actions: actions)
                                        if joined { outgoing(room.outgoing) }
                                    }
                                } else {
                                    LobbyTheirRun(run: run, now: now, actions: actions)
                                }
                            }
                            if !room.outgoing.isEmpty && !joining {
                                outgoing(room.outgoing)
                            }
                        }
                    }
                    // Ticks only while someone's typing, so their dots go at their end without waiting for a read.
                    if !room.typing.isEmpty {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let typing = room.typing(now: Int64(context.date.timeIntervalSince1970)).filter { $0.fid != you }
                            if !typing.isEmpty { LobbyTypingRow(people: typing) }
                        }
                    }
                }
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.vertical, FatlineStyle.groupGap)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            // The anchor alone opens the room short of its newest line, under the field: it places the room
            // while the push is still settling the bars and the field's inset, and keeps that offset once
            // they've settled. So while you're following, anything that leaves the room off its bottom puts
            // it back.
            .onScrollGeometryChange(for: CGFloat.self, of: \.belowNewest) { _, below in
                if following, !scrolling, abs(below) > 1 { position.scrollTo(edge: .bottom) }
            }
            .onScrollPhaseChange { old, phase, context in
                scrolling = phase != .idle
                // Another touch, before the room has settled or after a swipe that never scrolled it, is its own.
                let coasting = old == .decelerating || old == .animating
                if coasting && phase != .idle || old == .idle && phase == .tracking { swipe.settles = false }
                guard phase == .idle else { return }
                let below = abs(context.geometry.belowNewest)
                following = below <= 1 || swipe.settles
                // The bars can still be settling as the finger lifts, and leave the room just short.
                if swipe.settles, below > 1 { withAnimation(.snappy) { position.scrollTo(edge: .bottom) } }
                swipe.settles = false
            }
            .scrollTargetBehavior(swipe)
            // The system's interactive dismissal waits for the finger to reach the keyboard, so only a long,
            // hard swipe takes. A light one anywhere does it here.
            .scrollDismissesKeyboard(.never)
            .gesture(LobbySwipeDown(isOn: focused, swipe: swipe) {
                swipe.settles = following
                focused = false
            })
            .safeAreaInset(edge: .bottom, spacing: 0) { field }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .networkTitle("Lobby", faces: LobbyTitleFaces(withYou: true) { showingHere = true })
        .sheet(isPresented: $showingHere) { NetworkLobbyHereSheet() }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await model.keepLobbyFresh()
        }
    }

    /// What the room is: a quiet capsule over the lines.
    private var pill: some View {
        HStack(spacing: FatlineStyle.castGap) {
            Image(systemName: "timer")
                .accessibilityHidden(true)
            Text("Messages delete after 24 hours")
        }
        .font(FatlineStyle.meta)
        .foregroundStyle(FatlineStyle.secondary)
        .padding(.horizontal, FatlineStyle.groupGap)
        .padding(.vertical, FatlineStyle.castGap)
        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
    }

    /// Answers `line`: it shows over the field, which takes the keyboard.
    private func reply(_ line: NetworkLobbyLine) {
        replying = NetworkLobbyQuote(line)
        focused = true
        Platform.haptic(.tap)
    }

    /// Shows the line a quote names, if it's still in the room.
    private func show(_ id: Int64, _ proxy: ScrollViewProxy) {
        withAnimation { proxy.scrollTo(LobbyLineActions.scrollID(id), anchor: .center) }
    }

    /// Lines said here that the network hasn't answered for, on your side: faded while they go, then
    /// "Sending" under them; one that didn't go has a red mark and a tap to try again.
    private func outgoing(_ lines: [NetworkLobbyOutgoing]) -> some View {
        VStack(alignment: .trailing, spacing: FatlineStyle.castGap) {
            ForEach(lines) { said in
                if case .failed = said.state {
                    Button { model.retryInLobby(said.id) } label: {
                        VStack(alignment: .trailing, spacing: FatlineStyle.castGap) {
                            HStack(spacing: FatlineStyle.itemGap) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(FatlineStyle.bigGlyph)
                                    .foregroundStyle(FatlineStyle.danger)
                                LobbyBubble(text: said.text, yours: true, tail: said.id == lines.last?.id, quote: said.reply)
                            }
                            Text("Not sent. Tap to try again.")
                                .font(FatlineStyle.meta)
                                .foregroundStyle(FatlineStyle.danger)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Try again", systemImage: "arrow.clockwise") { model.retryInLobby(said.id) }
                        Button("Delete", systemImage: "trash", role: .destructive) { model.lobby.discard(said.id) }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("network-lobby-failed")
                } else {
                    LobbyBubble(text: said.text, yours: true, tail: said.id == lines.last?.id, quote: said.reply)
                        .opacity(0.5)
                        .accessibilityIdentifier("network-lobby-sending")
                }
            }
            if lines.contains(where: { if case .failed = $0.state { false } else { true } }) {
                HStack(spacing: FatlineStyle.castGap) {
                    Image(systemName: "clock")
                    Text("Sending")
                }
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
            }
        }
        .padding(.leading, FatlineStyle.lobbyBubbleInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// iMessage's field in our green: a glass capsule riding the keyboard, with Send in it once there's
    /// something to send. While you type, an X comes out of its leading side, where iMessage has its plus,
    /// and puts the keyboard away, keeping what's typed. A long line wraps and the field grows, up to five
    /// lines, Send and the X staying at the bottom; Return still sends. Answering a line, who and what sit
    /// over it, with a close button over Send.
    private var field: some View {
        GlassEffectContainer(spacing: FatlineStyle.itemGap) {
            HStack(alignment: .bottom, spacing: FatlineStyle.groupGap) {
                if focused { hideKeyboard }
                VStack(alignment: .leading, spacing: 0) {
                    if let replying { replyBar(replying) }
                    LobbyEntry(replying: $replying, focused: $focused) {
                        withAnimation { position.scrollTo(edge: .bottom) }
                    }
                }
                .padding(.leading, FatlineStyle.gutter)
                .padding(.trailing, FatlineStyle.lobbyFieldInset)
                .padding(.vertical, FatlineStyle.lobbyFieldInset)
                .contentShape(.rect)
                .onTapGesture { focused = true }
                // A capsule while it's one line; taller, its corners stay the same.
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: Self.fieldCorner, style: .continuous))
                .glassEffectID("field", in: glass)
            }
        }
        .animation(Platform.reduceMotion ? nil : .snappy, value: focused)
        .padding(.horizontal, FatlineStyle.gutter)
        // Over the tabs it sits as far above their pills as New post does on Home.
        .padding(.bottom, overTabs ? FatlineStyle.drawerNewPostGap : FatlineStyle.gutter)
        // The tab row's fade, behind the field: from where the newest line rests to paper by a one-line
        // field's middle, so lines dissolve under the glass and none show between it and the tabs.
        .background {
            if overTabs { BottomFade(fade: FatlineStyle.groupGap + Self.fieldCorner, rise: FatlineStyle.groupGap) }
        }
    }

    /// Puts the keyboard away, which brings the tabs back.
    private var hideKeyboard: some View {
        Button { focused = false } label: {
            Image(systemName: "xmark")
                .font(FatlineStyle.bodyStrong)
                .frame(width: FatlineStyle.lobbyFieldHeight, height: FatlineStyle.lobbyFieldHeight)
                .contentShape(.circle.inset(by: (FatlineStyle.lobbyFieldHeight - FatlineStyle.buttonHitHeight) / 2))
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .glassEffectID("hide-keyboard", in: glass)
        .accessibilityLabel("Hide keyboard")
        .accessibilityIdentifier("network-lobby-hide-keyboard")
    }

    /// Half a one-line field's height.
    private static let fieldCorner = FatlineStyle.lobbyFieldHeight / 2
    private var overTabs: Bool { inTab && tabRoom > 0 }

    /// "Replying to quinn" and their line, on the field's text line, and a close button on Send's.
    private func replyBar(_ quote: NetworkLobbyQuote) -> some View {
        HStack(spacing: FatlineStyle.itemGap) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Replying to \(quote.username)")
                    .font(FatlineStyle.metaStrong)
                    .lineLimit(1)
                Text(verbatim: quote.text)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { replying = nil } label: {
                Image(systemName: "xmark")
                    .font(FatlineStyle.metaStrong)
                    .foregroundStyle(FatlineStyle.secondary)
                    .frame(width: FatlineStyle.lobbySendWidth, height: FatlineStyle.compactButtonHeight)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Don’t reply")
            .accessibilityIdentifier("network-lobby-reply-cancel")
        }
        // 8 under the field's top, with the 6 round everything in it.
        .padding(.top, FatlineStyle.itemGap - FatlineStyle.lobbyFieldInset)
        .accessibilityIdentifier("network-lobby-replying")
    }
}

/// The Lobby's field and Send, with what's typed held here rather than on the room, so a keystroke
/// redraws the field, not every bubble in the room.
private struct LobbyEntry: View {
    @Environment(NetworkModel.self) private var model
    /// The line the next one answers, which Send says and lets go.
    @Binding var replying: NetworkLobbyQuote?
    var focused: FocusState<Bool>.Binding
    /// After Send: the room goes down to the line.
    let sent: () -> Void
    @State private var draft = ""

    private var count: Int { NetworkMessages.characterCount(draft) }
    /// Send shows only with something typed, as iMessage's does.
    private var hasText: Bool { !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canSend: Bool { hasText && count <= NetworkLobby.maxCharacters }

    var body: some View {
        HStack(alignment: .bottom, spacing: FatlineStyle.itemGap) {
            TextField("Message", text: $draft, prompt: Text("Message").foregroundStyle(FatlineStyle.secondary), axis: .vertical)
                .font(FatlineStyle.body)
                // No line spacing: the field stops growing at five lines of the font's own height, so
                // spacing pushed the fifth past it and scrolled the first under the top.
                .lineLimit(1...5)
                .focused(focused)
                .submitLabel(.send)
                .onSubmit(send)
                .onChange(of: draft) { old, new in
                    let typed = NetworkLobby.typed(new, after: old)
                    guard typed.send || typed.text != new else {
                        // Typing, not the field emptied by Send: the others see your dots.
                        if !new.trimmingCharacters(in: .whitespaces).isEmpty { model.typingInLobby() }
                        return
                    }
                    draft = typed.text
                    if typed.send { send() }
                }
                // One line sits centred on Send; more grow from 4 inside its height.
                .padding(.vertical, FatlineStyle.castGap)
                .frame(minHeight: FatlineStyle.lobbySendHeight)
                // With no Send, the words end as far from the field's edge as they start.
                .padding(.trailing, hasText ? 0 : FatlineStyle.gutter - FatlineStyle.lobbyFieldInset)
                .accessibilityIdentifier("network-lobby-text")
            if count >= NetworkLobby.maxCharacters - 30 {
                Text("\(count)")
                    .font(FatlineStyle.meta)
                    .monospacedDigit()
                    .foregroundStyle(count > NetworkLobby.maxCharacters ? FatlineStyle.danger : FatlineStyle.secondary)
                    .frame(height: FatlineStyle.lobbySendHeight)
            }
            if hasText {
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(FatlineStyle.bodyStrong)
                        .foregroundStyle(FatlineStyle.actionInk)
                        .frame(width: FatlineStyle.lobbySendWidth, height: FatlineStyle.lobbySendHeight)
                        .background(FatlineStyle.action, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        .opacity(canSend ? 1 : 0.4)
                        .contentShape(.rect.inset(by: -FatlineStyle.lobbyFieldInset))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("network-lobby-send")
                .demoTarget("lobby.send", perform: send)
                .transition(.scale(scale: 0.3).combined(with: .opacity))
            }
        }
        .animation(Platform.reduceMotion ? nil : .snappy(duration: 0.25), value: hasText)
    }

    /// The line shows at once and the field is ready for the next, keyboard and all, as a chat's is; the
    /// network gets them in order.
    private func send() {
        guard canSend else { return }
        model.sayInLobby(draft.trimmingCharacters(in: .whitespacesAndNewlines), reply: replying)
        replying = nil
        draft = ""
        focused.wrappedValue = true
        Platform.haptic(.done)
        sent()
    }
}

private extension ScrollGeometry {
    /// How far the room's bottom sits below what shows over the field: 0 at the newest line, more when
    /// scrolled up, less when there's space under it. `containerSize` is the scroll view less its insets
    /// (the bars, the field, the keyboard), and the offset counts from under the top bar's inset.
    var belowNewest: CGFloat {
        max(contentSize.height - containerSize.height, 0) - contentInsets.top - contentOffset.y
    }
}

/// Someone else's run: their name and how old it is (or how long it has left), the bubbles, and their
/// face by the last bubble.
private struct LobbyTheirRun: View {
    let run: NetworkLobbyRun
    let now: Int64
    let actions: LobbyLineActions

    var body: some View {
        HStack(alignment: .bottom, spacing: FatlineStyle.avatarGap) {
            LobbyFace(person: run.person, size: FatlineStyle.toolbarMark)
                .opacity(NetworkLobby.opacity(run.lines[run.lines.count - 1], now: now))
            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                HStack(alignment: .firstTextBaseline, spacing: FatlineStyle.itemGap) {
                    Text(verbatim: run.first.username)
                        .font(FatlineStyle.metaStrong)
                    Text(NetworkLobby.age(run.first, now: now))
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                }
                .padding(.leading, FatlineStyle.groupGap)
                .opacity(NetworkLobby.opacity(run.first, now: now))
                ForEach(run.lines) { line in
                    LobbyBubble(text: line.text, yours: false, tail: line.id == run.lines.last?.id, quote: line.reply, show: actions.show)
                        .opacity(NetworkLobby.opacity(line, now: now))
                        .lobbyLine(line, actions)
                }
            }
            Spacer(minLength: FatlineStyle.lobbyBubbleInset)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Your run, on the right, with no name or face. `ends` is false while lines still going follow it.
private struct LobbyYourRun: View {
    let run: NetworkLobbyRun
    let now: Int64
    var ends = true
    let actions: LobbyLineActions

    var body: some View {
        VStack(alignment: .trailing, spacing: FatlineStyle.castGap) {
            ForEach(run.lines) { line in
                LobbyBubble(text: line.text, yours: true, tail: ends && line.id == run.lines.last?.id, quote: line.reply, show: actions.show)
                    .opacity(NetworkLobby.opacity(line, now: now))
                    .lobbyLine(line, actions)
            }
        }
        .padding(.leading, FatlineStyle.lobbyBubbleInset)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("You: " + run.lines.map(\.text).joined(separator: ". "))
    }
}

/// One line as a bubble: quiet for others, ink for yours, the corner by the face (or your edge) nearly
/// square on a run's last. An answer quotes its line at the top, 8 in from the bubble's edges so the
/// corners are concentric, its words on the line's own 12 keyline; a tap on the quote shows the line.
private struct LobbyBubble: View {
    let text: String
    let yours: Bool
    var tail = false
    var quote: NetworkLobbyQuote? = nil
    var show: ((Int64) -> Void)? = nil

    var body: some View {
        let round = FatlineStyle.lobbyBubbleRadius
        let corner = tail ? FatlineStyle.lobbyBubbleTail : round
        Group {
            if let quote {
                LobbyColumn(spacing: FatlineStyle.castGap) {
                    Button { show?(quote.id) } label: { LobbyQuoteBox(quote: quote, yours: yours) }
                        .buttonStyle(.plain)
                        .disabled(show == nil)
                        .accessibilityIdentifier("network-lobby-quote")
                    words
                        .padding(.horizontal, FatlineStyle.groupGap - FatlineStyle.itemGap)
                }
                .padding(FatlineStyle.itemGap)
            } else {
                words
                    .padding(.horizontal, FatlineStyle.groupGap)
                    .padding(.vertical, FatlineStyle.itemGap)
            }
        }
        .background(yours ? FatlineStyle.action : FatlineStyle.quiet,
                    in: UnevenRoundedRectangle(topLeadingRadius: round, bottomLeadingRadius: yours ? round : corner,
                                               bottomTrailingRadius: yours ? corner : round, topTrailingRadius: round,
                                               style: .continuous))
    }

    private var words: some View {
        Text(verbatim: text)
            .font(FatlineStyle.post)
            .lineSpacing(FatlineStyle.bodyLineSpacing)
            .foregroundStyle(yours ? FatlineStyle.actionInk : FatlineStyle.ink)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The line an answer quotes, inside its bubble: who said it and the first two lines of it, on a
/// lighter (or, in ink, a darker) panel.
private struct LobbyQuoteBox: View {
    let quote: NetworkLobbyQuote
    let yours: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: quote.username)
                .font(FatlineStyle.metaStrong)
            Text(verbatim: quote.text)
                .font(FatlineStyle.meta)
                .lineLimit(2)
                .opacity(0.8)
        }
        .foregroundStyle(yours ? FatlineStyle.actionInk : FatlineStyle.ink)
        .padding(.horizontal, FatlineStyle.groupGap - FatlineStyle.itemGap)
        .padding(.vertical, FatlineStyle.castGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(yours ? FatlineStyle.actionInk.opacity(0.15) : FatlineStyle.paper.opacity(0.7),
                    in: .rect(cornerRadius: FatlineStyle.lobbyBubbleRadius - FatlineStyle.itemGap, style: .continuous))
        .contentShape(.rect)
    }
}

/// A column as wide as its widest child at its own size, within what it's offered, every child then
/// given that width: so a short answer's bubble is as wide as its quote, and a short quote's panel as
/// wide as the answer.
private struct LobbyColumn: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = self.width(proposal, subviews)
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + spacing * CGFloat(max(subviews.count - 1, 0)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for subview in subviews {
            let offer = ProposedViewSize(width: bounds.width, height: nil)
            let height = subview.sizeThatFits(offer).height
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
            y += height + spacing
        }
    }

    /// The widest child's own width, no wider than offered. Asked with no width, a panel that fills
    /// whatever it's given says its content's.
    private func width(_ proposal: ProposedViewSize, _ subviews: Subviews) -> CGFloat {
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return min(widest, proposal.width ?? widest)
    }
}

/// What a line in the room can do: be answered, and show the line its quote names.
private struct LobbyLineActions {
    let reply: (NetworkLobbyLine) -> Void
    let show: (Int64) -> Void

    /// The id a line's bubble has in the room's scroll view, apart from its run's.
    static func scrollID(_ id: Int64) -> String { "lobby-line-\(id)" }
}

private extension View {
    /// A line's bubble in the room: found by its quote's tap, answered by a swipe right or from its
    /// menu, and copied from the menu.
    func lobbyLine(_ line: NetworkLobbyLine, _ actions: LobbyLineActions) -> some View {
        modifier(LobbySwipeToReply(demoName: "lobby.line.\(line.id)") { actions.reply(line) })
            .contextMenu {
                Button("Reply", systemImage: "arrowshape.turn.up.left") { actions.reply(line) }
                Button("Copy", systemImage: "doc.on.doc") { Platform.copyToClipboard(line.text) }
            }
            .id(LobbyLineActions.scrollID(line.id))
    }
}

/// Swipe a line right to answer it, as in Messages: the bubble follows the finger, an arrow shows in
/// the space it leaves, and let go past 48 it answers. A tap marks the point. Only a pan that starts
/// sideways and to the right begins it, so the room still scrolls (`LobbySidewaysPan`).
private struct LobbySwipeToReply: ViewModifier {
    /// Where the walkthrough swipes it (WalkthroughShots).
    var demoName = ""
    let reply: () -> Void
    @State private var pull: CGFloat = 0

    /// How far to pull to answer: the clear space kept on a bubble's far side.
    private var reach: CGFloat { FatlineStyle.lobbyBubbleInset }

    func body(content: Content) -> some View {
        ZStack(alignment: .leading) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(FatlineStyle.metaStrong)
                .foregroundStyle(FatlineStyle.secondary)
                .opacity(Double(min(pull / reach, 1)))
                .accessibilityHidden(true)
            content
                .offset(x: pull)
        }
        .demoTarget(demoName) {
            // As a finger's swipe: out past the reach, then back as the line is answered.
            withAnimation(.easeOut(duration: 0.25)) { pull = reach }
            Task {
                try? await Task.sleep(for: .seconds(0.3))
                reply()
                withAnimation(.snappy) { pull = 0 }
            }
        }
        .gesture(LobbySidewaysPan { moved in
            // Past the reach it pulls a third as far, so it feels held.
            let next = moved <= reach ? max(moved, 0) : reach + (moved - reach) / 3
            if (pull < reach) != (next < reach), next >= reach { Platform.haptic(.tap) }
            pull = next
        } ended: { moved in
            if moved >= reach { reply() }
            withAnimation(.snappy) { pull = 0 }
        })
    }
}

/// A pan that begins only when it starts moving right more than up or down, so it never takes a
/// scroll from the room.
private struct LobbySidewaysPan: UIGestureRecognizerRepresentable {
    let changed: (CGFloat) -> Void
    let ended: (CGFloat) -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let moved = recognizer.translation(in: recognizer.view).x
        switch recognizer.state {
        case .changed: changed(moved)
        case .ended: ended(moved)
        case .cancelled, .failed: ended(0)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return velocity.x > abs(velocity.y)
        }
    }
}

/// Where the room goes after the swipe that put the keyboard away. From the newest line a light one means only
/// that, so the room settles back there rather than coasting up into older lines.
private final class LobbySwipe: ScrollTargetBehavior, Sendable {
    // SwiftUI doesn't promise `updateTarget` the main thread.
    private let settling = Mutex(false)
    var settles: Bool {
        get { settling.withLock { $0 } }
        set { settling.withLock { $0 = newValue } }
    }

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard settles else { return }
        target.rect.origin.y = max(context.contentSize.height - target.rect.height, 0)
        target.anchor = .bottom
    }
}

/// A light swipe down anywhere on the room's lines, once, while the keyboard's up: `lobbySwipeDown`, or
/// `lobbyFlickDown` at a flick's speed, counted from the highest the finger's been. It rides along with the
/// room's own scroll, which it takes nothing from.
private struct LobbySwipeDown: UIGestureRecognizerRepresentable {
    let isOn: Bool
    let swipe: LobbySwipe
    let swiped: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        pan.isEnabled = isOn
        return pan
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        // Not off under a finger, whose whole way counts (`lobbySwipeScrolls`).
        let underFinger = recognizer.state == .began || recognizer.state == .changed
        if isOn || !underFinger { recognizer.isEnabled = isOn }
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let y = recognizer.translation(in: recognizer.view).y
        let coordinator = context.coordinator
        switch recognizer.state {
        case .began:
            coordinator.highest = min(y, 0)
            coordinator.done = false
            fallthrough
        case .changed:
            coordinator.highest = min(coordinator.highest, y)
            let down = y - coordinator.highest
            if down > FatlineStyle.lobbySwipeScrolls { swipe.settles = false }
            guard !coordinator.done, down >= FatlineStyle.lobbySwipeDown
                    || down >= FatlineStyle.lobbyFlickDown && recognizer.velocity(in: recognizer.view).y >= FatlineStyle.lobbyFlickSpeed
            else { return }
            coordinator.done = true
            swiped()
        case .ended, .cancelled, .failed:
            recognizer.isEnabled = isOn
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var highest: CGFloat = 0
        var done = false

        /// A sideways swipe on a line answers it.
        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            return abs(velocity.y) >= abs(velocity.x)
        }

        /// Only beside the room's own scroll: sliding to a choice in a held line's menu isn't a swipe.
        func gestureRecognizer(_: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other is UIPanGestureRecognizer && other.view is UIScrollView
        }
    }
}

/// Who's typing, under the rest: the first one's face, "quinn is typing" where a run's name goes, and a
/// bubble of three dots, a line's height, lighting in turn.
private struct LobbyTypingRow: View {
    let people: [NetworkLobbyPerson]

    var body: some View {
        HStack(alignment: .bottom, spacing: FatlineStyle.avatarGap) {
            LobbyFace(person: people[0], size: FatlineStyle.toolbarMark)
            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                Text(verbatim: NetworkLobby.typingLine(people))
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineLimit(1)
                    .padding(.leading, FatlineStyle.groupGap)
                ZStack {
                    // One line of a bubble's words, so the dots' bubble is a one-line bubble's height.
                    Text(verbatim: " ")
                        .font(FatlineStyle.post)
                        .lineSpacing(FatlineStyle.bodyLineSpacing)
                        .hidden()
                    LobbyTypingDots()
                }
                .padding(.horizontal, FatlineStyle.groupGap)
                .padding(.vertical, FatlineStyle.itemGap)
                .background(FatlineStyle.quiet,
                            in: UnevenRoundedRectangle(topLeadingRadius: FatlineStyle.lobbyBubbleRadius, bottomLeadingRadius: FatlineStyle.lobbyBubbleTail,
                                                       bottomTrailingRadius: FatlineStyle.lobbyBubbleRadius, topTrailingRadius: FatlineStyle.lobbyBubbleRadius,
                                                       style: .continuous))
            }
            Spacer(minLength: FatlineStyle.lobbyBubbleInset)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NetworkLobby.typingLine(people))
        .accessibilityIdentifier("network-lobby-typing")
    }
}

/// Three dots, each lit in turn.
private struct LobbyTypingDots: View {
    var body: some View {
        PhaseAnimator([0, 1, 2]) { lit in
            HStack(spacing: FatlineStyle.castGap) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(FatlineStyle.secondary)
                        .frame(width: FatlineStyle.itemGap, height: FatlineStyle.itemGap)
                        .opacity(index == lit ? 1 : 0.35)
                }
            }
        } animation: { _ in .easeInOut(duration: 0.35) }
    }
}

/// Here now: everyone with the Lobby open in the last minute, others first and you last, from the faces
/// in the room's top bar (`LobbyFacesButton`). Then those who left it in the last five minutes and still count as in, each
/// marked "a few minutes ago".
struct NetworkLobbyHereSheet: View {
    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let you = model.ownFID
        let here = model.lobby.here
        // In the faces' order, so the list starts as they do.
        let people = NetworkLobby.barFaces(here.filter { $0.away != true }, you: you, withYou: true)
            + NetworkLobby.barFaces(here.filter { $0.away == true }, you: you, withYou: true)
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    Text("In the Lobby now or in the last 5 minutes")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, FatlineStyle.gutter)
                        .padding(.bottom, FatlineStyle.itemGap)
                    ForEach(people) { person in
                        if person.id != people.first?.id {
                            FatlineDivider(inset: FatlineStyle.gutter)
                                .padding(.leading, FatlineStyle.activityAvatarSize + FatlineStyle.groupGap)
                        }
                        HStack(spacing: FatlineStyle.groupGap) {
                            LobbyFace(person: person)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(verbatim: person.username)
                                    .font(FatlineStyle.body)
                                    .lineLimit(1)
                                if person.away == true {
                                    Text("a few minutes ago")
                                        .font(FatlineStyle.meta)
                                        .foregroundStyle(FatlineStyle.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if person.fid == you {
                                Text("You")
                                    .font(FatlineStyle.meta)
                                    .foregroundStyle(FatlineStyle.secondary)
                            }
                        }
                        .padding(.horizontal, FatlineStyle.gutter)
                        .frame(minHeight: FatlineStyle.listRowHeight)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .fatlineTitle("Here now")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .background(FatlineStyle.paper.ignoresSafeArea())
        }
        .presentationDetents([.medium, .large])
    }
}
