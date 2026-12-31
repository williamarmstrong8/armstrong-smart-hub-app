import SwiftUI

#if os(iOS)
import AVFoundation
import Photos

// New post, laid out like Instagram's: pick, edit (InstagramEditor), caption, share. Instagram's own website does the
// posting, out of sight. If it does something unexpected it's brought up, to finish there.

enum InstagramPostKind: String, CaseIterable {
    case post, story, reel
    var title: String { switch self { case .post: "New post"; case .story: "Add to story"; case .reel: "New reel" } }
    var videos: Bool { self == .reel }
}

struct InstagramFile { var url: URL; var type: String }

/// Your photos, or your videos. Read in the background and remembered, so the page opens with them already there.
@MainActor @Observable
final class InstagramLibrary {
    struct Album: Identifiable { var id: String; var name: String; var count: Int; var collection: PHAssetCollection }
    private struct Shelf { var recents: PHFetchResult<PHAsset>?; var albums: [Album] = [] }
    private(set) var allowed: Bool?
    /// The album chosen. Nil is Recents, which is everything.
    private(set) var album: Album?
    private(set) var assets: PHFetchResult<PHAsset>?
    /// Goes up when `assets` changes.
    private(set) var version = 0
    private(set) var videos = false
    private var shelves: [Bool: Shelf] = [:]
    var albums: [Album] { shelves[videos]?.albums ?? [] }

    private func check() {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        allowed = status == .notDetermined ? nil : status == .authorized || status == .limited
    }

    /// Reads ahead while nothing is waiting for it. Never asks for access.
    func warm() async {
        check()
        guard allowed == true else { return }
        for videos in [false, true] { await read(videos) }
    }

    func start(videos: Bool) async {
        check()
        if allowed == nil {
            _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            check()
        }
        guard allowed == true else { return }
        // What was read before shows at once. Reading again catches photos taken since.
        show(videos: videos)
        await read(videos)
        await read(!videos)
    }

    func show(videos: Bool) {
        self.videos = videos
        album = nil
        put(shelves[videos]?.recents)
    }

    func pick(_ album: Album?) {
        self.album = album
        put(album.map { InstagramExport.assets(in: $0.collection, videos) } ?? shelves[videos]?.recents)
    }

    private func put(_ new: PHFetchResult<PHAsset>?) {
        if new === assets { return }
        assets = new
        version += 1
    }

    private func read(_ videos: Bool) async {
        let recents = await Task.detached(priority: .userInitiated) { InstagramExport.recents(videos) }.value
        let old = shelves[videos]?.recents
        // The same photos as before stay put, so the grid doesn't jump.
        if old == nil || old?.count != recents.count || old?.firstObject?.localIdentifier != recents.firstObject?.localIdentifier {
            shelves[videos, default: Shelf()].recents = recents
            if videos == self.videos, album == nil { put(recents) }
        }
        // Counting every album is the slow part, and only the menu needs it.
        shelves[videos]?.albums = await Task.detached(priority: .utility) { InstagramExport.albums(videos) }.value
    }
}

