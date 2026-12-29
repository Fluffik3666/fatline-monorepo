import Foundation

/// Polls (docs/NETWORK.md, Polls): a question and two to four options, everyone's votes public. A poll is a
/// post with one embed, `mark`, and its options as numbered lines at the end of its text, so apps without
/// polls show it as a plain post. A vote is a reaction whose type is `voteBase` plus the option's place. The
/// same rules as `network/src/protocol/poll.ts`. Kept out of `NetworkModel`, so tests run it alone. Not
/// `PollPace`, which is about polling the server.
enum NetworkPolls {
    /// The composer offers one where this is true and the network also says `"polls": true`.
    static var available: Bool {
        true
    }

    /// The one embed `url` that makes a post a poll. The signature covers it; networks leave it out of `embeds`.
    static let mark = "fatline:poll"
    static let minOptions = 2
    static let maxOptions = 4
    /// An option's length, in characters as a person sees them.
    static let maxOptionCharacters = 40
    /// A vote's reaction type for option 0; option *i* is this plus *i*. A like stays 1.
    static let voteBase: UInt64 = 16

    // MARK: The text

    /// Whether `option` is one a poll can have: 1 to 40 characters, no space (U+0020) at either end, no
    /// control character. By Unicode scalar, as the server tests it, so a space with a combining mark
    /// after it still begins with a space.
    static func fits(option: String) -> Bool {
        let count = option.count
        guard count >= 1, count <= maxOptionCharacters,
              option.unicodeScalars.first != " ", option.unicodeScalars.last != " " else { return false }
        return !option.unicodeScalars.contains { isControl($0) }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value <= 0x1F || (0x7F...0x9F).contains(scalar.value)
    }

    /// Whether a question has nothing in it once every U+0020 and U+0009 to U+000D is taken out.
    static func isBlank(_ question: String) -> Bool {
        question.unicodeScalars.allSatisfy { $0 == " " || (0x09...0x0D).contains($0.value) }
    }

    /// The question, a blank line, and the options as numbered lines. Trims nothing; nil when the
    /// options break the rules (2 to 4 of them, each one `fits`).
    static func text(question: String, options: [String]) -> String? {
        guard (minOptions...maxOptions).contains(options.count), options.allSatisfy(fits(option:)) else { return nil }
        return question + "\n\n" + options.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "\n")
    }

    /// The question as signed (mentions out) and the options, or nil when `text` isn't a poll's.
    /// `positions` are the signed mentions' byte offsets into `text`, none past the question's end.
    static func read(_ text: String, positions: [UInt64]) -> (question: String, options: [String])? {
        let scalars = Array(text.unicodeScalars)
        guard let split = lastBlankLine(in: scalars) else { return nil }
        let question = string(scalars[..<split])
        let lines = scalars[(split + 2)...].split(separator: "\n", omittingEmptySubsequences: false)
        guard (minOptions...maxOptions).contains(lines.count) else { return nil }
        var options: [String] = []
        for (index, line) in lines.enumerated() {
            let prefix = Array("\(index + 1). ".unicodeScalars)
            guard line.starts(with: prefix) else { return nil }
            let option = string(line.dropFirst(prefix.count))
            guard fits(option: option) else { return nil }
            options.append(option)
        }
        let length = UInt64(question.utf8.count)
        guard positions.allSatisfy({ $0 <= length }), !positions.isEmpty || !isBlank(question) else { return nil }
        return (question, options)
    }

    /// The question of a poll's text as a network shows it, mentions put back: what's before the last
    /// blank line. The whole text when there's none.
    static func question(ofShown text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard let split = lastBlankLine(in: scalars) else { return text }
        return string(scalars[..<split])
    }

    /// Where the last `"\n\n"` starts, by scalar, as JavaScript's `lastIndexOf` finds it.
    private static func lastBlankLine(in scalars: [Unicode.Scalar]) -> Int? {
        var index = scalars.count - 2
        while index >= 0 {
            if scalars[index] == "\n" && scalars[index + 1] == "\n" { return index }
            index -= 1
        }
        return nil
    }

    private static func string<S: Sequence>(_ scalars: S) -> String where S.Element == Unicode.Scalar {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        return String(view)
    }

    // MARK: Votes

    /// The poll as it reads once `fid` votes for `option`, before the network answers: their old option's
    /// count down one and the new one's up one, their FID out of the old option's faces and first in the
    /// new one's, four kept. Voting for the option they chose already changes nothing.
    static func voting(_ poll: NetworkPost.Poll, option: Int, fid: UInt64) -> NetworkPost.Poll {
        guard poll.options.indices.contains(option), poll.voted != option,
              poll.counts.count == poll.options.count, poll.fids.count == poll.options.count else { return poll }
        var poll = poll
        if let old = poll.voted, poll.options.indices.contains(old) {
            poll.counts[old] = max(0, poll.counts[old] - 1)
            poll.fids[old].removeAll { $0 == fid }
        }
        poll.counts[option] = NetworkLimits.total([poll.counts[option], 1])
        poll.fids[option].removeAll { $0 == fid }
        poll.fids[option] = Array(([fid] + poll.fids[option]).prefix(NetworkPost.Poll.maxFaces))
        poll.voted = option
        return poll
    }

    /// Votes in all, everyone's.
    static func total(_ poll: NetworkPost.Poll) -> Int { NetworkLimits.total(poll.counts) }

    /// What the count under the bars says.
    static func countText(_ total: Int) -> String {
        switch total {
        case 0: "No votes yet"
        case 1: "1 vote"
        default: "\(total) votes"
        }
    }
}

