import SwiftUI
import UIKit

extension Color {
    init(platform color: UIColor) { self.init(uiColor: color) }
}

enum FatlineStyle {
    // Linear's palette: a near-black and a white paper, cool gray ink, and one indigo. Indigo is for primary
    // actions, selection and unread only; the web app uses the same values.
    static let paper = adaptive(light: 0xFFFFFF, dark: 0x08090A)
    static let ink = adaptive(light: 0x1B1C1E, dark: 0xF7F8F8)
    static let secondary = adaptive(light: 0x5E6068, dark: 0x9CA0A8)
    /// Reply and Like and their counts: a step quieter than `secondary`. Dark 5.0:1 on paper and 4.6:1 on
    /// `quiet`; light 5.0:1 on paper and 4.6:1 on `quiet` (the spec's #6F717A was 4.46:1 on `quiet`, so it is
    /// nudged to #6D6F78).
    static let tertiary = adaptive(light: 0x6D6F78, dark: 0x7C8088)
    /// Fills: the primary button, a selected tab, a story ring, an unread dot. White on it is 4.7:1. As text it
    /// is 4.2:1 on dark paper, so text uses `accentText`.
    static let action = adaptive(light: 0x5E6AD2, dark: 0x5E6AD2)
    static let actionInk = adaptive(light: 0xFFFFFF, dark: 0xFFFFFF)
    /// An @mention in a post: indigo as text. 6.3:1 on paper in light, 7.3:1 in dark.
    static let mention = adaptive(light: 0x4B56B8, dark: 0x8C96F0)
    /// Indigo where it is words, such as a link, Show more or a reply count: `mention`'s values, so it keeps
    /// 4.5:1 on paper and on `quiet` in both appearances, where `action` does not.
    static let accentText = mention
    static let quiet = adaptive(light: 0xF4F5F8, dark: 0x141516)
    static let line = adaptive(light: 0xE9E8EA, dark: 0x1F2023)
    static let outline = adaptive(light: 0xD4D5D9, dark: 0x2E2F34)
    static let danger = Color(uiColor: .systemRed)

    /// A hairline just inside every avatar, so a white picture doesn't melt into the paper.
    /// Ink at low alpha, so it darkens a light picture's edge and lightens a dark one's in dark mode:
    /// 18% in light, where 10% leaves a white picture's edge nearly gone, and 10% in dark.
    static let avatarRing = adaptiveInk(light: 0.18, dark: 0.1)
    /// Feedback's speech bubble, as a share of its circle: about 18 pt wide in a 40 pt face, which SF
    /// Symbols' text.bubble matches at 0.42 of the face.
    static let feedbackGlyphShare: CGFloat = 0.42
    /// A generated picture's letter (`GeneratedPicture`): a warm white that the server's test vectors pin, on its gradient in light and dark alike.
    static let pictureInk = Color(.sRGB, red: 253 / 255, green: 251 / 255, blue: 247 / 255)

    enum Weight: String {
        case regular = "Regular"
        case semibold = "SemiBold"
    }

    // Type scale: 34, 24, 16, 15, and 13 only. The titles at the top of Home, Activity, and Settings are
    // the system's large titles, in the system font.
    static let bodySize: CGFloat = 16
    /// Posts: a feed's rows, an opened post, and a quoted one, names and times too. Inter at 15 sets as wide
    /// as X's 16, with the same x-height, so a post wraps where it would on X. Everything else stays at
    /// `bodySize`.
    static let postSize: CGFloat = 15
    static let post = font(postSize)
    static let postStrong = font(postSize, .semibold)
    static let display = font(34, .semibold, relativeTo: .largeTitle)
    static let screenTitle = font(24, .semibold, relativeTo: .title2)
    static let body = font(bodySize)
    static let bodyStrong = font(bodySize, .semibold)
    static let meta = font(13, relativeTo: .footnote)
    static let metaStrong = font(13, .semibold, relativeTo: .footnote)
    static let bodyLineSpacing: CGFloat = 2
    /// The glyph at the start of a row in Settings, in the avatar's column.
    static let rowGlyph = Font.system(size: 20, weight: .regular)

