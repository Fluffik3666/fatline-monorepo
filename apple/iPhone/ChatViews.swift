import PhotosUI
import SwiftUI

// Chats, end-to-end encrypted (docs/NETWORK.md, Chats): the list on the Chat tab, one chat, starting one, and
// comparing safety codes. What they show comes from `NetworkChats`, which this device alone can open.

/// The Chat tab: the Lobby's row, where there is one, then your chats, the newest first.
struct ChatsView: View {
    let open: (NetworkRoute) -> Void

    @Environment(NetworkModel.self) private var model
    @State private var starting = false
    @State private var search = ""
    @State private var deleting: ChatThread?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                if let chats = model.chats, !search.isEmpty {
                    results(chats)
                } else if model.showsLobby { lobby }
                if let chats = model.chats, search.isEmpty {
                    if chats.yourNewDevices > 0 { yours(chats) }
                    if let problem = chats.problem { FeedMessage(text: problem, color: FatlineStyle.danger) }
                    let threads = chats.threads
                    if threads.isEmpty { empty } else {
                        ForEach(threads) { thread in
                            Button { open(.chat(thread.id)) } label: { ChatRow(thread: thread, you: chats.you) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    let top = thread.top == true
                                    Button(top ? "Don’t keep on top" : "Keep on top", systemImage: top ? "pin.slash" : "pin") { chats.keepOnTop(thread.id, !top) }
                                    Button("Delete from this iPhone", systemImage: "trash", role: .destructive) { deleting = thread }
                                }
                                .accessibilityIdentifier("chat-row")
                            TextColumnDivider()
                        }
                    }
                }
            }
        }
        .refreshable { await model.chats?.refresh() }
        .searchable(text: $search, prompt: "Search chats")
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .networkTitle("Chat")
        .toolbar {
            if model.showsChats {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New chat", systemImage: "square.and.pencil") { starting = true }
                        .accessibilityIdentifier("new-chat")
                }
            }
        }
        .sheet(isPresented: $starting) {
            NewChatView { id in
                starting = false
                open(.chat(id))
            }
        }
        .confirmationDialog("Delete this chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { thread in
            Button("Delete", role: .destructive) { model.chats?.delete(thread.id) }
        } message: { _ in
            Text("It goes from this iPhone only. Everyone else keeps theirs.")
        }
    }

    @ViewBuilder private func results(_ chats: NetworkChats) -> some View {
        let named = chats.threads.filter { model.chatTitle($0).localizedStandardContains(search) }
        let found = chats.search(search)
        ForEach(named) { thread in
            Button { open(.chat(thread.id)) } label: { ChatRow(thread: thread, you: chats.you) }.buttonStyle(.plain)
            TextColumnDivider()
        }
        ForEach(found, id: \.line.id) { thread, line in
            Button { open(.chat(thread.id, at: line.id)) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: model.chatTitle(thread)).font(FatlineStyle.metaStrong).lineLimit(1)
                    Text(verbatim: "\(line.fid == chats.you ? "You" : model.handle(for: line.fid)): \(model.chatWords(line))")
                        .font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary).lineLimit(2)
                }
                .frame(maxWidth: .infinity, minHeight: FatlineStyle.listRowHeight, alignment: .leading)
                .padding(.horizontal, FatlineStyle.gutter)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-found")
            CastDivider()
        }
        if named.isEmpty, found.isEmpty { FeedMessage(text: "Nothing found") }
    }

    private var lobby: some View {
        VStack(spacing: 0) {
            Button { open(.lobby) } label: {
                let here = NetworkLobby.othersHere(model.lobby.here, you: model.ownFID).count
                SettingsRow(symbol: "bubble.left.and.bubble.right", title: "Lobby", value: here > 0 ? "\(here) here" : "Open to everyone")
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat-lobby")
            CastDivider()
        }
    }

    private func yours(_ chats: NetworkChats) -> some View {
        ChatWarning(text: chats.yourNewDevices == 1 ? "A new device signed in as you. It can’t read your chats until you say it’s yours."
                        : "\(chats.yourNewDevices) new devices signed in as you. They can’t read your chats until you say they’re yours.",
                    action: "It’s mine") { chats.accept(chats.you) }
    }

    private var empty: some View {
        VStack(spacing: FatlineStyle.groupGap) {
            Image(systemName: "lock.shield")
                .font(FatlineStyle.display)
                .foregroundStyle(FatlineStyle.secondary)
                .accessibilityHidden(true)
            Text("No chats yet")
                .font(FatlineStyle.bodyStrong)
            Text("Chats are end-to-end encrypted. Only the people in one can read it, not even whoever runs this network.")
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
                .multilineTextAlignment(.center)
            Button("New chat") { starting = true }
                .font(FatlineStyle.bodyStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
        }
        .padding(.horizontal, FatlineStyle.sectionGap)
        .padding(.top, FatlineStyle.welcomeSection)
    }
}

/// Something about who can read a chat, and the button that answers it.
private struct ChatWarning: View {
    let text: String
    let action: String
    let perform: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: FatlineStyle.groupGap) {
            Image(systemName: "exclamationmark.shield")
                .font(FatlineStyle.rowGlyph)
                .foregroundStyle(FatlineStyle.danger)
                .accessibilityHidden(true)
            Text(text)
                .font(FatlineStyle.meta)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action, action: perform)
                .font(FatlineStyle.metaStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.itemGap)
        .background(FatlineStyle.quiet)
    }
}

