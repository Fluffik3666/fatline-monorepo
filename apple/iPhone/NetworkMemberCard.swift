import SwiftUI

// Older networks use the fitted identity card. The full profile reuses its identity, editor and confirmation.

/// Whom a card is for.
private struct MemberCardTarget: Identifiable {
    let fid: UInt64
    var id: UInt64 { fid }
}

extension View {
    /// Lets the screens inside open members' cards: through `openMember`, and through the @username links
    /// in posts. `editProfile` opens your own profile, once your card has gone.
    func memberCards(editProfile: @escaping () -> Void) -> some View {
        modifier(MemberCardHost(editProfile: editProfile))
    }

    /// Mute's question, from a card or a post's menu.
    func muteConfirmation(_ handle: String, isPresented: Binding<Bool>, mute: @escaping () -> Void) -> some View {
        alert("Mute \(handle)?", isPresented: isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Mute", action: mute)
        } message: {
            Text("You won’t see their posts, replies, or likes, or replies to them. They won’t know.")
        }
    }
}

private struct MemberCardHost: ViewModifier {
    let editProfile: () -> Void
    @Environment(NetworkModel.self) private var model
    /// The app's own, for links that aren't a member's.
    @Environment(\.openURL) private var openURL
    @State private var shown: MemberCardTarget?
    /// What to do once the card has gone, so a sheet doesn't open while it's still leaving.
    @State private var afterward: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .environment(\.openMember, EnvironmentAction { fid in shown = MemberCardTarget(fid: fid) })
            .environment(\.openURL, OpenURLAction { url in
                guard let fid = FeedCast.member(in: url) else {
                    openURL(url)
                    return .handled
                }
                shown = MemberCardTarget(fid: fid)
                return .handled
            })
            .onChange(of: model.selectedHost) { shown = nil }
            .onChange(of: model.cardsClosed) { shown = nil }
            .onChange(of: model.selected?.key) { shown = nil }
            // An invite opens Add Network, which can't come up over the card.
            .onChange(of: model.linkedInvite) { _, invite in if invite != nil { shown = nil } }
            .sheet(item: $shown, onDismiss: {
                afterward?()
                afterward = nil
            }) { target in
                let edit = {
                    afterward = editProfile
                    shown = nil
                }
                if model.memberPostsOn {
                    MemberPostsSheet(fid: target.fid, editProfile: edit, close: { shown = nil })
                } else {
                    NetworkMemberCard(fid: target.fid, editProfile: edit)
                }
            }
    }
}

struct NetworkMemberCard: View {
    let fid: UInt64
    let editProfile: () -> Void

    var closeProfile: (() -> Void)? = nil
    private var full: Bool { closeProfile != nil }

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 0
    @State private var confirmingMute = false
    @State private var changing = false
    @State private var problem: String?

    /// Yours from your profile, which changes the moment you save it; others' from the member list.
    private var member: NetworkMember? { (isYou ? model.you : nil) ?? model.member(fid: fid) }
    private var handle: String { model.handle(for: fid) }
    private var isYou: Bool { fid == model.ownFID }
    private var muted: Bool { member?.muted ?? false }

    /// Their name, or their username when they haven't given one.
    private var name: String {
        let given = member?.displayName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return given.isEmpty ? (full ? "@" + handle : handle) : given
    }

