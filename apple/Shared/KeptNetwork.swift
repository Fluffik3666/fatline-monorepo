import Foundation

/// Each network as last read, one file a network in Caches: Home's feed, Activity, and the members whose
/// names and pictures their rows show. A launch, or coming back to a network, shows it at once while the
/// first read goes; it never counts as read. The system may clear it; the next read writes it again.
/// Leaving or forgetting a network takes its file, and Start Over takes them all.
struct KeptNetwork: Sendable {
    struct Kept: Codable, Equatable, Sendable {
        var items: [NetworkActivity.Item] = []
        var members: [NetworkMember] = []
        var threads: [NetworkThread] = []
        /// Who joined, as Activity last read them.
        var joins: [NetworkJoin] = []
        /// The posts that didn't check out, which a post's own coding leaves out, so they come back
        /// hidden (`NetworkCheck.hiding`).
        var hidden: [String] = []
        /// When the feed was read, for "Showing posts from 5 minutes ago."
        var read: Date?
        /// Whether the network took stories when last read, so the next launch or visit reads them beside
        /// the feed instead of after the network says so. Nil from an older copy that doesn't say.
        var storiesOn: Bool?

        init(items: [NetworkActivity.Item] = [], members: [NetworkMember] = [], threads: [NetworkThread] = [],
             joins: [NetworkJoin] = [], read: Date? = nil, storiesOn: Bool? = nil) {
            self.items = items.map(Self.stripped)
            self.members = members
            var hidden: [String] = []
            self.threads = threads.map { thread in
                thread.mapping { post in
                    if post.hidden { hidden.append(post.hash) }
                    return Self.stripped(post)
                }
            }
            self.joins = joins
            self.read = read
            self.storiesOn = storiesOn
            self.hidden = hidden
        }

        /// Signed protobuf bytes aren't re-checked when loading a kept copy; `hidden` carries the verdicts.
        private static func stripped(_ post: NetworkPost) -> NetworkPost {
            var copy = post
            copy.message = nil
            for index in copy.embeds.indices where copy.embeds[index].post != nil {
                copy.embeds[index].post?.message = nil
                if let nested = copy.embeds[index].post?.embeds {
                    copy.embeds[index].post?.embeds = nested.map { embed in
                        var item = embed
                        item.post?.message = nil
                        return item
                    }
                }
            }
            return copy
        }

        private static func stripped(_ item: NetworkActivity.Item) -> NetworkActivity.Item {
            var copy = item
            copy.post = stripped(copy.post)
            copy.parent = copy.parent.map(stripped)
            return copy
        }

        /// The feed as it showed, each post that didn't check out hidden in its place again.
        var shownThreads: [NetworkThread] {
            guard !hidden.isEmpty else { return threads }
            let hidden = Set(hidden)
            let shown = { (post: NetworkPost) in hidden.contains(post.hash) ? NetworkCheck.hiding(post) : post }
            return threads.map { $0.mapping(shown) }
        }
    }

    private final class Writer: @unchecked Sendable {
        let queue = DispatchQueue(label: "tech.fatline.kept-network", qos: .utility)
        let lock = NSLock()
        /// What to write next for each network, built on `queue` when it's written: building a `Kept` copies
        /// and strips every post, too much for the main actor on every feed change.
        var pending: [String: @Sendable () -> Kept] = [:]
        /// What's being written for each network, which `load` takes until it lands: the copy once built.
        var writing: [String: @Sendable () -> Kept] = [:]
        /// Decoded `Kept` per network for frame-0 network switches (zero disk I/O or JSON decode after first
        /// load). What clears it: `forget(_:)` and `forgetAll()`, and updated on `load`, `save`, `saveAsync`.
        var cached: [String: Kept] = [:]
        /// Moves for one network when it's saved now or forgotten, so its background write in flight is
        /// dropped, and another network's isn't.
        var versions: [String: UInt64] = [:]
        /// Moves when every network is forgotten.
        var generation: UInt64 = 0

