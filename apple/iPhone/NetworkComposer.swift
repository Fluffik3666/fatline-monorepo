import PhotosUI
import SwiftUI
import UIKit

/// Writing a post in a network, as a sheet over its feed: up to 1,024 characters (`maxCharacters`, 280 on an
/// older network), as many pictures as the network takes (`maxPictures`), and a link card. A link in the text
/// becomes a card, which the post carries as its link while there's room, until the card's × takes it
/// off and leaves the link as plain text. The sheet posts to the network it opened on, and names it, so
/// a post can't land in another network by mistake. Its text is kept per network until the post is in.
/// The draft looks like the post it becomes: your picture on the gutter, and the text, pictures, and
/// link card in the feed's column. Typing @ suggests the network's members. A link to a post in this
/// network, pasted or typed, leaves the text and the post shows as its quote's card, with × to drop it:
/// there's no Quote button. A post that starts with @feedback offers the
/// screen the sheet opened over as a picture (ScreenDrawing), on a network that hides screenshots too.
struct NetworkComposer: View {
    let host: String
    /// The screen under the sheet as it opened, drawn by the app, on a network that takes feedback.
    let screen: UIImage?

    /// `story` opens on Story, as your face in the stories row does with none live.
    init(host: String, story: Bool = false, screen: UIImage? = nil) {
        self.host = host
        self.screen = screen
        _mode = State(initialValue: story && NetworkStories.available ? .story : .post)
    }

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    /// The caret, for the @name being typed.
    @State private var selection: TextSelection?
    @State private var images: [NetworkImage] = []
    @State private var removedLinks: Set<URL> = []
    /// The post this one quotes, once its link has left the text. It takes a link's place.
    @State private var quote: NetworkPost?
    /// Posts whose links stay in the text: not on the network, deleted, or the quote's × took them off.
    @State private var unquotable: Set<String> = []
    /// The link card's title and description, with the link they were read for.
    @State private var preview: (link: URL, read: LinkPreview?)?
    /// Why the last post failed to send or a picture couldn't be added.
    @State private var failure: String?
    @State private var choosing = false
    @State private var picked: [PhotosPickerItem] = []
    /// Pictures from the library being made ready, called off when the composer closes.
    @State private var importing: Task<Void, Never>?
    /// Picked photos still being made ready, which Post waits for.
    @State private var preparing = 0
    /// The clipboard holds a picture, so Add Image offers Paste Picture. Asking doesn't read it.
    /// Set by `clipboardHasPictures` as the composer opens, not here: a `@State`'s first value runs on
    /// every init of the view, and asking the clipboard waits on another process.
    @State private var canPaste = false
    /// The saved draft has been read, so saving won't write over it.
    @State private var loaded = false
    /// The post is in, so closing doesn't save its text again.
    @State private var posted = false
    /// Delete Draft was chosen, so closing doesn't save the text again. Not `posted`, which ends the first-post tip.
    @State private var discarded = false
    /// Cancel's question, Delete Draft or Save Draft, is up.
    @State private var askingToKeep = false
    /// Where the keyboard is: the text, or one of a poll's options.
    @FocusState private var focus: ComposerField?
    /// The text has the keyboard.
    private var focused: Bool { focus == .text }
    /// A poll (NetworkPolls): the text is its question, and these its options, the first two needed. Its
    /// options stay as typed when it's taken off, until the composer closes.
    @State private var pollOn = false
    @State private var options = Array(repeating: "", count: NetworkPolls.maxOptions)
    /// Post or Story, where the network takes stories (NetworkStories).
    @State private var mode: ComposerMode
    /// The picture "Attach this screen" made, so the offer goes while it's attached and comes back if its
    /// × takes it off.
    @State private var screenPicture: UUID?

