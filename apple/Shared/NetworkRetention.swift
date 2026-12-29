import Foundation

enum NetworkRetention {
    /// The days in "30 days", or nil for "forever" or anything else.
    static func retentionDays(_ retention: String) -> Int? {
        let parts = retention.split(separator: " ")
        guard parts.count == 2, parts[1] == "days", let days = Int(parts[0]), days > 0 else { return nil }
        return days
    }
}

/// The composer's first-post tip uses the network's retention setting.
struct NetworkFirstPostTip: Hashable {
    let title: String
    let detail: String

    init(name: String, retention: String) {
        title = "Only \(name) sees this"
        detail = Self.detailLine(retention)
    }

    static func detailLine(_ retention: String) -> String {
        guard let days = NetworkRetention.retentionDays(retention) else { return "Kept until you delete it." }
        return "Deletes after \(days) days."
    }
}
