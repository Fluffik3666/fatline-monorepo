import AuthenticationServices
import UIKit

/// The system's passkey sheet and web authentication sheet for a network (docs/NETWORK.md, Passkeys). A
/// passkey belongs to the network's host.
///
/// - Hosts under the build's `FATLINE_ASSOCIATED_DOMAIN` (without a port) use the app's native passkey
///   sheet (`webcredentials:$(FATLINE_ASSOCIATED_DOMAIN)`).
/// - Any other host (self-hosted networks, localhost) uses `ASWebAuthenticationSession` with
///   `prefersEphemeralWebBrowserSession = true`, opening `/app-signin` for sign-in or `/i/<code>?in=app`
///   for joining from an invite link.
@MainActor
final class PasskeySheet: NSObject {
    enum Problem: LocalizedError, Equatable {
        /// The person closed the sheet. Nothing to say.
        case cancelled
        /// No sheet showed: this iPhone has no passkey for that site.
        case nonePresent
        /// This network's host can't use the app's own sheet (see above).
        case otherHost
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .cancelled: nil
            case .nonePresent: "No Fatline passkey on this iPhone."
            case .otherHost: "Passkeys for this network’s address aren’t in the app yet."
            case .failed(let words): words
            }
        }
    }

    /// Whether the app's own sheet can make and use passkeys for `host`: under the build's associated
    /// domain, with no port.
    static func canUseOwnSheet(_ host: String) -> Bool { NetworkClient.ownPasskeySheetServes(host) }

    /// Right after install, iOS may not have fetched the domain's association file yet, and the first
    /// try fails (`ASAuthorizationError.failed`, 1004, "Unable to verify webcredentials association").
    /// The sheet tries again this many times, this far apart, before saying anything: only for 1004, and
    /// only when no sheet showed, since a 1004 after the person saw the sheet (Face ID that failed, say)
    /// isn't the association, and showing it again would nag. iOS can wait seconds for the association
    /// before saying 1004, so how soon it came doesn't tell the two apart.
    static let retries = 3
    static let retryDelay: Duration = .seconds(3)

    /// What made a passkey, for the network's list: "iPhone" or "iPad".
    static var deviceLabel: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// Makes a passkey with what `POST /passkeys/options` said.
    static func make(_ options: PasskeyMakeOptions) async throws -> PasskeyMade {
        guard canUseOwnSheet(options.rp.id) else { throw Problem.otherHost }
        return try await registration(options)
    }

    private static func registration(_ options: PasskeyMakeOptions) async throws -> PasskeyMade {
        guard let challenge = Data(base64URL: options.challenge, maxCharacters: 512),
              let user = Data(base64URL: options.user.id, maxCharacters: 512) else { throw Problem.otherHost }
        let authorization = try await perform {
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.rp.id)
            let request = provider.createCredentialRegistrationRequest(challenge: challenge, name: options.user.name, userID: user)
            request.userVerificationPreference = .required
            request.excludedCredentials = (options.excludeCredentials ?? []).compactMap { credential in
                Data(base64URL: credential.id, maxCharacters: 1024).map(ASAuthorizationPlatformPublicKeyCredentialDescriptor.init(credentialID:))
            }
            return request
        }
        guard let made = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = made.rawAttestationObject else { throw Problem.failed("The passkey wasn’t saved. Try again.") }
        return PasskeyMade(clientDataJSON: made.rawClientDataJSON, attestationObject: attestation, credentialID: made.credentialID)
    }

    /// Uses a passkey with what `POST /passkeys/signin/options` said. With `onlyHere`, a sheet shows only if
    /// this iPhone has one, and `Problem.nonePresent` says it doesn't.
    static func use(_ options: PasskeyUseOptions, onlyHere: Bool = false) async throws -> PasskeyAssertion {
        guard canUseOwnSheet(options.rpId) else { throw Problem.otherHost }
        return try await assertion(options, onlyHere: onlyHere)
    }

    /// Uses the one Fatline passkey, under the build's `FATLINE_ACCOUNT_DOMAIN`, if this iPhone has it.
    static func useFatline(_ options: PasskeyUseOptions) async throws -> PasskeyAssertion {
        guard options.rpId == FatlineAccountClient.domain else { throw Problem.otherHost }
        return try await assertion(options, onlyHere: true)
    }

    /// Makes the one Fatline passkey, with what `POST /app/create/options` said.
    static func makeFatline(_ options: PasskeyMakeOptions) async throws -> PasskeyMade {
        guard options.rp.id == FatlineAccountClient.domain else { throw Problem.otherHost }
        return try await registration(options)
    }

    /// Tells the password manager that nobody has this passkey, so it stops offering it. Best effort: one may
    /// ignore this, and nothing depends on it.
    static func reportUnknown(domain: String, credential: Data) async {
        try? await ASCredentialDataManager().reportUnknownPublicKeyCredential(relyingPartyIdentifier: domain, credentialID: credential)
    }

    /// Tells the password manager which of member `fid`'s passkeys for `host` itself sign in, none of them once
    /// the network has turned them off. Best effort too. A list, rather than each as unknown, because the
    /// network can turn them back on (`OldPasskeyReports`).
    static func reportAccepted(host: String, fid: UInt64, credentials: [Data]) async {
        try? await ASCredentialDataManager().reportAllAcceptedPublicKeyCredentials(
            relyingPartyIdentifier: NetworkClient.rpIdHost(host), userHandle: Data(String(fid).utf8), acceptedCredentialIDs: credentials)
    }

    private static func assertion(_ options: PasskeyUseOptions, onlyHere: Bool) async throws -> PasskeyAssertion {
        guard let challenge = Data(base64URL: options.challenge, maxCharacters: 512) else { throw Problem.otherHost }
        let authorization = try await perform(onlyHere: onlyHere) {
            let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: options.rpId)
            let request = provider.createCredentialAssertionRequest(challenge: challenge)
            request.userVerificationPreference = .required
            // A check offers only the member's own passkeys there; a sign-in names none.
            request.allowedCredentials = (options.allowCredentials ?? []).compactMap { credential in
                Data(base64URL: credential.id, maxCharacters: 1024).map(ASAuthorizationPlatformPublicKeyCredentialDescriptor.init(credentialID:))
            }
            return request
        }
        guard let used = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion,
              let authenticatorData = used.rawAuthenticatorData else { throw Problem.failed("That passkey didn’t answer. Try again.") }
        return PasskeyAssertion(id: used.credentialID, clientDataJSON: used.rawClientDataJSON,
                                authenticatorData: authenticatorData, signature: used.signature)
    }

    // MARK: Web authentication sheet (invites and self-hosted networks)

    /// Opens the network's join page (`/i/<code>?in=app`) in an ephemeral `ASWebAuthenticationSession`
    /// (O1). Returns the joined network's host on `fatline://joined?network=<host>`.
    static func webJoin(host: String, code: String) async throws -> String {
        try ApprovedNetworks.shared.refuse(host)
        var components = URLComponents(url: NetworkMessages.origin(host).appending(path: "i/\(code)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "in", value: "app")]
        guard let url = components.url else { throw Problem.failed("That invite link isn’t valid.") }
        let callback = try await webAuthenticate(url: url)
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "fatline",
              parts.host?.lowercased() == "joined" else {
            throw Problem.failed("The join didn’t finish. Try again.")
        }
        let returned = parts.queryItems?.first(where: { $0.name == "network" })?.value.flatMap(NetworkMessages.host(from:))
        return returned ?? host
    }

    /// Uses a passkey for a network off the build's associated domain, at its `/app-signin` page in an
    /// ephemeral `ASWebAuthenticationSession`. The page gets only the challenge and hands the passkey's
    /// answer back here, to this session alone; the app sends it with its own device key's signature. The
    /// page never signs anyone in: a link to it that someone else made would let their device in.
    static func webUse(host: String, _ options: PasskeyUseOptions) async throws -> PasskeyAssertion {
        try ApprovedNetworks.shared.refuse(host)
        var components = URLComponents(url: NetworkMessages.origin(host).appending(path: "app-signin"), resolvingAgainstBaseURL: false)!
        var fragment = URLComponents()
        fragment.queryItems = [URLQueryItem(name: "challenge", value: options.challenge)]
        components.percentEncodedFragment = fragment.percentEncodedQuery
        guard let url = components.url else { throw Problem.failed("Couldn’t open sign-in for \(host).") }
        guard let assertion = PasskeyAssertion(callback: try await webAuthenticate(url: url)) else {
            throw Problem.failed("Sign-in didn’t finish. Try again.")
        }
        return assertion
    }

    private static func webAuthenticate(url: URL) async throws -> URL {
        do {
            return try await PasskeySheet.presenting().showWeb(url: url)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw Problem.cancelled
        } catch {
            throw Problem.failed(error.localizedDescription)
        }
    }

    /// Shows the sheet for a request made fresh each try, trying again while iOS hasn't the association yet.
    private static func perform(onlyHere: Bool = false, _ request: () -> ASAuthorizationRequest) async throws -> ASAuthorization {
        var attempt = 0
        while true {
            let sheet = try PasskeySheet.presenting()
            do {
                return try await sheet.show(request(), onlyHere: onlyHere)
            } catch let error as ASAuthorizationError where error.code == .canceled {
                // iOS says the same when it had no passkey to show a sheet for.
                throw onlyHere && !sheet.covered ? Problem.nonePresent : Problem.cancelled
            } catch let error as ASAuthorizationError
                        where error.code.rawValue == 1004 && attempt < retries && !sheet.covered {
                attempt += 1
                LaunchLog.record(.info, "Passkey sheet", "Tried again after \(error.code.rawValue)")
                try await Task.sleep(for: retryDelay)
            } catch let error as ASAuthorizationError {
                LaunchLog.record(.failed, "Passkey sheet", "\(error.code.rawValue) \(error.localizedDescription)")
                throw Problem.failed(error.code == .failed
                                     ? "iPhone couldn’t reach the passkey. Try again in a minute."
                                     : "The passkey sheet didn’t finish. Try again.")
            }
        }
    }

    private let anchor: ASPresentationAnchor

    private init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
    }

    private static func presenting() throws -> PasskeySheet {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let window = scenes.first(where: { $0.activationState == .foregroundActive })?.keyWindow
                ?? scenes.compactMap(\.keyWindow).first else { throw Problem.cancelled }
        return PasskeySheet(anchor: window)
    }

    private var continuation: CheckedContinuation<ASAuthorization, any Error>?
    private var controller: ASAuthorizationController?
    private var webSession: ASWebAuthenticationSession?
    private var webContinuation: CheckedContinuation<URL, any Error>?

    /// Whether a sheet showed over the app: the scene stops being active under one.
    private var covered = false

    private func show(_ request: ASAuthorizationRequest, onlyHere: Bool) async throws -> ASAuthorization {
        let watching = NotificationCenter.default.addObserver(forName: UIScene.willDeactivateNotification, object: anchor.windowScene, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.covered = true }
        }
        defer { NotificationCenter.default.removeObserver(watching) }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            controller.performRequests(options: onlyHere ? .preferImmediatelyAvailableCredentials : [])
        }
    }

    /// Waits for the sheet before this one to leave. A session answers as its sheet starts to close, and one
    /// started before it's gone says it started but never shows, so its answer never comes. Joining a
    /// self-hosted network shows two in a row: the invite's page, then sign-in. Add Network is itself over
    /// the app, so the sheet can be any of the ones showing.
    private func lastSheetGone() async throws {
        func closing() -> Bool {
            var shown = anchor.rootViewController?.presentedViewController
            while let sheet = shown {
                if sheet.isBeingDismissed { return true }
                shown = sheet.presentedViewController
            }
            return false
        }
        for _ in 0..<100 where closing() { try await Task.sleep(for: .milliseconds(50)) }
    }

    private func showWeb(url: URL) async throws -> URL {
        try await lastSheetGone()
        return try await withCheckedThrowingContinuation { continuation in
            webContinuation = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "fatline") { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.finishWeb(callbackURL.map(Result.success) ?? .failure(error ?? Problem.cancelled))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            webSession = session
            if !session.start() { finishWeb(.failure(Problem.failed("Couldn’t open the sign-in sheet."))) }
        }
    }

    /// Answers once: a session that can't start, as when an alert is over the app, says so and calls back too.
    private func finishWeb(_ result: Result<URL, any Error>) {
        webContinuation?.resume(with: result)
        webContinuation = nil
        webSession = nil
    }

    private func finish(_ result: Result<ASAuthorization, any Error>) {
        continuation?.resume(with: result)
        continuation = nil
        controller = nil
    }
}

extension PasskeySheet: ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding, ASWebAuthenticationPresentationContextProviding {
    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        MainActor.assumeIsolated { finish(.success(authorization)) }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: any Error) {
        MainActor.assumeIsolated { finish(.failure(error)) }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated { self.anchor }
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { self.anchor }
    }
}
