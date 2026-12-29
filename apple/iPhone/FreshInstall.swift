import Foundation
import Security

/// iOS deletes an app's files and settings with it but keeps its Keychain, so a reinstall would find the old
/// sign-in. On the first launch of a new install, this deletes what an earlier install left in the Keychain,
/// so deleting Fatline starts it fresh. An update keeps the app's files and settings, so it never clears
/// anything.
enum FreshInstall {
    enum Outcome: Equatable { case earlierInstall, nothingSaved, cleared, unavailable }

    /// Set once a launch has checked, so later launches skip straight past.
    static let markerKey = "installChecked"
    /// Settings an earlier build writes. Some end in a Debug profile's suffix, so they're matched as prefixes.
    static let earlierSettings = [markerKey, "launchLogLastBuild", "pictureCacheMoved", "announcedBuild",
                                  "selectedNetwork", "networkSeenPosts", "networkSeenActivity"]

    /// A new install may have started while the Keychain was locked. Its own launch log and
    /// app folder must never make the retry look like an upgrade.
    private static let pendingKey = "installCleanupPending"

    static func runForApp() -> Outcome {
        let service = Bundle.main.bundleIdentifier ?? "Fatline"
        return check(defaults: .standard, domain: service, folder: Platform.appFolder) {
            clear(service: service, pushGroup: PushKeychain.appGroup, pushService: PushKeychain.service)
        }
    }

    static func check(defaults: UserDefaults, domain: String, folder: URL, cleanup: () -> Outcome) -> Outcome {
        if defaults.bool(forKey: markerKey) { return .earlierInstall }
        if !defaults.bool(forKey: pendingKey) {
            let saved = defaults.persistentDomain(forName: domain) ?? [:]
            if hasEarlierInstall(folder: folder, settings: Array(saved.keys)) {
                defaults.set(true, forKey: markerKey)
                return .earlierInstall
            }
            defaults.set(true, forKey: pendingKey)
        }
        let outcome = cleanup()
        if outcome != .unavailable {
            defaults.set(true, forKey: markerKey)
            defaults.removeObject(forKey: pendingKey)
        }
        return outcome
    }

    /// `pushGroup` is the App Group's Keychain access group, where each network's notification key is
    /// kept for the notification extension (`PushKeychain`). It's cleared with the rest.
    static func run(folder: URL, settings: [String], service: String, pushGroup: String? = nil,
                    pushService: String = PushKeychain.service) -> Outcome {
        if hasEarlierInstall(folder: folder, settings: settings) { return .earlierInstall }
        return clear(service: service, pushGroup: pushGroup, pushService: pushService)
    }

    private static func clear(service: String, pushGroup: String?, pushService: String) -> Outcome {
        let found = [firstItem(service: service)] + (pushGroup.map { [PushKeychain.firstItem(group: $0, service: pushService)] } ?? [])
        if found.allSatisfy({ $0 == errSecItemNotFound }) { return .nothingSaved }
        // Locked (a launch in the background before the first unlock) or another answer: try next launch.
        guard found.allSatisfy({ $0 == errSecSuccess || $0 == errSecItemNotFound }) else { return .unavailable }
        let cleared = removeAll(service: service) && (pushGroup.map { PushKeychain.removeAll(group: $0, service: pushService) } ?? true)
        return cleared ? .cleared : .unavailable
    }

    static func hasEarlierInstall(folder: URL, settings: [String]) -> Bool {
        if FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)) { return true }
        return settings.contains { key in earlierSettings.contains { key.hasPrefix($0) } }
    }

    /// Asks for an item's data, not just that it exists, so a locked device answers "not now".
    private static func firstItem(service: String) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        return SecItemCopyMatching(query as CFDictionary, nil)
    }

    /// Every generic password under `service`: the sign-in, the connection, the network key and
    /// memberships, and each Debug profile's copies. On iOS one delete removes every match.
    private static func removeAll(service: String) -> Bool {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// What older builds left in this iPhone's Keychain and files: a posting key, a connection, and each
/// account's saved feed and drafts. Nothing in this build
/// reads them, so they go at launch, once and quietly. Network memberships, and the device key a
/// recovery phrase approved for them, stay.
enum FarcasterLeftovers {
    private static let doneKey = "farcasterLeftoversCleared" + DevProfile.suffix

    static func clear(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: doneKey) else { return }
        let posting = (try? KeychainValue<Data>(account: "posting-account-v1").remove()) != nil
        let connection = (try? KeychainValue<Data>(account: "connection-v1").remove()) != nil
        try? FileManager.default.removeItem(at: Platform.appFolder.appending(path: "Accounts", directoryHint: .isDirectory))
        if posting && connection { defaults.set(true, forKey: doneKey) }
    }
}