    private var destination: NetworkMembership? { model.memberships.first { $0.host == host } }
    @State private var failedID: UUID?
    @State private var author: UInt64?
    private var drafts: DraftStore {
        failedID.map { NetworkDrafts.failedPost($0, on: host) } ?? NetworkDrafts.store(for: host)
    }
    /// Of the whole text as it will be signed: with a poll, its question and numbered lines.
    private var count: Int { NetworkMessages.characterCount(pollOn ? pollText : text) }
    /// The poll's options as they'll go: trimmed, empty ones left out, the rest in order.
    private var keptOptions: [String] {
        options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    /// The poll's whole text as it'll be signed, the question and a numbered line for each kept option,
    /// whether or not it's ready to post yet.
    private var pollText: String {
        let question = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return question + "\n\n" + keptOptions.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
    }
    /// The poll glyph, in Post, on a network that takes polls.
    private var offersPoll: Bool { host == model.selectedHost && model.showsPolls }
    private var over: Bool { count > limit }
    /// How long a post can be on this network, as it says. 280 until it says, or if it never will.
    private var limit: Int { NetworkMessages.characterLimit(network: host == model.selectedHost ? model.maxCharacters : nil) }
    /// How many pictures this network says a post can have. Nil until it says, or if it never will.
    private var networkPictures: Int? { host == model.selectedHost ? model.maxPictures : nil }
    /// The link card shows while there's room for it beside the pictures and the quote. A link to a
    /// post gets none: the page behind it says only "Fatline".
    private var link: URL? {
        guard !pollOn, NetworkMessages.hasRoomForLink(pictures: images.count + (quote == nil ? 0 : 1), network: networkPictures),
              let found = LinkPreview.firstLink(in: text), PostLink(found) == nil else { return nil }
        return removedLinks.contains(found) ? nil : found
    }
    private var roomForImages: Int {
        max(NetworkMessages.pictureLimit(network: networkPictures, link: link != nil || quote != nil) - images.count, 0)
    }
    /// A link in the text to a post in this network, while there's room to quote it. A quote takes a
    /// link's place.
    private var quoteCandidate: (hash: String, range: Range<String.Index>)? {
        guard !pollOn, quote == nil, NetworkMessages.hasRoomForLink(pictures: images.count, network: networkPictures),
              let found = QuoteLinks.first(in: text, host: host), !unquotable.contains(found.link.hash) else { return nil }
        return (found.link.hash, found.range)
    }
    /// "Attach this screen", in the pictures' place, while the post is feedback and has room for it.
    private var offersScreen: Bool {
        !pollOn && screen != nil && networkPictures != 0 && roomForImages > 0 && MentionSuggestions.isFeedback(text)
            && !images.contains { $0.id == screenPicture }
    }
    private var canSend: Bool {
        let words = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard !posted, destination != nil, !over, preparing == 0 else { return false }
        guard pollOn else { return words || !images.isEmpty || quote != nil }
        // A poll's question and its first two options need words.
        return words && options.prefix(NetworkPolls.minOptions).allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
    private var yourHandle: String { model.you?.handle ?? destination.map { model.handle(for: $0.fid) } ?? "" }
    private var yourPicture: URL? { model.you?.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) } }
    /// The @name just before the caret, while the text has focus.
    private var mention: (range: Range<String.Index>, name: String)? {
        guard focused, case .selection(let range)? = selection?.indices, range.isEmpty, range.upperBound <= text.endIndex else { return nil }
        return MentionSuggestions.query(in: text, caret: range.upperBound)
    }
    /// The members it could be. The members are the network's that's showing, which is this one's.
    private var suggestions: [NetworkMember] {
        guard let mention else { return [] }
        return model.mentionSuggestions(matching: mention.name, for: host,
                                        startsPost: MentionSuggestions.startsPost(text, before: mention.range))
    }

    /// Who sees the post and how long it lasts, until your first post here from this device or the ×.
    private var firstPostTip: NetworkFirstPostTip? { model.firstPostTip(for: host) }

    /// Post | Story in the header, where this network's stories show.
    private var offersStories: Bool { host == model.selectedHost && model.showsStories }

    var body: some View {
        if mode == .story && offersStories {
            StoryComposer(host: host, mode: $mode)
        } else {
            postComposer
        }
    }

