import CryptoKit
import Foundation
import Observation

/// One message in a chat, opened. Kept on this device alone: the network has only the sealed one, for 30 days.
struct ChatLine: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable { case sent, sending, failed }

    let id: String
    let fid: UInt64
    let time: Int64
    var text: String
    var reply: String? = nil
    /// One emoji a person.
    var reactions: [UInt64: String] = [:]
    var unsent = false
    var state = State.sent
    /// Came from a device you haven't accepted (`ChatTrust.waiting`), so it may not be who it says.
    var unconfirmed = false
    /// The app's own words, such as that someone has a new device. Nobody sent it.
    var notice = false
    /// What it is, when it isn't text. Optional, like the rest here, so lines kept before them still read.
    var kind: ChatWords.Kind? = nil
    var file: ChatFile? = nil
    var at: Int64? = nil
    var place: String? = nil
    /// Each person's answer to an event: yes, maybe or no.
    var rsvps: [UInt64: String]? = nil
    /// When it goes from this device, in Unix seconds.
    var expires: Int64? = nil
    var ttl: Int64? = nil
    /// A poll's choices, whether more than one can be picked, and what each person picked.
    var options: [String]? = nil
    var many: Bool? = nil
    var votes: [UInt64: [Int]]? = nil
    /// When its author last changed its words, in Unix seconds.
    var edited: Int64? = nil
    /// Sent without a notification.
    var silent: Bool? = nil

    /// The message it was sent as, to send it again.
    var words: ChatWords { ChatWords(kind: kind ?? .text, text: text, target: reply, file: file, at: at, place: place, ttl: ttl, options: options, many: many) }
}

struct ChatThread: Codable, Equatable, Identifiable, Sendable {
    /// The most lines kept in one chat.
    static let most = 2_000

    let id: String
    let members: [UInt64]
    var lines: [ChatLine] = []
    /// How many of its lines came since it was last on screen.
    var unread = 0
    /// A group's name and picture, and when they were last set: the newest wins, whatever order they come in.
    var name: String? = nil
    var picture: Data? = nil
    var named: Int64? = nil
    /// How long its messages last, in seconds, nil or 0 for as long as you keep them, and when that was set.
    var timer: Int64? = nil
    var timed: Int64? = nil
    /// The time of the newest line each person said they'd read.
    var seen: [UInt64: Int64]? = nil
    /// The newest line you've told them you read.
    var told: String? = nil
    /// The message pinned for everyone, and when that was set.
    var pin: String? = nil
    var pinned: Int64? = nil
    /// Kept at the top of your list, and what you'd typed and not sent. Yours alone.
    var top: Bool? = nil
    var draft: String? = nil

    var ttl: Int64? { timer.flatMap { $0 > 0 ? $0 : nil } }
    var newest: ChatLine? { lines.last }
    func others(_ you: UInt64) -> [UInt64] { members.filter { $0 != you } }
}

/// What a device keeps of one network's chats.
struct KeptChats: Codable, Equatable, Sendable {
    var cursor: Int64 = 0
    var threads: [ChatThread] = []
    var trust = ChatTrust()
}

/// Where chats are kept: a file iOS encrypts while the phone is locked, out of backups, and this device's chat
/// keys in the Keychain, which never leave it.
struct ChatStore: Sendable {
    let file: URL
    private let keychain: KeychainValue<[ChatKey]>
    private let backup: KeychainValue<Data>

    /// Sealed photos and voice messages, as they came: the keys are in the lines, so a deleted line's file opens for nobody.
    var files: URL { file.deletingPathExtension().appendingPathExtension("files") }

    func sealedFile(_ hash: String) -> Data? { try? Data(contentsOf: files.appending(path: hash)) }

    func save(_ sealed: Data, hash: String) throws {
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try sealed.write(to: files.appending(path: hash), options: [.atomic, .completeFileProtection])
        var folder = files
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
    }