/// Reading photos and videos, away from the main thread.
nonisolated enum InstagramExport {
    private static func options(_ videos: Bool) -> PHFetchOptions {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d", (videos ? PHAssetMediaType.video : .image).rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return o
    }
    static func recents(_ videos: Bool) -> PHFetchResult<PHAsset> {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: videos ? .video : .image, options: o)
    }
    static func assets(in collection: PHAssetCollection, _ videos: Bool) -> PHFetchResult<PHAsset> {
        PHAsset.fetchAssets(in: collection, options: options(videos))
    }
    /// The albums that have any of what's wanted. Recents isn't one of them.
    static func albums(_ videos: Bool) -> [InstagramLibrary.Album] {
        let smart = [PHAssetCollectionSubtype.smartAlbumFavorites, .smartAlbumSelfPortraits, .smartAlbumDepthEffect, .smartAlbumLivePhotos, .smartAlbumScreenshots]
        let found = smart.map { PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: $0, options: nil) }
            + [PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)]
        return found.flatMap { list in (0..<list.count).map { list.object(at: $0) } }.compactMap { c in
            let n = assets(in: c, videos).count
            return n > 0 ? InstagramLibrary.Album(id: c.localIdentifier, name: c.localizedTitle ?? "Album", count: n, collection: c) : nil
        }
    }

    /// A small version at once, then the good one, which may have to come from iCloud.
    static func previews(_ asset: PHAsset, _ size: CGSize, fill: Bool) -> AsyncStream<UIImage> {
        AsyncStream { more in
            let o = PHImageRequestOptions()
            o.deliveryMode = .opportunistic
            o.resizeMode = .fast
            o.isNetworkAccessAllowed = true
            let id = PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: fill ? .aspectFill : .aspectFit, options: o) { image, info in
                if let image { more.yield(image) }
                if info?[PHImageResultIsDegradedKey] as? Bool != true { more.finish() }
            }
            more.onTermination = { _ in PHImageManager.default().cancelImageRequest(id) }
        }
    }

    static func image(_ asset: PHAsset, _ size: CGSize) async -> UIImage? {
        let o = PHImageRequestOptions()
        // One answer per request, including photos that are only in iCloud.
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        return await withCheckedContinuation { done in
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: o) { image, _ in
                done.resume(returning: image)
            }
        }
    }

    static func video(_ asset: PHAsset) async -> InstagramFile? {
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.deliveryMode = .highQualityFormat
        let session: AVAssetExportSession? = await withCheckedContinuation { done in
            PHImageManager.default().requestExportSession(forVideo: asset, options: o, exportPreset: AVAssetExportPreset1920x1080) { s, _ in
                done.resume(returning: s)
            }
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
        guard let session, (try? await session.export(to: url, as: .mp4)) != nil else { return nil }
        return InstagramFile(url: url, type: "video/mp4")
    }
}

struct InstagramNewPost: View {
    let tabs: InstagramTabs
    /// True if a post may have been shared, and still be uploading.
    let done: (Bool) -> Void
    @State private var kind = InstagramPostKind.post
    @State private var picked: [PHAsset] = []
    @State private var several = false
    /// Taken just now with the camera.
    @State private var taken: UIImage?
    @State private var camera = false
    @State private var site: InstagramSite?
    @State private var step = Step.picking
    @State private var problem = ""
    @State private var drafts: [InstagramDraft] = []
    @State private var ratio = InstagramRatio.original
    @State private var caption = ""
    @FocusState private var typing: Bool
    /// What `site` was opened for.
    @State private var opened: Opened?
    /// The preview is small, to give the gallery room.
    @State private var small = false
    @State private var width: CGFloat = 400
    @Namespace private var glass
    private enum Step { case picking, editor, caption, sending, site, failed }
    private struct Opened: Equatable { var kind: InstagramPostKind; var desktop: Bool }
    private var library: InstagramLibrary { tabs.library }
    /// Instagram's phone website takes one photo. Its computer one takes several, and videos.
    private var needs: Opened { Opened(kind: kind, desktop: kind.videos || picked.count > 1) }
    /// Instagram's own limit on the web.
    private static let most = 10