    private var postComposer: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    CastDivider()
                    HStack(alignment: .top, spacing: FatlineStyle.avatarGap) {
                        CastAvatar(url: yourPicture, handle: yourHandle, generated: GeneratedPicture(handle: yourHandle))
                            .padding(.top, FatlineStyle.avatarTopInset)
                            .accessibilityHidden(true)
                        column
                    }
                    .padding(.horizontal, FatlineStyle.gutter)
                    .padding(.top, FatlineStyle.rowPadding)
                    .padding(.bottom, FatlineStyle.gutter)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            // A tap anywhere under the text goes to the text.
            .background {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { focus = .text }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    let members = suggestions
                    if !members.isEmpty {
                        MentionList(members: members, host: host, pick: complete)
                    } else if let tip = firstPostTip {
                        FirstPostTip(tip: tip) { model.firstPostTipDone(host) }
                            .padding(.horizontal, FatlineStyle.gutter)
                            .padding(.bottom, FatlineStyle.gutter)
                            .background(FatlineStyle.paper)
                            .transition(.opacity)
                    }
                    bar
                }
                .animation(.snappy(duration: 0.28), value: firstPostTip)
            }
            .composerHeader(post: "Post", canPost: canSend, working: false, canCancel: true,
                            titleBackground: offersStories ? .hidden : .automatic,
                            askingToKeep: $askingToKeep, keep: keepDraft, discard: discardDraft,
                            cancel: cancel, send: send) {
                if offersStories {
                    ComposerModePicker(mode: $mode)
                } else if let destination {
                    ComposerTitle(name: destination.title, label: "Posting to \(destination.label)") {
                        NetworkMark(name: destination.title, icon: destination.icon, iconDark: destination.iconDark, size: ComposerTitle<EmptyView>.markSize)
                    }
                }
            }
            .background(FatlineStyle.paper.ignoresSafeArea())
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        // The draft is read before the sheet's first frame, so the text is there as it slides up. A post
        // that closed the composer and didn't go comes back instead, saying why.
        .onAppear {
            if !loaded {
                author = destination?.fid
                if let unsent = model.takeUnsent(for: host) {
                    failedID = unsent.id
                    text = unsent.text
                    images = unsent.images
                    quote = unsent.quote
                    removedLinks = unsent.removedLinks
                    failure = unsent.problem
                    if let poll = unsent.poll {
                        pollOn = true
                        options = (poll + Array(repeating: "", count: NetworkPolls.maxOptions)).prefix(NetworkPolls.maxOptions).map { $0 }
                    }
                } else {
                    text = (try? drafts.load()) ?? ""
                    if text.isEmpty, let id = NetworkDrafts.nextFailed(on: host) {
                        failedID = id
                        text = (try? NetworkDrafts.failedPost(id, on: host).load()) ?? ""
                    }
                }
                loaded = true
            }
        }
        // A post's link in the text becomes its quote once the network has the post. Until then, or if
        // it doesn't, the link stays in the text as typed.
        .task(id: quoteCandidate?.hash) {
            guard let hash = quoteCandidate?.hash else { return }
            guard let found = await model.quotable(hash) else {
                if !Task.isCancelled { unquotable.insert(hash) }
                return
            }
            guard !Task.isCancelled, quote == nil, let current = quoteCandidate, current.hash == hash else { return }
            let removed = QuoteLinks.removing(current.range, from: text)
            let caret = QuoteLinks.caret(removing: current.range, from: text, leaving: removed)
            text = removed
            selection = TextSelection(insertionPoint: caret)
            quote = found
            Platform.haptic(.pick)
        }
        .task(id: text) {
            // A change to the text cancels this wait, so a save happens once typing pauses.
            do { try await Task.sleep(for: .seconds(0.5)) } catch { return }
            saveDraft()
        }
        // Swiping the sheet down keeps the draft, as Save Draft does. A post ends the tip once the sheet
        // is gone, so it doesn't leave the sheet as it slides down.
        .onDisappear {
            importing?.cancel()
            saveDraft()
            if posted { model.firstPostTipDone(host) }
        }
        // One tick on going over the limit, the moment Post turns off.
        .onChange(of: over) { _, over in
            if over { Platform.haptic(.pick) }
        }
        .photosPicker(isPresented: $choosing, selection: $picked, maxSelectionCount: max(roomForImages, 1),
                      selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            preparing += items.count
            importing = Task {
                // Each shows as it's ready, so ten don't all wait for the last.
                await Self.prepare(items) { image in
                    if let image { attach([image]) }
                    preparing -= 1
                }
            }
        }
        .clipboardHasPictures($canPaste)
    }

    /// The text, then pictures and the link card, in the feed's column beside your picture.
    private var column: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Post", text: $text, selection: $selection,
                      prompt: Text(pollOn ? "Ask a question…" : "Write a post…").foregroundStyle(FatlineStyle.secondary), axis: .vertical)
                .font(FatlineStyle.body)
                .lineSpacing(FatlineStyle.bodyLineSpacing)
                .focused($focus, equals: .text)
                .pastesPictures(focused: focused && !pollOn, canPaste: canPaste, pasted)
                // Focused as it appears, so the keyboard comes up with the sheet, not after it.
                .onAppear {
                    focus = .text
                    // A saved draft's caret at its end, once the field has focus: set before, the field put
                    // it after the first letter, so typing went in there.
                    DispatchQueue.main.async { selection = TextSelection(insertionPoint: text.endIndex) }
                }
                .accessibilityIdentifier("network-post-text")
                #if DEBUG
                // The walkthrough's picture, as Photo Library would add one (WalkthroughShots).
                .demoTarget("composer.attach") { Task { if let picture = await WalkthroughShots.picture() { attach([picture]) } } }
                #endif
            if pollOn { optionFields }
            if !images.isEmpty || link != nil || quote != nil || offersScreen {
                VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                    if !images.isEmpty || link != nil || offersScreen { attachments }
                    if let quote {
                        QuoteCard(quote: model.quote(of: quote), mediaHost: host,
                                  trailingRoom: FatlineStyle.buttonHitHeight - FatlineStyle.groupGap)
                            .overlay(alignment: .topTrailing) {
                                RemoveAttachmentButton(label: "Remove quote") {
                                    unquotable.insert(quote.hash.lowercased())
                                    self.quote = nil
                                    failure = nil
                                }
                            }
                    }
                }
                .padding(.top, FatlineStyle.gutter)
            }
            if let failure {
                Text(failure)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, FatlineStyle.itemGap)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .avatarColumn()
    }

    /// A poll's four options under the question, each one line of up to 40 characters; Return goes to the
    /// next, and does nothing in the last.
    private var optionFields: some View {
        VStack(spacing: FatlineStyle.itemGap) {
            ForEach(0..<NetworkPolls.maxOptions, id: \.self) { index in
                TextField("Option \(index + 1)", text: optionBinding(index),
                          prompt: Text(index < NetworkPolls.minOptions ? "Option \(index + 1)" : "Option \(index + 1), if you like")
                              .foregroundStyle(FatlineStyle.secondary))
                    .font(FatlineStyle.body)
                    .focused($focus, equals: .option(index))
                    .submitLabel(index < NetworkPolls.maxOptions - 1 ? .next : .return)
                    .onSubmit { focus = .option(min(index + 1, NetworkPolls.maxOptions - 1)) }
                    .padding(.horizontal, FatlineStyle.groupGap)
                    .frame(height: FatlineStyle.buttonHitHeight)
                    .overlay {
                        RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous)
                            .strokeBorder(FatlineStyle.outline, lineWidth: 1)
                    }
                    .contentShape(.rect)
                    .onTapGesture { focus = .option(index) }
                    .accessibilityIdentifier("network-poll-field-\(index)")
            }
        }
        .padding(.top, FatlineStyle.groupGap)
    }

    /// An option as typed, one line, its first 40 characters kept: a pasted line break becomes a space.
    private func optionBinding(_ index: Int) -> Binding<String> {
        Binding {
            options[index]
        } set: { typed in
            let line = String(typed.map { $0.isNewline ? " " : $0 })
            options[index] = String(line.prefix(NetworkPolls.maxOptionCharacters))
        }
    }

    /// The poll glyph: on, the question takes its options; off again, the options stay as typed.
    private func togglePoll() {
        Platform.haptic(.pick)
        pollOn.toggle()
        failure = nil
        focus = pollOn ? (text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .text : .option(0)) : .text
    }

    /// Puts in the member's whole @username and a space, with the caret after it.
    private func complete(_ member: NetworkMember) {
        guard let mention else { return }
        Platform.haptic(.pick)
        let done = MentionSuggestions.complete(text, range: mention.range, with: member.username)
        text = done.text
        selection = TextSelection(insertionPoint: done.caret)
    }

    /// Pictures, then the link card while there's room: a full-width card on its own, or one as tall as
    /// a picture beside it. Two or more pictures swipe sideways in a row, as the feed's do, with the
    /// card under them.
    /// "Attach this screen" goes first, as a picture would.
    @ViewBuilder private var attachments: some View {
        if images.count + (offersScreen ? 1 : 0) > 1 {
            VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
                pictureRow
                if let link { linkCard(link, beside: false) }
            }
        } else {
            HStack(alignment: .top, spacing: FatlineStyle.itemGap) {
                screenOffer
                ForEach(images) { thumbnail($0) }
                if let link { linkCard(link, beside: !images.isEmpty || offersScreen) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var screenOffer: some View {
        if offersScreen, let screen {
            ScreenOffer(screen: screen, side: FatlineStyle.attachmentSide, attach: attachScreen)
        }
    }

    /// From the text column off the screen's edge, and under your picture once swiped, as the feed's row.
    /// Under a line or less of text, it keeps to the column instead of swiping over your picture.
    private var pictureRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: FatlineStyle.itemGap) {
                screenOffer
                ForEach(images) { thumbnail($0) }
            }
        }
        .scrollIndicators(.hidden)
        .frame(height: FatlineStyle.attachmentSide)
        .pastColumn(FatlineStyle.textColumn, clearingAvatar: true)
    }

    private func thumbnail(_ image: NetworkImage) -> some View {
        Image(decorative: image.thumbnail, scale: 1)
            .resizable()
            .interpolation(.high)
            .scaledToFill()
            .frame(width: FatlineStyle.attachmentSide, height: FatlineStyle.attachmentSide)
            .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            .accessibilityElement()
            .accessibilityLabel("Picture")
            .overlay(alignment: .topTrailing) {
                RemoveAttachmentButton(label: "Remove picture") {
                    images.removeAll { $0.id == image.id }
                    failure = nil
                }
            }
    }

    private func linkCard(_ link: URL, beside: Bool) -> some View {
        ComposerLinkCard(url: link, preview: preview?.link == link ? preview?.read : nil, beside: beside) {
            removedLinks.insert(link)
        }
        .task(id: link) {
            // Read once for each link, even as the card moves from beside a picture to under the row.
            guard preview?.link != link else { return }
            // Typing changes the link letter by letter, so a page read for an earlier one is dropped, and
            // a page not read yet waits for a pause, which a next letter cancels, rather than a read per letter.
            if LinkPreview.cached(link) == nil {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            }
            let read = await LinkPreview.load(link)
            if !Task.isCancelled { preview = (link, read) }
        }
    }

    /// Add Image on the gutter, and from 250 characters the count on the trailing gutter.
    private var bar: some View {
        VStack(spacing: 0) {
            FatlineDivider()
            HStack(spacing: FatlineStyle.itemGap) {
                // The glyphs side by side, their 44-point targets touching.
                HStack(spacing: 0) {
                    // A network deployed without a place to keep pictures takes none, so there's no button.
                    if networkPictures != 0 {
                        Menu {
                            Button("Photo library", systemImage: "photo.on.rectangle") { choosing = true }
                            if canPaste {
                                Button("Paste picture", systemImage: "doc.on.clipboard", action: paste)
                            }
                        } label: {
                            Image(systemName: "photo")
                                .font(.system(size: FatlineStyle.bodySize)) // layout-ok: a 20-point glyph standing alone
                                .foregroundStyle(roomForImages > 0 && !pollOn ? FatlineStyle.secondary : FatlineStyle.outline)
                                .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                                .contentShape(.rect)
                        }
                        .menuStyle(.button)
                        // Photo Library first, read from the top, wherever the menu opens.
                        .menuOrder(.fixed)
                        .buttonStyle(.plain)

                        .disabled(roomForImages == 0 || pollOn)
                        .accessibilityLabel(roomForImages > 0 ? "Add image" : "Add image. \(NetworkMessages.pictureLimitText(network: networkPictures))")
                        .accessibilityIdentifier("network-add-image")
                    }
                    if offersPoll {
                        // Not with pictures or a quote attached: a poll has nothing else on it.
                        let canPoll = images.isEmpty && quote == nil
                        Button(action: togglePoll) {
                            Image(systemName: "chart.bar")
                                .font(.system(size: FatlineStyle.bodySize)) // layout-ok: the picture glyph's size, beside it
                                .rotationEffect(.degrees(90))
                                .foregroundStyle(pollOn ? FatlineStyle.ink : canPoll ? FatlineStyle.secondary : FatlineStyle.outline)
                                .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .disabled(!canPoll && !pollOn)
                        .accessibilityLabel(pollOn ? "Remove poll" : "Add poll")
                        .accessibilityIdentifier("network-add-poll")
                    }
                }
                Spacer(minLength: FatlineStyle.itemGap)
                if count >= limit - 30 {
                    Text("\(count) / \(limit)")
                        .font(FatlineStyle.meta)
                        .monospacedDigit()
                        .foregroundStyle(over ? FatlineStyle.danger : FatlineStyle.secondary)
                        .accessibilityLabel("\(count) of \(limit) characters")
                }
            }
            // The glyph is 20 wide in its 44-point target, so it sits on the gutter.
            .padding(.leading, FatlineStyle.gutter - FatlineStyle.groupGap)
            .padding(.trailing, FatlineStyle.gutter)
            .frame(minHeight: FatlineStyle.sheetBarHeight)
        }
        .background(FatlineStyle.paper)
    }

    private func paste() {
        Task { pasted(await PastedPictures.fromClipboard()) }
    }

    /// The screen as a picture, made ready off the main thread like a pasted one; Post waits for it.
    private func attachScreen() {
        guard let screen, offersScreen, preparing == 0 else { return }
        Platform.haptic(.pick)
        preparing += 1
        Task {
            if let picture = await PastedPictures.prepare(screen) {
                attach([picture])
                screenPicture = picture.id
            } else {
                failure = "Couldn’t attach the screen."
            }
            preparing -= 1
        }
    }

    private func pasted(_ pictures: [NetworkImage]) {
        guard !pollOn else { return }
        if pictures.isEmpty {
            failure = "Couldn’t paste the picture."
        } else {
            attach(pictures)
        }
    }

    private func attach(_ added: [NetworkImage]) {
        let room = roomForImages
        let full = NetworkMessages.pictureLimitText(network: networkPictures)
        guard room > 0, !added.isEmpty else {
            if !added.isEmpty { failure = full }
            return
        }
        let kept = Array(added.prefix(room))
        images.append(contentsOf: kept)
        for image in kept { model.preupload(image, to: host) }
        failure = added.count > room ? full : nil
    }

    /// Each picked picture, read as it is and made ready for the network away from the main thread.
    /// Your profile's Change Picture uses it too.
    static func images(from items: [PhotosPickerItem]) async -> [NetworkImage] {
        var found: [NetworkImage] = []
        for item in items {
            if let picture = await Self.image(from: item) { found.append(picture) }
        }
        return found
    }

    /// Picked pictures made ready a few at a time (`InOrder`), each handed to `ready` in the order they were
    /// picked as soon as it and those before it are: nil for one that can't be read. Stops when its task is
    /// cancelled, as when the composer closes, so pictures nobody will post aren't encoded.
    static func prepare(_ items: [PhotosPickerItem], ready: @MainActor (NetworkImage?) -> Void) async {
        await InOrder.run(items, atOnce: 3, load: { await image(from: $0) }, each: ready)
    }

    /// One picked picture, made ready for the network away from the main thread. Nil if it can't be read.
    static func image(from item: PhotosPickerItem) async -> NetworkImage? {
        guard let data = try? await item.loadTransferable(type: Data.self) else { return nil }
        return await PastedPictures.prepare(data)
    }

    /// Words left in the composer ask first, so text a member gave up on comes back only if they said so. An
    /// empty one just closes.
    private func cancel() {
        if hasDraft {
            Platform.haptic(.tap)
            askingToKeep = true
        } else {
            keepDraft()
        }
    }

    /// What Save Draft would keep: words, or a quote.
    private var hasDraft: Bool {
        quote != nil || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func keepDraft() {
        saveDraft()
        dismiss()
    }

    private func discardDraft() {
        discarded = true
        clearDraft()
        dismiss()
    }

    private func clearDraft() {
        guard let author, author == destination?.fid else { return }
        if failedID != nil { DraftWriter.shared.remove(drafts.directory) }
        else { drafts.saveSoon("") }
    }

    private func saveDraft() {
        guard loaded, !posted, !discarded, let author, author == destination?.fid else { return }
        if failedID != nil && !hasDraft { clearDraft(); return }
        drafts.saveSoon(NetworkDrafts.text(text, quoting: quote?.hash, on: host))
    }

    /// Closes the composer on frame 0 and sends in the background (a pending row for posts with pictures;
    /// `unsent` draft fallback for text-only posts).
    private func send() {
        guard canSend, let author, author == destination?.fid else { return }
        let sendStarted = ContinuousClock.now
        Platform.haptic(.tap)
        // A picked @name leaves a space after it, which the post doesn't need.
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        posted = true
        clearDraft()
        if pollOn {
            model.postInBackground(to: host, text: words, link: nil, images: [], quote: nil, removedLinks: [], poll: keptOptions)
        } else {
            model.postInBackground(to: host, text: words, link: link?.absoluteString, images: images, quote: quote,
                                   removedLinks: removedLinks)
        }
        dismiss()
        PerfMetrics.shared.record(.sendToDismiss, since: sendStarted)
    }
}

/// Where the composer's keyboard is: its text, or a poll's option, from 0.
enum ComposerField: Hashable {
    case text
    case option(Int)
}

/// The first-post tip (NetworkFirstPostTip) in the Sent toast's look, with a lock where its check goes, so
/// its text starts on the text column, under the draft's. Its × sits on the title's center line.
private struct FirstPostTip: View {
    let tip: NetworkFirstPostTip
    let close: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: FatlineStyle.toastGlyphGap) {
            Image(systemName: "lock")
                .font(FatlineStyle.markGlyph)
                .foregroundStyle(FatlineStyle.accentText)
                .frame(width: FatlineStyle.toastGlyph, height: FatlineStyle.toastGlyph)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                Text(tip.title)
                    .font(FatlineStyle.bodyStrong)
                    .frame(minHeight: FatlineStyle.toastGlyph, alignment: .leading)
                Text(tip.detail)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Clear of the ×'s target.
            .padding(.trailing, FatlineStyle.buttonHitHeight - FatlineStyle.toastPadding)
        }
        .padding(FatlineStyle.toastPadding)
        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.toastRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: FatlineStyle.toastRadius, style: .continuous).strokeBorder(FatlineStyle.line)
        }
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(FatlineStyle.metaStrong)
                    .foregroundStyle(FatlineStyle.secondary)
                    .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("first-post-tip-close")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("first-post-tip")
    }
}

