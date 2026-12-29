import SwiftUI

/// The banner when people start talking in the Lobby: two of their faces, "jun and ola are talking" over the
/// newest line, and an X, in a glass capsule at the top of the screen. A tap opens the Lobby; it goes after
/// five seconds, on the X, or on a swipe up.
struct LobbyTalkBanner: View {
    let talk: NetworkLobbyTalk
    let open: () -> Void
    let dismiss: () -> Void

    /// The banner: 68 tall, two 30-point faces in a 44-point box.
    static let height: CGFloat = 68
    static let face: CGFloat = 30
    static let faces: CGFloat = 44
    /// How far a swipe up goes before the banner leaves.
    static let swipe: CGFloat = 20
    static let shows: Duration = .seconds(5)

    /// How far a finger has pulled it up, 0 at rest.
    @State private var lift: CGFloat = 0

    var body: some View {
        HStack(spacing: 0) {
            Button {
                Platform.haptic(.tap)
                open()
            } label: {
                HStack(spacing: FatlineStyle.groupGap) {
                    faces
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: title)
                            .font(FatlineStyle.postStrong)
                            .foregroundStyle(FatlineStyle.ink)
                        Text(verbatim: "\(talk.line.username): \(talk.line.text)")
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                    }
                    .lineLimit(1)
                    .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.leading, FatlineStyle.groupGap)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title) in the Lobby")
            .accessibilityIdentifier("lobby-talk")
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(FatlineStyle.tertiary)
                    .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .padding(.trailing, FatlineStyle.groupGap)
            .accessibilityLabel("Dismiss")
            .accessibilityIdentifier("lobby-talk-dismiss")
        }
        .frame(height: Self.height)
        // Paper at 90% under the glass, so the bar's title and buttons don't read through it.
        .background(FatlineStyle.paper.opacity(FatlineStyle.glassBacking), in: .capsule)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, FatlineStyle.itemGap)
        .offset(y: lift)
        .simultaneousGesture(
            DragGesture(minimumDistance: FatlineStyle.itemGap)
                .onChanged { value in lift = min(0, value.translation.height) }
                .onEnded { value in
                    if value.translation.height < -Self.swipe {
                        dismiss()
                    } else {
                        withAnimation(.snappy) { lift = 0 }
                    }
                }
        )
        .task(id: talk.since) {
            do { try await Task.sleep(for: Self.shows) } catch { return }
            dismiss()
        }
    }

    /// "jun and ola are talking", or "jun, ola, and rafa are talking" (`PushNote.list`, as the notification says it).
    private var title: String {
        let names = talk.people.map(\.username)
        return PushNote.list(names) + (names.count == 1 ? " is talking" : " are talking")
    }

    /// The first two faces, the first at the top left and the second over it at the bottom right, each
    /// ringed in paper. One alone sits in the middle.
    private var faces: some View {
        let people = Array(talk.people.prefix(2))
        return ZStack {
            ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                LobbyFace(person: person, size: Self.face)
                    .background { Circle().fill(FatlineStyle.paper).padding(-FatlineStyle.faceRing) }
                    .frame(width: Self.faces, height: Self.faces,
                           alignment: people.count == 1 ? .center : index == 0 ? .topLeading : .bottomTrailing)
            }
        }
        .frame(width: Self.faces, height: Self.faces)
        .accessibilityHidden(true)
    }
}

/// Shows `LobbyTalkBanner` over a network's tabs when the Lobby's bar read brings a conversation that
/// `NetworkLobbyTalkAlert` says to show: you're not in it, the Lobby isn't on screen, it's newer than the
/// last banner, and an hour has gone by since that one. While a sheet,
/// the composer or stories cover the tabs, it waits until they've gone.
struct LobbyTalkAlerts: ViewModifier {
    /// The Lobby is on screen: the Chat tab, or on a stack in iPhone Duo's split. The banner never shows there.
    let lobbyOnScreen: Bool
    /// Something covers the tabs.
    let covered: Bool
    let open: () -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showing: NetworkLobbyTalk?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let showing {
                    LobbyTalkBanner(talk: showing, open: {
                        hide()
                        open()
                    }, dismiss: hide)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .onChange(of: model.lobby.talk, initial: true) { _, talk in consider(talk) }
            .onChange(of: covered) { _, covered in if !covered { consider(model.lobby.talk) } }
            .onChange(of: lobbyOnScreen) { _, onScreen in if onScreen { hide() } }
            .onChange(of: model.selectedHost) { hide() }
    }

    private func consider(_ talk: NetworkLobbyTalk?) {
        guard let host = model.selectedHost, !covered, showing == nil else { return }
        let alert = NetworkLobbyTalkAlert(talk: talk, you: model.ownFID, lobbyOnScreen: lobbyOnScreen, now: .now,
                                          last: NetworkLobbyTalkAlert.lastShown(host))
        guard alert.shows, let talk, let shown = alert.shown else { return }
        NetworkLobbyTalkAlert.keep(shown, for: host)
        Platform.haptic(.tap)
        withAnimation(reduceMotion ? nil : .snappy) { showing = talk }
    }

    private func hide() {
        guard showing != nil else { return }
        withAnimation(reduceMotion ? nil : .snappy) { showing = nil }
    }
}
