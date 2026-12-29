import Foundation

struct DraftStore {
    private struct Draft: Codable {
        let version: Int
        let text: String
    }

    private enum DraftError: Error {
        case unsupportedVersion(Int)
    }

    let directory: URL

    var current: URL { directory.appending(path: "draft.json") }
    var backup: URL { directory.appending(path: "draft.previous.json") }

    func load() throws -> String {
        // A save still on its way lands first, so the draft read is the last one asked for.
        DraftWriter.shared.finish()
        if let data = try read(current) {
            do {
                return try decode(data).text
            } catch is DecodingError {
                let preserved = directory.appending(path: "draft.unreadable-\(UUID()).json")
                try FileManager.default.moveItem(at: current, to: preserved)
            }
        }
        guard let data = try read(backup) else { return "" }
        return try decode(data).text
    }

    func save(_ text: String) throws {
        let data = try JSONEncoder().encode(Draft(version: 1, text: text))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = try read(current)
        let unchanged = try previous.map { try decode($0).text == text } ?? false
        // Sending or clearing ends this draft. Recovery must never bring it back,
        // even if the current file is missing after an earlier recovery.
        if text.isEmpty {
            do {
                try FileManager.default.removeItem(at: backup)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // No previous version to clear.
            }
        } else if let previous, !unchanged {
            try previous.write(to: backup, options: .atomic)
        }
        guard !unchanged else { return }
        try data.write(to: current, options: .atomic)
    }

    /// Saves off the main actor, as typing pauses and as the composer closes. Saves go one at a time, in
    /// order, and of those asked for while one is writing, only the latest for each draft goes, so clearing a
    /// posted draft is never undone by an older save.
    func saveSoon(_ text: String) {
        DraftWriter.shared.save(text, to: self)
    }

    private func read(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func decode(_ data: Data) throws -> Draft {
        let draft = try JSONDecoder().decode(Draft.self, from: data)
        guard draft.version == 1 else { throw DraftError.unsupportedVersion(draft.version) }
        return draft
    }
}

/// Writes drafts on a utility queue for `DraftStore.saveSoon`, one at a time, in the order asked. What clears
/// `waiting`: the save that set an entry takes it out as it writes; a later save for the same draft replaces
/// it, so the earlier one writes nothing; `remove` takes out every entry inside what it deletes.
final class DraftWriter: @unchecked Sendable {
    static let shared = DraftWriter()

    private let queue = DispatchQueue(label: "fatline.drafts", qos: .utility)
    private let lock = NSLock()
    /// The latest text asked for each draft folder, not yet written, and which save asked for it.
    private var waiting: [URL: (save: Int, text: String)] = [:]
    private var saves = 0

    /// Of saves asked for the same draft before one writes, only the latest writes. Each is queued as it's
    /// asked, inside the lock, so one asked after a `remove` writes after it rather than being undone by it.
    func save(_ text: String, to store: DraftStore) {
        let directory = store.directory
        lock.withLock {
            saves += 1
            let save = saves
            waiting[directory] = (save, text)
            queue.async { [self] in
                let text = lock.withLock { () -> String? in
                    guard waiting[directory]?.save == save else { return nil }
                    return waiting.removeValue(forKey: directory)?.text
                }
                if let text { try? DraftStore(directory: directory).save(text) }
            }
        }
    }

    /// Deletes `directory` and everything in it, once the saves asked for so far are done; a save for it
    /// still waiting is dropped, so nothing writes it again.
    func remove(_ directory: URL) {
        let prefix = directory.standardizedFileURL.path
        lock.withLock {
            waiting = waiting.filter {
                let path = $0.key.standardizedFileURL.path
                return path != prefix && !path.hasPrefix(prefix + "/")
            }
            queue.async { try? FileManager.default.removeItem(at: directory) }
        }
    }

    /// Runs `work` on the drafts' queue, after every save and removal asked for so far.
    func then(_ work: @escaping @Sendable () -> Void) {
        queue.async(execute: work)
    }

    /// Returns once every save asked for so far is written. Only waits when one is on its way.
    func finish() { queue.sync {} }
}