    static let avatarSize: CGFloat = 44
    /// The same in every row, so the text column stays one keyline: 68, where X's is 65.
    static let avatarGap: CGFloat = 8
    static let avatarTopInset: CGFloat = 4 // Puts the avatar's top just above the username's letters.
    static let rowPadding: CGFloat = 10
    /// Above a post's name in a feed or under a post: 8, so the avatar's top sits 12 under the rule above, as
    /// on X. An opened post keeps `rowPadding`.
    static let postTop: CGFloat = 8
    static let headerHeight: CGFloat = 44
    static let compactButtonHeight: CGFloat = 32
    static let profileTabIndicator: CGFloat = 3
    static let regularButtonHeight: CGFloat = 44
    static let buttonHitHeight: CGFloat = 44
    static let outlineButtonHeight: CGFloat = 44
    static let columnMaxWidth: CGFloat = .infinity
    static let screenGutter: CGFloat = 16
    static let screenTop: CGFloat = 12
    static let screenBottom: CGFloat = 12
    /// The network's mark inside the round glass button at the leading edge of a feed's top bar:
    /// 8 in from the system's 44-point button on each side.
    static let toolbarMark: CGFloat = 28
    /// The system's tab bar as measured in Photos on iOS 27: 62 tall, 21 in from the screen's sides and
    /// bottom. Compose matches it at the bottom right, so the two share a height and a bottom edge.
    static let tabBarHeight: CGFloat = 62 // layout-ok: the system's tab bar, which the app doesn't set
    static let tabBarInset: CGFloat = 21 // layout-ok: the system's tab bar inset, which the app doesn't set
    static let composeGlyph = Font.system(size: 20, weight: .medium)
    /// A 20-point glyph's box in a 62 glass control. A capsule keeps it this far in from its end, right
    /// where it sits centered in the 62 circle, as your story's eye sits where Like's heart does.
    static let glassGlyphBox: CGFloat = 24
    static let glassGlyphInset = (tabBarHeight - glassGlyphBox) / 2
    /// The badge on an Activity row's avatar, and how far it hangs past the avatar's corner.
    static let badgeSize: CGFloat = 20
    static let badgeOverhang: CGFloat = 4
    static let badgeGlyph = Font.system(size: 10, weight: .bold)
    /// Activity's pinned update row: the red count of builds behind, where a row's glyph goes. A capsule this
    /// tall, 13 semibold, 8 in from its ends.
    static let countSize: CGFloat = 24
    /// The drawer and tabs: what of the screen stays showing beside the open drawer, which closes it.
    static let drawerSliver: CGFloat = 44
    /// The screen's corners while it slides beside the drawer: the iPhone 17 Pro's display.
    static let drawerScreenCorner: CGFloat = 55 // layout-ok: the display's own corner, drawn on the sliding screen
    /// A drawer row: a network, or one of More's. Plain text.
    static let drawerRowHeight: CGFloat = 44
    /// The network's mark heading the drawer, beside its name in `screenTitle`.
    static let drawerMark: CGFloat = 32
    /// The drawer's leading column, as wide as its mark: the mark, Saved's glyph and the members' pictures
    /// share it, so every name in the drawer starts on one line.
    static let drawerColumn: CGFloat = drawerMark
    /// The tab row: icons only, a pill around the one you're on, 22 apart (86 between centers).
    static let drawerTabWidth: CGFloat = 64
    static let drawerTabHeight: CGFloat = 40
    static let drawerTabGap: CGFloat = 22 // layout-ok: 86 between the tabs' centers
    static let drawerTabGlyph = Font.system(size: 20, weight: .regular)
    /// The tab row's height above the home bar: the system tab bar's 62 and 21, less the home bar's 34, so the
    /// row's top is where the system bar's was. The drawer's floating controls share this row and its center line.
    static let drawerTabRow: CGFloat = 49 // layout-ok: tabBarHeight + tabBarInset - the home bar's 34
    /// The paper behind the tab row: solid from `groupGap` above the pills, which sit (`drawerTabRow` -
    /// `drawerTabHeight`) / 2 inside the row, and fading out over `drawerFade` above that.
    static let drawerFadeSolid: CGFloat = groupGap - (drawerTabRow - drawerTabHeight) / 2
    static let drawerFade: CGFloat = 68 // layout-ok: the fade, eased over this height
    /// A tab's cell, center to center. A touch anywhere in it is that tab's.
    static let drawerTabStep: CGFloat = drawerTabWidth + drawerTabGap
    /// The pill lifted into glass under a finger, grown a little as the system's selectors do.
    static let drawerTabLiftWidth: CGFloat = 76
    static let drawerTabLiftHeight: CGFloat = 48
    /// How far a finger moves across the tabs before the pill follows it, rather than waiting for a tap.
    static let drawerTabSlop: CGFloat = 8
    /// New post, floating over Home: 56, for a screen's main floating action, 16 above the tab pill's top on
    /// the gutter.
    static let drawerNewPost: CGFloat = 56 // layout-ok: the size for a screen's main floating action
    static let drawerNewPostGap: CGFloat = gutter - (drawerTabRow - drawerTabHeight) / 2
    static let drawerNewPostGlyph = Font.system(size: 24, weight: .medium)

