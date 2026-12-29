import Foundation

/// The network composer's draft, kept per network, so what was written for one network never shows in
/// another, and the reply bar's, kept per post it answers in that network's folder. Only the text is kept.
/// A network that comes off this iPhone takes its drafts with it.
enum NetworkDrafts {
    /// How many reply drafts a network keeps: the newest, by when each was last saved.
    static let keptReplies = 50

    /// `Network Drafts/<host>` in the app folder, apart for each dev profile like other saved state.
    static func store(for host: String, in folder: URL = Platform.appFolder) -> DraftStore {
        DraftStore(directory: all(in: folder).appending(path: folderName(host), directoryHint: .isDirectory))
    }

    /// Each failed send gets its own copy. Retrying or deleting it leaves any newer draft intact.
    static func failedPost(_ id: UUID, on host: String, in folder: URL = Platform.appFolder) -> DraftStore {
        DraftStore(directory: failedPosts(on: host, in: folder).appending(path: id.uuidString, directoryHint: .isDirectory))
    }

    private static func failedPosts(on host: String, in folder: URL) -> URL {
        store(for: host, in: folder).directory.appending(path: "Failed", directoryHint: .isDirectory)
    }

    /// After relaunch, resume a failed send once the active draft has been posted or discarded.
    static func nextFailed(on host: String, in folder: URL = Platform.appFolder) -> UUID? {
        DraftWriter.shared.finish()
        let directory = failedPosts(on: host, in: folder)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        return names.compactMap(UUID.init(uuidString:)).first { id in
            (try? failedPost(id, on: host, in: folder).load())?.isEmpty == false
        }
    }

    static func text(_ text: String, quoting hash: String?, on host: String) -> String {
        guard let hash else { return text }
        let url = NetworkMessages.origin(host).appending(path: "p/\(hash)").absoluteString
        return text.isEmpty ? url : text + " " + url
    }

    /// The reply bar's draft for a reply to `parent`, the hash of the post it answers: `Replies/<parent>`
    /// in the network's own folder, so whatever deletes the network's draft deletes these too.
    static func reply(to parent: String, on host: String, in folder: URL = Platform.appFolder) -> DraftStore {
        DraftStore(directory: replies(on: host, in: folder).appending(path: folderName(parent), directoryHint: .isDirectory))
    }

    /// Every reply draft kept for `host`.
    static func replies(on host: String, in folder: URL = Platform.appFolder) -> URL {
        store(for: host, in: folder).directory.appending(path: "Replies", directoryHint: .isDirectory)
    }

    /// Saves a reply's draft off the main actor, as typing pauses and as the post closes. Empty deletes it,
    /// as sending does. Then only the newest `keptReplies` stay.
    static func keepReply(_ text: String, to parent: String, on host: String, in folder: URL = Platform.appFolder) {
        let draft = reply(to: parent, on: host, in: folder)
        guard !text.isEmpty else {
            DraftWriter.shared.remove(draft.directory)
            return
        }
        draft.saveSoon(text)
        let all = replies(on: host, in: folder)
        DraftWriter.shared.then { trimReplies(in: all) }
    }

    /// Of `parents`, the one whose reply draft was saved last, if any has one: a reply started on a post's
    /// screen to a reply shown there comes back aimed at it. One look at the folder, then only the drafts
    /// that are there are read.
    static func newestReply(among parents: @autoclosure () -> [String], on host: String, in folder: URL = Platform.appFolder) -> String? {
        DraftWriter.shared.finish()
        let all = replies(on: host, in: folder)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: all.path), !names.isEmpty else { return nil }
        let kept = Set(names)
        let matches = parents().compactMap { parent -> (String, DraftStore)? in
            let name = folderName(parent)
            guard kept.contains(name) else { return nil }
            return (parent, DraftStore(directory: all.appending(path: name, directoryHint: .isDirectory)))
        }
        if matches.count == 1, let (parent, draft) = matches.first {
            return (try? draft.load())?.isEmpty == false ? parent : nil
        }
        return matches.map { ($0.0, $0.1, savedAt($0.1.directory) ?? .distantPast) }
            .sorted { $0.2 > $1.2 }
            .first { (try? $0.1.load())?.isEmpty == false }?.0
    }

    /// Deletes all but the newest `keeping` reply drafts in `folder`, by when each was last saved. On the
    /// drafts' queue, after the save that may have made one more.
    static func trimReplies(in folder: URL, keeping: Int = keptReplies) {
        guard let drafts = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil),
              drafts.count > keeping else { return }
        let newestFirst = drafts.map { ($0, savedAt($0) ?? .distantPast) }.sorted { $0.1 > $1.1 }
        for (draft, _) in newestFirst.dropFirst(keeping) { try? FileManager.default.removeItem(at: draft) }
    }

    /// When a draft's folder was last saved to: its `draft.json`, which each save writes anew.
    private static func savedAt(_ draft: URL) -> Date? {
        try? DraftStore(directory: draft).current.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Every network's drafts.
    static func all(in folder: URL = Platform.appFolder) -> URL {
        folder.appending(path: "Network Drafts" + DevProfile.suffix, directoryHint: .isDirectory)
    }

    /// Deletes `host`'s drafts, the composer's and every reply's, for Sign Out, Leave and a network that's
    /// gone: the iPhone "forgets it and what it kept". After any save already asked for, so none brings it
    /// back (`DraftWriter`).
    static func forget(_ host: String, in folder: URL = Platform.appFolder) {
        DraftWriter.shared.remove(store(for: host, in: folder).directory)
    }

    /// Every network's drafts, for Start Over.
    static func forgetAll(in folder: URL = Platform.appFolder) {
        DraftWriter.shared.remove(all(in: folder))
    }

    /// The host as one folder name: anything but letters, digits, and the punctuation of a host and port
    /// becomes `_`, so no host can name a folder outside its own.
    static func folderName(_ host: String) -> String {
        // Post hashes already are safe folder names. Leave every other input, including
        // composed Unicode characters and dot-only paths, to the existing sanitizer.
        if host.hasPrefix("0x"), host.utf8.dropFirst(2).allSatisfy({ byte in
            (48...57).contains(byte) || (97...102).contains(byte) || (65...70).contains(byte)
        }) { return host }
        let name = String(host.map { $0.isASCII && ($0.isLetter || $0.isNumber || ".-:[]".contains($0)) ? $0 : "_" })
        return name.isEmpty || name.allSatisfy({ $0 == "." }) ? "_" + name : name
    }
}
