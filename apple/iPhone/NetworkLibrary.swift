import SwiftUI

/// Only references are saved. Opening Saved rechecks membership, mutes, expiry and signatures.
/// Search's recent searches live here too: on this iPhone only, per member, gone with Saved at sign-out.
@MainActor @Observable
final class NetworkBookmarks {
    struct Change {
        let id = UUID()
        let removed: Bool
        let previous: [String]
    }
    private(set) var hashes: [String] = []
    private(set) var change: Change?
    private(set) var revision = 0
    /// What you searched for here, newest first.
    private(set) var searches: [String] = []
    func invalidateResults() { revision += 1 }
    @ObservationIgnored private var key: String?
    @ObservationIgnored private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private static var prefix: String { "networkBookmarks" + DevProfile.suffix + "/" }
    /// Under the member's key, so `forget` takes them with Saved.
    private static let searchesSuffix = "/searches"
    static let searchesKept = 5
    func select(_ member: NetworkMembership?) {
        let next = member.flatMap { $0.status == .approved ? Self.prefix + $0.host + "/" + String($0.fid) : nil }
        guard next != key else { return }
        change = nil
        InlinePlayback.shared.reset()
        key = next
        hashes = next.flatMap { defaults.stringArray(forKey: $0) } ?? []
        searches = next.flatMap { defaults.stringArray(forKey: $0 + Self.searchesSuffix) } ?? []
    }

    /// Keeps a search you ran or opened a result from, first, once.
    func remember(search: String) {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key, !term.isEmpty else { return }
        searches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        searches.insert(term, at: 0)
        searches = Array(searches.prefix(Self.searchesKept))
        defaults.set(searches, forKey: key + Self.searchesSuffix)
    }

    func forget(search: String) {
        guard let key else { return }
        searches.removeAll { $0 == search }
        defaults.set(searches, forKey: key + Self.searchesSuffix)
    }

    func forget(_ host: String? = nil) {
        let prefix = Self.prefix + (host.map { $0 + "/" } ?? "")
        for name in defaults.dictionaryRepresentation().keys where name.hasPrefix(prefix) { defaults.removeObject(forKey: name) }
        if key?.hasPrefix(prefix) == true { select(nil) }
    }

    func toggle(_ hash: String) {
        guard let key else { return }
        let removed = hashes.contains(hash)
        change = Change(removed: removed, previous: hashes)
        if removed { hashes.removeAll { $0 == hash } } else { hashes.insert(hash, at: 0) }
        defaults.set(hashes, forKey: key)
    }

    func undo(_ id: UUID) {
        guard let key, let change, id == change.id else { return }
        hashes = change.previous
        defaults.set(hashes, forKey: key)
        self.change = nil
    }

    func dismiss(_ id: UUID) { if change?.id == id { change = nil } }
}

struct BookmarkButton: View {
    let post: NetworkPost
    @Environment(NetworkModel.self) private var model
    var body: some View {
        if !post.isStory && !post.deleted && !post.hidden {
            let isSaved = model.bookmarks.hashes.contains(post.hash)
            Button {
                model.bookmarks.toggle(post.hash)
                Platform.haptic(.pick)
            } label: {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(FatlineStyle.actionGlyph)
                    .foregroundStyle(isSaved ? FatlineStyle.action : FatlineStyle.tertiary)
                    .frame(width: FatlineStyle.buttonHitHeight, height: FatlineStyle.buttonHitHeight, alignment: .trailing)
                    .contentShape(.rect)
            }
            .buttonStyle(FatlinePress())
            .accessibilityLabel(isSaved ? "Remove from Saved" : "Save for later")
        }
    }
}