    // Search: the system's field at the bottom, as Notes has it. Every row's words start on the text column
    // and every glyph centers on the picture column's middle, 38.
    /// A section's name over its rows (Recent, Suggested, a result count): 8 above, on a 24 line.
    static let searchHeaderHeight: CGFloat = 24
    /// Suggested's card: an inset grouped list, its corner and row.
    static let searchCardRadius: CGFloat = 10 // layout-ok: a card's corner, a step over `cardRadius` as it holds rows
    static let searchCardRow: CGFloat = 52 // layout-ok: the system's inset grouped row, as Notes' Suggested
    /// A glyph's box in the card, and the room either side that puts it on 38 and the words on the text column.
    static let searchCardGlyph: CGFloat = 20
    static let searchCardInset = avatarSize / 2 - searchCardGlyph / 2
    static let searchCardGap = textColumn - gutter - searchCardInset - searchCardGlyph
    /// A member's picture in a suggestion, centered in the 44 point picture column.
    static let searchMemberPicture: CGFloat = drawerColumn
    /// How small a toast starts as it fades in, and how long a confirmation such as Sent stays up.
    static let toastScale: CGFloat = 0.96
    static let toastSeconds = 2.5
    // Press and like. Ease-out, never ease-in; a press goes in fast and comes back a little slower.
    /// How small a pressed icon, with its count, gets (`FatlinePress`), and a pressed story ring. 90%, past
    /// the 95–98% usual for buttons, because a 20-point icon needs more to read.
    static let pressScale: CGFloat = 0.9
    static let ringPressScale: CGFloat = 0.95
    static let pressIn = Animation.easeOut(duration: 0.1)
    static let pressOut = Animation.easeOut(duration: 0.16)
    /// A held row tints only after this long, as a system list's row highlights, so a quick tap shows no
    /// tint and a scroll that starts on a row never flashes it (`FatlineRowPress`). It fades as the
    /// finger lifts. In a scroll view SwiftUI sees a press about 0.15 s after touch-down, so a held row
    /// tints about 0.25 s in; without this wait a quick tap would flash it.
    static let rowTintDelay = Duration.milliseconds(100)
    static let rowTintOut = Animation.easeOut(duration: 0.2)
    /// A count rolling to its new number, as Reply's and Like's do (`.numericText`).
    static let countRoll = Animation.easeOut(duration: 0.26)
    // Stories.
    /// Holding a story hides its bars, name and controls once the hold has lasted past a tap's touch, and
    /// they come back faster as the finger lifts.
    static let storyChromeOut = Animation.easeOut(duration: 0.2).delay(0.2)
    static let storyChromeIn = Animation.easeOut(duration: 0.15)
    /// The story's reply card coming up with the keyboard, the story dimming behind it, and going faster.
    static let storyReplyIn = Animation.smooth(duration: 0.35)
    static let storyReplyOut = Animation.easeOut(duration: 0.2)
    /// How dark the story gets under the reply card, and toward it as a drag up lifts Reply.
    static let storyReplyDim = 0.4
    /// Reply and Like falling back when a drag up stops short of the reply.
    static let storyLiftBack = Animation.spring(duration: 0.3, bounce: 0)
    // Rows opening, folding and closing (FatlineMotion.swift): springs with no bounce, nothing a finger
    // threw, under 0.3 s, and leaving faster than arriving.
    /// Replies opening in place under a reply, or folding: their container opens and the rows below move
    /// with its edge. "Show more" the same.
    static let openInPlace = Animation.spring(duration: 0.3, bounce: 0)
    /// A deleted post folding away as it fades, and the rows below closing the gap.
    static let closeGap = Animation.spring(duration: 0.24, bounce: 0)
    /// A picture from the network fading in. One already on this iPhone shows on its first frame.
    static let pictureIn = Animation.easeOut(duration: 0.2)
    /// A picture read faster than this came from this iPhone's own cache, so it shows at once too.
    static let pictureQuick = Duration.milliseconds(60)
    /// Link cards, pictures in posts, and the quoted post in Activity.
    static let cardRadius: CGFloat = 8
    // Network marks: a rounded square with the network's first letter. 9 at 40 points, as Linear's workspace icons.
    static let markRadiusRatio: CGFloat = 0.22
    /// A Reply or Like count from its icon, as X's.
    static let actionIconGap: CGFloat = 4
    /// The bar along the bottom of a sheet, such as the composer's.
    static let sheetBarHeight: CGFloat = 52
    /// Inside a sheet only as tall as what's in it, such as "Sign in on the web?": the room on every side.
    /// iOS lays such a sheet out at the screen's width and shows it at 96%, 8 in from the sides and the
    /// bottom, with bottom corners that follow the screen's. This far in, a 44-point capsule's round ends
    /// sit about where the sheet's corners curve.
    static let fittedSheetInset: CGFloat = 32
    /// Pictures in the composer are squares this size, and a link card beside one matches its height.
    static let attachmentSide: CGFloat = 140
    /// The × on an attachment: a circle this size in a 44-point target.
    static let removeButtonSize: CGFloat = 24
    /// "Attach this screen" on an @feedback post (ScreenOffer): how much of the screen shows through
    /// the paper, and its dashed edge's width.
    static let screenOfferFade: Double = 0.45
    static let screenOfferEdge: CGFloat = 1.5
    /// Post pills are at least this wide, so Posting… doesn't move them.
    static let postPillWidth: CGFloat = 72
    /// Rows in Settings and lists like Members: a 44-point target with room above and below.
    static let listRowHeight: CGFloat = 52
    /// The picture on Your profile.
    static let profilePictureSize: CGFloat = 64
    /// Two or more pictures in a post: one row this tall, which swipes sideways from the text column
    /// off the screen's edge, as on X.
    static let pictureRowHeight: CGFloat = 256
    /// A picture in that row keeps its shape between these, width over height. Past them it's cropped.
    static let pictureRowTallest: CGFloat = 3 / 4
    static let pictureRowWidest: CGFloat = 1
    /// One picture in a post shows whole at its own shape, as on X: the column's width, or narrower so
    /// it's no taller than this. The web's `--single-picture`.
    static let singlePictureHeight: CGFloat = 512
    /// The tallest that one picture's shape gets, width over height. Past it, it's cropped.
    static let singlePictureTallest: CGFloat = 1 / 2
    /// Activity, as on X: the people's pictures, overlapping a little, and your post's picture at the
    /// trailing edge.
    static let activityAvatarSize: CGFloat = 32
    /// The Lobby's bubbles: 12 round, the corner by the face 4 on a run's last bubble, and at least 48 kept
    /// clear on the far side.
    static let lobbyBubbleRadius: CGFloat = 12
    static let lobbyBubbleTail: CGFloat = 4
    static let lobbyBubbleInset: CGFloat = 48
    /// The Lobby's field, at iMessage's sizes as measured from it: Send's 38 by 28 capsule with 6 all round,
    /// so its ends and the field's are concentric, and the X beside it as tall.
    static let lobbySendWidth: CGFloat = 38 // layout-ok: iMessage's Send
    static let lobbySendHeight: CGFloat = 28
    static let lobbyFieldInset: CGFloat = 6 // layout-ok: iMessage's, round its Send
    static let lobbyFieldHeight = lobbySendHeight + 2 * lobbyFieldInset
    /// A light swipe down the Lobby's lines puts the keyboard away: this far, or a little way at a flick's speed
    /// (points a second). Both count from where the system calls it a drag, about 10 in.
    static let lobbySwipeDown: CGFloat = 12
    static let lobbyFlickDown: CGFloat = 4
    static let lobbyFlickSpeed: CGFloat = 300
    /// A swipe that puts the keyboard away from the newest line and goes no farther than this settles back on that
    /// line; a longer one scrolls up into the room.
    static let lobbySwipeScrolls: CGFloat = 120
    static let activityAvatarOverlap: CGFloat = 4
    static let activityPictureSize: CGFloat = 64
    /// 20-point glyphs: the reply card's Photo, and a toast's check.
    static let bigGlyph = Font.system(size: 20, weight: .regular)
    /// Reply, Like and Share, on every row and the opened post: one icon size everywhere, near X's 18.75.
    static let actionGlyph = Font.system(size: 18, weight: .regular)
    /// The reply card's glass. The Reply pill sits 12 in from its corner, so 28 keeps the two
    /// concentric: 28 − 12 is the pill's 16.
    static let glassCardRadius: CGFloat = 28
    /// A picture in the reply card: a small square, with the attachment's × on its corner.
    static let replyAttachmentSide: CGFloat = 64
    /// A feed stack's line, down the avatar column from one post to the next (docs/NETWORK.md, Conversations
    /// in the feed): its width, and the room it leaves above and below each avatar. Dotted through "Show
    /// more".
    static let threadLineWidth: CGFloat = 2
    static let threadLineGap: CGFloat = 4

