import Foundation

/// Work that everyone asking for the same key while it runs shares, as every row showing one picture
/// shares its download. A caller cancelled while it waits gets `nil` back at once, and the work itself is
/// cancelled once nobody is left waiting for it, so a row scrolled past stops its own download.
///
/// What clears an entry: its work ending, however it ends (every waiter gets the value), or its last
/// waiter being cancelled (the entry goes at once and its work is cancelled). So nobody ever waits on work
/// that won't finish, and a caller after a cancellation starts the work afresh. Finished values aren't
/// kept here: that's the caller's cache.
@MainActor
final class SharedWork<Key: Hashable & Sendable, Value: Sendable> {
    @MainActor private final class Entry {
        var task: Task<Void, Never>?
        var waiters: [Int: CheckedContinuation<Value?, Never>] = [:]
    }

    private var entries: [Key: Entry] = [:]
    private var nextWaiter = 0

    /// Callers waiting on this key. The last departure removes the entry.
    func waiters(for key: Key) -> Int { entries[key]?.waiters.count ?? 0 }

    /// `work`'s value for `key`, from the work under way for it, or from new work started at `priority`.
    /// `nil` only when the caller was cancelled.
    func value(for key: Key, priority: TaskPriority, work: @escaping @Sendable () async -> Value) async -> Value? {
        let waiter = nextWaiter
        nextWaiter += 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                join(key, waiter, continuation, priority, work)
            }
        } onCancel: {
            Task { @MainActor in self.leave(key, waiter) }
        }
    }

    private func join(
        _ key: Key,
        _ waiter: Int,
        _ continuation: CheckedContinuation<Value?, Never>,
        _ priority: TaskPriority,
        _ work: @escaping @Sendable () async -> Value
    ) {
        // Cancelled before it got here: its `leave` comes after this and finds nothing, so answer now.
        if Task.isCancelled {
            continuation.resume(returning: nil)
            return
        }
        if let entry = entries[key] {
            entry.waiters[waiter] = continuation
            return
        }
        let entry = Entry()
        entry.waiters[waiter] = continuation
        entries[key] = entry
        entry.task = Task.detached(priority: priority) {
            let value = await work()
            await self.finish(key, entry, value)
        }
    }

    private func finish(_ key: Key, _ entry: Entry, _ value: Value) {
        // Gone already when its last waiter was cancelled, and maybe replaced by newer work since.
        if entries[key] === entry { entries[key] = nil }
        let waiters = entry.waiters
        entry.waiters = [:]
        for continuation in waiters.values { continuation.resume(returning: value) }
    }

    private func leave(_ key: Key, _ waiter: Int) {
        // Nothing to do when the work finished first: the waiter already has its value.
        guard let entry = entries[key], let continuation = entry.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        guard entry.waiters.isEmpty else { return }
        entries[key] = nil
        entry.task?.cancel()
    }
}