    var body: some View {
        ZStack {
            if let site {
                InstagramSiteView(site: site).opacity(step == .site ? 1 : 0)
                    // Its new post pages have their own way out. A pop-up might not.
                    .overlay(alignment: .bottomTrailing) {
                        if step == .site, !site.creating { Button("Close", action: close).buttonStyle(.glass).padding(16) }
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if step == .site {
                            Text(caption.isEmpty ? "Finish on Instagram's own page." : "Finish on Instagram's own page. Your caption is copied.")
                                .font(.system(size: 13, weight: .medium)).padding(8).frame(maxWidth: .infinity).background(InstagramLook.field)
                        }
                    }
            }
            switch step {
            case .site: EmptyView()
            case .editor:
                InstagramEditor(drafts: drafts, story: kind == .story, ratio: $ratio, back: { step = .picking },
                                add: kind == .post && taken == nil && drafts.count < Self.most ? { several = true; step = .picking } : nil,
                                next: { step = kind == .story ? .sending : .caption })
            default:
                VStack(spacing: 0) {
                    top
                    switch step {
                    case .picking: picker
                    case .caption: captioning
                    case .failed: failed
                    default: ProgressView("Sharing. Keep Instagram open.").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .background(InstagramLook.page.ignoresSafeArea())
            }
        }
        .foregroundStyle(InstagramLook.ink)
        .background(InstagramLook.page.ignoresSafeArea())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task { library.show(videos: kind.videos); pickFirst(); await library.start(videos: kind.videos) }
        .onChange(of: library.version) { if picked.isEmpty, taken == nil { pickFirst() } }
        // Instagram's page loads while you're still choosing, so Next doesn't wait for it.
        .task(id: needs) {
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled, [.picking, .editor, .caption].contains(step) { ready() }
        }
        .task(id: step) { if step == .sending { await send() } }
        // Shared or thrown away: the site leaves its new post pages.
        .onChange(of: site?.creating) { was, now in if step == .site, was == true, now == false { close() } }
        .onChange(of: kind) {
            several = false
            ratio = .original
            // Post and Story share the same photos, so the one picked stays.
            guard kind.videos != library.videos else { picked = Array(picked.suffix(1)); return }
            taken = nil
            picked = []
            library.show(videos: kind.videos)
            pickFirst()
        }
        .fullScreenCover(isPresented: $camera) {
            InstagramCamera { image in
                camera = false
                if let image { taken = image; picked = []; several = false }
            }
            .ignoresSafeArea()
        }
        .sensoryFeedback(.selection, trigger: picked.count)
        .sensoryFeedback(.selection, trigger: kind)
    }

    private func close() { done(step == .site) }

    private func pickFirst() { picked = library.assets?.firstObject.map { [$0] } ?? [] }

    private var top: some View {
        HStack {
            if step != .sending {
                Button { if step == .caption { step = kind.videos ? .picking : .editor } else { close() } } label: {
                    Image(systemName: step == .caption ? "chevron.left" : "xmark").font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .accessibilityLabel(step == .caption ? "Back" : "Close")
            }
            Spacer()
            if step == .picking {
                Button(action: edit) {
                    Text("Next").font(.system(size: 17, weight: .semibold)).foregroundStyle(InstagramLook.link)
                        .padding(.horizontal, 18).frame(height: 44)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .disabled(picked.isEmpty && taken == nil)
                .opacity(picked.isEmpty && taken == nil ? 0.5 : 1)
            }
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .overlay { Text(kind.title).font(.system(size: 17, weight: .semibold)) }
        .padding(.horizontal, 16).padding(.vertical, 6)
    }

    /// On to the editor. Photos already edited keep their edits. A video goes straight to its caption.
    private func edit() {
        if kind.videos { step = .caption; return }
        if let taken { drafts = [InstagramDraft(image: taken)] }
        else { drafts = picked.map { asset in drafts.first { $0.asset?.localIdentifier == asset.localIdentifier } ?? InstagramDraft(asset: asset) } }
        step = .editor
    }

    private var captioning: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            if kind.videos {
                                if let asset = picked.last { InstagramPhoto(asset: asset, size: 600, fill: true).frame(width: 150, height: 220).clipShape(.rect(cornerRadius: 12)) }
                            } else {
                                ForEach(drafts) { d in
                                    if let image = d.shown { Image(uiImage: image).resizable().scaledToFill().frame(width: 176, height: 220).clipShape(.rect(cornerRadius: 12)) }
                                }
                            }
                        }
                        .containerRelativeFrame(.horizontal, alignment: .center) { length, _ in max(length, CGFloat(drafts.count) * 184) }
                    }
                    .scrollIndicators(.hidden)
                    TextField("Add a caption...", text: $caption, axis: .vertical)
                        .font(.system(size: 16)).focused($typing).padding(.horizontal, 16)
                }
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            Button { typing = false; step = .sending } label: {
                Text("Share").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .frame(maxWidth: .infinity).frame(height: 50).background(InstagramLook.button, in: .rect(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .padding(16)
            if let me = tabs.account.me { Text("Posts to \(me)").font(.system(size: 13)).foregroundStyle(InstagramLook.soft).padding(.bottom, 8) }
        }
    }

    @ViewBuilder private var picker: some View {
        if library.allowed == false {
            ContentUnavailableView {
                Label("Photos are off", systemImage: "photo.on.rectangle")
            } description: { Text("Turn on Photos for this app in Settings to pick what to post.") } actions: {
                Button("Open Settings") { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
            }
        } else {
            VStack(spacing: 0) {
                preview
                HStack {
                    albumMenu
                    Spacer()
                    // A story and a reel take one.
                    if kind == .post {
                        Button {
                            several.toggle()
                            if !several, let last = picked.last { picked = [last] }
                        } label: {
                            Label("Select", systemImage: several ? "checkmark.square.fill" : "square.on.square")
                                .font(.system(size: 14, weight: .medium))
                                .padding(.horizontal, 14).frame(height: 36)
                                .background(several ? InstagramLook.link.opacity(0.3) : InstagramLook.field, in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16).frame(height: 56)
                grid
            }
            .overlay(alignment: .bottom) { switcher }
        }
    }

    private var preview: some View {
        Color.clear.frame(maxWidth: .infinity).frame(height: small ? width * 0.45 : width)
            .overlay {
                if let taken { Image(uiImage: taken).resizable().scaledToFit() }
                else if let asset = picked.last { InstagramPhoto(asset: asset, size: 1200, fill: false).id(asset.localIdentifier) }
                else { Text(kind.videos ? "Pick a video" : "Pick a photo").foregroundStyle(InstagramLook.soft) }
            }
            .clipped()
            .contentShape(.rect)
            .onTapGesture { small = false }
            .animation(.smooth(duration: 0.3), value: small)
    }

    private var albumMenu: some View {
        Menu {
            Button { library.pick(nil) } label: {
                Text("Recents")
                if library.album == nil { Image(systemName: "checkmark") }
            }
            ForEach(library.albums) { album in
                Button { library.pick(album) } label: {
                    Text(album.name)
                    Text(album.count.formatted())
                    if album.id == library.album?.id { Image(systemName: "checkmark") }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(library.album?.name ?? "Recents").font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 13, weight: .semibold))
            }
            .frame(minHeight: 44).contentShape(.rect)
        }
        .foregroundStyle(InstagramLook.ink)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                if !kind.videos, UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button { camera = true } label: {
                        InstagramLook.field.aspectRatio(1, contentMode: .fit).overlay { Image(systemName: "camera.fill").font(.system(size: 24)) }
                    }
                    .buttonStyle(.plain).accessibilityLabel("Take a photo")
                }
                if let assets = library.assets {
                    ForEach(0..<assets.count, id: \.self) { i in cell(assets.object(at: i)) }
                }
            }
            .id(library.album?.id)
            .padding(.bottom, 90)
        }
        .scrollIndicators(.hidden)
        .ignoresSafeArea(.container, edges: .bottom)
        // Into the gallery shrinks the preview; back at the top brings it back.
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in
            if y > 30, !small { small = true } else if y <= 0, small { small = false }
        }
        .animation(.smooth(duration: 0.3), value: small)
    }

    private func cell(_ asset: PHAsset) -> some View {
        let place = picked.firstIndex { $0.localIdentifier == asset.localIdentifier }
        return Button { tap(asset, place) } label: {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { InstagramPhoto(asset: asset, size: 300, fill: true).id(asset.localIdentifier) }
                .clipped()
                .overlay { if place != nil { Color.white.opacity(0.4) } }
                .overlay(alignment: .topTrailing) {
                    if several {
                        Text(place.map { "\($0 + 1)" } ?? "").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(place == nil ? .black.opacity(0.25) : InstagramLook.link, in: .circle)
                            .overlay { Circle().stroke(.white, lineWidth: 1.5) }
                            .padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if asset.mediaType == .video {
                        Text(Duration.seconds(asset.duration).formatted(.time(pattern: .minuteSecond)))
                            .font(.system(size: 12, weight: .medium)).foregroundStyle(.white).shadow(radius: 2).padding(6)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.mediaType == .video ? "Video" : "Photo")
        .accessibilityAddTraits(place == nil ? [] : .isSelected)
    }

    private func tap(_ asset: PHAsset, _ place: Int?) {
        taken = nil
        if !several { picked = [asset] }
        else if let place { if picked.count > 1 { picked.remove(at: place) } }
        else if picked.count < Self.most { picked.append(asset) }
    }

    private var switcher: some View {
        HStack(spacing: 0) {
            ForEach(InstagramPostKind.allCases, id: \.self) { k in
                Button { kind = k } label: {
                    Text(k.rawValue.uppercased()).font(.system(size: 14, weight: .semibold)).tracking(0.6)
                        .foregroundStyle(k == kind ? InstagramLook.ink : InstagramLook.soft)
                        .padding(.horizontal, 18).frame(height: 40)
                        .background { if k == kind { Capsule().fill(InstagramLook.ink.opacity(0.14)).matchedGeometryEffect(id: "kind", in: glass) } }
                        .contentShape(.capsule)
                }
                .accessibilityAddTraits(k == kind ? .isSelected : [])
            }
        }
        .buttonStyle(.plain)
        .padding(4)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.25), value: kind)
    }

    private var failed: some View {
        ContentUnavailableView {
            Label("\(kind.title) wasn't shared", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("Instagram's website didn't take it. Copy the details and send them to Claude to fix it.")
        } actions: {
            Button("Copy details") { UIPasteboard.general.string = problem }
            Button("Try again") { site = nil; opened = nil; step = kind.videos ? .picking : .editor }
        }
    }

    /// The site's page for what's being made, opened now unless it already is.
    @discardableResult
    private func ready() -> InstagramSite {
        if let site, opened == needs, site.problem == nil { return site }
        let new = tabs.newPost(kind, desktop: needs.desktop)
        site = new
        opened = needs
        return new
    }

    private func send() async {
        var files: [InstagramFile] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file.url) } }
        var square = false
        let wanted: Int
        if kind.videos {
            wanted = 1
            if let asset = picked.last, let file = await InstagramExport.video(asset) { files = [file] }
        } else {
            wanted = drafts.count
            await drafts.first?.load()
            // Instagram shows every photo in a post at the first one's shape.
            let shape = ratio.value(drafts.first?.base?.size ?? CGSize(width: 1, height: 1), story: kind == .story)
            square = abs(shape - 1) < 0.01
            for draft in drafts { if let file = await draft.finish(ratio: shape) { files.append(file) } }
        }
        guard !files.isEmpty, files.count == wanted else {
            problem = "Reading what you picked: \(files.count) of \(wanted) could be read."
            step = .failed
            return
        }
        let site = ready()
        if let wrong = await site.post(files) {
            problem = "\(kind.rawValue), \(files.count) files. \(wrong)"
            step = .failed
        } else if await site.share(caption: caption, square: square) {
            done(true)
        } else {
            if !caption.isEmpty { UIPasteboard.general.string = caption }
            step = .site
        }
    }
}

private struct InstagramPhoto: View {
    let asset: PHAsset
    let size: CGFloat
    let fill: Bool
    @State private var image: UIImage?
    var body: some View {
        ZStack {
            if let image {
                if fill { Image(uiImage: image).resizable().scaledToFill() } else { Image(uiImage: image).resizable().scaledToFit() }
            } else if fill { InstagramLook.field }
        }
        .task { for await new in InstagramExport.previews(asset, CGSize(width: size, height: size), fill: fill) { image = new } }
    }
}

private struct InstagramCamera: UIViewControllerRepresentable {
    let done: (UIImage?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(done) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let c = UIImagePickerController()
        c.sourceType = .camera
        c.delegate = context.coordinator
        return c
    }
    func updateUIViewController(_ c: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let done: (UIImage?) -> Void
        init(_ done: @escaping (UIImage?) -> Void) { self.done = done }
        func imagePickerController(_ c: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            done(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ c: UIImagePickerController) { done(nil) }
    }
}
#endif
