import CryptoKit
import Foundation

/// An ML-DSA-65 (FIPS 204) key pair kept as a 32-byte seed beside the Ed25519 key it guards. Software keys in
/// the Keychain, matching the Ed25519 keys.
struct PQKey: Sendable, Equatable {
    static let seedBytes = 32
    static let publicKeyBytes = 1952
    static let signatureBytes = 3309

    enum Problem: Error {
        case badSeed
    }

    let seed: Data
    let publicKey: Data
    let hash: Data

    init(seed: Data) throws {
        guard seed.count == Self.seedBytes else { throw Problem.badSeed }
        let key = try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil)
        let pub = key.publicKey.rawRepresentation
        self.seed = seed
        self.publicKey = pub
        self.hash = Self.hash(pub)
    }

    static func make() throws -> PQKey {
        let key = try MLDSA65.PrivateKey()
        return try PQKey(seed: key.seedRepresentation)
    }

    func sign(_ text: String) throws -> Data {
        let key = try MLDSA65.PrivateKey(seedRepresentation: seed, publicKey: nil)
        return try key.signature(for: Data(text.utf8))
    }

    static func verify(_ signature: Data, for text: String, publicKey: Data) -> Bool {
        guard signature.count == signatureBytes, publicKey.count == publicKeyBytes,
              let key = try? MLDSA65.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: Data(text.utf8))
    }

    static func hash(_ publicKey: Data) -> Data {
        Data(SHA256.hash(data: publicKey))
    }
}
