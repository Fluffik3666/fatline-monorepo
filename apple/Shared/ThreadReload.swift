import Foundation

/// When a thread on screen reads itself again. Your own like or reply there reads it once, after the network
/// has it. The feed's read that the same write sets off (`NetworkModel.refreshFeed`) changes `posts`, which
/// on its own would read the thread a second time, for nothing the first read didn't have.
///
/// What must not change: a read after a write sees it. The thread's own read starts only once its
/// last write is done (`done()`), and nothing here skips it. Only the feed's change in the same span is
/// passed over: one whose read started after your write began and before the thread's read after it
/// ended (`reloads(feedReadStarted:)`). A feed read from later, like the next poll's, reads the thread.
struct ThreadReload: Equatable {
    /// Your likes and replies on this screen not read back yet.
    private(set) var writes = 0
    /// When the oldest of them began.
    private var since: Date?
    /// From your last run of writes beginning to the read after them ending: a feed read that started
    /// in it brought nothing the thread's read didn't. Cleared by the next run of writes.
    private var covered: ClosedRange<Date>?

    /// A like or reply of yours on this screen goes out, before the network has it.
    mutating func wrote(at now: Date = .now) {
        if writes == 0 {
            since = now
            covered = nil
        }
        writes += 1
    }

    /// One went through, or didn't. True when it's the last: that one reads the thread, then calls
    /// `read()`. An earlier one reads nothing, since the last one's read comes after it.
    mutating func done() -> Bool {
        guard writes > 1 else { return writes == 1 }
        writes -= 1
        return false
    }

    /// The thread's read after its last write is done.
    mutating func read(at now: Date = .now) {
        writes = max(writes - 1, 0)
        guard writes == 0 else { return }
        if let since { covered = since...max(since, now) }
        since = nil
    }

    /// A write that didn't go, and reads nothing back.
    mutating func failed() {
        writes = max(writes - 1, 0)
        if writes == 0 { since = nil }
    }

    /// Whether the feed's change, from a read that started at `feedReadStarted`, reads the thread again.
    func reloads(feedReadStarted: Date) -> Bool {
        guard writes == 0 else { return false }
        return !(covered?.contains(feedReadStarted) ?? false)
    }
}
