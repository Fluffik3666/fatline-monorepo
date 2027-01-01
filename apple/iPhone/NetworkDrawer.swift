import SwiftUI

// The drawer and tabs: Home, Activity and Chat as icons along the bottom, Search at the top right, New post
// floating over Home, and everything else, every member included, in a drawer behind the network's mark. The
// screen slides right to show the drawer and keeps `FatlineStyle.drawerSliver` of itself showing, which
// closes it. It breaks from the HIG on purpose.

/// The drawer under the screen: the screen slides right by the drawer's width to show it. A tap or a swipe
/// left on what's left of the screen closes it.
struct DrawerShell<Drawer: View, Content: View>: View {
    @Binding var open: Bool
    @ViewBuilder let drawer: () -> Drawer
    @ViewBuilder let content: (_ bottomInset: CGFloat) -> Content

    @GestureState private var drag: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width - FatlineStyle.drawerSliver, 0)
            // Following a finger back toward closed, never past either end.
            let shift = open ? min(max(width + drag, 0), width) : 0
            ZStack(alignment: .topLeading) {
                drawer()
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .background(FatlineStyle.paper.ignoresSafeArea())
                    .opacity(open ? 1 : 0)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
                content(proxy.safeAreaInsets.bottom)
                    // A mask, not a clip: the screen's bars reach past its safe area, and a clip would cut them off.
                    .mask {
                        RoundedRectangle(cornerRadius: open ? FatlineStyle.drawerScreenCorner : 0, style: .continuous)
                            .ignoresSafeArea()
                    }
                    .shadow(color: .black.opacity(open ? 0.12 : 0), radius: FatlineStyle.sectionGap, x: -FatlineStyle.itemGap)
                    .overlay {
                        if open {
                            // What's left of the screen: tap or swipe it to close.
                            Color.clear
                                .contentShape(.rect)
                                .ignoresSafeArea()
                                .onTapGesture { close() }
                                .gesture(DragGesture(minimumDistance: FatlineStyle.itemGap)
                                    .updating($drag) { value, state, _ in state = value.translation.width }
                                    .onEnded { value in
                                        if value.translation.width < -width / 4 { close() }
                                    })
                                .accessibilityLabel("Close the menu")
                                .accessibilityAddTraits(.isButton)
                                .accessibilityAction { close() }
                        }
                    }
                    .offset(x: shift)
            }
            .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0), value: open)
            .animation(reduceMotion ? nil : .interactiveSpring(), value: drag)
        }
    }

    private func close() {
        Platform.haptic(.tap)
        open = false
    }
}

/// What the drawer does. `NetworkHome` closes it first, then does the thing.
struct DrawerActions {
    /// Closes the drawer alone, after a network row has switched networks.
    var close: () -> Void
    var addNetwork: () -> Void
    var signIn: (String) -> Void
    var openSaved: () -> Void
    /// The Members screen, from the header over the members.
    var openMembers: (() -> Void)?
    var openSettings: () -> Void
}

/// The drawer: the network showing, whose name opens a menu of every network you're in, the networks saved on
/// this iPhone and Add Network; then Saved; then every member, the most recently active first with how long
/// ago at the trailing edge, under a header that says Members and how many and opens the Members screen. The
/// mark, the glyphs and the pictures share one column, so every name starts on one line. Settings floats
/// alone at the bottom, on the tab row's center line.
struct NetworkDrawer: View {
    let membership: NetworkMembership
    /// Whether the drawer is showing. The members wait for its first opening, so a launch loads none of their
    /// pictures.
    let open: Bool
    let actions: DrawerActions

    @Environment(NetworkModel.self) private var model
    @Environment(\.openMember) private var openMember
    @State private var opened = false

