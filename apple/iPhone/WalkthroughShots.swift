#if DEBUG
import SwiftUI
import UIKit

/// The walkthrough video's shots: the feed down to a post, a reply there with an @mention, a story liked, a
/// post with a picture, Activity, and a Lobby answer that quotes a line. Played with
/// `-FatlineWalkthrough YES` on a demo network the build joins at launch (`-FatlineJoin`), as a member whose
/// key file `-FatlineDeviceKeyFile` names. What to open and type comes from launch arguments, so nothing about the
/// demo's people lives here. The video's captions, zooms and fast stretches start at the marks below.
///
/// - `-FatlineWalkthroughStory name`: whose story to watch and like (else the first in the row)
/// - `-FatlineWalkthroughThread 0x…`: the post to open and reply to
/// - `-FatlineWalkthroughMention name` and `-FatlineWalkthroughReply "text"`: the reply, after "@name "
/// - `-FatlineWalkthroughPost "text"` and `-FatlineWalkthroughPicture /path.jpg`: the new post
/// - `-FatlineWalkthroughLobby "text"`: the answer to the Lobby's newest line
///
/// What it posts, likes and says is the viewer's own, on the demo network. After the end mark, where
/// the video's end card has taken over, it unlikes and deletes what it made, so a retake starts clean.
/// Lobby lines can't be deleted from the app; they go by themselves after 24 hours.
@MainActor
enum WalkthroughShots {
    private static let defaults = UserDefaults.standard
    private static var story: String? { defaults.string(forKey: "FatlineWalkthroughStory") }
    private static var threadHash: String? { defaults.string(forKey: "FatlineWalkthroughThread")?.lowercased() }
    private static var mention: String { defaults.string(forKey: "FatlineWalkthroughMention") ?? "" }
    private static var replyText: String { defaults.string(forKey: "FatlineWalkthroughReply") ?? "" }
    private static var postText: String { defaults.string(forKey: "FatlineWalkthroughPost") ?? "" }
    private static var picturePath: String? { defaults.string(forKey: "FatlineWalkthroughPicture") }
    private static var lobbyText: String { defaults.string(forKey: "FatlineWalkthroughLobby") ?? "" }

    /// What the shots do to Home: its tabs and their stacks.
    struct Stage {
        let model: NetworkModel
        let host: String
        let select: (FatlineTab) -> Void
        /// Pushes onto the tab showing.
        let push: (NetworkRoute) -> Void
        /// Back to the first screen of the tab showing.
        let back: () -> Void
        /// Home's feed to the top, as a tap on its tab does.
        let top: () -> Void
    }

    // MARK: Before the network shows

    /// After the launch join, skip notifications and the first-post tip.
    static func prepare(_ model: NetworkModel) {
        guard WalkthroughDemo.isOn,
              let host = defaults.string(forKey: "FatlineJoin").flatMap({ NetworkModel.parse($0).host }),
              model.memberships.contains(where: { $0.host == host }) else { return }
        model.askedNotifications(host)
        model.firstPostTipDone(host)
        model.select(host)
    }

    // MARK: The shots

