import ImageIO
import SwiftUI

extension FeedCast {
    private final class LinkedTextEntry: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let mentionDetector = try? NSRegularExpression(
        pattern: "(?<![\\w@])@([a-z0-9][a-z0-9-]*(?:\\.eth)?)",
        options: [.caseInsensitive]
    )
    nonisolated(unsafe) private static let linkedTextCache: NSCache<NSString, LinkedTextEntry> = {
        let cache = NSCache<NSString, LinkedTextEntry>()
        cache.countLimit = 512
        return cache
    }()

    /// Cast text with its web links made active. The server leaves a link out of `links` when the
    /// text already has it, so this is the only way to open those. Each link opens the address its
    /// own text spells out, and nothing else in the text changes.
    static func linkedText(_ text: String) -> AttributedString {
        guard !text.isEmpty else { return AttributedString() }
        let cacheKey = "p\0\(text)" as NSString
        if let cached = linkedTextCache.object(forKey: cacheKey) { return cached.value }
        var linked = AttributedString(text)
        let matches = linkDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        // Each link is a nested piece of text, so a cast of nothing but links can't be allowed to make thousands.
        for match in matches.prefix(20) {
            guard var url = match.url, let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http", let host = url.host()?.lowercased(),
                  // A host in another alphabet can look just like a familiar one, so it stays plain text.
                  host.allSatisfy(\.isASCII), !host.split(separator: ".").contains(where: { $0.hasPrefix("xn--") }),
                  let range = Range(match.range, in: linked) else { continue }
            // The detector assumes http for a bare address. Only an address written with http keeps it.
            if scheme == "http", let written = Range(match.range, in: text), !text[written].lowercased().hasPrefix("http:"),
               let secure = URL(string: "https" + url.absoluteString.dropFirst(4)) {
                url = secure
            }
            linked[range].link = url
            linked[range][AttributeScopes.SwiftUIAttributes.UnderlineStyleAttribute.self] = .single
        }
        linkedTextCache.setObject(LinkedTextEntry(linked), forKey: cacheKey)
        return linked
    }

    /// The scheme of a link to a member a post mentions, which a network screen opens as their card.
    static let memberScheme = "fatline-member"

    /// The name a post starts with to send feedback. No member can have it, so it's never a mention,
    /// but it's green like one so the words after it read the same way.
    static let feedbackName = "feedback"

    /// `linkedText`, with each @username in `mentions` linked to that member's card, and @feedback green.
    static func linkedText(_ text: String, mentions: [String: UInt64]?) -> AttributedString {
        let mentions = mentions ?? [:]
        // Most rows skip mention lookup. Reject those with a byte scan before the
        // Unicode search, even when we already warmed the attributed text cache.
        guard text.utf8.contains(UInt8(ascii: "@")), text.contains("@"),
              !mentions.isEmpty || text.localizedCaseInsensitiveContains("@\(feedbackName)") else {
            return linkedText(text)
        }
        let sortedMentions = mentions.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ",")
        let cacheKey = "m\0\(sortedMentions)\0\(text)" as NSString
        if let cached = linkedTextCache.object(forKey: cacheKey) { return cached.value }
        var linked = linkedText(text)
        for match in mentionDetector?.matches(in: text, range: NSRange(text.startIndex..., in: text)).prefix(20) ?? [] {
            guard let nameRange = Range(match.range(at: 1), in: text),
                  let range = Range(match.range, in: linked), linked[range].link == nil else { continue }
            let name = String(text[nameRange]).lowercased()
            if name == feedbackName {
                linked[range].foregroundColor = FatlineStyle.mention
                continue
            }
            guard let fid = mentions[name],
                  let url = URL(string: "\(memberScheme):\(fid)") else { continue }
            linked[range].link = url
            linked[range].foregroundColor = FatlineStyle.mention
        }
        linkedTextCache.setObject(LinkedTextEntry(linked), forKey: cacheKey)
        return linked
    }

    /// The member a `memberScheme` link names.
    static func member(in url: URL) -> UInt64? {
        guard url.scheme == memberScheme else { return nil }
        return UInt64(url.absoluteString.dropFirst(memberScheme.count + 1))
    }
}

