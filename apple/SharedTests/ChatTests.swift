import CryptoKit
import XCTest
@testable import Fatline

/// A network that keeps chats as the real one does, and can be made to lie.
private final class FakeChatNetwork: @unchecked Sendable {
    struct Listed { var fid: UInt64; var device: [String: Any] }

    let host = "pine.example"
    private let lock = NSLock()
    private var members: [String: NetworkMembership] = [:]
    var listed: [Listed] = []
    var messages: [[String: Any]] = []
    var files: [String: Data] = [:]
    var backups: [UInt64: Data] = [:]
    var typing: [String] = []
    /// Changes a message on its way out.
    var tamper: (@Sendable ([String: Any]) -> [String: Any])?
    var down = false

    func add(_ membership: NetworkMembership) { members[membership.token!] = membership }

    /// A device the network made up and lists as `fid`'s, signed all the way down, as it could.
    @discardableResult func ghost(for fid: UInt64) throws -> String {
        let (membership, device) = try ChatTests.device(fid: fid, host: host, token: "ghost-\(UUID().uuidString)")
        let key = try ChatKey.make(now: 1)
        let signer = try membership.signingKey, name = signer.publicKey.rawRepresentation.hex
        let text = ChatCrypto.keyText(host: host, fid: fid, key: name, chat: key.publicKey, issued: 1)
        listed.append(Listed(fid: fid, device: ["key": name, "deviceKey": device, "approved": membership.issued, "approval": membership.approval,
                                                "chat": key.publicKey.base64URL, "issued": 1, "signature": try signer.signature(for: Data(text.utf8)).hex]))
        return name
    }

