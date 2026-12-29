import SwiftUI

/// Activity's row from two builds behind, pinned above New until this iPhone runs the newest build: the red
/// count where a row's glyph goes, "You’re 3 builds behind" and how long the newest has been out, and the
/// builds in gray. The list makes it open TestFlight, so an arrow out sits at the trailing edge.
struct BuildsBehindRow: View {
    let behind: BuildsBehind

    var body: some View {
        NetworkActivityRow(glyph: "arrow.down.app", count: behind.count, people: [],
                           sentence: Text(verbatim: "You’re \(behind.count) builds behind").font(FatlineStyle.bodyStrong),
                           namesSomeone: false, date: behind.since,
                           line: "Build \(behind.newest.build) is out. You’re on \(behind.current).", picture: nil,
                           trailingGlyph: "arrow.up.right")
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("activity-builds-behind")
    }
}