    /// Loading placeholders for a name, a full line and a shorter last line.
    static let skeletonLineHeight: CGFloat = 14
    static let skeletonNameWidth: CGFloat = 112
    static let skeletonHandle = CGSize(width: 48, height: 11)
    static let skeletonLastLineWidth: CGFloat = 220
    /// "Show more" in a stack: a row a finger can hit.
    static let showMoreHeight: CGFloat = 44
    /// Faces in a stack's "N replies" row: their size, how far each overlaps the one before, and the paper
    /// ring that keeps them apart.
    static let faceSize: CGFloat = 20
    static let faceOverlap: CGFloat = 8
    static let faceRing: CGFloat = 2
    /// Paper under the glass of what floats over the feed with words on it (the Lobby's banner): enough that
    /// the text behind doesn't read through.
    static let glassBacking: Double = 0.9
    /// A poll's bars: each at least this high, taller as its option wraps; `itemGap` apart and inside up and
    /// down, `groupGap` inside at the sides, `cardRadius` round.
    static let pollBarHeight: CGFloat = 36
    /// A bar's count, right-aligned in at least this much, so one digit and two line up.
    static let pollCountWidth: CGFloat = 16
    /// Others' faces on a bar at most; yours goes first on the one you chose.
    static let pollFaces = 3
    /// A vote's share filling its bar, and the outline going once you've voted.
    static let pollFill = Animation.easeOut(duration: 0.26)
    static let pollOutline = Animation.easeOut(duration: 0.2)
    /// The vote count under a poll: `meta` on a line this tall.
    static let metaLineHeight: CGFloat = 20
    /// Who voted's faces, as Liked by's.
    static let voterFace: CGFloat = 32
    /// A network's welcome, Glazier's welcome pattern (glazierui.com/l/welcome/wide-cover-tint): the
    /// network's mark, each line's symbol tile and its corner, the tile to its text, the screen's sides
    /// and bottom, its top, between the mark, title, lines and button, and between the lines.
    static let welcomeMark: CGFloat = 72
    /// The mark on the app's first screen, where it stands alone.
    static let welcomeHeroMark: CGFloat = 96
    /// A network's mark in the list of ones to sign in to.
    static let choiceMark: CGFloat = 48
    /// The network's mark alone, which the app switcher shows of a network that leaves its posts out
    /// (SwitcherCover): the launch splash's mark size.
    static let switcherMark: CGFloat = 120
    /// How long it takes to fade once the app is back.
    static let switcherCoverFade = 0.2
    static let welcomeMargin: CGFloat = 32
    static let welcomeTop: CGFloat = 64
    static let welcomeSection: CGFloat = 32
    /// The first run's screens in a navigation stack, which has a bar: the welcome's top, less the bar,
    /// so a title sits where it does on the welcome, which has none.
    static let firstRunTop: CGFloat = welcomeTop - headerHeight
    /// Stories: each ring is `profilePictureSize` across, a story you haven't seen drawn this wide in
    /// `action`, with this gap to the face inside; one you've seen is a hairline in `outline`, and the face
    /// stays the same size.
    static let storyRing: CGFloat = 2
    static let storyRingGap: CGFloat = 2
    static let storyFace = profilePictureSize - 2 * (storyRing + storyRingGap)
    /// A text story's one indigo, with paper text, whatever the app's appearance. A caption sits on near-black
    /// over a picture.
    static let storyPaper = Color(platform: rgb(0x2B3070))
    static let storyText = Color(platform: rgb(0xF7F8F8))
    static let storyCaption = Color(platform: rgb(0x08090A)).opacity(0.72)

