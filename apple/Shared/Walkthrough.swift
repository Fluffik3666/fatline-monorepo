// Walkthrough.swift: the reusable half of an app's walkthrough demo. Fatline's shots are in
// iPhone/WalkthroughShots.swift.
//
// With `-FatlineWalkthrough YES`, a debug build on iPhone plays the app's shots on its own: a fingertip
// shows on every tap, in a window above everything that never takes a touch; taps go to the real
// UIKit control where one draws the view; a magenta flash marks the start for the compositor to sync
// on; and the end writes tmp/demo-marks.json for the recording script. In release builds, and without the
// argument, none of it runs, and `demoTarget` does nothing.

import SwiftUI
import UIKit

extension View {
    /// Where the walkthrough demo taps this view, by name: `WalkthroughDemo.target("name")`.
    func demoTarget(_ name: String) -> some View {
        #if DEBUG
        modifier(WalkthroughTarget(name: name))
        #else
        self
        #endif
    }

    /// The same, and what a tap there does, for `WalkthroughDemo.tap(_:)`: the button's own action.
    func demoTarget(_ name: String, perform action: @escaping () -> Void) -> some View {
        #if DEBUG
        modifier(WalkthroughTarget(name: name, action: action))
        #else
        self
        #endif
    }
}

#if DEBUG
/// The fingertip's look. Point these at the app's tokens file.
enum WalkthroughStyle {
    /// About a real fingertip.
    static let fingertip: CGFloat = 56
    @MainActor static var fill: UIColor { UIColor(FatlineStyle.action).withAlphaComponent(0.32) }
    /// Ringed in white, so it shows on any screen.
    static let ring: UIColor = .white
    static let ringWidth: CGFloat = 2
    /// It lands from a little larger, as a finger presses in.
    static let pressScale: CGFloat = 0.86
}

private struct WalkthroughTarget: ViewModifier {
    let name: String
    var action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if WalkthroughDemo.isOn {
            content
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WalkthroughDemo.targets[name] = $0 }
                .onAppear { if let action { WalkthroughDemo.actions[name] = action } }
        } else {
            content
        }
    }
}

/// The demo's tools. The app's shot script makes one, calls `begin()`, then taps, pauses and marks
/// its way through the storyboard, and ends with `finish()`.
///
/// Marks name where the video's edit changes: a caption, a zoom, a shake's wiggle, a sped-up
/// stretch. `begin()` marks "sync"; mark "start" where the video should start and "end" where the
/// end card should take over.
@MainActor
final class WalkthroughDemo {
    /// Launched with `-FatlineWalkthrough YES`.
    nonisolated static let isOn = UserDefaults.standard.bool(forKey: "FatlineWalkthrough")
    /// Frames, in the window, of the views marked with `demoTarget(_:)`.
    static var targets: [String: CGRect] = [:]
    /// What a tap on each does, for the ones marked with `demoTarget(_:perform:)`.
    static var actions: [String: () -> Void] = [:]

    static func target(_ name: String) -> CGRect? { targets[name] }

    private var start = Date.now
    private var marks: [String: Double] = [:]
    private var fingertips: FingertipWindow?

    init() {}

    // MARK: Start and finish

    /// Waits for the app to settle and its window to be key, puts up the fingertip window, starts the
    /// clock and flashes the screen magenta for the sync. False if no window turned up.
    func begin(settle: Double = 1.5) async -> Bool {
        try? FileManager.default.removeItem(at: Self.marksFile)
        await pause(settle)
        var window = Self.keyWindow
        for _ in 0..<50 where window == nil {
            await pause(0.1)
            window = Self.keyWindow
        }
        guard let scene = window?.windowScene else { return false }
        fingertips = FingertipWindow(windowScene: scene)
        start = .now
        mark("sync")
        await fingertips?.flash()
        // The video starts after the flash.
        await pause(0.5)
        return true
    }

    func mark(_ name: String) {
        marks[name] = Date.now.timeIntervalSince(start)
    }

