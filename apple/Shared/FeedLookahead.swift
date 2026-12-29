import Foundation

/// Many rows can appear in one layout. Only inspect the last window, and let a picture
/// still in that window finish instead of cancelling and starting its download again.
@MainActor
final class FeedLookahead {
    typealias Picture = (url: URL, maxPixels: Int)
    private var latest: (@MainActor () -> [Picture])?
    private var pending: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var current: Picture?
    private var remaining: [Picture] = []
    private let load: @MainActor (Picture) async -> Void

    init(load: @escaping @MainActor (Picture) async -> Void = {
        _ = await CastImages.load($0.url, maxPixels: $0.maxPixels, for: .feed)
    }) {
        self.load = load
    }

    func schedule(_ targets: @escaping @MainActor () -> [Picture]) {
        latest = targets
        guard pending == nil else { return }
        pending = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            let pictures = self.latest?() ?? []
            self.latest = nil
            self.replace(with: pictures)
        }
    }

    func cancel() {
        latest = nil
        pending?.cancel()
        pending = nil
        replace(with: [])
    }

    private func replace(with pictures: [Picture]) {
        remaining = pictures
        if let current, let index = remaining.firstIndex(where: { $0 == current }) {
            remaining.remove(at: index)
            return
        }
        worker?.cancel()
        worker = nil
        current = nil
        guard !remaining.isEmpty else { return }
        worker = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled, let self, !self.remaining.isEmpty {
                let picture = self.remaining.removeFirst()
                self.current = picture
                await self.load(picture)
                guard !Task.isCancelled else { return }
                self.current = nil
            }
        }
    }
}
