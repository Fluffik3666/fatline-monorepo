import PhotosUI
import SwiftUI
import UIKit

/// One picture in a story being written, its own story with its own line, framed as its member
/// pinched and moved it.
private struct StoryPicture: Identifiable {
    let id = UUID()
    let image: NetworkImage
    var line = ""
    var frame: StoryFrame
    /// Its shape, from the strip's copy, which keeps it.
    var size: CGSize { CGSize(width: image.thumbnail.width, height: image.thumbnail.height) }
    /// A GIF that moves stays as it is: drawing it into the story would stop it.
    var framable: Bool { image.type != "image/gif" }
}

/// Story mode in the composer's sheet. Always dark, as watching is. No draft is kept.
///
/// With no picture, the story fills the sheet in its one green, a line of up to 140 characters centered and
/// wrapping. ×, Post | Story and Share share the bar's 44 points; Camera, Photo Library and Paste are
/// 44-point circles in one glass capsule that rides just above the keyboard, with "Deletes after 24 hours" on
/// their center line.
///
/// With pictures, from iOS's own picker: up to ten at once, in the order picked, each its own story with its
/// own line. The one showing fills the sheet with its line in the viewer's chip; the strip under it shows
/// their order (hold one and drag to move it) and + adds more; Aa in the bar writes the line and the bin
/// under it drops the picture; the bottom names where they go, and for how long, beside Share. While the
/// line is typed, only the chip rides above the keyboard. Camera shows only where iOS says there is one.
///
/// Each picture can be framed: drag to move it, pinch to size it, and two taps, or the button under the bin,
/// show the whole picture over a blurred copy of itself, or fill the story again. It's drawn that way just
/// before it goes (`StoryFrame`).
struct StoryComposer: View {
    let host: String
    @Binding var mode: ComposerMode

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// A text story's line. Its first picture takes it, and gives it back if it's removed.
    @State private var text = ""
    @State private var pictures: [StoryPicture] = []
    /// The pictures at full size for the sheet, decoded off the main actor as each comes to show, the
    /// last few kept: the image's thumbnail is for the strip, and stands in meanwhile.
    @State private var previews = StoryPreviews()
    /// The picture showing, by its id; the first when it's gone.
    @State private var showing: UUID?
    @State private var picked: [PhotosPickerItem] = []
    /// Pictures from the library being made ready, called off when the composer closes.
    @State private var importing: Task<Void, Never>?
    @State private var choosing = false
    @State private var shooting = false
    @State private var preparing = false
    @State private var sending = false
    @State private var failure: String?
    /// Set by `clipboardHasPictures` as the composer opens (NetworkComposer's `canPaste`).
    @State private var canPaste = false
    /// The showing picture's frame as a pinch or drag began, while one is under way.
    @State private var framingFrom: StoryFrame?
    @FocusState private var focused: Bool

    private var destination: NetworkMembership? { model.memberships.first { $0.host == host } }
    /// False on a network deployed without a place to keep pictures, which says it takes none.
    private var takesPictures: Bool { host != model.selectedHost || model.maxPictures != 0 }
    private var hasCamera: Bool { UIImagePickerController.isSourceTypeAvailable(.camera) }
    private var current: Int? { pictures.firstIndex { $0.id == showing } ?? (pictures.isEmpty ? nil : 0) }
    /// How many more pictures fit: ten at once, and no more than the network keeps live for you.
    private var room: Int {
        let live = host == model.selectedHost ? model.yourStories?.stories.count ?? 0 : 0
        return max(0, min(NetworkStories.picksAtOnce, NetworkStories.maxLive - live) - pictures.count)
    }
    /// The line being written: the showing picture's, or a text story's.
    private var typed: String { current.map { pictures[$0].line } ?? text }
    private var line: Binding<String> {
        Binding(get: { typed }, set: { new in
            // One line, and no more than a story takes. Return is Done.
            if new.contains(where: \.isNewline) { focused = false }
            let one = new.trimmingCharacters(in: .newlines).components(separatedBy: .newlines).joined(separator: " ")
            let kept = one.count > NetworkStories.maxCharacters ? String(one.prefix(NetworkStories.maxCharacters)) : one
            if let index = current { pictures[index].line = kept } else { text = kept }
        })
    }
    private var canShare: Bool {
        guard !sending, !preparing, destination != nil else { return false }
        if !pictures.isEmpty { return pictures.allSatisfy { NetworkStories.text($0.line) != nil } }
        return !(NetworkStories.text(text) ?? "").isEmpty
    }
    private var shareTitle: String {
        if sending { return "Sharing…" }
        return pictures.count > 1 ? "Share \(pictures.count)" : "Share"
    }
    /// Whether the showing picture can be pinched and moved: not while its line is typed.
    private var canFrame: Bool { current.map { pictures[$0].framable } == true && !focused && !sending }
    /// The story's shape, tall over wide: an iPhone's screen, whatever this one is, so a picture framed
    /// on iPhone Duo open still fills a phone (`StoryFrame.storyAspect`).
    private var storyAspect: Double { StoryFrame.storyAspect }

