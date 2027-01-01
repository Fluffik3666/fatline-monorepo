import CoreImage.CIFilterBuiltins
import LocalAuthentication
import SwiftUI
import VisionKit

// Who can open chats on this iPhone, what they tell others, backups, and safety codes as a picture to scan.

/// Whether what's locked is open. It locks as the app leaves the screen, and opens with Face ID, Touch ID or the
/// passcode. It keeps someone holding the unlocked phone out of the app; the files themselves are iOS's to guard.
@MainActor @Observable
final class AppLock {
    static let shared = AppLock()
    private(set) var open = false
    private(set) var asking = false
    var choice = ChatLock.saved { didSet { UserDefaults.standard.set(choice.rawValue, forKey: ChatLock.key) } }

    var coversApp: Bool { choice == .app && !open }
    var coversChats: Bool { choice != .off && !open }

    /// Whether this time locked has asked already. Cancelling brings the app forward again, which would ask without end.
    @ObservationIgnored private var asked = false

    func lock() {
        open = false
        asked = false
    }

    func askOnce() async {
        guard !asked, UIApplication.shared.applicationState == .active else { return }
        asked = true
        await unlock()
    }

    func unlock() async {
        guard !open, !asking else { return }
        asking = true
        defer { asking = false }
        open = await Self.ask("Open your chats")
    }

    /// Changing the lock takes the lock, so someone holding your phone can't turn it off. With no passcode on
    /// the phone there's nothing to lock with.
    func set(_ new: ChatLock) async -> Bool {
        guard new != choice else { return true }
        guard await Self.ask(new == .off ? "Turn the lock off" : "Turn the lock on") else { return false }
        choice = new
        open = true
        return true
    }

    /// Once more for something worth it, such as the recovery code, whatever's open.
    static func ask(_ reason: String) async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) == true
    }
}

/// What shows in place of something locked. It asks once as it comes up, then waits for a tap.
struct LockedView: View {
    var body: some View {
        VStack(spacing: FatlineStyle.groupGap) {
            Image(systemName: "lock.fill").font(FatlineStyle.display).accessibilityHidden(true)
            Button("Unlock") { Task { await AppLock.shared.unlock() } }
                .font(FatlineStyle.bodyStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
                .accessibilityIdentifier("unlock")
        }
        .foregroundStyle(FatlineStyle.ink)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .task { await AppLock.shared.askOnce() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in Task { await AppLock.shared.askOnce() } }
    }
}

/// The lock over the whole app, in a window of its own so it's over sheets too. It also hides what's under it from
/// the app switcher, for a lock on chats as well, since a chat could be on screen.
@MainActor
enum LockWindow {
    private static var window: UIWindow?

    static func update(active: Bool) {
        let lock = AppLock.shared
        if active ? lock.coversApp : lock.choice != .off && !lock.asking {
            show(AnyView(Group { if active { LockedView() } else { FatlineStyle.paper.ignoresSafeArea() } }.tint(FatlineStyle.action)))
        } else if active {
            window?.isHidden = true
            window?.rootViewController = nil
        }
    }

    private static func show(_ view: AnyView) {
        guard let scene = window?.windowScene ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let window = window ?? UIWindow(windowScene: scene)
        // Over the switcher's cover, at `.normal + 2`.
        window.windowLevel = .normal + 3
        let host = UIHostingController(rootView: view)
        host.view.accessibilityViewIsModal = true
        window.rootViewController = host
        window.isHidden = false
        self.window = window
    }
}

extension View {
    /// Chats, unless they're locked: then only the lock is drawn, so nothing of them is there to find.
    @ViewBuilder func behindChatLock() -> some View {
        if AppLock.shared.coversChats { LockedView() } else { self }
    }
}

/// Settings › Chats.
struct ChatSettingsView: View {
    @Environment(NetworkModel.self) private var model
    @AppStorage(ChatTells.readsKey) private var reads = false
    @AppStorage(ChatTells.typingKey) private var typing = false
    @State private var lockFailed = false

