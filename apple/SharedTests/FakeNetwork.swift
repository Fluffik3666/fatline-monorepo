import CryptoKit
import XCTest
@testable import Fatline

/// Stands in for a network or the relay: answers each request with the next answer, and keeps what
/// was sent. Out of answers, it says 500.
final class FakeNetwork: @unchecked Sendable {
    struct Answer {
        var status = 200
        var body = ""
        var etag: String?
        var serverTiming: String? = nil
        /// Thrown in place of an answer, as for a request that never got there.
        var error: URLError?
    }

    private let lock = NSLock()
    private var answers: [Answer]
    private var asked: [URLRequest] = []

    init(_ answers: [Answer]) { self.answers = answers }

    convenience init(_ answers: [(Int, String)]) { self.init(answers.map { Answer(status: $0.0, body: $0.1) }) }

    var sent: [URLRequest] { lock.withLock { asked } }

    var transport: NetworkClient.Transport {
        { [self] request in
            let answer = lock.withLock {
                asked.append(request)
                return answers.isEmpty ? Answer(status: 500) : answers.removeFirst()
            }
            if let error = answer.error { throw error }
            var headers: [String: String] = [:]
            if let etag = answer.etag { headers["etag"] = etag }
            if let timing = answer.serverTiming { headers["server-timing"] = timing }
            return (Data(answer.body.utf8), HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: headers)!)
        }
    }

    func json(_ index: Int) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(sent[index].httpBody)) as? [String: Any])
    }
}

extension NetworkMembership {
    /// A member let in and signed in for good: FID 3 at `host`, with a fresh network key and the token `token-1`.
    static func testMember(_ host: String = "pine.example") -> NetworkMembership {
        NetworkMembership(host: host, fid: 3, key: Curve25519.Signing.PrivateKey().rawRepresentation, issued: 0,
                          approval: "", status: .approved, token: "token-1", expires: .max)
    }
}