extension NetworkModel {
    /// Who a chat is with: their name, or a group's names.
    func chatTitle(_ thread: ChatThread) -> String {
        thread.name ?? PushNote.list(thread.others(ownFID ?? 0).map { handle(for: $0) })
    }

    /// What a line says in a list or a quote.
    func chatWords(_ line: ChatLine) -> String {
        if line.notice { return line.text.isEmpty ? "\(handle(for: line.fid)) has a new device" : "\(line.fid == ownFID ? "You" : handle(for: line.fid)) \(line.text)" }
        if line.unsent { return "Message unsent" }
        switch line.kind {
        case .photo: return line.text.isEmpty ? "Photo" : "Photo: \(line.text)"
        case .voice: return "Voice message"
        case .event: return "Event: \(line.text)"
        case .poll: return "Poll: \(line.text)"
        default: return line.text
        }
    }
}

struct ChatFace: View {
    let fid: UInt64
    var size = FatlineStyle.avatarSize

    @Environment(NetworkModel.self) private var model

    var body: some View {
        let member = model.members.first { $0.fid == fid }
        let name = model.handle(for: fid)
        let url = model.selectedHost.flatMap { host in member?.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) } }
        CastAvatar(url: url, handle: name, size: size, generated: GeneratedPicture(username: name, fid: fid))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// A group's picture, or else its first member's face.
struct ChatPicture: View {
    let thread: ChatThread
    let you: UInt64
    var size = FatlineStyle.avatarSize

    var body: some View {
        if let picture = thread.picture.flatMap(UIImage.init(data:)) {
            Image(uiImage: picture).resizable().scaledToFill().frame(width: size, height: size).clipShape(.circle).accessibilityHidden(true)
        } else if let first = thread.others(you).first {
            ChatFace(fid: first, size: size)
        }
    }
}

private struct ChatRow: View {
    let thread: ChatThread
    let you: UInt64

    @Environment(NetworkModel.self) private var model

