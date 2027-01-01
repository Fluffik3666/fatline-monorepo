import CryptoKit
import Foundation

// Chats (docs/NETWORK.md, Chats), end-to-end encrypted. A message's words are sealed once with a secret made
// for it alone, and the secret is sealed for each device that may read it, with HPKE (RFC 9180) over X-Wing:
// X25519 and ML-KEM-768 together, so both would have to break. The sender's network key signs the whole.
// All of it is CryptoKit's. Nothing here keeps state or asks a network, so the tests can open every part.

/// The key a device's messages are sealed for. Each device makes a new one every week and drops the old ones
/// once nothing sealed for them can still arrive, so a phone taken later can't open what was sent long before.
struct ChatKey: Codable, Equatable, Sendable {
    static let publicBytes = 1216
    static let rotation: Int64 = 7 * 24 * 60 * 60
    /// The network keeps a message 30 days, and a sender may have read the old key just before a new one.
    static let kept: Int64 = rotation + 31 * 24 * 60 * 60

    let seed: Data
    let publicKey: Data
    let made: Int64

    static func make(now: Int64) throws -> ChatKey {
        let key = try XWingMLKEM768X25519.PrivateKey()
        return ChatKey(seed: key.seedRepresentation, publicKey: key.publicKey.rawRepresentation, made: now)
    }

    /// The keys to hold now, newest first, and whether the first is new and needs telling the network.
    static func rotated(_ keys: [ChatKey], now: Int64) throws -> (keys: [ChatKey], isNew: Bool) {
        let live = keys.filter { now - $0.made < kept }
        if let newest = live.first, now - newest.made < rotation { return (live, false) }
        return ([try make(now: now)] + live, true)
    }

    fileprivate var privateKey: XWingMLKEM768X25519.PrivateKey {
        get throws { try XWingMLKEM768X25519.PrivateKey(seedRepresentation: seed, publicKey: nil) }
    }
}

/// What a message says, once opened.
struct ChatWords: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case text, reaction, unsend }

    static let maxCharacters = 4_000

    var v = 1
    var kind = Kind.text
    /// The words, or a reaction's one emoji, empty to take yours back.
    var text = ""
    /// The message a reply answers, a reaction is on, or an unsend takes back.
    var target: String? = nil

    /// Whether an honest app could have sent this.
    var isSound: Bool {
        guard v == 1 else { return false }
        switch kind {
        case .text: return !text.isEmpty && text.count <= Self.maxCharacters
        case .reaction: return target != nil && text.count <= 1 && text.utf8.count <= 64
        case .unsend: return target != nil
        }
    }
}

/// One device that can read chats, as `GET /chats/keys` lists it.
struct ChatDevice: Codable, Hashable, Sendable {
    let key: String
    let deviceKey: String
    let approved: Int64
    let approval: String
    let chat: String
    let issued: Int64
    let signature: String
}

/// A message as the network passes it on.
struct SealedChatMessage: Codable, Equatable, Sendable {
    struct Sender: Codable, Equatable, Sendable {
        let deviceKey: String
        let approved: Int64
        let approval: String
    }

    let seq: Int64
    let chat: String
    let members: [UInt64]
    let id: String
    let fid: UInt64
    let key: String
    let time: Int64
    let secret: String
    let body: String
    let signature: String
    let sender: Sender
    let wrap: String
}

enum ChatCrypto {
    enum Problem: Error, Equatable {
        /// A signature, a hash or a member list that doesn't check out.
        case notGenuine
        /// None of this device's keys opens it.
        case notForThisDevice
        /// It opened, and isn't something this app knows.
        case unreadable
        case noDevices
    }

    static let wrapBytes = 1168
    static let maxBodyBytes = 16 * 1024 + 28
    static let maxMembers = 16
    /// Words are padded to a multiple of this before they're sealed, so a message's size says little.
    static let padding = 256

    private static var suite: HPKE.Ciphersuite { .XWingMLKEM768X25519_SHA256_AES_GCM_256 }

    // MARK: What both sides agree on (network/src/protocol/chats.ts)

    /// A chat's ID is the SHA-256 of who's in it, so a network can't add anyone to one.
    static func chatID(host: String, members: [UInt64]) -> String {
        let list = Set(members).sorted().map(String.init).joined(separator: ",")
        return sha256(Data(["Fatline chat", "network: \(host)", "members: \(list)"].joined(separator: "\n").utf8)).hex
    }

    static func keyText(host: String, fid: UInt64, key: String, chat: Data, issued: Int64) -> String {
        ["Fatline chat key", "network: \(host)", "fid: \(fid)", "key: \(key)", "chat: \(sha256(chat).hex)", "issued: \(issued)"].joined(separator: "\n")
    }

