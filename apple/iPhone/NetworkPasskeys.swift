import SwiftUI

// Passkeys for members already in a network that takes them: the Passkeys row in the network's Settings, and
// the prompt the network's admin can turn on for members with none (`passkeyNudge`).

/// Keeps the password manager from offering a network's own passkeys once it takes only Fatline's
/// (`oldPasskeysOff`): told once on this iPhone, and told again which ones work if the network turns them back on.
@MainActor
struct OldPasskeyReports {
    static let key = "oldPasskeysReported"
    var defaults: UserDefaults = .standard
    var report: (_ host: String, _ fid: UInt64, _ accepted: [Data]) async -> Void = {
        await PasskeySheet.reportAccepted(host: $0, fid: $1, credentials: $2)
    }

    /// `kept` is asked only when the network has turned its own passkeys back on.
    func update(_ membership: NetworkMembership, kept: () async throws -> [NetworkPasskey]) async {
        var told = Set(defaults.stringArray(forKey: Self.key) ?? [])
        let account = "\(membership.fid)@\(membership.host)"
        if membership.oldPasskeysOff == true {
            guard told.insert(account).inserted else { return }
            await report(membership.host, membership.fid, [])
        } else {
            guard told.contains(account), let passkeys = try? await kept() else { return }
            await report(membership.host, membership.fid, passkeys.compactMap { Data(base64URL: $0.id, maxCharacters: 2048) })
            told.remove(account)
        }
        defaults.set(told.sorted(), forKey: Self.key)
    }
}

/// The member's passkeys on the network showing: each with when it was saved and last checked, Remove,
/// Check This Passkey, which has the network verify a real Face ID answer and lets no device in, and Add a
/// Passkey where the app's own sheet can make one.
struct NetworkPasskeysView: View {
    let membership: NetworkMembership

    @Environment(NetworkModel.self) private var model
    @State private var passkeys: [NetworkPasskey]?
    @State private var working = false
    @State private var error: String?
    @State private var removing: NetworkPasskey?
    @State private var checking = false
    /// How the last check came out, shown under the list until the next.
    @State private var checked: PasskeyCheckResult?

