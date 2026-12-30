import SwiftUI

extension View {
    /// The composers' header: the glass × at the leading edge, where the post
    /// goes in the middle, and Post as a capsule at the trailing edge, both the system's 44 points tall.
    /// The content goes inside a NavigationStack.
    /// `titleBackground` hidden keeps the bar from wrapping a title that draws its own glass, as Post | Story does.
    func composerHeader<Title: View>(post: String, canPost: Bool, working: Bool, canCancel: Bool,
                                     titleBackground: Visibility = .automatic,
                                     askingToKeep: Binding<Bool> = .constant(false),
                                     keep: @escaping () -> Void = {}, discard: @escaping () -> Void = {},
                                     cancel: @escaping () -> Void, send: @escaping () -> Void,
                                     @ViewBuilder title: @escaping () -> Title) -> some View {
        navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", action: cancel)
                        .disabled(!canCancel)
                        .accessibilityIdentifier("composer-cancel")
                        // When Cancel leaves words behind, the system's own question from the ×: keep them
                        // for next time, or not. Its Cancel goes back to the text.
                        .confirmationDialog("Save this draft?", isPresented: askingToKeep, titleVisibility: .hidden) {
                            Button("Delete draft", role: .destructive, action: discard)
                            Button("Save draft", action: keep)
                        }
                }
                ToolbarItem(placement: .principal) {
                    title()
                }
                .sharedBackgroundVisibility(titleBackground)
                ToolbarItem(placement: .confirmationAction) {
                    Button(action: send) {
                        // "Post" in a horizontal bar; its symbol in iPhone Duo's vertical bar, under ×.
                        BarLabel(title: post, systemImage: "arrow.up")
                            // The tint's own ink, which reads in dark too, and grey on plain glass while off.
                            .foregroundStyle(canPost ? FatlineStyle.actionInk : FatlineStyle.secondary)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(FatlineStyle.action)
                    .disabled(!canPost)
                    .opacity(working ? 0.6 : 1) // layout-ok: dimmed while posting, as FatlinePrimaryButton does
                    .accessibilityIdentifier("network-post")
                    .demoTarget("composer.post", perform: send)
                }
            }
    }
}

/// What the composer makes: a post, or on a network that takes them, a story (NetworkStories).
enum ComposerMode: Hashable {
    case post, story
}

/// Post | Story in the composer's header, where its title goes, on a network that takes stories. Drawn
/// here rather than as the system's segmented control, which the bar draws 47 points tall beside the
/// 44-point × and Post: a 44-point glass capsule with two 36-point segments.
struct ComposerModePicker: View {
    @Binding var mode: ComposerMode

    var body: some View {
        HStack(spacing: 0) {
            segment("Post", .post)
            segment("Story", .story)
        }
        .padding(FatlineStyle.castGap)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Post or story")
        .accessibilityIdentifier("composer-mode")
    }

    private func segment(_ title: String, _ value: ComposerMode) -> some View {
        let on = mode == value
        return Button {
            guard !on else { return }
            Platform.haptic(.pick)
            mode = value
        } label: {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(on ? FatlineStyle.ink : FatlineStyle.secondary)
                .frame(width: FatlineStyle.modeSegmentWidth, height: FatlineStyle.buttonHitHeight - 2 * FatlineStyle.castGap)
                .background {
                    if on { Capsule().fill(FatlineStyle.ink.opacity(0.12)) } // layout-ok: the chosen segment's tint, not a size
                }
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("composer-mode-\(title.lowercased())")
    }
}

/// Where a post goes, in the composer's header: the network's mark and its name.
struct ComposerTitle<Mark: View>: View {
    let name: String
    let label: String
    @ViewBuilder let mark: () -> Mark

    /// The mark beside the 17-point title.
    static var markSize: CGFloat { 20 } // layout-ok: the mark beside the bar's 17-point title