extension NetworkPost {
    /// A poll's options and votes, as a network that takes polls sends them on a post (docs/NETWORK.md, Polls).
    struct Poll: Codable, Hashable, Sendable {
        /// Faces a network names on each option at most.
        static let maxFaces = 4

        let options: [String]
        /// Votes for each option, in the same order, everyone's.
        var counts: [Int]
        /// For each option, up to 4 FIDs of who chose it, newest vote first, without anyone you muted.
        var fids: [[UInt64]]
        /// Your option, from 0, or nil.
        var voted: Int?

        /// Whether it's a poll an honest network sends for these signed options: one count and one list
        /// of faces for each, no count below 0 or past `NetworkLimits.count`, no more than 4 faces an option, and `voted` one of them.
        func fits(_ signed: [String]) -> Bool {
            options == signed && counts.count == options.count && fids.count == options.count
                && counts.allSatisfy { (0...NetworkLimits.count).contains($0) } && fids.allSatisfy { $0.count <= Self.maxFaces }
                && voted.map { options.indices.contains($0) } ?? true
        }
    }
}

/// Who voted in a poll, newest first (`GET /posts/{hash}/votes`), a page at a time, with the option each
/// chose, from 0. Who voted's sheet.
struct NetworkVoters: Codable, Hashable, Sendable {
    struct Voter: Codable, Hashable, Identifiable, Sendable {
        let fid: UInt64
        let username: String
        var avatar: String?
        let option: Int
        let time: Int64

        var id: UInt64 { fid }
    }

    let voters: [Voter]
    /// The cursor for the page after this one, or nil at the end.
    let next: String?

    /// What an honest network sends: a page at most, with short names and links, each person once, each
    /// with an option a poll can have.
    var kept: NetworkVoters {
        var seen = Set<UInt64>()
        let fitting = voters.prefix(NetworkLikers.page).filter {
            NetworkLimits.fits($0.username, NetworkLimits.usernameBytes) && NetworkLimits.fits($0.avatar, NetworkLimits.addressBytes)
                && (0..<NetworkPolls.maxOptions).contains($0.option) && seen.insert($0.fid).inserted
        }
        return NetworkVoters(voters: Array(fitting), next: next.flatMap { NetworkLimits.fits($0, NetworkLimits.addressBytes) ? $0 : nil })
    }
}
