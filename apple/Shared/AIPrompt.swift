import Foundation

// "Open in…" on a post's menu: the post's text as a new chat's prompt in an AI app, which the system opens as
// the app when it's installed and as its website when not. Only the words go, as posted: no name and no link
// back. Nothing is sent; the member reads the prompt there and sends it.

/// The apps "Open in…" offers, in its order.
enum AIApp: CaseIterable, Identifiable {
    case claude, chatgpt, grok

    var id: Self { self }

    var title: String {
        switch self {
        case .claude: "Claude"
        case .chatgpt: "ChatGPT"
        case .grok: "Grok"
        }
    }

    /// Its new chat, which takes a prompt in `q`.
    fileprivate var newChat: String {
        switch self {
        case .claude: "https://claude.ai/new?q="
        case .chatgpt: "https://chatgpt.com/?q="
        case .grok: "https://grok.com/?q="
        }
    }
}

enum AIPrompt {
    /// As long as a prompt gets, in characters, so the link stays a length every app and browser takes.
    static let maxCharacters = 6_000
    /// What may go in `q` as it is: the query's characters, less those that would end it or split it.
    private static let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=#?"))

    /// The link that opens `app` with `text`, cut to `maxCharacters`, as its prompt.
    static func url(_ app: AIApp, text: String) -> URL {
        let prompt = String(text.prefix(maxCharacters)).addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        // Everything outside `allowed` is escaped, so the link always reads.
        return URL(string: app.newChat + prompt) ?? URL(string: app.newChat)!
    }

    /// Whether a post offers "Open in…": it has words, on a network that doesn't keep its posts out of
    /// screenshots, since this takes them out of the app in one tap.
    static func offers(text: String, rule: ScreenshotRule) -> Bool {
        !text.isEmpty && rule != .posts
    }
}