    /// A story you liked, and a liker in Seen by: pink, so it stands out on the viewer's dark glass, where
    /// the app's indigo disappears.
    static let storyLiked = Color(platform: .systemPink)
    /// A viewer's progress bars, one per story: their height and the gap between them.
    static let storyBar: CGFloat = 2
    /// The fade behind a story's header and tools over a picture, from the sheet's edge: 16 to the bar, its
    /// 44, and room for its shadow.
    static let storyFade: CGFloat = 124 // layout-ok: a fade measured from the sheet's edge, not a gap
    /// Post | Story in the composer's bar: two segments this wide in a 44-point glass capsule.
    static let modeSegmentWidth: CGFloat = 80
    /// A picture in the story composer's strip: 3:4, with a small corner and, on the one showing, a ring this
    /// wide outside it.
    static let storyThumbWidth: CGFloat = 36
    static let storyThumbHeight: CGFloat = 48
    static let storyThumbRadius: CGFloat = 8
    static let storyThumbRing: CGFloat = 2

    /// iPhone Duo open: the feed's column beside the thread, as Mail's list beside a message. The split shows
    /// where the screen is wider than tall and at least this tall, which the Duo open is (686) and an iPhone
    /// on its side (about 440) isn't.
    static let splitColumnMin: CGFloat = 320
    static let splitColumnIdeal: CGFloat = 400
    static let splitColumnMax: CGFloat = 440
    static let splitMinHeight: CGFloat = 600
    /// How long a closing Duo takes to settle on the outer screen, before a post open beside the feed goes
    /// back over it (`NetworkHome.folding`).
    static let foldSettle = Duration.milliseconds(400)