    var transport: NetworkClient.Transport {
        { [self] request in
            try lock.withLock {
                if down { throw URLError(.notConnectedToInternet) }
                let token = String(request.value(forHTTPHeaderField: "authorization")!.dropFirst("Bearer ".count))
                let me = members[token]!, key = try me.signingKey.publicKey.rawRepresentation.hex
                let sealed = request.value(forHTTPHeaderField: "content-type") == "application/octet-stream" ? request.httpBody : nil
                let body = try sealed == nil ? request.httpBody.map { try JSONSerialization.jsonObject(with: $0) as! [String: Any] } ?? [:] : [:]
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems?.first?.value ?? ""
                let sender: [String: Any] = ["deviceKey": try me.ownSigner!.publicKey.hex, "approved": me.issued, "approval": me.approval]
                var answer: [String: Any]?
                let respond = { (data: Data, status: Int) in (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!) }
                switch (request.httpMethod!, request.url!.lastPathComponent) {
                case ("PUT", "key"):
                    listed.removeAll { $0.device["key"] as? String == key }
                    listed.append(Listed(fid: me.fid, device: sender.merging(["key": key]) { $1 }.merging(body) { $1 }))
                case ("GET", "keys"):
                    answer = ["members": query.split(separator: ",").map { fid in
                        ["fid": UInt64(fid)!, "devices": listed.filter { $0.fid == UInt64(fid)! }.map(\.device)]
                    }]
                case ("POST", "messages"):
                    if !messages.contains(where: { $0["id"] as? String == body["id"] as? String }) {
                        let ids = (body["members"] as! [NSNumber]).map(\.uint64Value)
                        messages.append(body.merging(["seq": messages.count + 1, "chat": ChatCrypto.chatID(host: host, members: ids),
                                                      "fid": me.fid, "key": key, "sender": sender]) { $1 })
                    }
                    answer = ["seq": messages.count]
                case ("GET", "messages"):
                    let out = messages.compactMap { message -> [String: Any]? in
                        guard message["seq"] as! Int > Int(query)!, let wrap = (message["wraps"] as! [String: String])[key] else { return nil }
                        var message = message
                        message["wraps"] = nil
                        message["wrap"] = wrap
                        return tamper?(message) ?? message
                    }
                    answer = ["messages": out, "more": false]
                case ("POST", "files"):
                    let id = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64URL
                    files[id] = sealed!
                    answer = ["id": id]
                case ("PUT", "backup"): backups[me.fid] = sealed!
                case ("DELETE", "backup"): backups[me.fid] = nil
                case ("GET", "backup"): return backups[me.fid].map { respond($0, 200) } ?? respond(Data(#"{"message":"None"}"#.utf8), 404)
                case ("POST", "typing"): typing.append(request.url!.pathComponents.dropLast().last!)
                case ("GET", let id) where request.url!.pathComponents.contains("files"):
                    return files[id].map { respond($0, 200) } ?? respond(Data(#"{"message":"Gone"}"#.utf8), 404)
                default: XCTFail("\(request.url!)")
                }
                let data = try answer.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
                return (data, HTTPURLResponse(url: request.url!, statusCode: answer == nil ? 204 : 200, httpVersion: nil, headerFields: [:])!)
            }
        }
    }
}

@MainActor
final class ChatTests: XCTestCase {
    private var network = FakeChatNetwork()
    private var accounts: [String] = []
    private var clock: Int64 = 1_800_000_000

    override func setUp() async throws { network = FakeChatNetwork() }

    override func tearDown() async throws {
        for account in accounts {
            try? KeychainValue<[ChatKey]>(account: account).remove()
            try? KeychainValue<Data>(account: "\(account)-backup").remove()
            try? FileManager.default.removeItem(at: Self.file(account))
            try? FileManager.default.removeItem(at: URL.temporaryDirectory.appending(path: "\(account).files"))
        }
    }

    nonisolated private static func file(_ account: String) -> URL { URL.temporaryDirectory.appending(path: "\(account).json") }

    /// A device let in as `fid`, and its device key.
    nonisolated static func device(fid: UInt64, host: String, token: String) throws -> (NetworkMembership, String) {
        let device = Curve25519.Signing.PrivateKey(), key = Curve25519.Signing.PrivateKey()
        let text = NetworkMessages.networkKeyText(host: host, fid: fid, networkKey: key.publicKey.rawRepresentation, issued: 1)
        var membership = NetworkMembership(host: host, fid: fid, key: key.rawRepresentation, issued: 1,
                                           approval: try device.signature(for: Data(text.utf8)).hex, status: .approved, token: token, expires: .max)
        membership.ownDeviceKey = device.rawRepresentation
        return (membership, device.publicKey.rawRepresentation.hex)
    }

    private func phone(_ fid: UInt64, time: Int64? = nil) throws -> (chats: NetworkChats, store: ChatStore, membership: NetworkMembership) {
        let account = "chat-test-\(UUID().uuidString)"
        accounts.append(account)
        let (membership, _) = try Self.device(fid: fid, host: network.host, token: account)
        network.add(membership)
        let store = ChatStore(file: Self.file(account), account: account)
        return (again(membership, store), store, membership)
    }

    private func again(_ membership: NetworkMembership, _ store: ChatStore, at: Int64? = nil) -> NetworkChats {
        let client = NetworkClient(membership: membership, transport: network.transport), time = at ?? clock
        return NetworkChats(membership: membership, store: store, now: { time }) { work in try await work(client) }
    }

    private func said(_ chats: NetworkChats, _ id: String) -> [String] { (chats.thread(id)?.lines ?? []).filter { !$0.notice }.map(\.text) }

    func testTextsMatchTheNetworks() throws {
        struct Vectors: Decodable { let chat: String; let key: String; let message: String }
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../network/test/chat-vectors.json")
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        let host = "pine.example", body = Data([1, 2, 3]), key = "0x" + String(repeating: "ab", count: 32)
        let chat = ChatCrypto.chatID(host: host, members: [7, 3])
        XCTAssertEqual(chat, vectors.chat)
        XCTAssertEqual(ChatCrypto.keyText(host: host, fid: 3, key: key, chat: body, issued: 1_762_876_800), vectors.key)
        XCTAssertEqual(ChatCrypto.messageText(host: host, chat: chat, id: "0x" + String(repeating: "01", count: 16), fid: 3, key: key,
                                              time: 1_762_876_800, secret: "0x" + String(repeating: "cd", count: 32), body: body), vectors.message)
    }

    func testPaddingHidesLengthAndComesOff() {
        for count in [0, 1, 254, 255, 256, 257] {
            let data = Data(repeating: 0, count: count)
            XCTAssertEqual(ChatCrypto.padded(data).count % 256, 0)
            XCTAssertEqual(ChatCrypto.unpadded(ChatCrypto.padded(data)), data)
        }
        XCTAssertNil(ChatCrypto.unpadded(Data(count: 256)))
    }

    func testAChatBothWays() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7), (sanasOther, _, _) = try phone(7)
        for phone in [mika, sana, sanasOther] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.say("hi sana", in: id)
        await mika.settled()
        XCTAssertEqual(mika.thread(id)?.lines.first?.state, .sent)
        for phone in [sana, sanasOther] {
            await phone.refresh()
            XCTAssertEqual(said(phone, id), ["hi sana"])
            XCTAssertEqual(phone.unread, 1)
        }
        XCTAssertEqual(sana.open(with: [3]), id)
        let first = try XCTUnwrap(sana.thread(id)?.lines.first)
        sana.react("👍", to: first.id, in: id)
        sana.say("hi!", in: id, reply: first.id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(mika.thread(id)?.lines.first?.reactions, [7: "👍"])
        XCTAssertEqual(mika.thread(id)?.lines.last?.reply, first.id)

        // Nothing the network keeps has the words in it.
        let kept = try JSONSerialization.data(withJSONObject: network.messages)
        XCTAssertNil(kept.range(of: Data("hi sana".utf8)))
        XCTAssertNil(kept.range(of: Data("hi sana".utf8).base64EncodedData()))
    }

    func testOnlyItsAuthorUnsendsALine() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.say("oops", in: id)
        await mika.settled()
        await sana.refresh()
        let line = try XCTUnwrap(sana.thread(id)?.lines.first?.id)
        sana.unsend(line, in: id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(said(mika, id), ["oops"])
        mika.unsend(line, in: id)
        await mika.settled()
        await sana.refresh()
        XCTAssertEqual(sana.thread(id)?.lines.first?.unsent, true)
        XCTAssertEqual(said(sana, id), [""])
    }

    func testAChangedMessageNeverShows() async throws {
        let changes: [(String, @Sendable ([String: Any]) -> [String: Any])] = [
            ("another sender", { $0.merging(["fid": 7]) { $1 } }),
            ("another time", { $0.merging(["time": 5]) { $1 } }),
            ("another body", { $0.merging(["body": Data(count: 284).base64URL]) { $1 } }),
            ("someone added", { $0.merging(["members": [3, 7, 9]]) { $1 } }),
            ("someone added, with the chat to match", { $0.merging(["members": [3, 7, 9], "chat": ChatCrypto.chatID(host: "pine.example", members: [3, 7, 9])]) { $1 } }),
            ("another secret", { $0.merging(["wrap": Data(count: ChatCrypto.wrapBytes).base64URL]) { $1 } }),
            ("another approval", { message in
                var sender = message["sender"] as! [String: Any]
                sender["deviceKey"] = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.hex
                return message.merging(["sender": sender]) { $1 }
            }),
        ]
        for (what, change) in changes {
            network = FakeChatNetwork()
            let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
            for phone in [mika, sana] { await phone.refresh() }
            mika.say("real", in: mika.open(with: [7]))
            await mika.settled()
            network.tamper = change
            await sana.refresh()
            XCTAssertTrue(sana.threads.isEmpty, what)
            // And the same message unchanged does, to a phone that reads it fresh.
            network.tamper = nil
            sana.kept.cursor = 0
            await sana.refresh()
            XCTAssertEqual(sana.threads.count, 1, what)
        }
    }

    func testASealedSecretOnlyOpensOnItsDeviceAndItsMessage() throws {
        let (mika, _) = try Self.device(fid: 3, host: "pine.example", token: "a")
        let key = try ChatKey.make(now: 1), other = try ChatKey.make(now: 1)
        let named = { (name: String, key: ChatKey) in ChatDevice(key: name, deviceKey: "", approved: 1, approval: "", chat: key.publicKey.base64URL, issued: 1, signature: "") }
        let sealed = try ChatCrypto.seal(ChatWords(text: "x"), id: "0x01", host: "pine.example", members: [3, 7], fid: 3, signer: mika.signingKey,
                                         devices: [named("0xaa", key), named("0xbb", key)], now: 1)
        let wraps = try XCTUnwrap(sealed["wraps"] as? [String: String])
        let message = { (wrap: String) in
            SealedChatMessage(seq: 1, chat: ChatCrypto.chatID(host: "pine.example", members: [3, 7]), members: [3, 7], id: "0x01", fid: 3,
                              key: try mika.signingKey.publicKey.rawRepresentation.hex, time: 1, secret: sealed["secret"] as! String, body: sealed["body"] as! String,
                              signature: sealed["signature"] as! String,
                              sender: .init(deviceKey: try mika.ownSigner!.publicKey.hex, approved: 1, approval: mika.approval), wrap: wrap)
        }
        XCTAssertEqual(try ChatCrypto.open(message(wraps["0xaa"]!), host: "pine.example", fid: 7, key: "0xaa", keys: [other, key]).text, "x")
        XCTAssertThrowsError(try ChatCrypto.open(message(wraps["0xbb"]!), host: "pine.example", fid: 7, key: "0xaa", keys: [key]))
        XCTAssertThrowsError(try ChatCrypto.open(message(wraps["0xaa"]!), host: "pine.example", fid: 7, key: "0xaa", keys: [other]))
        XCTAssertThrowsError(try ChatCrypto.open(message(wraps["0xaa"]!), host: "oak.example", fid: 7, key: "0xaa", keys: [key]))
    }

    private func sealedFor(_ index: Int) -> Set<String> { Set((network.messages[index]["wraps"] as! [String: String]).keys) }

    func testANewDeviceIsSaidAndHoldsUpSomeoneVerified() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.say("one", in: id)
        await mika.settled()
        let ghost = try network.ghost(for: 7)
        mika.say("two", in: id)
        await mika.settled()
        XCTAssertEqual(mika.thread(id)?.lines.filter(\.notice).count, 1, "said once")
        XCTAssertTrue(sealedFor(1).contains(ghost), "as on any app that trusts on first use")

        // The codes differ: sana's own phone won't count a device she hasn't accepted.
        let mikas = try await mika.safetyCode(with: 7), sanas = try await sana.safetyCode(with: 3)
        XCTAssertNotEqual(mikas?.digits, sanas?.digits)
        XCTAssertEqual(sana.yourNewDevices, 1)

        // The network hides it while they compare, and brings it back.
        let hidden = network.listed.filter { $0.device["key"] as? String == ghost }
        network.listed.removeAll { $0.device["key"] as? String == ghost }
        let code = try await mika.safetyCode(with: 7), hers = try await sana.safetyCode(with: 3)
        XCTAssertEqual(code?.digits, hers?.digits)
        mika.verify(7, try XCTUnwrap(code))
        XCTAssertTrue(mika.isVerified(7))
        network.listed += hidden
        mika.say("three", in: id)
        await mika.settled()
        XCTAssertEqual(network.messages.count, 2, "nothing went")
        XCTAssertEqual(mika.thread(id)?.lines.last { !$0.notice }?.state, .failed)
        XCTAssertEqual(mika.holding(try XCTUnwrap(mika.thread(id))), [7])
        XCTAssertFalse(mika.isVerified(7))
    }

    func testNothingIsSealedForADeviceThatSaysItsYoursUntilYouSaySo() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let ghost = try network.ghost(for: 3)
        let id = mika.open(with: [7])
        mika.say("one", in: id)
        await mika.settled()
        XCTAssertFalse(sealedFor(0).contains(ghost))
        XCTAssertEqual(mika.yourNewDevices, 1)
        mika.accept(3)
        mika.say("two", in: id)
        await mika.settled()
        XCTAssertTrue(sealedFor(1).contains(ghost))
    }

    func testALineThatDidntGoStaysAndGoesOnce() async throws {
        let (mika, store, membership) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        network.down = true
        mika.say("later", in: id)
        await mika.settled()
        let line = try XCTUnwrap(mika.thread(id)?.lines.first)
        XCTAssertEqual(line.state, .failed)
        network.down = false
        // Kept over a launch.
        let relaunched = again(membership, store)
        relaunched.retry(line.id, in: id)
        await relaunched.settled()
        await relaunched.refresh()
        await sana.refresh()
        XCTAssertEqual(said(sana, id), ["later"])
        XCTAssertEqual(said(relaunched, id), ["later"], "its own copy isn't a second line")
        XCTAssertNil(store.load(.testMember()), "another account reads none of it")
    }

    func testKeysChangeWeeklyAndOldOnesGo() throws {
        let week = ChatKey.rotation
        let first = try ChatKey.rotated([], now: clock)
        XCTAssertTrue(first.isNew)
        XCTAssertFalse(try ChatKey.rotated(first.keys, now: clock + week - 1).isNew)
        let second = try ChatKey.rotated(first.keys, now: clock + week)
        XCTAssertEqual(second.keys.count, 2)
        XCTAssertEqual(second.keys.last, first.keys.first)
        XCTAssertFalse(try ChatKey.rotated(second.keys, now: clock + ChatKey.kept).keys.contains(first.keys[0]))
    }

    func testNobodyToReadItIsSaid() async throws {
        let (mika, _, _) = try phone(3)
        let id = mika.open(with: [7])
        mika.say("hello?", in: id)
        await mika.settled()
        XCTAssertEqual(mika.thread(id)?.lines.first?.state, .failed)
        XCTAssertTrue(mika.problem?.contains("Nobody else") == true)
    }

    // MARK: Files, events, groups and timers

    private static func photo() -> NetworkImage {
        let context = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        return NetworkImage(cgImage: context.makeImage()!, orientation: .up)!
    }

    func testAPhotoArrivesSealedAndOpens() async throws {
        let (mika, mikas, _) = try phone(3), (sana, sanas, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7]), photo = Self.photo()
        mika.send(photo: photo, caption: "the view", in: id)
        await mika.settled()
        let up = try XCTUnwrap(network.files.values.first)
        XCTAssertNil(up.range(of: photo.data.prefix(64)), "the network has none of it")
        XCTAssertEqual((up.count - 28) % ChatCrypto.filePadding, 0, "nor how large it was")
        await sana.refresh()
        let line = try XCTUnwrap(sana.thread(id)?.lines.first), file = try XCTUnwrap(line.file)
        XCTAssertEqual(line.text, "the view")
        XCTAssertEqual(sana.opened(file), photo.data)

        mika.unsend(line.id, in: id)
        await mika.settled()
        await sana.refresh()
        XCTAssertNil(sanas.sealedFile(file.hash), "unsent, it goes from every phone")
        XCTAssertNil(mikas.sealedFile(file.hash))
    }