    /// Deletes every file but these.
    func keepFiles(_ hashes: Set<String>) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: files.path())) ?? [] where !hashes.contains(name) {
            try? FileManager.default.removeItem(at: files.appending(path: name))
        }
    }

    /// The recovery code's bytes, while backups are on (`ChatBackup`).
    var backupCode: Data? { try? backup.load() }
    func saveBackupCode(_ code: Data?) throws { if let code { try backup.save(code) } else { try backup.remove() } }

    private static var folder: URL { URL.applicationSupportDirectory.appending(path: "Chats\(DevProfile.suffix)", directoryHint: .isDirectory) }
    private static func name(_ host: String) -> String { String(ChatCrypto.sha256(Data(host.utf8)).hex.dropFirst(2).prefix(32)) }

    /// The keys belong to the account and its network key, so an account made again starts with none of the old one's.
    init(membership: NetworkMembership) {
        file = Self.folder.appending(path: "\(Self.name(membership.host)).json")
        keychain = KeychainValue(account: "chat-keys-\(membership.host)")
        backup = KeychainValue(account: "chat-backup-\(membership.host)")
    }

    /// For tests: a file and Keychain entry of their own.
    init(file: URL, account: String) {
        self.file = file
        keychain = KeychainValue(account: account)
        backup = KeychainValue(account: "\(account)-backup")
    }

    private struct Kept: Codable {
        let fid: UInt64
        let signIn: Data
        let chats: KeptChats
    }

    var exists: Bool { FileManager.default.fileExists(atPath: file.path()) }

    func load(_ membership: NetworkMembership) -> KeptChats? {
        guard let data = try? Data(contentsOf: file), let kept = try? JSONDecoder().decode(Kept.self, from: data),
              kept.fid == membership.fid, kept.signIn == ChatCrypto.sha256(membership.signInKey) else { return nil }
        return kept.chats
    }

    func save(_ chats: KeptChats, _ membership: NetworkMembership) throws {
        let data = try JSONEncoder().encode(Kept(fid: membership.fid, signIn: ChatCrypto.sha256(membership.signInKey), chats: chats))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        var file = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    func keys() throws -> [ChatKey] { try keychain.load() ?? [] }
    func save(_ keys: [ChatKey]) throws { try keychain.save(keys) }

    static func forget(_ host: String) {
        try? FileManager.default.removeItem(at: folder.appending(path: "\(name(host)).json"))
        try? FileManager.default.removeItem(at: folder.appending(path: "\(name(host)).files"))
        try? KeychainValue<[ChatKey]>(account: "chat-keys-\(host)").remove()
        try? KeychainValue<Data>(account: "chat-backup-\(host)").remove()
    }

    /// Everything, for "forget everything". Keys with no file are removed with their network (`forget`).
    static func forgetAll() {
        try? FileManager.default.removeItem(at: folder)
    }
}

/// One network's chats on this device (docs/NETWORK.md, Chats): reads what was sealed for it, opens and keeps
/// it, and seals what you send for every device of everyone in the chat.
@MainActor @Observable
final class NetworkChats {
    typealias Call = (@Sendable (NetworkClient) async throws -> Void) async throws -> Void

    /// Set only here and in tests.
    var kept: KeptChats
    /// Said when a chat couldn't be read or sent, until the next time it can.
    private(set) var problem: String?
    /// The chat on screen, whose new lines are read as they come.
    var onScreen: String? { didSet { if let onScreen { read(onScreen) } } }

    /// Who's typing in each chat, and until when.
    private(set) var typists: [String: [UInt64: Int64]] = [:]
    /// Files that came in this launch, so what shows them draws again.
    private(set) var arrived = 0

    let membership: NetworkMembership
    @ObservationIgnored let store: ChatStore
    @ObservationIgnored let call: Call
    @ObservationIgnored let now: @Sendable () -> Int64
    /// What you let others know. Read each time, so a change in Settings counts at once.
    @ObservationIgnored var tells: @MainActor () -> ChatTells = { .saved }
    @ObservationIgnored private var typed: (chat: String, at: Int64)?
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored var backedUp: (at: Int64, chats: KeptChats)?
    @ObservationIgnored private var keys: [ChatKey] = []
    @ObservationIgnored private var published: Data?
    @ObservationIgnored private var reading = false
    @ObservationIgnored private var readAgain = false
    /// The last send, so each waits for the one before it and lines arrive in the order they were said.
    @ObservationIgnored private var sends: Task<Void, Never>?

    init(membership: NetworkMembership, store: ChatStore, now: @escaping @Sendable () -> Int64 = { Int64(Date.now.timeIntervalSince1970) }, call: @escaping Call) {
        self.membership = membership
        self.store = store
        self.now = now
        self.call = call
        var kept = store.load(membership) ?? KeptChats()
        // A line still going when the app quit didn't get an answer.
        for thread in kept.threads.indices {
            for line in kept.threads[thread].lines.indices where kept.threads[thread].lines[line].state == .sending {
                kept.threads[thread].lines[line].state = .failed
            }
        }
        self.kept = kept
        tidy()
    }

    var you: UInt64 { membership.fid }
    /// Chats with anything in them, the newest first.
    var threads: [ChatThread] { kept.threads.filter { !$0.lines.isEmpty }.sorted { ($0.top == true ? 1 : 0, $0.newest?.time ?? 0) > ($1.top == true ? 1 : 0, $1.newest?.time ?? 0) } }
    var unread: Int { kept.threads.reduce(0) { $0 + $1.unread } }

