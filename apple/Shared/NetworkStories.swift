import Foundation

/// Stories (docs/NETWORK.md, Stories): a picture, a line, or both, shared with one network and gone 24 hours
/// after it's posted. Kept out of `NetworkModel`, so tests run it alone.
enum NetworkStories {
    /// Stories show where this is true and the network says `"stories": true`.
    static var available: Bool {
        true
    }

    /// The `parent_url` (field 7) that makes a post a story. The signature covers it.
    static let mark = "fatline:story"
    /// One line, up to this many characters as a person sees them.
    static let maxCharacters = 140
    /// Live this long after its timestamp, whatever the network keeps posts for.
    static let lifetime: Int64 = 24 * 60 * 60
    /// A member's live stories at once.
    static let maxLive = 20
    /// How many pictures the composer takes at once, each its own story.
    static let picksAtOnce = 10
    /// How long each story shows in the viewer. A picture's time starts once it's loaded. Debug builds
    /// take `-FatlineStorySeconds 30` at launch, for walking the viewer by hand or from a script.
    static var showSeconds: Double {
        #if DEBUG
        let set = UserDefaults.standard.double(forKey: "FatlineStorySeconds")
        if set > 0 { return set }
        #endif
        return 5
    }

    /// How long a reply to a story has left, for its line: "gone in 3h", "gone in 40m". Nil once it's
    /// ended, or for a post that doesn't end (`NetworkPost.ends`).
    static func goneIn(ends: Int64?, now: Int64) -> String? {
        guard let ends, ends > now else { return nil }
        let left = ends - now
        if left >= 60 * 60 { return "gone in \((left + 30 * 60) / (60 * 60))h" }
        return "gone in \(max(1, left / 60))m"
    }

    /// Whether a story is still live at `now`, Unix seconds.
    static func isLive(_ story: NetworkPost, at now: Int64) -> Bool {
        story.time + lifetime > now
    }

    /// The row's people: their live stories only, each person's oldest first as the network sends
    /// them, and nobody with none.
    static func live(_ people: [NetworkStoryPerson], at now: Int64) -> [NetworkStoryPerson] {
        people.compactMap { person in
            var person = person
            person.stories = person.stories.filter { isLive($0, at: now) }
            return person.stories.isEmpty ? nil : person
        }
    }

    /// The row's order: you, then people with a story you haven't seen, by their newest story, then the
    /// rest by their newest. `seen` is stories watched here that the network may not have counted yet.
    static func ordered(_ people: [NetworkStoryPerson], you: UInt64?, seen: Set<String> = []) -> [NetworkStoryPerson] {
        let marked = people.map { $0.marking(seen) }
        let yours = marked.filter { $0.fid == you }
        let others = marked.filter { $0.fid != you }
        let byNewest = { (a: NetworkStoryPerson, b: NetworkStoryPerson) in
            a.newest != b.newest ? a.newest > b.newest : a.fid < b.fid
        }
        return yours + others.filter(\.hasUnseen).sorted(by: byNewest) + others.filter { !$0.hasUnseen }.sorted(by: byNewest)
    }

    /// Yours as this iPhone has watched them. The network counts your own as seen, so here each is unseen
    /// until you watch it on this iPhone: your ring lights when you share one, and opens on it.
    static func markingYours(_ people: [NetworkStoryPerson], you: UInt64?, watched: Set<String>) -> [NetworkStoryPerson] {
        guard let you else { return people }
        return people.map { person in
            guard person.fid == you else { return person }
            var person = person
            person.stories = person.stories.map { story in
                var story = story
                story.seen = watched.contains(story.hash.lowercased())
                return story
            }
            return person
        }
    }

    /// Your watched stories worth keeping, by hash with each story's time: the ones still live at `now`.
    static func keptWatched(_ watched: [String: Int64], at now: Int64) -> [String: Int64] {
        watched.filter { $0.value + lifetime > now }
    }

    /// Where watching someone starts: their first story you haven't seen, or else their first.
    static func start(of person: NetworkStoryPerson) -> Int {
        person.stories.firstIndex { !$0.isSeen } ?? 0
    }

    /// Who plays when you tap `fid` in `row`: your own alone, someone you've already seen alone, or
    /// the other people with unseen stories so finishing the last new one returns to the feed rather
    /// than replaying seen ones.
    static func watching(_ fid: UInt64, in row: [NetworkStoryPerson], you: UInt64?) -> [NetworkStoryPerson] {
        guard let tapped = row.first(where: { $0.fid == fid }) else { return [] }
        if fid == you || !tapped.hasUnseen { return [tapped] }
        return row.filter { $0.fid != you && $0.hasUnseen }
    }

    /// What a story's text may be: one line, trimmed, up to `maxCharacters`. Nil past that or with a
    /// line break, which the network refuses.
    static func text(_ typed: String) -> String? {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        guard !trimmed.contains(where: \.isNewline), trimmed.count <= maxCharacters else { return nil }
        return trimmed
    }

