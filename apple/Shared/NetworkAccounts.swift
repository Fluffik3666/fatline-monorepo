import CryptoKit
import Foundation

// Accounts a network keeps itself and passkeys (docs/NETWORK.md, Accounts and Passkeys). An account is opened
// on the web with a passkey; the app signs in with that passkey, which lets a device key for that network in,
// and from there the device approves a network key and signs in.

/// What approves this device's network keys on one network: the device key the network took for it.
struct NetworkDeviceSigner: Sendable {
    let fid: UInt64
    /// The private key, raw.
    let key: Data
    /// The 32-byte ML-DSA-65 seed kept beside `key`, when this device has one.
    var pqSeed: Data? = nil
    /// Whether the network has recorded this device's ML-DSA-65 hash.
    var pqOn: Bool = false

    var signingKey: Curve25519.Signing.PrivateKey {
        get throws { try Curve25519.Signing.PrivateKey(rawRepresentation: key) }
    }

    var publicKey: Data {
        get throws { try signingKey.publicKey.rawRepresentation }
    }
}

extension NetworkMembership {
    /// The key that approves this device's network keys here, when it's this network's own.
    var ownSigner: NetworkDeviceSigner? {
        ownDeviceKey.map { NetworkDeviceSigner(fid: fid, key: $0, pqSeed: ownDevicePqSeed, pqOn: devicePqOn == true) }
    }
}

extension NetworkMessages {
    /// What a device signs with its key when a passkey lets it in: it holds the key, and this is its
    /// answer to `request`, the passkey's challenge. With `pq`, the PQ text signed by its ML-DSA-65 key.
    static func deviceText(host: String, deviceKey: Data, request: String, pq: Data? = nil) -> String {
        var lines = ["Fatline device", "network: \(host)", "key: \(deviceKey.hex)"]
        if let pq { lines.append("pq: \(pq.hex)") }
        lines.append("request: \(request)")
        return lines.joined(separator: "\n")
    }

    /// What a device signs to open an account as `username`. With `pq`, the PQ text signed by its ML-DSA-65 key.
    static func accountText(host: String, username: String, deviceKey: Data, issued: Int64, pq: Data? = nil) -> String {
        var lines = ["Fatline account", "network: \(host)", "username: \(username)", "key: \(deviceKey.hex)"]
        if let pq { lines.append("pq: \(pq.hex)") }
        lines.append("issued: \(issued)")
        return lines.joined(separator: "\n")
    }
}

/// What `GET /` says a network does. `accounts`: invites open accounts it keeps, and a passkey signs a new
/// device in; it implies `passkeys`. `passkeys` alone: members can make, list and remove passkeys.
/// `fatlineAccount`: the Fatline passkey works there. `oldPasskeysOff`: the network's own no longer do.
struct NetworkRootFlags: Decodable, Equatable, Sendable {
    let accounts: Bool
    let passkeys: Bool
    let fatlineAccount: Bool
    let oldPasskeysOff: Bool

    init(accounts: Bool, passkeys: Bool, fatlineAccount: Bool = false, oldPasskeysOff: Bool = false) {
        self.accounts = accounts
        self.passkeys = passkeys
        self.fatlineAccount = fatlineAccount
        self.oldPasskeysOff = oldPasskeysOff
    }

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case accounts, passkeys, fatlineAccount, oldPasskeysOff }
        let container = try decoder.container(keyedBy: Keys.self)
        accounts = (try? container.decodeIfPresent(Bool.self, forKey: .accounts)) == true
        passkeys = accounts || (try? container.decodeIfPresent(Bool.self, forKey: .passkeys)) == true
        fatlineAccount = (try? container.decodeIfPresent(Bool.self, forKey: .fatlineAccount)) == true
        oldPasskeysOff = (try? container.decodeIfPresent(Bool.self, forKey: .oldPasskeysOff)) == true
    }
}

/// What a network says of itself before anyone signs in: its name, and links to its pictures. `GET /` has them
/// only where the network shows them to anyone, and `GET /invites/<code>` to whoever holds a good invite.
struct NetworkLook: Decodable, Equatable, Sendable {
    var name: String?
    var icon: String?
    var iconDark: String?

