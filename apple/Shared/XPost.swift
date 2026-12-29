import Foundation

/// A link to a post on X, read from what X's own tags say: the title "Name (@handle) on X" and the post's
/// text as the description. Its picture is the author's, a square up to 400 pixels (`_400x400`), or else the
/// post's photo or a still of its video. As `xPost` in network/web/src/lib/feed.ts.
struct XPost: Hashable, Sendable {
    let name: String
    let handle: String
    let text: String?
    let avatar: URL?
    let photo: URL?

    private static let hosts: Set<String> = ["x.com", "www.x.com", "mobile.x.com", "twitter.com", "www.twitter.com", "mobile.twitter.com"]
    private static let titlePattern = try? NSRegularExpression(pattern: #"^(.+) \(@([A-Za-z0-9_]{1,15})\) on (?:X|Twitter)$"#)

    /// Whether `url` is a post on X, whose page's description is the post's text, line breaks and all.
    static func isPost(_ url: URL) -> Bool {
        guard let host = url.host()?.lowercased(), hosts.contains(host) else { return false }
        let parts = url.path().split(separator: "/")
        return parts.count >= 3 && parts[1] == "status" && !parts[2].isEmpty && parts[2].allSatisfy(\.isASCII) && parts[2].allSatisfy(\.isNumber)
    }

    /// Nil for any page but a post on X with the title X writes.
    init?(url: URL, title: String?, description: String?, image: URL?, width: Int?, height: Int?) {
        guard Self.isPost(url), let title, let pattern = Self.titlePattern,
              let match = pattern.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let name = Range(match.range(at: 1), in: title), let handle = Range(match.range(at: 2), in: title) else { return nil }
        self.name = String(title[name])
        self.handle = String(title[handle])
        text = description
        // Without a size, from an older network, a picture is taken as the author's.
        let isAuthor = width.map { $0 == height && $0 <= FatlineStyle.linkWidePixels } ?? true
        avatar = isAuthor ? image : nil
        photo = isAuthor ? nil : image
    }
}
