import Foundation

enum HTTP {
    static let detailsEnabled = ProcessInfo.processInfo.environment["FATLINE_PERF_DETAILS"] != "0"

    /// Connection and protocol facts captured from `URLSessionTaskMetrics` for a completed request.
    struct RequestMetrics: Sendable, Equatable {
        /// `networkProtocolName` of the network transaction (e.g. `"h3"`, `"h2"`, `"http/1.1"`).
        let networkProtocol: String?
        /// Whether the request reused an existing connection instead of opening a new one.
        let reusedConnection: Bool
        var phases: Phases?
    }

    struct Phases: Sendable, Equatable {
        let dns, connect, tls, wait, download: Int?

        init(_ tx: URLSessionTaskTransactionMetrics) {
            dns = Self.interval(tx.domainLookupStartDate, tx.domainLookupEndDate)
            connect = Self.interval(tx.connectStartDate, tx.connectEndDate)
            tls = Self.interval(tx.secureConnectionStartDate, tx.secureConnectionEndDate)
            wait = Self.interval(tx.requestEndDate, tx.responseStartDate)
            download = Self.interval(tx.responseStartDate, tx.responseEndDate)
        }

        static func interval(_ start: Date?, _ end: Date?) -> Int? {
            guard let start, let end, end >= start else { return nil }
            return Int((end.timeIntervalSince(start) * 1000).rounded())
        }
    }

    final class MetricsBox: @unchecked Sendable {
        let foregroundFeed: Bool
        init(foregroundFeed: Bool) { self.foregroundFeed = foregroundFeed }

        private let lock = NSLock()
        private var value: RequestMetrics?
        func set(_ metrics: RequestMetrics) { lock.withLock { value = metrics } }
        func get() -> RequestMetrics? { lock.withLock { value } }
    }

    /// Optional per-task sink for `loadResponse(_:)`, so callers like `NetworkClient` can read
    /// `URLSessionTaskMetrics` without changing the `Transport` closure signature.
    @TaskLocal static var currentMetrics: MetricsBox?

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let session = makeSession(resourceTimeout: 60)
    /// For a body over `largeBody`, such as a picture on a slow phone connection, which can take longer
    /// than `session` allows in all and would otherwise fail at 60 seconds however it was going.
    private static let largeSession = makeSession(resourceTimeout: 180)
    /// A body past this is a large upload: it gets `largeSession`, and a longer silence before it gives up.
    static let largeBody = 1_000_000

    private static func makeSession(resourceTimeout: TimeInterval) -> URLSession {
        // Persistent configuration keeps TLS 1.3 session tickets and Cloudflare Alt-Svc HTTP/3 upgrades
        // across launches while keeping zero disk HTTP cache or cookie storage.
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        // A request's own timeout only limits silence, so this stops a server that answers very slowly.
        configuration.timeoutIntervalForResource = resourceTimeout
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    /// Far above any real page. The server is chosen by the person, so its answers aren't trusted.
    private static let maxBodyBytes = 16 * 1024 * 1024

    static func load(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await loadResponse(request)
        return (data, response.statusCode)
    }

    /// Keeps the underlying error and headers, so a caller can report what went wrong.
    static func loadResponse(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let large = (request.httpBody?.count ?? 0) > largeBody
            let (data, response, metrics) = try await BoundedURLData.loadWithMetrics(
                request, in: large ? largeSession : session, maxBytes: maxBodyBytes, overflow: .fail, redirect: nil
            )
            if let metrics { Self.currentMetrics?.set(metrics) }
            return (data, response)
        } catch let failure as BoundedURLData.Failure {
            throw failure.error
        }
    }

    /// Warms DNS + TCP/TLS 1.3/HTTP/3 in `session` on cold launch with a zero-D1, unauthenticated `HEAD`
    /// so the first authenticated feed read reuses an already-warm connection.
    static func prewarm(host: String) {
        let scheme = host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1") ? "http" : "https"
        guard let url = URL(string: "\(scheme)://\(host)/.well-known/apple-app-site-association") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        let task = session.dataTask(with: request) { _, _, _ in }
        task.priority = URLSessionTask.lowPriority
        task.resume()
    }
}