struct BookmarkNotice: View {
    @Environment(NetworkModel.self) private var model
    var body: some View {
        if let change = model.bookmarks.change {
            HStack(spacing: FatlineStyle.gutter) {
                Text(change.removed ? "Removed from Saved" : "Saved privately")
                Button("Undo") { model.bookmarks.undo(change.id) }.fontWeight(.semibold)
            }
            .font(FatlineStyle.body)
            .padding(.horizontal, FatlineStyle.gutter)
            .frame(minHeight: FatlineStyle.buttonHitHeight)
            .foregroundStyle(FatlineStyle.actionInk)
            .background(FatlineStyle.action, in: RoundedRectangle(cornerRadius: FatlineStyle.cardRadius, style: .continuous))
            .task(id: change.id) {
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                model.bookmarks.dismiss(change.id)
            }
        }
    }
}

extension NetworkClient {
    struct Matches: Decodable, Sendable {
        var posts: [NetworkPost]
        let next: String?
    }
    func findPosts(_ query: PostFilters, cursor: String?, hashes: [String]?) async throws -> Matches {
        var params: [String: Any] = ["q": query.text, "media": query.media]
        params["author"] = query.author
        params["hashes"] = hashes
        params["cursor"] = cursor
        var page: Matches = try await call("POST", "search", json: params)
        let posts = NetworkPost.kept(page.posts, limit: NetworkLimits.page)
        let check = await NetworkSignatures.shared.check(posts, client: self)
        page.posts = check.shown(posts).filter { !$0.deleted && !$0.hidden && !$0.isStory && (hashes?.contains($0.hash) ?? true) }
        return page
    }
}

struct PostFilters: Equatable, Sendable {
    var text = ""
    var author: UInt64?
    var media = false
    var saved = false

    /// Nothing to search for yet: no words and no filter.
    var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && author == nil && !media && !saved }

    /// The filters as the search field's tokens: who, then Photos and video, then Saved.
    var tokens: [PostToken] {
        get { (author.map { [.author($0)] } ?? []) + (media ? [.media] : []) + (saved ? [.saved] : []) }
        set {
            author = newValue.lazy.compactMap { token -> UInt64? in
                if case .author(let fid) = token { return fid }
                return nil
            }.last
            media = newValue.contains(.media)
            saved = newValue.contains(.saved)
        }
    }
}

/// A filter, shown as a token in the search field.
enum PostToken: Hashable, Identifiable, Sendable {
    case author(UInt64)
    case media
    case saved
    var id: Self { self }
}

