import XCTest
@testable import Fatline

/// When the Lobby's intro sheet shows, and which networks its Turn On covers.
@MainActor
final class LobbyIntroTests: XCTestCase {
    private func membership(_ host: String = "a.example", status: NetworkMembership.Status = .approved,
                            lobbyAlerts: Bool? = true, lobby: Bool? = nil) -> NetworkMembership {
        var membership = NetworkMembership(host: host, fid: 3, key: Data(repeating: 7, count: 32), issued: 0, approval: "",
                                           status: status, token: "fake", expires: .max)
        membership.lobbyAlerts = lobbyAlerts
        if let lobby { membership.pushChoices = PushChoices(lobby: lobby) }
        return membership
    }

    func testShowsTheOfferOnAnApprovedNetworkWithTheLobbyAndAlerts() {
        XCTAssertEqual(LobbyIntro.kind(seen: false, membership: membership(), showsLobby: true), .offer)
        XCTAssertEqual(LobbyIntro.kind(seen: false, membership: membership(lobby: false), showsLobby: true), .offer)
    }

    func testOncePerDevice() {
        XCTAssertNil(LobbyIntro.kind(seen: true, membership: membership(), showsLobby: true))
        XCTAssertNil(LobbyIntro.kind(seen: true, membership: membership(lobby: true), showsLobby: true))
    }

    func testOnlyOnceTheNetworkHasLetYouIn() {
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: membership(status: .pending), showsLobby: true))
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: membership(status: .refused), showsLobby: true))
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: nil, showsLobby: true))
    }

    func testOnlyWhereTheLobbyShowsAndTheNetworkSendsAlerts() {
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: membership(), showsLobby: false))
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: membership(lobbyAlerts: nil), showsLobby: true))
        XCTAssertNil(LobbyIntro.kind(seen: false, membership: membership(lobbyAlerts: false), showsLobby: true))
    }

    func testContinueWhenAlertsAreAlreadyOn() {
        XCTAssertEqual(LobbyIntro.kind(seen: false, membership: membership(lobby: true), showsLobby: true), .alertsOn)
        let points = LobbyIntro.points(.alertsOn)
        XCTAssertEqual(points.map(\.title), ["Drop in any time", "Gone after 24 hours", "Lobby alerts are on"])
        XCTAssertEqual(LobbyIntro.points(.offer).last?.title, "Lobby alerts")
        XCTAssertEqual(points.last?.detail, "When two or more people are talking, at most once an hour.")
    }

    func testTurnOnCoversEveryApprovedNetworkThatSendsAlerts() {
        let hosts = LobbyIntro.turnOnHosts([
            membership("a.example"),
            membership("b.example", lobbyAlerts: nil),
            membership("c.example", status: .pending),
            membership("d.example", lobby: true),
            membership("e.example", lobby: false),
        ])
        XCTAssertEqual(hosts, ["a.example", "e.example"])
    }
}
