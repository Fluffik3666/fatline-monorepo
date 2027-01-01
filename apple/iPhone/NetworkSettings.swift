import SwiftUI

/// Settings for the network that's showing, the last tab: you there with the network's name and
/// address, then Profile, Notifications, Muted, Manage Network for admins, Share Diagnostics, Debug and the version, and Sign Out
/// and Leave at the bottom, apart so they're hard to reach by accident. A network that hasn't let you in has Debug and
/// Remove from This iPhone.
struct NetworkSettingsView: View {
    let membership: NetworkMembership
    let open: (NetworkSettingsRoute) -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var savedNetworks = false
    @State private var opening = false
    @State private var problem: String?
    @State private var confirmingLeave = false
    @State private var leaving = false
    /// The question before signing out, once it's known whether this iPhone is the only way in.
    @State private var confirmingSignOut: SignOutQuestion?
    @State private var signingOut = false

    /// What Sign Out asks: the plain question, or, when this iPhone is the only way into the account, the
    /// warning first.
    private enum SignOutQuestion: Identifiable {
        case plain, onlyWayIn
        var id: Self { self }
    }

    private var approved: Bool { membership.status == .approved }
    private var mutedCount: Int { model.members.filter(\.muted).count }
    private var handle: String { model.you?.handle ?? model.handle(for: membership.fid) }
    private var picture: URL? { model.you?.avatar.flatMap { FeedCast.networkMediaURL($0, host: membership.host) } }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                CastDivider()
                if approved {
                    IdentityRow(title: handle, meta: membership.host) {
                        CastAvatar(url: picture, handle: handle, generated: GeneratedPicture(handle: handle))
                    }
                    CastDivider()
                    Button { open(.profile) } label: { SettingsRow(symbol: "person", title: "Profile") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("network-settings-profile")
                    TextColumnDivider()
                    // Any member, on a network that takes passkeys, where the app's own sheet serves its host
                    // (NetworkPasskeys).
                    if membership.takesPasskeys, PasskeySheet.canUseOwnSheet(membership.host) {
                        Button { open(.passkeys) } label: { SettingsRow(symbol: "key", title: "Passkeys") }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("network-settings-passkeys")
                        TextColumnDivider()
                    }
                    Button { savedNetworks = true } label: { SettingsRow(symbol: "key.icloud", title: "Saved networks") }
                        .buttonStyle(.plain)
                    TextColumnDivider()
                    Button { open(.notifications) } label: {
                        SettingsRow(symbol: "bell", title: "Notifications", value: model.pushChoices(for: membership.host).level.title)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("network-settings-notifications")
                    TextColumnDivider()
                    if model.showsChats {
                        Button { open(.chats) } label: { SettingsRow(symbol: "lock.shield", title: "Chats and lock") }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("network-settings-chats")
                        TextColumnDivider()
                    }
                    Button { open(.muted) } label: {
                        SettingsRow(symbol: "speaker.slash", title: "Muted", value: mutedCount == 0 ? nil : "\(mutedCount)")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("network-settings-muted")
                    TextColumnDivider()
                    if membership.isAdmin {
                        Button(action: manage) {
                            SettingsRow(symbol: "slider.horizontal.3", title: "Manage network", trailing: "arrow.up.right")
                        }
                        .buttonStyle(.plain)
                        .disabled(opening)
                        .accessibilityHint("Opens the admin pages in Safari")
                        TextColumnDivider()
                    }
                    if membership.diagnostics == true { ShareDiagnostics() }
                }
                // Run Checks, the Launch Log, and the build. Debug builds' Forget Networks is in there too.
                DebugSettingsEntry { open(.debug) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) { bottom }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .networkTitle("Settings")
        .sheet(isPresented: $savedNetworks) { SavedNetworkSettings() }
        .task {
            // Each time Settings opens: a read that failed or timed out is kept nowhere, so the next opening
            // asks again rather than leaving no Passkeys row for the launch.
            guard approved else { return }
            _ = await model.checkPasskeys(membership.host)
        }
        .alert("Something went wrong", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    /// Sign Out and Leave, or Remove from This iPhone for a network that never let you in.
    private var bottom: some View {
        VStack(alignment: .leading, spacing: 0) {
            CastDivider()
            if approved {
                Button(action: askSignOut) {
                    SettingsRow(symbol: "rectangle.portrait.and.arrow.right", title: signingOut ? "Signing out…" : "Sign out", trailing: nil)
                }
                .buttonStyle(.plain)
                .disabled(signingOut || leaving)
                .accessibilityIdentifier("network-sign-out")
                TextColumnDivider()
            }
            Button {
                if approved {
                    confirmingLeave = true
                } else {
                    model.forget(membership.host)
                }
            } label: {
                SettingsRow(
                    symbol: approved ? "person.badge.minus" : "rectangle.portrait.and.arrow.right",
                    title: approved ? (leaving ? "Leaving…" : "Leave \(membership.title)") : "Remove from this iPhone",
                    trailing: nil, color: FatlineStyle.danger
                )
            }
            .buttonStyle(.plain)
            .disabled(leaving || signingOut)
            .accessibilityIdentifier("network-leave")
        }
        .background(FatlineStyle.paper)
        .confirmationDialog("Leave \(membership.title)?", isPresented: $confirmingLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive, action: leave)
        } message: {
            Text("Your posts, replies, and likes there are deleted. To come back, you’ll need a new invite.")
        }
        .confirmationDialog("Sign out of \(membership.title)?", isPresented: Binding(get: { confirmingSignOut != nil }, set: { if !$0 { confirmingSignOut = nil } }),
                            titleVisibility: .visible, presenting: confirmingSignOut) { question in
            if question == .onlyWayIn, membership.takesPasskeys, membership.oldPasskeysOff != true, PasskeySheet.canUseOwnSheet(membership.host) {
                Button("Save a passkey") { open(.passkeys) }
            }
            Button(question == .onlyWayIn ? "Sign out anyway" : "Sign out", role: .destructive, action: signOut)
        } message: { question in
            Text(question == .onlyWayIn
                 ? "This iPhone is the only way into your account. Without a passkey, getting back in needs a link from whoever runs \(membership.title)."
                 : "This iPhone forgets \(membership.title) and what it kept. Your other devices stay signed in.")
        }
    }

    /// Asks before signing out, first finding out whether this iPhone is the only way into the account.
    private func askSignOut() {
        signingOut = true
        Task {
            let only = await model.onlyWayIn(membership.host)
            signingOut = false
            confirmingSignOut = only ? .onlyWayIn : .plain
        }
    }

    /// Ends this iPhone's key there and removes the network, so another shows, or the first run, and
    /// this screen goes with it. The member's other devices stay signed in.
    private func signOut() {
        signingOut = true
        Task {
            await model.signOut(of: membership.host)
            Platform.haptic(.done)
            signingOut = false
        }
    }

    /// Ends every session there and removes the network, so another shows, or the first run, and this
    /// screen goes with it.
    private func leave() {
        leaving = true
        Task {
            do {
                try await model.leave()
                Platform.haptic(.done)
            } catch {
                Platform.haptic(.problem)
                problem = error.localizedDescription
            }
            leaving = false
        }
    }

    /// The one-time link to the admin pages, opened in Safari.
    private func manage() {
        opening = true
        Task {
            do { openURL(try await model.adminLink()) } catch { problem = error.localizedDescription }
            opening = false
        }
    }
}

/// Share Diagnostics, off until someone turns it on (`Diagnostics`). One choice for every network; the row shows only in one that keeps them.
private struct ShareDiagnostics: View {
    @State private var shares = Diagnostics.shares

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: FatlineStyle.avatarGap) {
                Image(systemName: "waveform.path.ecg")
                    .font(FatlineStyle.rowGlyph)
                    .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                    .accessibilityHidden(true)
                Toggle("Share diagnostics", isOn: $shares)
                    .font(FatlineStyle.body)
                    .tint(FatlineStyle.action)
                    .accessibilityIdentifier("network-settings-diagnostics")
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .frame(minHeight: FatlineStyle.listRowHeight)
            CastDivider()
            Text("Sends speed, crash and error reports to your networks that collect them, to help improve Fatline. Error reports include your username. Your posts are never sent.")
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, FatlineStyle.textColumn)
                .padding(.trailing, FatlineStyle.gutter)
                .padding(.top, FatlineStyle.itemGap)
        }
        .onChange(of: shares) { _, on in Diagnostics.shares = on }
    }
}