    var body: some View {
        HStack(alignment: .center, spacing: FatlineStyle.avatarGap) {
            ChatPicture(thread: thread, you: you)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: model.chatTitle(thread))
                    .font(FatlineStyle.bodyStrong)
                    .lineLimit(1)
                if let draft = thread.draft {
                    Text(verbatim: "Draft: \(draft)").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.accentText).lineLimit(1)
                } else if let newest = thread.newest {
                    Text(verbatim: (newest.fid == you && !newest.notice ? "You: " : "") + model.chatWords(newest))
                        .font(thread.unread > 0 ? FatlineStyle.metaStrong : FatlineStyle.meta)
                        .foregroundStyle(thread.unread > 0 ? FatlineStyle.ink : FatlineStyle.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: FatlineStyle.itemGap)
            VStack(alignment: .trailing, spacing: FatlineStyle.castGap) {
                if let newest = thread.newest {
                    TimelineView(.everyMinute) { context in
                        Text(verbatim: FeedCast.shortAge(of: Date(timeIntervalSince1970: TimeInterval(newest.time)), at: context.date))
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.tertiary)
                    }
                }
                if thread.top == true, thread.unread == 0 {
                    Image(systemName: "pin.fill").font(FatlineStyle.badgeGlyph).foregroundStyle(FatlineStyle.tertiary).accessibilityLabel("Kept on top")
                }
                if thread.unread > 0 {
                    Text(verbatim: thread.unread > 99 ? "99+" : "\(thread.unread)")
                        .font(FatlineStyle.badgeGlyph)
                        .foregroundStyle(FatlineStyle.actionInk)
                        .padding(.horizontal, FatlineStyle.castGap)
                        .frame(minWidth: FatlineStyle.badgeSize, minHeight: FatlineStyle.badgeSize)
                        .background(FatlineStyle.action, in: .capsule)
                        .accessibilityLabel("\(thread.unread) unread")
                }
            }
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.itemGap)
        .frame(minHeight: FatlineStyle.listRowHeight)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

/// Picks who to write to: one person, or a group of up to 15 others. Who's in a chat never changes, so a
/// group with someone else in it is another chat.
private struct NewChatView: View {
    let started: (String) -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var picked: [UInt64] = []
    @State private var search = ""

    private var people: [NetworkMember] {
        let others = model.members.roster().filter { $0.fid != model.ownFID }
        let text = search.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? others : others.filter { $0.username.localizedCaseInsensitiveContains(text) || $0.displayName.localizedCaseInsensitiveContains(text) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(people) { member in
                        let chosen = picked.contains(member.fid)
                        Button {
                            if chosen { picked.removeAll { $0 == member.fid } } else if picked.count < ChatCrypto.maxMembers - 1 { picked.append(member.fid) }
                        } label: {
                            HStack(spacing: FatlineStyle.avatarGap) {
                                ChatFace(fid: member.fid)
                                Text(verbatim: member.handle).font(FatlineStyle.bodyStrong)
                                Spacer()
                                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                                    .font(FatlineStyle.rowGlyph)
                                    .foregroundStyle(chosen ? FatlineStyle.mention : FatlineStyle.outline)
                            }
                            .padding(.horizontal, FatlineStyle.gutter)
                            .frame(minHeight: FatlineStyle.listRowHeight)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen ? .isSelected : [])
                        .accessibilityIdentifier("new-chat-\(member.username)")
                        TextColumnDivider()
                    }
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Members")
            .foregroundStyle(FatlineStyle.ink)
            .background(FatlineStyle.paper.ignoresSafeArea())
            .navigationTitle(picked.count > 1 ? "New group" : "New chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { if let chats = model.chats { started(chats.open(with: picked)) } }
                        .disabled(picked.isEmpty)
                        .accessibilityIdentifier("new-chat-start")
                }
            }
        }
        .task { await model.refreshMembers() }
    }
}

/// One chat: its lines as bubbles, yours on the right, and a field. Hold a line to react, reply, copy or unsend.
struct ChatView: View {
    let id: String
    /// The message to open at, lit for a moment, when a search found it.
    var start: String? = nil