    private var approved: Bool { membership.status == .approved }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                networks
                if approved {
                    VStack(alignment: .leading, spacing: 0) {
                        Button(action: actions.openSaved) { row("Saved", symbol: "bookmark") }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("drawer-saved")
                    }
                    .padding(.top, FatlineStyle.gutter)
                    if let openMembers = actions.openMembers, opened {
                        let roster = model.members.roster()
                        if !roster.isEmpty {
                            membersHeader(roster.count, open: openMembers)
                            ForEach(roster) { member in memberRow(member) }
                        }
                    }
                }
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .padding(.bottom, FatlineStyle.sectionGap)
        }
        .scrollBounceBehavior(.basedOnSize)
        .foregroundStyle(FatlineStyle.ink)
        .safeAreaInset(edge: .bottom, spacing: 0) { controls }
        .onChange(of: open, initial: true) { _, open in
            if open { opened = true }
        }
    }

    /// Members and how many, sitting on the list under it: its words `castGap` above its 44 pt target's bottom,
    /// `groupGap` under Saved's row. It opens the Members screen, where an admin invites people.
    private func membersHeader(_ count: Int, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: FatlineStyle.castGap) {
                Text("Members")
                    .font(FatlineStyle.metaStrong)
                    .foregroundStyle(FatlineStyle.secondary)
                Text(verbatim: count.formatted())
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.tertiary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(FatlineStyle.metaStrong)
                    .foregroundStyle(FatlineStyle.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.bottom, FatlineStyle.castGap)
            .frame(height: FatlineStyle.buttonHitHeight, alignment: .bottom)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.top, FatlineStyle.groupGap)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Members, \(count.formatted())")
        .accessibilityHint("Shows every member")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("drawer-members")
    }

    /// A member: their picture in the drawer's column, their username, and how long ago they were last active. It
    /// closes the drawer and opens their profile.
    private func memberRow(_ member: NetworkMember) -> some View {
        let picture = member.avatar.flatMap { FeedCast.networkMediaURL($0, host: membership.host) }
        return Button {
            actions.close()
            openMember?(member.fid)
        } label: {
            HStack(spacing: FatlineStyle.groupGap) {
                CastAvatar(url: picture, handle: member.handle, size: FatlineStyle.drawerColumn,
                           generated: GeneratedPicture(username: member.username, fid: member.fid))
                    .accessibilityHidden(true)
                Text(verbatim: member.handle)
                    .font(FatlineStyle.body)
                    .foregroundStyle(member.muted ? FatlineStyle.secondary : FatlineStyle.ink)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                LastActive(member: member)
            }
            .frame(height: FatlineStyle.drawerRowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(member.handle)
        .accessibilityHint("Shows their profile")
        .accessibilityIdentifier("drawer-member")
    }

    /// The network showing, as big as a screen's title, on the top bar's row. Its name opens the system's menu of
    /// networks: each you're in, the one showing checked, with its address and whether it has new posts or where a
    /// request stands; then saved ones to sign in to, and Add Network. A dot beside the chevron says another has news.
    private var networks: some View {
        Menu {
            ForEach(model.memberships) { other in
                Toggle(isOn: Binding(get: { model.selectedHost == other.host }, set: { _ in show(other) })) {
                    Text(verbatim: other.status == .approved ? other.title : other.host)
                    let detail = detail(other)
                    if !detail.isEmpty { Text(verbatim: detail) }
                }
            }
            let saved = model.saved.suggestions(model.memberships)
            if !saved.isEmpty {
                Section("Saved networks") {
                    ForEach(saved) { entry in
                        Button { actions.signIn(entry.host) } label: {
                            Text(verbatim: entry.title)
                            Text(verbatim: entry.title == entry.host ? "Sign in" : "\(entry.host) · Sign in")
                        }
                    }
                }
            }
            Divider()
            Button("Add network", systemImage: "plus", action: actions.addNetwork)
                .accessibilityIdentifier("drawer-add-network")
        } label: {
            HStack(spacing: FatlineStyle.groupGap) {
                NetworkMark(name: membership.title, icon: membership.icon, iconDark: membership.iconDark, size: FatlineStyle.drawerMark)
                    .accessibilityHidden(true)
                Text(verbatim: approved ? membership.title : membership.host)
                    .font(FatlineStyle.screenTitle)
                    .foregroundStyle(FatlineStyle.ink)
                    .lineLimit(1)
                HStack(spacing: FatlineStyle.castGap) {
                    if model.othersHaveNews {
                        Circle().fill(FatlineStyle.mention).frame(width: FatlineStyle.itemGap, height: FatlineStyle.itemGap)
                    }
                    Image(systemName: "chevron.down")
                        .font(FatlineStyle.metaStrong)
                }
                .foregroundStyle(FatlineStyle.secondary)
                .accessibilityHidden(true)
            }
            .frame(height: FatlineStyle.headerHeight)
            .contentShape(.rect)
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityHint("Switches networks")
        .accessibilityIdentifier("drawer-networks")
    }

    /// Under a network's name in the menu: its address, then "New posts" while another has them, or where a
    /// request stands on one that hasn't let you in.
    private func detail(_ other: NetworkMembership) -> String {
        let showing = model.selectedHost == other.host
        let approved = other.status == .approved
        var parts: [String] = approved ? [other.host] : []
        if approved, !showing, model.hasNews(other.host) { parts.append("New posts") }
        if !approved, let standing = other.standing { parts.append(standing) }
        return parts.joined(separator: " · ")
    }

    /// Shows a network from the menu and closes the drawer on it.
    private func show(_ other: NetworkMembership) {
        Platform.haptic(.pick)
        if model.selectedHost != other.host { model.select(other.host) }
        actions.close()
    }

    private func row(_ title: String, symbol: String) -> some View {
        HStack(spacing: FatlineStyle.groupGap) {
            Image(systemName: symbol)
                .font(FatlineStyle.rowGlyph)
                .frame(width: FatlineStyle.drawerColumn)
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(FatlineStyle.body)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: FatlineStyle.drawerRowHeight)
        .contentShape(.rect)
    }

    /// Settings alone, floating at the bottom, on the tab row's center line.
    private var controls: some View {
        Button(action: actions.openSettings) {
            Image(systemName: "gearshape")
                .font(FatlineStyle.rowGlyph)
                .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settings")
        .padding(.horizontal, FatlineStyle.gutter)
        .frame(height: FatlineStyle.drawerTabRow)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background { BottomFade() }
    }
}

/// New post, floating over Home above the tab row, as X has it: the screen's main action, in a 56 pt circle
/// of glass tinted the action color. The composer zooms out of it.
struct DrawerNewPostButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(FatlineStyle.drawerNewPostGlyph)
                .foregroundStyle(FatlineStyle.actionInk)
                .frame(width: FatlineStyle.drawerNewPost, height: FatlineStyle.drawerNewPost)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(FatlineStyle.action).interactive(), in: .circle)
        .accessibilityLabel("New post")
    }
}

