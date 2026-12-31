import SwiftUI

#if os(iOS)
import CoreImage.CIFilterBuiltins
import Photos
import PhotosUI

// The page after picking photos, laid out like Instagram's own: the photo on black, tools under it, the photos along the
// bottom. Everything is drawn into the photo here, so Instagram's website only gets the finished picture.
// There's no Audio: Instagram's website can't add music.

nonisolated enum InstagramLookKind: String, CaseIterable, Sendable {
    case original = "Normal", vivid = "Vivid", warm = "Warm", cool = "Cool", chrome = "Chrome", fade = "Fade", instant = "Instant",
         transfer = "Transfer", process = "Process", mono = "Mono", noir = "Noir"
}

nonisolated enum InstagramAdjust: String, CaseIterable, Sendable {
    case brightness = "Brightness", contrast = "Contrast", warmth = "Warmth", saturation = "Saturation",
         highlights = "Highlights", shadows = "Shadows", vignette = "Vignette", sharpen = "Sharpen"
    var icon: String {
        switch self {
        case .brightness: "sun.max"; case .contrast: "circle.lefthalf.filled"; case .warmth: "thermometer.medium"; case .saturation: "drop"
        case .highlights: "circle.tophalf.filled"; case .shadows: "circle.bottomhalf.filled"; case .vignette: "smallcircle.filled.circle"; case .sharpen: "triangle"
        }
    }
    /// These only go up.
    var range: ClosedRange<Double> { self == .vignette || self == .sharpen ? 0...1 : -1...1 }
}

nonisolated enum InstagramRatio: String, CaseIterable, Sendable {
    case original = "Original", square = "1:1", portrait = "4:5", tall = "3:4", wide = "16:9", story = "9:16"
    func value(_ size: CGSize, story: Bool) -> CGFloat {
        switch self {
        case .square: 1; case .portrait: 0.8; case .tall: 0.75; case .wide: 16.0 / 9; case .story: 9.0 / 16
        // Instagram's own limits.
        case .original: min(1.91, max(story ? 9.0 / 16 : 0.75, size.height > 0 ? size.width / size.height : 1))
        }
    }
}

/// Words or a picture laid over the photo. Places and sizes are parts of the photo's, so the preview and the finished one match.
nonisolated struct InstagramSticker: Identifiable {
    let id = UUID()
    var text = ""
    var image: UIImage?
    var color = UIColor.white
    var center = CGPoint(x: 0.5, y: 0.5)
    var scale: CGFloat = 1
    var angle: Double = 0
    static let textSize: CGFloat = 0.075
    static let imageSize: CGFloat = 0.45
}