/// A link's title, description, and site, with × to keep the link as plain text. Beside a picture it
/// takes the picture's height, with two lines each and the site at the bottom.
private struct ComposerLinkCard: View {
    let url: URL
    let preview: LinkPreview?
    let beside: Bool
    let remove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) { // layout-ok: a title and its line read as one
            Text(verbatim: preview?.title ?? FeedCast.label(for: url))
                .font(FatlineStyle.bodyStrong)
                .lineLimit(beside ? 2 : 1)
            if let description = preview?.description {
                Text(verbatim: description)
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineLimit(beside ? 2 : 1)
            }
            if beside { Spacer(minLength: 0) }
            Text(verbatim: url.host() ?? url.absoluteString)
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
                .lineLimit(1)
                .padding(.top, beside ? 0 : FatlineStyle.castGap)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(FatlineStyle.groupGap)
        // Clears the × in its 44-point target.
        .padding(.trailing, FatlineStyle.buttonHitHeight - FatlineStyle.groupGap)
        .frame(height: beside ? FatlineStyle.attachmentSide : nil)
        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
        .accessibilityElement(children: .combine)
        .overlay(alignment: .topTrailing) { RemoveAttachmentButton(label: "Remove link preview", action: remove) }
    }
}

/// The × on an attachment: a small dark circle in a 44-point target at the corner.
struct RemoveAttachmentButton: View {
    let label: String
    /// The target around the 24-point circle. The reply card's small pictures take a tighter one.
    var target = FatlineStyle.buttonHitHeight
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold)) // layout-ok: the glyph in the 24-point circle
                .foregroundStyle(FatlineStyle.paper)
                .frame(width: FatlineStyle.removeButtonSize, height: FatlineStyle.removeButtonSize)
                .background(FatlineStyle.ink.opacity(0.72), in: .circle)
                .frame(width: target, height: target)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Runs `load` on each item, `atOnce` at a time, and hands each result to `each` in the items' order, as
/// soon as it and every one before it are done. Stops starting more, and handing any back, once its task
/// is cancelled.
enum InOrder {
    static func run<Item: Sendable, Value: Sendable>(_ items: [Item], atOnce: Int, load: @escaping @Sendable (Item) async -> Value,
                                                     each: @MainActor (Value) -> Void) async {
        await withTaskGroup(of: (Int, Value).self) { group in
            var started = 0
            var handed = 0
            var done: [Int: Value] = [:]
            func start() {
                let index = started
                let item = items[index]
                started += 1
                group.addTask { (index, await load(item)) }
            }
            while started < min(max(atOnce, 1), items.count) { start() }
            while let (index, value) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                done[index] = value
                while let next = done.removeValue(forKey: handed) {
                    await each(next)
                    handed += 1
                }
                if started < items.count { start() }
            }
        }
    }
}