    @Environment(NetworkModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""
    @State private var replying: ChatLine?
    @State private var checking = false
    @State private var showingDetails = false
    @State private var planning = false
    @State private var polling = false
    /// The line being changed, whose words the field has until it's saved or let go.
    @State private var editing: ChatLine?
    @State private var forwarding: ChatLine?
    @State private var reactingTo: ChatLine?
    @State private var lit: String?
    @State private var picking = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var viewing: ChatFile?
    @State private var recorder = VoiceRecorder()
    @State private var position = ScrollPosition(edge: .bottom)
    @FocusState private var focused: Bool

    private static let reactions = ["❤️", "😂", "👍", "😮", "😢", "🔥"]

    var body: some View {
        let chats = model.chats
        let thread = chats?.thread(id)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: FatlineStyle.castGap) {
                    Label("End-to-end encrypted", systemImage: "lock.fill")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .padding(.vertical, FatlineStyle.groupGap)
                    if let thread, let chats {
                        ForEach(Array(thread.lines.enumerated()), id: \.element.id) { index, line in
                            row(line, before: index > 0 ? thread.lines[index - 1] : nil, in: thread, chats, proxy)
                        }
                        let typing = (chats.typists[id] ?? [:]).keys.sorted()
                        if !typing.isEmpty {
                            Text(verbatim: PushNote.list(typing.map { model.handle(for: $0) }) + (typing.count == 1 ? " is typing…" : " are typing…"))
                                .font(FatlineStyle.meta)
                                .foregroundStyle(FatlineStyle.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("chat-typing")
                        }
                    }
                }
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.bottom, FatlineStyle.groupGap)
            }
            .scrollPosition($position)
            .defaultScrollAnchor(.bottom)
            // A photo's line is tall, and lays out after the chat has scrolled for it.
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .scrollDismissesKeyboard(.interactively)
            .task {
                guard let start, thread?.lines.contains(where: { $0.id == start }) == true else { return }
                try? await Task.sleep(for: .milliseconds(150))
                show(start, proxy)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let thread, let pin = thread.pin, let line = thread.lines.first(where: { $0.id == pin }) { pinned(line, proxy) }
            }
            .onChange(of: thread?.lines.count) { withAnimation(Platform.reduceMotion ? nil : .default) { position.scrollTo(edge: .bottom) } }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let thread, let chats {
                VStack(spacing: 0) {
                    warnings(thread, chats)
                    field
                }
                .background(FatlineStyle.paper)
            }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .navigationTitle(thread.map(model.chatTitle) ?? "Chat")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let verified = thread.map { thread in thread.others(chats?.you ?? 0).allSatisfy { chats?.isVerified($0) == true } } ?? false
                Button(verified ? "Verified" : "Check safety codes", systemImage: verified ? "checkmark.shield.fill" : "shield") { checking = true }
                    .accessibilityIdentifier("chat-safety")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Chat settings", systemImage: "ellipsis") { showingDetails = true }
                    .accessibilityIdentifier("chat-details")
            }
        }
        .sheet(isPresented: $showingDetails) { ChatDetailsView(id: id) }
        .sheet(isPresented: $polling) { NewPollView { question, options, many in chats?.send(poll: question, options: options, many: many, in: id) } }
        .sheet(item: $forwarding) { line in ForwardView { chats?.forward(line, to: $0) } }
        .sheet(item: $reactingTo) { line in EmojiPicker { chats?.react($0, to: line.id, in: id) } }
        .onAppear { if draft.isEmpty { draft = thread?.draft ?? "" } }
        .onDisappear { if editing == nil { chats?.keepDraft(draft, in: id) } }
        .sheet(isPresented: $planning) { NewEventView { name, at, place in chats?.send(event: name, at: at, place: place, in: id) } }
        .photosPicker(isPresented: $picking, selection: $picked, maxSelectionCount: 10, matching: .images, preferredItemEncoding: .current)
        .onChange(of: picked) { _, items in sendPhotos(items) }
        .fullScreenCover(item: $viewing) { ChatPhotoViewer(file: $0) }
        .onChange(of: draft) { _, text in if !text.isEmpty, editing == nil, focused { chats?.typing(in: id) } }
        .sheet(isPresented: $checking) { if let thread { SafetyView(people: thread.others(chats?.you ?? 0)) } }
        .onChange(of: scenePhase == .active, initial: true) { _, active in chats?.onScreen = active ? id : nil }
        .onDisappear { recorder.cancel() }
        .onDisappear { if chats?.onScreen == id { chats?.onScreen = nil } }
    }

    @ViewBuilder private func row(_ line: ChatLine, before: ChatLine?, in thread: ChatThread, _ chats: NetworkChats, _ proxy: ScrollViewProxy) -> some View {
        if line.notice {
            Text(verbatim: model.chatWords(line))
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.secondary)
                .padding(.vertical, FatlineStyle.itemGap)
        } else {
            let yours = line.fid == chats.you
            let quoted = line.reply.flatMap { id in thread.lines.first { $0.id == id } }
            VStack(alignment: yours ? .trailing : .leading, spacing: FatlineStyle.castGap) {
                if !yours, thread.members.count > 2, before?.fid != line.fid || before?.notice == true {
                    Text(verbatim: model.handle(for: line.fid))
                        .font(FatlineStyle.metaStrong)
                        .foregroundStyle(FatlineStyle.secondary)
                        .padding(.top, FatlineStyle.itemGap)
                }
                ChatBubble(text: line.unsent ? "Message unsent" : line.text, yours: yours, unsent: line.unsent,
                           quote: line.reply == nil ? nil : quoted.map { "\(model.handle(for: $0.fid)): \(model.chatWords($0))" } ?? "An earlier message",
                           line: line, you: chats.you, view: { viewing = $0 }, answer: { chats.answer(line.id, $0, in: id) }, vote: { chats.vote($0, on: line.id, in: id) })
                    .background { if lit == line.id { RoundedRectangle(cornerRadius: FatlineStyle.lobbyBubbleRadius).fill(FatlineStyle.accentText.opacity(0.4)).padding(-FatlineStyle.castGap) } }
                    .opacity(line.state == .sending ? 0.5 : 1)
                    .contextMenu { menu(line, yours: yours, chats) }
                    .onTapGesture { if let quoted { show(quoted.id, proxy) } }
                if !line.reactions.isEmpty {
                    Text(verbatim: line.reactions.sorted { $0.key < $1.key }.map(\.value).joined())
                        .font(FatlineStyle.meta)
                        .padding(.horizontal, FatlineStyle.itemGap)
                        .padding(.vertical, FatlineStyle.castGap)
                        .background(FatlineStyle.quiet, in: .capsule)
                        .accessibilityLabel(line.reactions.map { "\(model.handle(for: $0.key)) reacted \($0.value)" }.joined(separator: ", "))
                }
                let readers = chats.readers(of: line, in: thread)
                if !readers.isEmpty {
                    Text(verbatim: thread.members.count == 2 ? "Read" : "Read by \(PushNote.list(readers.map { model.handle(for: $0) }))")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                }
                if line.edited != nil { Text("Edited").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.tertiary) }
                if line.unconfirmed {
                    Text("From a device you haven’t confirmed")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                }
                if line.state == .failed {
                    Button("Not sent. Tap to try again.") { chats.retry(line.id, in: id) }
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                }
            }
            .padding(yours ? .leading : .trailing, FatlineStyle.lobbyBubbleInset)
            .frame(maxWidth: .infinity, alignment: yours ? .trailing : .leading)
            .id(line.id)
        }
    }

    @ViewBuilder private func menu(_ line: ChatLine, yours: Bool, _ chats: NetworkChats) -> some View {
        if line.state == .failed {
            Button("Try again", systemImage: "arrow.clockwise") { chats.retry(line.id, in: id) }
            Button("Delete", systemImage: "trash", role: .destructive) { chats.discard(line.id, in: id) }
        } else if !line.unsent {
            if line.state == .sent {
                ControlGroup {
                    ForEach(Self.reactions, id: \.self) { emoji in Button(emoji) { chats.react(emoji, to: line.id, in: id) } }
                }
                .controlGroupStyle(.palette)
                Button("More reactions", systemImage: "face.smiling") { reactingTo = line }
                Button("Reply", systemImage: "arrowshape.turn.up.left") {
                    replying = line
                    focused = true
                }
            }
            if !line.text.isEmpty { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = line.text } }
            if line.state == .sent {
                if line.kind == nil || line.file != nil { Button("Forward", systemImage: "arrowshape.turn.up.right") { forwarding = line } }
                let isPinned = chats.thread(id)?.pin == line.id
                Button(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin") { chats.pin(line.id, !isPinned, in: id) }
            }
            if yours, line.state == .sent, line.kind == nil || (line.kind == .photo && !line.text.isEmpty) {
                Button("Edit", systemImage: "pencil") {
                    editing = line
                    replying = nil
                    draft = line.text
                    focused = true
                }
            }
            if yours, line.state == .sent {
                Button("Unsend", systemImage: "arrow.uturn.backward", role: .destructive) { chats.unsend(line.id, in: id) }
            }
        }
    }

    @ViewBuilder private func warnings(_ thread: ChatThread, _ chats: NetworkChats) -> some View {
        ForEach(chats.holding(thread), id: \.self) { fid in
            ChatWarning(text: "\(model.handle(for: fid)) has a new device. You verified them before, so nothing goes until you check.", action: "Check") { checking = true }
        }
        if let problem = chats.problem {
            Text(problem)
                .font(FatlineStyle.meta)
                .foregroundStyle(FatlineStyle.danger)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, FatlineStyle.gutter)
                .padding(.top, FatlineStyle.itemGap)
        }
    }

    /// Goes to a line and lights it for a moment.
    private func show(_ line: String, _ proxy: ScrollViewProxy) {
        withAnimation(Platform.reduceMotion ? nil : .default) {
            proxy.scrollTo(line, anchor: .center)
            lit = line
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { if lit == line { lit = nil } }
        }
    }

    private func pinned(_ line: ChatLine, _ proxy: ScrollViewProxy) -> some View {
        Button { show(line.id, proxy) } label: {
            HStack(spacing: FatlineStyle.itemGap) {
                Image(systemName: "pin.fill").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.accentText)
                Text(verbatim: model.chatWords(line)).font(FatlineStyle.meta).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .frame(minHeight: FatlineStyle.compactButtonHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(FatlineStyle.quiet)
        .accessibilityLabel("Pinned: \(model.chatWords(line))")
        .accessibilityIdentifier("chat-pinned")
    }

    private var canSend: Bool {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text.count <= ChatWords.maxCharacters
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
            if editing != nil {
                HStack {
                    Text("Editing").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
                    Spacer()
                    Button("Don’t edit", systemImage: "xmark") { editing = nil; draft = "" }.labelStyle(.iconOnly).font(FatlineStyle.metaStrong)
                }
            }
            if let replying {
                HStack {
                    Text(verbatim: "Replying to \(model.handle(for: replying.fid)): \(model.chatWords(replying))")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Don’t reply", systemImage: "xmark") { self.replying = nil }
                        .labelStyle(.iconOnly)
                        .font(FatlineStyle.metaStrong)
                }
            }
            if recorder.recording { recordingBar } else { entry }
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.vertical, FatlineStyle.itemGap)
    }

    private var entry: some View {
        HStack(alignment: .bottom, spacing: FatlineStyle.itemGap) {
            Menu {
                Button("Photos", systemImage: "photo") { picking = true }
                Button("Poll", systemImage: "chart.bar") { polling = true }
                Button("Event", systemImage: "calendar.badge.plus") { planning = true }
            } label: {
                Image(systemName: "plus")
                    .font(FatlineStyle.bodyStrong)
                    .frame(width: FatlineStyle.compactButtonHeight, height: FatlineStyle.compactButtonHeight)
                    .background(FatlineStyle.quiet, in: .circle)
            }
            .accessibilityLabel("Add")
            .accessibilityIdentifier("chat-add")
            TextField("Message", text: $draft, axis: .vertical)
                .font(FatlineStyle.body)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.horizontal, FatlineStyle.groupGap)
                .padding(.vertical, FatlineStyle.itemGap)
                .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.lobbyBubbleRadius, style: .continuous))
                .accessibilityIdentifier("chat-field")
            sendButton
        }
    }

    /// Send, or with nothing typed, the microphone.
    private var sendButton: some View {
        let speaks: Bool = draft.isEmpty
        return Button { if speaks { record() } else { send() } } label: {
            Image(systemName: speaks ? "mic.fill" : "arrow.up")
                .font(FatlineStyle.bodyStrong)
                .foregroundStyle(FatlineStyle.actionInk)
                .frame(width: FatlineStyle.compactButtonHeight, height: FatlineStyle.compactButtonHeight)
                .background(FatlineStyle.action, in: .circle)
        }
        .buttonStyle(.plain)
        .contextMenu { if canSend, editing == nil { Button("Send without notifying", systemImage: "bell.slash") { send(silent: true) } } }
        .disabled(!canSend && !speaks)
        .opacity(canSend || speaks ? 1 : 0.4)
        .accessibilityLabel(speaks ? "Record a voice message" : "Send")
        .accessibilityIdentifier(speaks ? "chat-record" : "chat-send")
    }

    private var recordingBar: some View {
        HStack(spacing: FatlineStyle.groupGap) {
            Button("Discard", systemImage: "trash") { recorder.cancel() }
                .labelStyle(.iconOnly)
                .foregroundStyle(FatlineStyle.danger)
                .frame(minWidth: FatlineStyle.buttonHitHeight, minHeight: FatlineStyle.buttonHitHeight)
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Label(VoiceRecorder.clock(recorder.seconds), systemImage: "waveform")
                    .font(FatlineStyle.body.monospacedDigit())
                    .onChange(of: recorder.seconds >= ChatFile.maxSeconds) { _, full in if full { sendVoice() } }
            }
            Spacer()
            Button("Send", systemImage: "arrow.up", action: sendVoice)
                .labelStyle(.iconOnly)
                .font(FatlineStyle.bodyStrong)
                .foregroundStyle(FatlineStyle.actionInk)
                .frame(width: FatlineStyle.compactButtonHeight, height: FatlineStyle.compactButtonHeight)
                .background(FatlineStyle.action, in: .circle)
                .accessibilityIdentifier("chat-send-voice")
        }
    }

    private func record() {
        Platform.haptic(.tap)
        focused = false
        Task { await recorder.start() }
    }

    private func sendVoice() {
        guard let (data, seconds) = recorder.finish() else { return }
        model.chats?.send(voice: data, seconds: seconds, in: id, reply: replying?.id)
        replying = nil
    }

    /// What's typed goes as the first photo's caption.
    private func sendPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        picked = []
        let caption = draft, reply = replying?.id
        draft = ""
        replying = nil
        Task {
            for (index, item) in items.enumerated() {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let photo = await Task.detached(operation: { NetworkImage(data: data) }).value else { continue }
                model.chats?.send(photo: photo, caption: index == 0 ? caption : "", in: id, reply: index == 0 ? reply : nil)
            }
        }
    }

    private func send(silent: Bool = false) {
        guard canSend else { return }
        Platform.haptic(.tap)
        if let editing {
            if draft != editing.text { model.chats?.edit(editing.id, to: draft, in: id) }
            self.editing = nil
            draft = ""
            return
        }
        model.chats?.say(draft, in: id, reply: replying?.id, silent: silent)
        draft = ""
        replying = nil
    }
}