/// Color work and the finished picture, away from the main thread.
nonisolated enum InstagramDarkroom {
    private static let context = CIContext()

    static func edit(_ image: CIImage, _ look: InstagramLookKind, _ edits: [InstagramAdjust: Double]) -> CIImage {
        var out = image
        func value(_ a: InstagramAdjust) -> Float { Float(edits[a] ?? 0) }
        func temperature(_ amount: Float) {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = out
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: CGFloat(6500 - amount * 2000), y: 0)
            out = f.outputImage ?? out
        }
        func color(brightness: Float = 0, contrast: Float = 1, saturation: Float = 1) {
            let f = CIFilter.colorControls()
            f.inputImage = out
            f.brightness = brightness
            f.contrast = contrast
            f.saturation = saturation
            out = f.outputImage ?? out
        }
        switch look {
        case .original: break
        case .vivid: color(contrast: 1.08, saturation: 1.35)
        case .warm: temperature(0.6)
        case .cool: temperature(-0.6)
        default:
            let names: [InstagramLookKind: String] = [.chrome: "CIPhotoEffectChrome", .fade: "CIPhotoEffectFade", .instant: "CIPhotoEffectInstant",
                                                      .transfer: "CIPhotoEffectTransfer", .process: "CIPhotoEffectProcess", .mono: "CIPhotoEffectMono", .noir: "CIPhotoEffectNoir"]
            if let name = names[look] { out = out.applyingFilter(name) }
        }
        if value(.highlights) != 0 || value(.shadows) != 0 {
            // Each end of the tone curve, lifted or lowered.
            let f = CIFilter.toneCurve(), high = CGFloat(value(.highlights)) * 0.14, low = CGFloat(value(.shadows)) * 0.14
            f.inputImage = out
            f.point0 = CGPoint(x: 0, y: max(0, low * 0.3))
            f.point1 = CGPoint(x: 0.25, y: 0.25 + low)
            f.point2 = CGPoint(x: 0.5, y: 0.5)
            f.point3 = CGPoint(x: 0.75, y: 0.75 + high)
            f.point4 = CGPoint(x: 1, y: min(1, 1 + high * 0.3))
            out = f.outputImage ?? out
        }
        if value(.warmth) != 0 { temperature(value(.warmth)) }
        if value(.brightness) != 0 || value(.contrast) != 0 || value(.saturation) != 0 {
            color(brightness: value(.brightness) * 0.2, contrast: 1 + value(.contrast) * 0.3, saturation: 1 + value(.saturation) * 0.8)
        }
        if value(.sharpen) > 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = out
            f.sharpness = value(.sharpen) * 1.2
            out = f.outputImage ?? out
        }
        if value(.vignette) > 0 {
            let f = CIFilter.vignette()
            f.inputImage = out
            f.intensity = value(.vignette) * 1.6
            f.radius = Float(max(image.extent.width, image.extent.height) / 500)
            out = f.outputImage ?? out
        }
        return out.cropped(to: image.extent)
    }

    static func picture(_ image: CIImage) -> UIImage? { context.createCGImage(image, from: image.extent).map { UIImage(cgImage: $0) } }

    /// Upright, and no longer than `side`.
    static func fitted(_ image: UIImage, _ side: CGFloat) -> UIImage {
        let size = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let k = min(1, side / max(size.width, size.height, 1)), to = CGSize(width: (size.width * k).rounded(), height: (size.height * k).rounded())
        return UIGraphicsImageRenderer(size: to, format: plain).image { _ in image.draw(in: CGRect(origin: .zero, size: to)) }
    }
    private static var plain: UIGraphicsImageRendererFormat {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.opaque = true
        return f
    }

    /// Where the whole photo goes so that it fills a frame. `pan` is which part shows, 0 to 1 each way.
    static func fill(_ image: CGSize, _ frame: CGSize, _ pan: CGPoint) -> CGRect {
        guard image.width > 0, image.height > 0 else { return CGRect(origin: .zero, size: frame) }
        let k = max(frame.width / image.width, frame.height / image.height), size = CGSize(width: image.width * k, height: image.height * k)
        return CGRect(x: (frame.width - size.width) * pan.x, y: (frame.height - size.height) * pan.y, width: size.width, height: size.height)
    }

    static func finish(_ base: UIImage, _ look: InstagramLookKind, _ edits: [InstagramAdjust: Double], _ stickers: [InstagramSticker],
                       ratio: CGFloat, pan: CGPoint) -> InstagramFile? {
        guard let raw = CIImage(image: base), let photo = picture(edit(raw, look, edits)) else { return nil }
        // The width Instagram keeps, without blowing a small photo up.
        let width = min(1440, max(640, min(base.size.width, base.size.height * ratio))).rounded(), frame = CGSize(width: width, height: (width / ratio).rounded())
        let data = UIGraphicsImageRenderer(size: frame, format: plain).jpegData(withCompressionQuality: 0.93) { c in
            photo.draw(in: fill(photo.size, frame, pan))
            for s in stickers {
                c.cgContext.saveGState()
                c.cgContext.translateBy(x: s.center.x * frame.width, y: s.center.y * frame.height)
                c.cgContext.rotate(by: s.angle * .pi / 180)
                if let image = s.image {
                    let w = width * InstagramSticker.imageSize * s.scale, h = w * image.size.height / max(1, image.size.width)
                    image.draw(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
                } else {
                    let style = NSMutableParagraphStyle()
                    style.alignment = .center
                    let words = NSAttributedString(string: s.text, attributes: [.font: UIFont.systemFont(ofSize: width * InstagramSticker.textSize * s.scale, weight: .bold),
                                                                                .foregroundColor: s.color, .paragraphStyle: style])
                    let box = words.boundingRect(with: CGSize(width: width * 0.9 * max(1, s.scale), height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                    words.draw(with: CGRect(x: -box.width / 2, y: -box.height / 2, width: ceil(box.width), height: ceil(box.height)),
                               options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                }
                c.cgContext.restoreGState()
            }
        }
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".jpg")
        return (try? data.write(to: url)).map { InstagramFile(url: url, type: "image/jpeg") }
    }
}

/// One photo being made ready.
@MainActor @Observable
final class InstagramDraft: Identifiable {
    let id = UUID()
    let asset: PHAsset?
    private(set) var base: UIImage?
    /// The photo with its filter and edits, at screen size.
    private(set) var shown: UIImage?
    private(set) var failed = false
    var look = InstagramLookKind.original { didSet { redraw() } }
    var edits: [InstagramAdjust: Double] = [:] { didSet { redraw() } }
    var stickers: [InstagramSticker] = []
    var pan = CGPoint(x: 0.5, y: 0.5)
    @ObservationIgnored private var small: CIImage?
    @ObservationIgnored private var drawing = false
    @ObservationIgnored private var again = false

    init(asset: PHAsset) { self.asset = asset }
    init(image: UIImage) { asset = nil; base = image }

    func load() async {
        guard small == nil else { return }
        let from: UIImage?
        if let base { from = base } else if let asset { from = await InstagramExport.image(asset, CGSize(width: 2048, height: 2048)) } else { from = nil }
        guard let from else { failed = true; return }
        let (full, screen) = await Task.detached(priority: .userInitiated) {
            let full = InstagramDarkroom.fitted(from, 2048)
            return (full, InstagramDarkroom.fitted(full, 1200))
        }.value
        base = full
        small = CIImage(image: screen)
        shown = screen
        redraw()
    }

    /// One at a time: a slider moves faster than this draws, so only its latest place is drawn next.
    private func redraw() {
        guard let small else { return }
        if drawing { again = true; return }
        drawing = true
        let look = look, edits = edits
        Task {
            let new = await Task.detached(priority: .userInitiated) { InstagramDarkroom.picture(InstagramDarkroom.edit(small, look, edits)) }.value
            if let new { shown = new }
            drawing = false
            if again { again = false; redraw() }
        }
    }

    func finish(ratio: CGFloat) async -> InstagramFile? {
        await load()
        guard let base else { return nil }
        let look = look, edits = edits, stickers = stickers, pan = pan
        return await Task.detached(priority: .userInitiated) { InstagramDarkroom.finish(base, look, edits, stickers, ratio: ratio, pan: pan) }.value
    }
}

struct InstagramEditor: View {
    let drafts: [InstagramDraft]
    let story: Bool
    @Binding var ratio: InstagramRatio
    let back: () -> Void
    /// Nil when only one photo is allowed.
    let add: (() -> Void)?
    let next: () -> Void
    @State private var at = 0
    @State private var tool: Tool?
    @State private var adjusting = InstagramAdjust.brightness
    @State private var chosen: UUID?
    @State private var writing: InstagramSticker?
    @State private var overlay: PhotosPickerItem?
    @State private var picksOverlay = false
    @State private var panFrom: CGPoint?
    private enum Tool { case filter, edit, ratio }
    private var draft: InstagramDraft { drafts[min(at, drafts.count - 1)] }
    private var shape: CGFloat { ratio.value(drafts.first?.base?.size ?? CGSize(width: 4, height: 5), story: story) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: back) {
                    Image(systemName: "xmark").font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                }
                .accessibilityLabel("Back")
                Spacer()
                if chosen != nil {
                    Button { draft.stickers.removeAll { $0.id == chosen }; chosen = nil } label: {
                        Image(systemName: "trash").font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44)
                            .glassEffect(.regular.interactive(), in: .circle)
                    }
                    .accessibilityLabel("Delete")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            canvas.frame(maxWidth: .infinity, maxHeight: .infinity).padding(.horizontal, 4)
            Group { if let tool { panel(tool) } else { tools } }.frame(height: 128)
            bottom
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .overlay { if let writing { InstagramWriting(sticker: writing) { keep($0) } } }
        .photosPicker(isPresented: $picksOverlay, selection: $overlay, matching: .images)
        .task(id: overlay) {
            guard let data = try? await overlay?.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
            let new = InstagramSticker(image: InstagramDarkroom.fitted(image, 1000))
            draft.stickers.append(new)
            chosen = new.id
            overlay = nil
        }
        .task(id: drafts.map(\.id)) { for d in drafts { await d.load() } }
        .onChange(of: at) { chosen = nil }
        .sensoryFeedback(.selection, trigger: draft.look)
        .sensoryFeedback(.selection, trigger: ratio)
    }

    // MARK: The photo

    private var canvas: some View {
        GeometryReader { g in
            let k = min(g.size.width, g.size.height * shape), size = CGSize(width: k, height: k / shape)
            ZStack {
                if let image = draft.shown {
                    let place = InstagramDarkroom.fill(image.size, size, draft.pan)
                    Image(uiImage: image).resizable().frame(width: place.width, height: place.height).position(x: place.midX, y: place.midY)
                        .contentShape(.rect)
                        .onTapGesture { chosen = nil }
                        .gesture(pan(place, size))
                } else if draft.failed {
                    Text("This photo couldn't be read.").foregroundStyle(.secondary)
                } else { ProgressView().tint(.white) }
                ForEach(draft.stickers) { s in
                    InstagramStickerView(sticker: s, frame: size, chosen: chosen == s.id) { new in
                        if let i = draft.stickers.firstIndex(where: { $0.id == new.id }) { draft.stickers[i] = new }
                    } tap: {
                        if chosen == s.id, s.image == nil { writing = s } else { chosen = s.id }
                    }
                }
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            .contentShape(.rect)
            .position(x: g.size.width / 2, y: g.size.height / 2)
            .animation(.smooth(duration: 0.25), value: shape)
        }
    }

    /// Chooses which part shows when the photo is cropped.
    private func pan(_ place: CGRect, _ frame: CGSize) -> some Gesture {
        DragGesture().onChanged { d in
            let from = panFrom ?? draft.pan
            panFrom = from
            func to(_ start: CGFloat, _ moved: CGFloat, _ spare: CGFloat) -> CGFloat { spare < 1 ? 0.5 : min(1, max(0, start - moved / spare)) }
            draft.pan = CGPoint(x: to(from.x, d.translation.width, place.width - frame.width), y: to(from.y, d.translation.height, place.height - frame.height))
        }
        .onEnded { _ in panFrom = nil }
    }

    // MARK: Tools

    private var tools: some View {
        HStack(spacing: 8) {
            tile("Text", "textformat") { writing = InstagramSticker() }
            tile("Overlay", "square.on.square") { picksOverlay = true }
            tile("Filter", "camera.filters") { tool = .filter }
            tile("Edit", "slider.horizontal.3") { tool = .edit }
            tile("Ratio", "viewfinder") { tool = .ratio }
        }
        .padding(.horizontal, 16)
    }

    private func tile(_ name: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 20))
                Text(name).font(.system(size: 12, weight: .medium))
            }
            .frame(maxWidth: .infinity).frame(height: 62)
            .background(.white.opacity(0.13), in: .rect(cornerRadius: 14))
            .contentShape(.rect)
        }
    }

    private func panel(_ tool: Tool) -> some View {
        HStack(spacing: 0) {
            switch tool {
            case .filter: looks
            case .edit: adjust
            case .ratio:
                row {
                    ForEach(InstagramRatio.allCases.filter { story || $0 != .story }, id: \.self) { r in
                        pill(r.rawValue, ratio == r) { ratio = r }
                    }
                }
            }
            Button { self.tool = nil } label: {
                Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
                    .background(.white.opacity(0.13), in: .circle)
            }
            .accessibilityLabel("Done").padding(.trailing, 12)
        }
    }

    private func row(@ViewBuilder _ content: () -> some View) -> some View {
        ScrollView(.horizontal) { HStack(spacing: 10, content: content).padding(.horizontal, 16) }.scrollIndicators(.hidden)
    }

    private func pill(_ name: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(name).font(.system(size: 14, weight: .semibold)).foregroundStyle(on ? .black : .white)
                .padding(.horizontal, 16).frame(height: 40).background(on ? AnyShapeStyle(.white) : AnyShapeStyle(.white.opacity(0.13)), in: .capsule)
        }
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var looks: some View {
        row {
            ForEach(InstagramLookKind.allCases, id: \.self) { look in
                Button { draft.look = look } label: {
                    VStack(spacing: 6) {
                        InstagramLookThumb(image: draft.base, look: look)
                            .frame(width: 72, height: 72).clipShape(.rect(cornerRadius: 10))
                            .overlay { if draft.look == look { RoundedRectangle(cornerRadius: 10).stroke(.white, lineWidth: 2) } }
                        Text(look.rawValue).font(.system(size: 12, weight: draft.look == look ? .semibold : .regular))
                    }
                }
                .accessibilityAddTraits(draft.look == look ? .isSelected : [])
            }
        }
    }

    private var adjust: some View {
        VStack(spacing: 10) {
            Slider(value: Binding(get: { draft.edits[adjusting] ?? 0 }, set: { draft.edits[adjusting] = abs($0) < 0.03 ? 0 : $0 }), in: adjusting.range)
                .tint(.white).padding(.horizontal, 16)
                .accessibilityLabel(adjusting.rawValue)
            row {
                ForEach(InstagramAdjust.allCases, id: \.self) { a in
                    Button { adjusting = a } label: {
                        VStack(spacing: 5) {
                            Image(systemName: a.icon).font(.system(size: 18)).frame(width: 40, height: 40)
                                .background(.white.opacity(adjusting == a ? 0.3 : 0.13), in: .circle)
                                .overlay(alignment: .topTrailing) { if (draft.edits[a] ?? 0) != 0 { Circle().fill(InstagramLook.link).frame(width: 8, height: 8) } }
                            Text(a.rawValue).font(.system(size: 11)).foregroundStyle(adjusting == a ? .white : .white.opacity(0.6))
                        }
                    }
                }
            }
        }
    }

    private var bottom: some View {
        HStack(spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(Array(drafts.enumerated()), id: \.element.id) { i, d in
                        Button { at = i } label: {
                            Color.white.opacity(0.13)
                                .overlay { if let image = d.shown { Image(uiImage: image).resizable().scaledToFill() } }
                                .frame(width: 38, height: 50).clipShape(.rect(cornerRadius: 8))
                                .overlay { if i == at { RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 2) } }
                        }
                        .accessibilityLabel("Photo \(i + 1)")
                    }
                    if let add {
                        Button(action: add) {
                            Image(systemName: "plus").font(.system(size: 17)).frame(width: 38, height: 50).background(.white.opacity(0.13), in: .rect(cornerRadius: 8))
                        }
                        .accessibilityLabel("Add photos")
                    }
                }
                .padding(2)
            }
            .scrollIndicators(.hidden)
            Button(action: next) {
                HStack(spacing: 6) { Text(story ? "Share" : "Next"); Image(systemName: "arrow.right") }
                    .font(.system(size: 16, weight: .semibold)).padding(.horizontal, 20).frame(height: 46)
                    .background(InstagramLook.button, in: .capsule)
            }
            .disabled(drafts.contains { $0.shown == nil })
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func keep(_ new: InstagramSticker?) {
        writing = nil
        guard let new else { return }
        let empty = new.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if let i = draft.stickers.firstIndex(where: { $0.id == new.id }) {
            if empty { draft.stickers.remove(at: i) } else { draft.stickers[i] = new }
        } else if !empty { draft.stickers.append(new); chosen = new.id }
    }
}