    var body: some View {
        NavigationStack {
            ZStack {
                canvas
                    .ignoresSafeArea()
                if pictures.isEmpty {
                    field(caption: false)
                        .padding(.horizontal, 2 * FatlineStyle.gutter)
                }
                if preparing { ProgressView() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A tap anywhere on the story goes to the line; two on a picture show all of it, or fill again.
            .contentShape(.rect)
            .gesture(TapGesture(count: 2).onEnded { toggleWhole() }, isEnabled: canFrame)
            .onTapGesture { focused = true }
            .overlay(alignment: .topTrailing) {
                if !pictures.isEmpty && !focused {
                    VStack(spacing: FatlineStyle.itemGap) {
                        removeButton
                        if let index = current, pictures[index].framable,
                           pictures[index].frame.wholeZoom(pictures[index].size) < 0.99 {
                            wholeButton(pictures[index])
                        }
                    }
                    .padding(.top, FatlineStyle.itemGap)
                    .padding(.trailing, FatlineStyle.gutter)
                }
            }
            // Just above the keyboard while typing, and above the home bar without it.
            .safeAreaInset(edge: .bottom, spacing: 0) { bottom }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { bar }
        }
        .foregroundStyle(FatlineStyle.storyText)
        .environment(\.colorScheme, .dark)
        .interactiveDismissDisabled(sending)
        .onDisappear { importing?.cancel() }
        .photosPicker(isPresented: $choosing, selection: $picked, maxSelectionCount: max(room, 1),
                      selectionBehavior: .ordered, matching: .images, preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            picked = []
            preparing = true
            importing = Task {
                var unread = 0
                var first: UUID?
                // A few at a time, added in the order picked (`NetworkComposer.prepare`).
                await NetworkComposer.prepare(Array(items.prefix(room))) { found in
                    if let found, let added = add(found) {
                        first = first ?? added
                    } else {
                        unread += 1
                    }
                }
                guard !Task.isCancelled else { return }
                // The first of those picked, as the strip reads left to right.
                if let first { showing = first }
                failure = unread == 0 ? nil : unread == 1 ? "Couldn’t read one picture." : "Couldn’t read \(unread) pictures."
                preparing = false
            }
        }
        .fullScreenCover(isPresented: $shooting) {
            CameraPicker { photo in
                shooting = false
                if let photo { shoot(photo) }
            }
            .ignoresSafeArea()
        }
        .clipboardHasPictures($canPaste)
    }

    /// × and Post | Story, then Share for a text story, or Aa for a picture's line, whose Share is at
    /// the bottom beside where it goes.
    @ToolbarContentBuilder private var bar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Cancel", systemImage: "xmark") { dismiss() }
                .disabled(sending)
                .accessibilityIdentifier("composer-cancel")
        }
        ToolbarItem(placement: .principal) {
            ComposerModePicker(mode: $mode)
        }
        .sharedBackgroundVisibility(.hidden)
        if pictures.isEmpty {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: share) {
                    // "Share" in a horizontal bar; its symbol in iPhone Duo's vertical bar, under ×.
                    BarLabel(title: shareTitle, systemImage: "arrow.up")
                        .foregroundStyle(canShare ? FatlineStyle.actionInk : FatlineStyle.secondary)
                }
                .buttonStyle(.glassProminent)
                .tint(FatlineStyle.action)
                .disabled(!canShare)
                .opacity(sending ? 0.6 : 1) // layout-ok: dimmed while posting, as composerHeader does
                .accessibilityIdentifier("network-post")
            }
        } else {
            // Plain glass, as × is: the prominent one is Share, at the bottom.
            ToolbarItem(placement: .topBarTrailing) {
                Button { focused = true } label: {
                    Text(verbatim: "Aa")
                        .font(FatlineStyle.bodyStrong)
                        .foregroundStyle(FatlineStyle.storyText)
                }
                .accessibilityLabel("Write a line")
                .accessibilityIdentifier("story-line")
            }
        }
    }

    /// The story's ground, to the sheet's edges: the picture showing, framed as the viewer will show it,
    /// with a fade behind the bar so it reads over it, or the one green.
    @ViewBuilder private var canvas: some View {
        if let index = current {
            let picture = pictures[index]
            GeometryReader { geometry in
                // The story at its shape, filling the sheet, its top and bottom past the sheet's edges as
                // the viewer's screen is taller. Where the sheet is wide (iPhone Duo open), a card as tall
                // as the sheet instead, over a blurred and darkened copy of the picture, as the viewer shows it.
                let card = StoryFrame.cardWidth(in: geometry.size)
                let width = card ?? max(geometry.size.width, geometry.size.height / picture.frame.aspect)
                let story = CGSize(width: width, height: width * picture.frame.aspect)
                let shown = picture.frame.rect(picture.size, width: width)
                let image = Image(decorative: previews.image(picture.id) ?? picture.image.thumbnail, scale: 1)
                if card != nil {
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .blur(radius: StoryFrame.backdropBlur * width, opaque: true)
                        .overlay { Color.black.opacity(StoryFrame.backdropShade) }
                        .clipped()
                }
                ZStack(alignment: .topLeading) {
                    if picture.frame.leavesGap(picture.size) {
                        let filling = StoryFrame(aspect: picture.frame.aspect).rect(picture.size, width: width)
                        image
                            .resizable()
                            .frame(width: filling.width, height: filling.height)
                            .blur(radius: StoryFrame.backdropBlur * width, opaque: true)
                            .overlay { Color.black.opacity(StoryFrame.backdropShade) }
                            .offset(x: filling.minX, y: filling.minY)
                    }
                    image
                        .resizable()
                        .frame(width: shown.width, height: shown.height)
                        .offset(x: shown.minX, y: shown.minY)
                }
                .frame(width: story.width, height: story.height, alignment: .topLeading)
                .clipped()
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                .contentShape(.rect)
                .gesture(framing(index, width: width), isEnabled: canFrame)
            }
            .clipped()
            .task(id: picture.id) {
                await previews.load(picture.id, data: picture.image.data)
                // The next in the strip too, so moving on to it is sharp at once.
                if let next = pictures.firstIndex(where: { $0.id == picture.id }).map({ $0 + 1 }), pictures.indices.contains(next) {
                    await previews.load(pictures[next].id, data: pictures[next].image.data)
                }
            }
            .overlay(alignment: .top) { fade(from: .top) }
            .accessibilityElement()
            .accessibilityLabel(pictures.count > 1 ? "Picture \(index + 1) of \(pictures.count)" : "Picture")
        } else {
            FatlineStyle.storyPaper
        }
    }

    /// Drag to move the picture and pinch to size it, together, kept to what `StoryFrame` allows. `width`
    /// is the story's on screen, in points.
    private func framing(_ index: Int, width: CGFloat) -> some Gesture {
        MagnifyGesture()
            .simultaneously(with: DragGesture())
            .onChanged { value in
                guard pictures.indices.contains(index) else { return }
                let from = framingFrom ?? pictures[index].frame
                framingFrom = from
                var next = from
                if let pinch = value.first?.magnification { next.zoom = from.zoom * pinch }
                if let drag = value.second?.translation {
                    next.x = from.x + drag.width / width
                    next.y = from.y + drag.height / width
                }
                pictures[index].frame = next.clamped(pictures[index].size)
            }
            .onEnded { _ in framingFrom = nil }
    }

    /// The whole picture, or filling the story again.
    private func toggleWhole() {
        guard let index = current, pictures[index].framable else { return }
        Platform.haptic(.tap)
        withAnimation(.snappy) { pictures[index].frame = pictures[index].frame.toggled(pictures[index].size) }
    }

    /// Under the bin: shows the whole picture, or fills the story again, as two taps on it do.
    private func wholeButton(_ picture: StoryPicture) -> some View {
        let whole = picture.frame.showsWhole(picture.size)
        return Button(action: toggleWhole) {
            StoryTool(systemImage: whole ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(sending)
        .accessibilityLabel(whole ? "Fill the screen" : "Show the whole picture")
        .accessibilityIdentifier("story-whole")
    }

    private func fade(from edge: UnitPoint) -> some View {
        LinearGradient(colors: [PictureViewer.glassTint, .clear], startPoint: edge, endPoint: edge == .top ? .bottom : .top)
            .frame(height: FatlineStyle.storyFade)
            .allowsHitTesting(false)
    }

    /// The line on its own: big, centered, and wrapping as the viewer shows it.
    private func field(caption: Bool) -> some View {
        // A line break isn't taken (above).
        TextField("Story", text: line,
                  prompt: Text(caption ? "Add a line" : "Say something").foregroundStyle(FatlineStyle.storyText.opacity(0.6)), // layout-ok: the prompt's tint, not a size
                  axis: .vertical)
            .font(caption ? FatlineStyle.body : FatlineStyle.display)
            .foregroundStyle(FatlineStyle.storyText)
            .multilineTextAlignment(.center)
            .tint(FatlineStyle.action)
            .submitLabel(.done)
            .focused($focused)
            .onAppear { if pictures.isEmpty { focused = true } }
            .accessibilityIdentifier("story-text")
    }

    /// Over a picture, its line in the viewer's chip, as wide as its words. A hidden copy of the words
    /// sizes the chip, and the field fills it.
    private var caption: some View {
        Text(verbatim: (typed.isEmpty ? "Add a line" : typed) + " ")
            .font(FatlineStyle.body)
            .multilineTextAlignment(.center)
            .hidden()
            .overlay { field(caption: true) }
            .padding(.vertical, FatlineStyle.itemGap)
            .padding(.horizontal, FatlineStyle.groupGap)
            .background(FatlineStyle.storyCaption, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Under the story: a text story's tools, or a picture's line, the strip, and where it goes.
    @ViewBuilder private var bottom: some View {
        if pictures.isEmpty {
            tools
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.bottom, FatlineStyle.itemGap)
        } else {
            VStack(spacing: 0) {
                caption
                    .padding(.horizontal, 2 * FatlineStyle.gutter)
                if let failure {
                    Text(failure)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                        .padding(.horizontal, FatlineStyle.gutter)
                        .padding(.top, FatlineStyle.itemGap)
                }
                if !focused {
                    strip
                        .padding(.top, FatlineStyle.sectionGap)
                    destinationBar
                        .padding(.horizontal, FatlineStyle.gutter)
                        .padding(.top, FatlineStyle.groupGap)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, FatlineStyle.itemGap)
            // A fade that rides with all of it, so the chip and the strip read over any picture.
            .background(alignment: .bottom) {
                LinearGradient(colors: [.clear, PictureViewer.glassTint], startPoint: .top, endPoint: .bottom)
                    .padding(.top, -FatlineStyle.sectionGap)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Camera, Photo Library and Paste in one glass capsule, then how long the story lasts, or what went
    /// wrong.
    private var tools: some View {
        HStack(spacing: FatlineStyle.groupGap) {
            if takesPictures {
                HStack(spacing: 0) {
                    if hasCamera {
                        Button { shooting = true } label: { StoryTool(systemImage: "camera") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Take picture")
                            .accessibilityIdentifier("story-camera")
                    }
                    Button { choosing = true } label: { StoryTool(systemImage: "photo") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Photo library")
                        .accessibilityIdentifier("story-photo")
                    if canPaste {
                        Button(action: paste) { StoryTool(systemImage: "doc.on.clipboard") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Paste picture")
                            .accessibilityIdentifier("story-paste")
                    }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                .disabled(sending || preparing || room == 0)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text("Deletes after 24 hours")
                    .foregroundStyle(FatlineStyle.storyText.opacity(0.72)) // layout-ok: the viewer's quiet text, not a size
                if let failure {
                    Text(failure)
                        .foregroundStyle(FatlineStyle.danger)
                }
            }
            .font(FatlineStyle.meta)
            .frame(maxWidth: .infinity, alignment: .leading)
            if text.count >= NetworkStories.maxCharacters - 20 {
                Text("\(text.count) / \(NetworkStories.maxCharacters)")
                    .font(FatlineStyle.meta)
                    .monospacedDigit()
                    .foregroundStyle(FatlineStyle.storyText.opacity(0.72)) // layout-ok: the viewer's quiet text, not a size
                    .accessibilityLabel("\(text.count) of \(NetworkStories.maxCharacters) characters")
            }
        }
        .frame(height: FatlineStyle.buttonHitHeight)
    }

    /// The bin under Aa: drops the picture showing.
    private var removeButton: some View {
        Button(action: removeShowing) {
            StoryTool(systemImage: "trash")
                .glassEffect(.regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .disabled(sending)
        .accessibilityLabel("Remove this picture")
        .accessibilityIdentifier("story-remove")
    }

    /// Each picture in order, the one showing ringed, then + for more. Hold one and drag it onto another
    /// to move it there.
    private var strip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: FatlineStyle.itemGap) {
                ForEach(Array(pictures.enumerated()), id: \.element.id) { index, picture in
                    thumb(picture, index: index)
                }
                if room > 0 && takesPictures { addMenu }
            }
            .padding(.horizontal, FatlineStyle.gutter)
            // Room for the ring, which sits outside the picture.
            .padding(.vertical, FatlineStyle.storyThumbRing)
        }
        .scrollIndicators(.hidden)
        .padding(.vertical, -FatlineStyle.storyThumbRing)
        .disabled(sending)
    }

    private func thumb(_ picture: StoryPicture, index: Int) -> some View {
        let selected = picture.id == pictures[current ?? 0].id
        return Button { showing = picture.id } label: {
            Image(decorative: picture.image.thumbnail, scale: 1)
                .resizable()
                .scaledToFill()
                .frame(width: FatlineStyle.storyThumbWidth, height: FatlineStyle.storyThumbHeight)
                .clipShape(.rect(cornerRadius: FatlineStyle.storyThumbRadius, style: .continuous))
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: FatlineStyle.storyThumbRadius + FatlineStyle.storyThumbRing, style: .continuous)
                            .strokeBorder(FatlineStyle.storyText, lineWidth: FatlineStyle.storyThumbRing)
                            .padding(-FatlineStyle.storyThumbRing)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .draggable(picture.id.uuidString) {
            Image(decorative: picture.image.thumbnail, scale: 1)
                .resizable()
                .scaledToFill()
                .frame(width: FatlineStyle.storyThumbWidth, height: FatlineStyle.storyThumbHeight)
                .clipShape(.rect(cornerRadius: FatlineStyle.storyThumbRadius, style: .continuous))
        }
        .dropDestination(for: String.self) { ids, _ in move(ids.first, to: picture.id) }
        .accessibilityLabel("Story \(index + 1) of \(pictures.count)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityActions {
            if index > 0 { Button("Move earlier") { pictures.swapAt(index, index - 1) } }
            if index < pictures.count - 1 { Button("Move later") { pictures.swapAt(index, index + 1) } }
        }
    }

    /// + at the end of the strip: more from Photos, the camera, or the clipboard.
    private var addMenu: some View {
        Menu {
            Button("Photo library", systemImage: "photo") { choosing = true }
            if hasCamera { Button("Take picture", systemImage: "camera") { shooting = true } }
            if canPaste { Button("Paste picture", systemImage: "doc.on.clipboard", action: paste) }
        } label: {
            Image(systemName: "plus")
                .font(FatlineStyle.bigGlyph)
                .foregroundStyle(FatlineStyle.storyText)
                .frame(width: FatlineStyle.storyThumbWidth, height: FatlineStyle.storyThumbHeight)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: FatlineStyle.storyThumbRadius, style: .continuous))
        }
        .disabled(preparing)
        .accessibilityLabel("Add pictures")
        .accessibilityIdentifier("story-add-more")
    }

    /// Where the stories go and for how long, beside Share.
    private var destinationBar: some View {
        HStack(spacing: FatlineStyle.itemGap) {
            if let destination {
                HStack(spacing: FatlineStyle.itemGap) {
                    NetworkMark(name: destination.title, icon: destination.icon, iconDark: destination.iconDark, size: FatlineStyle.toolbarMark)
                    Text(verbatim: destination.title)
                        .font(FatlineStyle.bodyStrong)
                        .lineLimit(1)
                    Text("24 hours")
                        .font(FatlineStyle.body)
                        .foregroundStyle(FatlineStyle.storyText.opacity(0.72)) // layout-ok: the viewer's quiet text, not a size
                        .lineLimit(1)
                }
                // The mark's corner concentric with the capsule's: (44 - 28) / 2 = 8 around it.
                .padding(.leading, FatlineStyle.itemGap)
                .padding(.trailing, FatlineStyle.gutter)
                .frame(height: FatlineStyle.buttonHitHeight)
                .glassEffect(.regular, in: .capsule)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("To \(destination.title), for 24 hours")
            }
            Spacer(minLength: 0)
            Button(action: share) {
                Text(shareTitle)
                    .font(FatlineStyle.bodyStrong)
                    .foregroundStyle(canShare ? FatlineStyle.actionInk : FatlineStyle.secondary)
                    .padding(.horizontal, FatlineStyle.gutter)
                    .frame(height: FatlineStyle.buttonHitHeight)
                    .background(canShare ? FatlineStyle.action : FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
                    .opacity(sending ? 0.6 : 1) // layout-ok: dimmed while posting, as composerHeader does
            }
            .buttonStyle(.plain)
            .disabled(!canShare)
            .accessibilityIdentifier("network-post")
        }
    }

    /// Adds a picture after the others and shows it, and says which it is. The first takes a text
    /// story's line.
    @discardableResult private func add(_ found: NetworkImage) -> UUID? {
        guard room > 0 else { return nil }
        var picture = StoryPicture(image: found, frame: StoryFrame(aspect: storyAspect))
        if pictures.isEmpty {
            picture.line = text
            text = ""
        }
        pictures.append(picture)
        model.preupload(found, to: host)
        showing = picture.id
        return picture.id
    }

    private func removeShowing() {
        guard let index = current else { return }
        let gone = pictures.remove(at: index)
        previews.forget(gone.id)
        failure = nil
        if pictures.isEmpty {
            text = gone.line
            showing = nil
        } else {
            showing = pictures[min(index, pictures.count - 1)].id
        }
    }

    /// Moves the dragged picture to where `target` is, and shows it.
    private func move(_ id: String?, to target: UUID) {
        guard let id, let from = pictures.firstIndex(where: { $0.id.uuidString == id }),
              let to = pictures.firstIndex(where: { $0.id == target }), from != to else { return }
        let picture = pictures.remove(at: from)
        pictures.insert(picture, at: to)
        showing = picture.id
    }

    private func paste() {
        Task {
            let pasted = await PastedPictures.fromClipboard()
            if pasted.isEmpty {
                failure = "Couldn’t paste the picture."
            } else {
                failure = nil
                for picture in pasted.prefix(room) { add(picture) }
            }
        }
    }

    /// A picture from the camera, made ready away from the main thread as a picked one is.
    private func shoot(_ photo: UIImage) {
        preparing = true
        Task {
            if let found = await CameraPicker.prepare(photo) {
                add(found)
                failure = nil
            } else {
                failure = "Couldn’t read that picture."
            }
            preparing = false
        }
    }

    /// Shares the text story, or each picture as its own story in the strip's order, then closes at 0 ms.
    /// Uploads run in the background while your ring in `NetworkStoriesRow` spins dashed.
    private func share() {
        guard canShare else { return }
        Platform.haptic(.tap)
        focused = false
        let items: [NetworkModel.PendingStoryItem] = if pictures.isEmpty {
            [NetworkModel.PendingStoryItem(text: NetworkStories.text(text) ?? "", image: nil)]
        } else {
            pictures.map {
                NetworkModel.PendingStoryItem(text: NetworkStories.text($0.line) ?? "", image: $0.image,
                                              frame: $0.framable && !$0.frame.fills ? $0.frame : nil)
            }
        }
        model.shareStoriesInBackground(to: host, items: items)
        dismiss()
    }
}

/// One of the story's tools: a 20-point glyph in a 44-point circle, as the bar's buttons are.
private struct StoryTool: View {
    let systemImage: String

    var body: some View {
        Image(systemName: systemImage)
            .font(FatlineStyle.bigGlyph)
            .foregroundStyle(FatlineStyle.storyText)
            .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight)
            .contentShape(.circle)
    }
}

/// The system camera, for one picture. `done` gets the picture, or nil after Cancel.
private struct CameraPicker: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void

    /// The picture as the network takes it, as a picked or pasted one is: upright, no larger than the
    /// network's longest side, with no location or other details. Drawn straight from the camera's pixels and
    /// written once; one with no pixels of its own is written at full quality and read back.
    @concurrent static func prepare(_ photo: UIImage) async -> NetworkImage? {
        if let pixels = photo.cgImage, let ready = NetworkImage(cgImage: pixels, orientation: CGImagePropertyOrientation(photo.imageOrientation)) {
            return ready
        }
        guard let data = photo.jpegData(compressionQuality: 1) else { return nil }
        return await PastedPictures.prepare(data)
    }

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {
        context.coordinator.done = done
    }

    @MainActor final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var done: (UIImage?) -> Void

        init(done: @escaping (UIImage?) -> Void) {
            self.done = done
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            done(nil)
        }
    }
}