    static func play(_ stage: Stage) async {
        guard WalkthroughDemo.isOn else { return }
        let model = stage.model
        // The feed, its stories and its members read.
        for _ in 0..<200 where model.threads.isEmpty || model.storyRow.isEmpty || model.members.isEmpty {
            try? await Task.sleep(for: .milliseconds(100))
        }
        // The story's picture is ready before it opens, as it would be for anyone who'd scrolled by.
        let watched = model.storyRow.first { $0.fid != model.ownFID && $0.username == story }
            ?? model.storyRow.first { $0.fid != model.ownFID }
        for post in watched?.stories ?? [] { await loadPictures(post, model, within: 6) }
        await loadFeed(model, within: 12)
        let demo = WalkthroughDemo()
        guard await demo.begin(settle: 4) else { return }
        let started = Int64(Date.now.timeIntervalSince1970) - 5

        // 1. The feed: stories along the top, then posts with pictures and a self-thread, scrolled down to
        // the post the reply goes under.
        demo.mark("start")
        await demo.pause(1.1)
        // Down to the first self-thread, held a moment, then on to the post.
        let hash = threadHash
        let feed = feedScrollView()
        demo.mark("feedFast")
        if let feed, let run = model.threads.first(where: { !$0.run.isEmpty })?.post.hash.lowercased() {
            await demo.scroll(feed, toTarget: "thread.\(run)", at: 140)
        }
        demo.mark("feedRun")
        await demo.pause(0.7)
        demo.mark("feedFast2")
        if let feed, let hash { await demo.scroll(feed, toTarget: "thread.\(hash)", at: 150) }
        demo.mark("feedSlow")
        await demo.pause(0.6)

        // 2. The post opened, and a reply with an @mention.
        demo.mark("thread")
        if let hash, let frame = WalkthroughDemo.target("thread.\(hash)") {
            await demo.tap(at: CGPoint(x: frame.midX, y: frame.minY + 36)) { WalkthroughDemo.actions["thread.\(hash)"]?() }
            await demo.pause(0.8)
            await demo.tap("reply.card")
            await demo.pause(0.5)
            demo.mark("replyType")
            await demo.typeText("@" + mention.prefix(2))
            await demo.pause(0.8)
            demo.mark("mentionPick")
            await demo.tap("mention.\(mention)")
            await demo.pause(0.4)
            demo.mark("replyFast")
            await demo.typeText(replyText)
            demo.mark("replySend")
            await demo.pause(0.3)
            await demo.tap("reply.send")
            await demo.pause(1.1)
            demo.mark("threadDone")
            await demo.tap(at: backButton()) { stage.back() }
            await demo.pause(0.6)
        }

        // 3. Back to the top with a tap on Home, then a story, watched and liked.
        demo.mark("story")
        await demo.tap(at: tabItem("Home")) { stage.top() }
        // The feed's own scroll back up, which can take a few seconds through the rows its lazy stack
        // lays out on the way; the edit speeds it up to here.
        if let feed = feedScrollView() {
            for _ in 0..<50 where feed.contentOffset.y > 1 - feed.adjustedContentInset.top { await demo.pause(0.1) }
        }
        demo.mark("storyTop")
        await demo.pause(0.5)
        let likedBefore = Set(model.storyRow.flatMap(\.stories).filter(\.liked).map(\.hash))
        if let person = watched {
            await demo.tap("story.\(person.username)")
            await demo.pause(1.2)
            demo.mark("storyLike")
            await demo.tap("story.like")
            await demo.pause(0.9)
            demo.mark("storyClose")
            await demo.tap("story.close")
            await demo.pause(0.6)
        }

        // 4. A post with a picture.
        demo.mark("compose")
        await demo.tap("compose")
        await demo.pause(0.8)
        demo.mark("composeFast")
        await demo.typeText(postText)
        await demo.pause(0.3)
        if await demo.openMenu(symbol: "photo") {
            await demo.pause(0.5)
            await demo.tapMenuItem("Photo Library") { WalkthroughDemo.actions["composer.attach"]?() }
        } else {
            WalkthroughDemo.actions["composer.attach"]?()
        }
        demo.mark("composePicture")
        await demo.pause(1.2)
        await demo.tap("composer.post")
        // The picture goes up first; the sheet closes once the post is in.
        demo.mark("composePosting")
        for _ in 0..<150 where WalkthroughDemo.presentedView != nil { await demo.pause(0.1) }
        // Its picture comes back from the network for the feed; the wait is sped up in the edit.
        if let you = model.ownFID, let post = model.posts.first(where: { $0.fid == you && $0.time >= started }) {
            await loadPictures(post, model, within: 6)
        }
        demo.mark("composeSent")
        await demo.pause(1.3)

        // 5. Activity: replies, mentions and likes.
        demo.mark("activity")
        await demo.tap(at: tabItem("Activity")) { stage.select(.activity) }
        await demo.pause(1.6)

        // 6. The Lobby: someone typing, and an answer quoting a line.
        demo.mark("lobby")
        if let chat = WalkthroughDemo.target("tab-chat") {
            await demo.tap(at: chat.center) { stage.select(.chat) }
        } else {
            await demo.tap(at: WalkthroughDemo.target("lobby")?.center) { stage.push(.lobby) }
        }
        await demo.pause(1.0)
        let you = model.ownFID
        let line = model.lobby.lines.last(where: { $0.fid != you })
        // The room down to its newest line. The room opens there, so this usually does nothing (`scroll`
        // skips a move under a point).
        if let line, let frame = WalkthroughDemo.target("lobby.line.\(line.id)"),
           let room = scrollView(containing: CGPoint(x: frame.midX, y: frame.midY)) {
            await demo.scroll(room, to: .greatestFiniteMagnitude, duration: 0.4)
            await demo.pause(0.3)
        }
        if let line, let frame = WalkthroughDemo.target("lobby.line.\(line.id)") {
            demo.mark("lobbyReply")
            let from = CGPoint(x: frame.minX + 40, y: frame.midY)
            await demo.drag(from: from, to: CGPoint(x: from.x + FatlineStyle.lobbyBubbleInset + 8, y: from.y), duration: 0.3) {
                WalkthroughDemo.actions["lobby.line.\(line.id)"]?()
            }
            await demo.pause(0.5)
            demo.mark("lobbyFast")
            await demo.typeText(lobbyText)
            demo.mark("lobbySend")
            await demo.pause(0.3)
            await demo.tap("lobby.send")
        }
        await demo.pause(1.3)

        demo.mark("end")  // the end card takes over
        await cleanUp(model, since: started, likedBefore: likedBefore)
        demo.finish()
    }