    // Grid: content runs from the gutter to the mirrored right gutter. Text in lists starts at textColumn.
    static let gutter: CGFloat = 16
    static let textColumn = gutter + avatarSize + avatarGap
    /// A toast, and the composer's first-post tip, which shares its look: the corner, the room inside,
    /// and the glyph, whose gap puts the text on the text column when the card sits on the gutter.
    static let toastRadius: CGFloat = 8
    static let toastPadding: CGFloat = 12
    static let toastGlyph: CGFloat = 20
    static let toastGlyphGap = textColumn - gutter - toastPadding - toastGlyph

    // Inside a post: name to text, and text to whatever is under it.
    static let castGap: CGFloat = 4
    // Reply and like. Each has a slot of its own width, so the heart stays put with a count or without.
    static let actionSlotWidth: CGFloat = 64
    /// The row Reply and Like take under a row's text: their 44-point targets overlap the rows around by 2,
    /// and the icons center 20 under the text and 20 over the rule.
    static let actionRowHeight: CGFloat = 40
    // Gaps in rows of controls and between a field and the controls under it.
    static let itemGap: CGFloat = 8
    static let groupGap: CGFloat = 12
    /// Above a label that starts another group on the same screen, such as Your networks.
    static let sectionGap: CGFloat = 24
    static let fieldInset: CGFloat = 14
    static let fieldRadius: CGFloat = 8
    static let markLetterRatio: CGFloat = 0.55
    /// The unread dot on a mark or the Activity button, with a paper ring so it reads on anything.
    static let unreadDot: CGFloat = 7
    static let unreadRing: CGFloat = 2
    /// A quoted post in a network: the author's picture on the name's line, the text cut at six lines, and
    /// its first picture to the card's edges at 16:9.
    static let quoteAvatarSize: CGFloat = 20
    static let quoteLines = 6
    static let quotePictureRatio: CGFloat = 16 / 9
    /// A link's card: a picture at least `linkWideShape` times wider than tall and `linkWidePixels` wide goes
    /// across the top of the card at Open Graph's 1200 × 630, cropped to fill. As `WIDE_SHAPE` and
    /// `WIDE_PIXELS` in the web app.
    static let linkPictureRatio: CGFloat = 1200 / 630
    static let linkWideShape: CGFloat = 1.5
    static let linkWidePixels = 400
    /// The bar in a hidden name's place, in a screenshot of a network that leaves names out
    /// (ScreenshotHiding), centered on the name's line.
    static let hiddenNameHeight: CGFloat = 16
    /// The eye in a hidden picture's place, as a share of the picture's circle.
    static let hiddenPictureGlyphShare: CGFloat = 0.5

