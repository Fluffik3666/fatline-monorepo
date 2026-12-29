import Foundation

/// One tab of a profile. Only verified rows are retained, never the raw answer or a copy in Home.
struct MemberPosts {
    enum Kind: String, CaseIterable, Sendable { case posts, replies }
    enum Failure: Error { case gone }

    struct Page: Sendable {
        let posts: [NetworkPost]
        let next: String?
        let pending: Bool

        init(_ rows: [NetworkPost], next: String?, check: NetworkCheck) {
            var verdict = check
            verdict.quotes.formUnion(check.unchecked)
            for quote in rows.flatMap({ $0.embeds.compactMap(\.post) }) where quote.fid == 0 {
                verdict.quotes.insert(quote.hash.lowercased())
            }
            let valid = rows.filter { !check.fails($0) }
            posts = valid.filter { !check.unchecked.contains($0.hash.lowercased()) }.map(verdict.cleaned)
            pending = posts.count < valid.count
            self.next = next
        }
    }

    private(set) var rows: [NetworkPost] = []
    private(set) var next: String?
    private(set) var pending = false
    private(set) var loaded = false
    private var cursors = Set<String>()
    private var pageStart = 0

    static func candidates(_ rows: [NetworkPost], fid: UInt64, kind: Kind) -> [NetworkPost] {
        NetworkPost.kept(rows, limit: NetworkLimits.page).filter {
            $0.fid == fid && fid != 0 && !$0.deleted && !$0.hidden && $0.story != true && $0.ends == nil &&
            $0.storyReply == nil && ($0.parent != nil) == (kind == .replies)
        }
    }

    mutating func accept(_ page: Page, reset: Bool) {
        if reset { self = Self() }
        // A retry replaces the partial page so rows that now verify appear in their original order.
        if pending { rows.removeSubrange(pageStart...) }
        pageStart = rows.count
        var seen = Set(rows.map { $0.hash.lowercased() })
        rows.append(contentsOf: page.posts.filter { seen.insert($0.hash.lowercased()).inserted })
        loaded = true
        pending = page.pending
        guard !pending else { return }
        if let cursor = page.next, !cursor.isEmpty, cursors.insert(cursor).inserted {
            next = cursor
        } else {
            next = nil
        }
    }
}

extension NetworkClient {
    func memberPage(_ fid: UInt64, kind: MemberPosts.Kind, cursor: String?) async throws -> MemberPosts.Page {
        struct Response: Decodable { let posts: [NetworkPost]; let next: String? }
        struct Problem: Decodable { let code: String? }
        guard let token = membership.token else { throw NetworkError.notSignedIn }
        var query = [URLQueryItem(name: "kind", value: kind.rawValue)]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let (data, response) = try await send("GET", "members/\(fid)/posts", query: query, token: token)
        let decoder = JSONDecoder()
        guard response.statusCode == 200 else {
            if response.statusCode == 404, (try? decoder.decode(Problem.self, from: data))?.code == "no-member" {
                throw MemberPosts.Failure.gone
            }
            throw Self.error(status: response.statusCode, data: data)
        }
        let page = try decoder.decode(Response.self, from: data)
        guard NetworkLimits.fits(page.next, NetworkLimits.linkBytes) else { throw Self.unreadable }
        let rows = MemberPosts.candidates(page.posts, fid: fid, kind: kind)
        let check = await NetworkSignatures.shared.check(rows, client: self)
        return MemberPosts.Page(rows, next: page.next, check: check)
    }
}