    func isFor(_ other: NetworkMembership) -> Bool {
        membership.host == other.host && membership.fid == other.fid && membership.key == other.key && membership.signInKey == other.signInKey
    }

    func thread(_ id: String) -> ChatThread? { kept.threads.first { $0.id == id } }

    /// The chat between you and `others`, made here if there isn't one. The network hears of it with its first message.
    func open(with others: [UInt64]) -> String {
        let members = Set(others + [you]).sorted()
        let id = ChatCrypto.chatID(host: membership.host, members: members)
        if thread(id) == nil { kept.threads.append(ChatThread(id: id, members: members)) }
        return id
    }

    // MARK: Reading

    /// Tells the network this device's key, when it's new, and reads what's come. Asked again during a read, it
    /// reads once more after it.
    func refresh() async {
        guard !reading else { readAgain = true; return }
        reading = true
        defer { reading = false }
        repeat {
            readAgain = false
            tidy()
            do {
                try await publishKey()
                try await read()
                await fetchFiles()
                await backUpIfDue()
                if problem != nil { problem = nil }
            } catch is CancellationError {
                return
            } catch {
                problem = error.localizedDescription
            }
        } while readAgain && !Task.isCancelled
    }

    private var networkKey: String {
        get throws { try membership.signingKey.publicKey.rawRepresentation.hex }
    }

    private func publishKey() async throws {
        let time = now()
        if keys.isEmpty { keys = try store.keys() }
        let (rotated, isNew) = try ChatKey.rotated(keys, now: time)
        // Kept before the network hears of it: a key it knew and this device lost would lose messages.
        if isNew || rotated.count != keys.count { try store.save(rotated) }
        keys = rotated
        guard let newest = keys.first, published != newest.publicKey else { return }
        try await call { try await $0.setChatKey(newest, now: time) }
        published = newest.publicKey
    }

    private func read() async throws {
        while true {
            let after = kept.cursor
            let page = Box<NetworkClient.ChatPage>()
            try await call { page.value = try await $0.chatMessages(after: after) }
            guard let page = page.value, !page.messages.isEmpty else { return }
            // Someone's devices all together, before one of their messages names one alone as their first.
            let strangers = Set(page.messages.map(\.fid)).filter { kept.trust.people[$0] == nil }
            if !strangers.isEmpty { _ = try await devices(of: Array(strangers.prefix(ChatCrypto.maxMembers))) }
            for message in page.messages where message.seq > after { take(message) }
            kept.cursor = max(after, page.messages.map(\.seq).max() ?? after)
            save()
            guard page.more, kept.cursor > after else { return }
        }
    }

    /// Opens one message into its chat. One that doesn't check out is dropped: anything shown for it would be
    /// the network's word, and these are the one place that isn't enough.
    private func take(_ message: SealedChatMessage) {
        guard let key = try? networkKey,
              let words = try? ChatCrypto.open(message, host: membership.host, fid: you, key: key, keys: keys) else { return }
        _ = open(with: message.members)
        guard let index = kept.threads.firstIndex(where: { $0.id == message.chat }) else { return }
        saw([message.sender.deviceKey], of: message.fid)
        let trusted = kept.trust.trusts(message.sender.deviceKey, of: message.fid)
        switch words.kind {
        case .text, .photo, .voice, .event, .poll:
            // Yours, sent from here: the network has it.
            if let line = kept.threads[index].lines.firstIndex(where: { $0.id == message.id && $0.fid == message.fid }) {
                kept.threads[index].lines[line].state = .sent
                return
            }
            guard !kept.threads[index].lines.contains(where: { $0.id == message.id }) else { return }
            let expires = words.ttl.flatMap { $0 > 0 ? message.time + $0 : nil }
            guard expires.map({ $0 > now() }) ?? true else { return }
            add(ChatLine(id: message.id, fid: message.fid, time: message.time, text: words.text, reply: words.target, unconfirmed: !trusted,
                         kind: words.kind == .text ? nil : words.kind, file: words.file, at: words.at, place: words.place, expires: expires, ttl: words.ttl, options: words.options, many: words.many), to: index)
            typists[message.chat]?[message.fid] = nil
            if message.fid != you {
                if onScreen == message.chat { tellRead(message.chat) } else { kept.threads[index].unread += 1 }
            }
        case .reaction, .unsend, .rsvp, .vote, .edit, .read, .group, .timer, .pin:
            // From a device that may not be theirs, a change to what they said before is worth nothing.
            guard trusted else { return }
            apply(words, from: message.fid, to: index, time: message.time)
        }
    }

