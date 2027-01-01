import SwiftUI

// iPhone Duo puts the status bar, toolbars and the tab bar in a vertical bar on the trailing edge when
// it's closed, and open in landscape. `toolbarVerticalEdge` says which edge
// it's on, or nil where the bars are horizontal, which is every other iPhone. It's iOS 27.1's, and the
// app runs on iOS 26.2 and builds with Xcode 26 (`compiler(>=6.4)` is Xcode 27), so these read it where it
// exists and say nil where it doesn't.

/// Hands its content the edge the system's vertical bar is on, or nil where the bars are horizontal.
struct VerticalBarReader<Content: View>: View {
    @ViewBuilder let content: (HorizontalEdge?) -> Content

    var body: some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            Reading(content: content)
        } else {
            content(nil)
        }
        #else
        content(nil)
        #endif
    }

    #if compiler(>=6.4)
    @available(iOS 27.1, *)
    private struct Reading: View {
        @Environment(\.toolbarVerticalEdge) private var edge
        let content: (HorizontalEdge?) -> Content

        var body: some View { content(edge) }
    }
    #endif
}

extension View {
    /// Calls `action` with the vertical bar's edge now and whenever it changes, as the device closes and opens.
    func onVerticalBarChange(_ action: @escaping (HorizontalEdge?) -> Void) -> some View {
        VerticalBarReader { edge in
            onChange(of: edge, initial: true) { action(edge) }
        }
    }
}

/// A bar button's label: its title in a horizontal bar, as Post has always read, and its symbol in the
/// vertical bar, which only takes items with one (Post under Close, closed).
struct BarLabel: View {
    let title: String
    let systemImage: String

    var body: some View {
        VerticalBarReader { edge in
            if edge == nil {
                // A title-only Label can keep its disabled ink after typing enables
                // the toolbar button. Use the original text label on horizontal bars.
                Text(title)
            } else {
                Label(title, systemImage: systemImage).labelStyle(.iconOnly)
            }
        }
    }
}