    func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds), tolerance: .zero)
    }

    /// Waits until `seconds` after the mark `name`, so a storyboard's times hold even when the
    /// main actor ran late, as it does while a heavy screen redraws every frame.
    func pause(_ seconds: Double, after name: String) async {
        guard let mark = marks[name] else { return await pause(seconds) }
        let left = mark + seconds - Date.now.timeIntervalSince(start)
        if left > 0 { await pause(left) }
    }

    /// Waits until `seconds` after the mark `other`, and marks `name` at exactly that time, even
    /// if the main actor was too busy to get here on time.
    func mark(_ name: String, _ seconds: Double, after other: String) async {
        guard let from = marks[other] else { return mark(name) }
        await pause(seconds, after: other)
        marks[name] = from + seconds
    }

    /// Writes the marks, which the recording script waits for, and takes the fingertips down.
    func finish() {
        struct File: Encodable {
            let start: Double
            let marks: [String: Double]
        }
        let file = File(start: start.timeIntervalSince1970, marks: marks)
        if let data = try? JSONEncoder().encode(file) {
            try? data.write(to: Self.marksFile, options: .atomic)
        }
        fingertips?.isHidden = true
        fingertips = nil
    }

    /// The app's tmp/demo-marks.json, where the recording script looks.
    static var marksFile: URL {
        FileManager.default.temporaryDirectory.appending(path: "demo-marks.json")
    }

    // MARK: Touches

    /// The fingertip lands, `action` does what the tap would, the fingertip lifts. With no point, just
    /// the action.
    func tap(at point: CGPoint?, action: () -> Void) async {
        guard let point, let fingertips else { return action() }
        let dot = fingertips.dot(at: point)
        await fingertips.press(dot)
        action()
        Task { await fingertips.lift(dot) }
    }

    /// A tap on a view marked with `demoTarget(name)`.
    func tap(target name: String, action: () -> Void) async {
        await tap(at: Self.target(name)?.center, action: action)
    }

    /// A tap on a view marked with `demoTarget(name, perform:)`, which does what that view's tap does.
    func tap(_ name: String) async {
        let action = Self.actions[name]
        if action == nil { print("Walkthrough: nothing marked \(name)") }
        await tap(target: name) { action?() }
    }

    /// The menu of a toolbar `Menu` opened, as a tap on it would, under a fingertip. A bar button
    /// carries no label or identifier in UIKit unless accessibility is on, so it's found by its
    /// label's SF Symbol (`systemImage`). False if no such button or menu turned up.
    @discardableResult
    func openMenu(symbol: String) async -> Bool {
        guard let control = Self.views(of: UIControl.self).first(where: { control in
            Self.contextMenu(of: control) != nil && Self.views(of: UIImageView.self, in: control).contains {
                $0.image.map { "\($0)".contains("system: \(symbol))") } ?? false
            }
        }), let window = control.window, let interaction = Self.contextMenu(of: control) else {
            print("Walkthrough: no menu button showing \(symbol)")
            return false
        }
        await tap(at: control.convert(control.bounds, to: window).center) {
            if Self.present(interaction, at: control.convert(control.bounds, to: interaction.view).center) {
                menu = interaction
            } else {
                print("Walkthrough: couldn't open the menu showing \(symbol)")
            }
        }
        return menu != nil
    }

    private static func contextMenu(of view: UIView) -> UIContextMenuInteraction? {
        view.interactions.lazy.compactMap { $0 as? UIContextMenuInteraction }.first
    }

    /// A tap on the open menu's item titled `title`; the menu closes and `action` does what the item
    /// would. With no such item showing, just the action.
    func tapMenuItem(_ title: String, action: @escaping () -> Void) async {
        let label = Self.views(of: UILabel.self).first { $0.text == title }
        let point = label.flatMap { label in label.window.map { label.convert(label.bounds, to: $0).center } }
        if point == nil { print("Walkthrough: no menu item \(title)") }
        await tap(at: point) {
            menu?.dismissMenu()
            menu = nil
        }
        await pause(0.3)  // the menu folds away, as it does before an item's action runs
        action()
    }

    /// The menu `openMenu(symbol:)` opened, to close when an item is tapped.
    private var menu: UIContextMenuInteraction?

    /// UIKit has no public call that opens a menu from code; this is the one UIButton's own tap uses.
    /// Debug builds only.
    private static func present(_ interaction: UIContextMenuInteraction, at point: CGPoint) -> Bool {
        let selector = NSSelectorFromString("_presentMenuAtLocation:")
        guard let method = class_getInstanceMethod(type(of: interaction), selector) else { return false }
        typealias Present = @convention(c) (AnyObject, Selector, CGPoint) -> Void
        unsafeBitCast(method_getImplementation(method), to: Present.self)(interaction, selector, point)
        return true
    }

    /// A finger dragged from one point to another while `action` runs: a swipe, a scroll.
    func drag(from: CGPoint, to: CGPoint, duration: Double = 0.3, action: () -> Void) async {
        guard let fingertips else { return action() }
        let dot = fingertips.dot(at: from)
        await fingertips.press(dot)
        action()
        await playAnimation(duration) { dot.center = to }
        Task { await fingertips.lift(dot) }
    }

    // MARK: Finding views

    static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow }
    }

    /// The topmost presented controller's view: a sheet, when one is up.
    static var presentedView: UIView? {
        var controller = keyWindow?.rootViewController?.presentedViewController
        while let next = controller?.presentedViewController { controller = next }
        return controller?.view
    }

    /// Every visible view of a type under `root`, or in every window but the fingertips'.
    static func views<T: UIView>(of type: T.Type, in root: UIView? = nil) -> [T] {
        let roots: [UIView] = root.map { [$0] } ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows).filter { !($0 is FingertipWindow) }
        var found: [T] = []
        var stack = roots
        while let view = stack.popLast() {
            if let match = view as? T, match.window != nil, !match.isHidden { found.append(match) }
            stack.append(contentsOf: view.subviews)
        }
        return found
    }

}