/// Home, Activity and Chat along the bottom: icons only, the one you're on filled in a soft pill, and no bar
/// behind them. Activity carries its count.
///
/// A touch lifts the pill into Liquid Glass. It follows the finger across the icons,
/// shows each filled as it passes under the glass, and springs onto the tab picked when the finger lifts. Only
/// the release picks, so sliding past Activity neither opens it nor clears its count.
///
/// While anyone else is in the Lobby, Chat carries its live dot, unless you're on Chat.
struct DrawerTabRow: View {
    let tabs: [FatlineTab]
    let current: FatlineTab
    let activityCount: Int
    /// How many others are in the Lobby (`NetworkLobby.othersHere`): Chat's dot shows while it's more than 0.
    let chatHere: Int
    /// Messages in chats not read yet, which show the same dot.
    var chatUnread = 0
    let pick: (FatlineTab) -> Void

    /// Chat's dot: 10 across, ringed in paper, its middle 3 past the bubble's right edge and 3.5 above its
    /// top. The offset is from the corner of the symbol's 24-point box.
    private static let chatDot: CGFloat = 10
    private static let chatDotOut = CGSize(width: 7, height: -6)
    private var showsChatDot: Bool { (chatHere > 0 || chatUnread > 0) && current != .chat && tabs.contains(.chat) }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The finger on the row, nil at rest.
    @State private var touch: Touch?
    /// The tab just picked, where the pill settles until `current` catches up.
    @State private var settling: FatlineTab?
    /// Set when the selection or tabs change under a finger: the rest of that touch does nothing.
    @State private var dropped = false
    @GestureState private var pressing = false

    private struct Touch: Equatable {
        var x: CGFloat
        /// Moved `drawerTabSlop` across: the pill follows the finger, and the release picks where it is.
        var sliding = false
        /// Has been over another tab since it began, so back on the tab you're on it's a change of mind.
        var left = false
        /// A row's height above the row: the pill goes back, and the release picks nothing.
        var away = false
    }

    private static let step = FatlineStyle.drawerTabStep
    private static let mid = FatlineStyle.drawerTabRow / 2
    /// Lifting, settling and the pill's first move to the finger: short, and no bounce.
    private static let spring = Animation.spring(duration: 0.2, bounce: 0)

    private var lifted: Bool { !reduceMotion && touch.map { !$0.away } == true }
    private var pillSize: CGSize {
        lifted ? CGSize(width: FatlineStyle.drawerTabLiftWidth, height: FatlineStyle.drawerTabLiftHeight)
            : CGSize(width: FatlineStyle.drawerTabWidth, height: FatlineStyle.drawerTabHeight)
    }
    private var pillX: CGFloat {
        if !reduceMotion, let touch, touch.sliding, !touch.away { return clamped(touch.x) }
        return center(tabs.firstIndex(of: settling ?? current) ?? 0)
    }

