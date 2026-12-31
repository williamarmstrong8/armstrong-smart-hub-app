import SwiftUI

#if os(iOS)
import AVFoundation

// Someone's posts as one feed, opened from a post on their profile, like Instagram's app. The website shows one at a time.

struct InstagramPost: Decodable, Identifiable {
    struct Media: Decodable { var image, video: URL?; var ratio: Double }
    var id, code, username: String
    var face: URL?
    var `where`: String?
    var caption: String
    /// Nil when the owner hides it.
    var likes: Int?
    var comments: Int
    var liked, saved: Bool
    var at: Double
    var media: [Media]
}

@MainActor @Observable
final class InstagramFeed {
    let username: String
    /// The post that was tapped.
    let start: String
    private(set) var posts: [InstagramPost] = []
    private(set) var ready = false
    /// There may be more to load.
    private(set) var more = true
    @ObservationIgnored private var next: String?
    /// The profile page the post was tapped on. It already has these posts, and can load more.
    @ObservationIgnored private weak var page: InstagramSite?
    @ObservationIgnored private var fromPage = false
    @ObservationIgnored private var owner: String?
    @ObservationIgnored private var busy = false
    @ObservationIgnored private weak var tabs: InstagramTabs?

    init(username: String, start: String, tabs: InstagramTabs, page: InstagramSite?) {
        self.username = username
        self.start = start
        self.tabs = tabs
        self.page = page
    }

    /// Loads down to the post that was tapped. False if it can't be found, so the website's page of it opens instead.
    func load() async -> Bool {
        if let had = await held(), had.contains(where: { $0.code == start }) {
            posts = had
            fromPage = true
            ready = true
            return true
        }
        for _ in 0..<15 {
            guard await ask() else { return false }
            if posts.contains(where: { $0.code == start }) { ready = true; return true }
            if next == nil { return false }
        }
        return false
    }

    /// Older posts, for the end of the list.
    func loadMore() async {
        guard !busy, more else { return }
        busy = true
        defer { busy = false }
        if fromPage {
            _ = try? await page?.web.callAsyncJavaScript("return await __hubMore(username)", arguments: ["username": username], contentWorld: .page)
            if add(await held() ?? []) { return }
            // The page has no more, or isn't saying. Instagram is asked itself, past the ones already here.
            fromPage = false
        }
        repeat {
            let before = posts.count
            guard await ask() else { break }
            if posts.count > before { more = next != nil; return }
        } while next != nil && !Task.isCancelled
        if !Task.isCancelled { more = false }
    }

    private func held() async -> [InstagramPost]? {
        guard let text = try? await page?.web.callAsyncJavaScript("return __hubHave(username)", arguments: ["username": username], contentWorld: .page) as? String else { return nil }
        return try? JSONDecoder().decode([InstagramPost].self, from: Data(text.utf8))
    }

    private func ask() async -> Bool {
        struct Page: Decodable { var posts: [InstagramPost]; var id, next: String? }
        guard let text = await tabs?.ask("return await __hubPosts(username, id, next)",
                                         ["username": username, "id": owner ?? NSNull(), "next": next ?? NSNull()]),
              let page = try? JSONDecoder().decode(Page.self, from: Data(text.utf8)) else { return false }
        add(page.posts)
        owner = page.id ?? owner
        next = page.next
        return true
    }

    @discardableResult
    private func add(_ new: [InstagramPost]) -> Bool {
        let had = Set(posts.map(\.code)), more = new.filter { !had.contains($0.code) }
        posts += more
        return !more.isEmpty
    }

    /// Puts the profile page back where it was.
    func closed() { page?.web.evaluateJavaScript("window.__hubBack && __hubBack()") }

    func like(_ post: InstagramPost, _ on: Bool) {
        change(post, on ? "like" : "unlike") { $0.liked = on; if let n = $0.likes { $0.likes = max(0, n + (on ? 1 : -1)) } }
    }
    func save(_ post: InstagramPost, _ on: Bool) { change(post, on ? "save" : "unsave") { $0.saved = on } }

    /// Shows it at once, and puts it back if Instagram says no.
    private func change(_ post: InstagramPost, _ what: String, _ edit: (inout InstagramPost) -> Void) {
        guard let i = posts.firstIndex(where: { $0.id == post.id }) else { return }
        let before = posts[i]
        edit(&posts[i])
        Task {
            if await tabs?.does("return await __hubDo(id, what)", ["id": post.id, "what": what]) == true { return }
            if let i = posts.firstIndex(where: { $0.id == post.id }) { posts[i] = before }
        }
    }
}