/// The demo's fingertips, in a window above everything (sheets and alerts included) that never takes
/// a touch.
private final class FingertipWindow: UIWindow {
    override init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        windowLevel = .alert + 2
        isUserInteractionEnabled = false
        backgroundColor = .clear
        rootViewController = ClearController()
        isHidden = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    func dot(at point: CGPoint) -> UIView {
        let side = WalkthroughStyle.fingertip
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        dot.center = point
        dot.layer.cornerRadius = side / 2
        dot.backgroundColor = WalkthroughStyle.fill
        dot.layer.borderColor = WalkthroughStyle.ring.cgColor
        dot.layer.borderWidth = WalkthroughStyle.ringWidth
        dot.alpha = 0
        dot.transform = CGAffineTransform(scaleX: 1 / WalkthroughStyle.pressScale, y: 1 / WalkthroughStyle.pressScale)
        rootViewController?.view.addSubview(dot)
        return dot
    }

    /// The whole screen magenta for a moment: the sync mark compose.swift looks for.
    func flash() async {
        guard let view = rootViewController?.view else { return }
        let cover = UIView(frame: view.bounds)
        cover.backgroundColor = UIColor(red: 1, green: 0, blue: 1, alpha: 1)
        view.addSubview(cover)
        try? await Task.sleep(for: .milliseconds(300))
        cover.removeFromSuperview()
    }

    /// Down: in from a little larger, held a moment as a finger is.
    func press(_ dot: UIView) async {
        await playAnimation(0.12) {
            dot.alpha = 1
            dot.transform = .identity
        }
        try? await Task.sleep(for: .milliseconds(180))
    }

    func lift(_ dot: UIView) async {
        await playAnimation(0.25) {
            dot.alpha = 0
            dot.transform = CGAffineTransform(scaleX: 1 / WalkthroughStyle.pressScale, y: 1 / WalkthroughStyle.pressScale)
        }
        dot.removeFromSuperview()
    }
}

private final class ClearController: UIViewController {
    override func loadView() {
        view = UIView()
        view.backgroundColor = .clear
    }
}

/// A UIKit animation, waited out. `await UIView.animate(withDuration:)` quietly picks the overload
/// that doesn't wait; and a free function named `animate` is shadowed inside UIView subclasses.
@MainActor
private func playAnimation(_ seconds: Double, _ changes: @escaping () -> Void) async {
    UIView.animate(withDuration: seconds, animations: changes)
    try? await Task.sleep(for: .seconds(seconds))
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif
