import SwiftUI
import UserNotifications

// The intro sheet: one reusable sheet for anything new. The Lobby's intro is its first use.

/// A glyph in a circle, a heading and a line under it, one to three points, a primary button, and a quiet
/// second one that can be left out (Continue alone is a plain update). A system sheet only as tall as what's
/// on it, which iOS floats in from the screen's edges.
struct IntroSheet: View {
    /// One point: a symbol in the green, a title, and a line under it.
    struct Point: Identifiable, Equatable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { symbol + title }
    }

    /// A button's words and what it does.
    struct Choice {
        let title: String
        let action: () -> Void
    }

    /// An SF Symbol, in a circle above the heading.
    let glyph: String
    let heading: String
    let subheading: String
    /// One to three; more are left out.
    let points: [Point]
    let primary: Choice
    var secondary: Choice?
    /// While the primary's work is under way: both buttons wait, and the sheet can't be pulled down.
    var working = false

    @State private var height: CGFloat = 0
    /// The room iOS adds below a sheet's detent: the home bar's, as the screen it came from measured it.
    @Environment(\.homeBarHeight) private var homeBar
    /// What's on the sheet, less the room iOS adds below the detent. Taller than the screen allows, it scrolls.
    private var detent: CGFloat? { height > 0 ? max(height - homeBar, 1) : nil }

    // The sheet's numbers that the type scale and grid don't already name.
    private static let glyphCircle = FatlineStyle.profilePictureSize
    private static let glyphSize: CGFloat = 30
    private static let pointGlyphSize: CGFloat = 24
    private static let pointColumn = FatlineStyle.activityAvatarSize
    /// The point glyph's top a little under the title's line top.
    private static let pointGlyphTop: CGFloat = 2
    private static let primaryHeight: CGFloat = 52
    /// 32 above the glyph, 24 at the sides and below the buttons, 32 between the three groups.
    private static let top = FatlineStyle.welcomeSection
    private static let inset = FatlineStyle.sectionGap
    private static let groupGap = FatlineStyle.welcomeSection

    var body: some View {
        ScrollView {
            VStack(spacing: Self.groupGap) {
                head
                VStack(alignment: .leading, spacing: FatlineStyle.gutter) {
                    ForEach(points.prefix(3)) { point($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                buttons
            }
            .padding(.top, Self.top)
            .padding([.horizontal, .bottom], Self.inset)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(FatlineStyle.ink)
        // The sheet keeps the home bar's room below what's on it. The buttons' own room is enough, so what's on
        // it runs to the sheet's edge and the detent leaves that room out, as "Sign in on the web?" does.
        .ignoresSafeArea(.container, edges: .bottom)
        // Only as tall as what's on it, so the screen it came from stays in view above it.
        .presentationDetents(detent.map { [.height($0)] } ?? [.medium])
        .presentationDragIndicator(.hidden)
        .presentationBackground(FatlineStyle.paper)
        .interactiveDismissDisabled(working)
    }

    private var head: some View {
        VStack(spacing: FatlineStyle.gutter) {
            Image(systemName: glyph)
                .font(.system(size: Self.glyphSize, weight: .regular))
                .foregroundStyle(FatlineStyle.mention)
                .frame(width: Self.glyphCircle, height: Self.glyphCircle)
                .background(FatlineStyle.quiet, in: .circle)
                .accessibilityHidden(true)
            VStack(spacing: FatlineStyle.castGap) {
                Text(verbatim: heading)
                    .font(FatlineStyle.screenTitle)
                    .accessibilityAddTraits(.isHeader)
                Text(verbatim: subheading)
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.secondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }

    private func point(_ point: Point) -> some View {
        HStack(alignment: .top, spacing: FatlineStyle.groupGap) {
            Image(systemName: point.symbol)
                .font(.system(size: Self.pointGlyphSize, weight: .regular))
                .foregroundStyle(FatlineStyle.mention)
                .frame(width: Self.pointColumn, alignment: .leading)
                .padding(.top, Self.pointGlyphTop)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: point.title)
                    .font(FatlineStyle.bodyStrong)
                Text(verbatim: point.detail)
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private var buttons: some View {
        VStack(spacing: FatlineStyle.itemGap) {
            Button(action: primary.action) {
                Text(verbatim: primary.title)
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(FatlineStyle.actionInk)
                    .frame(maxWidth: .infinity, minHeight: Self.primaryHeight)
                    .background(FatlineStyle.action, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                    .opacity(working ? 0.6 : 1)
                    .contentShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            }
            .buttonStyle(PressFade())
            .accessibilityIdentifier("intro-primary")
            if let secondary {
                Button(action: secondary.action) {
                    Text(verbatim: secondary.title)
                        .font(FatlineStyle.bodyStrong)
                        .foregroundStyle(FatlineStyle.ink)
                        .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                }
                .buttonStyle(PressFade())
                .accessibilityIdentifier("intro-secondary")
            }
        }
        .disabled(working)
    }

    /// Dims while held, as `FatlinePrimaryButton` does.
    private struct PressFade: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.78 : 1)
        }
    }
}

// MARK: The Lobby intro

/// The Lobby's intro sheet, once per device, on Home's root: when the selected network has let you in, shows
/// its Lobby, and says it sends Lobby alerts. Turn On Lobby Alerts turns them on for every network you're in
/// that sends them; with them already on for this network, the sheet says so and offers Continue alone.
struct LobbyIntro: ViewModifier {
    /// What the sheet says: the alerts offer, or Continue where they're already on.
    enum Kind: Equatable {
        case offer
        case alertsOn
    }

    /// The sheet as it opened, so Turn On can't change it under the person.
    struct Showing: Identifiable, Equatable {
        let network: String
        let kind: Kind
        var id: String { network }
    }

    /// The sheet's old name stays in the key, so a phone that has seen it doesn't see it again.
    static let seenKey = "whatsNewLobby" + DevProfile.suffix

    /// Whether the intro shows for `membership`, the selected network, and which: nil once this device has
    /// seen it, and for a network that hasn't let you in, has no Lobby here, or doesn't send Lobby alerts.
    static func kind(seen: Bool, membership: NetworkMembership?, showsLobby: Bool) -> Kind? {
        guard !seen, let membership, membership.status == .approved, showsLobby, membership.lobbyAlerts == true else { return nil }
        return membership.pushChoices?.lobby == true ? .alertsOn : .offer
    }

    /// The networks Turn On covers: every one that has let you in and sends Lobby alerts, not yet on.
    static func turnOnHosts(_ memberships: [NetworkMembership]) -> [String] {
        memberships.filter { $0.status == .approved && $0.lobbyAlerts == true && $0.pushChoices?.lobby != true }.map(\.host)
    }

    static func points(_ kind: Kind) -> [IntroSheet.Point] {
        [
            .init(symbol: "person.2", title: "Drop in any time", detail: "One room for the whole network. Whoever’s around answers."),
            .init(symbol: "timer", title: "Gone after 24 hours", detail: "Every message deletes itself a day after it’s sent."),
            .init(symbol: "bell", title: kind == .alertsOn ? "Lobby alerts are on" : "Lobby alerts",
                  detail: "When two or more people are talking, at most once an hour."),
        ]
    }

    /// The network's required Set Up is up or due, which comes first.
    let waits: Bool
    /// True from when the sheet is due until it closes, so the Lobby's banner (`LobbyTalkAlerts`) waits
    /// rather than showing, unseen, under it.
    @Binding var covers: Bool

    @Environment(NetworkModel.self) private var model
    @State private var showing: Showing?
    @State private var working = false

    /// What the check waits on: a change in any of them looks again.
    private struct Key: Hashable {
        let host: String?
        let kind: Kind?
    }

    private var kind: Kind? {
        #if DEBUG
        if WalkthroughDemo.isOn { return nil }
        #endif
        if waits { return nil }
        return Self.kind(seen: UserDefaults.standard.bool(forKey: Self.seenKey), membership: model.selected, showsLobby: model.showsLobby)
    }

    func body(content: Content) -> some View {
        content
            .task(id: Key(host: model.selectedHost, kind: showing == nil ? kind : nil)) {
                guard showing == nil, kind != nil else { return }
                // Once Home has settled, and after iOS's own notifications alert on a first sign-in.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let kind, let network = model.selected?.title else { return }
                UserDefaults.standard.set(true, forKey: Self.seenKey)
                showing = Showing(network: network, kind: kind)
            }
            .sheet(item: $showing) { shown in
                sheet(shown)
            }
            // Due (not yet seen, its conditions hold) or open: the second before it opens counts too.
            .onChange(of: showing != nil || kind != nil, initial: true) { _, now in covers = now }
    }

    private func sheet(_ shown: Showing) -> some View {
        IntroSheet(
            glyph: "bubble.left",
            heading: "The Lobby is open",
            subheading: "A chat room for everyone in \(shown.network).",
            points: Self.points(shown.kind),
            primary: shown.kind == .alertsOn
                ? .init(title: "Continue") { showing = nil }
                : .init(title: "Turn on Lobby alerts", action: turnOn),
            secondary: shown.kind == .alertsOn ? nil : .init(title: "Not now") { showing = nil },
            working: working
        )
        .tint(FatlineStyle.action)
    }

    /// iOS's own alert first, where it hasn't asked yet, then Lobby alerts on for each network that sends
    /// them. The sheet closes either way; a network that can't be told keeps them off, as Notifications shows.
    private func turnOn() {
        guard !working else { return }
        Platform.haptic(.tap)
        working = true
        Task {
            let push = PushCenter.shared
            await push.ask(for: nil)
            let allowed: Set<UNAuthorizationStatus> = [.authorized, .provisional, .ephemeral]
            working = false
            showing = nil
            guard allowed.contains(push.authorization) else { return }
            for host in Self.turnOnHosts(model.opened) {
                var choices = model.pushChoices(for: host)
                choices.lobby = true
                try? await model.setPushChoices(choices, for: host)
            }
        }
    }
}
