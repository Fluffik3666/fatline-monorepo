import SwiftUI
import UIKit
import XCTest
@testable import Fatline

/// Activity's pinned update row: rendered at the narrowest and the Pro's width, light and dark, over the rows
/// it sits above. The red count takes the glyph's place without changing the row's height.
@MainActor
final class BuildsBehindRowTests: XCTestCase {
    private let link = URL(string: "https://testflight.apple.com/join/SnTSSbrE")!

    private func behind(_ count: Int) -> BuildsBehind {
        BuildsBehind(newest: BuildFeed(build: 66, link: link), current: 66 - count, since: .now.addingTimeInterval(-2 * 86_400))
    }

    /// The same words with the sparkles glyph, as any Activity row of one sentence and one line.
    private func plainRow(_ count: Int) -> some View {
        NetworkActivityRow(glyph: "sparkles", people: [],
                           sentence: Text(verbatim: "You’re \(count) builds behind").font(FatlineStyle.bodyStrong),
                           namesSomeone: false, date: .now.addingTimeInterval(-2 * 86_400),
                           line: "Build 66 is out. You’re on \(66 - count).", picture: nil, trailingGlyph: "arrow.up.right")
    }

    private func height(_ view: some View, width: CGFloat) throws -> CGFloat {
        let renderer = ImageRenderer(content: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        return try XCTUnwrap(renderer.uiImage).size.height
    }

    func testTheCountKeepsTheRowsHeight() throws {
        for width in [320.0, 402.0] {
            for count in [2, 12, 120] {
                XCTAssertEqual(try height(BuildsBehindRow(behind: behind(count)), width: width),
                               try height(plainRow(count), width: width), accuracy: 0.5, "\(count) behind at \(width)")
            }
        }
    }

    func testRendersForTheMockup() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("builds-behind")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        print("BuildsBehindRow PNGs: \(folder.path)")
        for width in [320.0, 402.0] {
            for (scheme, name) in [(ColorScheme.light, "light"), (.dark, "dark")] {
                for count in [3, 12] {
                    let view = VStack(spacing: 0) {
                        CastDivider()
                        BuildsBehindRow(behind: behind(count))
                        CastDivider()
                        SectionLabel(text: "New")
                        NetworkActivityRow(glyph: "arrowshape.turn.up.left.fill", people: [], subject: "marco",
                                           sentence: Text(verbatim: " replied").font(FatlineStyle.body),
                                           date: .now.addingTimeInterval(-3 * 3600), line: "Count me in. I’ll bring the good chips.",
                                           lineIsTheirs: true, picture: nil)
                    }
                    .frame(width: width)
                    .foregroundStyle(FatlineStyle.ink)
                    .background(FatlineStyle.paper)
                    .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 3
                    let data = try XCTUnwrap(renderer.uiImage?.pngData())
                    try data.write(to: folder.appendingPathComponent("behind-\(count)-\(Int(width))-\(name).png"))
                }
            }
        }
    }
}
