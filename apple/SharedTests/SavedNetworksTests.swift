import SwiftUI
import XCTest
@testable import Fatline

final class SavedNetworksTests: XCTestCase {
    func testOnlyApprovedAddressesAndNamesCanBeSynced() throws {
        var member = NetworkMembership(host: "garden.example.com", fid: 42, key: Data([1]), issued: 1, approval: "private", status: .approved)
        member.name = "Garden"
        member.username = "mika"
        member.token = "secret"
        let entry = try XCTUnwrap(SavedNetwork.approved([member]).first)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: String])
        XCTAssertEqual(json, ["host": member.host, "name": "Garden"])
        member.status = .refused
        XCTAssertTrue(SavedNetwork.approved([member]).isEmpty)
        member.status = .pending
        XCTAssertTrue(SavedNetwork.approved([member]).isEmpty)
        for bad in ["https://garden.example.com", "user@club.example", "evil.example/i/123", "a.example?token=x", "localhost:8080", "127.0.0.1", "bad..example", "-bad.example"] {
            XCTAssertNil(SavedNetwork(host: bad, name: nil))
        }
        XCTAssertNil(SavedNetwork(host: "garden.example.com", name: "social.example.com")?.name)
    }

    @MainActor
    func testRelaunchUsesSeparateItemsAndForgetLeavesOtherNetworks() async throws {
        let service = "test-\(UUID().uuidString)"
        let book = NetworkAddressBook(service: service)
        let club = try XCTUnwrap(SavedNetwork(host: "club.example", name: "Club"))
        let garden = try XCTUnwrap(SavedNetwork(host: "garden.example", name: "Garden"))
        try await book.save(club)
        try await book.save(garden)
        try await book.save(garden)
        let next = NetworkAddressBook(service: service)
        let restored = try await next.list()
        XCTAssertEqual(restored, [club, garden])
        try await next.forget(club.host)
        let remaining = try await book.list()
        XCTAssertEqual(remaining, [garden])
        try await next.forget(garden.host)
        let empty = try await next.list()
        XCTAssertTrue(empty.isEmpty)
    }

    /// The networks a Fatline account named beside the one that opened, each a tap away in Add Network.
    @MainActor
    func testOtherNetworksOfAnAccountAreOfferedUntilSignedIn() async throws {
        let host = "offered-\(UUID().uuidString.prefix(8).lowercased()).example"
        let saved = SavedNetworks()
        try XCTSkipUnless(saved.enabled)
        await saved.offer([try XCTUnwrap(SavedNetwork(host: host, name: "Oak"))])
        XCTAssertEqual(saved.suggestions([]).first { $0.host == host }?.title, "Oak")
        XCTAssertFalse(saved.suggestions([.testMember(host)]).contains { $0.host == host })
        await saved.forget(host)
        XCTAssertFalse(saved.suggestions([]).contains { $0.host == host })
    }

    @MainActor
    func testReinstallClearsSessionsButKeepsOnlyUnforgottenSuggestions() async throws {
        let service = "test-\(UUID().uuidString)"
        let sessions = KeychainValue<String>(account: "session", service: service)
        try sessions.save("device-only")
        let book = NetworkAddressBook(service: service + ".saved")
        let club = try XCTUnwrap(SavedNetwork(host: "club.example", name: "Club"))
        let garden = try XCTUnwrap(SavedNetwork(host: "garden.example", name: "Garden"))
        let marker = KeychainValue<Bool>(account: service + ".saved.imported")
        defer { try? marker.remove() }
        try await book.importOnce([club, garden])
        try await book.forget(club.host)
        let next = NetworkAddressBook(service: service + ".saved")
        try await next.importOnce([club, garden])
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(service)
        XCTAssertEqual(FreshInstall.run(folder: missing, settings: [], service: service), .cleared)
        XCTAssertNil(try sessions.load())
        let rows = try await next.list()
        XCTAssertEqual(rows, [garden])
        try await next.forget(garden.host)
    }

    @MainActor
    func testSavedRowsFitBothAppearances() throws {
        for width: CGFloat in [320, 390] {
            for scheme in [ColorScheme.light, .dark] {
                let row = SavedNetworkRow(entry: try XCTUnwrap(SavedNetwork(host: "garden.example.com", name: String(repeating: "Long ", count: 12))), editing: false) {}
                    .padding(.horizontal, FatlineStyle.welcomeMargin)
                    .frame(width: width).background(FatlineStyle.paper).environment(\.colorScheme, scheme)
                let image = try XCTUnwrap(ImageRenderer(content: row).uiImage)
                XCTAssertEqual(image.size.width, width)
                let picture = XCTAttachment(image: image)
                picture.name = "Saved network \(width) \(scheme)"
                picture.lifetime = .keepAlways
                add(picture)
            }
        }
    }
}
