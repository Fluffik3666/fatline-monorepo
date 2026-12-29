import SwiftUI

/// Replies to your posts, mentions of you, and likes on your posts, the second tab, under a small
/// centered Activity. The rows are X's, with your post's picture at the trailing edge, or a reply's own
/// pictures in full. Likes don't add to the tab's
/// count. Among them, a line for each browser signed in to your account here, which leads to signing it
/// out (`NetworkActivityList`).
struct NetworkActivityView: View {
    let membership: NetworkMembership
    /// True while this tab is the one showing. Reading Activity marks it seen, so it only reads then.
    let showing: Bool
    /// Where the list is scrolled. Tapping the tab while on it takes it back to the top.
    @Binding var position: ScrollPosition
    let open: (NetworkPost) -> Void
    /// Everyone a row of several joins names.
    let openJoined: ([NetworkJoin]) -> Void
    /// Who's in the Lobby, in the title's place. Nil where the title stays.
    var lobbyFaces: LobbyTitleFaces?

    @Environment(NetworkModel.self) private var model
    /// Nil where the app's root didn't put it, as in a preview.
    @Environment(BuildCheck.self) private var builds: BuildCheck?
    @Environment(\.scenePhase) private var scenePhase
    @State private var activity = NetworkActivityState()
    /// The post whose Liked by is showing, from its like row.
    @State private var likers: NetworkLikersTarget?

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                CastDivider()
                NetworkActivityList(activity: activity, model: model, membership: membership, open: open, openJoined: openJoined,
                                    openLikers: { likers = NetworkLikersTarget(post: $0, count: $1, showsPost: true) },
                                    behind: builds?.pinned)
            }
        }
        .scrollPosition($position)
        .refreshable {
            PushCenter.shared.activityOpened(membership.host)
            await activity.load(model)
        }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper.ignoresSafeArea())
        .screenshotHiddenScreen()
        .networkTitle("Activity", faces: lobbyFaces)
        .likersSheet($likers, openPost: open)
        // Again when the app comes back to it, so what came meanwhile is read and leaves the badge. A blip of
        // inactive, as for Control Center, isn't coming back.
        .task(id: showing && scenePhase != .background) {
            guard showing, scenePhase != .background else { return }
            // Its replies and mentions come off the badge.
            PushCenter.shared.activityOpened(membership.host)
            // The pinned update row's build comes off the count too. The row stays until the update.
            builds?.activitySeen()
            activity.begin(model)
            await activity.load(model)
        }
    }
}