/// Reads an HTTP body in whole `Data` chunks instead of byte-by-byte `AsyncBytes`, enforcing a size limit
/// and redirect rule as headers and chunks arrive.
enum BoundedURLData {
    enum Overflow: Sendable {
        /// Throws `URLError(.dataLengthExceedsMaximum)` when headers or chunks pass `maxBytes`.
        case fail
        /// Keeps the first `maxBytes` and cancels the rest without throwing; also returns non-empty partial bytes on mid-body EOF.
        case truncate
    }

    struct Failure: Error {
        let error: Error
        let response: HTTPURLResponse?
    }

    private final class Loader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let overflow: Overflow
        private let redirect: (@Sendable (HTTPURLResponse, URLRequest) -> URLRequest?)?
        private let acceptStatus: (@Sendable (Int) -> Bool)?
        private let cacheResponse: Bool
        private let collectPhases: Bool

        private let lock = NSLock()
        private var continuation: CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>?
        private var task: URLSessionDataTask?
        private var response: HTTPURLResponse?
        private var metrics: HTTP.RequestMetrics?
        private var data = Data()
        private var finished = false
        private var cancelledByCaller = false

        init(
            maxBytes: Int,
            overflow: Overflow,
            redirect: (@Sendable (HTTPURLResponse, URLRequest) -> URLRequest?)?,
            acceptStatus: (@Sendable (Int) -> Bool)?,
            cacheResponse: Bool,
            collectPhases: Bool
        ) {
            self.collectPhases = collectPhases
            self.maxBytes = maxBytes
            self.overflow = overflow
            self.redirect = redirect
            self.acceptStatus = acceptStatus
            self.cacheResponse = cacheResponse
        }

        func start(
            request: URLRequest,
            in session: URLSession,
            continuation: CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>
        ) {
            let task = session.dataTask(with: request)
            if HTTP.currentMetrics?.foregroundFeed == true { task.priority = URLSessionTask.highPriority }
            task.delegate = self
            let shouldCancel = lock.withLock { () -> Bool in
                if cancelledByCaller {
                    finished = true
                    return true
                }
                self.continuation = continuation
                self.task = task
                return false
            }
            if shouldCancel {
                task.cancel()
                continuation.resume(throwing: Failure(error: URLError(.cancelled), response: nil))
                return
            }
            task.resume()
        }