private struct InstagramLookThumb: View {
    let image: UIImage?
    let look: InstagramLookKind
    @State private var thumb: UIImage?
    var body: some View {
        Color.white.opacity(0.13)
            .overlay { if let thumb { Image(uiImage: thumb).resizable().scaledToFill() } }
            .task(id: image.map(ObjectIdentifier.init)) {
                guard let image else { return }
                thumb = await Task.detached {
                    CIImage(image: InstagramDarkroom.fitted(image, 220)).flatMap { InstagramDarkroom.picture(InstagramDarkroom.edit($0, look, [:])) }
                }.value
            }
    }
}

/// Moved with one finger, sized and turned with two.
private struct InstagramStickerView: View {
    let sticker: InstagramSticker
    let frame: CGSize
    let chosen: Bool
    let change: (InstagramSticker) -> Void
    let tap: () -> Void
    @State private var start: InstagramSticker?

    var body: some View {
        Group {
            if let image = sticker.image {
                Image(uiImage: image).resizable().scaledToFit().frame(width: frame.width * InstagramSticker.imageSize * sticker.scale)
            } else {
                Text(sticker.text).font(.system(size: frame.width * InstagramSticker.textSize * sticker.scale, weight: .bold))
                    .foregroundStyle(Color(uiColor: sticker.color)).multilineTextAlignment(.center)
                    .frame(maxWidth: frame.width * 0.9 * max(1, sticker.scale)).fixedSize(horizontal: false, vertical: true)
            }
        }
        .overlay { if chosen { RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(0.8), style: StrokeStyle(lineWidth: 1, dash: [5])).padding(-6) } }
        .contentShape(.rect)
        .rotationEffect(.degrees(sticker.angle))
        .position(x: sticker.center.x * frame.width, y: sticker.center.y * frame.height)
        .onTapGesture(perform: tap)
        .gesture(DragGesture(coordinateSpace: .global).onChanged { d in
            edit { s, from in s.center = CGPoint(x: min(1, max(0, from.center.x + d.translation.width / frame.width)), y: min(1, max(0, from.center.y + d.translation.height / frame.height))) }
        }.onEnded { _ in start = nil })
        .simultaneousGesture(MagnifyGesture().onChanged { m in edit { s, from in s.scale = min(5, max(0.3, from.scale * m.magnification)) } }.onEnded { _ in start = nil })
        .simultaneousGesture(RotateGesture().onChanged { r in edit { s, from in s.angle = from.angle + r.rotation.degrees } }.onEnded { _ in start = nil })
    }

    private func edit(_ change: (inout InstagramSticker, InstagramSticker) -> Void) {
        let from = start ?? sticker
        start = from
        var new = sticker
        change(&new, from)
        self.change(new)
    }
}

