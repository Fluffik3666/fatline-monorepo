import CryptoKit
import Foundation

/// Silently attaches ML-DSA-65 keys to a pre-PQ membership's network key (and, when this device holds it, its
/// device key) via `POST /me/pq`. One move runs at a time per host, at most once per launch, with ML-DSA
/// keygen and signing off the main actor.
actor NetworkPQMove {
    static let shared = NetworkPQMove()

    /// Hosts already handled this launch (200, 404, 409, or another failure that waits for next launch).
    private var done: Set<String> = []
    /// In-flight move per host so concurrent callers share one request.
    private var running: [String: Task<NetworkMembership?, Never>] = [:]

    /// Whether `membership` still needs to register an ML-DSA hash on its server.
    static func needsMove(_ membership: NetworkMembership, includeDevice: Bool) -> Bool {
        guard membership.status == .approved, membership.token != nil else { return false }
        if membership.pqOn != true { return true }
        if includeDevice && membership.hasOwnDevice && membership.devicePqOn != true { return true }
        return false
    }

    /// Runs `POST /me/pq` for `membership` if needed and not already attempted this launch.
    /// `save` persists the membership (called before sending so new seeds are kept even if the app
    /// closes mid-request, and again after `200`). `onConflict` is called on `409 pq-set`.
    @discardableResult
    func moveIfNeeded(
        _ membership: NetworkMembership,
        includeDevice: Bool,
        transport: @escaping NetworkClient.Transport = { try await HTTP.loadResponse($0) },
        save: @escaping @Sendable (NetworkMembership) async -> Void,
        onConflict: (@Sendable (NetworkFailure) -> Void)? = nil
    ) async -> NetworkMembership? {
        guard Self.needsMove(membership, includeDevice: includeDevice) else { return nil }
        let host = membership.host
        if done.contains(host) { return nil }
        if let existing = running[host] { return await existing.value }

        let task = Task<NetworkMembership?, Never> {
            await self.perform(membership, includeDevice: includeDevice, transport: transport,
                               save: save, onConflict: onConflict)
        }
        running[host] = task
        let result = await task.value
        running[host] = nil
        done.insert(host)
        return result
    }

    private func perform(
        _ initial: NetworkMembership,
        includeDevice: Bool,
        transport: @escaping NetworkClient.Transport,
        save: @escaping @Sendable (NetworkMembership) async -> Void,
        onConflict: (@Sendable (NetworkFailure) -> Void)?
    ) async -> NetworkMembership? {
        var membership = initial
        let wantDevice = includeDevice && membership.hasOwnDevice

        // 1. Make any missing seed and save it before anything is sent.
        var madeSeed = false
        let networkPq: PQKey
        do {
            if let existing = membership.pqSeed, let key = try? PQKey(seed: existing) {
                networkPq = key
            } else {
                networkPq = try PQKey.make()
                membership.pqSeed = networkPq.seed
                madeSeed = true
            }
        } catch {
            return nil
        }

        var devicePq: PQKey?
        if wantDevice {
            do {
                if let existing = membership.ownDevicePqSeed, let key = try? PQKey(seed: existing) {
                    devicePq = key
                } else {
                    let key = try PQKey.make()
                    membership.ownDevicePqSeed = key.seed
                    devicePq = key
                    madeSeed = true
                }
            } catch {
                return nil
            }
        }

        if madeSeed {
            await save(membership)
        }

        // 2. Build the `POST /me/pq` body off the main actor.
        let body: [String: Any]
        do {
            let issued = Int64(Date.now.timeIntervalSince1970)
            let netEd = try membership.signingKey
            let netPub = netEd.publicKey.rawRepresentation
            let netText = NetworkMessages.pqKeyText(host: membership.host, key: netPub, pq: networkPq.hash, issued: issued)
            var json: [String: Any] = [
                "issued": issued,
                "network": [
                    "pqKey": networkPq.publicKey.hex,
                    "signature": try netEd.signature(for: Data(netText.utf8)).hex,
                    "pqSignature": try networkPq.sign(netText).hex,
                ],
            ]
            if let devicePq, let devKeyData = membership.ownDeviceKey {
                let devEd = try Curve25519.Signing.PrivateKey(rawRepresentation: devKeyData)
                let devPub = devEd.publicKey.rawRepresentation
                let devText = NetworkMessages.pqKeyText(host: membership.host, key: devPub, pq: devicePq.hash, issued: issued)
                json["device"] = [
                    "pqKey": devicePq.publicKey.hex,
                    "signature": try devEd.signature(for: Data(devText.utf8)).hex,
                    "pqSignature": try devicePq.sign(devText).hex,
                ]
            }
            body = json
        } catch {
            return nil
        }

        // 3. Send `POST /me/pq`.
        let client = NetworkClient(membership: membership, transport: transport)
        do {
            let (data, response) = try await client.send("POST", "me/pq", json: body, token: membership.token)
            switch response.statusCode {
            case 200:
                struct Answer: Decodable { let network: Bool; let device: Bool }
                guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
                if answer.network { membership.pqOn = true }
                if answer.device { membership.devicePqOn = true }
                await save(membership)
                return membership
            case 404:
                // Older server without POST /me/pq: stop for this launch.
                return nil
            case 409:
                let refusal = NetworkRefusal(status: 409, data: data)
                let failure = NetworkFailure(message: refusal.message, request: "POST /me/pq", status: 409)
                onConflict?(failure)
                let host = membership.host
                Task { @MainActor in LaunchLog.record(.failed, "PQ move", refusal.message, scope: host) }
                return nil
            default:
                return nil
            }
        } catch {
            return nil
        }
    }
}