        func cancelFromCaller() {
            let taskToCancel = lock.withLock { () -> URLSessionDataTask? in
                cancelledByCaller = true
                return task
            }
            taskToCancel?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(redirect?(response, request))
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                let pending = takeContinuation(response: nil)
                completionHandler(.cancel)
                pending?.resume(throwing: Failure(error: URLError(.badServerResponse), response: nil))
                return
            }
            if let acceptStatus, !acceptStatus(http.statusCode) {
                let pending = takeContinuation(response: http)
                completionHandler(.cancel)
                pending?.resume(returning: (Data(), http, nil))
                return
            }
            if overflow == .fail, http.expectedContentLength > Int64(maxBytes) {
                let pending = takeContinuation(response: http)
                completionHandler(.cancel)
                pending?.resume(throwing: Failure(error: URLError(.dataLengthExceedsMaximum), response: http))
                return
            }
            lock.withLock {
                guard !finished else { return }
                self.response = http
                if http.expectedContentLength > 0 {
                    data.reserveCapacity(Int(min(http.expectedContentLength, Int64(maxBytes))))
                }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            enum Action {
                case none
                case failOverflow(CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>?, HTTPURLResponse?)
                case finishTruncated(CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>?, Data, HTTPURLResponse)
            }
            let action: Action = lock.withLock {
                guard !finished else { return .none }
                switch overflow {
                case .fail:
                    if chunk.count > maxBytes - data.count {
                        finished = true
                        let pending = continuation
                        continuation = nil
                        return .failOverflow(pending, response)
                    }
                    data.append(chunk)
                    return .none
                case .truncate:
                    let remaining = maxBytes - data.count
                    if remaining > 0 {
                        if chunk.count <= remaining {
                            data.append(chunk)
                        } else {
                            data.append(chunk.prefix(remaining))
                        }
                    }
                    if data.count >= maxBytes, let response {
                        finished = true
                        let pending = continuation
                        continuation = nil
                        return .finishTruncated(pending, data, response)
                    }
                    return .none
                }
            }
            switch action {
            case .none:
                break
            case .failOverflow(let pending, let response):
                dataTask.cancel()
                pending?.resume(throwing: Failure(error: URLError(.dataLengthExceedsMaximum), response: response))
            case .finishTruncated(let pending, let result, let response):
                dataTask.cancel()
                pending?.resume(returning: (result, response, nil))
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            willCacheResponse proposedResponse: CachedURLResponse,
            completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
        ) {
            completionHandler(cacheResponse ? proposedResponse : nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting taskMetrics: URLSessionTaskMetrics) {
            let tx = taskMetrics.transactionMetrics.last(where: { $0.resourceFetchType == .networkLoad })
                ?? taskMetrics.transactionMetrics.last
            guard let tx else { return }
            var collected = HTTP.RequestMetrics(networkProtocol: tx.networkProtocolName, reusedConnection: tx.isReusedConnection)
            if collectPhases, tx.resourceFetchType == .networkLoad {
                collected.phases = HTTP.Phases(tx)
            }
            lock.withLock { self.metrics = collected }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            enum Outcome {
                case alreadyFinished
                case success(CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>?, Data, HTTPURLResponse, HTTP.RequestMetrics?)
                case failure(CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>?, Error, HTTPURLResponse?)
            }
            let outcome: Outcome = lock.withLock {
                guard !finished else { return .alreadyFinished }
                finished = true
                let pending = continuation
                continuation = nil
                if let error {
                    if overflow == .truncate, !cancelledByCaller, !data.isEmpty, let response {
                        return .success(pending, data, response, metrics)
                    }
                    return .failure(pending, error, response)
                }
                guard let response else {
                    return .failure(pending, URLError(.badServerResponse), nil)
                }
                return .success(pending, data, response, metrics)
            }
            switch outcome {
            case .alreadyFinished:
                break
            case .success(let pending, let data, let response, let metrics):
                pending?.resume(returning: (data, response, metrics))
            case .failure(let pending, let error, let response):
                pending?.resume(throwing: Failure(error: error, response: response))
            }
        }

        private func takeContinuation(response: HTTPURLResponse?) -> CheckedContinuation<(Data, HTTPURLResponse, HTTP.RequestMetrics?), Error>? {
            lock.withLock {
                guard !finished else { return nil }
                finished = true
                self.response = response
                let pending = continuation
                continuation = nil
                return pending
            }
        }
    }

    static func load(
        _ request: URLRequest,
        in session: URLSession,
        maxBytes: Int,
        overflow: Overflow = .fail,
        redirect: (@Sendable (HTTPURLResponse, URLRequest) -> URLRequest?)? = nil,
        acceptStatus: (@Sendable (Int) -> Bool)? = nil,
        cacheResponse: Bool = true
    ) async throws -> (Data, HTTPURLResponse) {
        let (data, response, _) = try await loadWithMetrics(
            request,
            in: session,
            maxBytes: maxBytes,
            overflow: overflow,
            redirect: redirect,
            acceptStatus: acceptStatus,
            cacheResponse: cacheResponse
        )
        return (data, response)
    }

    static func loadWithMetrics(
        _ request: URLRequest,
        in session: URLSession,
        maxBytes: Int,
        overflow: Overflow = .fail,
        redirect: (@Sendable (HTTPURLResponse, URLRequest) -> URLRequest?)? = nil,
        acceptStatus: (@Sendable (Int) -> Bool)? = nil,
        cacheResponse: Bool = true
    ) async throws -> (Data, HTTPURLResponse, HTTP.RequestMetrics?) {
        let loader = Loader(
            maxBytes: maxBytes,
            overflow: overflow,
            redirect: redirect,
            acceptStatus: acceptStatus,
            cacheResponse: cacheResponse,
            collectPhases: HTTP.currentMetrics?.foregroundFeed == true && HTTP.detailsEnabled
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                loader.start(request: request, in: session, continuation: continuation)
            }
        } onCancel: {
            loader.cancelFromCaller()
        }
    }
}
