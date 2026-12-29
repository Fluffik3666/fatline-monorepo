import Foundation

// The one Fatline passkey, saved under the build's `FATLINE_ACCOUNT_DOMAIN` and checked by that domain's
// account service, never by a network (docs/NETWORK.md, Fatline passkeys). One use of it starts a session of
// ten minutes, which the app trades for passes: each lets one new device key in to one network, once.

/// Why the account service turned something down.
struct FatlineAccountRefusal: LocalizedError, Equatable {
    let status: Int
    let code: String?
    let message: String

    var errorDescription: String? { message }
}

/// Whoever used their Fatline passkey: a token for `/app/pass`, and the networks they're in, oldest first.
struct FatlineAccountSession: Sendable {
    struct Network: Decodable, Equatable, Sendable {
        let host: String
        let name: String
    }

    let token: String
    /// The username from their first network.
    let name: String
    let networks: [Network]
}

/// A network someone can open here with one tap, from their Fatline account or this iPhone's saved networks.
struct NetworkChoice: Identifiable, Equatable, Hashable, Sendable {
    let host: String
    let name: String?
    var id: String { host }

    /// Its name. One of ours that hasn't said it yet goes by the start of its address, and any other by its address.
    @MainActor var title: String {
        if let name { return name }
        guard NetworkClient.ownPasskeySheetServes(host), let first = host.split(separator: ".").first else { return host }
        return first.prefix(1).uppercased() + first.dropFirst()
    }

    /// The account's networks the app's own sheet serves, oldest first, then saved ones it didn't name, without
    /// the ones already `here`.
    static func list(account: [FatlineAccountSession.Network], saved: [SavedNetwork], here: Set<String>,
                     serves: (String) -> Bool) -> [NetworkChoice] {
        let theirs = account.filter { serves($0.host) }.map {
            NetworkChoice(host: $0.host, name: NetworkMembership.acceptedName($0.name, host: $0.host, others: []))
        }
        var listed = here
        return (theirs + saved.map { NetworkChoice(host: $0.host, name: $0.name) }).filter { listed.insert($0.host).inserted }
    }

    /// The ones whose names look the same as another's, which show their address too.
    @MainActor static func alike(_ choices: [NetworkChoice]) -> Set<String> {
        let groups = Dictionary(grouping: choices) { $0.title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil) }
        return Set(groups.values.filter { $0.count > 1 }.joined().map(\.host))
    }

    /// Whoever used their passkey isn't in that network.
    static func notTheirs(_ problem: any Error) -> Bool {
        (problem as? FatlineAccountRefusal)?.code == "no-network" || (problem as? NetworkRefusal)?.code == "fatline-not-member"
    }
}

/// What a pass is good for (`POST /app/pass`).
enum FatlinePassPurpose: String, Sendable {
    /// Signing in to a network they're in.
    case signin
    /// Joining a network they aren't in yet.
    case join
    /// Adding the Fatline passkey to a member's account, from a device already signed in there.
    case link
}

/// The account service's `/app/*` calls.
struct FatlineAccountClient: Sendable {
    typealias Transport = NetworkClient.Transport

    /// The domain the Fatline passkey belongs to, from `FATLINE_ACCOUNT_DOMAIN`. Nil when the build has none,
    /// and then every network uses its own passkeys. `example.com` is the public project's placeholder: an
    /// entitlement can't be left empty.
    static let domain: String? = usableDomain(Bundle.main.object(forInfoDictionaryKey: "FatlineAccountDomain") as? String)

    static func usableDomain(_ set: String?) -> String? {
        guard let set = set?.trimmingCharacters(in: .whitespaces).lowercased(), !set.isEmpty, set != "example.com" else { return nil }
        return set
    }

    let domain: String
    let server: URL
    let transport: Transport

    init(domain: String, server: URL? = nil, transport: @escaping Transport = { try await HTTP.loadResponse($0) }) {
        self.domain = domain
        self.server = server ?? URL(string: "https://account.\(domain)")!
        self.transport = transport
    }