    private func apply(_ words: ChatWords, from fid: UInt64, to index: Int, time: Int64) {
        switch words.kind {
        case .group:
            guard kept.threads[index].members.count > 2, time >= kept.threads[index].named ?? 0 else { return }
            let renamed = words.text != kept.threads[index].name ?? ""
            kept.threads[index].name = words.text.isEmpty ? nil : words.text
            kept.threads[index].picture = words.picture
            kept.threads[index].named = time
            note(!renamed ? "changed the group’s picture" : words.text.isEmpty ? "took the group’s name off" : "named the group “\(words.text)”", by: fid, at: time, to: index)
            return
        case .timer:
            guard time >= kept.threads[index].timed ?? 0 else { return }
            kept.threads[index].timer = words.ttl
            kept.threads[index].timed = time
            note(ChatTimer.said(words.ttl ?? 0), by: fid, at: time, to: index)
            return
        case .pin:
            guard time >= kept.threads[index].pinned ?? 0, kept.threads[index].lines.contains(where: { $0.id == words.target && !$0.notice && !$0.unsent }) else { return }
            kept.threads[index].pin = words.text == "on" ? words.target : nil
            kept.threads[index].pinned = time
            note(words.text == "on" ? "pinned a message" : "unpinned a message", by: fid, at: time, to: index)
            return
        default: break
        }
        guard let line = kept.threads[index].lines.firstIndex(where: { $0.id == words.target && !$0.notice }) else { return }
        if words.kind == .read {
            let read = kept.threads[index].lines[line].time
            if fid != you { kept.threads[index].seen = (kept.threads[index].seen ?? [:]).merging([fid: read]) { max($0, $1) } }
        } else if words.kind == .vote {
            guard let options = kept.threads[index].lines[line].options, let picks = words.picks, picks.allSatisfy(options.indices.contains),
                  picks.count <= 1 || kept.threads[index].lines[line].many == true else { return }
            var votes = kept.threads[index].lines[line].votes ?? [:]
            votes[fid] = picks.isEmpty ? nil : picks
            kept.threads[index].lines[line].votes = votes
        } else if words.kind == .edit {
            // Its author's alone, and only words: a poll's choices or an event's time stay as people answered them.
            let now = kept.threads[index].lines[line]
            guard now.fid == fid, !now.unsent, now.kind == nil || now.kind == .photo, time >= now.edited ?? 0 else { return }
            kept.threads[index].lines[line].text = words.text
            kept.threads[index].lines[line].edited = time
        } else if words.kind == .rsvp {
            guard kept.threads[index].lines[line].kind == .event else { return }
            kept.threads[index].lines[line].rsvps = (kept.threads[index].lines[line].rsvps ?? [:]).merging([fid: words.text]) { $1 }
            if fid == you { ChatReminders.set(for: kept.threads[index].lines[line], answer: words.text, host: membership.host) }
        } else if words.kind == .reaction {
            kept.threads[index].lines[line].reactions[fid] = words.text.isEmpty ? nil : words.text
        } else if kept.threads[index].lines[line].fid == fid {
            kept.threads[index].lines[line].unsent = true
            kept.threads[index].lines[line].text = ""
            kept.threads[index].lines[line].reactions = [:]
            kept.threads[index].lines[line].file = nil
            kept.threads[index].lines[line].rsvps = nil
            kept.threads[index].lines[line].options = nil
            kept.threads[index].lines[line].votes = nil
            kept.threads[index].lines[line].edited = nil
            if kept.threads[index].pin == words.target { kept.threads[index].pin = nil }
            if kept.threads[index].lines[line].kind == .event { ChatReminders.remove(kept.threads[index].lines[line].id) }
            kept.threads[index].lines[line].kind = nil
            sweepFiles()
        }
    }

    private func note(_ text: String, by fid: UInt64, at time: Int64, to index: Int) {
        add(ChatLine(id: "notice-\(UUID().uuidString)", fid: fid, time: time, text: text, notice: true), to: index)
    }

    /// Takes out lines past their time, here and on a tick while the app is open.
    func tidy() {
        let time = now()
        typists = typists.mapValues { $0.filter { $0.value > time } }.filter { !$0.value.isEmpty }
        guard kept.threads.contains(where: { $0.lines.contains { ($0.expires ?? .max) <= time } }) else { return }
        for index in kept.threads.indices {
            for line in kept.threads[index].lines where (line.expires ?? .max) <= time && line.kind == .event { ChatReminders.remove(line.id) }
            kept.threads[index].lines.removeAll { ($0.expires ?? .max) <= time }
            kept.threads[index].unread = min(kept.threads[index].unread, kept.threads[index].lines.count)
        }
        save()
        sweepFiles()
    }