private struct ChatBubble: View {
    let text: String
    let yours: Bool
    let unsent: Bool
    let quote: String?
    let line: ChatLine
    let you: UInt64
    let view: (ChatFile) -> Void
    let answer: (String) -> Void
    let vote: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
            if let quote {
                Text(verbatim: quote)
                    .font(FatlineStyle.meta)
                    .lineLimit(2)
                    .opacity(0.8)
                    .padding(.leading, FatlineStyle.itemGap)
                    .overlay(alignment: .leading) { Capsule().frame(width: FatlineStyle.threadLineWidth).opacity(0.5) }
            }
            if let file = line.file {
                if line.kind == .voice { ChatVoice(file: file) } else { ChatPhoto(file: file, view: view) }
            }
            if line.kind == .event { ChatEvent(line: line, you: you, yours: yours, answer: answer) } else if line.kind == .poll {
                ChatPoll(line: line, you: you, vote: vote)
            } else if !text.isEmpty {
                Text(ChatText.shown(text))
                    .tint(yours ? FatlineStyle.actionInk : FatlineStyle.accentText)
                    .font(FatlineStyle.post)
                    .italic(unsent)
                    .opacity(unsent ? 0.6 : 1)
                    .lineSpacing(FatlineStyle.bodyLineSpacing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(yours ? FatlineStyle.actionInk : FatlineStyle.ink)
        .padding(.horizontal, FatlineStyle.groupGap)
        .padding(.vertical, FatlineStyle.itemGap)
        .background(yours ? FatlineStyle.action : FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.lobbyBubbleRadius, style: .continuous))
        .contentShape(.rect)
    }
}

