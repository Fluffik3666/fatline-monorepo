import CryptoKit
import Foundation
import UserNotifications

/// What you let the people in your chats know, on this iPhone, for every network. Both off until you turn them
/// on: with either, the network also learns when you're reading or writing.
struct ChatTells: Equatable, Sendable {
    static let readsKey = "fatlineChatReads", typingKey = "fatlineChatTyping"
    var reads = false
    var typing = false

    static var saved: ChatTells {
        ChatTells(reads: UserDefaults.standard.bool(forKey: readsKey), typing: UserDefaults.standard.bool(forKey: typingKey))
    }
}

enum ChatTimer {
    static func title(_ seconds: Int64) -> String {
        switch seconds {
        case 3_600: "1 hour"
        case 86_400: "1 day"
        case 604_800: "1 week"
        case 2_419_200: "4 weeks"
        default: "Off"
        }
    }

    static func said(_ seconds: Int64) -> String {
        seconds == 0 ? "turned disappearing messages off" : "set messages to disappear after \(title(seconds))"
    }
}

/// A reminder an hour before an event you said yes or maybe to. It's made on this iPhone and shown by iOS, so
/// nothing of it goes anywhere.
enum ChatReminders {
    static let before: Int64 = 60 * 60
    private static func name(_ id: String) -> String { "chat-event-\(id)" }

    static func set(for event: ChatLine, answer: String, host: String) {
        remove(event.id)
        guard answer != "no", let at = event.at, at - before > Int64(Date.now.timeIntervalSince1970), !isTesting else { return }
        let content = UNMutableNotificationContent()
        // With chats locked, a locked phone doesn't say what's in them either.
        if ChatLock.saved == .off {
            content.title = event.text
            content.body = (["In an hour"] + (event.place.map { [$0] } ?? [])).joined(separator: " · ")
        } else {
            content.title = "Fatline"
            content.body = "Something you said yes to is in an hour"
        }
        content.sound = .default
        content.userInfo = PushTap(host: host, kind: .chat, post: nil, thread: nil, count: 1).userInfo
        let request = UNNotificationRequest(identifier: name(event.id), content: content,
                                            trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, Date(timeIntervalSince1970: TimeInterval(at - before)).timeIntervalSinceNow), repeats: false))
        Task {
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) == true else { return }
            try? await center.add(request)
        }
    }

    static func remove(_ id: String) {
        guard !isTesting else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [name(id)])
    }

    private static let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
}

/// What takes Face ID, Touch ID or the passcode to open.
enum ChatLock: String, CaseIterable, Sendable {
    case off, chats, app

    static let key = "fatlineLock"
    static var saved: ChatLock { UserDefaults.standard.string(forKey: key).flatMap(ChatLock.init) ?? .off }

    var title: String {
        switch self {
        case .off: "Off"
        case .chats: "Chats"
        case .app: "The whole app"
        }
    }
}

// MARK: Backups

/// Your chats' words, sealed for a phone you don't have yet with a key made from a code only you have
/// (docs/NETWORK.md, Backups). The code is 160 random bits, not a password, so it can't be guessed.
enum ChatBackup {
    enum Problem: LocalizedError {
        case badCode, wrongCode
        var errorDescription: String? {
            switch self {
            case .badCode: "That isn’t a whole recovery code. It’s 32 letters and digits."
            case .wrongCode: "That code doesn’t open this backup."
            }
        }
    }

    struct Contents: Codable, Equatable, Sendable {
        var v = 1
        let made: Int64
        var threads: [ChatThread]
        let people: [UInt64: ChatTrust.Person]
    }

    static let codeBytes = 20
    /// The network takes 15 MB.
    static let maxBytes = 15 * 1024 * 1024 - 1024
    static let every: Int64 = 24 * 60 * 60
    /// No I, L, O or U, which read as something else.
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    static func newCode() -> Data { SymmetricKey(size: .init(bitCount: codeBytes * 8)).withUnsafeBytes { Data($0) } }

    /// Eight groups of four.
    static func text(_ code: Data) -> String {
        var bits = 0, held = 0, out: [Character] = []
        for byte in code {
            held = held << 8 | Int(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                out.append(alphabet[held >> bits & 31])
            }
            held &= (1 << bits) - 1
        }
        return stride(from: 0, to: out.count, by: 4).map { String(out[$0..<min($0 + 4, out.count)]) }.joined(separator: " ")
    }