    /// Unlikes the story and deletes the reply and the post, made after `since`.
    private static func cleanUp(_ model: NetworkModel, since: Int64, likedBefore: Set<String>) async {
        guard let you = model.ownFID else { return }
        await model.refresh()
        for story in model.storyRow.flatMap(\.stories) where story.liked && !likedBefore.contains(story.hash) {
            await model.toggleLike(story, liked: true)
        }
        var made = model.posts.filter { $0.fid == you && $0.time >= since }
        if let hash = threadHash, let thread = try? await model.thread(hash) {
            made += thread.replies.filter { $0.fid == you && $0.time >= since }
        }
        for post in Set(made) { try? await model.delete(post) }
    }

    /// Waits, at most `seconds`, for a post's pictures to be downloaded and ready to show.
    private static func loadPictures(_ post: NetworkPost, _ model: NetworkModel, within seconds: Double) async {
        await load(model.cast(for: post).pictures.map(\.url), pixels: CastImages.feedPicturePixels, within: seconds)
    }

    /// Waits, at most `seconds`, for what the feed shot shows: every member's face (the stories row's
    /// and the posts'), and the pictures in the threads down to the one the reply goes under. On a
    /// clean install nothing is cached, and the video opened on initials and grey boxes when the
    /// network was slow to send them.
    private static func loadFeed(_ model: NetworkModel, within seconds: Double) async {
        guard let host = model.selectedHost else { return }
        let deadline = Date.now.addingTimeInterval(seconds)
        let links = model.members.compactMap(\.avatar) + model.storyRow.compactMap(\.avatar)
        await load(links.compactMap { FeedCast.networkMediaURL($0, host: host) }, pixels: CastAvatar.maxPixels,
                   within: deadline.timeIntervalSinceNow)
        let last = model.threads.firstIndex { $0.post.hash.lowercased() == threadHash } ?? 5
        let posts = NetworkThread.posts(in: Array(model.threads.prefix(last + 1)))
        await load(posts.flatMap { model.cast(for: $0).pictures.map(\.url) }, pixels: CastImages.feedPicturePixels,
                   within: deadline.timeIntervalSinceNow)
    }

