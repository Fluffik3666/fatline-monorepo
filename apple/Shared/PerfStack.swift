import Foundation

/// One call stack MetricKit reported for a hang, a slow launch, a crash or runaway CPU, cut down to what says
/// where the time went: the busiest path through the thread MetricKit blames, as `binary+offset` lines, and
/// each binary's UUID, so the frames can be named from that build's dSYM. Offsets into code only: nothing of
/// who or what was on screen. Sent with `POST /perf/stacks`.
struct PerfStack: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case hang, launch, crash, cpu
    }

    let kind: Kind
    /// How long the hang, the launch or the CPU run took, in ms. 0 for a crash.
    let ms: Int
    /// `binary+hexoffset`, one frame a line, in the order MetricKit nests them; `...` where a long one is cut.
    let frames: String
    /// `binary=UUID`, one a line, for each binary in `frames`.
    let images: String

    /// The most frames sent: the first `headFrames` and the last `tailFrames` of a longer stack.
    static let headFrames = 64
    static let tailFrames = 32
    static let maxMs = 600_000

    /// From a `MXCallStackTree`'s JSON. Nil when it holds no frames.
    init?(kind: Kind, ms: Int, tree: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: tree) as? [String: Any],
              let stacks = root["callStacks"] as? [[String: Any]], !stacks.isEmpty else { return nil }
        // The thread MetricKit blames, such as the main thread for a hang; else the first.
        let blamed = stacks.first { ($0["threadAttributed"] as? Bool) == true } ?? stacks[0]
        var level = blamed["callStackRootFrames"] as? [[String: Any]] ?? []
        var lines: [String] = []
        var uuids: [(name: String, uuid: String)] = []
        // Down the busiest child at each level. A cap, so a tree that loops can't run forever.
        while let frame = level.max(by: { Self.samples($0) < Self.samples($1) }), lines.count < 4096 {
            let name = Self.tidy(frame["binaryName"] as? String)
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber)?.uint64Value ?? 0
            lines.append("\(name)+\(String(offset, radix: 16))")
            if let uuid = frame["binaryUUID"] as? String, Self.isUUID(uuid), !uuids.contains(where: { $0.name == name }) {
                uuids.append((name, uuid.uppercased()))
            }
            level = frame["subFrames"] as? [[String: Any]] ?? []
        }
        guard !lines.isEmpty else { return nil }
        // Allow for the server's 6000-character field even with 48-byte names and 64-bit offsets.
        let head = lines.prefix(Self.headFrames).reduce(0) { $0 + $1.utf8.count + 1 }
        let maxLine = 48 + 1 + 16 + 1
        let available = 6000 - 4  // reserve the omission marker and newline
        let budgetedHead = head + Self.tailFrames * maxLine > available
            ? available / maxLine - Self.tailFrames : Self.headFrames
        if lines.count > budgetedHead + Self.tailFrames {
            lines = Array(lines.prefix(budgetedHead)) + ["..."] + Array(lines.suffix(Self.tailFrames))
        }
        let named = Set(lines.compactMap { $0.split(separator: "+").first.map(String.init) })
        self.kind = kind
        self.ms = min(Self.maxMs, max(0, ms))
        frames = lines.joined(separator: "\n")
        var imageLines = ""
        for (name, uuid) in uuids where named.contains(name) {
            let line = "\(name)=\(uuid)"
            guard imageLines.utf8.count + line.utf8.count + 1 <= 3000 else { continue }
            if !imageLines.isEmpty { imageLines += "\n" }
            imageLines += line
        }
        images = imageLines
    }

    private static func samples(_ frame: [String: Any]) -> Int {
        (frame["sampleCount"] as? NSNumber)?.intValue ?? 1
    }

    /// A binary's name as the network takes it: letters, digits, dots, hyphens and underscores, 48 at most.
    private static func tidy(_ name: String?) -> String {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        let clean = String((name ?? "").filter(allowed.contains).prefix(48))
        return clean.isEmpty ? "?" : clean
    }

    private static func isUUID(_ text: String) -> Bool {
        UUID(uuidString: text) != nil
    }

    static func jsonBody(device: String = PerfMetrics.deviceModel, stacks: [PerfStack]) -> [String: Any] {
        [
            "device": device,
            "stacks": stacks.map { ["kind": $0.kind.rawValue, "ms": $0.ms, "frames": $0.frames, "images": $0.images] },
        ]
    }
}