    // A symbol next to text takes that text's font. These are the exceptions: the glyphs that stand
    // alone as a control, and body-size marks in a fixed frame, which can't grow with Dynamic Type.
    static let markGlyph = Font.system(size: bodySize, weight: .semibold)

    private static func font(_ size: CGFloat, _ weight: Weight = .regular, relativeTo textStyle: Font.TextStyle = .body) -> Font {
        .custom("Inter-\(weight.rawValue)", size: size, relativeTo: textStyle)
    }

    /// A generated picture's letter, at the size its circle gives it (`GeneratedPicture.letterSize`). Fixed,
    /// since the circle doesn't grow with Dynamic Type.
    static func pictureLetter(size: CGFloat) -> Font {
        .custom("Inter-\(Weight.semibold.rawValue)", fixedSize: size)
    }

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { rgb($0.userInterfaceStyle == .dark ? dark : light) })
    }

    /// `ink` at one alpha in light and another in dark.
    private static func adaptiveInk(light: CGFloat, dark: CGFloat) -> Color {
        Color(uiColor: UIColor {
            $0.userInterfaceStyle == .dark ? rgb(0xF7F8F8).withAlphaComponent(dark) : rgb(0x1B1C1E).withAlphaComponent(light)
        })
    }

    private static func rgb(_ value: UInt32) -> UIColor {
        UIColor(red: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

/// A one-pixel rule. A 0.5-point line alternates between one and two pixels on 3x screens.
struct FatlineDivider: View {
    @Environment(\.displayScale) private var displayScale
    var inset: CGFloat = 0
    var color = FatlineStyle.line

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1 / displayScale)
            .padding(.horizontal, inset)
    }
}