/// Comparing safety codes, one person at a time. Matching codes mean nobody between you has a device in the chat.
private struct SafetyView: View {
    let people: [UInt64]

    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FatlineStyle.sectionGap) {
                    Text("Compare each code with the one on their phone, in person or on a call you trust. If they match, nobody has slipped a device in between the two of you. If they don’t, don’t send anything private, and tell them.")
                        .font(FatlineStyle.body)
                        .lineSpacing(FatlineStyle.bodyLineSpacing)
                    ForEach(people, id: \.self) { SafetyCodeCard(fid: $0) }
                }
                .padding(FatlineStyle.gutter)
            }
            .foregroundStyle(FatlineStyle.ink)
            .background(FatlineStyle.paper.ignoresSafeArea())
            .navigationTitle("Safety codes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct SafetyCodeCard: View {
    let fid: UInt64

    @Environment(NetworkModel.self) private var model
    @State private var code: NetworkChats.SafetyCode?
    @State private var problem: String?
    @State private var scanning = false
    @State private var mismatch = false

    var body: some View {
        let verified = model.chats?.isVerified(fid) == true
        VStack(alignment: .leading, spacing: FatlineStyle.groupGap) {
            HStack {
                ChatFace(fid: fid, size: FatlineStyle.activityAvatarSize)
                Text(verbatim: model.handle(for: fid)).font(FatlineStyle.bodyStrong)
                Spacer()
                if verified { Label("Verified", systemImage: "checkmark.shield.fill").font(FatlineStyle.metaStrong).foregroundStyle(FatlineStyle.mention) }
            }
            if let code {
                let groups = code.digits.split(separator: " ").map(String.init)
                Grid(horizontalSpacing: FatlineStyle.gutter, verticalSpacing: FatlineStyle.itemGap) {
                    ForEach(0..<3, id: \.self) { row in
                        GridRow { ForEach(0..<4, id: \.self) { Text(verbatim: groups[row * 4 + $0]) } }
                    }
                }
                .font(.body.monospacedDigit())
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("safety-code")
                SafetyQRView(digits: code.digits)
                if !verified, SafetyQR.canScan {
                    Button("Scan their code", systemImage: "qrcode.viewfinder") { scanning = true }
                        .font(FatlineStyle.bodyStrong)
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .sheet(isPresented: $scanning) {
                            SafetyScanner(digits: code.digits) { same in
                                scanning = false
                                Platform.haptic(same ? .done : .problem)
                                if same { model.chats?.verify(fid, code) } else { mismatch = true }
                            }
                            .ignoresSafeArea()
                        }
                }
                if mismatch {
                    Text("Those codes don’t match. First check you’ve both opened this screen for each other, then don’t send anything private until they do.")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                }
                if verified {
                    Button("They don’t match any more", role: .destructive) { model.chats?.unverify(fid) }
                        .font(FatlineStyle.meta)
                } else {
                    Button("The codes match") { model.chats?.verify(fid, code) }
                        .font(FatlineStyle.bodyStrong)
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .accessibilityIdentifier("safety-verify")
                    if model.chats?.kept.trust.waiting(fid).isEmpty == false {
                        Button("Accept the new device without checking") { model.chats?.accept(fid) }
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                    }
                }
            } else {
                Text(problem ?? "Loading…")
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
            }
        }
        .padding(FatlineStyle.gutter)
        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
        .task {
            do {
                code = try await model.chats?.safetyCode(with: fid)
                if code == nil { problem = "They haven’t opened a version of the app with chats yet." }
            } catch { problem = error.localizedDescription }
        }
    }
}