    var body: some View {
        HStack(spacing: FatlineStyle.itemGap) {
            mark()
            Text(verbatim: name)
                .font(.headline)
                .foregroundStyle(FatlineStyle.ink)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The members an @name could be, above the composer's bar or in a glass card over the reply card: each
/// with their picture, name, and @username, and a tap puts in the username.
struct MentionList: View {
    let members: [NetworkMember]
    let host: String
    /// In a glass card: no paper or rule above, and the pictures on the card's own inset rather than the gutter.
    var inCard = false
    let pick: (NetworkMember) -> Void

    private var inset: CGFloat { inCard ? FatlineStyle.groupGap : FatlineStyle.gutter }

    var body: some View {
        VStack(spacing: 0) {
            if !inCard { FatlineDivider() }
            ForEach(members) { member in
                // From the names' column to the inset on the other side.
                if member.id != members.first?.id {
                    FatlineDivider(inset: inset).padding(.leading, FatlineStyle.avatarSize + FatlineStyle.avatarGap)
                }
                Button { pick(member) } label: { row(member) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("mention-\(member.username)")
                    .demoTarget("mention.\(member.username)") { pick(member) }
            }
        }
        .background(inCard ? Color.clear : FatlineStyle.paper)
    }

    private func row(_ member: NetworkMember) -> some View {
        let isFeedback = member.fid == MentionSuggestions.feedbackFID
        let name = member.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        // Feedback names itself, then says what it does, where a member's username goes.
        let detail: String? = isFeedback ? MentionSuggestions.feedbackLine : name.isEmpty ? nil : "@\(member.username)"
        return HStack(spacing: FatlineStyle.avatarGap) {
            Group {
                if isFeedback {
                    FeedbackFace()
                } else {
                    CastAvatar(url: member.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) }, handle: member.username,
                               generated: GeneratedPicture(username: member.username, fid: member.fid))
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: name.isEmpty ? member.username : name)
                    .font(FatlineStyle.bodyStrong)
                    .lineLimit(1)
                if let detail {
                    Text(verbatim: detail)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(FatlineStyle.ink)
        .padding(.horizontal, inset)
        .frame(minHeight: FatlineStyle.listRowHeight)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Puts in @\(member.username)")
    }
}

/// "Attach this screen", where an @feedback post's pictures go: the screen the composer or reply card opened
/// over (ScreenDrawing), faded behind a dashed edge, until a tap attaches it as a picture. In the composer
/// it's a picture's size and says so; in the reply card it's the card's small square, with only a plus.
struct ScreenOffer: View {
    let screen: UIImage
    let side: CGFloat
    /// The words inside the square, under a plus; the reply card's square is too small and shows only the plus.
    var labelled = true
    let attach: () -> Void

    var body: some View {
        Button(action: attach) {
            Image(uiImage: screen)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: side, height: side, alignment: .top)
                .clipped()
                .opacity(FatlineStyle.screenOfferFade)
                .overlay(alignment: labelled ? .bottom : .center) { label }
                .background(FatlineStyle.paper)
                .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous)
                        .strokeBorder(FatlineStyle.outline, style: StrokeStyle(lineWidth: FatlineStyle.screenOfferEdge,
                                                                               dash: [FatlineStyle.castGap, FatlineStyle.castGap]))
                }
                .contentShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
        }
        .buttonStyle(FatlinePress(scale: FatlineStyle.ringPressScale))
        .accessibilityLabel("Attach this screen")
        .accessibilityIdentifier("attach-screen")
    }

    @ViewBuilder private var label: some View {
        if labelled {
            VStack(spacing: FatlineStyle.castGap) {
                Image(systemName: "plus")
                    .font(FatlineStyle.metaStrong)
                Text("Attach this screen")
                    .font(FatlineStyle.metaStrong)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(FatlineStyle.ink)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, FatlineStyle.itemGap)
            .padding(.top, FatlineStyle.sectionGap)
            .padding(.bottom, FatlineStyle.groupGap)
            .background {
                LinearGradient(stops: [.init(color: FatlineStyle.paper.opacity(0), location: 0),
                                       .init(color: FatlineStyle.paper, location: 0.5)],
                               startPoint: .top, endPoint: .bottom)
            }
        } else {
            Image(systemName: "plus")
                .font(FatlineStyle.bigGlyph)
                .foregroundStyle(FatlineStyle.ink)
        }
    }
}