        /// What a write in flight for `key` checks it still matches before it lands. Call under `lock`.
        func stamp(_ key: String) -> (UInt64, UInt64) { (versions[key, default: 0], generation) }
    }

    static let shared = KeptNetwork(folder: Platform.keptNetworksFolder)

    let folder: URL
    private let writer = Writer()

    init(folder: URL) {
        self.folder = folder
    }

    func load(_ host: String) -> Kept {
        let key = fileName(host)
        let hit: (pending: (@Sendable () -> Kept)?, cached: Kept?) = writer.lock.withLock {
            (writer.pending[key] ?? writer.writing[key], writer.cached[key])
        }
        if let inMemory = hit.pending { return inMemory() }
        if let cached = hit.cached { return cached }
        guard let data = try? Data(contentsOf: file(host)), let kept = try? JSONDecoder().decode(Kept.self, from: data) else { return Kept() }
        writer.lock.withLock {
            if writer.pending[key] == nil && writer.writing[key] == nil && writer.cached[key] == nil {
                writer.cached[key] = kept
            }
        }
        return kept
    }

    func save(_ kept: Kept, for host: String) {
        let key = fileName(host)
        writer.lock.withLock {
            writer.pending[key] = nil
            writer.writing[key] = nil
            writer.cached[key] = kept
            writer.versions[key, default: 0] &+= 1
        }
        let folder = self.folder
        let target = file(host)
        writer.queue.sync {
            guard let data = try? JSONEncoder().encode(kept) else { return }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? data.write(to: target, options: .atomic)
        }
    }

    func saveAsync(_ kept: Kept, for host: String) {
        saveAsync(for: host) { kept }
    }

    /// The same, with the copy built off the caller's actor, as it's written: `make` should only capture
    /// what to keep, as plain values.
    func saveAsync(for host: String, _ make: @escaping @Sendable () -> Kept) {
        let key = fileName(host)
        let writer = self.writer
        let shouldDispatch = writer.lock.withLock {
            let idle = writer.pending[key] == nil && writer.writing[key] == nil
            writer.pending[key] = make
            return idle
        }
        guard shouldDispatch else { return }
        let folder = self.folder
        let target = file(host)
        writer.queue.async {
            while true {
                let step: (make: @Sendable () -> Kept, stamp: (UInt64, UInt64))? = writer.lock.withLock {
                    guard let next = writer.pending.removeValue(forKey: key) else {
                        writer.writing[key] = nil
                        return nil
                    }
                    writer.writing[key] = next
                    return (next, writer.stamp(key))
                }
                guard let step else { return }
                let kept = step.make()
                // Built once: `load` takes this copy while it's written, and `cached` keeps it hot after.
                writer.lock.withLock {
                    if writer.stamp(key) == step.stamp {
                        writer.writing[key] = { kept }
                        writer.cached[key] = kept
                    }
                }
                let encoded = try? JSONEncoder().encode(kept)
                let stillValid = writer.lock.withLock { writer.stamp(key) == step.stamp }
                if stillValid, let data = encoded {
                    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try? data.write(to: target, options: .atomic)
                }
            }
        }
    }

    func forget(_ host: String) {
        let key = fileName(host)
        writer.lock.withLock {
            writer.pending[key] = nil
            writer.writing[key] = nil
            writer.cached[key] = nil
            writer.versions[key, default: 0] &+= 1
        }
        let target = file(host)
        writer.queue.sync {
            try? FileManager.default.removeItem(at: target)
        }
    }

    func forgetAll() {
        writer.lock.withLock {
            writer.pending.removeAll()
            writer.writing.removeAll()
            writer.cached.removeAll()
            writer.generation &+= 1
        }
        let folder = self.folder
        writer.queue.sync {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    /// A host is letters, digits, dots, hyphens, and for a local demo a port, so anything else becomes `_`.
    private func fileName(_ host: String) -> String {
        String(host.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }) + ".json"
    }

    private func file(_ host: String) -> URL {
        folder.appending(path: fileName(host))
    }
}
