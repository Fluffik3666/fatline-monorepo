import Foundation

/// Keeps each network you're in told where this device hears from it: a handle at the relay per
/// network, the network's `PUT /me/push`, and cleanup when you turn one off, leave, or forget it.
/// The app gives it the device token at each launch; the Keychain store and the network calls are passed in, so it can
/// run against stand-ins. The app runs one call at a time, so two never save over each other.
@MainActor
final class PushRegistrar {
    /// Where targets are kept. The app's is the Keychain, readable by the notification extension.
    struct Store: Sendable {
        var load: @Sendable () throws -> [PushTarget]
        var save: @Sendable ([PushTarget]) throws -> Void
    }

    /// What the network is told, through its signed-in session.
    enum NetworkCall: Equatable, Sendable {
        case set(PushTarget)
        case remove
    }

    enum Problem: LocalizedError, Equatable {
        /// iOS hasn't given this launch a device token yet.
        case noToken

        var errorDescription: String? { "This iPhone isn’t ready for notifications yet. Try again in a moment." }
    }

    typealias Network = @Sendable (_ host: String, _ call: NetworkCall) async throws -> Void

    let relay: PushRelay
    let app: String
    private let store: Store
    private let network: Network
    /// Where this device is now, for when twice-a-day summaries go.
    private let zone: @Sendable () -> String

    init(relay: PushRelay, app: String = Bundle.main.bundleIdentifier ?? "",
         store: Store, zone: @escaping @Sendable () -> String = { TimeZone.current.identifier }, network: @escaping Network) {
        self.relay = relay
        self.app = app
        self.store = store
        self.zone = zone
        self.network = network
    }

    /// The networks this device hears from, by host.
    var targets: [PushTarget] { ((try? store.load()) ?? []).filter { $0.gone != true } }

    /// Whether the relay may still have a handle here for `host`, one it couldn't be told to drop included.
    func hasAny(_ host: String) -> Bool { ((try? store.load()) ?? []).contains { $0.host == host } }

    /// At each launch, with the token iOS gave: every network that let you in gets a handle and is told
    /// it with your choices, handles the relay forgot are made again, and targets for networks no longer
    /// joined go. A request that's waiting keeps the handle its join carried, so it hears "You're in."
    /// One network failing doesn't stop the others; it's tried again next launch. Nothing changes if the
    /// Keychain can't be read.
    ///
    /// The Keychain is read once and written once, only if something changed, and the networks are asked
    /// together, not one after another.
    func sync(token: Data, networks: [NetworkMembership]) async {
        guard var kept = try? store.load() else { return }
        let read = kept
        let gone = kept.filter { target in target.gone == true || !networks.contains { $0.host == target.host && $0.status != .refused } }
        kept.removeAll { gone.contains($0) }
        let leftovers = await drop(gone)
        // The network can't be told a new handle until it lets you in, so one the relay forgot goes.
        let waiting = networks.filter { $0.status == .pending }.compactMap { membership in kept.first { $0.host == membership.host } }
        let forgotten = await withTaskGroup(of: String?.self, returning: Set<String>.self) { group in
            for target in waiting {
                group.addTask { (try? await self.relay.refresh(target.handle, token: token)) == false ? target.host : nil }
            }
            var forgotten: Set<String> = []
            for await host in group { if let host { forgotten.insert(host) } }
            return forgotten
        }
        kept.removeAll { forgotten.contains($0.host) }
        // Each network that let you in, together. One that fails keeps what it had.
        let approved = networks.filter { $0.status == .approved }
        let before = kept
        let settled = await withTaskGroup(of: (String, PushTarget?)?.self, returning: [String: PushTarget?].self) { group in
            for membership in approved {
                let existing = before.first { $0.host == membership.host }
                group.addTask {
                    // Not `try?`, which would make a failure look like keeping none.
                    do {
                        return (membership.host, try await self.settle(membership, existing: existing, token: token, refresh: true))
                    } catch {
                        return nil
                    }
                }
            }
            var settled: [String: PushTarget?] = [:]
            for await done in group { if case let (host, next)? = done { settled[host] = next } }
            return settled
        }
        // In the networks' order, each kept one last, as one network at a time left them.
        for membership in approved {
            guard let next = settled[membership.host] else { continue }
            kept.removeAll { $0.host == membership.host }
            if let next { kept.append(next) }
        }
        kept += leftovers
        if kept != read { try? store.save(kept) }
    }