    private func center(_ index: Int) -> CGFloat { (CGFloat(index) + 0.5) * Self.step }
    private func clamped(_ x: CGFloat) -> CGFloat { min(max(x, center(0)), center(tabs.count - 1)) }
    /// The tab whose cell holds `x`. Cells are `step` wide and touch, so it's also the nearest center.
    private func tab(at x: CGFloat) -> FatlineTab {
        tabs[min(max(Int((x / Self.step).rounded(.down)), 0), tabs.count - 1)]
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous).fill(FatlineStyle.quiet)
                .frame(width: pillSize.width, height: pillSize.height)
                .position(x: pillX, y: Self.mid)
                .opacity(lifted ? 0 : 1)
            // The icons stay put. The pill's shape shows them filled inside it and outlined outside it, so as
            // it moves, the part of each icon under it fills. The filled part rides on the glass: under it,
            // regular glass washes an icon nearly white.
            icons(filled: false)
                .foregroundStyle(FatlineStyle.tertiary)
                .mask { pillMask(inverted: true) }
            GlassEffectContainer {
                if lifted {
                    Color.clear
                        .frame(width: pillSize.width, height: pillSize.height)
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        .glassEffectTransition(.materialize)
                        .position(x: pillX, y: Self.mid)
                }
            }
            icons(filled: true)
                .foregroundStyle(FatlineStyle.ink)
                .mask { pillMask(inverted: false) }
            badges
        }
        .accessibilityHidden(true)
        .overlay { buttons }
        .frame(width: Self.step * CGFloat(tabs.count), height: FatlineStyle.drawerTabRow)
        .contentShape(.rect)
        .highPriorityGesture(drag)
        .frame(maxWidth: .infinity)
        .frame(height: FatlineStyle.drawerTabRow)
        // On Chat the Lobby draws the fade itself, behind its field: from here it covered the field.
        .background { if current == .chat { BottomFade(fade: 0, rise: 0) } else { BottomFade() } }
        .onChange(of: current) { settling = nil; drop() }
        .onChange(of: tabs) { settling = nil; drop() }
        .onChange(of: pressing) { _, down in
            guard !down else { return }
            // A finger lifting ends the drag first. Anything left after that was cancelled by the system.
            Task { @MainActor in
                guard !pressing else { return }
                dropped = false
                if touch != nil { withAnimation(Self.spring) { touch = nil } }
            }
        }
        .onDisappear {
            touch = nil
            settling = nil
            dropped = false
        }
    }

    /// One gesture owns each touch across the cells. Only the release picks, once.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($pressing) { _, pressing, _ in pressing = true }
            .onChanged { value in
                guard !dropped else { return }
                var next = touch ?? Touch(x: value.startLocation.x)
                next.x = value.location.x
                if abs(value.translation.width) > FatlineStyle.drawerTabSlop { next.sliding = true }
                if tab(at: next.x) != tab(at: value.startLocation.x) { next.left = true }
                next.away = value.location.y < -FatlineStyle.drawerTabRow
                // Lifting, starting to follow, leaving and coming back move the pill by a spring; following,
                // as the system's own drags do.
                let changed = touch?.sliding != next.sliding || touch?.away != next.away
                withAnimation(reduceMotion ? nil : changed ? Self.spring : .interactiveSpring()) { touch = next }
            }
            .onEnded { value in
                defer { dropped = false }
                guard !dropped, let last = touch else { return }
                var picked: FatlineTab?
                if !last.away {
                    if !last.sliding {
                        picked = tab(at: value.startLocation.x)
                    // A thumb rolls more than the slop as it taps. One that stayed on the tab you're on is a
                    // tap, which takes it back to the top.
                    } else if tab(at: clamped(last.x)) != current || !last.left {
                        picked = tab(at: clamped(last.x))
                    }
                }
                withAnimation(reduceMotion ? nil : Self.spring) {
                    touch = nil
                    if let picked { settling = picked }
                }
                if let picked { choose(picked) }
            }
    }

    private func choose(_ tab: FatlineTab) {
        Platform.haptic(.pick)
        pick(tab)
    }

    /// The selection or the tabs changed under a finger: the pill goes back, and that touch picks nothing.
    private func drop() {
        guard touch != nil else { return }
        dropped = true
        withAnimation(reduceMotion ? nil : Self.spring) { touch = nil }
    }

    private func icons(filled: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                Image(systemName: Self.symbol(tab, on: filled))
                    .font(FatlineStyle.drawerTabGlyph)
                    .frame(width: Self.step, height: FatlineStyle.drawerTabRow)
            }
        }
    }

    @ViewBuilder private func pillMask(inverted: Bool) -> some View {
        let pill = RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous)
            .frame(width: pillSize.width, height: pillSize.height)
            .position(x: pillX, y: Self.mid)
        if inverted {
            Rectangle().overlay { pill.blendMode(.destinationOut) }.compositingGroup()
        } else {
            pill
        }
    }

    /// Activity's count stays over Activity, above the glass, wherever the pill goes.
    private var badges: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                Color.clear
                    .frame(width: FatlineStyle.drawerTabWidth, height: FatlineStyle.drawerTabHeight)
                    .overlay(alignment: .top) {
                        if tab == .activity, activityCount > 0 { badge }
                    }
                    .frame(width: Self.step, height: FatlineStyle.drawerTabRow)
                    .overlay {
                        if tab == .chat, showsChatDot {
                            LobbyLiveDot(size: Self.chatDot, ring: FatlineStyle.unreadRing)
                                .offset(Self.chatDotOut)
                                .frame(width: FatlineStyle.glassGlyphBox, height: FatlineStyle.glassGlyphBox, alignment: .topTrailing)
                        }
                    }
            }
        }
    }

    /// What VoiceOver and the UI tests find: a button per tab, over its cell. Touches go to `drag`.
    private var buttons: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.self) { tab in
                Button { choose(tab) } label: {
                    Color.clear.frame(width: Self.step, height: FatlineStyle.drawerTabRow)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab == .chat && showsChatDot
                                        ? (chatUnread > 0 ? "Chat, \(chatUnread) unread" : "Chat, \(chatHere) in the Lobby") : Self.title(tab))
                .accessibilityValue(tab == .activity && activityCount > 0 ? "\(activityCount) new" : "")
                .accessibilityAddTraits(tab == current ? .isSelected : [])
                .accessibilityIdentifier("tab-\(Self.title(tab).lowercased())")
                .demoTarget("tab-\(Self.title(tab).lowercased())")
            }
        }
    }

    /// Activity's count, over the icon's top right corner.
    private var badge: some View {
        Text(verbatim: activityCount > 99 ? "99+" : "\(activityCount)")
            .font(FatlineStyle.badgeGlyph)
            .foregroundStyle(.white)
            .padding(.horizontal, FatlineStyle.castGap)
            .frame(minWidth: FatlineStyle.badgeSize, minHeight: FatlineStyle.badgeSize)
            .background(Capsule().fill(FatlineStyle.danger))
            .offset(x: FatlineStyle.glassGlyphBox / 2 + FatlineStyle.badgeOverhang, y: -FatlineStyle.badgeOverhang)
            .accessibilityHidden(true)
    }

    static func title(_ tab: FatlineTab) -> String {
        switch tab {
        case .home: "Home"
        case .activity: "Activity"
        case .chat: "Chat"
        case .saved: "Saved"
        case .search: "Search"
        }
    }

    static func symbol(_ tab: FatlineTab, on: Bool) -> String {
        switch tab {
        case .home: on ? "house.fill" : "house"
        case .activity: on ? "tray.fill" : "tray"
        case .chat: on ? "bubble.left.fill" : "bubble.left"
        case .saved: on ? "bookmark.fill" : "bookmark"
        case .search: "magnifyingglass"
        }
    }
}