struct InstagramFeedView: View {
    let feed: InstagramFeed
    let tabs: InstagramTabs
    /// This feed is what's showing, so its videos may play.
    let active: Bool
    /// `true` slides it away; `false` when a swipe already has.
    let close: (Bool) -> Void
    let open: (String) -> Void
    @State private var at: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { close(true) } label: { Image(systemName: "chevron.left").font(.system(size: 20, weight: .semibold)).frame(width: 44, height: 44).contentShape(.rect) }
                    .buttonStyle(.plain).accessibilityLabel("Back")
                Spacer()
            }
            .overlay {
                VStack(spacing: 0) {
                    Text(feed.username).font(.system(size: 12, weight: .medium)).foregroundStyle(InstagramLook.soft)
                    Text("Posts").font(.system(size: 17, weight: .semibold))
                }
            }
            .padding(.horizontal, 4).frame(height: InstagramLook.headerHeight)
            if feed.ready { list } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .foregroundStyle(InstagramLook.ink)
        .background(InstagramLook.page.ignoresSafeArea())
        .modifier(InstagramCloseSwipe { close(false) })
        .task {
            guard !feed.ready else { return }
            at = feed.start
            if await !feed.load(), !Task.isCancelled { close(false); open("/p/\(feed.start)/") }
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 20) {
                ForEach(feed.posts, id: \.code) { post in
                    InstagramPostView(post: post, feed: feed, tabs: tabs, active: active, open: open)
                }
                if feed.more { ProgressView().padding(24).task(id: feed.posts.count) { await feed.loadMore() } }
            }
            .scrollTargetLayout()
            .padding(.bottom, InstagramLook.barHeight + 12)
        }
        // Starts at the post that was tapped, with newer ones above it.
        .scrollPosition(id: $at, anchor: .top)
        .scrollIndicators(.hidden)
        .ignoresSafeArea(.container, edges: .bottom)
    }
}

private struct InstagramPostView: View {
    let post: InstagramPost
    let feed: InstagramFeed
    let tabs: InstagramTabs
    let active: Bool
    let open: (String) -> Void
    @State private var page: Int? = 0
    @State private var seen = false
    @State private var whole = false
    @State private var heart = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                InstagramFace(url: post.face, size: 32)
                VStack(alignment: .leading, spacing: 0) {
                    Text(post.username).font(.system(size: 14, weight: .semibold))
                    if let place = post.where { Text(place).font(.system(size: 12)).foregroundStyle(InstagramLook.soft) }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 12)
            media
            actions
            VStack(alignment: .leading, spacing: 4) {
                if let likes = post.likes, likes > 0 {
                    Text("\(likes.formatted()) \(likes == 1 ? "like" : "likes")").font(.system(size: 14, weight: .semibold))
                }
                if !post.caption.isEmpty {
                    Text("\(Text(post.username).fontWeight(.semibold)) \(post.caption)")
                        .font(.system(size: 14)).lineLimit(whole ? nil : 2)
                        .onTapGesture { whole = true }
                }
                if post.comments > 0 {
                    Button("View \(post.comments == 1 ? "1 comment" : "all \(post.comments.formatted()) comments")") { open("/p/\(post.code)/comments/") }
                        .buttonStyle(.plain).font(.system(size: 14)).foregroundStyle(InstagramLook.soft)
                }
                Text(Date(timeIntervalSince1970: post.at).formatted(.relative(presentation: .named)))
                    .font(.system(size: 12)).foregroundStyle(InstagramLook.soft)
            }
            .padding(.horizontal, 12)
        }
        .onScrollVisibilityChange(threshold: 0.5) { seen = $0 }
        .sensoryFeedback(.impact(weight: .light), trigger: heart)
    }

    private var media: some View {
        // Instagram shows everything in a post at the first one's shape, from 1.91:1 to 3:4.
        let ratio = min(1.91, max(0.75, post.media.first?.ratio ?? 1))
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(post.media.indices, id: \.self) { i in
                    Color.clear
                        .overlay {
                            AsyncImage(url: post.media[i].image) { $0.resizable().scaledToFill() } placeholder: { InstagramLook.field }
                        }
                        .overlay {
                            if let video = post.media[i].video {
                                InstagramClip(url: video, playing: active && seen && (page ?? 0) == i, sound: tabs.sound)
                            }
                        }
                        .clipped()
                        .overlay(alignment: .bottomTrailing) { if post.media[i].video != nil { soundButton } }
                        .containerRelativeFrame(.horizontal)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        .scrollDisabled(post.media.count < 2)
        .aspectRatio(ratio, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
            if post.media.count > 1 {
                Text("\((page ?? 0) + 1)/\(post.media.count)").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.6), in: .capsule).padding(12)
            }
        }
        .onTapGesture(count: 2) { heart += 1; if !post.liked { feed.like(post, true) } }
    }

    private var soundButton: some View {
        Button { tabs.setSound(!tabs.sound) } label: {
            Image(systemName: tabs.sound ? "speaker.wave.2.fill" : "speaker.slash.fill").font(.system(size: 12)).foregroundStyle(.white)
                .frame(width: 28, height: 28).background(.black.opacity(0.6), in: .circle)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain).padding(4)
        .accessibilityLabel(tabs.sound ? "Mute" : "Turn sound on")
    }

    private var actions: some View {
        HStack(spacing: 4) {
            button(post.liked ? "Unlike" : "Like", post.liked ? "heart.fill" : "heart", post.liked ? InstagramLook.badge : InstagramLook.ink) { heart += 1; feed.like(post, !post.liked) }
            button("Comment", "bubble.right") { open("/p/\(post.code)/comments/") }
            ShareLink(item: URL(string: "https://www.instagram.com/p/\(post.code)/")!) { icon("paperplane") }.accessibilityLabel("Share")
            Spacer()
            button(post.saved ? "Unsave" : "Save", post.saved ? "bookmark.fill" : "bookmark") { feed.save(post, !post.saved) }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
    }

    private func button(_ name: String, _ image: String, _ color: Color = InstagramLook.ink, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(image).foregroundStyle(color) }.accessibilityLabel(name)
    }
    private func icon(_ image: String) -> some View {
        Image(systemName: image).font(.system(size: 22)).frame(width: 44, height: 36).contentShape(.rect)
    }
}