/// Saved, or Search. Search is the system's own field, as Notes has it: it opens with the keyboard up, Recent
/// and Suggested under it until there's something to look for, and its filters are tokens in the field. Its X
/// goes back to where it opened.
struct NetworkLibrary: View {
    let savedOnly: Bool
    let host: String
    /// The field in the bottom bar, opened on arrival, and closing goes back. Off in iPhone Duo's split, where
    /// Search is a tab and the system puts the field under its title.
    var bottomSearch = false
    @Binding var position: ScrollPosition
    let open: (NetworkPost) -> Void
    @Environment(NetworkModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var filters = PostFilters()
    @State private var posts: [NetworkPost] = []
    @State private var busy = true
    @State private var error: String?
    @State private var cursor: String?
    @State private var offset = 0
    @State private var epoch = 0
    @State private var lastFilters: PostFilters?
    /// The search is active: the field is open, with its X.
    @State private var searching = false
    @FocusState private var fieldFocused: Bool
    /// Suggested's From a member: every member, to pick one.
    @State private var picking = false
    /// Opened once, so coming back from a post doesn't bring the keyboard up again.
    @State private var arrived = false
    /// A result is opening, which may end the search on its way out; that isn't the X.
    @State private var leaving = false
    /// The words the posts showing were found with, marked in them.
    @State private var found = ""
    private var expiry: Int64? { posts.compactMap(\.ends).min() }
    private let pageSize = 50
    private var saved: [String]? { savedOnly || filters.saved ? model.bookmarks.hashes : nil }
    private var hasMore: Bool { saved.map { offset < $0.count } ?? (cursor != nil) }
    /// Search with nothing to look for shows Recent and Suggested, not posts.
    private var starting: Bool { !savedOnly && filters.isEmpty }
    private var networkName: String { model.memberships.first { $0.host == host }?.title ?? host }

    var body: some View {
        if savedOnly {
            list
        } else if bottomSearch {
            searchable(list)
                // Keep the title, Back and the list in place as the bottom field takes focus.
                .searchPresentationToolbarBehavior(.avoidHidingContent)
                .toolbar { DefaultToolbarItem(kind: .search, placement: .bottomBar) }
        } else {
            // Asked for by name: left to itself, iOS 27.2 shows no field at all in Duo's open split.
            searchable(list, placement: .navigationBarDrawer(displayMode: .always))
        }
    }

    private func searchable(_ content: some View, placement: SearchFieldPlacement = .automatic) -> some View {
        content
            .searchable(text: $filters.text, tokens: $filters.tokens, isPresented: $searching,
                        placement: placement, prompt: Text("Search \(networkName)")) { token in tokenLabel(token) }
            .searchFocused($fieldFocused)
            .onSubmit(of: .search) { model.bookmarks.remember(search: filters.text) }
            .onAppear {
                leaving = false
                guard bottomSearch, !arrived else { return }
                arrived = true
                searching = true
            }
            .onChange(of: searching) { _, active in
                if !active, bottomSearch, !leaving { dismiss() }
            }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if savedOnly, !posts.isEmpty {
                    Text("Only you · On this iPhone").font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary).padding(FatlineStyle.gutter)
                }
                if starting {
                    if picking { memberPicker } else { start }
                } else {
                    if !savedOnly { memberSuggestions }
                    results
                }
            }
        }
        .environment(\.autoplayInlineLoops, savedOnly)
        .scrollPosition($position)
        // A scroll puts the keyboard away, as Notes' search does.
        .scrollDismissesKeyboard(savedOnly ? .interactively : .immediately)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable { await load() }
        .foregroundStyle(FatlineStyle.ink)
        .background(FatlineStyle.paper)
        .networkTitle(savedOnly ? "Saved" : "Search")
        .task(id: filters) {
            if lastFilters != filters {
                posts = []
                position.scrollTo(edge: .top)
                lastFilters = filters
            }
            if !filters.isEmpty { picking = false }
            busy = !starting
            epoch += 1
            guard !starting else { return }
            if !filters.text.isEmpty {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
            await load()
        }
        .onChange(of: saved) { before, after in
            guard before != nil, let after else { return }
            let keep = Set(after)
            posts.removeAll { !keep.contains($0.hash) }
            Task { await load() }
        }
        .onChange(of: model.bookmarks.revision) {
            posts = []
            Task { await load() }
        }
        .task(id: expiry) {
            guard let expiry else { return }
            let seconds = Double(expiry) - Date.now.timeIntervalSince1970
            if seconds > 0 {
                do { try await Task.sleep(for: .seconds(min(seconds, 86_400))) } catch { return }
            }
            let now = Int64(Date.now.timeIntervalSince1970)
            posts.removeAll { ($0.ends ?? .max) <= now }
        }
    }

    // MARK: Before there's anything to look for

    /// Recent searches, then Suggested: the filters, each a tap from being a token.
    @ViewBuilder private var start: some View {
        let recent = model.bookmarks.searches
        if !recent.isEmpty {
            header("Recent")
            ForEach(recent, id: \.self) { term in
                Button {
                    filters.text = term
                    fieldFocused = false
                } label: {
                    HStack(spacing: FatlineStyle.avatarGap) {
                        Image(systemName: "clock")
                            .font(FatlineStyle.rowGlyph)
                            .foregroundStyle(FatlineStyle.secondary)
                            .frame(width: FatlineStyle.avatarSize)
                        Text(verbatim: term)
                            .font(FatlineStyle.body)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, FatlineStyle.gutter)
                    .frame(minHeight: FatlineStyle.buttonHitHeight)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Remove from recent", systemImage: "trash", role: .destructive) {
                        model.bookmarks.forget(search: term)
                    }
                }
            }
            Color.clear.frame(height: FatlineStyle.sectionGap - FatlineStyle.itemGap)
        }
        header("Suggested")
        VStack(spacing: 0) {
            suggestion("Photos and video", systemImage: "photo") { filters.media = true }
            Divider().padding(.leading, FatlineStyle.textColumn - FatlineStyle.gutter)
            suggestion("Saved", systemImage: "bookmark") { filters.saved = true }
            Divider().padding(.leading, FatlineStyle.textColumn - FatlineStyle.gutter)
            suggestion("From a member", systemImage: "person", more: true) { picking = true }
        }
        .background(FatlineStyle.quiet, in: .rect(cornerRadius: FatlineStyle.searchCardRadius))
        .padding(.horizontal, FatlineStyle.gutter)
        .padding(.top, FatlineStyle.castGap)
    }

    private func suggestion(_ title: LocalizedStringKey, systemImage: String, more: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button {
            Platform.haptic(.pick)
            action()
        } label: {
            HStack(spacing: FatlineStyle.searchCardGap) {
                Image(systemName: systemImage)
                    .font(FatlineStyle.rowGlyph)
                    .frame(width: FatlineStyle.searchCardGlyph)
                HStack(spacing: FatlineStyle.itemGap) {
                    Text(title).font(FatlineStyle.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if more {
                        Image(systemName: "chevron.right")
                            .font(FatlineStyle.metaStrong)
                            .foregroundStyle(FatlineStyle.tertiary)
                    }
                }
            }
            .padding(.leading, FatlineStyle.searchCardInset)
            .padding(.trailing, FatlineStyle.gutter)
            .frame(height: FatlineStyle.searchCardRow)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// From a member: every member by username, and Cancel back to Suggested.
    @ViewBuilder private var memberPicker: some View {
        header("From")
            .overlay(alignment: .bottomTrailing) {
                // A full 44 point target that doesn't make the header taller than Recent's or Suggested's.
                Button("Cancel") { picking = false }
                    .font(FatlineStyle.metaStrong)
                    .foregroundStyle(FatlineStyle.ink)
                    .frame(minHeight: FatlineStyle.buttonHitHeight)
                    .padding(.vertical, (FatlineStyle.searchHeaderHeight - FatlineStyle.buttonHitHeight) / 2)
                    .padding(.trailing, FatlineStyle.gutter)
            }
        ForEach(model.members.sorted { $0.handle.localizedStandardCompare($1.handle) == .orderedAscending }) { member in
            memberRow(member, title: member.handle)
        }
    }

    // MARK: Looking

    /// A name as you type it: up to three members, each a tap from being the From token.
    @ViewBuilder private var memberSuggestions: some View {
        let typed = filters.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matches: [NetworkMember] = filters.author != nil || typed.count < 2 ? [] : Array(model.members.filter { member in
            !member.muted && (member.handle.lowercased().hasPrefix(typed)
                || member.displayName.lowercased().split { $0 == " " || $0 == "-" }.contains { $0.hasPrefix(typed) })
        }.prefix(3))
        if !matches.isEmpty {
            header("Members")
            ForEach(matches) { member in
                memberRow(member, title: "Posts from \(member.handle)", clearsText: true)
            }
        }
    }

    private func memberRow(_ member: NetworkMember, title: String, clearsText: Bool = false) -> some View {
        let picture = member.avatar.flatMap { FeedCast.networkMediaURL($0, host: host) }
        return Button {
            Platform.haptic(.pick)
            if clearsText { filters.text = "" }
            filters.author = member.fid
            picking = false
        } label: {
            HStack(spacing: FatlineStyle.avatarGap) {
                CastAvatar(url: picture, handle: member.handle, size: FatlineStyle.searchMemberPicture,
                           generated: GeneratedPicture(username: member.username, fid: member.fid))
                    .frame(width: FatlineStyle.avatarSize)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: title).font(FatlineStyle.body).lineLimit(1)
                    if !member.displayName.isEmpty, member.displayName != member.handle {
                        Text(verbatim: member.displayName).font(FatlineStyle.meta)
                            .foregroundStyle(FatlineStyle.secondary).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, FatlineStyle.gutter)
            .frame(minHeight: FatlineStyle.drawerRowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var results: some View {
        if !savedOnly, !posts.isEmpty {
            header(posts.count == 1 && !hasMore ? "1 post" : "\(posts.count)\(hasMore ? "+" : "") posts")
        }
        ForEach(posts) { post in
            NetworkPostRow(post: post, saysReplyingTo: true, open: { show(post) }, liked: { await load() })
                .environment(\.castHighlight, found)
            Divider()
        }
        if busy { ProgressView().frame(maxWidth: .infinity).padding(FatlineStyle.gutter) }
        else if let error {
            ContentUnavailableView {
                Label("Couldn’t load posts", systemImage: "wifi.exclamationmark")
            } description: { Text(error) } actions: {
                Button("Try again") { Task { await load() } }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule)
            }
        } else if hasMore {
            Button("Load more") { Task { await load(more: true) } }
                .frame(maxWidth: .infinity, minHeight: FatlineStyle.buttonHitHeight)
        } else if posts.isEmpty {
            if savedOnly {
                Text("Tap the bookmark on a post to save it privately on this iPhone.")
                    .font(FatlineStyle.body)
                    .foregroundStyle(FatlineStyle.secondary)
                    .lineSpacing(FatlineStyle.bodyLineSpacing)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(FatlineStyle.gutter)
            } else {
                let filtered = filters.author != nil || filters.media || filters.saved
                ContentUnavailableView {
                    Label("No posts found", systemImage: "magnifyingglass")
                } description: {
                    Text(filtered ? "Try another word or remove a filter." : "Try another word.")
                } actions: {
                    if filtered {
                        Button("Remove filters") { filters.tokens = [] }
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                    }
                }
            }
        }
    }

    // MARK: Parts

    private func header(_ text: LocalizedStringKey) -> some View {
        sectionName(text).padding(.horizontal, FatlineStyle.gutter).padding(.top, FatlineStyle.itemGap)
    }

    private func sectionName(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(FatlineStyle.metaStrong)
            .foregroundStyle(FatlineStyle.secondary)
            .frame(maxWidth: .infinity, minHeight: FatlineStyle.searchHeaderHeight, alignment: .leading)
    }

    @ViewBuilder private func tokenLabel(_ token: PostToken) -> some View {
        switch token {
        case .author(let fid): Label(model.member(fid: fid)?.handle ?? "Member", systemImage: "person")
        case .media: Label("Photos and video", systemImage: "photo")
        case .saved: Label("Saved", systemImage: "bookmark")
        }
    }

    /// Opens a result. What you searched for goes to Recent.
    private func show(_ post: NetworkPost) {
        if !savedOnly {
            leaving = true
            model.bookmarks.remember(search: filters.text)
        }
        open(post)
    }

    private func load(more: Bool = false) async {
        guard model.selectedHost == host else { return }
        epoch += 1
        let id = epoch, query = filters
        guard !starting else { busy = false; return }
        busy = true
        error = nil
        defer { if epoch == id { busy = false } }
        let start = more ? offset : 0
        let hashes = saved.map { Array($0.dropFirst(start).prefix(pageSize)) }
        let after = more ? cursor : nil
        do {
            if hashes?.isEmpty == true { posts = []; offset = 0; cursor = nil; return }
            let page = try await model.signedIn(host) { try await $0.findPosts(query, cursor: after, hashes: hashes) }
            guard id == epoch, model.selectedHost == host, query == filters, !Task.isCancelled else { return }
            var seen = Set<String>()
            posts = ((more ? posts : []) + page.posts).filter { seen.insert($0.hash).inserted }
            found = savedOnly ? "" : query.text
            cursor = page.next
            offset = start + (hashes?.count ?? 0)
        } catch {
            if !Task.isCancelled && id == epoch { self.error = error.localizedDescription }
        }
    }
}
