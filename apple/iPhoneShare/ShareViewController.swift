import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let view = ShareComposer(destinations: ShareDestination.load(), read: { try await Self.read(items) }) { [weak self] posted in
            if posted {
                self?.extensionContext?.completeRequest(returningItems: nil)
            } else {
                self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
            }
        }
        let host = UIHostingController(rootView: view)
        addChild(host)
        host.view.frame = self.view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    /// Prefer the original URL over a browser's image or plain-text rendition. Never follow a file URL.
    private static func read(_ items: [NSExtensionItem]) async throws -> ShareDestination.Payload {
        let providers = items.flatMap { $0.attachments ?? [] }
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.url.identifier)
            && !$0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) {
            let url: URL = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: NSURL.self) { item, _ in
                    if let url = item as? URL, ["http", "https"].contains(url.scheme?.lowercased()),
                       url.host != nil, url.user == nil, url.password == nil {
                        continuation.resume(returning: url)
                    } else {
                        continuation.resume(throwing: PostingError.rejected("Choose a web link to share."))
                    }
                }
            }
            // Only artwork the source supplied. Do not fetch the link before the user posts.
            let artwork: CGImage? = await withCheckedContinuation { continuation in
                provider.loadPreviewImage(options: nil) { item, _ in
                    continuation.resume(returning: (item as? UIImage)?.cgImage)
                }
            }
            return .init(link: url, title: items.first?.attributedTitle?.string ?? provider.suggestedName, artwork: artwork)
        }
        if let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) {
            let image: NetworkImage = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                    guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                          let image = NetworkImage(data: data), image.data.count <= NetworkImage.maxBytes else {
                        continuation.resume(throwing: PostingError.rejected("Choose a smaller photo, up to 10 MB."))
                        return
                    }
                    continuation.resume(returning: image)
                }
            }
            return .init(image: image)
        }
        if let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) {
            let text: String = try await withCheckedThrowingContinuation { continuation in
                _ = provider.loadObject(ofClass: NSString.self) { item, _ in
                    if let text = item as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        continuation.resume(returning: text)
                    } else {
                        continuation.resume(throwing: PostingError.rejected("Select some text to share."))
                    }
                }
            }
            return .init(text: text)
        }
        if let text = items.first?.attributedContentText?.string, !text.isEmpty { return .init(text: text) }
        throw PostingError.rejected("Choose a link, one photo or some text to share.")
    }
}