    /// The same with full links, only ever to the network's own pictures.
    func on(_ host: String) -> NetworkLook {
        func link(_ given: String?) -> String? {
            guard let given, NetworkLimits.fits(given, NetworkLimits.addressBytes) else { return nil }
            let origin = NetworkMessages.origin(host)
            guard let url = URL(string: given, relativeTo: origin)?.absoluteURL, url.scheme == origin.scheme,
                  url.host() == origin.host(), url.port == origin.port else { return nil }
            return url.absoluteString
        }
        return NetworkLook(name: name, icon: link(icon), iconDark: link(icon) == nil ? nil : link(iconDark))
    }
}

/// What `POST /fatline-account/check` answers someone with an invite: they're a member already, or what opens
/// an account there for ten minutes, from this device alone.
enum FatlineJoinCheck: Decodable, Sendable {
    case member(NetworkAccount)
    case open(joinPass: String)

    init(from decoder: Decoder) throws {
        enum Keys: String, CodingKey { case signedIn, joinPass }
        let container = try decoder.container(keyedBy: Keys.self)
        if let account = try container.decodeIfPresent(NetworkAccount.self, forKey: .signedIn) {
            self = .member(account)
        } else {
            self = .open(joinPass: try container.decode(String.self, forKey: .joinPass))
        }
    }
}

/// What `POST /passkeys/signin` answers: who the device is now.
struct NetworkAccount: Decodable, Equatable, Sendable {
    let fid: UInt64
    let username: String
    let role: String
    /// True when the network recorded the device's ML-DSA-65 key hash.
    var pq: Bool? = nil
}

/// `POST /passkeys/options`: what the passkey sheet takes to make one, bytes as base64url.
struct PasskeyMakeOptions: Decodable, Sendable {
    struct Party: Decodable, Sendable { let id: String; let name: String }
    struct User: Decodable, Sendable { let id: String; let name: String; let displayName: String }
    struct Credential: Decodable, Sendable { let type: String; let id: String }

    let challenge: String
    let rp: Party
    let user: User
    var excludeCredentials: [Credential]?
    /// For a Fatline passkey: the new account's ID, to send back with it.
    var account: String? = nil
}

/// `POST /passkeys/signin/options`: what the passkey sheet takes to use one. The challenge is for one
/// device key alone. `POST /passkeys/check/options` answers the same, with the member's own passkeys
/// in `allowCredentials`, which the sheet offers and no other.
struct PasskeyUseOptions: Decodable, Sendable {
    struct Credential: Decodable, Equatable, Sendable { let type: String; let id: String }

    let challenge: String
    let rpId: String
    var allowCredentials: [Credential]? = nil
}

/// A check that didn't come out, with how.
struct PasskeyCheckFailure: Error, Equatable {
    let result: PasskeyCheckResult
}

/// What `POST /passkeys/check` answers: the passkey that answered, and when the network saw it.
struct PasskeyChecked: Decodable, Equatable, Sendable {
    let id: String
    let used: Int64
}

/// How a passkey check came out, in the words Settings › Passkeys shows.
enum PasskeyCheckResult: Equatable, Sendable {
    case works
    /// The network didn't take the answer (401 `passkey-refused`).
    case refused
    /// The passkey isn't the member's any more, or the network has none for them (404).
    case gone
    /// A network from before checks (404 on the options).
    case notYet
    /// The network's own words.
    case failed(String)

    func words(network: String) -> String {
        switch self {
        case .works: "It works. \(network) checked it just now."
        case .refused: "\(network) couldn’t check that passkey. Remove it and save a new one."
        case .gone: "That passkey isn’t on \(network) any more."
        case .notYet: "This network can’t check passkeys yet."
        case .failed(let words): words
        }
    }

    /// What a failed step of the check means. The options: 404 is a network from before checks, or one
    /// that says this member has none left. The answer: 404 is a passkey that's gone, and a 401 means
    /// "remove it" only when the network itself says the passkey doesn't check out or was copied. A
    /// check left too long, a session that ended, or a page in front of the network show their own
    /// words, since the passkey may be fine.
    static func from(_ error: any Error, atOptions: Bool, hasPasskeys: Bool) -> PasskeyCheckResult {
        let refusal = error as? NetworkRefusal
        let status: Int?
        let message: String
        switch error {
        case NetworkError.server(let code, let words): (status, message) = (code, words)
        default: (status, message) = (refusal?.status, refusal?.message ?? "")
        }
        switch (status, atOptions) {
        case (404?, true): return !hasPasskeys || message.contains("No passkey") ? .gone : .notYet
        case (401?, false) where refusal?.code == "passkey-refused" && (message.contains("check out") || message.contains("copied")): return .refused
        case (404?, false): return .gone
        default: return .failed(error.localizedDescription)
        }
    }
}

