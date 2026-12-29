import Observation

/// What's typed in a reply field, held apart from the screen around it. Kept in the screen's `@State` as a
/// reference, so the screen can keep it while the field comes and goes, yet only views that read `text`
/// redraw on a keystroke: the field. The screen reads `isEmpty` and `isFeedback`, which change on a few
/// keystrokes, not every one. Otherwise each character would redraw a whole post's screen (its conversation
/// compared reply by reply) or story.
@MainActor @Observable
final class ReplyText {
    var text = "" {
        didSet {
            // Written only when they change, so a screen reading them isn't told of every keystroke.
            let empty = text.isEmpty
            if isEmpty != empty { isEmpty = empty }
            let feedback = MentionSuggestions.isFeedback(text)
            if isFeedback != feedback { isFeedback = feedback }
        }
    }
    private(set) var isEmpty = true
    /// Starts with @feedback, so a post's screen offers to attach itself (`ScreenDrawing`).
    private(set) var isFeedback = false

    init(_ text: String = "") {
        self.text = text
        isEmpty = text.isEmpty
        isFeedback = MentionSuggestions.isFeedback(text)
    }
}
