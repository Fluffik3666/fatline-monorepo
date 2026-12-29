import CryptoKit
import XCTest
@testable import Fatline

/// Verifies `NetworkPQMove` (silent `POST /me/pq` auto-move for pre-PQ memberships).
final class NetworkPQMoveTests: XCTestCase {
    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ value: T) { storage = value }
        func withValue<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&storage) } }
        var value: T { lock.withLock { storage } }
    }

    private func makeMembership(host: String = "demo.example", withDevice: Bool = true) -> NetworkMembership {
        let netKey = Curve25519.Signing.PrivateKey()
        var membership = NetworkMembership(
            host: host, fid: 7, key: netKey.rawRepresentation, issued: 1762876800,
            approval: "0x01", status: .approved, token: "session-token", expires: 1999999999
        )
        if withDevice {
            membership.ownDeviceKey = Curve25519.Signing.PrivateKey().rawRepresentation
        }
        return membership
    }

    func testSavesSeedsBeforeSendingAndRecords200() async throws {
        let membership = makeMembership(withDevice: true)
        let events = Box<[String]>([])
        let saved = Box<[NetworkMembership]>([])

        let server = FakeNetwork([(200, #"{"network":true,"device":true}"#)])
        let transport: NetworkClient.Transport = { request in
            events.withValue { $0.append("http") }
            return try await server.transport(request)
        }

        let mover = NetworkPQMove()
        let result = await mover.moveIfNeeded(
            membership,
            includeDevice: true,
            transport: transport,
            save: { updated in
                events.withValue { $0.append("save") }
                saved.withValue { $0.append(updated) }
            }
        )

        XCTAssertEqual(events.value, ["save", "http", "save"], "seeds must be persisted before sending POST /me/pq")
        XCTAssertEqual(saved.value[0].pqSeed?.count, PQKey.seedBytes)
        XCTAssertEqual(saved.value[0].ownDevicePqSeed?.count, PQKey.seedBytes)
        XCTAssertNil(saved.value[0].pqOn)
        XCTAssertNil(saved.value[0].devicePqOn)

        let final = try XCTUnwrap(result)
        XCTAssertEqual(final.pqOn, true)
        XCTAssertEqual(final.devicePqOn, true)
        XCTAssertEqual(saved.value[1].pqOn, true)
        XCTAssertEqual(saved.value[1].devicePqOn, true)

        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(server.sent[0].url?.path(), "/api/v1/me/pq")
        XCTAssertEqual(server.sent[0].value(forHTTPHeaderField: "authorization"), "Bearer session-token")

        let body = try server.json(0)
        let issued = try XCTUnwrap(body["issued"] as? Int64)
        let netPart = try XCTUnwrap(body["network"] as? [String: Any])
        let devPart = try XCTUnwrap(body["device"] as? [String: Any])

        // Verify network part signatures
        let netPq = try PQKey(seed: XCTUnwrap(final.pqSeed))
        let netEd = try membership.signingKey
        let netText = NetworkMessages.pqKeyText(host: membership.host, key: netEd.publicKey.rawRepresentation, pq: netPq.hash, issued: issued)
        XCTAssertEqual(netPart["pqKey"] as? String, netPq.publicKey.hex)
        XCTAssertTrue(netEd.publicKey.isValidSignature(try XCTUnwrap(Data(hex: XCTUnwrap(netPart["signature"] as? String))), for: Data(netText.utf8)))
        XCTAssertTrue(PQKey.verify(try XCTUnwrap(Data(hex: XCTUnwrap(netPart["pqSignature"] as? String))), for: netText, publicKey: netPq.publicKey))

        // Verify device part signatures
        let devPq = try PQKey(seed: XCTUnwrap(final.ownDevicePqSeed))
        let devEd = try Curve25519.Signing.PrivateKey(rawRepresentation: XCTUnwrap(membership.ownDeviceKey))
        let devText = NetworkMessages.pqKeyText(host: membership.host, key: devEd.publicKey.rawRepresentation, pq: devPq.hash, issued: issued)
        XCTAssertEqual(devPart["pqKey"] as? String, devPq.publicKey.hex)
        XCTAssertTrue(devEd.publicKey.isValidSignature(try XCTUnwrap(Data(hex: XCTUnwrap(devPart["signature"] as? String))), for: Data(devText.utf8)))
        XCTAssertTrue(PQKey.verify(try XCTUnwrap(Data(hex: XCTUnwrap(devPart["pqSignature"] as? String))), for: devText, publicKey: devPq.publicKey))
    }

    func testScanLinkedMembershipSendsOnlyNetworkPart() async throws {
        let membership = makeMembership(withDevice: false)
        let server = FakeNetwork([(200, #"{"network":true,"device":false}"#)])
        let mover = NetworkPQMove()
        let result = await mover.moveIfNeeded(membership, includeDevice: false, transport: server.transport, save: { _ in })

        XCTAssertEqual(result?.pqOn, true)
        XCTAssertNil(result?.devicePqOn)
        let body = try server.json(0)
        XCTAssertNotNil(body["network"])
        XCTAssertNil(body["device"])
    }

    func test404RecordsNothingAndDoesNotRetryThisLaunch() async {
        let membership = makeMembership()
        let server = FakeNetwork([(404, #"{"message":"Not found"}"#), (200, #"{"network":true,"device":true}"#)])
        let mover = NetworkPQMove()

        let first = await mover.moveIfNeeded(membership, includeDevice: true, transport: server.transport, save: { _ in })
        XCTAssertNil(first)
        XCTAssertEqual(server.sent.count, 1)

        let second = await mover.moveIfNeeded(membership, includeDevice: true, transport: server.transport, save: { _ in })
        XCTAssertNil(second)
        XCTAssertEqual(server.sent.count, 1, "404 stops trying for the rest of the launch")
    }

    func test409ReportsConflictAndStops() async {
        let membership = makeMembership()
        let server = FakeNetwork([(409, #"{"code":"pq-set","message":"This device already has a different key here."}"#)])
        let conflicts = Box<[NetworkFailure]>([])
        let mover = NetworkPQMove()

        let first = await mover.moveIfNeeded(
            membership, includeDevice: true, transport: server.transport, save: { _ in },
            onConflict: { failure in conflicts.withValue { $0.append(failure) } }
        )
        XCTAssertNil(first)
        XCTAssertEqual(conflicts.value.count, 1)
        XCTAssertEqual(conflicts.value[0].status, 409)
        XCTAssertEqual(conflicts.value[0].request, "POST /me/pq")

        let second = await mover.moveIfNeeded(membership, includeDevice: true, transport: server.transport, save: { _ in })
        XCTAssertNil(second)
        XCTAssertEqual(server.sent.count, 1)
    }

    func testConcurrentCallsSendOnlyOneRequest() async {
        let membership = makeMembership()
        let server = FakeNetwork([(200, #"{"network":true,"device":true}"#)])
        let transport: NetworkClient.Transport = { request in
            try await Task.sleep(for: .milliseconds(50))
            return try await server.transport(request)
        }
        let mover = NetworkPQMove()

        async let a = mover.moveIfNeeded(membership, includeDevice: true, transport: transport, save: { _ in })
        async let b = mover.moveIfNeeded(membership, includeDevice: true, transport: transport, save: { _ in })
        let (ra, rb) = await (a, b)

        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(ra?.pqOn, true)
        XCTAssertEqual(rb?.pqOn, true)
    }
}