/// Paper under the tab row and the drawer's controls: solid from `groupGap` above the tabs' pills down, so
/// nothing shows behind the icons, and an eased fade over `drawerFade` above that, so what scrolls under them
/// dissolves well clear of them.
struct BottomFade: View {
    /// How tall the fade is, and how far its top rises above what it's behind. Both 0 keep the paper to the row.
    var fade = FatlineStyle.drawerFade
    var rise = FatlineStyle.drawerFade + FatlineStyle.drawerFadeSolid

    private static let stops: [Gradient.Stop] = [(0, 0), (0.24, 0.1), (0.48, 0.3), (0.7, 0.58), (0.87, 0.84), (1, 1)]
        .map { Gradient.Stop(color: FatlineStyle.paper.opacity($0.1), location: $0.0) }

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(stops: Self.stops, startPoint: .top, endPoint: .bottom)
                .frame(height: fade)
            FatlineStyle.paper
        }
        .padding(.top, -rise)
        .ignoresSafeArea(edges: .bottom)
        .allowsHitTesting(false)
    }
}

/// Saved or Search, pushed from the drawer onto Home's stack. Search's field is at
/// the bottom, in the tab row's place.
struct LibraryRouteView: View {
    let saved: Bool
    let open: (NetworkRoute) -> Void

    @Environment(NetworkModel.self) private var model
    @State private var position = ScrollPosition()

    var body: some View {
        NetworkLibrary(savedOnly: saved, host: model.selectedHost ?? "", bottomSearch: !saved, position: $position) { post in
            if let root = post.root ?? post.parent {
                open(.threadHash(root, lit: post.hash, source: .other))
            } else {
                open(.thread(post))
            }
        }
        .id(model.selectedHost)
    }
}
