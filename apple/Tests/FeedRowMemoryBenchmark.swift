import os
import SwiftUI
import UIKit
import XCTest
@testable import Fatline

/// Does a feed row's picture, kept in the row's `@State` as `CastPicture`, `QuotePicture` and `CastAvatar`
/// keep theirs (`loaded`), stay in memory once the row has scrolled far off in the feed's
/// `ScrollView { LazyVStack }`? If it does, the `NSCache` can't free it, and `.onDisappear { loaded = nil }`
/// would be worth a reload on scrolling back.
///
/// It scrolls 60 rows of 400 points past, each holding its own picture in `@State` from its `.task`, the
/// way the feed's do, and counts the pictures still held, then the same with `.onDisappear` letting go.
/// Skipped unless you run it with
/// `TEST_RUNNER_FATLINE_BENCH=1 xcodebuild test … -only-testing:iPhoneTests/FeedRowMemoryBenchmark`.
@MainActor
final class FeedRowMemoryBenchmark: XCTestCase {
    /// A row's picture, counted while it lives.
    final class Held: Sendable {
        /// By run: pictures made, and those still alive.
        private static let counts = OSAllocatedUnfairLock(initialState: [Int: (made: Int, alive: Int)]())
        static func count(_ run: Int) -> (made: Int, alive: Int) { counts.withLock { $0[run] ?? (0, 0) } }
        let image: CGImage
        let run: Int
        init(_ image: CGImage, run: Int) {
            self.image = image
            self.run = run
            Self.counts.withLock { $0[run, default: (0, 0)].made += 1; $0[run, default: (0, 0)].alive += 1 }
        }
        deinit { let run = run; Self.counts.withLock { $0[run, default: (0, 0)].alive -= 1 } }
    }

    struct Row: View {
        let index: Int
        let lets: Bool
        let run: Int
        let height: CGFloat
        @State private var held: Held?

        var body: some View {
            Color.gray
                .frame(height: height)
                .overlay { Text(verbatim: "\(index) \(held == nil ? "" : "held")") }
                .task { if held == nil { held = Held(FeedRowMemoryBenchmark.picture(index), run: run) } }
                .onDisappear { if lets { held = nil } }
        }
    }

    /// A feed picture as the row decodes it: 1,083 by 812 pixels, a 361-point-wide box at 3x.
    static let width = 1083, height = 812
    static func picture(_ index: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: CGFloat(index % 7) / 7, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    private func scrollPast(rows: Int, lets: Bool, run: Int, height: CGFloat = 400) async throws -> (made: Int, alive: Int, shown: Int) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let host = UIHostingController(rootView: ScrollView {
            LazyVStack(spacing: 0) { ForEach(0..<rows, id: \.self) { Row(index: $0, lets: lets, run: run, height: height) } }
        })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(200))
        let scroll = try XCTUnwrap(Self.scrollView(in: host.view))
        var offset: CGFloat = 0
        let end = CGFloat(rows) * height - window.frame.height
        while offset < end {
            // A steady scroll, 100 points a step, each row on screen for several steps.
            offset = min(offset + 100, end)
            scroll.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            try await Task.sleep(for: .milliseconds(32))
        }
        try await Task.sleep(for: .milliseconds(300))
        let shown = Int((window.frame.height / height).rounded(.up)) + 1
        let count = Held.count(run)
        return (count.made, count.alive, shown)
    }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews { if let found = scrollView(in: child) { return found } }
        return nil
    }

    func testRowsScrolledFarOffKeepTheirPictures() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FATLINE_BENCH"] == "1", "a benchmark, run on purpose")
        let rows = 60
        let megabytes = Double(Self.width * Self.height * 4) / 1_000_000
        let kept = try await scrollPast(rows: rows, lets: false, run: 1)
        try await Task.sleep(for: .milliseconds(300))
        let letting = try await scrollPast(rows: rows, lets: true, run: 2)
        try await Task.sleep(for: .milliseconds(300))
        let short = try await scrollPast(rows: rows, lets: false, run: 3, height: 200)
        let line = String(format: "%d rows of 400 points scrolled past (%d pictures loaded), about %d on screen at the end. Still held: %d as the feed is (%.0f MB at %.1f MB each); %d with .onDisappear letting go (%.0f MB, of %d loaded). Rows of 200 points: %d held, about %d on screen.",
                          rows, kept.made, kept.shown, kept.alive, Double(kept.alive) * megabytes, megabytes,
                          letting.alive, Double(letting.alive) * megabytes, letting.made, short.alive, short.shown)
        print("N1: " + line)
        let attachment = XCTAttachment(string: line)
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
