import XCTest
@testable import Fatline

final class DraftStoreTests: XCTestCase {
    func testDraftPersistsAcrossStoreInstances() throws {
        let folder = try temporaryFolder()
        let draft = "First line\nSecond line"
        try DraftStore(directory: folder).save(draft)
        XCTAssertEqual(try DraftStore(directory: folder).load(), draft)
    }

    func testCorruptionRecoversPreviousDraftAndPreservesDamagedFile() throws {
        let folder = try temporaryFolder()
        let store = DraftStore(directory: folder)
        try store.save("Previous draft")
        try store.save("Current draft")
        let damaged = Data("Invalid JSON".utf8)
        let current = folder.appending(path: "draft.json")
        try damaged.write(to: current)
        XCTAssertEqual(try store.load(), "Previous draft")
        let preserved = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("draft.unreadable-") }
        )
        XCTAssertEqual(try Data(contentsOf: preserved), damaged)
        try store.save("Recovered draft")
        XCTAssertEqual(try store.load(), "Recovered draft")
    }

    func testClearingEndsRecoveryOfThePreviousDraft() throws {
        let store = DraftStore(directory: try temporaryFolder())
        try store.save("Private draft")
        try store.save("Later version")
        store.saveSoon("")
        XCTAssertEqual(try store.load(), "")
        try FileManager.default.removeItem(at: store.current)
        XCTAssertEqual(try store.load(), "", "a missing file must not restore sent text")

        try store.save("Another private draft")
        try store.save("Another version")
        try Data("damaged".utf8).write(to: store.current)
        XCTAssertEqual(try store.load(), "Another private draft")
        try store.save("")
        try Data("damaged".utf8).write(to: store.current)
        XCTAssertEqual(try store.load(), "", "clearing a recovered draft ends recovery too")
    }

    /// #17: saves off the main actor land in order, the latest last, before the next read.
    func testSavesOffTheMainActorLandInOrderBeforeTheNextRead() throws {
        let folder = try temporaryFolder()
        let store = DraftStore(directory: folder)
        for index in 1...20 { store.saveSoon("Draft \(index)") }
        XCTAssertEqual(try DraftStore(directory: folder).load(), "Draft 20")
        store.saveSoon("Posted, so cleared")
        store.saveSoon("")
        XCTAssertEqual(try store.load(), "", "clearing after a post isn't undone by the save before it")
    }

    /// Sign Out and Leave take the network's draft with them, after any save still on its way.
    func testForgettingANetworkDeletesItsDraftAndNoSaveBringsItBack() throws {
        let folder = try temporaryFolder()
        let pine = NetworkDrafts.store(for: "pine.example", in: folder)
        let oak = NetworkDrafts.store(for: "oak.example", in: folder)
        try pine.save("Soup on Sunday?")
        try oak.save("Kept")
        pine.saveSoon("Soup on Sunday at 6?")
        NetworkDrafts.forget("pine.example", in: folder)
        XCTAssertEqual(try pine.load(), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pine.directory.path))
        XCTAssertEqual(try oak.load(), "Kept", "another network's draft stays")
        NetworkDrafts.forgetAll(in: folder)
        XCTAssertEqual(try oak.load(), "")
    }

    func testFutureSchemaIsPreserved() throws {
        let folder = try temporaryFolder()
        let current = folder.appending(path: "draft.json")
        let future = Data(#"{"version":2,"text":"Future draft"}"#.utf8)
        try future.write(to: current)
        let store = DraftStore(directory: folder)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save("Replacement"))
        XCTAssertEqual(try Data(contentsOf: current), future)
    }

    func testEachNetworkKeepsItsOwnDraft() throws {
        let folder = try temporaryFolder()
        let cabin = NetworkDrafts.store(for: "cabin.example", in: folder)
        let pine = NetworkDrafts.store(for: "localhost:8788", in: folder)
        try cabin.save("Dinner at 7?")
        try pine.save("Tables are in the garage")
        XCTAssertEqual(try NetworkDrafts.store(for: "cabin.example", in: folder).load(), "Dinner at 7?")
        XCTAssertEqual(try NetworkDrafts.store(for: "localhost:8788", in: folder).load(), "Tables are in the garage")
        // Posting clears the draft by saving it empty.
        try cabin.save("")
        XCTAssertEqual(try cabin.load(), "")
        XCTAssertEqual(try pine.load(), "Tables are in the garage")
    }

    /// The reply bar keeps a draft per post it answers, apart from the composer's and other networks'.
    func testEachReplyKeepsItsOwnDraft() throws {
        let folder = try temporaryFolder()
        NetworkDrafts.keepReply("See you there", to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Same here", to: "0xreply", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Other network", to: "0xpost", on: "oak.example", in: folder)
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "pine.example", in: folder).load(), "See you there")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xreply", on: "pine.example", in: folder).load(), "Same here")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "oak.example", in: folder).load(), "Other network")
        XCTAssertEqual(try NetworkDrafts.store(for: "pine.example", in: folder).load(), "", "the composer's draft is apart")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xother", on: "pine.example", in: folder).load(), "")
    }

    /// Sending saves the draft empty, which deletes it, and no save asked for before brings it back.
    func testSendingClearsTheReplyDraft() throws {
        let folder = try temporaryFolder()
        let draft = NetworkDrafts.reply(to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Soup?", to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Soup on Sunday?", to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("", to: "0xpost", on: "pine.example", in: folder)
        XCTAssertEqual(try draft.load(), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: draft.directory.path))
        // A reply that didn't go is saved again after the clear, not undone by it.
        NetworkDrafts.keepReply("Soup on Sunday?", to: "0xpost", on: "pine.example", in: folder)
        XCTAssertEqual(try draft.load(), "Soup on Sunday?")
    }

    /// Sign Out, Leave and Start Over take the reply drafts with the network's own.
    func testForgettingANetworkDeletesItsReplyDrafts() throws {
        let folder = try temporaryFolder()
        NetworkDrafts.keepReply("Pine reply", to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Pine.org reply", to: "0xpost", on: "pine.example.org", in: folder)
        NetworkDrafts.keepReply("Oak reply", to: "0xpost", on: "oak.example", in: folder)
        NetworkDrafts.keepReply("Pine reply, longer", to: "0xpost", on: "pine.example", in: folder)
        NetworkDrafts.forget("pine.example", in: folder)
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "pine.example", in: folder).load(), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: NetworkDrafts.replies(on: "pine.example", in: folder).path))
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "pine.example.org", in: folder).load(), "Pine.org reply",
                       "a host that only starts with the forgotten one keeps its drafts")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "oak.example", in: folder).load(), "Oak reply")
        NetworkDrafts.forgetAll(in: folder)
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xpost", on: "oak.example", in: folder).load(), "")
    }

    /// Only the newest `keptReplies` drafts stay, by when each was last saved.
    func testOnlyTheNewestReplyDraftsAreKept() throws {
        let folder = try temporaryFolder()
        let kept = NetworkDrafts.keptReplies
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<kept {
            let draft = NetworkDrafts.reply(to: "0x\(index)", on: "pine.example", in: folder)
            try draft.save("Reply \(index)")
            try FileManager.default.setAttributes([.modificationDate: start.addingTimeInterval(Double(index))],
                                                  ofItemAtPath: draft.current.path)
        }
        // The oldest, saved again, becomes the newest; the next oldest goes.
        let oldest = NetworkDrafts.reply(to: "0x0", on: "pine.example", in: folder)
        try oldest.save("Reply 0, again")
        NetworkDrafts.keepReply("One more", to: "0xnew", on: "pine.example", in: folder)
        DraftWriter.shared.finish()
        let all = NetworkDrafts.replies(on: "pine.example", in: folder)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: all.path).count, kept)
        XCTAssertEqual(try oldest.load(), "Reply 0, again")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0x1", on: "pine.example", in: folder).load(), "")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0x2", on: "pine.example", in: folder).load(), "Reply 2")
        XCTAssertEqual(try NetworkDrafts.reply(to: "0xnew", on: "pine.example", in: folder).load(), "One more")
    }

    /// Coming back to a post finds the reply started there to one of its replies, the newest if several.
    func testNewestReplyAmongAPostsReplies() throws {
        let folder = try temporaryFolder()
        XCTAssertNil(NetworkDrafts.newestReply(among: ["0xa", "0xb"], on: "pine.example", in: folder))
        let older = NetworkDrafts.reply(to: "0xa", on: "pine.example", in: folder)
        try older.save("Older")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: older.current.path)
        NetworkDrafts.keepReply("Newer", to: "0xb", on: "pine.example", in: folder)
        NetworkDrafts.keepReply("Elsewhere", to: "0xc", on: "pine.example", in: folder)
        XCTAssertEqual(NetworkDrafts.newestReply(among: ["0xa", "0xb"], on: "pine.example", in: folder), "0xb")
        XCTAssertEqual(NetworkDrafts.newestReply(among: ["0xa"], on: "pine.example", in: folder), "0xa")
        XCTAssertNil(NetworkDrafts.newestReply(among: ["0xd"], on: "pine.example", in: folder))
        XCTAssertNil(NetworkDrafts.newestReply(among: ["0xa"], on: "oak.example", in: folder))
    }

    func testNoSavedRepliesSkipsTheConversationWalk() throws {
        let folder = try temporaryFolder()
        func walk() -> [String] {
            XCTFail("Walked the thread without a draft")
            return []
        }
        XCTAssertNil(NetworkDrafts.newestReply(among: walk(), on: "pine.example", in: folder))
    }

    func testNetworkDraftFolderStaysInsideItsOwn() {
        XCTAssertEqual(NetworkDrafts.folderName("0x12abCD"), "0x12abCD")
        XCTAssertEqual(NetworkDrafts.folderName("0x../../x"), "0x.._.._x")
        XCTAssertEqual(NetworkDrafts.folderName("harbor.example.net"), "harbor.example.net")
        XCTAssertEqual(NetworkDrafts.folderName("localhost:8787"), "localhost:8787")
        XCTAssertEqual(NetworkDrafts.folderName("../x/y"), ".._x_y")
        XCTAssertEqual(NetworkDrafts.folderName(".."), "_..")
        XCTAssertEqual(NetworkDrafts.folderName(""), "_")
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder
    }
}