    /// @username, then Admin and Muted where they apply.
    private var meta: String? {
        var parts: [String] = []
        if name != handle, name != "@" + handle, let username = member?.username, !username.isEmpty { parts.append("@" + username) }
        if member?.role == "admin" { parts.append("Admin") }
        if muted { parts.append("Muted") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var avatar: URL? {
        guard let link = member?.avatar, let host = model.selectedHost else { return nil }
        return FeedCast.networkMediaURL(link, host: host)
    }

    var body: some View {
        if full {
            identity
        } else {
            identity
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                // Only as tall as the card, so the screen it came from stays in view above it.
                .presentationDetents(height > 0 ? [.height(height)] : [.medium])
                .presentationDragIndicator(.hidden)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: FatlineStyle.groupGap) {
                CastAvatar(url: avatar, handle: handle, background: FatlineStyle.line, size: FatlineStyle.profilePictureSize,
                           generated: GeneratedPicture(handle: handle))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: name)
                        .font(FatlineStyle.screenTitle)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    if let meta {
                        Text(verbatim: meta)
                            .font(FatlineStyle.body)
                            .foregroundStyle(FatlineStyle.secondary)
                            .allowsTightening(true)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !full {
                    Button(role: .close) { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(FatlineStyle.bigGlyph)
                            .foregroundStyle(FatlineStyle.ink)
                            .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("member-card-close")
                }
            }
            if let bio = member?.bio.trimmingCharacters(in: .whitespacesAndNewlines), !bio.isEmpty {
                Text(verbatim: bio)
                    .font(FatlineStyle.body)
                    .lineSpacing(FatlineStyle.bodyLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, full ? FatlineStyle.groupGap : FatlineStyle.gutter)
            }
            if full {
                HStack(spacing: FatlineStyle.itemGap) {
                    if let joined = member?.joined, joined > 0 {
                        let date = Date(timeIntervalSince1970: TimeInterval(joined))
                        Text("Joined \(date.formatted(.dateTime.month(.abbreviated).year()))")
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                    }
                    Spacer()
                    action
                }
            } else {
                action.padding(.top, isYou ? FatlineStyle.sectionGap : FatlineStyle.itemGap)
            }
            if let problem {
                Text(problem)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FatlineStyle.itemGap)
            }
        }
        .foregroundStyle(FatlineStyle.ink)
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.top, full ? FatlineStyle.gutter : FatlineStyle.sectionGap)
        .padding(.bottom, full ? FatlineStyle.itemGap : FatlineStyle.groupGap)
        .muteConfirmation(handle, isPresented: $confirmingMute) { setMuted(true) }
        // A card is all name and picture.
        .screenshotHiddenScreen(forNames: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("member-card")
    }

    /// Edit Profile is the main action on your own card. On someone else's the bio comes first.
    @ViewBuilder private var action: some View {
        if isYou && full {
            Button("Edit profile", action: editProfile)
                .font(FatlineStyle.bodyStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
                .accessibilityIdentifier("member-card-edit-profile")
        } else if isYou {
            Button(action: editProfile) {
                Label("Edit profile", systemImage: "pencil")
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(FatlineStyle.ink)
                    .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .accessibilityIdentifier("member-card-edit-profile")
        } else {
            Button {
                if muted { setMuted(false) } else { confirmingMute = true }
            } label: {
                if full {
                    Text(muted ? "Unmute" : "Mute")
                        .font(FatlineStyle.metaStrong)
                        .padding(.horizontal, FatlineStyle.gutter)
                        .frame(minWidth: FatlineStyle.profilePictureSize, minHeight: FatlineStyle.compactButtonHeight)
                        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                } else {
                    Label(muted ? "Unmute" : "Mute", systemImage: muted ? "speaker.wave.2" : "speaker.slash")
                        .font(FatlineStyle.body)
                        .foregroundStyle(FatlineStyle.secondary)
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .contentShape(.rect)
                }
            }
            .buttonStyle(.plain)
            .disabled(changing)
            .opacity(changing ? 0.4 : 1)
            .accessibilityIdentifier(muted ? "member-card-unmute" : "member-card-mute")
        }
    }

    /// Mutes or unmutes. A mute closes the card, so its toast shows over the screen it came from.
    private func setMuted(_ on: Bool) {
        Platform.haptic(.pick)
        changing = true
        problem = nil
        Task {
            do {
                try await model.setMuted(fid, on)
                if on {
                    if let closeProfile { closeProfile() } else { dismiss() }
                }
            } catch {
                Platform.haptic(.problem)
                problem = error.localizedDescription
            }
            changing = false
        }
    }
}