    /// `POST /app/options`: what the sheet takes to use the passkey.
    func useOptions() async throws -> PasskeyUseOptions {
        let options: PasskeyUseOptions = try await post("options", nil)
        guard options.rpId == domain, Data(base64URL: options.challenge, maxCharacters: 512) != nil else { throw Self.unreadable }
        return options
    }

    /// `POST /app/signin`: the passkey's answer, for a session.
    func signIn(_ used: PasskeyAssertion) async throws -> FatlineAccountSession {
        try await session("signin", ["passkey": used.fields])
    }

    /// `POST /app/create/options`: what the sheet takes to make a passkey for a new account called `name`,
    /// a username they have already.
    func makeOptions(name: String) async throws -> PasskeyMakeOptions {
        let options: PasskeyMakeOptions = try await post("create/options", ["name": name])
        guard options.rp.id == domain, options.account != nil, Data(base64URL: options.challenge, maxCharacters: 512) != nil,
              Data(base64URL: options.user.id, maxCharacters: 512) != nil else { throw Self.unreadable }
        return options
    }

    /// `POST /app/create`: opens the account the options named, with the passkey just made.
    func create(account: String, name: String, made: PasskeyMade, label: String) async throws -> FatlineAccountSession {
        try await session("create", ["account": account, "name": name, "passkey": [
            "clientDataJSON": made.clientDataJSON.base64URL, "attestationObject": made.attestationObject.base64URL, "label": label,
        ]])
    }

    /// `POST /app/pass`: lets `deviceKey` in to `host`, once, within two minutes.
    func pass(host: String, deviceKey: Data, purpose: FatlinePassPurpose, token: String) async throws -> String {
        struct Answer: Decodable { let pass: String }
        // The account service writes a device key without the `0x` that networks give it.
        let key = deviceKey.map { String(format: "%02x", $0) }.joined()
        let answer: Answer = try await post("pass", ["host": host, "deviceKey": key, "purpose": purpose.rawValue], token: token)
        guard Data(base64URL: answer.pass, maxCharacters: 64)?.count == 16 else { throw Self.unreadable }
        return answer.pass
    }

    private func session(_ path: String, _ body: [String: Any]) async throws -> FatlineAccountSession {
        struct Answer: Decodable { let token: String; let name: String; let networks: [FatlineAccountSession.Network] }
        let answer: Answer = try await post(path, body)
        guard !answer.token.isEmpty, NetworkLimits.fits(answer.token, 128), NetworkLimits.fits(answer.name, NetworkLimits.usernameBytes) else {
            throw Self.unreadable
        }
        // Only addresses written the way this app keeps them.
        return FatlineAccountSession(token: answer.token, name: answer.name,
                                     networks: answer.networks.filter { NetworkMessages.host(from: $0.host) == $0.host })
    }

    private static let unreadable = FatlineAccountRefusal(status: 0, code: nil, message: "Fatline’s sign-in answered something this app can’t read. Try again.")

    private struct Problem: Decodable { let error: String?; let code: String? }

    private func post<Answer: Decodable>(_ path: String, _ body: [String: Any]?, token: String? = nil) async throws -> Answer {
        var request = URLRequest(url: server.appending(path: "app/\(path)"))
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body ?? [:])
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw FatlineAccountRefusal(status: 0, code: "unreachable", message: "Couldn’t reach Fatline’s sign-in. Check your connection and try again.")
        }
        guard (200..<300).contains(response.statusCode) else {
            let problem = try? JSONDecoder().decode(Problem.self, from: data)
            throw FatlineAccountRefusal(status: response.statusCode, code: problem?.code,
                                        message: problem?.error ?? "Fatline’s sign-in isn’t working right now. Try again in a minute.")
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw Self.unreadable }
        return answer
    }
}

/// Holds the session, in memory only: it's gone after ten minutes, when the app leaves the screen, and with
/// the app. Nothing about the account is saved on this iPhone; each network keeps its own device key.
@MainActor
final class FatlineAccount {
    /// Nil when the build has no account domain.
    static let shared: FatlineAccount? = FatlineAccountClient.domain.map { FatlineAccount(FatlineAccountClient(domain: $0, server: devServer)) }

