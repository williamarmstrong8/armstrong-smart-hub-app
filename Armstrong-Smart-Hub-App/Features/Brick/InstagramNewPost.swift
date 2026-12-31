import SwiftUI

#if os(iOS)
import AVFoundation
import Photos

// New post, laid out like Instagram's: a preview, your albums, one or several, and Post, Story or Reel. The files then
// go to Instagram's own website, which has its edit and caption pages.

enum InstagramPostKind: String, CaseIterable {
    case post, story, reel
    var title: String { switch self { case .post: "New post"; case .story: "Add to story"; case .reel: "New reel" } }
    var videos: Bool { self == .reel }
}

struct InstagramFile { var url: URL; var type: String }

@MainActor @Observable
private final class InstagramLibrary {
    struct Album: Identifiable { var id: String; var name: String; var count: Int; var collection: PHAssetCollection }
    private(set) var allowed: Bool?
    private(set) var albums: [Album] = []
    private(set) var album: Album?
    private(set) var assets: PHFetchResult<PHAsset>?
    @ObservationIgnored private var videos = false

    func start(videos: Bool) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        allowed = status == .authorized || status == .limited
        if allowed == true { show(videos: videos) }
    }

    /// The albums that have any of what's wanted, Recents first.
    func show(videos: Bool) {
        guard allowed == true else { return }
        self.videos = videos
        var all: [Album] = []
        func add(_ found: PHFetchResult<PHAssetCollection>) {
            found.enumerateObjects { c, _, _ in
                let n = PHAsset.fetchAssets(in: c, options: Self.options(videos)).count
                if n > 0 { all.append(Album(id: c.localIdentifier, name: c.localizedTitle ?? "Album", count: n, collection: c)) }
            }
        }
        for kind in [PHAssetCollectionSubtype.smartAlbumUserLibrary, .smartAlbumFavorites, .smartAlbumSelfPortraits,
                     .smartAlbumDepthEffect, .smartAlbumLivePhotos, .smartAlbumScreenshots] {
            add(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: kind, options: nil))
        }
        add(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil))
        albums = all
        pick(all.first { $0.id == album?.id } ?? all.first)
    }

    func pick(_ album: Album?) {
        self.album = album
        assets = album.map { PHAsset.fetchAssets(in: $0.collection, options: Self.options(videos)) }
    }

    private static func options(_ videos: Bool) -> PHFetchOptions {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d", (videos ? PHAssetMediaType.video : .image).rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return o
    }
}