    /// Tells the relay to drop these handles, together, and answers the ones it couldn't be told of, to keep
    /// until it can. One left there would sound here again the next time this device signs in.
    private func drop(_ targets: [PushTarget]) async -> [PushTarget] {
        await withTaskGroup(of: PushTarget?.self, returning: [PushTarget].self) { group in
            for var target in targets {
                group.addTask {
                    do {
                        try await self.relay.remove(target.handle)
                        return nil
                    } catch {
                        target.gone = true
                        return target
                    }
                }
            }
            var left: [PushTarget] = []
            for await target in group { if let target { left.append(target) } }
            return left
        }
    }

    /// Makes what this device hears from one network that let you in match its choices: a handle and
    /// `PUT /me/push`, new choices or a new time zone, or for Off, nothing at all. `refresh` also gives
    /// the relay this launch's token, making the handle again if the relay forgot it. The Keychain is
    /// written only if the target changed.
    func apply(_ membership: NetworkMembership, token: Data?, refresh: Bool = false) async throws {
        let existing = try store.load().first { $0.host == membership.host && $0.gone != true }
        let next = try await settle(membership, existing: existing, token: token, refresh: refresh)
        guard next != existing else { return }
        if let next {
            try keep(next)
        } else {
            guard var kept = try? store.load() else { return }
            kept.removeAll { $0.host == membership.host && $0.gone != true }
            try? store.save(kept)
        }
    }

    /// What one network that let you in needs, told to the relay and the network, and the target to keep
    /// for it, or nil to keep none. Doesn't touch the store, so `sync` can settle every network together.
    private func settle(_ membership: NetworkMembership, existing: PushTarget?, token: Data?, refresh: Bool) async throws -> PushTarget? {
        let host = membership.host
        let choices = membership.pushChoices ?? PushChoices()
        guard choices.hearsAnything(admin: membership.isAdmin) else {
            if let existing {
                try? await relay.remove(existing.handle)
                try? await network(host, .remove)
            }
            return nil
        }
        let zone = zone()
        if var target = existing {
            var tell = target.choices != choices || target.zone != zone
            // Only a network that takes the Fatline passkey sends `device` notes, and it says so in `fatlineLinked`.
            // Told before then, an older server would have dropped it.
            if membership.fatlineLinked != nil, target.hearsDevices != true {
                target.hearsDevices = true
                tell = true
            }
            target.name = membership.title
            target.choices = choices
            target.zone = zone
            if refresh, let token, try await !relay.refresh(target.handle, token: token) {
                target.handle = try await relay.register(token: token, app: app)
                tell = true
            }
            if tell { try await network(host, .set(target)) }
            return target
        } else {
            guard let token else { throw Problem.noToken }
            var target = PushTarget.make(host: host, name: membership.title, relay: relay,
                                         handle: try await relay.register(token: token, app: app), choices: choices, zone: zone)
            target.hearsDevices = membership.fatlineLinked != nil ? true : nil
            do {
                try await network(host, .set(target))
            } catch {
                try? await relay.remove(target.handle)
                throw error
            }
            return target
        }
    }

    /// A handle for a network you're about to ask to join, or are waiting on, for the join to carry.
    /// It's kept only once the network has it (`keep`).
    func prepare(host: String, name: String, token: Data) async throws -> PushTarget {
        PushTarget.make(host: host, name: name, relay: relay, handle: try await relay.register(token: token, app: app), zone: zone())
    }

    /// Saves a target, replacing any for the same network.
    func keep(_ target: PushTarget) throws {
        var kept = try store.load()
        kept.removeAll { $0.host == target.host && $0.gone != true }
        kept.append(target)
        try store.save(kept)
    }

    /// A prepared handle no network will use, such as after a join that was turned down.
    func discard(_ target: PushTarget) async {
        try? await relay.remove(target.handle)
    }

    /// Off, leaving, or forgetting a network: the relay drops the handle and the network forgets it.
    /// A network you already left can't be told, so `tellNetwork` is false then; the relay's handle
    /// going is enough, since the network drops a handle the relay says is gone.
    func stop(_ host: String, tellNetwork: Bool = true) async {
        guard var kept = try? store.load() else { return }
        let ending = kept.filter { $0.host == host }
        guard !ending.isEmpty else { return }
        let leftovers = await drop(ending)
        if tellNetwork, ending.contains(where: { $0.gone != true }) { try? await network(host, .remove) }
        kept.removeAll { $0.host == host }
        try? store.save(kept + leftovers)
    }

    /// Every network, as when forgetting them all: the relay drops each handle, together, and the
    /// Keychain is read and written once.
    func stopAll() async {
        guard let kept = try? store.load(), !kept.isEmpty else { return }
        try? store.save(await drop(kept))
    }
}

extension PushKeychain {
    /// For `PushRegistrar`.
    var store: PushRegistrar.Store {
        let keychain = self
        return .init(load: { try keychain.load() }, save: { try keychain.save($0) })
    }
}