/// What the passkey sheet answered on making one, as `POST /passkeys` takes it.
struct PasskeyMade: Sendable {
    let clientDataJSON: Data
    let attestationObject: Data
    var credentialID: Data? = nil
}

/// What the passkey sheet answered on using one, as `POST /passkeys/signin` takes it.
struct PasskeyAssertion: Sendable {
    let id: Data
    let clientDataJSON: Data
    let authenticatorData: Data
    let signature: Data

    /// As networks and the account service take it.
    var fields: [String: String] {
        ["id": id.base64URL, "clientDataJSON": clientDataJSON.base64URL,
         "authenticatorData": authenticatorData.base64URL, "signature": signature.base64URL]
    }
}

extension PasskeyAssertion {
    /// The answer a network's `/app-signin` page hands back:
    /// `fatline://signedin?network=&id=&clientDataJSON=&authenticatorData=&signature=`, base64url.
    init?(callback: URL) {
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "fatline", parts.host?.lowercased() == "signedin" else { return nil }
        func field(_ name: String) -> Data? {
            parts.queryItems?.first { $0.name == name }?.value.flatMap { Data(base64URL: $0, maxCharacters: 8192) }
        }
        guard let id = field("id"), let clientDataJSON = field("clientDataJSON"),
              let authenticatorData = field("authenticatorData"), let signature = field("signature") else { return nil }
        self.init(id: id, clientDataJSON: clientDataJSON, authenticatorData: authenticatorData, signature: signature)
    }
}

/// One of this member's passkeys on a network (`GET /passkeys`).
struct NetworkPasskey: Decodable, Hashable, Identifiable, Sendable {
    let id: String
    var label: String?
    let added: Int64
    var used: Int64?
}