    /// What someone typed, in any case and spacing, with the letters it never uses read as what they look like.
    static func code(_ text: String) throws -> Data {
        let digits = text.uppercased().filter { $0.isLetter || $0.isNumber }.map { ["O": "0", "I": "1", "L": "1"][$0] ?? $0 }
        guard digits.count == codeBytes * 8 / 5 else { throw Problem.badCode }
        var bits = 0, held = 0, out = Data()
        for digit in digits {
            guard let value = alphabet.firstIndex(of: digit) else { throw Problem.badCode }
            held = held << 5 | value
            bits += 5
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(held >> bits & 255))
            }
            held &= (1 << bits) - 1
        }
        return out
    }

    private static func key(_ code: Data, host: String, fid: UInt64) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: code), salt: Data("\(host) \(fid)".utf8), info: Data("Fatline chat backup".utf8), outputByteCount: 32)
    }

    /// What goes in one: no lines that disappear, nor the app's own, nor any still going.
    static func contents(_ kept: KeptChats, you: UInt64, now: Int64) -> Contents {
        let threads = kept.threads.map { thread in
            var thread = thread
            thread.lines = thread.lines.filter { $0.expires == nil && !$0.notice && $0.state == .sent }
            thread.unread = 0
            return thread
        }
        // Not your own devices: a phone you lost shouldn't be trusted by the one that takes its place.
        return Contents(made: now, threads: threads, people: kept.trust.people.filter { $0.key != you })
    }

    static func seal(_ contents: Contents, code: Data, host: String, fid: UInt64) throws -> Data {
        var contents = contents
        while true {
            let packed = try (JSONEncoder().encode(contents) as NSData).compressed(using: .zlib) as Data
            if packed.count <= maxBytes {
                guard let sealed = try AES.GCM.seal(packed, using: key(code, host: host, fid: fid), authenticating: Data("Fatline chat backup".utf8)).combined else { throw ChatCrypto.Problem.unreadable }
                return sealed
            }
            // Too long: the older half of every chat goes.
            contents.threads = contents.threads.map { var thread = $0; thread.lines = Array(thread.lines.suffix(thread.lines.count / 2)); return thread }
        }
    }

    static func open(_ sealed: Data, code: Data, host: String, fid: UInt64) throws -> Contents {
        guard let box = try? AES.GCM.SealedBox(combined: sealed),
              let packed = try? AES.GCM.open(box, using: key(code, host: host, fid: fid), authenticating: Data("Fatline chat backup".utf8)) else { throw Problem.wrongCode }
        return try JSONDecoder().decode(Contents.self, from: (packed as NSData).decompressed(using: .zlib) as Data)
    }
}

extension NetworkChats {
    /// The code backups are sealed with, or nil while they're off.
    var recoveryCode: String? { store.backupCode.map(ChatBackup.text) }

    /// Turns backups on, with a code to write down, and makes the first. Nothing stays on if that fails.
    func startBackups() async throws -> String {
        let code = ChatBackup.newCode()
        try await backUp(with: code)
        try store.saveBackupCode(code)
        return ChatBackup.text(code)
    }

    /// Turns them off and deletes the one the network has.
    func stopBackups() async throws {
        try await call { try await $0.deleteChatBackup() }
        try store.saveBackupCode(nil)
        backedUp = nil
    }

    func backUpIfDue() async {
        guard let code = store.backupCode, backedUp.map({ now() - $0.at >= ChatBackup.every && $0.chats != kept }) ?? true else { return }
        // A backup that fails tries again with the next read; chats go on without it.
        try? await backUp(with: code)
    }

    private func backUp(with code: Data) async throws {
        let chats = kept, time = now(), host = membership.host, fid = you
        let sealed = try await Task.detached { try ChatBackup.seal(ChatBackup.contents(chats, you: fid, now: time), code: code, host: host, fid: fid) }.value
        try await call { try await $0.putChatBackup(sealed) }
        backedUp = (time, chats)
    }

    /// Brings back what the network's backup has and this iPhone doesn't, and goes on backing up with that code.
    func restore(_ text: String) async throws {
        let code = try ChatBackup.code(text)
        let sealed = Box<Data>()
        try await call { sealed.value = try await $0.chatBackup() }
        let contents = try ChatBackup.open(sealed.value ?? Data(), code: code, host: membership.host, fid: you)
        for old in contents.threads where old.members.contains(you) && old.id == ChatCrypto.chatID(host: membership.host, members: old.members) {
            guard let index = kept.threads.firstIndex(where: { $0.id == old.id }) else { kept.threads.append(old); continue }
            let here = Set(kept.threads[index].lines.map(\.id))
            kept.threads[index].lines = (kept.threads[index].lines + old.lines.filter { !here.contains($0.id) }).sorted { $0.time < $1.time }
            if kept.threads[index].named == nil { (kept.threads[index].name, kept.threads[index].picture, kept.threads[index].named) = (old.name, old.picture, old.named) }
            if kept.threads[index].timed == nil { (kept.threads[index].timer, kept.threads[index].timed) = (old.timer, old.timed) }
        }
        // Whom you'd verified stays verified, for the devices they had then.
        for (fid, person) in contents.people where fid != you {
            guard let seen = kept.trust.people[fid] else { kept.trust.people[fid] = person; continue }
            var merged = person
            let new = seen.devices.union(seen.waiting).subtracting(person.devices)
            if person.verified { merged.waiting.formUnion(new) } else { merged.devices.formUnion(new) }
            kept.trust.people[fid] = merged
        }
        save()
        try store.saveBackupCode(code)
        backedUp = nil
    }
}
