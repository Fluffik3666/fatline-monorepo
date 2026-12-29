import SwiftUI

/// Inside the system share sheet. The destination never changes implicitly, even if the main
/// app switches networks while this sheet is up.
struct ShareComposer: View {
    let destinations: [ShareDestination]
    let read: @MainActor () async throws -> ShareDestination.Payload
    let finish: (Bool) -> Void

    /// Reselecting the checked network after a lost acknowledgement must preserve the signed post.
    struct Selection {
        var host: String?
        var signed: SnapchainMessage?

        mutating func choose(_ next: String, current: String) -> Bool {
            guard next != current else { return false }
            host = next
            signed = nil
            return true
        }
    }

    @State private var selection = Selection()
    @State private var note = ""
    @State private var payload: ShareDestination.Payload?
    @State private var failure: String?
    @State private var busy = false

    private var destination: ShareDestination? {
        guard let selected = selection.host else { return destinations.first }
        return destinations.first { $0.host == selected }
    }

    var body: some View {
        GeometryReader { geometry in
            // Reserve room for both system toolbar buttons, including the wider Retry label.
            composer(titleWidth: max(FatlineStyle.compactButtonHeight,
                                     geometry.size.width - 4 * FatlineStyle.buttonHitHeight - 2 * FatlineStyle.itemGap))
        }
    }

    private func composer(titleWidth: CGFloat) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: FatlineStyle.gutter) {
                    if let destination {
                        HStack(alignment: .top, spacing: FatlineStyle.avatarGap) {
                            GeneratedPictureView(picture: GeneratedPicture(username: destination.username, fid: destination.fid),
                                                 size: FatlineStyle.avatarSize)
                                .frame(width: FatlineStyle.avatarSize, height: FatlineStyle.avatarSize)
                                .clipShape(Circle())
                            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                                Text(destination.username ?? "You").font(FatlineStyle.bodyStrong)
                                TextField("Add a note…", text: $note, axis: .vertical)
                                    .lineLimit(3...8)
                                    .font(FatlineStyle.body)
                                    .disabled(busy)
                                    .onChange(of: note) { selection.signed = nil }
                            }
                        }
                        if let payload {
                            preview(payload)
                        } else if failure == nil {
                            ProgressView("Preparing…")
                        }
                        Text("Visible to members of \(destination.title) · \(destination.host)")
                            .font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary)
                    } else {
                        ContentUnavailableView("Open Fatline first", systemImage: "person.crop.circle",
                                               description: Text("Join a network or refresh your sign-in, then share again."))
                    }
                    if let failure {
                        Text(failure).foregroundStyle(FatlineStyle.danger).font(FatlineStyle.meta)
                    }
                }
                .padding(FatlineStyle.gutter)
            }
            .background(FatlineStyle.paper)
            .foregroundStyle(FatlineStyle.ink)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { finish(false) }.disabled(busy)
                }
                ToolbarItem(placement: .principal) {
                    if let destination {
                        Menu {
                            ForEach(destinations) { entry in
                                Button {
                                    if selection.choose(entry.host, current: destination.host), payload != nil { failure = nil }
                                } label: {
                                    Label("\(entry.title) · \(entry.host)", systemImage: entry.host == destination.host ? "checkmark" : "person.2")
                                }
                            }
                        } label: {
                            HStack(spacing: FatlineStyle.castGap) {
                                Text(String(destination.title.prefix(1)).uppercased())
                                    .font(FatlineStyle.bodyStrong)
                                    .frame(width: FatlineStyle.compactButtonHeight, height: FatlineStyle.compactButtonHeight)
                                    .foregroundStyle(FatlineStyle.actionInk)
                                    .background(FatlineStyle.action, in: .rect(cornerRadius: FatlineStyle.itemGap))
                                Text(destination.title).font(FatlineStyle.bodyStrong).lineLimit(1)
                                Image(systemName: "chevron.down").font(.caption)
                            }
                            .frame(maxWidth: titleWidth)
                        }
                        .disabled(busy)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() }
                    else if destination != nil && (payload != nil || failure == nil) {
                        Button(failure == nil ? "Post" : "Retry") { post() }
                            .disabled(!canPost)
                    }
                }
            }
        }
        .tint(FatlineStyle.action)
        .interactiveDismissDisabled(busy)
        .task {
            guard payload == nil, destination != nil else { return }
            do { payload = try await read() }
            catch { failure = error.localizedDescription }
        }
    }

    @ViewBuilder private func preview(_ item: ShareDestination.Payload) -> some View {
        if let image = item.image {
            Image(decorative: image.thumbnail, scale: 1)
                .resizable().scaledToFit()
                .frame(maxHeight: FatlineStyle.pictureRowHeight)
                .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius))
        } else {
            VStack(alignment: .leading, spacing: FatlineStyle.castGap) {
                if let url = item.link {
                    if let artwork = item.artwork {
                        Image(decorative: artwork, scale: 1)
                            .resizable().scaledToFit()
                            .frame(maxHeight: FatlineStyle.pictureRowHeight)
                            .clipShape(.rect(cornerRadius: FatlineStyle.cardRadius))
                    }
                    Label(url.host ?? "Link", systemImage: "link").font(FatlineStyle.meta).foregroundStyle(FatlineStyle.secondary)
                    if let title = item.title, !title.isEmpty { Text(title).font(FatlineStyle.bodyStrong).lineLimit(3) }
                    Text(url.absoluteString).font(FatlineStyle.post).textSelection(.enabled)
                } else {
                    TextField("Shared text", text: Binding(get: { item.text }, set: { payload?.text = $0; selection.signed = nil }), axis: .vertical)
                        .disabled(busy).font(FatlineStyle.body)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(FatlineStyle.gutter)
            .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.cardRadius))
        }
    }

    private var canPost: Bool {
        guard let payload, destination != nil else { return false }
        return payload.link != nil || payload.image != nil || !payload.content(note: note).text.isEmpty
    }

    private func post() {
        guard !busy, let destination, let payload else { return }
        busy = true
        failure = nil
        Task {
            do {
                if selection.signed == nil { selection.signed = try await destination.current().prepare(payload, note: note) }
                guard let signed = selection.signed else { throw PostingError.unavailable }
                try await destination.current().post(signed)
                finish(true)
            } catch {
                failure = error.localizedDescription
                busy = false
            }
        }
    }
}