    var body: some View {
        let lock = AppLock.shared
        Form {
            Section {
                Picker("Lock", selection: Binding(get: { lock.choice }, set: { new in Task { if await !lock.set(new) { lockFailed = true } } })) {
                    ForEach(ChatLock.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("chat-lock")
            } footer: { Text("Takes Face ID, Touch ID or your passcode each time you come back.") }
            Section {
                Toggle("Read receipts", isOn: $reads)
                Toggle("Typing", isOn: $typing)
            } footer: { Text("People see when you’ve read and when you’re typing, and you see theirs if you both have receipts on. With either on, whoever runs the network can also tell when you’re active in a chat, though never what’s said.") }
            if let chats = model.chats { ChatBackupSection(chats: chats) }
        }
        .fatlineForm()
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
        .alert("The lock didn’t change", isPresented: $lockFailed) { Button("OK", role: .cancel) {} } message: {
            Text("It takes Face ID, Touch ID or a passcode set on this iPhone.")
        }
    }
}

private struct ChatBackupSection: View {
    let chats: NetworkChats

    @State private var on = false
    @State private var code: String?
    @State private var typed = ""
    @State private var restoring = false
    @State private var stopping = false
    @State private var working = false
    @State private var problem: String?
    @State private var done: String?

    var body: some View {
        Section {
            if on {
                Button("Show recovery code") { Task { if await AppLock.ask("Show your recovery code") { code = chats.recoveryCode } } }
                Button("Turn off and delete backup", role: .destructive) { stopping = true }
                .confirmationDialog("Delete your backup?", isPresented: $stopping, titleVisibility: .visible) {
                    Button("Turn off and delete", role: .destructive) { run { try await chats.stopBackups() } }
                } message: { Text("If you lose this iPhone, its chats go with it.") }
            } else {
                Button("Turn on backups") { run { code = try await chats.startBackups() } }
                    .accessibilityIdentifier("backup-start")
            }
            // Each of these hangs on a row of its own: on the section, every row would try to show it, and none would.
            Button("Restore from a backup") { restoring = true }.accessibilityIdentifier("backup-restore")
            .alert("Restore from a backup", isPresented: $restoring) {
                TextField("Recovery code", text: $typed).textInputAutocapitalization(.characters).autocorrectionDisabled()
                Button("Restore") {
                    let text = typed
                    typed = ""
                    run {
                        try await chats.restore(text)
                        done = "Your chats are back."
                    }
                }
                Button("Cancel", role: .cancel) { typed = "" }
            } message: { Text("The 32 letters and digits you saved when you turned backups on.") }
            // The code's own, so it shows whichever button asked for it.
            Text("Updated daily while it’s on").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
            .sheet(item: Binding(get: { code.map(Shown.init) }, set: { if $0 == nil { code = nil } })) { RecoveryCodeView(code: $0.code) }
            if let done { Text(done).foregroundStyle(FatlineStyle.secondary) }
            if let problem { Text(problem).foregroundStyle(FatlineStyle.danger) }
        } header: { Text("Backup") } footer: {
            Text("A sealed copy of your messages, kept by the network and updated daily. Only your recovery code opens it. If you lose the code, nobody can get it back. Photos, voice messages and disappearing messages aren’t in it.")
        }
        .disabled(working)
        .onAppear { on = chats.recoveryCode != nil }
    }

    private struct Shown: Identifiable {
        let code: String
        var id: String { code }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        working = true
        problem = nil
        done = nil
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            on = chats.recoveryCode != nil
            working = false
        }
    }
}

private struct RecoveryCodeView: View {
    let code: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: FatlineStyle.sectionGap) {
                Text("Save this somewhere that isn’t this iPhone, such as a password manager or on paper. It’s the only way to open your backup.")
                    .font(FatlineStyle.body)
                let groups = code.split(separator: " ").map(String.init)
                Grid(horizontalSpacing: FatlineStyle.gutter, verticalSpacing: FatlineStyle.itemGap) {
                    ForEach(0..<2, id: \.self) { row in GridRow { ForEach(0..<4, id: \.self) { Text(verbatim: groups[row * 4 + $0]) } } }
                }
                .font(.title3.monospaced())
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(code)
                .accessibilityIdentifier("recovery-code")
                // Only on this iPhone, and gone from the clipboard in two minutes.
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.setItems([["public.utf8-plain-text": code]], options: [.localOnly: true, .expirationDate: Date.now.addingTimeInterval(120)])
                }
                Spacer()
            }
            .padding(FatlineStyle.gutter)
            .navigationTitle("Recovery code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("I’ve saved it") { dismiss() }.accessibilityIdentifier("recovery-saved") } }
        }
        .interactiveDismissDisabled()
    }
}

// MARK: Scanning safety codes

/// A safety code as the two phones show it to each other. It says nothing secret: it's the same digits.
enum SafetyQR {
    private static let start = "FATLINE-SAFETY:"

    static func text(_ digits: String) -> String { start + digits.filter(\.isNumber) }

    /// Whether what was scanned is this code: nil when it isn't a safety code at all.
    static func matches(_ scanned: String, _ digits: String) -> Bool? {
        scanned.hasPrefix(start) ? scanned == text(digits) : nil
    }

    static func image(_ digits: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text(digits).utf8)
        filter.correctionLevel = "M"
        return filter.outputImage.flatMap { CIContext().createCGImage($0, from: $0.extent) }
    }

    @MainActor static var canScan: Bool { DataScannerViewController.isSupported }
}

struct SafetyQRView: View {
    let digits: String

    var body: some View {
        if let image = SafetyQR.image(digits) {
            Image(decorative: image, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(width: FatlineStyle.attachmentSide, height: FatlineStyle.attachmentSide)
                .padding(FatlineStyle.groupGap)
                .background(.white, in: .rect(cornerRadius: FatlineStyle.cardRadius))
                .frame(maxWidth: .infinity)
                .accessibilityElement()
                .accessibilityLabel("Your safety code, for their phone to scan")
        }
    }
}

/// The camera, until it sees a safety code.
struct SafetyScanner: UIViewControllerRepresentable {
    let digits: String
    let scanned: (Bool) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {
        if !scanner.isScanning { try? scanner.startScanning() }
    }

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) { scanner.stopScanning() }

    func makeCoordinator() -> Coordinator { Coordinator(digits: digits, scanned: scanned) }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let digits: String
        private var scanned: ((Bool) -> Void)?

        init(digits: String, scanned: @escaping (Bool) -> Void) {
            self.digits = digits
            self.scanned = scanned
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                guard let text = code.payloadStringValue, let same = SafetyQR.matches(text, digits), let scanned else { continue }
                self.scanned = nil
                dataScanner.stopScanning()
                scanned(same)
            }
        }
    }
}