    func testAnotherFileInAPhotosPlaceIsRefused() async throws {
        let (mika, _, _) = try phone(3), (sana, sanas, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.send(photo: Self.photo(), in: id)
        await mika.settled()
        for key in network.files.keys { network.files[key] = Data(count: 40_000) }
        await sana.refresh()
        let file = try XCTUnwrap(sana.thread(id)?.lines.first?.file)
        XCTAssertNil(sana.opened(file))
        XCTAssertNil(sanas.sealedFile(file.hash))
    }

    func testAPhotoThatDidntGoIsSentAgainWhole() async throws {
        let (mika, store, membership) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        network.down = true
        mika.send(photo: Self.photo(), in: id)
        await mika.settled()
        network.down = false
        let relaunched = again(membership, store)
        relaunched.retry(try XCTUnwrap(relaunched.thread(id)?.lines.first?.id), in: id)
        await relaunched.settled()
        await sana.refresh()
        XCTAssertNotNil(try sana.opened(XCTUnwrap(sana.thread(id)?.lines.first?.file)))
    }

    func testMessagesDisappearFromBothPhones() async throws {
        let (mika, mikas, mikaIs) = try phone(3), (sana, sanas, sanaIs) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.say("stays", in: id)
        mika.setTimer(3_600, in: id)
        mika.say("goes", in: id)
        mika.send(photo: Self.photo(), in: id)
        await mika.settled()
        await sana.refresh()
        XCTAssertEqual(sana.thread(id)?.timer, 3_600)
        // Her answer takes the chat's time too.
        sana.say("hers goes", in: id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(network.messages.compactMap { $0["keep"] as? Int }, [3_600, 3_600, 3_600], "the network lets them go as well")
        for (store, membership) in [(mikas, mikaIs), (sanas, sanaIs)] {
            XCTAssertEqual(said(again(membership, store, at: clock + 3_599), id).count, 4)
            let later = again(membership, store, at: clock + 3_600)
            XCTAssertEqual(said(later, id), ["stays"])
            XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.files.path())) ?? [], [])
        }
    }

    func testAGroupsNameIsTheNewestWhateverOrderItComesIn() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7), (dave, _, _) = try phone(9)
        for phone in [mika, sana, dave] { await phone.refresh() }
        let id = mika.open(with: [7, 9])
        mika.name(id, "Bridge club", picture: Data([1, 2, 3]))
        await mika.settled()
        for phone in [sana, dave] {
            await phone.refresh()
            XCTAssertEqual(phone.thread(id)?.name, "Bridge club")
            XCTAssertEqual(phone.thread(id)?.picture, Data([1, 2, 3]))
        }
        let pair = mika.open(with: [7])
        mika.name(pair, "not a group", picture: nil)
        XCTAssertNil(mika.thread(pair)?.name)
    }

    func testAnEventGathersAnswers() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.send(event: "Dinner", at: clock + 86_400, place: "Mika’s", in: id)
        await mika.settled()
        await sana.refresh()
        let event = try XCTUnwrap(sana.thread(id)?.lines.first)
        XCTAssertEqual([event.text, event.place], ["Dinner", "Mika’s"])
        XCTAssertEqual(event.rsvps, [3: "yes"])
        sana.answer(event.id, "maybe", in: id)
        sana.answer(event.id, "no", in: id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(mika.thread(id)?.lines.first?.rsvps, [3: "yes", 7: "no"])
    }

    func testReadingAndTypingAreSaidOnlyByThoseWhoTurnThemOn() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh(); phone.tells = { ChatTells() } }
        let id = mika.open(with: [7])
        mika.say("hi", in: id)
        await mika.settled()
        await sana.refresh()
        sana.onScreen = id
        sana.typing(in: id)
        await sana.settled()
        XCTAssertEqual(network.messages.count, 1)
        sana.onScreen = nil

        for phone in [mika, sana] { phone.tells = { ChatTells(reads: true, typing: true) } }
        mika.say("still there?", in: id)
        await mika.settled()
        await sana.refresh()
        sana.onScreen = id
        await sana.settled()
        await mika.refresh()
        let thread = try XCTUnwrap(mika.thread(id))
        XCTAssertEqual(mika.readers(of: thread.lines.last!, in: thread), [7])
        mika.hear("typing \(id) 7")
        XCTAssertEqual(mika.typists[id]?.keys.map { $0 }, [7])
        mika.hear("typing \(id) 9")
        XCTAssertEqual(mika.typists[id]?.count, 1, "nobody outside the chat")
    }

    func testChatsKeptByTheLastVersionStillRead() throws {
        let old = #"{"id":"0x01","fid":3,"time":5,"text":"hi","reactions":[],"unsent":false,"state":"sent","unconfirmed":false,"notice":false}"#
        XCTAssertEqual(try JSONDecoder().decode(ChatLine.self, from: Data(old.utf8)).text, "hi")
        let thread = #"{"id":"0x02","members":[3,7],"lines":[\#(old)],"unread":1}"#
        XCTAssertEqual(try JSONDecoder().decode(ChatThread.self, from: Data(thread.utf8)).unread, 1)
    }

    // MARK: Backups

    func testARecoveryCodeReadsBackHoweverItsTyped() throws {
        for _ in 0..<50 {
            let code = ChatBackup.newCode(), text = ChatBackup.text(code)
            XCTAssertEqual(text.count, 39)
            XCTAssertEqual(try ChatBackup.code(text), code)
            XCTAssertEqual(try ChatBackup.code(text.lowercased().replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "l").replacingOccurrences(of: " ", with: "-")), code)
        }
        XCTAssertThrowsError(try ChatBackup.code("ABCD"))
    }

    func testANewPhoneGetsItsChatsBackWithTheCodeAlone() async throws {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        let id = mika.open(with: [7])
        mika.say("keep this", in: id)
        await mika.settled()
        mika.verify(7, try await XCTUnwrapAsync(await mika.safetyCode(with: 7)))
        mika.setTimer(3_600, in: id)
        mika.say("not this", in: id)
        await mika.settled()
        let code = try await mika.startBackups()
        XCTAssertNil(network.backups[3]?.range(of: Data("keep this".utf8)))

        let (new, _, _) = try phone(3)
        await new.refresh()
        do {
            try await new.restore(ChatBackup.text(ChatBackup.newCode()))
            XCTFail("opened with another code")
        } catch { XCTAssertEqual(error as? ChatBackup.Problem, .wrongCode) }
        try await new.restore(code.lowercased())
        XCTAssertEqual(said(new, id), ["keep this"])
        XCTAssertTrue(new.isVerified(7))
        XCTAssertEqual(new.recoveryCode, code)
        new.say("back", in: id)
        await new.settled()
        XCTAssertEqual(new.thread(id)?.lines.last?.state, .sent)
        XCTAssertEqual(new.yourNewDevices, 1, "the old phone isn't trusted until you say so")

        // Restoring again doubles nothing.
        try await new.restore(code)
        XCTAssertEqual(said(new, id), ["keep this", "back"])
        try await new.stopBackups()
        XCTAssertNil(network.backups[3])
    }

    private func XCTUnwrapAsync<Value>(_ value: Value?) throws -> Value { try XCTUnwrap(value) }

    func testAScannedCodeIsTheirsAnothersOrNoneAtAll() throws {
        let digits = "12345 67890"
        XCTAssertEqual(SafetyQR.matches(SafetyQR.text(digits), digits), true)
        XCTAssertEqual(SafetyQR.matches(SafetyQR.text("12345 67891"), digits), false)
        XCTAssertNil(SafetyQR.matches("https://example.com", digits))
        XCTAssertNotNil(SafetyQR.image(digits))
    }

    // MARK: Polls, edits, pins and the rest

    private func pair() async throws -> (NetworkChats, NetworkChats, String) {
        let (mika, _, _) = try phone(3), (sana, _, _) = try phone(7)
        for phone in [mika, sana] { await phone.refresh() }
        return (mika, sana, mika.open(with: [7]))
    }

    func testAPollCountsEachPersonOnce() async throws {
        let (mika, sana, id) = try await pair()
        mika.send(poll: "Where?", options: ["Here", " ", "There"], many: false, in: id)
        await mika.settled()
        await sana.refresh()
        let poll = try XCTUnwrap(sana.thread(id)?.lines.first)
        XCTAssertEqual(poll.options, ["Here", "There"])
        sana.vote(0, on: poll.id, in: id)
        sana.vote(1, on: poll.id, in: id)
        mika.vote(1, on: poll.id, in: id)
        await sana.settled()
        await mika.settled()
        await mika.refresh()
        XCTAssertEqual(mika.thread(id)?.lines.first?.votes, [3: [1], 7: [1]])
        mika.vote(1, on: poll.id, in: id)
        XCTAssertEqual(mika.thread(id)?.lines.first?.votes, [7: [1]], "the same again takes it back")

        mika.send(poll: "Any?", options: ["A", "B", "C"], many: true, in: id)
        let any = try XCTUnwrap(mika.thread(id)?.lines.last)
        mika.vote(2, on: any.id, in: id)
        mika.vote(0, on: any.id, in: id)
        XCTAssertEqual(mika.thread(id)?.lines.last?.votes, [3: [0, 2]])
        XCTAssertFalse(ChatWords(kind: .poll, text: "x", options: ["same", "same"]).isSound)
        XCTAssertFalse(ChatWords(kind: .vote, target: "0x01", picks: [1, 1]).isSound)
    }

    func testOnlyItsAuthorEditsALine() async throws {
        let (mika, sana, id) = try await pair()
        mika.say("teh", in: id)
        await mika.settled()
        await sana.refresh()
        let line = try XCTUnwrap(sana.thread(id)?.lines.first?.id)
        sana.edit(line, to: "not hers", in: id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(said(mika, id), ["teh"])
        mika.edit(line, to: "the", in: id)
        await mika.settled()
        await sana.refresh()
        XCTAssertEqual(said(sana, id), ["the"])
        XCTAssertNotNil(sana.thread(id)?.lines.first?.edited)
    }

    func testAPinIsEveryonesAndGoesWithItsMessage() async throws {
        let (mika, sana, id) = try await pair()
        mika.say("address", in: id)
        await mika.settled()
        await sana.refresh()
        let line = try XCTUnwrap(sana.thread(id)?.lines.first?.id)
        sana.pin(line, true, in: id)
        await sana.settled()
        await mika.refresh()
        XCTAssertEqual(mika.thread(id)?.pin, line)
        mika.unsend(line, in: id)
        await mika.settled()
        await sana.refresh()
        XCTAssertNil(sana.thread(id)?.pin)
    }

    func testForwardingAPhotoSealsItAfresh() async throws {
        let (mika, sana, id) = try await pair()
        let (dave, _, _) = try phone(9)
        await dave.refresh()
        mika.send(photo: Self.photo(), in: id)
        await mika.settled()
        let other = mika.open(with: [9]), line = try XCTUnwrap(mika.thread(id)?.lines.first)
        mika.forward(line, to: other)
        await mika.settled()
        await dave.refresh()
        let arrived = try XCTUnwrap(dave.thread(other)?.lines.first?.file)
        XCTAssertNotEqual(arrived.key, line.file?.key)
        XCTAssertNotEqual(arrived.hash, line.file?.hash)
        XCTAssertNotNil(dave.opened(arrived))
        _ = sana
    }

    func testSearchDraftsAndChatsKeptOnTop() async throws {
        let (mika, _, id) = try await pair()
        mika.say("the Old Bridge at nine", in: id)
        mika.say("something else", in: id)
        await mika.settled()
        XCTAssertEqual(mika.search("bridge old").map(\.line.text), ["the Old Bridge at nine"])
        XCTAssertTrue(mika.search("  ").isEmpty)
        mika.keepDraft("half a th", in: id)
        XCTAssertEqual(mika.thread(id)?.draft, "half a th")
        mika.keepOnTop(id, true)
        XCTAssertEqual(mika.threads.first?.id, id)
    }

    func testASilentMessageTellsTheNetworkToNotifyNobody() async throws {
        let (mika, _, id) = try await pair()
        mika.say("shh", in: id, silent: true)
        mika.say("hey", in: id)
        await mika.settled()
        XCTAssertEqual(network.messages.map { $0["quiet"] as? Bool }, [true, nil])
    }

    func testALinkIsOnlyAnAddressYouCanRead() {
        let links = { (text: String) in ChatText.shown(text).runs.compactMap(\.link?.absoluteString) }
        XCTAssertEqual(links("see https://example.com/a now"), ["https://example.com/a"])
        let trick = ChatText.shown("[https://bank.example](https://evil.example)")
        XCTAssertTrue(String(trick.characters).contains("evil.example"), "the real address shows")
        XCTAssertEqual(links("javascript:alert(1)"), [])
        XCTAssertEqual(String(ChatText.shown("**loud**").characters), "loud")
    }
}
