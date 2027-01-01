import CryptoKit
import Foundation
import Synchronization

/// Why a network isn't contacted or shown.
enum NetworkApprovalProblem: LocalizedError, Equatable {
    /// It isn't one this build opens.
    case notApproved(host: String)
    /// No list has ever come, so nothing says either way. Only for a network being added.
    case unchecked

    var errorDescription: String? {
        switch self {
        case .notApproved: "This app can’t open this network."
        case .unchecked: "Couldn’t check this network. Try again."
        }
    }
}

/// Which networks this build opens. `FATLINE_APPROVED_NETWORKS` (Signing.xcconfig) is the address of a list; a
/// build without one opens every network, and nothing here runs.
///
/// The list is the SHA-256 of each approved network's address, and the app downloads all of it, so whoever
/// serves it never learns which networks a phone asks about. Networks under the build's own
/// `FATLINE_ACCOUNT_DOMAIN` are approved without it. The last good list decides until a newer one comes: an
/// answer that can't be read is no answer, never an empty list.
///
/// It's a rule for this build, not a lock on any network.
final class ApprovedNetworks: Sendable {
    enum State: Sendable, Equatable { case approved, notApproved, unknown }

    /// A good answer: the address it came from, when it was asked for, and what it listed.
    struct Answer: Codable, Equatable, Sendable {
        let list: URL
        let asked: Date
        let hashes: Set<String>
    }

    /// Where the last good answer is kept.
    struct Store: Sendable {
        var load: @Sendable () -> Answer?
        var save: @Sendable (Answer) -> Void

        static let app = {
            let key = "approvedNetworks" + DevProfile.suffix
            return Store(load: { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Answer.self, from: $0) } },
                         save: { UserDefaults.standard.set(try? JSONEncoder().encode($0), forKey: key) })
        }()
    }

    /// Opens everything, as a build with no list does.
    static let open = ApprovedNetworks(list: nil, domain: nil)

    static let shared: ApprovedNetworks = {
        // The unit tests' networks are on no list, and neither is the launch benchmark's.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil { return .open }
        #if DEBUG && targetEnvironment(simulator)
        if DevProfile.suffix == "-perf-saved-home" { return .open }
        #endif
        return ApprovedNetworks(list: address(Bundle.main.object(forInfoDictionaryKey: "FatlineApprovedNetworks") as? String),
                                domain: FatlineAccountClient.domain)
    }()

    /// A good answer is asked for again once it's this old.
    static let fresh: TimeInterval = 60 * 60
    static let mostBytes = 1024 * 1024

    private let list: URL?
    private let domain: String?
    private let store: Store
    private let wait: Duration
    private let transport: NetworkClient.Transport
    private let last: Mutex<Answer?>

    init(list: URL?, domain: String?, store: Store = .app, wait: Duration = .seconds(5),
         transport: @escaping NetworkClient.Transport = { try await HTTP.loadResponse($0) }) {
        self.list = list
        self.domain = domain
        self.store = store
        self.wait = wait
        self.transport = transport
        // One from another address says nothing about this one.
        last = Mutex(list.flatMap { list in store.load().flatMap { $0.list == list ? $0 : nil } })
    }

    /// The setting as an address. Anything that isn't https is the same as empty.
    static func address(_ set: String?) -> URL? {
        guard let set = set?.trimmingCharacters(in: .whitespaces), let url = URL(string: set),
              url.scheme?.lowercased() == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }

    // MARK: Deciding

    /// `host` as `NetworkMessages.host(from:)` gives it: lowercase, with a port only if it has one.
    func state(_ host: String) -> State {
        guard list != nil else { return .approved }
        let name = host.split(separator: ":", maxSplits: 1).first.map(String.init) ?? host
        #if DEBUG
        if name == "localhost" || name == "127.0.0.1" || name.hasSuffix(".local") { return .approved }
        #endif
        if let domain, name == domain || name.hasSuffix("." + domain) { return .approved }
        return last.withLock { answer in
            guard let answer else { return .unknown }
            return answer.hashes.contains(Self.hash(host)) ? .approved : .notApproved
        }
    }

    /// Turns down a network that isn't approved, before anything goes to it. One nobody could check yet gets
    /// through: a member is never locked out by the list being down.
    func refuse(_ host: String) throws {
        if state(host) == .notApproved { throw NetworkApprovalProblem.notApproved(host: host) }
    }

    /// Before a network is added: asks once more before turning it down, so one just approved works at once.
    /// Nothing has gone to the network yet.
    func check(adding host: String) async throws {
        if state(host) == .approved { return }
        await ask()
        try Task.checkCancellation()
        switch state(host) {
        case .approved: return
        case .notApproved: throw NetworkApprovalProblem.notApproved(host: host)
        case .unknown: throw NetworkApprovalProblem.unchecked
        }
    }

    static func hash(_ host: String) -> String {
        SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Asking

    /// At launch and on coming forward: asks if the last good answer is over an hour old.
    func askIfDue(now: Date = .now) async {
        guard list != nil else { return }
        if let asked = last.withLock({ $0?.asked }), (0..<Self.fresh).contains(now.timeIntervalSince(asked)) { return }
        await ask(now: now)
    }

    private func ask(now: Date = .now) async {
        guard let list else { return }
        // A plain request, which says nothing about this phone or its networks.
        let request = URLRequest(url: list, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let (transport, wait) = (transport, wait)
        let hashes = await withTaskGroup(of: Set<String>?.self) { group in
            group.addTask {
                guard let (data, response) = try? await transport(request) else { return nil }
                return Self.read(data, status: response.statusCode)
            }
            group.addTask {
                try? await Task.sleep(for: wait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let hashes else { return }
        let answer = Answer(list: list, asked: now, hashes: hashes)
        last.withLock { kept in
            // One asked for later came first. A clock set back doesn't keep a new answer out.
            if let kept, kept.asked > now, kept.asked <= .now { return }
            kept = answer
            store.save(answer)
        }
    }

    /// The list in an answer, or nil for one that isn't good.
    static func read(_ data: Data, status: Int) -> Set<String>? {
        struct Body: Decodable { let networks: [String] }
        guard status == 200, data.count <= mostBytes, let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        let digits = Set("0123456789abcdef")
        guard body.networks.allSatisfy({ $0.utf8.count == 64 && $0.allSatisfy(digits.contains) }) else { return nil }
        return Set(body.networks)
    }
}