    /// The people a network sent that fit what an honest one sends: a member's live stories at most,
    /// each a story, short usernames and links.
    static func kept(_ people: [NetworkStoryPerson]) -> [NetworkStoryPerson] {
        people.prefix(NetworkLimits.members).compactMap { person in
            guard NetworkLimits.fits(person.username, NetworkLimits.usernameBytes),
                  NetworkLimits.fits(person.avatar, NetworkLimits.addressBytes) else { return nil }
            var person = person
            person.stories = person.stories.prefix(maxLive).filter { $0.fitsLimits && $0.story == true && $0.fid == person.fid }
            return person.stories.isEmpty ? nil : person
        }
    }
}

/// Swiping between people in the story viewer, as Instagram's: left for the next person, right for the one
/// before. Kept here, so tests say where a swipe lands.
enum StorySwipe {
    /// Where a swipe lands.
    enum Landing: Equatable {
        /// On this person, at this story.
        case person(Int, story: Int)
        /// Past the last person: the viewer closes, as the last tap does.
        case close
        /// Before the first person: the drag springs back.
        case stay
    }

    /// A drag turns once it, or where its speed carries it, passes this share of the screen.
    static let turnShare: CGFloat = 0.5
    /// With nobody that way, how stiff the stretch is (`rubberBand`): UIScrollView's edge, as Apple
    /// gives it in Designing Fluid Interfaces.
    static let rubberBandStiffness: CGFloat = 0.55
    /// How far a drag's speed carries it past where the finger lifts, in seconds of that speed: where it
    /// would come to rest, as `predictedEndTranslation` says for a SwiftUI drag.
    static let momentum: CGFloat = 0.25
    /// The settle after the finger lifts: a spring this many seconds long, critically damped.
    static let settleResponse: Double = 0.36
    /// A whole turn, from one face of the cube to the next.
    static let turnDegrees = 90.0
    /// How far the eye is from the screen, in screen widths: less, and a face's far edge shrinks more as
    /// it turns away.
    static let depth: CGFloat = 1.5
    /// How dark a face gets as it turns away, at a whole turn.
    static let shade = 0.4

    /// Left (`next`) lands on the next person's first story you haven't seen, or their first. Right
    /// lands on the person before where you left them, or, if you haven't watched them yet, where they
    /// start. `left` is the story each person was left on, by fid; `seen` the stories watched here that
    /// `people`, a snapshot, doesn't know about.
    static func landing(next: Bool, from person: Int, in people: [NetworkStoryPerson], left: [UInt64: Int] = [:],
                        seen: Set<String> = []) -> Landing {
        let to = next ? person + 1 : person - 1
        guard people.indices.contains(to), !people[to].stories.isEmpty else { return next ? .close : .stay }
        let them = people[to]
        if !next, let at = left[them.fid], them.stories.indices.contains(at) { return .person(to, story: at) }
        return .person(to, story: NetworkStories.start(of: them.marking(seen)))
    }

    /// Whether a drag goes across, between people, rather than down, which closes: decided on its first
    /// move, so a mostly-across drag never closes.
    static func isAcross(_ translation: CGSize) -> Bool {
        abs(translation.width) > abs(translation.height)
    }

    // MARK: Swiping up to reply

    /// A drag up on someone else's story lets go into the reply card once it, or where its speed
    /// carries it, passes this many points; short of that it springs back.
    static let replyLift: CGFloat = 72
    /// How far Reply and Like can rise with the finger, in points: they slow as they near it.
    static let replyLiftReach: CGFloat = replyLift * 1.6

    /// Whether a drag goes up, toward the reply, rather than across or down: decided on its first move.
    static func isUp(_ translation: CGSize) -> Bool {
        translation.height < 0 && !isAcross(translation)
    }

    /// How far Reply and Like rise for a drag up of `translation` points (below zero): with the finger at
    /// first, then less and less, never past `replyLiftReach`.
    static func lifted(_ translation: CGFloat) -> CGFloat {
        guard translation < 0 else { return 0 }
        return -replyLiftReach * (1 - exp(translation / replyLiftReach))
    }

    /// How far a drag up has come toward opening the reply, 0 to 1: the story dims by it.
    static func liftProgress(_ translation: CGFloat) -> Double {
        Double(min(max(-translation / replyLift, 0), 1))
    }

    /// Whether a drag up that ended opens the reply: far enough, or flicked, and not flicked back down.
    static func opensReply(translation: CGFloat, velocity: CGFloat) -> Bool {
        translation < 0 && projected(translation, velocity: velocity) <= -replyLift
    }