    static func messageText(host: String, chat: String, id: String, fid: UInt64, key: String, time: Int64, secret: String, body: Data) -> String {
        ["Fatline chat message", "network: \(host)", "chat: \(chat)", "message: \(id)", "fid: \(fid)", "key: \(key)",
         "time: \(time)", "secret: \(secret)", "body: \(sha256(body).hex)"].joined(separator: "\n")
    }

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    // MARK: Devices

    /// Whether `device` is `fid`'s by the device key it names: that key approved the network key for this
    /// network, and the network key signed the key messages are sealed for. Whether the device key is theirs is
    /// the network's word, which `ChatTrust` remembers and the safety code checks.
    static func isGenuine(_ device: ChatDevice, host: String, fid: UInt64) -> Bool {
        guard let chat = Data(base64URL: device.chat, maxCharacters: 1_700), chat.count == ChatKey.publicBytes else { return false }
        return approves(deviceKey: device.deviceKey, key: device.key, approved: device.approved, approval: device.approval, host: host, fid: fid)
            && verify(device.signature, keyText(host: host, fid: fid, key: device.key, chat: chat, issued: device.issued), by: device.key)
    }

    private static func approves(deviceKey: String, key: String, approved: Int64, approval: String, host: String, fid: UInt64) -> Bool {
        guard let raw = Data(hex: key), raw.count == 32 else { return false }
        return verify(approval, NetworkMessages.networkKeyText(host: host, fid: fid, networkKey: raw, issued: approved), by: deviceKey)
    }

    private static func verify(_ signature: String, _ text: String, by key: String) -> Bool {
        guard let signature = Data(hex: signature), signature.count == 64, let raw = Data(hex: key), raw.count == 32,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { return false }
        return key.isValidSignature(signature, for: Data(text.utf8))
    }

    // MARK: Sealing

    /// The body of `POST /chats/messages`: `words` sealed for `devices`, signed with this device's network key.
    static func seal(_ words: ChatWords, id: String, host: String, members: [UInt64], fid: UInt64, signer: Curve25519.Signing.PrivateKey,
                     devices: [ChatDevice], now: Int64) throws -> [String: any Sendable] {
        guard !devices.isEmpty else { throw Problem.noDevices }
        let members = Set(members).sorted()
        let chat = chatID(host: host, members: members)
        let key = signer.publicKey.rawRepresentation.hex
        let secret = SymmetricKey(size: .bits256)
        let secretBytes = secret.withUnsafeBytes { Data($0) }
        let secretHash = sha256(secretBytes).hex
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let sealed = try AES.GCM.seal(padded(encoder.encode(words)), using: secret, authenticating: context(chat: chat, id: id))
        guard let body = sealed.combined, body.count <= maxBodyBytes else { throw Problem.unreadable }
        let text = messageText(host: host, chat: chat, id: id, fid: fid, key: key, time: now, secret: secretHash, body: body)
        var wraps: [String: String] = [:]
        for device in devices {
            guard let raw = Data(base64URL: device.chat, maxCharacters: 1_700) else { throw Problem.notGenuine }
            var sender = try HPKE.Sender(recipientKey: XWingMLKEM768X25519.PublicKey(rawRepresentation: raw), ciphersuite: suite,
                                         info: wrapInfo(for: device.key, text))
            wraps[device.key] = (sender.encapsulatedKey + (try sender.seal(secretBytes))).base64URL
        }
        return ["members": members.map(Int64.init), "id": id, "time": now, "secret": secretHash, "body": body.base64URL,
                "signature": try signer.signature(for: Data(text.utf8)).hex, "wraps": wraps]
    }

    /// What `message` says, once everything about it checks out. Throws rather than guess.
    static func open(_ message: SealedChatMessage, host: String, fid: UInt64, key: String, keys: [ChatKey]) throws -> ChatWords {
        guard message.members == Set(message.members).sorted(), message.members.contains(fid), message.members.contains(message.fid),
              message.chat == chatID(host: host, members: message.members),
              let body = Data(base64URL: message.body, maxCharacters: 22_000), body.count <= maxBodyBytes,
              let wrap = Data(base64URL: message.wrap, maxCharacters: 1_600), wrap.count == wrapBytes,
              approves(deviceKey: message.sender.deviceKey, key: message.key, approved: message.sender.approved, approval: message.sender.approval,
                       host: host, fid: message.fid) else { throw Problem.notGenuine }
        let text = messageText(host: host, chat: message.chat, id: message.id, fid: message.fid, key: message.key, time: message.time,
                               secret: message.secret, body: body)
        guard verify(message.signature, text, by: message.key) else { throw Problem.notGenuine }

        let encapsulated = wrap.prefix(1120), sealed = wrap.dropFirst(1120)
        let info = wrapInfo(for: key, text)
        let secret = keys.lazy.compactMap { mine -> Data? in
            guard var recipient = try? HPKE.Recipient(privateKey: mine.privateKey, ciphersuite: suite, info: info, encapsulatedKey: Data(encapsulated)) else { return nil }
            return try? recipient.open(Data(sealed))
        }.first
        guard let secret else { throw Problem.notForThisDevice }
        // Everyone was given the same secret, so everyone reads the same words.
        guard sha256(secret).hex == message.secret else { throw Problem.notGenuine }
        guard let box = try? AES.GCM.SealedBox(combined: body),
              let plain = try? AES.GCM.open(box, using: SymmetricKey(data: secret), authenticating: context(chat: message.chat, id: message.id)),
              let json = unpadded(plain), let words = try? JSONDecoder().decode(ChatWords.self, from: json), words.isSound else { throw Problem.unreadable }
        return words
    }