/// Downloads and shrinks avatars and cast pictures. Shrunk images stay in memory so a row scrolled back
/// into view draws at its final size, and the downloads themselves are cached on disk between launches.
/// A cast's author picks these addresses, so a download and the image inside it both have a size limit.
@MainActor
enum CastImages {
    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    /// A redirect gets the same check as the address in the cast, or a host could use one to get around it.
    nonisolated static func allowedRedirect(_ response: HTTPURLResponse, _ request: URLRequest) -> URLRequest? {
        request.url.flatMap { FeedCast.imageURL($0.absoluteString) } == nil ? nil : request
    }

    final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            CastImages.allowedRedirect(response, request)
        }
    }

    /// How large a cast's picture is kept for the feed, and for the iPhone's picture viewer, which
    /// zooms in. The viewer shows the feed's copy until its own loads.
    static let feedPicturePixels = 1400
    static let viewerPicturePixels = 3072
    /// Your post's picture on an Activity row, 64 points square: enough for its short side at 3x.
    static let activityPicturePixels = 384

    /// The sizes a picture in a swiping row is kept at, besides the feed's, so the viewer can find it.
    static let rowPictureSizes = [768, 1024, 1280]

    /// Who a picture is for: the feed (its rows, faces, marks and cards), or a viewer open over it (the
    /// picture viewer, stories), whose pictures are kept apart in `viewerMemory`.
    enum Use: Sendable {
        case feed, viewer, storyPrewarm

        /// A viewer's picture is the one someone is looking at, so its work runs ahead of the feed's.
        var priority: TaskPriority { self == .viewer ? .userInitiated : .utility }
        /// Opening a picture goes first. A story nobody has tapped waits behind feed rows.
        var decodePriority: Operation.QueuePriority {
            switch self {
            case .viewer: .veryHigh
            case .feed: .normal
            case .storyPrewarm: .low
            }
        }
        var decodeService: QualityOfService { self == .viewer ? .userInitiated : .utility }
    }

    /// What the viewers' pictures may use in memory: room for one 3,072 px square (about 38 MB), or for
    /// several of a network's pictures, which are at most 1,280 px.
    static let viewerMemoryLimit = 40_000_000

    /// Enough pixels on its long side for a picture of width over height `ratio` to fill its box in a
    /// swiping row at 3x, cropped as the row crops it, rounded up to one of `rowPictureSizes`. A 4:3
    /// photo takes 1,024 instead of the feed's 1,400, about half the memory, so a post's ten pictures
    /// fit the cache beside the rest of the feed. Without a shape, the feed's size.
    static func rowPicturePixels(ratio: CGFloat?) -> Int {
        guard let ratio, ratio > 0 else { return feedPicturePixels }
        let height = FatlineStyle.pictureRowHeight * 3
        let box = min(max(ratio, FatlineStyle.pictureRowTallest), FatlineStyle.pictureRowWidest)
        // Filling a box `height * box` wide and `height` tall, the picture's height at that scale.
        let scaled = max(height * box / ratio, height)
        let longest = (max(ratio, 1) * scaled).rounded()
        return rowPictureSizes.first { CGFloat($0) >= longest } ?? feedPicturePixels
    }

    /// The best copy already decoded for a zooming viewer. A thumbnail strictly smaller than
    /// its decode limit already has every source pixel. At the limit it may still need an upgrade.
    static func viewerCopy(identity: String) -> (image: CGImage, full: Bool)? {
        if let image = cached(identity: identity, maxPixels: viewerPicturePixels) { return (image, true) }
        if let image = cached(identity: identity, maxPixels: feedPicturePixels) {
            return (image, max(image.width, image.height) < feedPicturePixels)
        }
        for size in rowPictureSizes.reversed() {
            if let image = cached(identity: identity, maxPixels: size) {
                return (image, max(image.width, image.height) < size)
            }
        }
        return nil
    }

    nonisolated private static let maxDownloadBytes = 25_000_000
    nonisolated private static let maxSourcePixels = 100_000_000
    /// The formats people post. The system can read dozens more, like camera RAW, and each one is more
    /// decoding code that a stranger's file could reach.
    nonisolated private static let formats: Set<String> = [
        "public.jpeg", "public.png", "com.compuserve.gif", "org.webmproject.webp", "public.heic", "public.avif"
    ]
    /// Every picture but the viewers' (the feed's pictures, faces, networks' marks), by `key`, which a row
    /// scrolled back into view draws from. Nothing clears it by hand: NSCache drops pictures past
    /// `Platform.imageMemoryLimit`, and the system takes them when memory runs short.
    private static let memory: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = Platform.imageMemoryLimit
        return cache
    }()
    /// The viewers' pictures, by `key`. Kept apart so paging through a post's pictures at full size, or a
    /// run of stories, can't push the feed's pictures and faces out of `memory`. Cleared the same way, past
    /// `viewerMemoryLimit`.
    private static let viewerMemory: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = viewerMemoryLimit
        return cache
    }()
    /// Pictures downloading, by canonical link, each shared by every size decoded from it. `SharedWork`
    /// says what clears an entry: the download ending, or the last caller waiting for it being cancelled.
    private static let downloads = SharedWork<URL, Fetched>()
    /// Pictures downloading and decoding, by `key`, each shared by everyone showing it at that size.
    /// Cleared the same way.
    private static let loads = SharedWork<String, Loaded>()
    /// A tap joining a speculative load can promote its one decode, even during download.
    private static var storyDecodes: [String: DecodeJob] = [:]
    /// Scope test observations to the requested image. The host app may be loading other pictures.
    static func callersWaiting(_ url: URL, maxPixels: Int) -> Int {
        loads.waiters(for: key(identity(url), maxPixels))
    }

    static func downloadWaiters(_ url: URL) -> Int {
        downloads.waiters(for: canonicalURL(url))
    }

    /// Where pictures download. A test puts a stub's session here, then this one back.
    static var session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.urlCache = URLCache(memoryCapacity: 0, diskCapacity: Platform.imageDiskLimit, directory: Platform.pictureCacheFolder)
        return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
    }()
    /// Bumped after each feed read, so a picture that failed tries again then. See `retryRound`.
    @Observable final class Retries { var round = 0 }
    private static let retries = Retries()
    /// Debug's fresh downloads, which keep nothing, so a check never changes what the feed has cached.
    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: Redirects(), delegateQueue: nil)
    }()

    // This launch's pictures, by scope (a network's host, or elsewhere), for Debug.
    private(set) static var loadedCount: [String: Int] = [:]
    private(set) static var failedCount: [String: Int] = [:]
    private static var startedAt: [String: (scope: String, at: Date)] = [:]

    /// A download, and the image in it or why there isn't one.
    private struct Loaded: Sendable {
        let image: CGImage?
        /// In a few words, such as "HTTP 403" or "didn't decode (image/avif)".
        let problem: String?
    }

    /// What came back for a picture's address.
    struct Fetched: Sendable {
        var data: Data?
        var status: Int?
        var type: String?
        /// Why there's no data, in a few words.
        var problem: String?
        var response: HTTPURLResponse? = nil
    }

    /// One picture as Debug tried it: fetched fresh or from the cache alone, then decoded as the feed would.
    struct Probe: Sendable {
        let fetched: Fetched
        let decoded: Bool
    }

    /// Strips a network link's expiring signature (`/media/…?e=&s=`, nothing else in the query) so memory
    /// and disk caches reuse the image's own path. Any other link keeps its query: on other hosts, as on
    /// `pbs.twimg.com/media/…?name=small`, it can pick a different picture.
    nonisolated static func canonicalURL(_ url: URL) -> URL {
        guard url.path().hasPrefix("/media/"), url.query != nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, items.count == 2,
              (items[0].name == "e" && items[1].name == "s") ||
              (items[0].name == "s" && items[1].name == "e") else { return url }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    /// Stable string identity for a picture URL across `/media/` signature rotations.
    nonisolated static func identity(_ url: URL) -> String {
        guard url.path().hasPrefix("/media/"), let query = url.query else { return url.absoluteString }
        // The server emits ?e=…&s=…. Memory lookups only need the prefix. Accept either order
        // with exactly two parameters. Escaped names and relative URLs use the canonical parser.
        let ampersand = UInt8(ascii: "&")
        if url.baseURL == nil, let separator = query.utf8.firstIndex(of: ampersand),
           query.utf8.lastIndex(of: ampersand) == separator,
           (query.hasPrefix("e=") && query[separator...].hasPrefix("&s=")) ||
           (query.hasPrefix("s=") && query[separator...].hasPrefix("&e=")) {
            let text = url.absoluteString
            if let end = text.utf8.firstIndex(of: UInt8(ascii: "?")) { return String(text[..<end]) }
        }
        return canonicalURL(url).absoluteString
    }

    /// A network's picture links change on rotation, so its pictures are kept by canonical URL and size.
    private static func key(_ identity: String, _ maxPixels: Int) -> String {
        "\(maxPixels) \(identity)"
    }

    /// Where a picture belongs, for the Launch Log and Debug's counts: the network serving it, or elsewhere.
    nonisolated static func scope(of url: URL) -> String {
        guard url.path().hasPrefix("/media/"), let host = url.host() else { return LaunchLog.elsewhere }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    /// Downloads in `scope` still going after `seconds`.
    static func waiting(_ scope: String, longerThan seconds: TimeInterval) -> Int {
        startedAt.values.filter { $0.scope == scope && Date.now.timeIntervalSince($0.at) > seconds }.count
    }

    /// Drops every picture kept, on disk and in memory. iOS doesn't empty the folder they're in
    /// (`Platform.pictureCacheFolder`), so leaving a network does.
    static func forgetKept() {
        session.configuration.urlCache?.removeAllCachedResponses()
        memory.removeAllObjects()
        viewerMemory.removeAllObjects()
    }

    /// What the downloads cached on disk take up.
    static var cacheBytes: Int { session.configuration.urlCache?.currentDiskUsage ?? 0 }

    /// The picture in memory at this size, whichever use kept it. Memory drops pictures (iOS empties it
    /// while the app is in the background, and it holds only so much), so a view that draws one from here
    /// keeps it in its own state too, as it keeps one it loaded. One that didn't fell back to its
    /// placeholder the next time it drew, as a row does when the members come back with freshly signed
    /// links, and nothing loaded the picture again, since its load runs only when the link's identity changes.
    static func cached(_ url: URL, maxPixels: Int) -> CGImage? {
        cached(identity: identity(url), maxPixels: maxPixels)
    }

    /// Rows already have the canonical identity for their task and loaded state.
    static func cached(identity: String, maxPixels: Int) -> CGImage? {
        let key = key(identity, maxPixels) as NSString
        let image = (memory.object(forKey: key) ?? viewerMemory.object(forKey: key))?.image
        HitchMonitor.shared.details.cacheLookup(hit: image != nil)
        return image
    }

    /// Which memory holds a picture at this size, for tests.
    static func kept(_ url: URL, maxPixels: Int) -> Use? {
        let key = key(identity(url), maxPixels) as NSString
        if memory.object(forKey: key) != nil { return .feed }
        return viewerMemory.object(forKey: key) != nil ? .viewer : nil
    }

    /// Goes up after each feed read. A picture that failed puts this in its `.task(id:)`, so it tries
    /// again on the next read instead of staying "Image unavailable" until its row is rebuilt.
    static var retryRound: Int { retries.round }

    /// A feed was read: pictures that failed may try again.
    static func feedRead() { retries.round += 1 }

    /// The picture at `url`, at most `maxPixels` on its long side; `nil` when it fails. A caller cancelled
    /// while it waits, as a row scrolled past is, gets `nil` at once, and the download and decode stop
    /// once nobody else is waiting for them. Kept in the memory for `use`, or, joining a load already
    /// under way at this size, wherever that one keeps it.
    static func load(_ url: URL, maxPixels: Int, for use: Use = .feed) async -> CGImage? {
        let identity = identity(url)
        if let found = cached(identity: identity, maxPixels: maxPixels) { return found }
        let key = key(identity, maxPixels)
        if use == .viewer { storyDecodes[key]?.prioritizeViewer() }
        let prewarm = use == .storyPrewarm && loads.waiters(for: key) == 0 ? DecodeJob() : nil
        if let prewarm { storyDecodes[key] = prewarm }
        defer {
            if let prewarm, storyDecodes[key] === prewarm { storyDecodes[key] = nil }
        }
        return await loads.value(for: key, priority: use.priority) {
            await decodeOnce(url, maxPixels: maxPixels, key: key, for: use, prewarm: prewarm)
        }?.image
    }

    /// One picture's download, decode and place in memory, run once for everyone waiting on its `key`.
    private static func decodeOnce(_ url: URL, maxPixels: Int, key: String, for use: Use, prewarm: DecodeJob?) async -> Loaded {
        let scope = scope(of: url)
        let started = Date.now
        let signpost = PerfSignposts.begin("imageLoad", scope)
        defer { PerfSignposts.end("imageLoad", signpost) }
        startedAt[key] = (scope, started)
        // Work started after this one was cancelled may have its own entry by now.
        defer { if startedAt[key]?.at == started { startedAt[key] = nil } }
        let session = session
        let fetched = await downloads.value(for: canonicalURL(url), priority: use.priority) {
            await fetch(url, session: session)
        }
        // Cancelled: nobody's waiting, and there's no failure to report.
        guard let fetched else { return Loaded(image: nil, problem: "cancelled") }
        let loaded = await settle(fetched, url: url, maxPixels: maxPixels, for: use, session: session, prewarm: prewarm)
        if let image = loaded.image {
            let kept = use == .feed ? memory : viewerMemory
            kept.setObject(Entry(image), forKey: key as NSString, cost: image.bytesPerRow * image.height)
            HitchMonitor.shared.details.note(.image)
            loadedCount[scope, default: 0] += 1
        } else if !Task.isCancelled {
            failedCount[scope, default: 0] += 1
            LaunchLog.record(.failed, "Picture failed", loaded.problem ?? "failed", scope: scope)
        }
        return loaded
    }

    /// Downloads a picture to disk without decoding it, so it opens from disk later instead of waiting on the
    /// network. For story rings past the few decoded ahead, so a tap on one doesn't wait for the download.
    /// Joins a download already under way, leaves one already on disk, and waits for Wi-Fi or a plan without
    /// Low Data Mode.
    static func download(_ url: URL) async {
        let session = session
        guard let fetched = await downloads.value(for: canonicalURL(url), priority: .utility, work: {
            await fetch(url, session: session, ahead: true)
        }) else { return }
        await keepUndecoded(fetched, url: url, session: session)
    }

    /// A download kept on disk under its canonical link, as `settle` keeps one that decoded, when it reads as
    /// a picture without decoding it. One already on disk comes back with no response and stays as it is.
    @concurrent nonisolated private static func keepUndecoded(_ fetched: Fetched, url: URL, session: URLSession) async {
        guard let data = fetched.data, let response = fetched.response,
              let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return }
        session.configuration.urlCache?.storeCachedResponse(
            CachedURLResponse(response: response, data: data, storagePolicy: .allowed),
            for: URLRequest(url: canonicalURL(url))
        )
    }

    /// A download decoded, and kept on disk under its canonical link once it decodes. Off the main actor,
    /// since it reads and writes the disk.
    @concurrent nonisolated private static func settle(_ fetched: Fetched, url: URL, maxPixels: Int, for use: Use, session: URLSession, prewarm: DecodeJob?) async -> Loaded {
        let canonical = canonicalURL(url)
        let loaded: Loaded
        if let data = fetched.data {
            let image = await decodeAside(data, maxPixels: maxPixels, for: use, job: prewarm ?? DecodeJob())
            // A decode cancelled before it ran says nothing about the file, so it stays on disk.
            if image == nil, Task.isCancelled { return Loaded(image: nil, problem: "cancelled") }
            if image != nil, let response = fetched.response {
                session.configuration.urlCache?.storeCachedResponse(
                    CachedURLResponse(response: response, data: data, storagePolicy: .allowed),
                    for: URLRequest(url: canonical)
                )
            }
            loaded = Loaded(image: image, problem: image == nil ? undecodable(data, fetched.type) : nil)
        } else {
            loaded = Loaded(image: nil, problem: fetched.problem ?? "failed")
        }
        // A network marks its pictures immutable for a day, so a broken download kept on disk would
        // fail the same way at every try, and after a relaunch too. Drop it so a retry downloads again.
        if loaded.image == nil {
            session.configuration.urlCache?.removeCachedResponse(for: request(for: url))
            session.configuration.urlCache?.removeCachedResponse(for: URLRequest(url: url))
            session.configuration.urlCache?.removeCachedResponse(for: URLRequest(url: canonical))
        }
        return loaded
    }

    /// For Debug: one picture fetched without the cache (`fresh`), or from the cache alone, then decoded.
    /// Neither changes what's cached.
    static func probe(_ url: URL, fresh: Bool) async -> Probe {
        let chosen = fresh ? probeSession : session
        let policy: URLRequest.CachePolicy = fresh ? .reloadIgnoringLocalCacheData : .returnCacheDataDontLoad
        let pixels = feedPicturePixels
        return await Task.detached(priority: .utility) { () -> Probe in
            let fetched = await fetch(url, session: chosen, cachePolicy: policy)
            let decoded = if let data = fetched.data { await decodeAside(data, maxPixels: pixels) != nil } else { false }
            return Probe(fetched: fetched, decoded: decoded)
        }.value
    }

    /// Why data that arrived isn't a picture, in a few words. Empty files get their own words, since a
    /// broken cache can hand back nothing with a good status.
    nonisolated static func undecodable(_ data: Data, _ type: String?) -> String {
        "\(data.isEmpty ? "empty" : "didn't decode") (\(type ?? "no type"))"
    }

    /// Reads in chunks, so a huge file is dropped at the limit instead of filling memory first.
    nonisolated static func fetch(_ url: URL, session: URLSession, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy, ahead: Bool = false) async -> Fetched {
        let canonical = canonicalURL(url)
        if cachePolicy != .reloadIgnoringLocalCacheData {
            if let cached = session.configuration.urlCache?.cachedResponse(for: URLRequest(url: canonical)) {
                let http = cached.response as? HTTPURLResponse
                return Fetched(data: cached.data, status: http?.statusCode ?? 200, type: http?.value(forHTTPHeaderField: "content-type"))
            }
            if let data = PushPictureCache.take(for: canonical) {
                let response = HTTPURLResponse(url: canonical, statusCode: 200, httpVersion: nil, headerFields: nil)
                return Fetched(data: data, status: 200, type: nil, response: response)
            }
        }
        var request = request(for: url, cachePolicy: cachePolicy)
        // Fetched ahead of a tap that may not come, so not on a plan someone asked to keep small.
        if ahead { request.allowsConstrainedNetworkAccess = false }
        do {
            let (data, http) = try await BoundedURLData.load(
                request,
                in: session,
                maxBytes: maxDownloadBytes,
                overflow: .fail,
                redirect: allowedRedirect,
                acceptStatus: { $0 == 200 },
                // `load` keeps the response, under the canonical link, once it decodes: kept here too, an
                // outside picture went to disk twice, and one that didn't decode stayed until removed.
                cacheResponse: false
            )
            var result = Fetched(
                status: http.statusCode,
                type: http.value(forHTTPHeaderField: "content-type"),
                response: http.statusCode == 200 ? http : nil
            )
            guard http.statusCode == 200 else {
                result.problem = "HTTP \(http.statusCode)"
                return result
            }
            result.data = data
            return result
        } catch let failure as BoundedURLData.Failure {
            let http = failure.response
            var result = Fetched(status: http?.statusCode, type: http?.value(forHTTPHeaderField: "content-type"))
            if (failure.error as? URLError)?.code == .dataLengthExceedsMaximum {
                result.problem = "too large"
            } else {
                result.problem = describe(failure.error)
            }
            return result
        } catch {
            return Fetched(problem: describe(error))
        }
    }

    nonisolated private static func request(for url: URL, cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        // A network serves smaller AVIF or WebP files to devices that ask for them.
        if url.path().hasPrefix("/media/") { request.setValue("image/avif,image/webp,image/*;q=0.8", forHTTPHeaderField: "accept") }
        return request
    }

    nonisolated private static func describe(_ error: Error) -> String {
        guard let error = error as? URLError else { return "failed" }
        switch error.code {
        case .timedOut: return "timed out"
        case .notConnectedToInternet: return "offline"
        case .networkConnectionLost: return "connection lost"
        case .cancelled: return "cancelled"
        case .resourceUnavailable, .cannotLoadFromNetwork: return "not cached"
        default: return "network error \(error.code.rawValue)"
        }
    }

    /// Whether a picture's stated size is small enough to decode: both sides set, and the pixel count
    /// within the limit. Sizes can claim nearly 2³² a side, so a product that wraps around fails too.
    nonisolated static func acceptsSize(width: Int, height: Int) -> Bool {
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return !overflow && width > 0 && height > 0 && pixels <= maxSourcePixels
    }

    /// Where pictures decode, a few at a time. Decoding holds its thread until it's done, which for AVIF can
    /// be long where AV1 decodes in software, as in the Simulator. Run as part of a task, a feed of new
    /// pictures would take every thread Swift's tasks share, and everything else would wait behind them. A
    /// viewer's decodes go first (`Use.decodePriority`).
    nonisolated static let decoding: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "CastImages.decoding"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount / 2)
        return queue
    }()

    /// `decode`, on the decoding queue, so a task waiting for it gives its thread back. A caller cancelled
    /// while it waits gets `nil` at once, and a decode the queue hasn't reached yet never runs.
    nonisolated static func decodeAside(_ data: Data, maxPixels: Int, for use: Use = .feed) async -> CGImage? {
        await decodeAside(data, maxPixels: maxPixels, for: use, job: DecodeJob())
    }

    nonisolated private static func decodeAside(_ data: Data, maxPixels: Int, for use: Use, job: DecodeJob) async -> CGImage? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                job.start(on: decoding, for: use, continuation) { decode(data, maxPixels: maxPixels) }
            }
        } onCancel: {
            job.cancel()
        }
    }

    nonisolated static func decode(_ data: Data, maxPixels: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source), formats.contains(type as String),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              acceptsSize(width: width, height: height) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}