extension Data {
    /// base64url without padding, as the network takes passkey answers.
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension NetworkClient {
    /// The domain this build's entitlements name for passkeys and links: the `FATLINE_ASSOCIATED_DOMAIN`
    /// build setting, as `FatlineAssociatedDomain` in Info.plist (`*.example.com` unless the build sets
    /// its own). Nil when the build sets none.
    static let associatedDomain: String? = Bundle.main.object(forInfoDictionaryKey: "FatlineAssociatedDomain") as? String

    /// Whether the app's own passkey sheet serves `host`, with no port: under `domain` when it starts
    /// `*.` (`webcredentials:*.example.com` covers `social.example.com`), or `domain` itself when it
    /// doesn't. Any other host needs the system's web sheet.
    static func ownPasskeySheetServes(_ host: String, domain: String? = NetworkClient.associatedDomain) -> Bool {
        guard var domain = domain?.trimmingCharacters(in: .whitespaces).lowercased(), !domain.isEmpty else { return false }
        let name = host.lowercased()
        guard !name.contains(":") else { return false }
        guard domain.hasPrefix("*.") else { return name == domain }
        domain.removeFirst(2)
        return !domain.isEmpty && name.hasSuffix("." + domain)
    }

    /// A host's name without any `:port`, as WebAuthn `rpId` carries it.
    static func rpIdHost(_ host: String) -> String {
        host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
    }

    /// A client for routes anyone may call, before this device is anyone's.
    static func anyone(_ host: String, transport: @escaping Transport) -> NetworkClient {
        NetworkClient(membership: NetworkMembership(host: host, fid: 0, key: Data(), issued: 0, approval: "", status: .pending),
                      transport: transport)
    }

    /// `GET /`: whether the network keeps accounts of its own. An older network says nothing of it.
    static func keepsAccounts(host: String, transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> Bool {
        try await rootFlags(host: host, transport: transport).accounts
    }

    /// `GET /`: what the network says it does, before anyone signs in. An older network says neither.
    static func rootFlags(host: String, transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkRootFlags {
        try await anyone(host, transport: transport).call("GET", "", signedIn: false)
    }

    /// `POST /passkeys/signin/options`: what the passkey sheet takes, for the device key that wants in.
    static func passkeySignInOptions(host: String, deviceKey: Data,
                                     transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> PasskeyUseOptions {
        let options: PasskeyUseOptions = try await anyone(host, transport: transport)
            .call("POST", "passkeys/signin/options", json: ["deviceKey": deviceKey.hex], signedIn: false)
        // A passkey belongs to the network's host: one for any other would sign in somewhere else.
        guard options.rpId == rpIdHost(host), Data(base64URL: options.challenge, maxCharacters: 512) != nil else { throw unreadable }
        return options
    }

    /// `POST /passkeys/signin`: the passkey's answer, and the new device key's own signature over the
    /// challenge, so nobody is handed a key they don't hold. Answers whose device it is now.
    static func passkeySignIn(host: String, challenge: String, assertion: PasskeyAssertion, deviceKey: Curve25519.Signing.PrivateKey,
                              devicePqKey: PQKey? = nil,
                              transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkAccount {
        let body = try assertion.fields.merging(deviceFields(host: host, request: challenge, deviceKey: deviceKey, devicePqKey: devicePqKey)) { $1 }
        return try await anyone(host, transport: transport).accountAnswer("passkeys/signin", body)
    }

    /// `POST /fatline-account/signin`: a pass from the account service in place of a passkey's answer, and
    /// the device key's signature over it. The network asks the service whose it is.
    static func fatlineSignIn(host: String, pass: String, deviceKey: Curve25519.Signing.PrivateKey, devicePqKey: PQKey? = nil,
                              transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkAccount {
        var body = try deviceFields(host: host, request: pass, deviceKey: deviceKey, devicePqKey: devicePqKey)
        body["pass"] = pass
        return try await anyone(host, transport: transport).accountAnswer("fatline-account/signin", body)
    }

    /// `GET /`: the network's name and picture, where it shows them to anyone.
    static func look(host: String, transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkLook {
        let look: NetworkLook = try await anyone(host, transport: transport).call("GET", "", signedIn: false)
        return look.on(host)
    }

    /// `GET /invites/<code>`: the network an invite is for. A dead invite throws the network's own words.
    static func look(host: String, invite code: String, transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkLook {
        let look: NetworkLook = try await anyone(host, transport: transport).answer("GET", "invites/\(code)", nil)
        return look.on(host)
    }

    /// `POST /fatline-account/check`: a `join` pass from the account service, for someone with an invite.
    static func fatlineCheck(host: String, pass: String, deviceKey: Curve25519.Signing.PrivateKey, devicePqKey: PQKey? = nil,
                             transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> FatlineJoinCheck {
        var body = try deviceFields(host: host, request: pass, deviceKey: deviceKey, devicePqKey: devicePqKey)
        body["pass"] = pass
        let checked: FatlineJoinCheck = try await anyone(host, transport: transport).answer("POST", "fatline-account/check", body)
        switch checked {
        case .member(let account): guard usable(account) else { throw unreadable }
        case .open(let joinPass): guard !joinPass.isEmpty, NetworkLimits.fits(joinPass, 1024) else { throw unreadable }
        }
        return checked
    }

    /// `POST /accounts`: opens an account as `username` with an invite and what `fatlineCheck` answered. Sent
    /// again by the same device, it's answered the same.
    static func openAccount(host: String, invite: String, username: String, joinPass: String, deviceKey: Curve25519.Signing.PrivateKey,
                            devicePqKey: PQKey? = nil, now: Date = .now,
                            transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkAccount {
        // The network checks the signature over the name as it keeps it.
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let publicKey = deviceKey.publicKey.rawRepresentation
        let issued = Int64(now.timeIntervalSince1970)
        let text = NetworkMessages.accountText(host: host, username: username, deviceKey: publicKey, issued: issued)
        var body: [String: Any] = ["invite": invite, "username": username, "deviceKey": publicKey.hex, "issued": issued,
                                   "signature": try deviceKey.signature(for: Data(text.utf8)).hex, "fatline": ["joinPass": joinPass]]
        if let devicePqKey {
            body["devicePqKey"] = devicePqKey.publicKey.hex
            body["devicePqSignature"] = try devicePqKey.sign(
                NetworkMessages.accountText(host: host, username: username, deviceKey: publicKey, issued: issued, pq: devicePqKey.hash)).hex
        }
        return try await anyone(host, transport: transport).accountAnswer("accounts", body)
    }

    /// A new device key and its own signature over `request`, so nobody is handed a key they don't hold.
    private static func deviceFields(host: String, request: String, deviceKey: Curve25519.Signing.PrivateKey,
                                     devicePqKey: PQKey?) throws -> [String: String] {
        let publicKey = deviceKey.publicKey.rawRepresentation
        let text = NetworkMessages.deviceText(host: host, deviceKey: publicKey, request: request)
        var fields = ["deviceKey": publicKey.hex, "deviceSignature": try deviceKey.signature(for: Data(text.utf8)).hex]
        if let devicePqKey {
            let pqText = NetworkMessages.deviceText(host: host, deviceKey: publicKey, request: request, pq: devicePqKey.hash)
            fields["devicePqKey"] = devicePqKey.publicKey.hex
            fields["devicePqSignature"] = try devicePqKey.sign(pqText).hex
        }
        return fields
    }

    /// Finishes signing in once the network knows `deviceKey` belongs to `fid`: joins a fresh network key
    /// and starts a session. Retries once if the network key wasn't recognized.
    static func joinWithDeviceKey(host: String, fid: UInt64, username: String?, deviceKey: Curve25519.Signing.PrivateKey,
                                  devicePqKey: PQKey? = nil, devicePqOn: Bool = false,
                                  transport: @escaping Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkMembership {
        let signer = NetworkDeviceSigner(fid: fid, key: deviceKey.rawRepresentation, pqSeed: devicePqKey?.seed, pqOn: devicePqOn)
        for attempt in 0..<2 {
            do {
                var membership = try await joinTellingPush(host: host, signer: signer, push: nil,
                                                           transport: transport).membership
                if membership.status == .approved {
                    membership = try await NetworkClient(membership: membership, transport: transport).signIn()
                }
                if membership.status == .refused {
                    throw NetworkRefusal(status: 403, code: "refused",
                                         message: username.map { "The network refused @\($0) on this device." }
                                             ?? "The network refused this device.")
                }
                membership.username = username
                membership.accounts = true
                return membership
            } catch let refusal as NetworkRefusal where refusal.networkKeyUnknown && attempt == 0 {
                continue
            }
        }
        throw NetworkError.server(status: 0, message: "The network didn’t take this device’s key. Try again.")
    }

    /// An answer naming who the device is. What the network turns down is thrown as a `NetworkRefusal`,
    /// in its own words and code, a `401` included: here it means a signature or clock that's off, not a
    /// session that ended. Not reaching it is `NetworkError.unreachable`, as everywhere.
    private func accountAnswer(_ path: String, _ body: [String: Any]) async throws -> NetworkAccount {
        let account: NetworkAccount = try await answer("POST", path, body)
        guard Self.usable(account) else { throw Self.unreadable }
        return account
    }

    private static func usable(_ account: NetworkAccount) -> Bool {
        account.fid > 0 && NetworkLimits.fits(account.username, NetworkLimits.usernameBytes)
    }

    private func answer<Answer: Decodable>(_ method: String, _ path: String, _ body: [String: Any]?) async throws -> Answer {
        let (data, response) = try await send(method, path, json: body, token: nil)
        guard (200..<300).contains(response.statusCode) else { throw NetworkRefusal(status: response.statusCode, data: data) }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw Self.unreadable }
        return answer
    }

    // MARK: Passkeys, signed in

    /// `POST /fatline-account/link`: adds the Fatline passkey behind a `link` pass to this member's account. What
    /// the network turns down comes back in its own words, except a session that ended.
    func linkFatline(pass: String) async throws {
        guard membership.token != nil else { throw NetworkError.notSignedIn }
        let (data, response) = try await send("POST", "fatline-account/link", json: ["pass": pass], token: membership.token)
        guard (200..<300).contains(response.statusCode) else {
            let refusal = NetworkRefusal(status: response.statusCode, data: data)
            // With a code it's the pass that's no good; without one, the session.
            if refusal.status == 401, refusal.code == nil { throw NetworkError.notSignedIn }
            throw refusal
        }
    }

    /// `POST /passkeys/options`: what the passkey sheet takes to make one for this member.
    func passkeyOptions() async throws -> PasskeyMakeOptions {
        let options: PasskeyMakeOptions = try await call("POST", "passkeys/options")
        guard options.rp.id == Self.rpIdHost(membership.host), Data(base64URL: options.challenge, maxCharacters: 512) != nil,
              Data(base64URL: options.user.id, maxCharacters: 512) != nil else { throw told(Self.unreadable, "POST", "passkeys/options") }
        return options
    }

    /// `POST /passkeys`: keeps the passkey the sheet just made, with what made it ("iPhone"), so the
    /// list can tell one from another.
    func addPasskey(_ made: PasskeyMade, label: String? = nil) async throws -> NetworkPasskey {
        var body = ["clientDataJSON": made.clientDataJSON.base64URL, "attestationObject": made.attestationObject.base64URL]
        if let label { body["label"] = label }
        return try await call("POST", "passkeys", json: body)
    }

    /// `GET /passkeys`: this member's own.
    func passkeys() async throws -> [NetworkPasskey] {
        struct List: Decodable { let passkeys: [NetworkPasskey] }
        let list: List = try await call("GET", "passkeys")
        return list.passkeys.prefix(10).filter { NetworkLimits.fits($0.id, NetworkLimits.hashBytes * 4) && NetworkLimits.fits($0.label, 256) }
    }

    /// `POST /passkeys/check/options`: what the sheet takes to check one of this member's passkeys.
    /// What the network turns down comes back as a `NetworkRefusal` and isn't reported to its admin: a 404
    /// here is a network without checks, or a member with none left, not an error of the app's.
    func passkeyCheckOptions() async throws -> PasskeyUseOptions {
        if membership.token == nil { throw NetworkError.notSignedIn }
        let (data, response) = try await send("POST", "passkeys/check/options", token: membership.token)
        guard (200..<300).contains(response.statusCode) else { throw NetworkRefusal(status: response.statusCode, data: data) }
        guard let options = try? JSONDecoder().decode(PasskeyUseOptions.self, from: data),
              options.rpId == Self.rpIdHost(membership.host), Data(base64URL: options.challenge, maxCharacters: 512) != nil else {
            throw told(Self.unreadable, "POST", "passkeys/check/options")
        }
        return options
    }

    /// `POST /passkeys/check`: the sheet's answer, which the network verifies and keeps no device for.
    /// What it turns down comes back as a `NetworkRefusal`, a 401 included, which here means the passkey
    /// didn't check out, not a session that ended.
    func checkPasskey(_ assertion: PasskeyAssertion) async throws -> PasskeyChecked {
        if membership.token == nil { throw NetworkError.notSignedIn }
        let body = ["id": assertion.id.base64URL, "clientDataJSON": assertion.clientDataJSON.base64URL,
                    "authenticatorData": assertion.authenticatorData.base64URL, "signature": assertion.signature.base64URL]
        let (data, response) = try await send("POST", "passkeys/check", json: body, token: membership.token)
        guard (200..<300).contains(response.statusCode) else { throw NetworkRefusal(status: response.statusCode, data: data) }
        guard let checked = try? JSONDecoder().decode(PasskeyChecked.self, from: data) else { throw Self.unreadable }
        return checked
    }

    /// `DELETE /passkeys/{id}`. Devices it let in stay signed in.
    func removePasskey(_ id: String) async throws {
        guard Data(base64URL: id, maxCharacters: 1024) != nil else { throw Self.unreadable }
        try await expectNoContent("DELETE", "passkeys/\(id)")
    }
}

/// What a network answered, turning down a request that lets a device in: its status, code and words.
struct NetworkRefusal: LocalizedError, Equatable, Sendable {
    let status: Int
    let code: String?
    let message: String

    var errorDescription: String? { message }

    init(status: Int, code: String?, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }

    /// From an answer's body: its code and message, when it's the network's JSON. A page in front of the
    /// network has neither.
    init(status: Int, data: Data) {
        struct Problem: Decodable { let message: String?; let code: String?; let status: String? }
        let problem = try? JSONDecoder().decode(Problem.self, from: data)
        self.status = status
        // Apps from before codes read `{ "status": "refused" }`, which still means refused.
        code = problem?.code ?? (problem?.status == "refused" ? "refused" : nil)
        message = problem?.message ?? "The network answered \(status)."
    }

    /// The network turned this account away (docs/NETWORK.md, Errors).
    var isRefused: Bool { code == "refused" }

    /// Past one of the network's limits for the day, as `NetworkError.dailyLimit` is for a read.
    var isDailyLimit: Bool { status == 429 && code == "daily-limit" }

    /// Whether the admin's error inbox should hear of it, as `NetworkErrorReports` filters a read's
    /// errors: not a sign-in that ended (401, a clock that's off included), a refusal, or "update Fatline" (426).
    var isReportable: Bool { status != 401 && status != 426 && !isRefused }

    /// The network doesn't know this network key, or it was used up: a new one, joined again, gets past it.
    var networkKeyUnknown: Bool { code == "signed-out" && Self.says(message, ["new network key", "know that key"]) }

    private static func says(_ message: String, _ phrases: [String]) -> Bool {
        let plain = message.replacingOccurrences(of: "’", with: "'")
        return phrases.contains { plain.contains($0.replacingOccurrences(of: "’", with: "'")) }
    }
}

/// Mends a membership whose network key the network no longer knows: a new network key, approved by the
/// membership's device key, joined and signed in. One at a time per host, and once per failure: every
/// read that failed with the old key gets the one mended membership.
actor NetworkKeyRepair {
    static let shared = NetworkKeyRepair()

    private var running: [String: Task<NetworkMembership, any Error>] = [:]
    /// Sign-ins under way, by network key: the reads that find a session ending as the app comes back
    /// (the feed, the Lobby dot, push, seen stories) share one `POST /session`, and one keychain write,
    /// rather than sending one each. Cleared as each ends, however it ends, so a later sign-in asks afresh.
    private var signingIn: [String: Task<NetworkMembership, any Error>] = [:]
    /// Mended memberships by the network key they replaced, so a read that failed with the old key late
    /// gets the new one rather than mending again.
    private var mended: [String: NetworkMembership] = [:]

    /// Signs in, mending the network key once if the network says it doesn't know it. A sign-in for the
    /// same network key already under way is joined, not repeated.
    func signIn(_ membership: NetworkMembership, signer: NetworkDeviceSigner?,
                transport: @escaping NetworkClient.Transport = { try await HTTP.loadResponse($0) }) async throws -> NetworkMembership {
        let id = Self.id(membership)
        if let task = signingIn[id] { return try await task.value }
        let task = Task { try await self.signInOnce(membership, signer: signer, transport: transport) }
        signingIn[id] = task
        defer { signingIn[id] = nil }
        return try await task.value
    }

    private func signInOnce(_ membership: NetworkMembership, signer: NetworkDeviceSigner?,
                            transport: @escaping NetworkClient.Transport) async throws -> NetworkMembership {
        let id = Self.id(membership)
        if let done = mended[id] { return try await NetworkClient(membership: done, transport: transport).signIn() }
        do {
            return try await NetworkClient(membership: membership, transport: transport).signIn()
        } catch let refusal as NetworkRefusal where refusal.networkKeyUnknown && membership.status == .approved {
            guard let signer else { throw refusal }
            return try await repair(membership, signer: signer, transport: transport)
        }
    }

    /// The new key, joined and signed in, with everything else the membership had.
    func repair(_ membership: NetworkMembership, signer: NetworkDeviceSigner,
                transport: @escaping NetworkClient.Transport) async throws -> NetworkMembership {
        let id = Self.id(membership)
        if let done = mended[id] { return done }
        if let task = running[id] { return try await task.value }
        let task = Task { () throws -> NetworkMembership in
            let joined = try await NetworkClient.joinTellingPush(host: membership.host, signer: signer, push: nil,
                                                                 transport: transport).membership
            var fresh = joined
            if joined.status == .approved { fresh = try await NetworkClient(membership: joined, transport: transport).signIn() }
            var kept = membership
            kept.mendKey(from: fresh)
            return kept
        }
        running[id] = task
        defer { running[id] = nil }
        let result = try await task.value
        mended[id] = result
        return result
    }

    private static func id(_ membership: NetworkMembership) -> String { "\(membership.host) \(membership.key.hex)" }
}

extension NetworkMembership {
    /// Takes a new network key and where it stands from `fresh`, keeping the name, picture, choices and
    /// the device key this membership already had.
    mutating func mendKey(from fresh: NetworkMembership) {
        self = NetworkMembership(host: host, fid: fid, key: fresh.key, issued: fresh.issued, approval: fresh.approval,
                                 status: fresh.status, token: fresh.token, expires: fresh.expires, name: name, isAdmin: isAdmin,
                                 icon: icon, iconDark: iconDark, wasApproved: wasApproved == true || fresh.wasApproved == true,
                                 pushChoices: pushChoices, screenshots: screenshots, ownDeviceKey: ownDeviceKey, username: username,
                                 accounts: accounts, passkeys: passkeys, pqSeed: fresh.pqSeed, pqOn: fresh.pqOn,
                                 ownDevicePqSeed: ownDevicePqSeed, devicePqOn: devicePqOn)
    }
}
