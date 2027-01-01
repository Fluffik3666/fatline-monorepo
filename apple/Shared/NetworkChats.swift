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
}

struct ChatThread: Codable, Equatable, Identifiable, Sendable {
    /// The most lines kept in one chat.
    static let most = 2_000

    let id: String
    let members: [UInt64]
    var lines: [ChatLine] = []
    /// How many of its lines came since it was last on screen.
    var unread = 0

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

    private static var folder: URL { URL.applicationSupportDirectory.appending(path: "Chats\(DevProfile.suffix)", directoryHint: .isDirectory) }
    private static func name(_ host: String) -> String { String(ChatCrypto.sha256(Data(host.utf8)).hex.dropFirst(2).prefix(32)) }

    /// The keys belong to the account and its network key, so an account made again starts with none of the old one's.
    init(membership: NetworkMembership) {
        file = Self.folder.appending(path: "\(Self.name(membership.host)).json")
        keychain = KeychainValue(account: "chat-keys-\(membership.host)")
    }

    /// For tests: a file and Keychain entry of their own.
    init(file: URL, account: String) {
        self.file = file
        keychain = KeychainValue(account: account)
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
        try? KeychainValue<[ChatKey]>(account: "chat-keys-\(host)").remove()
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

    private let membership: NetworkMembership
    @ObservationIgnored private let store: ChatStore
    @ObservationIgnored private let call: Call
    @ObservationIgnored private let now: @Sendable () -> Int64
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
    }

    var you: UInt64 { membership.fid }
    /// Chats with anything in them, the newest first.
    var threads: [ChatThread] { kept.threads.filter { !$0.lines.isEmpty }.sorted { ($0.newest?.time ?? 0) > ($1.newest?.time ?? 0) } }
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
            do {
                try await publishKey()
                try await read()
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
        case .text:
            // Yours, sent from here: the network has it.
            if let line = kept.threads[index].lines.firstIndex(where: { $0.id == message.id && $0.fid == message.fid }) {
                kept.threads[index].lines[line].state = .sent
                return
            }
            guard !kept.threads[index].lines.contains(where: { $0.id == message.id }) else { return }
            add(ChatLine(id: message.id, fid: message.fid, time: message.time, text: words.text, reply: words.target, unconfirmed: !trusted), to: index)
            if message.fid != you, onScreen != message.chat { kept.threads[index].unread += 1 }
        case .reaction, .unsend:
            // From a device that may not be theirs, a change to what they said before is worth nothing.
            guard trusted else { return }
            apply(words, from: message.fid, to: index)
        }
    }

    private func apply(_ words: ChatWords, from fid: UInt64, to index: Int) {
        guard let line = kept.threads[index].lines.firstIndex(where: { $0.id == words.target && !$0.notice }) else { return }
        if words.kind == .reaction {
            kept.threads[index].lines[line].reactions[fid] = words.text.isEmpty ? nil : words.text
        } else if kept.threads[index].lines[line].fid == fid {
            kept.threads[index].lines[line].unsent = true
            kept.threads[index].lines[line].text = ""
            kept.threads[index].lines[line].reactions = [:]
        }
    }

    private func add(_ line: ChatLine, to index: Int) {
        kept.threads[index].lines.append(line)
        if kept.threads[index].lines.count > ChatThread.most { kept.threads[index].lines.removeFirst(kept.threads[index].lines.count - ChatThread.most) }
    }

    private func read(_ id: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == id }), kept.threads[index].unread > 0 else { return }
        kept.threads[index].unread = 0
        save()
    }

    private func save() {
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

    func say(_ text: String, in chat: String, reply: String? = nil) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = ChatWords(text: text, target: reply)
        guard words.isSound, let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        let line = ChatLine(id: Self.newID(), fid: you, time: now(), text: text, reply: reply, state: .sending)
        add(line, to: index)
        save()
        queue(words, id: line.id, chat: chat)
    }

    /// Your one emoji on a line; the same again takes it back.
    func react(_ emoji: String, to line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }), let found = kept.threads[index].lines.first(where: { $0.id == line }) else { return }
        let words = ChatWords(kind: .reaction, text: found.reactions[you] == emoji ? "" : emoji, target: line)
        guard words.isSound else { return }
        apply(words, from: you, to: index)
        save()
        queue(words, id: Self.newID(), chat: chat)
    }

    /// Takes a line of yours back from every device that kept it. One that read it already has read it.
    func unsend(_ line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        let words = ChatWords(kind: .unsend, target: line)
        apply(words, from: you, to: index)
        save()
        queue(words, id: Self.newID(), chat: chat)
    }

    /// The same message again, by the same ID, so a network that had it keeps one.
    func retry(_ line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }),
              let at = kept.threads[index].lines.firstIndex(where: { $0.id == line && $0.state == .failed }) else { return }
        kept.threads[index].lines[at].state = .sending
        queue(ChatWords(text: kept.threads[index].lines[at].text, target: kept.threads[index].lines[at].reply), id: line, chat: chat)
    }

    func discard(_ line: String, in chat: String) {
        guard let index = kept.threads.firstIndex(where: { $0.id == chat }) else { return }
        kept.threads[index].lines.removeAll { $0.id == line && $0.state == .failed }
        save()
    }

    /// Takes a chat off this device. The others keep theirs, and a new message brings it back.
    func delete(_ chat: String) {
        kept.threads.removeAll { $0.id == chat }
        save()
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
        let signer = try membership.signingKey, host = membership.host, fid = self.you, time = now()
        let sealed = try await Task.detached {
            try ChatCrypto.seal(words, id: id, host: host, members: thread.members, fid: fid, signer: signer, devices: readers, now: time)
        }.value
        let quiet = words.kind != .text
        try await call { try await $0.sendChat(sealed, quiet: quiet) }
    }

    private static func newID() -> String { Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).hex }
}

enum ChatSendProblem: Error {
    /// Someone you verified has a device you haven't accepted.
    case newDevice
    case nobody

    var message: String {
        switch self {
        case .newDevice: "Not sent. Someone here has a new device. Check their safety code first."
        case .nobody: "Not sent. Nobody else here can read chats yet. They need to open this version of the app once."
        }
    }
}

/// Carries an answer out of a client's closure.
private final class Box<Value: Sendable>: @unchecked Sendable {
    var value: Value?
}