    private var ownSheet: Bool { PasskeySheet.canUseOwnSheet(membership.host) }
    /// Someone with the Fatline passkey needs no other, and a network that turned its own off takes none.
    private var usesFatline: Bool { membership.fatlineLinked == true || membership.oldPasskeysOff == true }
    private var canAdd: Bool { ownSheet && !usesFatline }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                CastDivider()
                if let passkeys {
                    if passkeys.isEmpty {
                        Text(usesFatline ? "\(membership.title) uses your Fatline passkey."
                             : "No passkey yet. With one, you can sign in to \(membership.title) on a new phone or in a browser.")
                            .font(FatlineStyle.body)
                            .foregroundStyle(FatlineStyle.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(FatlineStyle.gutter)
                    }
                    ForEach(passkeys) { passkey in
                        row(passkey)
                        TextColumnDivider()
                    }
                    if !passkeys.isEmpty, ownSheet {
                        checkPart(count: passkeys.count)
                    }
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(FatlineStyle.gutter)
                }
                if let error {
                    Text(verbatim: error)
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(FatlineStyle.gutter)
                }
                if !ownSheet {
                    // The seam for the system's web sheet (PasskeySheet).
                    Text("Passkeys for \(membership.host) aren’t in the app yet.")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                        .padding(FatlineStyle.gutter)
                }
            }
        }
        .fatlineBottomAction(gutter: FatlineStyle.gutter) {
            if canAdd {
                Button(action: add) {
                    Text(working ? "Saving…" : "Add a passkey").frame(maxWidth: .infinity)
                }
                .buttonStyle(FatlinePrimaryButton(isWorking: working))
                .disabled(working || (passkeys?.count ?? 0) >= 10)
                .accessibilityIdentifier("passkeys-add")
            }
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .fatlineTitle("Passkeys")
        .task { await load() }
        .confirmationDialog("Remove this passkey?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { passkey in
            Button("Remove", role: .destructive) { remove(passkey) }
        } message: { _ in
            Text("It won’t sign you in to \(membership.title) any more. Devices it let in stay signed in. iPhone keeps its copy until you delete it in Passwords.")
        }
    }

    /// One button for the screen, under the list, and the last check's result under it.
    private func checkPart(count: Int) -> some View {
        VStack(alignment: .leading, spacing: FatlineStyle.itemGap) {
            Button(action: check) {
                Text(checking ? "Checking…" : count == 1 ? "Check this passkey" : "Check a passkey").frame(maxWidth: .infinity)
            }
            .buttonStyle(FatlineOutlineButton(fills: true))
            .disabled(checking || working)
            .accessibilityIdentifier("passkeys-check")
            if let checked {
                Text(verbatim: checked.words(network: membership.title))
                    .font(FatlineStyle.meta)
                    .foregroundStyle(checked == .works ? FatlineStyle.secondary : FatlineStyle.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("passkeys-check-result")
            }
        }
        .padding(FatlineStyle.gutter)
    }

    private func row(_ passkey: NetworkPasskey) -> some View {
        HStack(spacing: FatlineStyle.avatarGap) {
            Image(systemName: "key")
                .font(FatlineStyle.rowGlyph)
                .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: passkey.label ?? "Passkey").font(FatlineStyle.body)
                Text(verbatim: Self.detail(passkey))
                    .font(FatlineStyle.meta)
                    .foregroundStyle(FatlineStyle.secondary)
            }
            Spacer(minLength: FatlineStyle.itemGap)
            Button("Remove") { removing = passkey }
                .font(FatlineStyle.metaStrong)
                .foregroundStyle(FatlineStyle.danger)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
                .disabled(working)
        }
        .padding(.horizontal, FatlineStyle.gutter)
        .frame(minHeight: FatlineStyle.listRowHeight)
    }

    /// "Saved today · Checked today", or "Saved November 29 · Not checked yet". `used` is when the passkey
    /// last answered the network: a check, or a sign-in.
    static func detail(_ passkey: NetworkPasskey, now: Date = .now) -> String {
        let saved = "Saved \(day(passkey.added, now: now))"
        guard let used = passkey.used else { return "\(saved) · Not checked yet" }
        return "\(saved) · Checked \(day(used, now: now))"
    }

    private static func day(_ time: Int64, now: Date) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(time))
        if Calendar.current.isDate(date, inSameDayAs: now) { return "today" }
        return date.formatted(.dateTime.month(.wide).day())
    }

    /// Options, the sheet, then the network verifies the answer. A cancel says nothing; the row that
    /// answered shows it was checked, with no reload.
    private func check() {
        checking = true
        checked = nil
        Task {
            defer { checking = false }
            do {
                let answer = try await model.checkPasskey(on: membership.host, hasPasskeys: !(passkeys ?? []).isEmpty) {
                    try await PasskeySheet.use($0)
                }
                Platform.haptic(.done)
                checked = .works
                if let index = passkeys?.firstIndex(where: { $0.id == answer.id }) { passkeys?[index].used = answer.used }
            } catch PasskeySheet.Problem.cancelled {
                return
            } catch let failure as PasskeyCheckFailure {
                Platform.haptic(.problem)
                checked = failure.result
            } catch {
                Platform.haptic(.problem)
                checked = .failed(error.localizedDescription)
            }
        }
    }

    private func load() async {
        do {
            passkeys = try await model.passkeys(on: membership.host)
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func add() {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                _ = try await model.makePasskey(on: membership.host, label: PasskeySheet.deviceLabel) { try await PasskeySheet.make($0) }
                Platform.haptic(.done)
                model.toast = "Passkey saved"
                await load()
            } catch PasskeySheet.Problem.cancelled {
                return
            } catch {
                Platform.haptic(.problem)
                self.error = error.localizedDescription
            }
        }
    }

    private func remove(_ passkey: NetworkPasskey) {
        working = true
        error = nil
        Task {
            defer { working = false }
            do {
                try await model.removePasskey(passkey.id, on: membership.host)
                model.toast = "Passkey removed"
                await load()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
