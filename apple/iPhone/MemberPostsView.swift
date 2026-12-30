import SwiftUI

/// A sheet has its own navigation and presentations so opening a thread or picture leaves Home in place.
struct MemberPostsSheet: View {
    let fid: UInt64
    let editProfile: () -> Void
    let close: () -> Void

    @State private var path = NavigationPath()
    @State private var dialogs = NetworkPostRowDialogs()
    @State private var pictures = PictureViewerHost()
    @Namespace private var zoom
    @Environment(NetworkModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack(path: $path) {
            profile(fid)
                .navigationDestination(for: UInt64.self) { profile($0) }
                .networkRoutes { path.append($0) }
        }
        .environment(\.openMember, EnvironmentAction<UInt64>(id: zoom) { path.append($0) })
        .environment(\.openURL, OpenURLAction { url in
            guard let fid = FeedCast.member(in: url) else {
                openURL(url)
                return .handled
            }
            path.append(fid)
            return .handled
        })
        .environment(dialogs)
        .modifier(PostRowDialogsModifier(dialogs: dialogs))
        .environment(pictures)
        .environment(\.pictureViewerZoom, zoom)
        .fullScreenCover(item: $pictures.target) { target in
            PictureViewer(urls: target.urls, thumbhashes: target.thumbhashes, index: $pictures.index)
                .navigationTransition(.zoom(sourceID: CastPictureZoomID(group: target.group, index: pictures.index), in: zoom))
                .screenshotHiddenScreen()
        }
        .screenshotHiddenScreen(forNames: true)
        .presentationDetents([.large])
    }

    private func profile(_ author: UInt64) -> some View {
        MemberPostsView(fid: author, editProfile: editProfile, close: close,
                        push: { path.append($0) }, open: { path.append($0) })
            .id(model.members.filter(\.muted).map(\.fid))
            .navigationTitle(model.selected?.title ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close, action: close)
                        .accessibilityIdentifier("member-card-close")
                }
            }
    }
}

@MainActor @Observable
private final class ProfileTab {
    let kind: MemberPosts.Kind
    var content = MemberPosts()
    var position = ScrollPosition()
    var loading = false
    var problem: String?
    var gone = false
    var retryFirst = false
    var recheck = false

    init(_ kind: MemberPosts.Kind) { self.kind = kind }

    func read(_ model: NetworkModel, fid: UInt64, refresh: Bool = false, retry: Bool = false) async {
        guard !loading, !gone, !Task.isCancelled else { return }
        guard refresh || retry || (!content.loaded || content.next != nil) && problem == nil else { return }
        loading = true
        defer { loading = false }
        problem = nil
        recheck = false
        retryFirst = refresh
        // Revalidate enough pages to keep the visible anchor in a long visit. Swap only on success.
        var updated = refresh ? MemberPosts() : content
        let anchor = refresh ? position.viewID(type: String.self) : nil
        do {
            repeat {
                let count = updated.rows.count
                let page = try await model.memberPage(fid, kind: kind, cursor: updated.next)
                updated.accept(page, reset: false)
                if updated.pending {
                    problem = "Couldn’t verify some posts"
                    retryFirst = false
                    recheck = !retry
                    break
                }
                if updated.next == nil { break }
                if let anchor, anchor != "header", !updated.rows.contains(where: { $0.hash == anchor }) { continue }
                if updated.rows.count > count { break }
            } while true
            content = updated
        } catch MemberPosts.Failure.gone {
            content = MemberPosts()
            gone = true
        } catch is CancellationError {
            return
        } catch {
            problem = (error as? URLError)?.code == .notConnectedToInternet ? "You’re offline" : "Couldn’t load \(kind.rawValue)"
        }
    }
}

private struct MemberPostsView: View {
    let fid: UInt64
    let editProfile: () -> Void
    let close: () -> Void
    let push: (UInt64) -> Void
    let open: (NetworkRoute) -> Void

    @Environment(NetworkModel.self) private var model
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL
    @State private var posts = ProfileTab(.posts)
    @State private var replies = ProfileTab(.replies)
    @State private var kind = MemberPosts.Kind.posts
    @State private var returning = false
    @State private var removed = Set<String>()

    private var tab: ProfileTab { kind == .posts ? posts : replies }
    private var member: NetworkMember? { (model.ownFID == fid ? model.you : nil) ?? model.member(fid: fid) }
    private var muted: Bool { member?.muted == true }

