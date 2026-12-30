import CryptoKit
import Security
import SwiftUI

/// An address book, never a source of authority. Keep NetworkMembership (including its signing
/// keys) in the original device-only Keychain. Do not resolve an address or load a remote icon
/// when displaying suggestions.
struct SavedNetwork: Codable, Equatable, Identifiable, Sendable {
    let host: String
    let name: String?
    var id: String { host }
    var title: String { name ?? host }

    init?(host: String, name: String?) {
        guard NetworkMessages.host(from: host) == host, host.utf8.count <= 253,
              host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || [45, 46, 58].contains($0) }),
              let domain = host.split(separator: ":").first, domain != "127.0.0.1", domain.contains("."),
              domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                  (1...63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
              }) else { return nil }
        self.host = host
        self.name = NetworkMembership.acceptedName(name, host: host, others: [])
    }

    static func approved(_ memberships: [NetworkMembership]) -> [SavedNetwork] {
        memberships.compactMap { $0.status == .approved && !$0.removed ? SavedNetwork(host: $0.host, name: $0.name) : nil }
    }
}

/// One item per network so signing in on two phones concurrently doesn't overwrite a list.
/// All queries explicitly require synchronizable items in this dedicated service.
actor NetworkAddressBook {
    let service: String

    init(service: String) { self.service = service }

    private func query(_ host: String? = nil) -> [String: Any] {
        var values: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: true
        ]
        if let host {
            values[kSecAttrAccount as String] = Data(SHA256.hash(data: Data(host.utf8))).hex
        }
        return values
    }

    // The marker lasts as long as the local sessions it covers. Reinstalling with surviving
    // sessions must not restore suggestions a member chose to forget.
    func importOnce(_ entries: [SavedNetwork]) throws {
        let imported = KeychainValue<Bool>(account: service + ".imported")
        guard try imported.load() != true else { return }
        for entry in entries { try save(entry) }
        try imported.save(true)
    }

    func list() throws -> [SavedNetwork] {
        var request = query()
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [Data] else { throw PostingError.keychain(status) }
        return rows.compactMap { bytes -> SavedNetwork? in
            guard let row = try? JSONDecoder().decode(SavedNetwork.self, from: bytes) else { return nil }
            return SavedNetwork(host: row.host, name: row.name)
        }.sorted { $0.host < $1.host }
    }

    func save(_ entry: SavedNetwork) throws {
        let request = query(entry.host)
        let values = [kSecValueData as String: try JSONEncoder().encode(entry)]
        var status = SecItemUpdate(request as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var item = request
            item[kSecValueData as String] = values[kSecValueData as String]
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw PostingError.keychain(status) }
    }

    func forget(_ host: String) throws {
        let status = SecItemDelete(query(host) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PostingError.keychain(status) }
    }
}

@MainActor @Observable
final class SavedNetworks {
    private let book = NetworkAddressBook(service: (Bundle.main.bundleIdentifier ?? "Fatline") + ".saved-networks.v1")
    private let defaults = UserDefaults.standard
    private var imported = false
    private(set) var entries: [SavedNetwork] = []
    private(set) var problem: String?
    var showHint = !UserDefaults.standard.bool(forKey: "savedNetworksDismissed") {
        didSet { defaults.set(!showHint, forKey: "savedNetworksDismissed") }
    }
    var enabled = !UserDefaults.standard.bool(forKey: "disableSavedNetworks") {
        didSet {
            defaults.set(!enabled, forKey: "disableSavedNetworks")
            if !enabled { entries = [] }
        }
    }
    /// Forgotten on this iPhone, so a Fatline sign-in that names one again doesn't bring it back everywhere.
    private var forgotten: Set<String> {
        get { Set(defaults.stringArray(forKey: "forgottenNetworks") ?? []) }
        set { defaults.set(newValue.sorted(), forKey: "forgottenNetworks") }
    }
    private var available: Bool {
        #if DEBUG
        if defaults.bool(forKey: "FatlineForgetNetworks") { return false }
        #endif
        return DevProfile.suffix.isEmpty
    }

    func suggestions(_ memberships: [NetworkMembership]) -> [SavedNetwork] {
        let present = Set(memberships.map(\.host))
        return entries.filter { !present.contains($0.host) }
    }

    func refresh(_ memberships: [NetworkMembership]) async {
        guard available, enabled else { return }
        do {
            // Import existing accounts once on upgrade. A later refresh must respect Forget.
            if !imported {
                try await book.importOnce(SavedNetwork.approved(memberships))
                imported = true
            }
            let rows = try await book.list()
            if enabled { entries = rows }
            problem = nil
        } catch {
            problem = "Saved networks are unavailable. You can still use an address."
        }
    }

    func remember(_ membership: NetworkMembership) async {
        guard available, enabled, let entry = SavedNetwork.approved([membership]).first else { return }
        do {
            forgotten.remove(entry.host)
            try await book.save(entry)
            let rows = try await book.list()
            if enabled { entries = rows }
            problem = nil
        } catch { problem = "Couldn’t save this network in Keychain." }
    }

    /// Keeps networks the Fatline account named and this iPhone isn't signed in to, for Add Network's list.
    func offer(_ found: [SavedNetwork]) async {
        let found = found.filter { !forgotten.contains($0.host) }
        guard available, enabled, !found.isEmpty else { return }
        do {
            for entry in found { try await book.save(entry) }
            let rows = try await book.list()
            if enabled { entries = rows }
            problem = nil
        } catch { problem = "Couldn’t save your networks in Keychain." }
    }

    func forget(_ host: String) async {
        guard available else { return }
        do {
            forgotten.insert(host)
            try await book.forget(host)
            entries.removeAll { $0.host == host }
            problem = nil
        } catch { problem = "Couldn’t forget this network. Try again." }
    }
}

struct SavedNetworkRow: View {
    let entry: SavedNetwork
    let editing: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: FatlineStyle.groupGap) {
                NetworkMark(name: entry.title, known: false)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: entry.title).font(FatlineStyle.bodyStrong)
                    if entry.name != nil {
                        Text(verbatim: entry.host).font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: editing ? "minus.circle" : "chevron.right")
                    .foregroundStyle(editing ? FatlineStyle.danger : FatlineStyle.secondary)
            }
            .padding(.vertical, FatlineStyle.groupGap)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

struct SavedNetworkSettings: View {
    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var removing: SavedNetwork?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Remember networks", isOn: Binding(get: { model.saved.enabled }, set: { value in
                        model.saved.enabled = value
                        if value { Task { await model.saved.refresh(model.memberships) } }
                    }))
                } footer: {
                    Text("Fatline saves names and addresses in Keychain. With iCloud Keychain on, your other devices can show them too. Turning this off hides the list and stops saving on this phone.")
                }
                if model.saved.enabled {
                    Section {
                        ForEach(model.saved.entries) { entry in
                            SavedNetworkRow(entry: entry, editing: true) { removing = entry }
                        }
                        if model.saved.entries.isEmpty { Text("No saved networks").foregroundStyle(.secondary) }
                    } footer: {
                        Text("Forget a network to remove its suggestion across devices. You stay signed in and keep your passkey.")
                    }
                }
                FirstRunError(text: model.saved.problem)
            }
            .navigationTitle("Saved networks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .confirmationDialog("Forget \(removing?.title ?? "network") on all devices?", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { entry in
                Button("Forget network", role: .destructive) { Task { await model.saved.forget(entry.host) } }
            }
        }
    }
}
