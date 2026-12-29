import AVFoundation
import ImageIO
import Network
import SwiftUI
import UniformTypeIdentifiers

extension EnvironmentValues {
    @Entry var autoplayInlineLoops = true
    @Entry var inlineLoopsCovered = false
}

/// All visible feeds share a single decoder. Wait for visibility and the network path
/// before fetching anything beyond the poster.
@MainActor @Observable
final class InlinePlayback {
    static let shared = InlinePlayback()
    struct Candidate {
        let distance: Int
        let automatic: Bool
    }

    private(set) var playing: UUID?
    @ObservationIgnored private var manual: UUID?
    @ObservationIgnored private var rows: [UUID: Candidate] = [:]
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var unrestricted = false
    @ObservationIgnored private let cache = NSCache<NSString, NSData>()
    private init() {
        cache.totalCostLimit = 8_000_000
        monitor.pathUpdateHandler = { path in
            Task { @MainActor in
                Self.shared.unrestricted = path.status == .satisfied && !path.isConstrained
                Self.shared.choose()
            }
        }
        monitor.start(queue: .main)
    }

    func reset() {
        pending?.cancel()
        cache.removeAllObjects()
        manual = nil
        rows.removeAll()
        playing = nil
    }

    func data(for url: URL, expected: Int?) async throws -> Data {
        let key = CastImages.identity(url) as NSString
        if let data = cache.object(forKey: key) { return data as Data }
        let (data, status) = try await HTTP.load(URLRequest(url: url))
        try Task.checkCancellation()
        guard status == 200, !data.isEmpty, expected == nil || data.count == expected else {
            throw URLError(.cannotDecodeContentData)
        }
        if data.count <= 2_000_000 { cache.setObject(data as NSData, forKey: key, cost: data.count) }
        return data
    }

    func update(_ id: UUID, _ candidate: Candidate?) {
        rows[id] = candidate
        if candidate == nil && manual == id { manual = nil }
        choose()
    }

    func toggle(_ id: UUID) {
        pending?.cancel()
        manual = playing == id ? nil : id
        playing = manual
    }

    private func choose() {
        pending?.cancel()
        if manual != nil { return }
        guard unrestricted, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              let best = rows.filter({ $0.value.automatic }).min(by: { $0.value.distance < $1.value.distance })?.key
        else { playing = nil; return }
        if best == playing { return }
        playing = nil
        pending = Task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            playing = best
        }
    }
}

struct InlineLoop: View {
    let clip: FeedCast.Motion
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.autoplayInlineLoops) private var automatic
    @Environment(\.inlineLoopsCovered) private var covered
    @State private var id = UUID()
    @State private var visible = false
    @State private var mostlyVisible = false
    @State private var distance = Int.max
    @State private var paused = false
    @State private var failed = false
    @State private var player: AVQueuePlayer?
    @State private var frame: CGImage?
    private let playback = InlinePlayback.shared
    private var active: Bool { playback.playing == id }

    private func update() {
        let auto = mostlyVisible && automatic && !reduced && !paused && clip.url != nil && clip.bytes <= 256_000
        playback.update(id, visible && !covered && phase == .active ? .init(distance: distance, automatic: auto) : nil)
    }

    var body: some View {
        Button {
            paused = active
            failed = false
            playback.toggle(id)
            update()
        } label: {
            Color.clear
                .overlay {
                    if let player { LoopLayer(player: player) }
                    if let frame {
                        Image(decorative: frame, scale: 1).resizable().scaledToFill()
                    }
                }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    HStack(spacing: FatlineStyle.castGap) {
                        Image(systemName: active ? "pause.fill" : "play.fill")
                        Text(failed ? "Retry" : active ? "GIF" : "GIF · \((clip.bytes + 999) / 1000) KB")
                    }
                    .font(FatlineStyle.meta.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, FatlineStyle.itemGap)
                    .padding(.vertical, FatlineStyle.castGap)
                    .background(.black.opacity(0.7), in: Capsule())
                    .padding(FatlineStyle.itemGap)
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(active ? "Pause GIF" : "Play GIF")
        .onGeometryChange(for: Int.self) { proxy in
            let height = proxy.bounds(of: .scrollView)?.height ?? 0
            return Int(abs(proxy.frame(in: .scrollView).midY - height / 2) / 8)
        } action: { value in distance = value; if visible { update() } }
        .onScrollVisibilityChange(threshold: 0.15) { value in visible = value; update() }
        .onScrollVisibilityChange(threshold: 0.65) { value in mostlyVisible = value; update() }
        .onChange(of: phase) { update() }
        .onChange(of: reduced) { update() }
        .onChange(of: covered) { update() }
        .onChange(of: clip) { update() }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in update() }
        .onDisappear { visible = false; playback.update(id, nil) }
        .task(id: active ? clip : nil) {
            guard active else { return }
            do {
                let bytes = try await playback.data(for: clip.url ?? clip.original, expected: clip.bytes)
                if clip.url != nil { try await playVideo(bytes) }
                else {
                    let decoder = try Frames(bytes)
                    defer { frame = nil }
                    while !Task.isCancelled {
                        let (image, delay) = try await decoder.next()
                        try Task.checkCancellation()
                        frame = image
                        try await Task.sleep(for: .seconds(delay))
                    }
                }
            } catch {
                if !Task.isCancelled && active {
                    failed = true
                    paused = true
                    playback.toggle(id)
                    update()
                }
            }
        }
    }

    private func playVideo(_ data: Data) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try data.write(to: file, options: [.atomic, .completeFileProtection])
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = AVQueuePlayer()
        queue.isMuted = true
        let loop = AVPlayerLooper(player: queue, templateItem: AVPlayerItem(url: file))
        player = queue
        queue.play()
        defer { queue.pause(); loop.disableLooping(); queue.removeAllItems(); player = nil }
        while !Task.isCancelled {
            try await Task.sleep(for: .seconds(1))
            if loop.status == .failed || queue.status == .failed { throw URLError(.cannotDecodeContentData) }
        }
    }
}

private struct LoopLayer: UIViewRepresentable {
    let player: AVQueuePlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ view: Surface, context: Context) {
        let layer = view.layer as? AVPlayerLayer
        layer?.videoGravity = .resizeAspectFill
        layer?.player = player
    }
}

/// The original GIF is tap-only. Decode one bounded frame at a time off the main actor.
private actor Frames {
    let source: CGImageSource
    var index = 0
    init(_ data: Data) throws {
        // A GIF and nothing else, no larger than any other picture: the network says what it is, and may not be honest.
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              CGImageSourceGetType(source) as String? == UTType.gif.identifier,
              let first = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = first[kCGImagePropertyPixelWidth] as? Int, let height = first[kCGImagePropertyPixelHeight] as? Int,
              CastImages.acceptsSize(width: width, height: height)
        else { throw URLError(.cannotDecodeContentData) }
        self.source = source
    }
    func next() throws -> (CGImage, Double) {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 1024, kCGImageSourceShouldCacheImmediately: true]
        guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
        else { throw URLError(.cannotDecodeContentData) }
        let metadata = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = metadata?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = gif?[kCGImagePropertyGIFDelayTime] as? Double ?? 0.1
        index = (index + 1) % CGImageSourceGetCount(source)
        return (frame, max(0.02, delay))
    }
}
