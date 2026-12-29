import SwiftUI

/// The device's names and limits, and the system calls shared code makes through one place.
enum Platform {
    /// Used in messages such as "This iPhone's posting key".
    static let deviceName = "iPhone"
    static let systemName = "iOS"
    /// Used in instructions such as "Tap to try again."
    static let pressVerb = "Tap"
    /// What cast pictures may use in memory and on disk.
    static let imageMemoryLimit = 64_000_000
    static let imageDiskLimit = 150_000_000

    /// "Fatline 0.4.0 (41)", for Debug and reports.
    static var versionLine: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Fatline \(version) (\(build))"
    }

    /// Where this app keeps its drafts and feed.
    static var appFolder: URL {
        URL.applicationSupportDirectory.appending(path: "Fatline")
    }

    /// Where downloaded pictures are cached. It has to be a folder of its own: two caches can't share
    /// one, and `URLCache.shared` already uses the default. Not in Caches, which iOS may empty as it
    /// installs an update, and everyone's picture would go back to a letter. `imageDiskLimit` keeps it
    /// small, and backups leave it out.
    static let pictureCacheFolder = pictureFolder(in: .applicationSupportDirectory, from: .cachesDirectory)

    /// `Pictures` in `support`, made if it's missing, with what an older build kept in `caches`.
    static func pictureFolder(in support: URL, from caches: URL) -> URL {
        var folder = support.appending(path: "Pictures", directoryHint: .isDirectory)
        let old = caches.appending(path: "Pictures", directoryHint: .isDirectory)
        let files = FileManager.default
        if !files.fileExists(atPath: folder.path) {
            try? files.createDirectory(at: support, withIntermediateDirectories: true)
            do { try files.moveItem(at: old, to: folder) }
            catch { try? files.createDirectory(at: folder, withIntermediateDirectories: true) }
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder
    }

    /// Where each network's feed and Activity are kept between launches (KeptNetwork), apart for each profile.
    static var keptNetworksFolder: URL {
        URL.cachesDirectory.appending(path: "Networks" + DevProfile.suffix)
    }

    @MainActor
    static var reduceMotion: Bool {
        UIAccessibility.isReduceMotionEnabled
    }

    @MainActor
    static func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
    }

    @MainActor
    static func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }

    enum Haptic {
        /// A deliberate press: the plus, Post, or a copy that has nothing on screen to confirm it.
        case tap
        /// Choosing between options.
        case pick
        /// Something finished, such as Sent.
        case done
        /// Something didn't work. The one haptic strong enough to notice with your eyes elsewhere.
        case problem
    }

    /// The app's only haptics, kept gentle on purpose.
    @MainActor
    static func haptic(_ haptic: Haptic) {
        switch haptic {
        case .tap: UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.7)
        case .pick: UISelectionFeedbackGenerator().selectionChanged()
        case .done: UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.8)
        case .problem: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        }
    }
}