private struct InstagramWriting: View {
    @State var sticker: InstagramSticker
    let done: (InstagramSticker?) -> Void
    @FocusState private var typing: Bool
    private static let colors: [UIColor] = [.white, .black, .systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .systemPink]

    var body: some View {
        VStack {
            HStack {
                Button("Cancel") { done(nil) }
                Spacer()
                Button("Done") { done(sticker) }.fontWeight(.semibold)
            }
            .font(.system(size: 17)).frame(height: 44).padding(.horizontal, 16)
            Spacer()
            TextField("Type something", text: $sticker.text, axis: .vertical)
                .font(.system(size: 30, weight: .bold)).multilineTextAlignment(.center).foregroundStyle(Color(uiColor: sticker.color))
                .focused($typing).padding(.horizontal, 24)
            Spacer()
            HStack(spacing: 10) {
                ForEach(Self.colors, id: \.self) { c in
                    Button { sticker.color = c } label: {
                        Circle().fill(Color(uiColor: c)).frame(width: 26, height: 26)
                            .overlay { Circle().stroke(.white, lineWidth: sticker.color == c ? 3 : 1) }
                    }
                    .accessibilityLabel(c.accessibilityName)
                }
            }
            .padding(.bottom, 14)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(Color.black.opacity(0.8).ignoresSafeArea())
        .onAppear { typing = true }
    }
}
#endif
