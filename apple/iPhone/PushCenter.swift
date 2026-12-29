import SwiftUI
import UIKit
import UserNotifications

/// Notifications on iPhone: the device token, iOS's permission and its one alert, the badge, and where
/// a tapped notification goes. The networks' side, `PushRegistrar`, runs inside `NetworkModel`; this
/// feeds it what iOS says.
@MainActor
@Observable
final class PushCenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PushCenter()

    /// What iOS allows, read at launch and each time the app comes forward.
    private(set) var authorization = UNAuthorizationStatus.notDetermined
    /// False until that first read, while `authorization` only looks like iOS never asked.
    private(set) var authorizationKnown = false
    /// Notifications are off for Fatline in iOS Settings.
    var offInSettings: Bool { authorization == .denied }
    private var allowed: Bool { [.authorized, .provisional, .ephemeral].contains(authorization) }
    /// Why iOS gave no device token this launch, for Debug's test notification.
    private(set) var registrationError: String?
    /// The last test notification seen arriving while the app was open, for Debug: its network, and
    /// whether the extension opened it. A note it couldn't open has no network.
    @ObservationIgnored private(set) var lastTest: (host: String?, opened: Bool, at: Date)?

    @ObservationIgnored private weak var networks: NetworkModel?
    @ObservationIgnored private var token: Data?
    /// A tap that launched the app before the networks were ready.
    @ObservationIgnored private var waitingTap: PushTap?
    @ObservationIgnored private let group = PushKeychain.appGroup

    /// As the app starts, before a tap that launched it is handed over: iOS gives a device token
    /// whether or not notifications may show.
    func start(_ application: UIApplication) {
        UNUserNotificationCenter.current().delegate = self
        application.registerForRemoteNotifications()
    }

    /// At each launch, and whenever iOS changes it.
    func tokenArrived(_ token: Data) {
        self.token = token
        let allowed = allowed
        Task { await networks?.pushReady(token: token, allowed: allowed) }
    }

    func registrationFailed(_ error: any Error) {
        registrationError = error.localizedDescription
        LaunchLog.record(.failed, "Notifications", "iOS gave no device token: \(error.localizedDescription)")
    }

    /// The app's networks, once they're loaded.
    func attach(_ networks: NetworkModel) {
        guard self.networks !== networks else { return }
        self.networks = networks
        if let group {
            let account = PushKeychain.account + DevProfile.suffix
            networks.startPush(store: PushKeychain(group: group, account: account).store)
        }
        networks.networkGone = { host in Self.clear(.network(host)) }
        networks.postsRead = { host in Self.clear(.posts(host)) }
        networks.activityReadElsewhere = { host, time in Self.clear(.activityUpTo(host: host, time: time)) }
        if !networks.activitySeenByHost.isEmpty { Self.clear(.seen(networks.activitySeenByHost)) }
        if let tap = waitingTap {
            waitingTap = nil
            networks.open(tap)
        }
        Task { await refreshAuthorization() }
    }

    /// Reads what iOS allows; a change tells the networks.
    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        authorizationKnown = true
        await networks?.pushReady(token: token, allowed: allowed)
    }

    /// iOS's own alert, after the notifications step's Turn On Notifications (NetworkNotificationsAsk),
    /// and from Settings › Notifications for someone who chose Not Now. iOS shows it only until it's
    /// answered. With `host` waiting on its admin, the join goes again with a handle, so it hears "You're in."
    /// A build with no push relay (`FATLINE_PUSH_RELAY`) never asks: nothing could arrive.
    func ask(for host: String?) async {
        guard PushRelay.standard != nil else { return }
        await answer()
        await refreshAuthorization()
        if let host, allowed { await networks?.pushForWaiting(host) }
    }

    /// iOS's alert and the person's answer, and no more: the networks are told after, by `ask`, so a
    /// screen waiting on the answer isn't kept waiting on them.
    func answer() async {
        let center = UNUserNotificationCenter.current()
        authorization = await center.notificationSettings().authorizationStatus
        authorizationKnown = true
        guard authorization == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .badge, .sound])
        authorization = await center.notificationSettings().authorizationStatus
        LaunchLog.record(.info, "Notifications", allowed ? "Allowed" : "Not allowed")
    }

    /// Activity on screen in `host`, so its replies and mentions are seen.
    func activityOpened(_ host: String) { Self.clear(.activity(host)) }

    /// A post and its replies on screen, so the notifications that open them are seen, however it was
    /// opened: from one of them, from the feed, or from Activity.
    func threadOpened(_ host: String, _ hash: String) { Self.clear(.thread(host: host, hash: hash)) }

    /// The app came forward: what's on screen is read again, anything already seen in any network leaves
    /// Notification Center, and the badge counts what's left, so one cleared meanwhile comes off it.
    func cameForward() {
        let seen = networks?.activitySeenByHost ?? [:]
        if !seen.isEmpty { Self.clear(.seen(seen)) }
        if let showing = networks?.threadOnScreen { threadOpened(showing.host, showing.hash) }
        else if seen.isEmpty { Self.clear(nil) }
    }

    /// Takes what `read` read out of Notification Center, and sets the badge to the replies and mentions
    /// left there (PushBadge). With nil, only the badge. `then` runs once the badge is set.
    nonisolated static func clear(_ read: PushBadge.Read?, then: (@Sendable () -> Void)? = nil) {
        clearing.async {
            let done = DispatchSemaphore(value: 0)
            UNUserNotificationCenter.current().getDeliveredNotifications { delivered in
                let center = UNUserNotificationCenter.current()
                let taps = delivered.map { (id: $0.request.identifier, tap: PushTap(userInfo: $0.request.content.userInfo), at: $0.date) }
                let gone = Set(read.map { read in taps.filter { PushBadge.isRead($0.tap, by: read, delivered: $0.at) }.map(\.id) } ?? [])
                if !gone.isEmpty { center.removeDeliveredNotifications(withIdentifiers: Array(gone)) }
                center.setBadgeCount(PushBadge.count(taps.filter { !gone.contains($0.id) }.map(\.tap))) { _ in done.signal() }
            }
            done.wait()
            then?()
        }
    }

    /// A push iOS handed the app, as it does a quiet one, whether the app was open or woken for it. A
    /// `seen` note takes that network's replies and mentions up to its time out of Notification Center,
    /// and the badge with them, and its Activity counts them read. Anything else is left to the
    /// extension. `done` says whether it was one, once the badge is set.
    nonisolated func quietArrived(_ userInfo: [AnyHashable: Any], done: @escaping @Sendable (Bool) -> Void) {
        let targets = PushKeychain.appGroup.map { PushKeychain.loadAll(group: $0) } ?? []
        guard let seen = PushSeen.make(userInfo: userInfo, targets: targets) else { return done(false) }
        Task { @MainActor in
            LaunchLog.record(.info, "Activity read on another device", scope: seen.host)
            self.networks?.readElsewhere(seen.host, upTo: seen.time)
        }
        Self.clear(.activityUpTo(host: seen.host, time: seen.time)) { done(true) }
    }

    /// One clear at a time, each counting after the last one's removals, so two at once, as when the app
    /// comes forward on Activity, can't leave the badge at the first one's count.
    private nonisolated static let clearing = DispatchQueue(label: "tech.fatline.push.clear")

    // MARK: UNUserNotificationCenterDelegate

    // The completion-handler forms, each answered on the main thread: iOS calls the async forms' handlers
    // from wherever the task ends, and UIKit stops the app if that's off the main thread while it comes
    // forward from a tap.

    /// In the app, a notification for the thread on screen doesn't show, nor one for a conversation in the
    /// Lobby, which the app's own banner covers; any other is a banner, and the dots refresh.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let tap = PushTap(userInfo: notification.request.content.userInfo)
        let unopened = tap == nil && notification.request.content.body == PushDelivery.fallback.body
        nonisolated(unsafe) let answer = completionHandler
        DispatchQueue.main.async {
            answer(MainActor.assumeIsolated { self.present(tap, unopened: unopened) })
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let tap = PushTap(userInfo: response.notification.request.content.userInfo)
        nonisolated(unsafe) let done = completionHandler
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.opened(tap) }
            done()
        }
    }

    private func present(_ tap: PushTap?, unopened: Bool) -> UNNotificationPresentationOptions {
        let shown: UNNotificationPresentationOptions = [.banner, .list, .sound, .badge]
        if tap?.kind == .test || unopened { lastTest = (tap?.host, !unopened, .now) }
        if tap?.kind == .lobby { return [] }
        guard let tap, tap.kind != .test, let networks else { return shown }
        Task {
            await networks.refresh()
            await networks.checkOthers()
        }
        return networks.isShowing(tap) || PushBadge.isRead(tap, by: .seen(networks.activitySeenByHost)) ? [] : shown
    }

    private func opened(_ tap: PushTap?) {
        guard let tap else { return }
        LaunchLog.record(.info, "Opened a notification", tap.kind.rawValue, scope: tap.host)
        if let networks { networks.open(tap) } else { waitingTap = tap }
    }
}

/// The app delegate, for what iOS still hands only to one: the device token, and the notification
/// delegate set before a tap that launched the app arrives.
final class FatlineAppDelegate: NSObject, UIApplicationDelegate {
    private var sceneWatch: (any NSObjectProtocol)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // The unit tests' host doesn't register.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil { PushCenter.shared.start(application) }
        // For telling a launch someone opened from one iOS started in the background (`PerfMetrics.sceneConnected`).
        PerfMetrics.shared.finishedLaunching()
        sceneWatch = NotificationCenter.default.addObserver(forName: UIScene.willConnectNotification, object: nil, queue: .main) { _ in
            PerfMetrics.shared.sceneConnected()
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        PushCenter.shared.tokenArrived(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        PushCenter.shared.registrationFailed(error)
    }

    /// A quiet push (background mode `remote-notification`): Activity read on another device.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        nonisolated(unsafe) let finish = completionHandler
        PushCenter.shared.quietArrived(userInfo) { handled in
            DispatchQueue.main.async { finish(handled ? .newData : .noData) }
        }
    }
}