/// One decode on `CastImages.decoding`, which its caller can stop waiting for. Cancelled before the queue
/// reaches it, it never runs; cancelled while it runs, it finishes with nobody waiting. Either way the
/// caller is answered exactly once.
private final class DecodeJob: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CGImage?, Never>?
    private var operation: Operation?
    private var cancelled = false
    private var viewer = false

    func prioritizeViewer() {
        let pending = lock.withLock {
            viewer = true
            return operation
        }
        pending?.queuePriority = .veryHigh
    }

    func start(on queue: OperationQueue, for use: CastImages.Use, _ continuation: CheckedContinuation<CGImage?, Never>, _ decode: @escaping @Sendable () -> CGImage?) {
        let operation = BlockOperation()
        operation.queuePriority = use.decodePriority
        operation.qualityOfService = use.decodeService
        operation.addExecutionBlock { self.finish(decode()) }
        let begun = lock.withLock { () -> Bool in
            guard !cancelled else { return false }
            if viewer { operation.queuePriority = .veryHigh }
            self.continuation = continuation
            self.operation = operation
            return true
        }
        guard begun else { return continuation.resume(returning: nil) }
        queue.addOperation(operation)
    }

    func cancel() {
        let (waiting, operation) = lock.withLock { () -> (CheckedContinuation<CGImage?, Never>?, Operation?) in
            cancelled = true
            defer { continuation = nil; self.operation = nil }
            return (continuation, self.operation)
        }
        operation?.cancel()
        waiting?.resume(returning: nil)
    }

    private func finish(_ image: CGImage?) {
        let waiting = lock.withLock { () -> CheckedContinuation<CGImage?, Never>? in
            defer { continuation = nil; operation = nil }
            return continuation
        }
        waiting?.resume(returning: image)
    }
}