    /// Which way a drag that ended turns: 1 on to the next person, -1 back to the one before, 0 springs
    /// back. A short or slow drag springs back; a flick, or a drag past half the screen, turns. A drag
    /// flicked back the way it came springs back.
    static func turn(translation: CGFloat, predicted: CGFloat, width: CGFloat) -> Int {
        guard width > 0, abs(predicted) > width * turnShare, (predicted < 0) == (translation < 0) else { return 0 }
        return predicted < 0 ? 1 : -1
    }

    /// Where a drag that lifted at `translation`, going `velocity` points a second, would come to rest.
    static func projected(_ translation: CGFloat, velocity: CGFloat) -> CGFloat {
        translation + velocity * momentum
    }

    /// How far the people move for a drag of `translation`: with the finger, up to a whole turn, or
    /// stretched with nobody that way (`open` false).
    static func offset(_ translation: CGFloat, width: CGFloat, open: Bool) -> CGFloat {
        open ? min(max(translation, -width), width) : rubberBand(translation, width: width)
    }

    /// How far the faces go for a drag of `raw` points past the first or last person: less and less the
    /// further it goes, as a scroll view's edge stretches, and never a whole screen.
    static func rubberBand(_ raw: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let stretched = (1 - 1 / (abs(raw) * rubberBandStiffness / width + 1)) * width
        return raw < 0 ? -stretched : stretched
    }

    /// The drag that stretches the faces `shown` points: `rubberBand` backwards, for a stretch caught as
    /// it springs back.
    static func unstretched(_ shown: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let share = min(abs(shown) / width, 0.99)
        let raw = abs(shown) / (rubberBandStiffness * (1 - share))
        return shown < 0 ? -raw : raw
    }

    /// How fast the stretch moves for each point a second of the finger's, at a drag of `raw`: the faces
    /// spring back with the speed they had, not the finger's.
    static func stretchRate(_ raw: CGFloat, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let grown = abs(raw) * rubberBandStiffness / width + 1
        return rubberBandStiffness / (grown * grown)
    }

    /// Where the faces are `time` seconds into a settle from `from` to `to` that set off at `velocity`
    /// points a second, as the finger left them, and whether it's over. Critically damped, and it stops
    /// at `to` rather than pass it: past its rest, a face would turn about its other edge.
    static func settled(from: CGFloat, to: CGFloat, velocity: CGFloat, time: Double) -> (x: CGFloat, done: Bool) {
        let start = from - to
        guard start != 0 else { return (to, true) }
        let omega = CGFloat(2 * Double.pi / settleResponse)
        let t = CGFloat(max(time, 0))
        let decay = exp(-omega * t)
        let lead = velocity + omega * start
        let offset = (start + lead * t) * decay
        // Crossed where it's going: it stops there.
        if offset * start < 0 { return (to, true) }
        let speed = (velocity - omega * lead * t) * decay
        let done = (abs(offset) < 0.5 && abs(speed) < 20) || time > 3 * settleResponse
        return (done ? to : to + offset, done)
    }
}

/// One person's live stories, as `GET /stories` sends them.
struct NetworkStoryPerson: Codable, Hashable, Identifiable, Sendable {
    let fid: UInt64
    let username: String
    /// A signed link to their picture's thumb size.
    var avatar: String?
    /// Oldest first.
    var stories: [NetworkPost]

    var id: UInt64 { fid }
    var hasUnseen: Bool { stories.contains { !$0.isSeen } }
    var newest: Int64 { stories.map(\.time).max() ?? 0 }

    /// With the stories watched here marked seen, before the network's next answer says so.
    func marking(_ seen: Set<String>) -> NetworkStoryPerson {
        guard !seen.isEmpty else { return self }
        var person = self
        person.stories = stories.map { story in
            guard !story.isSeen, seen.contains(story.hash.lowercased()) else { return story }
            var story = story
            story.seen = true
            return story
        }
        return person
    }
}

/// Who watched one of your stories (`GET /stories/{hash}/views`), newest first.
struct NetworkStoryViews: Codable, Hashable, Sendable {
    struct Viewer: Codable, Hashable, Identifiable, Sendable {
        let fid: UInt64
        let username: String
        var avatar: String?
        let time: Int64
        let liked: Bool

        var id: UInt64 { fid }
    }

    let viewers: [Viewer]
    let count: Int

    /// What an honest network sends: no more viewers than members, with short names and links.
    var kept: NetworkStoryViews {
        let fitting = viewers.prefix(NetworkLimits.members).filter {
            NetworkLimits.fits($0.username, NetworkLimits.usernameBytes) && NetworkLimits.fits($0.avatar, NetworkLimits.addressBytes)
        }
        return NetworkStoryViews(viewers: Array(fitting), count: max(min(count, NetworkLimits.members), fitting.count))
    }
}

extension NetworkPost {
    var isStory: Bool { story == true }
    /// Watched, as the network says or as this device marked it. Your own are always seen.
    var isSeen: Bool { seen ?? true }
}