    var body: some View {
        Group {
            if posts.gone || replies.gone || (member == nil && !model.members.isEmpty) {
                note("This member is no longer here.")
            } else {
                timeline(tab)
                    .onDisappear { returning = true }
                    .task(id: kind) {
                        let selected = tab
                        let refresh = returning
                        returning = false
                        if !muted && (refresh || !selected.content.loaded) {
                            await selected.read(model, fid: fid, refresh: refresh)
                        }
                    }
                    .onChange(of: phase) { _, value in
                        if value == .active && !muted { Task { await tab.read(model, fid: fid, refresh: true) } }
                    }
                    .onChange(of: model.lastDeletedPost) { _, hash in
                        if let hash { removed.insert(hash) }
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(FatlineStyle.paper)
        .foregroundStyle(FatlineStyle.ink)
        .screenshotHiddenScreen(forNames: true)
    }

    private func timeline(_ selected: ProfileTab) -> some View {
        @Bindable var selected = selected
        let rows = selected.content.rows.filter { !removed.contains($0.hash) }
        return ScrollView {
            LazyVStack(spacing: 0) {
                VStack(spacing: 0) {
                    NetworkMemberCard(fid: fid, editProfile: editProfile, closeProfile: close)
                    if !muted { tabs }
                }
                .id("header")
                if muted {
                    note("Unmute to see their posts and replies.")
                } else {
                    ForEach(rows) { post in
                        VStack(spacing: 0) {
                            NetworkPostRow(post: post, open: {
                                open(.thread(post, lit: post.parent == nil ? nil : post.hash))
                            }, reply: {
                                open(post.parent == nil ? .thread(post) : .reply(post, answering: true))
                            }, liked: {
                                await selected.read(model, fid: fid, refresh: true)
                            })
                            .environment(\.profileQuote, true)
                            FatlineDivider(color: FatlineStyle.quiet)
                        }
                        .onAppear {
                            if rows.suffix(5).contains(where: { $0.hash == post.hash }) {
                                Task { await selected.read(model, fid: fid) }
                            }
                        }
                    }
                    footer(selected, empty: rows.isEmpty)
                }
            }
            .scrollTargetLayout()
        }
        .scrollPosition($selected.position)
        .refreshable { if !muted { await selected.read(model, fid: fid, refresh: true) } }
        .environment(\.openMember, EnvironmentAction(id: ObjectIdentifier(selected)) { visit($0, in: selected) })
        .environment(\.openURL, OpenURLAction { url in
            guard let author = FeedCast.member(in: url) else {
                openURL(url)
                return .handled
            }
            visit(author, in: selected)
            return .handled
        })
    }

    private func visit(_ author: UInt64, in selected: ProfileTab) {
        if author == fid { selected.position.scrollTo(edge: .top) }
        else { push(author) }
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(MemberPosts.Kind.allCases, id: \.self) { option in
                Button {
                    kind = option
                } label: {
                    Text(option == .posts ? "Posts" : "Replies")
                        .font(FatlineStyle.bodyStrong)
                        .foregroundStyle(option == kind ? FatlineStyle.ink : FatlineStyle.secondary)
                        .frame(minHeight: FatlineStyle.buttonHitHeight)
                        .overlay(alignment: .bottom) {
                            if option == kind { Capsule().frame(height: FatlineStyle.profileTabIndicator) }
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
            }
        }
        .background(alignment: .bottom) { FatlineDivider() }
    }

    @ViewBuilder private func footer(_ selected: ProfileTab, empty: Bool) -> some View {
        if let problem = selected.problem {
            VStack(spacing: FatlineStyle.itemGap) {
                note(problem)
                Button("Try again") {
                    Task { await selected.read(model, fid: fid, refresh: selected.retryFirst, retry: true) }
                }
                .font(FatlineStyle.bodyStrong)
                .frame(minHeight: FatlineStyle.buttonHitHeight)
            }
            .task(id: selected.recheck) {
                guard selected.recheck else { return }
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                // Removing the error footer must not cancel the read it just started.
                Task { await selected.read(model, fid: fid, retry: true) }
            }
        } else if selected.loading || !selected.content.loaded {
            ThreadSkeletonRow()
            if empty { ThreadSkeletonRow() }
        } else if empty && selected.content.next == nil {
            VStack(spacing: FatlineStyle.itemGap) {
                Text("No \(kind.rawValue) here yet").font(FatlineStyle.bodyStrong)
                if let retention = model.retention, retention != "forever" {
                    Text("This network keeps posts for \(retention).")
                        .font(FatlineStyle.meta)
                        .foregroundStyle(FatlineStyle.secondary)
                }
            }
            .padding(FatlineStyle.sectionGap)
        } else if selected.content.next != nil {
            ProgressView().onAppear { Task { await selected.read(model, fid: fid) } }
        }
    }

    private func note(_ text: String) -> some View {
        Text(verbatim: text)
            .font(FatlineStyle.body)
            .foregroundStyle(FatlineStyle.secondary)
            .padding(FatlineStyle.sectionGap)
    }
}
