#if DEBUG && targetEnvironment(simulator)
import Foundation

/// Synthetic saved Home. Only the dedicated simulator profile can write its own
/// membership and feed. The next launch reopens them through the normal loaders.
@MainActor
enum LaunchBenchmark {
    static let active = DevProfile.suffix == "-perf-saved-home"
    static let host = "saved-home.invalid"

    static func prepare() {
        guard active else { return }
        if UserDefaults.standard.bool(forKey: "FatlineSeedHome") {
            let membership = NetworkMembership(host: host, fid: 1, key: Data(repeating: 7, count: 32),
                                               issued: 1, approval: "", status: .approved, token: "fixture",
                                               expires: 2_100_000_000, name: "Saved Home")
            do { try NetworkKeychain.memberships.save([membership]) }
            catch { preconditionFailure("Cannot seed benchmark membership") }
            let time = Int64(Date.now.timeIntervalSince1970)
            // Active at times from now to weeks ago, out of order, and every seventh never, for the drawer's order.
            let members = (1...21).map { (i: Int) -> NetworkMember in
                let step = Int64(i * 37 % 20)
                let active: Int64? = i % 7 == 0 ? nil : time - step * step * 900
                return NetworkMember(fid: UInt64(i), username: "reader\(i)", displayName: "Reader \(i)",
                                     bio: "", role: "member", joined: 1, muted: false, active: active)
            }
            func post(_ i: Int, parent: NetworkPost? = nil) -> NetworkPost {
                let text = i == 0 ? "Saved Home benchmark" : String(repeating: "A note from the local fixture. ", count: 1 + i % 6)
                var embeds: [NetworkPost.Embed] = []
                if i % 5 == 1 {
                    embeds = [.init(type: "link", url: "https://saved-home.invalid/\(i)", preview: .init(title: "Preview \(i)"))]
                } else if i % 5 == 3 {
                    embeds = [.init(type: "image", width: 640, height: 480, src: "https://saved-home.invalid/media/\(i)/display")]
                }
                return NetworkPost(hash: String(format: "0x%040d", i + 1), fid: UInt64(2 + i % 20),
                                   time: time - Int64((i % 100) * 60), text: text, mentions: [],
                                   parent: parent?.hash, parentFid: parent?.fid, root: parent?.hash, embeds: embeds,
                                   replies: parent == nil && i % 2 == 0 ? 1 : 0, likes: i % 8, liked: false, deleted: false)
            }
            let threads = (0..<50).map { i in
                let root = post(i)
                return NetworkThread(post: root, replies: i % 2 == 0 ? [post(i + 100, parent: root)] : [], more: false)
            }
            KeptNetwork.shared.save(.init(members: members, threads: threads, read: .now), for: host)
        }
    }
}
#endif
