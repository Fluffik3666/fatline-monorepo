import CryptoKit
import XCTest
@testable import Fatline

/// One dropped request, or one the app called off, shouldn't put up "Couldn't reach the network."
final class NetworkOutageTests: XCTestCase {
    /// Answers each request with the next outcome: an error, or a body sent back with a 200.
    private final class Line: @unchecked Sendable {
        private let lock = NSLock()
        private var outcomes: [Result<String, URLError>]
        private var sent: [String] = []

        init(_ outcomes: [Result<String, URLError>]) { self.outcomes = outcomes }

        var methods: [String] { lock.withLock { sent } }

        var transport: NetworkClient.Transport {
            { [self] request in
                let outcome = lock.withLock {
                    sent.append(request.httpMethod ?? "")
                    return outcomes.isEmpty ? .failure(URLError(.badServerResponse)) : outcomes.removeFirst()
                }
                let body = try outcome.get()
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
    }

    private let noInvites = #"{"invites":[]}"#
    private let start = Date(timeIntervalSince1970: 1_000_000)

    private func client(_ line: Line) -> NetworkClient {
        let membership = NetworkMembership.testMember("pine.example")
        return NetworkClient(membership: membership, transport: line.transport, retryDelay: .zero)
    }

    // MARK: The client

    func testAReadThatDropsGoesOnceMore() async throws {
        let line = Line([.failure(URLError(.networkConnectionLost)), .success(noInvites)])
        let invites = try await client(line).invites()
        XCTAssertEqual(invites.count, 0)
        XCTAssertEqual(line.methods, ["GET", "GET"])
    }

    func testAReadThatDropsTwiceIsUnreachable() async {
        let line = Line([.failure(URLError(.notConnectedToInternet)), .failure(URLError(.notConnectedToInternet)), .success(noInvites)])
        do {
            _ = try await client(line).invites()
            XCTFail("A read that dropped twice should be unreachable")
        } catch {
            XCTAssertEqual(error as? NetworkError, .unreachable)
        }
        XCTAssertEqual(line.methods, ["GET", "GET"])
    }

    func testAWriteThatDropsIsntSentAgain() async {
        let line = Line([.failure(URLError(.networkConnectionLost)), .success("{}")])
        do {
            _ = try await client(line).upload(Data([1]), type: "image/jpeg")
            XCTFail("A write that dropped should be unreachable")
        } catch {
            XCTAssertEqual(error as? NetworkError, .unreachable)
        }
        XCTAssertEqual(line.methods, ["POST"])
    }

    func testAReadThatTimedOutIsntSentAgain() async {
        let line = Line([.failure(URLError(.timedOut)), .success(noInvites)])
        do {
            _ = try await client(line).invites()
            XCTFail("A read that timed out should be unreachable")
        } catch {
            XCTAssertEqual(error as? NetworkError, .unreachable)
        }
        XCTAssertEqual(line.methods, ["GET"])
    }

    func testARequestCalledOffIsntUnreachable() async {
        let line = Line([.failure(URLError(.cancelled))])
        do {
            _ = try await client(line).invites()
            XCTFail("A request called off should throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(line.methods, ["GET"])
    }

    // MARK: When the banner shows

    func testQuickFailuresShowOnlyOnceTheyveLastedTheGrace() {
        var outage = NetworkOutage()
        XCTAssertFalse(outage.failed(started: start, now: start + 2))
        XCTAssertFalse(outage.failed(started: start + 6, now: start + 7))
        XCTAssertTrue(outage.failed(started: start + 11, now: start + 12))
    }

    func testOneReadThatTookLongerThanTheGraceWaitsForAnother() {
        var outage = NetworkOutage()
        XCTAssertFalse(outage.failed(started: start, now: start + 30), "one failed read only tries again")
        XCTAssertTrue(outage.failed(started: start + 34, now: start + 35))
        XCTAssertEqual(outage.count, 2)
    }

    func testAFailureLongAfterTheLastStartsOver() {
        var outage = NetworkOutage()
        _ = outage.failed(started: start, now: start + 1)
        XCTAssertTrue(outage.failed(started: start + 60, now: start + 61))
        // Back after the app was away: the first failure is quiet again.
        XCTAssertFalse(outage.failed(started: start + 3600, now: start + 3601))
    }

    func testAFreshOutageStartsQuiet() {
        var outage = NetworkOutage()
        _ = outage.failed(started: start, now: start + 1)
        XCTAssertTrue(outage.failed(started: start + 9, now: start + 10))
        outage = NetworkOutage()
        XCTAssertFalse(outage.failed(started: start + 20, now: start + 21))
    }

    /// A read under way as iOS suspended the app comes back failed when it's opened again, its start hours
    /// ago. Time away doesn't count, or the banner would flash on opening the app, until the next read.
    func testTimeAwayDoesntCountTowardTheGrace() {
        var outage = NetworkOutage()
        let back = start + 3600
        XCTAssertFalse(outage.failed(started: start, now: back + 0.2, inFrontSince: back))
        XCTAssertFalse(outage.failed(started: back + 4.2, now: back + 4.3, inFrontSince: back), "4 seconds since coming back")
        XCTAssertTrue(outage.failed(started: back + 8.3, now: back + 8.4, inFrontSince: back))
    }

    func testAReadStartedAfterComingForwardCountsFromItsStart() {
        var outage = NetworkOutage()
        XCTAssertFalse(outage.failed(started: start + 5, now: start + 6, inFrontSince: start))
        XCTAssertFalse(outage.failed(started: start + 10, now: start + 12, inFrontSince: start), "7 seconds from the first read's start")
        XCTAssertTrue(outage.failed(started: start + 16, now: start + 17, inFrontSince: start))
    }
}