    private func add(_ line: ChatLine, to index: Int) {
        kept.threads[index].lines.append(line)
        if kept.threads[index].lines.count > ChatThread.most { kept.threads[index].lines.removeFirst(kept.threads[index].lines.count - ChatThread.most) }
    }

    private func read(_ id: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == id }), kept.threads[index].unread > 0 else { return }
        kept.threads[index].unread = 0
        save()
        tellRead(id)
    }

    /// Tells a chat you've read to its newest line, if you let people know.
    private func tellRead(_ id: String) {
        guard tells().reads, let index = kept.threads.firstIndex(where: { $0.id == id }),
              let newest = kept.threads[index].lines.last(where: { $0.fid != you && !$0.notice && !$0.unsent }), kept.threads[index].told != newest.id else { return }
        kept.threads[index].told = newest.id
        queue(ChatWords(kind: .read, target: newest.id), id: Self.newID(), chat: id)
    }

    /// Your lines' readers, for the newest line of yours each has read. Nothing unless you let people know too.
    func readers(of line: ChatLine, in thread: ChatThread) -> [UInt64] {
        guard tells().reads, line.fid == you, let seen = thread.seen else { return [] }
        let next = thread.lines.filter { $0.fid == you && !$0.notice && $0.time >= line.time }.drop { $0.id != line.id }.dropFirst().first
        return thread.others(you).filter { fid in seen[fid].map { $0 >= line.time && $0 < next?.time ?? .max } ?? false }
    }

    // MARK: Typing

    /// What the live socket said besides "new": `typing <chat> <member>`.
    func hear(_ words: String) {
        let parts = words.split(separator: " ")
        guard parts.count == 3, parts[0] == "typing", let fid = UInt64(parts[2]), fid != you, let thread = thread(String(parts[1])), thread.members.contains(fid) else { return }
        typists[thread.id, default: [:]][fid] = now() + 6
        Task {
            try? await Task.sleep(for: .seconds(6.5))
            tidy()
        }
    }

    /// You're typing, said at most every four seconds, if you let people know.
    func typing(in chat: String) {
        let time = now()
        guard tells().typing, thread(chat)?.lines.isEmpty == false, typed.map({ $0.chat != chat || time - $0.at >= 4 }) ?? true else { return }
        typed = (chat, time)
        Task { try? await call { try await $0.typingInChat(chat) } }
    }

    // MARK: Files

    /// A line's or message's file, opened, once it's here.
    func opened(_ file: ChatFile) -> Data? {
        store.sealedFile(file.hash).flatMap { try? ChatCrypto.openFile($0, file) }
    }

    /// Gets the files of lines that came without theirs, newest first: the network has them only a while.
    private func fetchFiles() async {
        let time = now()
        let wanted = kept.threads.flatMap(\.lines).filter { $0.time > time - 30 * 86_400 }.sorted { $0.time > $1.time }.compactMap(\.file)
            .filter { !$0.id.isEmpty && !fetching.contains($0.hash) && store.sealedFile($0.hash) == nil }
        for file in wanted {
            guard !Task.isCancelled else { return }
            // One that's gone or isn't what its message says isn't asked for again this launch.
            fetching.insert(file.hash)
            let sealed = Box<Data>()
            do { try await call { sealed.value = try await $0.chatFile(file.id) } } catch {
                if case NetworkError.server(status: 404, _) = error { continue }
                fetching.remove(file.hash)
                continue
            }
            guard let data = sealed.value, (try? ChatCrypto.openFile(data, file)) != nil else { continue }
            try? store.save(data, hash: file.hash)
            arrived += 1
        }
    }

    private func sweepFiles() {
        store.keepFiles(Set(kept.threads.flatMap { $0.lines.compactMap(\.file?.hash) }))
    }

    func save() {
        do { try store.save(kept, membership) } catch { problem = "Couldn’t save your chats on this iPhone." }
    }

    // MARK: Who's who

    /// These members' devices, those whose signatures check out, once `trust` has seen them.
    private func devices(of fids: [UInt64]) async throws -> [UInt64: [ChatDevice]] {
        let answer = Box<[UInt64: [ChatDevice]]>()
        try await call { answer.value = try await $0.chatDevices(fids) }
        var genuine: [UInt64: [ChatDevice]] = [:]
        for fid in fids {
            genuine[fid] = (answer.value?[fid] ?? []).filter { ChatCrypto.isGenuine($0, host: membership.host, fid: fid) }
            saw(Set(genuine[fid]!.map(\.deviceKey)), of: fid)
        }
        return genuine
    }

    private func saw(_ devices: Set<String>, of fid: UInt64) {
        guard let own = try? ownDevice, kept.trust.saw(devices, of: fid, you: you, ownDevice: own), fid != you else { return }
        // Said in every chat they're in, by the app.
        for index in kept.threads.indices where kept.threads[index].members.contains(fid) {
            add(ChatLine(id: "notice-\(UUID().uuidString)", fid: fid, time: now(), text: "", notice: true), to: index)
        }
    }

    /// This device's own device key, or its network key for an older member without one.
    private var ownDevice: String {
        get throws {
            if let signer = membership.ownSigner { return try signer.publicKey.hex }
            return try networkKey
        }
    }

    /// The people in a chat whose new devices hold it up, until you accept them: someone you verified.
    func holding(_ thread: ChatThread) -> [UInt64] { thread.others(you).filter { !kept.trust.waiting($0).isEmpty } }
    /// Devices that signed in as you, which nothing is sealed for until you say they're yours.
    var yourNewDevices: Int { kept.trust.waiting(you).count }
    func isVerified(_ fid: UInt64) -> Bool { kept.trust.isVerified(fid) }

    func accept(_ fid: UInt64) {
        kept.trust.accept(fid, you: you)
        save()
    }

    /// You compared `code` with them and it matched: the devices it covers are theirs, and no others are, not
    /// even ones trusted before. A network could have left a device out of the code to bring it back after.
    func verify(_ fid: UInt64, _ code: SafetyCode) {
        kept.trust.people[fid] = ChatTrust.Person(devices: code.theirs, verified: true)
        save()
    }

    func unverify(_ fid: UInt64) {
        kept.trust.people[fid]?.verified = false
        save()
    }

    struct SafetyCode: Equatable, Sendable {
        let digits: String
        /// The device keys of theirs it covers.
        let theirs: Set<String>
    }

    /// The code you and `fid` compare, from both your devices as the network lists them now, without any of
    /// yours you haven't accepted: they'd see it, so the codes differ, as they should. Nil when either has none
    /// that can read chats.
    func safetyCode(with fid: UInt64) async throws -> SafetyCode? {
        try await publishKey()
        let listed = try await devices(of: [you, fid])
        save()
        let yours = Set(listed[you, default: []].map(\.deviceKey)).filter { kept.trust.trusts($0, of: you) }, theirs = Set(listed[fid, default: []].map(\.deviceKey))
        guard !yours.isEmpty, !theirs.isEmpty else { return nil }
        return SafetyCode(digits: ChatCrypto.safetyCode(host: membership.host, (you, yours), (fid, theirs)), theirs: theirs)
    }

    // MARK: Sending

    func say(_ text: String, in chat: String, reply: String? = nil, silent: Bool = false) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ChatWords(text: text, target: reply).isSound else { return }
        say(ChatLine(id: Self.newID(), fid: you, time: now(), text: text, reply: reply, state: .sending, silent: silent ? true : nil), in: chat)
    }

    func send(poll question: String, options: [String], many: Bool, in chat: String) {
        let trimmed = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let line = ChatLine(id: Self.newID(), fid: you, time: now(), text: question.trimmingCharacters(in: .whitespacesAndNewlines), state: .sending,
                            kind: .poll, options: trimmed, many: many ? true : nil)
        guard line.words.isSound else { return }
        say(line, in: chat)
    }

    /// Picks a choice, or takes it back if it's yours already. In a poll for one, it replaces what you had.
    func vote(_ option: Int, on poll: String, in chat: String) {
        guard let line = thread(chat)?.lines.first(where: { $0.id == poll }) else { return }
        let mine = Set(line.votes?[you] ?? [])
        let picks = mine.contains(option) ? mine.subtracting([option]) : line.many == true ? mine.union([option]) : [option]
        change(ChatWords(kind: .vote, target: poll, picks: picks.sorted()), in: chat)
    }

    func edit(_ line: String, to text: String, in chat: String) {
        change(ChatWords(kind: .edit, text: text.trimmingCharacters(in: .whitespacesAndNewlines), target: line), in: chat)
    }

    func pin(_ line: String, _ on: Bool, in chat: String) { change(ChatWords(kind: .pin, text: on ? "on" : "off", target: line), in: chat) }

    /// Says a line again in another chat, as yours: who said it first stays in the chat it came from. A file is
    /// sealed afresh, so nobody can tell from the network that the two are one.
    func forward(_ line: ChatLine, to chat: String) {
        if let file = line.file, let kind = line.kind, let data = opened(file) {
            attach(data, type: file.type, width: file.width, height: file.height, seconds: file.seconds, text: line.text, kind: kind, in: chat, reply: nil)
        } else if line.kind == nil { say(line.text, in: chat) }
    }

    /// Keeps a chat at the top of your list, or stops.
    func keepOnTop(_ chat: String, _ on: Bool) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        kept.threads[index].top = on ? true : nil
        save()
    }

    func keepDraft(_ text: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }), kept.threads[index].draft ?? "" != text else { return }
        kept.threads[index].draft = text.isEmpty ? nil : text
        save()
    }

    /// Lines with every word of `text` in them, newest first. It looks only on this iPhone: nothing else could.
    func search(_ text: String) -> [(thread: ChatThread, line: ChatLine)] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        let found = kept.threads.flatMap { thread in
            thread.lines.filter { line in !line.notice && !line.unsent && words.allSatisfy { (line.text + " " + (line.options ?? []).joined(separator: " ")).localizedStandardContains($0) } }
                .map { (thread, $0) }
        }
        return Array(found.sorted { $0.1.time > $1.1.time }.prefix(100)).map { (thread: $0.0, line: $0.1) }
    }

    /// Shows a line of yours at once, with its chat's time limit, and sends it.
    private func say(_ line: ChatLine, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        var line = line
        line.ttl = kept.threads[index].ttl
        line.expires = line.ttl.map { line.time + $0 }
        add(line, to: index)
        typed = nil
        save()
        queue(line.words, id: line.id, chat: chat)
    }

    func send(photo: NetworkImage, caption: String = "", in chat: String, reply: String? = nil) {
        let caption = String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ChatWords.maxCharacters))
        attach(photo.data, type: photo.type, width: photo.thumbnail.width, height: photo.thumbnail.height, text: caption, kind: .photo, in: chat, reply: reply)
    }

    func send(voice: Data, seconds: Double, in chat: String, reply: String? = nil) {
        guard seconds > 0 else { return }
        attach(voice, type: ChatFile.voice, seconds: min(seconds, ChatFile.maxSeconds), kind: .voice, in: chat, reply: reply)
    }

    private func attach(_ data: Data, type: String, width: Int? = nil, height: Int? = nil, seconds: Double? = nil, text: String = "",
                        kind: ChatWords.Kind, in chat: String, reply: String?) {
        do {
            let (file, sealed) = try ChatCrypto.sealFile(data, type: type, width: width, height: height, seconds: seconds)
            try store.save(sealed, hash: file.hash)
            say(ChatLine(id: Self.newID(), fid: you, time: now(), text: text, reply: reply, state: .sending, kind: kind, file: file), in: chat)
        } catch { problem = "Couldn’t keep that on this iPhone." }
    }

    func send(event name: String, at: Int64, place: String, in chat: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), place = place.trimmingCharacters(in: .whitespacesAndNewlines)
        let line = ChatLine(id: Self.newID(), fid: you, time: now(), text: name, state: .sending, kind: .event, at: at, place: place.isEmpty ? nil : place)
        guard line.words.isSound else { return }
        say(line, in: chat)
        answer(line.id, "yes", in: chat)
    }

    /// Yes, maybe or no to an event. A yes or a maybe reminds you an hour before.
    func answer(_ event: String, _ answer: String, in chat: String) {
        change(ChatWords(kind: .rsvp, text: answer, target: event), in: chat)
    }

    func name(_ chat: String, _ name: String, picture: Data?) {
        change(ChatWords(kind: .group, text: String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(ChatWords.maxName)), picture: picture), in: chat)
    }

    /// How long messages from now on last, in seconds, or 0 for always. Those already sent keep the time they had.
    func setTimer(_ seconds: Int64, in chat: String) { change(ChatWords(kind: .timer, ttl: seconds), in: chat) }

    /// Something that isn't a line: done here at once, and told to the rest without a notification.
    private func change(_ words: ChatWords, in chat: String) {
        guard words.isSound, let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        apply(words, from: you, to: index, time: now())
        save()
        queue(words, id: Self.newID(), chat: chat)
    }

    /// Your one emoji on a line; the same again takes it back.
    func react(_ emoji: String, to line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }), let found = kept.threads[index].lines.first(where: { $0.id == line }) else { return }
        change(ChatWords(kind: .reaction, text: found.reactions[you] == emoji ? "" : emoji, target: line), in: chat)
    }

    /// Takes a line of yours back from every device that kept it. One that read it already has read it.
    func unsend(_ line: String, in chat: String) {
        change(ChatWords(kind: .unsend, target: line), in: chat)
    }

    /// The same message again, by the same ID, so a network that had it keeps one.
    func retry(_ line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }),
              let at = kept.threads[index].lines.firstIndex(where: { $0.id == line && $0.state == .failed }) else { return }
        kept.threads[index].lines[at].state = .sending
        queue(kept.threads[index].lines[at].words, id: line, chat: chat)
    }

    func discard(_ line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        kept.threads[index].lines.removeAll { $0.id == line && $0.state == .failed }
        save()
        sweepFiles()
    }

    /// Takes a chat off this device. The others keep theirs, and a new message brings it back.
    func delete(_ chat: String) {
        for line in thread(chat)?.lines ?? [] where line.kind == .event { ChatReminders.remove(line.id) }
        kept.threads.removeAll { $0.id == chat }
        save()
        sweepFiles()
    }

    private func queue(_ words: ChatWords, id: String, chat: String) {
        let before = sends
        sends = Task {
            await before?.value
            do {
                try await send(words, id: id, chat: chat)
                mark(id, in: chat, .sent)
                if problem != nil { problem = nil }
            } catch {
                mark(id, in: chat, .failed)
                problem = (error as? ChatSendProblem)?.message ?? error.localizedDescription
            }
            save()
        }
    }

    /// Waits for everything said so far to go or fail. For tests.
    func settled() async { await sends?.value }

    private func mark(_ id: String, in chat: String, _ state: ChatLine.State) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }),
              let line = kept.threads[index].lines.firstIndex(where: { $0.id == id }) else { return }
        kept.threads[index].lines[line].state = state
    }

    /// Seals `words` for every trusted device in the chat as it is now, asked for each time: someone's new phone
    /// gets the next message, and one they signed out doesn't.
    private func send(_ words: ChatWords, id: String, chat: String) async throws {
        guard let thread = thread(chat) else { return }
        try await publishKey()
        let listed = try await devices(of: thread.members)
        let held = holding(thread)
        guard held.isEmpty else { throw ChatSendProblem.newDevice }
        let readers = listed.flatMap { fid, devices in devices.filter { kept.trust.trusts($0.deviceKey, of: fid) } }
        guard readers.contains(where: { device in listed.contains { $0.key != you && $0.value.contains(device) } }) else { throw ChatSendProblem.nobody }
        // Sealing for a full group is real work, so off the main actor.
        let words = try await uploaded(words, id: id, chat: chat)
        let signer = try membership.signingKey, host = membership.host, fid = self.you, time = now()
        let sealed = try await Task.detached {
            try ChatCrypto.seal(words, id: id, host: host, members: thread.members, fid: fid, signer: signer, devices: readers, now: time)
        }.value
        let silent = self.thread(chat)?.lines.first { $0.id == id }?.silent == true
        let quiet = !words.kind.isLine || silent, keep = words.kind.isLine ? words.ttl.flatMap { $0 > 0 ? $0 : nil } : nil
        try await call { try await $0.sendChat(sealed, quiet: quiet, keep: keep) }
    }

    /// `words` once its file is at the network, which a line sent again needn't do twice.
    private func uploaded(_ words: ChatWords, id: String, chat: String) async throws -> ChatWords {
        guard var file = words.file, file.id.isEmpty else { return words }
        guard let sealed = store.sealedFile(file.hash) else { throw ChatSendProblem.noFile }
        let keep = words.ttl.flatMap { $0 > 0 ? $0 : nil }, answer = Box<String>()
        try await call { answer.value = try await $0.putChatFile(sealed, keep: keep) }
        file.id = answer.value ?? ""
        if let index = kept.threads.firstIndex(where: { $0.id == chat }), let line = kept.threads[index].lines.firstIndex(where: { $0.id == id }) {
            kept.threads[index].lines[line].file = file
            save()
        }
        var words = words
        words.file = file
        return words
    }

    private static func newID() -> String { Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).hex }
}

enum ChatSendProblem: Error {
    /// Someone you verified has a device you haven't accepted.
    case newDevice
    case nobody
    case noFile

    var message: String {
        switch self {
        case .newDevice: "Not sent. Someone here has a new device. Check their safety code first."
        case .nobody: "Not sent. Nobody else here can read chats yet. They need to open this version of the app once."
        case .noFile: "Not sent. That file isn’t on this iPhone any more."
        }
    }
}

/// Carries an answer out of a client's closure.
final class Box<Value: Sendable>: @unchecked Sendable {
    var value: Value?
}
