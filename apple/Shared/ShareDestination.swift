import CoreGraphics
import CryptoKit
import Foundation

/// Only current, approved posting sessions. Device keys, approvals and PQ seeds stay in the app.
/// The app can write the share extension's own Keychain group. Notify and Live cannot read it.
struct ShareDestination: Codable, Equatable, Identifiable, Sendable {
    let host: String
    let title: String
    let username: String?
    let fid: UInt64
    let key: Data
    let token: String
    let expires: Int64
    var id: String { host }

    private static var defaults: UserDefaults? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "FatlineAppGroup") as? String, group.hasPrefix("group.") else { return nil }
        return UserDefaults(suiteName: group)
    }

    // The install marker goes away on uninstall even if Keychain items survive.
    private static let marker = "shareInstallation"
    private struct Saved: Codable {
        let installation: String
        let destinations: [ShareDestination]
    }

    private static var store: KeychainValue<Saved> {
        KeychainValue(account: "share-v1", service: "Fatline Share",
                      accessGroup: Bundle.main.object(forInfoDictionaryKey: "FatlineShareGroup") as? String)
    }

    #if !FATLINE_SHARE
    private static let updates = DispatchQueue(label: "Fatline.ShareDestinations")

    static func sync(_ memberships: [NetworkMembership], selected: String?, initial: Bool = false) {
        guard DevProfile.suffix.isEmpty else { return }
        let destinations = memberships.compactMap { membership -> ShareDestination? in
            guard membership.status == .approved, let token = membership.token, let expires = membership.expires else { return nil }
            return ShareDestination(host: membership.host, title: membership.title, username: membership.username,
                                    fid: membership.fid, key: membership.key, token: token, expires: expires)
        }.sorted { $0.host == selected && $1.host != selected }
        // Keep the launch path free of an extra Keychain read and write.
        if initial { updates.async { save(destinations) } }
        // Drain earlier writes before returning from an account change or sign-out.
        else { updates.sync { save(destinations) } }
    }

    private static func save(_ destinations: [ShareDestination]) {
        guard let defaults, let group = store.accessGroup, group.hasSuffix(".share") else { return }
        guard !destinations.isEmpty else {
            defaults.removeObject(forKey: marker)
            try? store.remove()
            return
        }
        guard load() != destinations else { return }
        let installation = UUID().uuidString
        do {
            try store.save(Saved(installation: installation, destinations: destinations))
            defaults.set(installation, forKey: marker)
        } catch {
            defaults.removeObject(forKey: marker)
        }
    }
    #endif

    static func load() -> [ShareDestination] {
        guard let installation = defaults?.string(forKey: marker),
              let saved = try? store.load(), saved.installation == installation else { return [] }
        return saved.destinations
    }

    /// Resolve the membership again on Post, in case Fatline signed out or changed accounts meanwhile.
    func current() throws -> Self {
        guard let match = Self.load().first(where: { $0.host == host && $0.fid == fid && $0.key == key }),
              match.expires > Int64(Date.now.timeIntervalSince1970) else {
            throw PostingError.rejected("Open Fatline and sign in to \(title), then share again.")
        }
        return match
    }

    struct Payload: Sendable {
        var text = ""
        var link: URL?
        var image: NetworkImage?
        var title: String?
        var artwork: CGImage?

        func content(note: String) -> (text: String, link: String?) {
            var parts = [note, text].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            var attachment: String?
            if let url = link?.absoluteString {
                if url.hasPrefix("https://"), url.utf8.count <= 256 { attachment = url }
                else { parts.append(url) }
            }
            return (parts.joined(separator: "\n\n"), attachment)
        }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    /// The caller keeps the signed bytes until the server acknowledges them. A retry after a lost
    /// response can only submit the same post, even if the clock has moved on.
    func prepare(_ payload: Payload, note: String, transport: Transport = HTTP.load) async throws -> SnapchainMessage {
        let content = payload.content(note: note)
        guard content.text.count <= NetworkMessages.maxCharacters, content.text.utf8.count <= NetworkMessages.maxTextBytes else {
            throw PostingError.rejected("Shorten the note or shared text before posting.")
        }
        var embeds: [NetworkMessages.Embed] = []
        if let image = payload.image {
            let data = try await send("media", bytes: image.data, type: image.type, transport: transport)
            let uploaded = try JSONDecoder().decode(NetworkMessages.Uploaded.self, from: data)
            guard uploaded.isOwnLink(on: host) else {
                throw PostingError.rejected("The network returned an invalid photo link.")
            }
            embeds.append(.link(uploaded.url))
        }
        if let url = content.link { embeds.append(.link(url)) }
        return try NetworkMessages.post(fid: fid, text: content.text, handles: [:], embeds: embeds,
                                        key: Curve25519.Signing.PrivateKey(rawRepresentation: key))
    }

    func post(_ message: SnapchainMessage, transport: Transport = HTTP.load) async throws {
        struct Answer: Decodable { let hash: String }
        let data = try await send("messages", bytes: message.bytes, type: "application/octet-stream", transport: transport)
        guard try JSONDecoder().decode(Answer.self, from: data).hash == message.hash else {
            throw PostingError.rejected("Couldn’t confirm the post. Retry to check it.")
        }
    }

    private func send(_ path: String, bytes: Data, type: String, transport: Transport) async throws -> Data {
        var request = URLRequest(url: NetworkMessages.origin(host).appending(path: "api/v1/\(path)"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(NetworkMessages.appHeader, forHTTPHeaderField: "fatline-app")
        request.setValue("left-farcaster,pq", forHTTPHeaderField: "fatline-features")
        if path == "media", let preview = ThumbHash.encode(data: bytes) {
            request.setValue(preview, forHTTPHeaderField: "x-fatline-thumbhash")
        }
        request.httpBody = bytes
        request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        request.setValue(type, forHTTPHeaderField: "content-type")
        let (data, status) = try await transport(request)
        if status == 401 { throw PostingError.rejected("Open Fatline to refresh your sign-in, then retry.") }
        guard (200...299).contains(status) else {
            struct Refusal: Decodable { let message: String }
            let reason = try? JSONDecoder().decode(Refusal.self, from: data)
            throw PostingError.rejected(reason?.message ?? "Couldn’t post to \(title). Try again.")
        }
        return data
    }
}