extension View {
    func fatlineTitle(_ text: String) -> some View {
        // Small and centered in the system font, as in Messages, in the ink. The system's title
        // can't take a color without changing the bar's appearance, so the bar's middle holds our own,
        // and `navigationTitle` stays for the back button and VoiceOver.
        navigationTitle(text)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(verbatim: text)
                        .font(.headline)
                        .foregroundStyle(FatlineStyle.ink)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                }
            }
    }
}

extension View {
    /// For a step whose title is in the content, so the bar only holds the back button.
    func fatlineStepBar() -> some View {
        navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
    }

    /// Keeps a step's main button in the same place from screen to screen.
    func fatlineBottomAction<Action: View>(
        gutter: CGFloat = FatlineStyle.screenGutter, bottom: CGFloat = FatlineStyle.screenBottom, @ViewBuilder _ action: () -> Action
    ) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            action()
                .padding(.horizontal, gutter)
                .padding(.top, 12)
                .padding(.bottom, bottom)
                .frame(maxWidth: FatlineStyle.columnMaxWidth)
                .frame(maxWidth: .infinity)
                .background(FatlineStyle.paper)
        }
    }
}

extension Text {
    func fatlineScreenTitle() -> some View {
        font(FatlineStyle.screenTitle)
            .tracking(-0.4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The short title and single instruction at the top of every step after the splash.
struct FatlineStepHeader: View {
    let title: String
    let instruction: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fatlineScreenTitle()
            Text(instruction)
                .font(FatlineStyle.body)
                .foregroundStyle(FatlineStyle.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A secondary action beside a field. It has an outline because the field and a turned-off primary
/// button are already filled with `quiet`.
struct FatlineOutlineButton: ButtonStyle {
    @ScaledMetric(relativeTo: .footnote) private var height = FatlineStyle.outlineButtonHeight

    var fills = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(FatlineStyle.metaStrong)
            .foregroundStyle(FatlineStyle.ink)
            .lineLimit(1)
            .padding(.horizontal, fills ? 8 : 14)
            .frame(maxWidth: fills ? .infinity : nil, minHeight: height)
            .overlay { RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous).strokeBorder(FatlineStyle.outline, lineWidth: 1) }
            .contentShape(.rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.78 : 1)
    }
}

struct FatlinePrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @ScaledMetric(relativeTo: .subheadline) private var compactHeight = FatlineStyle.compactButtonHeight
    @ScaledMetric(relativeTo: .subheadline) private var regularHeight = FatlineStyle.regularButtonHeight

    let compact: Bool
    let minWidth: CGFloat
    let isWorking: Bool

    init(compact: Bool = false, minWidth: CGFloat = 80, isWorking: Bool = false) {
        self.compact = compact
        self.minWidth = minWidth
        self.isWorking = isWorking
    }

    func makeBody(configuration: Configuration) -> some View {
        let filled = enabled || isWorking
        return configuration.label
            .font(FatlineStyle.bodyStrong)
            .foregroundStyle(filled ? FatlineStyle.actionInk : FatlineStyle.secondary)
            .padding(.horizontal, compact ? 16 : 23)
            .frame(minWidth: minWidth, minHeight: compact ? compactHeight : regularHeight)
            .background(filled ? FatlineStyle.action : FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            .opacity(configuration.isPressed ? 0.78 : 1)
            .frame(minHeight: FatlineStyle.buttonHitHeight)
            .contentShape(.rect)
    }
}