    /// The passkey sheet and what's reported to the password manager, so tests can stand in for them.
    struct Sheet {
        var use: @MainActor (PasskeyUseOptions) async throws -> PasskeyAssertion = { try await PasskeySheet.useFatline($0) }
        var make: @MainActor (PasskeyMakeOptions) async throws -> PasskeyMade = { try await PasskeySheet.makeFatline($0) }
        /// Tells the password manager that no account has this passkey.
        var unknown: @MainActor (_ domain: String, _ credential: Data) async -> Void = { await PasskeySheet.reportUnknown(domain: $0, credential: $1) }
    }

    /// Shorter than the service's ten minutes, so a session isn't used as it ends.
    static let life: TimeInterval = 9.5 * 60
    /// What people see for a passkey no account has.
    static let unknownWords = "That passkey isn’t in use. Try again."

    let client: FatlineAccountClient
    private let sheet: Sheet
    private let now: () -> Date
    private var live: (session: FatlineAccountSession, ends: Date)?

    init(_ client: FatlineAccountClient, sheet: Sheet = Sheet(), now: @escaping () -> Date = { .now }) {
        self.client = client
        self.sheet = sheet
        self.now = now
    }

    /// Whether the Fatline passkey works for networks at `host`: the ones the app's own sheet serves.
    func serves(_ host: String) -> Bool {
        #if DEBUG
        if Self.devServer != nil, host.hasPrefix("localhost:") { return true }
        #endif
        return NetworkClient.ownPasskeySheetServes(host)
    }

    /// The session under way, if there is one.
    var current: FatlineAccountSession? { live.flatMap { $0.ends > now() ? $0.session : nil } }

    /// The session under way, or a new one from one use of the passkey.
    func signIn() async throws -> FatlineAccountSession {
        if let current { return current }
        live = nil
        let used = try await sheet.use(try await client.useOptions())
        do {
            return begin(try await client.signIn(used))
        } catch let refusal as FatlineAccountRefusal where refusal.code == "unknown" {
            await sheet.unknown(client.domain, used.id)
            throw FatlineAccountRefusal(status: refusal.status, code: refusal.code, message: Self.unknownWords)
        }
    }

    /// Makes a Fatline passkey for someone already in a network as `name`. Only ever from a button that says
    /// so: a sign-in that finds no passkey never comes here by itself.
    func create(name: String) async throws -> FatlineAccountSession {
        let options = try await client.makeOptions(name: name)
        let made = try await sheet.make(options)
        do {
            return begin(try await client.create(account: options.account ?? "", name: name, made: made, label: PasskeySheet.deviceLabel))
        } catch let refusal as FatlineAccountRefusal where refusal.code == "too-late" || refusal.code == "refused" {
            // Nothing was made, so the passkey just saved would sit beside a real one and open nothing. After
            // any other answer, or none, the account may be there.
            if let credential = made.credentialID { await sheet.unknown(client.domain, credential) }
            throw refusal
        }
    }

    /// A pass for `deviceKey`, with one use of the passkey first if there's no session.
    func pass(host: String, deviceKey: Data, purpose: FatlinePassPurpose) async throws -> String {
        let session = try await signIn()
        do {
            return try await client.pass(host: host, deviceKey: deviceKey, purpose: purpose, token: session.token)
        } catch let refusal as FatlineAccountRefusal where refusal.code == "signed-out" {
            // It ended sooner than this iPhone's clock thought.
            drop()
            return try await client.pass(host: host, deviceKey: deviceKey, purpose: purpose, token: try await signIn().token)
        }
    }

    /// Ends the session here. The service's copy ends by itself.
    func drop() { live = nil }

    private func begin(_ session: FatlineAccountSession) -> FatlineAccountSession {
        live = (session, now().addingTimeInterval(Self.life))
        return session
    }

    /// `-FatlineAccountServer http://localhost:8790`: a local account service, for Debug builds.
    private static var devServer: URL? {
        #if DEBUG
        UserDefaults.standard.string(forKey: "FatlineAccountServer").flatMap(URL.init(string:))
        #else
        nil
        #endif
    }
}
