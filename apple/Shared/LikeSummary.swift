/// A post's like as its heart shows it: whether you like it, and how many do. A like of any signed type
/// counts, so an emoji reaction an older build sent is a heart here.
struct LikeSummary: Equatable {
    private(set) var liked: Bool
    private(set) var total: Int

    init(_ post: NetworkPost) {
        liked = post.liked
        total = min(NetworkLimits.members, max(0, post.likes))
    }

    mutating func toggle() {
        total = liked ? max(0, total - 1) : total + 1
        liked.toggle()
    }
}
