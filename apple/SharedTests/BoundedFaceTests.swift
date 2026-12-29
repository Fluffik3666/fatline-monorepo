import os
import XCTest
@testable import Fatline

/// A notification's face is read as it comes and stopped once it passes its limit, as
/// `PushMedia.bytes` reads it through `BoundedURLData`, rather than held whole in an extension iOS
/// ends past about 24 MB. The extension isn't in the test target, so this is the read it makes.
final class BoundedFaceTests: XCTestCase {
    /// Sends 400 KB every 20 ms, up to 10 times, with no length said first, as a network could.
    final class Trickle: URLProtocol, @unchecked Sendable {
        struct State: Sendable {
            var sent = 0
            var stopped = false
        }
        static let state = OSAllocatedUnfairLock(initialState: State())
        static let chunk = 400_000
        static let chunks = 10
        private var timer: Timer?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["content-type": "image/png"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let count = OSAllocatedUnfairLock(initialState: 0)
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
                guard let self else { return timer.invalidate() }
                let index = count.withLock { value in
                    defer { value += 1 }
                    return value
                }
                guard index < Self.chunks else {
                    timer.invalidate()
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                Self.state.withLock { $0.sent += 1 }
                client?.urlProtocol(self, didLoad: Data(repeating: 0x89, count: Self.chunk))
            }
            self.timer = timer
            RunLoop.current.add(timer, forMode: .common)
        }

        override func stopLoading() {
            timer?.invalidate()
            Self.state.withLock { $0.stopped = true }
        }
    }

    func testAFaceTooLargeIsStoppedOnceItPassesTheLimit() async throws {
        Trickle.state.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Trickle.self]
        let session = URLSession(configuration: configuration)
        do {
            _ = try await BoundedURLData.load(URLRequest(url: URL(string: "https://pine.example/media/face")!), in: session,
                                              maxBytes: 1_000_000, overflow: .fail, redirect: nil, cacheResponse: false)
            XCTFail("a face past its limit is nothing")
        } catch let failure as BoundedURLData.Failure {
            XCTAssertEqual((failure.error as? URLError)?.code, .dataLengthExceedsMaximum)
        }
        for _ in 0..<100 where !Trickle.state.withLock(\.stopped) { try await Task.sleep(for: .milliseconds(10)) }
        let state = Trickle.state.withLock { $0 }
        XCTAssertTrue(state.stopped, "the request is called off")
        XCTAssertLessThan(state.sent, Trickle.chunks, "stopped partway, at about 1 MB of 4")
        XCTAssertLessThanOrEqual(state.sent, 4)
    }
}