    /// Ties a sealed secret to its message and its device, so neither can be moved to another.
    private static func wrapInfo(for key: String, _ messageText: String) -> Data {
        Data("Fatline chat secret\nfor: \(key)\n\(messageText)".utf8)
    }

    private static func context(chat: String, id: String) -> Data { Data("Fatline chat body\nchat: \(chat)\nmessage: \(id)".utf8) }

    /// One 0x80, then zeros up to a multiple of `padding` (ISO/IEC 7816-4).
    static func padded(_ data: Data) -> Data {
        let size = (data.count / padding + 1) * padding
        return data + [0x80] + Data(count: size - data.count - 1)
    }

    static func unpadded(_ data: Data) -> Data? {
        guard let end = data.lastIndex(where: { $0 != 0 }), data[end] == 0x80 else { return nil }
        return Data(data[..<end])
    }

    // MARK: The safety code

    /// Sixty digits that match on two phones only when each sees the same devices for both people. A network
    /// that slipped a device of its own in for either would make them differ.
    static func safetyCode(host: String, _ one: (fid: UInt64, devices: Set<String>), _ two: (fid: UInt64, devices: Set<String>)) -> String {
        let people = [one, two].sorted { $0.fid < $1.fid }.map { "\($0.fid): \($0.devices.sorted().joined(separator: ","))" }
        let digest = Data(SHA512.hash(data: Data((["Fatline safety code", "network: \(host)"] + people).joined(separator: "\n").utf8)))
        return (0..<12).map { group in
            let value = digest[(group * 5)..<(group * 5 + 5)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return String(format: "%05d", Int(value % 100_000))
        }.joined(separator: " ")
    }
}

/// The devices this phone has seen for each person in one network, by device key. The network vouches for
/// device keys, so the first seen are trusted, and any that turns up later is said aloud.
struct ChatTrust: Codable, Equatable, Sendable {
    struct Person: Codable, Equatable, Sendable {
        var devices: Set<String> = []
        /// You compared safety codes with them, for the devices above.
        var verified = false
        /// New since then, or for you, devices you haven't said are yours.
        var waiting: Set<String> = []
    }

    var people: [UInt64: Person] = [:]

    /// Takes the devices `fid` was seen with. Answers true when one is new for someone seen before.
    ///
    /// Someone you haven't verified: their new device is trusted, and you're told. Someone you have, or you
    /// yourself: it waits until you say so, and nothing is sealed for it.
    mutating func saw(_ devices: Set<String>, of fid: UInt64, you: UInt64, ownDevice: String) -> Bool {
        guard !devices.isEmpty else { return false }
        var person = people[fid] ?? Person()
        defer { people[fid] = person }
        if fid == you { person.devices.insert(ownDevice) }
        let first = fid != you && person.devices.isEmpty
        let new = devices.subtracting(person.devices).subtracting(person.waiting)
        guard !new.isEmpty else { return false }
        if first {
            person.devices = new
            return false
        }
        if person.verified || fid == you { person.waiting.formUnion(new) } else { person.devices.formUnion(new) }
        return true
    }

    /// The new devices are really theirs, or yours. Someone else's safety code has changed, so it's to compare again.
    mutating func accept(_ fid: UInt64, you: UInt64) {
        guard var person = people[fid] else { return }
        person.devices.formUnion(person.waiting)
        person.waiting = []
        if fid != you { person.verified = false }
        people[fid] = person
    }

    func trusts(_ device: String, of fid: UInt64) -> Bool { people[fid]?.devices.contains(device) == true }
    func isVerified(_ fid: UInt64) -> Bool { people[fid].map { $0.verified && $0.waiting.isEmpty } ?? false }
    func waiting(_ fid: UInt64) -> Set<String> { people[fid]?.waiting ?? [] }
}
