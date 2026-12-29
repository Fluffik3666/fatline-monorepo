import Foundation

// What this app reads from the web for a network, so the network itself fetches nothing (docs/NETWORK.md):
// each link's preview, sent after the post. It's an extra: a page that can't be read leaves the post as it is.

enum NetworkPreviews {
    typealias Reader = @Sendable (URL) async -> LinkPreview?
    typealias Downloader = @Sendable (URL) async -> NetworkImage?

    /// Reads each link's page (the composer's read, if it made one), uploads its picture, and sends what
    /// it found for the post `hash`. Never throws: a preview that fails leaves the link without one.
    /// Returns true only when the network accepted a preview worth reading back.
    @discardableResult
    static func send(links: [String], hash: String, client: NetworkClient,
                     read: Reader = { await LinkPreview.load($0) },
                     download: Downloader = { await NetworkImage.download($0) }) async -> Bool {
        var previews: [NetworkClient.LinkPreviewUpload] = []
        for link in links.prefix(NetworkMessages.maxLinks) {
            guard let url = URL(string: link), let read = await read(url), !read.isEmpty else { continue }
            // A description keeps the lines its page reading kept, which only a post on X's has.
            var preview = NetworkClient.LinkPreviewUpload(url: link, title: read.title.flatMap(LinkPreview.networkText),
                                                          description: read.description.flatMap { LinkPreview.networkText($0, lineBreaks: true) })
            if let image = read.image, let picture = await download(image) {
                preview.image = try? await client.upload(picture.data, type: picture.type).id
            }
            if !preview.isEmpty { previews.append(preview) }
        }
        guard !previews.isEmpty else { return false }
        do {
            try await client.sendPreviews(hash, previews)
            return true
        } catch {
            // An older network refuses a line break in a description: once more on one line.
            let flat = previews.map { preview in
                var flat = preview
                flat.description = preview.description.flatMap(LinkPreview.networkText)
                return flat
            }
            guard flat != previews else { return false }
            return (try? await client.sendPreviews(hash, flat)) != nil
        }
    }
}

extension NetworkImage {
    /// A picture someone else's server holds, made ready for a network: only HTTPS to a named public
    /// host, through redirects too, with no cookies, a short timeout, and at most 10 MB read.
    static func download(_ url: URL, movingLimit: Int = NetworkImage.maxBytes) async -> NetworkImage? {
        guard FeedCast.imageURL(url.absoluteString) != nil else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue("image/jpeg,image/png,image/gif,image/webp,image/*;q=0.8", forHTTPHeaderField: "accept")
        guard let (data, response) = try? await BoundedURLData.load(
            request,
            in: LinkPreview.session,
            maxBytes: maxBytes,
            overflow: .fail,
            redirect: CastImages.allowedRedirect,
            acceptStatus: { $0 == 200 },
            cacheResponse: false
        ), response.statusCode == 200 else { return nil }
        return NetworkImage(data: data, movingLimit: movingLimit)
    }
}