/// A looping video, with sound only if it's been turned on.
private struct InstagramClip: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let sound: Bool

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var looper: AVPlayerLooper?
        let player = AVQueuePlayer()
        var ready = false
        func start(_ url: URL) {
            guard !ready else { return }
            ready = true
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            let layer = layer as? AVPlayerLayer
            layer?.videoGravity = .resizeAspectFill
            layer?.player = player
        }
    }
    func makeUIView(context: Context) -> PlayerView {
        let view = PlayerView()
        view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: PlayerView, context: Context) {
        view.player.isMuted = !sound
        if playing { view.start(url); view.player.play() } else { view.player.pause() }
    }
    static func dismantleUIView(_ view: PlayerView, coordinator: ()) { view.player.pause(); view.looper?.disableLooping() }
}

// MARK: Swiping back

/// A swipe in from the left edge. Everything else under the finger waits for it, so a scroll never steals it.
final class InstagramEdgePan: NSObject, UIGestureRecognizerDelegate {
    var begins: () -> Bool = { true }
    var moved: (CGFloat) -> Void = { _ in }
    /// Whether it went far or fast enough to go back.
    var ended: (Bool) -> Void = { _ in }
    lazy var recognizer: UIScreenEdgePanGestureRecognizer = {
        let r = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(panned))
        r.edges = .left
        r.delegate = self
        return r
    }()

    @objc private func panned(_ r: UIScreenEdgePanGestureRecognizer) {
        // Measured in the window, since the page itself moves.
        guard let window = r.view?.window else { return }
        let x = max(0, r.translation(in: window).x), speed = r.velocity(in: window).x
        switch r.state {
        case .began, .changed: moved(x)
        case .ended: ended(speed > 500 || (x > window.bounds.width * 0.35 && speed > -200))
        case .cancelled, .failed: ended(false)
        default: break
        }
    }
    func gestureRecognizerShouldBegin(_ r: UIGestureRecognizer) -> Bool { begins() }
    func gestureRecognizer(_ r: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { true }
}

/// Drags a page the app drew off to the right, showing the one under it.
private struct InstagramCloseSwipe: ViewModifier {
    let close: () -> Void
    @State private var x: CGFloat = 0
    @State private var width: CGFloat = 400

    func body(content: Content) -> some View {
        content
            .offset(x: x)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .gesture(Swipe(moved: { x = $0 }, ended: { back in
                withAnimation(.easeOut(duration: 0.22)) { x = back ? width : 0 } completion: { if back { close() } }
            }))
    }

    private struct Swipe: UIGestureRecognizerRepresentable {
        let moved: (CGFloat) -> Void
        let ended: (Bool) -> Void
        func makeCoordinator(converter: CoordinateSpaceConverter) -> InstagramEdgePan { InstagramEdgePan() }
        func makeUIGestureRecognizer(context: Context) -> UIScreenEdgePanGestureRecognizer {
            context.coordinator.moved = moved
            context.coordinator.ended = ended
            return context.coordinator.recognizer
        }
        func updateUIGestureRecognizer(_ r: UIScreenEdgePanGestureRecognizer, context: Context) {
            context.coordinator.moved = moved
            context.coordinator.ended = ended
        }
    }
}
#endif
