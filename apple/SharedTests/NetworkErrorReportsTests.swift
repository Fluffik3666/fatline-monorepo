import CryptoKit
import XCTest
@testable import Fatline

/// Errors from a network go to its admin once, and offline and ended sessions go to
/// no one.
final class NetworkErrorReportsTests: XCTestCase {
    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        private var failures: [NetworkFailure] = []
        func add(_ failure: NetworkFailure) { lock.withLock { failures.append(failure) } }
        var all: [NetworkFailure] { lock.withLock { failures } }
    }

    private func client(_ server: FakeNetwork, heard: Heard) -> NetworkClient {
        let membership = NetworkMembership.testMember("pine.example")
        var client = NetworkClient(membership: membership, transport: server.transport, retryDelay: .zero, answers: NetworkAnswers())
        client.onError = { heard.add($0) }
        return client
    }

    /// A story that ended while it was on screen answers 404 to Seen, which is expected and goes to no one.
    /// Anything else on that call still reaches the admin.
    func testAStoryThatEndedIsntAnErrorButSeensOtherFailuresAre() async {
        let heard = Heard()
        let server = FakeNetwork([
            .init(status: 404, body: #"{"message":"That story has ended."}"#),
            .init(status: 500, body: #"{"message":"Something went wrong on the server."}"#),
        ])
        let client = client(server, heard: heard)
        do {
            try await client.markSeen("0xabc")
            XCTFail("A 404 still throws")
        } catch {
            XCTAssertEqual(error as? NetworkError, .server(status: 404, message: "That story has ended."))
        }
        XCTAssertEqual(heard.all, [])
        try? await client.markSeen("0xdef")
        XCTAssertEqual(heard.all, [NetworkFailure(message: "Something went wrong on the server.", request: "POST /stories/0xdef/seen", status: 500)])
    }

    func testTheNetworksErrorsAndAnswersItCantReadAreHeardWithTheirRequest() async {
        let heard = Heard()
        let server = FakeNetwork([
            .init(status: 500, body: #"{"message":"Something went wrong on the server."}"#),
            .init(body: "not json"),
            .init(status: 400, body: #"{"message":"A note is at most 280 characters."}"#),
        ])
        let client = client(server, heard: heard)
        _ = try? await client.feed()
        _ = try? await client.members()
        try? await client.report("0x01", note: "x")
        XCTAssertEqual(heard.all, [
            NetworkFailure(message: "Something went wrong on the server.", request: "GET /feed", status: 500),
            NetworkFailure(message: "The network sent something Fatline couldn’t read.", request: "GET /members"),
            NetworkFailure(message: "A note is at most 280 characters.", request: "POST /reports", status: 400),
        ])
    }

    func testOfflineAnEndedSessionAnOldBuildAndReportingItselfAreHeardByNoOne() async {
        let heard = Heard()
        let server = FakeNetwork([
            .init(error: URLError(.notConnectedToInternet)),
            .init(error: URLError(.notConnectedToInternet)),
            .init(status: 401, body: #"{"message":"Sign in again."}"#),
            .init(status: 426, body: #"{"message":"Update Fatline."}"#),
            .init(status: 500, body: #"{"message":"Down."}"#),
        ])
        let client = client(server, heard: heard)
        _ = try? await client.feed()
        _ = try? await client.feed()
        _ = try? await client.feed()
        try? await client.reportError(NetworkFailure(message: "Down."))
        XCTAssertEqual(heard.all, [])
    }

    func testTheSameWordsGoOnceInAFewMinutesAndAtMost30AnHour() {
        let reports = NetworkErrorReports()
        let start = Date(timeIntervalSince1970: 1_000_000)
        let failure = NetworkFailure(message: "Down.", request: "GET /feed", status: 500)
        XCTAssertTrue(reports.shouldSend(failure, to: "pine.example", now: start))
        XCTAssertFalse(reports.shouldSend(NetworkFailure(message: "Down."), to: "pine.example", now: start + 60), "the same words, from a screen")
        XCTAssertTrue(reports.shouldSend(failure, to: "oak.example", now: start + 60), "another network")
        XCTAssertTrue(reports.shouldSend(failure, to: "pine.example", now: start + NetworkErrorReports.quiet))
        for index in 2..<NetworkErrorReports.hourly {
            XCTAssertTrue(reports.shouldSend(NetworkFailure(message: "Error \(index)"), to: "pine.example", now: start + 400))
        }
        XCTAssertFalse(reports.shouldSend(NetworkFailure(message: "One too many"), to: "pine.example", now: start + 400))
        XCTAssertTrue(reports.shouldSend(NetworkFailure(message: "One too many"), to: "pine.example", now: start + 400 + 3600))
    }
}
