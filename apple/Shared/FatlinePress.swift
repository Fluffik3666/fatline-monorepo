import SwiftUI

// How what you tap answers your finger. Glass controls keep the system's own press.

/// A plain button that shrinks while held: an icon and its count to 90%, a story ring to 95%. In fast,
/// out a little slower, both ease-out. Nothing dims.
struct FatlinePress: ButtonStyle {
    var scale = FatlineStyle.pressScale

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(configuration.isPressed ? FatlineStyle.pressIn : FatlineStyle.pressOut, value: configuration.isPressed)
    }
}

/// A row that opens on tap. Held past a beat it tints `quiet`, as a system list's row highlights, and the
/// tint fades as the finger lifts: a quick tap shows none, nor does a scroll that starts on the row. A
/// button inside the row takes the touch, so pressing it leaves the row as it is. The tint goes behind
/// the row, and to `\.fatlineRowTint` for a row that paints its own paper (`FatlineRowPaper`), or to
/// `tint` for one that shows it through its own highlighted look (NetworkPostRow).
struct FatlineRowPress: ButtonStyle {
    var tint: Binding<Bool>? = nil

    func makeBody(configuration: Configuration) -> some View {
        FatlineRowPressBody(label: configuration.label, pressed: configuration.isPressed, tint: tint)
    }
}

private struct FatlineRowPressBody<Label: View>: View {
    let label: Label
    let pressed: Bool
    let tint: Binding<Bool>?

    @State private var own = false
    @Environment(\.fatlineRowLit) private var lit

    private var tinted: Bool { (tint?.wrappedValue ?? own) || lit }

    var body: some View {
        label
            .environment(\.fatlineRowTint, tinted)
            .background(tinted ? FatlineStyle.quiet : .clear, ignoresSafeAreaEdges: .vertical)
            // A new press cancels the last one's wait, and a lift cancels this one's.
            .task(id: pressed) {
                guard pressed else {
                    if tinted { withAnimation(FatlineStyle.rowTintOut) { set(false) } }
                    return
                }
                try? await Task.sleep(for: FatlineStyle.rowTintDelay)
                if !Task.isCancelled { set(true) }
            }
    }

    private func set(_ on: Bool) {
        if let tint { tint.wrappedValue = on } else { own = on }
    }
}

extension EnvironmentValues {
    /// Whether the row this is in is held and tinted (`FatlineRowPress`).
    @Entry var fatlineRowTint = false
    /// Whether the row this is in stays tinted because what it opens is showing beside it: a feed's post
    /// open in iPhone Duo's split, as Mail lights the message it shows.
    @Entry var fatlineRowLit = false
}

/// Paper, or `quiet` while the row it's in is tinted: behind a row that paints its own background, and
/// the ring around a face, so the ring stays the row's colour.
struct FatlineRowPaper: View {
    @Environment(\.fatlineRowTint) private var tinted

    var body: some View { tinted ? FatlineStyle.quiet : FatlineStyle.paper }
}

extension View {
    /// Opens on tap, with a row's press (`FatlineRowPress`); with no action, the view as it is. Buttons
    /// inside keep the plain style unless they set their own.
    @ViewBuilder func fatlineRowButton(_ action: (() -> Void)?, tint: Binding<Bool>? = nil) -> some View {
        if let action {
            Button(action: action) { buttonStyle(.plain) }
                .buttonStyle(FatlineRowPress(tint: tint))
        } else {
            self
        }
    }
}

/// Reply or Like under a post: its icon and count in a fixed slot, so the heart stays put, a 44-point
/// target. It shrinks while held (`FatlinePress`). The count rolls to its new number, and a like
/// bounces the heart once as it fills; an unlike only rolls the count down.
struct FatlineActionSlot: View {
    let symbol: String
    let count: Int
    let color: Color
    var glyph = FatlineStyle.actionGlyph
    /// Room before the icon, inside the target, so the icon starts on the text column.
    var inset: CGFloat = 0
    /// Like's: whether it's liked now, so a tap that likes bounces the heart, and one that unlikes doesn't.
    var on: Bool? = nil
    let action: () -> Void

    /// Likes so far, from this slot's taps: each bounces the heart once. Not the network's answer, so a
    /// refresh that finds it liked elsewhere doesn't.
    @State private var bounces = 0

    var body: some View {
        Button {
            if on == false { bounces += 1 }
            action()
        } label: {
            HStack(spacing: FatlineStyle.actionIconGap) {
                Image(systemName: symbol)
                    .font(glyph)
                    .foregroundStyle(color)
                    // The heart fills at once, then bounces. Under the press's release it cross-faded for a
                    // quarter second, and the bounce waited for it.
                    .transaction(value: symbol) { $0.animation = nil }
                    .symbolEffect(.bounce.up, options: .nonRepeating, value: bounces)
                // Always there, empty at zero, so 0 to 1 rolls in rather than appearing.
                Text(count > 0 ? "\(count)" : "" as LocalizedStringKey)
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(count)))
                    .animation(FatlineStyle.countRoll, value: count)
            }
            .padding(.leading, inset)
            .frame(minWidth: FatlineStyle.actionSlotWidth, minHeight: FatlineStyle.buttonHitHeight, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(FatlinePress())
    }
}