    /// Downloads `urls` at `pixels`, and waits, at most `seconds`, for them all to be ready to show.
    private static func load(_ urls: [URL], pixels: Int, within seconds: Double) async {
        Task {
            await withTaskGroup(of: Void.self) { group in
                for url in urls { group.addTask { _ = await CastImages.load(url, maxPixels: pixels) } }
            }
        }
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline, urls.contains(where: { CastImages.cached($0, maxPixels: pixels) == nil }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let missing = urls.filter { CastImages.cached($0, maxPixels: pixels) == nil }.count
        if missing > 0 { print("Walkthrough: \(missing) of \(urls.count) pictures not ready in time") }
    }

    // MARK: Finding things

    /// The feed's scroll view: the tallest one on screen.
    static func feedScrollView() -> UIScrollView? {
        WalkthroughDemo.views(of: UIScrollView.self).filter { $0.contentSize.height > $0.bounds.height }
            .max { $0.contentSize.height < $1.contentSize.height }
    }

    /// The scroll view under a point in the window: a room's, a list's.
    static func scrollView(containing point: CGPoint) -> UIScrollView? {
        WalkthroughDemo.views(of: UIScrollView.self).filter { view in
            guard let window = view.window, view.contentSize.height > view.bounds.height else { return false }
            return view.convert(view.bounds, to: window).contains(point)
        }.min { $0.bounds.height < $1.bounds.height }
    }

    /// A tab's name in the tab bar.
    static func tabItem(_ title: String) -> CGPoint? {
        // The app's own tab row marks its cells. iPhone Duo's split keeps the system's bar, found by its label.
        if let cell = WalkthroughDemo.target("tab-\(title.lowercased())") { return cell.center }
        let label = WalkthroughDemo.views(of: UILabel.self).first { $0.text == title && $0.window != nil }
        return label.flatMap { label in label.window.map { label.convert(label.bounds, to: $0).center } }
    }

    /// The navigation bar's back button, where it sits on the bar's leading edge.
    static func backButton() -> CGPoint? {
        guard let bar = WalkthroughDemo.views(of: UINavigationBar.self).first(where: { $0.window != nil }),
              let window = bar.window else { return nil }
        let frame = bar.convert(bar.bounds, to: window)
        return CGPoint(x: frame.minX + FatlineStyle.gutter + FatlineStyle.buttonHitHeight / 2, y: frame.midY)
    }

    /// The picture the new post carries, from `-FatlineWalkthroughPicture`.
    static func picture() async -> NetworkImage? {
        guard let path = picturePath, let data = FileManager.default.contents(atPath: path) else {
            print("Walkthrough: no picture at -FatlineWalkthroughPicture")
            return nil
        }
        return await PastedPictures.prepare(data)
    }
}

extension WalkthroughDemo {
    /// Types `text` into whatever has the keyboard, a letter at a time, as the keyboard would.
    func typeText(_ text: some StringProtocol, every seconds: Double = 0.07) async {
        for letter in text {
            guard let field = Self.firstResponder else {
                print("Walkthrough: nothing has the keyboard to type \(text)")
                return
            }
            field.insertText(String(letter))
            await pause(seconds)
        }
    }

    /// The text view or field with the keyboard.
    static var firstResponder: (UIView & UIKeyInput)? {
        for view in views(of: UITextView.self) where view.isFirstResponder { return view }
        for view in views(of: UITextField.self) where view.isFirstResponder { return view }
        return nil
    }

    /// Flicks `scrollView` down until the view marked `name` shows, then brings its top to `y` in the
    /// window. A lazy stack lays a view out only as it nears the screen, so it's found on the way.
    func scroll(_ scrollView: UIScrollView, toTarget name: String, at y: CGFloat) async {
        for _ in 0..<10 {
            if let frame = Self.target(name), frame.minY < scrollView.bounds.height * 1.5 {
                await scroll(scrollView, by: frame.minY - y, duration: 0.6)
                return
            }
            await scroll(scrollView, by: scrollView.bounds.height * 0.9, duration: 0.5)
        }
        print("Walkthrough: never reached \(name)")
    }

    /// A finger pushing `scrollView` up by `distance` (down for a negative one) over `duration`.
    func scroll(_ scrollView: UIScrollView, by distance: CGFloat, duration: Double) async {
        await scroll(scrollView, to: scrollView.contentOffset.y + distance, duration: duration)
    }

    /// A finger scrolling `scrollView` to `y`, kept within its content, over `duration`: frame by
    /// frame, so a lazy stack fills in as it goes.
    func scroll(_ scrollView: UIScrollView, to y: CGFloat, duration: Double) async {
        let top = -scrollView.adjustedContentInset.top
        let bottom = max(top, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
        let from = scrollView.contentOffset.y
        let to = min(max(y, top), bottom)
        guard let window = scrollView.window, abs(to - from) > 1 else { return }
        let frame = scrollView.convert(scrollView.bounds, to: window)
        // The finger travels a screen's worth at most; the content goes on with the fling.
        let travel = min(abs(to - from), frame.height * 0.45) * (to > from ? -1 : 1)
        let start = CGPoint(x: frame.midX + 40, y: frame.midY - travel / 2)
        await drag(from: start, to: CGPoint(x: start.x, y: start.y + travel), duration: min(duration, 0.45)) {
            Task { @MainActor in
                let frames = max(Int(duration * 60), 1)
                for frame in 1...frames {
                    let t = Double(frame) / Double(frames)
                    let eased = 1 - pow(1 - t, 3)
                    scrollView.contentOffset.y = from + (to - from) * eased
                    try? await Task.sleep(for: .milliseconds(16))
                }
            }
        }
        // The drag waits out the finger; the content may still be going.
        let left = duration - min(duration, 0.45)
        if left > 0 { await pause(left) }
    }
}

private extension CGRect {
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
#endif