/// Reading photos and videos, away from the main thread.
nonisolated private enum InstagramExport {
    static func image(_ asset: PHAsset, _ size: CGSize, fill: Bool) async -> UIImage? {
        let o = PHImageRequestOptions()
        // One answer per request, including photos that are only in iCloud.
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        return await withCheckedContinuation { done in
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: fill ? .aspectFill : .aspectFit, options: o) { image, _ in
                done.resume(returning: image)
            }
        }
    }

    static func file(_ asset: PHAsset) async -> InstagramFile? {
        if asset.mediaType == .video { return await video(asset) }
        // No bigger than Instagram keeps.
        guard let image = await image(asset, CGSize(width: 2048, height: 2048), fill: false) else { return nil }
        return photo(image)
    }

    /// Upright, as a JPEG.
    static func photo(_ image: UIImage) -> InstagramFile? {
        let scale = min(1, 2048 / max(image.size.width * image.scale, image.size.height * image.scale))
        let size = CGSize(width: image.size.width * image.scale * scale, height: image.size.height * image.scale * scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let data = UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.92) { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
        return (try? data.write(to: url)).map { InstagramFile(url: url, type: "image/jpeg") }
    }

    private static func video(_ asset: PHAsset) async -> InstagramFile? {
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
    let close: () -> Void
    @State private var library = InstagramLibrary()
    @State private var kind = InstagramPostKind.post
    @State private var picked: [PHAsset] = []
    @State private var several = false
    /// Taken just now with the camera.
    @State private var taken: UIImage?
    @State private var camera = false
    @State private var site: InstagramSite?
    @State private var step = Step.picking
    @State private var problem = ""
    @Namespace private var glass
    private enum Step { case picking, opening, editing, failed }
    /// Instagram's own limit on the web.
    private static let most = 10

    var body: some View {
        ZStack {
            if let site {
                InstagramSiteView(site: site).opacity(step == .editing ? 1 : 0)
                    // Its new post pages have their own way out. A pop-up might not.
                    .overlay(alignment: .bottomTrailing) {
                        if step == .editing, !site.creating { Button("Close", action: close).buttonStyle(.glass).padding(16) }
                    }
            }
            if step != .editing {
                VStack(spacing: 0) {
                    top
                    switch step {
                    case .picking: picker
                    case .failed: failed
                    default: ProgressView(kind.videos ? "Getting your video ready" : "Opening Instagram's editor").frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .background(InstagramLook.page.ignoresSafeArea())
            }
        }
        .foregroundStyle(InstagramLook.ink)
        .background(InstagramLook.page.ignoresSafeArea())
        .task { await library.start(videos: kind.videos); pickFirst() }
        .task(id: step) { if step == .opening { await send() } }
        // Shared or thrown away: the site leaves its new post pages.
        .onChange(of: site?.creating) { was, now in if step == .editing, was == true, now == false { close() } }
        .onChange(of: kind) {
            taken = nil
            several = false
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

    private func pickFirst() { picked = library.assets?.firstObject.map { [$0] } ?? [] }

    private var top: some View {
        HStack {
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel("Close")
            Spacer()
            if step == .picking {
                Button { step = .opening } label: {
                    Text("Next").font(.system(size: 17, weight: .semibold)).foregroundStyle(InstagramLook.link)
                        .padding(.horizontal, 18).frame(height: 44)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
                .disabled(picked.isEmpty && taken == nil)
                .opacity(picked.isEmpty && taken == nil ? 0.5 : 1)
            }
        }
        .buttonStyle(.plain)
        .overlay { Text(kind.title).font(.system(size: 17, weight: .semibold)) }
        .padding(.horizontal, 16).padding(.vertical, 6)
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
        Color.clear.frame(maxWidth: .infinity).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let taken { Image(uiImage: taken).resizable().scaledToFit() }
                else if let asset = picked.last { InstagramPhoto(asset: asset, size: 1200, fill: false).id(asset.localIdentifier) }
                else { Text(kind.videos ? "Pick a video" : "Pick a photo").foregroundStyle(InstagramLook.soft) }
            }
            .clipped()
    }

    private var albumMenu: some View {
        Menu {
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
            Label("\(kind.title) didn't open", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("Nothing was posted. Copy the details and send them to Claude to fix it.")
        } actions: {
            Button("Copy details") { UIPasteboard.general.string = problem }
            Button("Pick again") { step = .picking }
        }
    }

    private func send() async {
        var files: [InstagramFile] = []
        defer { for file in files { try? FileManager.default.removeItem(at: file.url) } }
        if let taken { if let file = InstagramExport.photo(taken) { files = [file] } }
        else { for asset in picked { if let file = await InstagramExport.file(asset) { files.append(file) } } }
        if Task.isCancelled { return }
        guard files.count == max(1, picked.count) else {
            problem = "Reading the photos: \(files.count) of \(max(1, picked.count)) could be read."
            step = .failed
            return
        }
        // Instagram's phone website takes one photo. Its computer one takes several, and videos.
        let site = tabs.newPost(kind, desktop: kind.videos || files.count > 1)
        self.site = site
        let wrong = await site.post(files)
        if Task.isCancelled { return }
        if let wrong { problem = "\(kind.rawValue), \(files.count) files. \(wrong)"; step = .failed } else { step = .editing }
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
        .task { image = await InstagramExport.image(asset, CGSize(width: size, height: size), fill: fill) }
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
