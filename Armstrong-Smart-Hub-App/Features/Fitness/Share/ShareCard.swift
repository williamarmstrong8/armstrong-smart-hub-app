import CoreLocation
import MapKit
import Photos
import SwiftUI

/// What the share card shows, from a watch activity or a workout logged in the app.
struct ShareCardData {
    struct Stat { var label: String; var value: String }
    struct SplitRow { var label: String; var value: String; var speed: Double; var elevation: String; var hr: String }
    struct ExerciseRow { var name: String; var detail: String }

    var title: String
    var date: Date
    /// Tabler icon name.
    var icon: String
    var sport: String
    var headline: Stat
    var headlineUnit: String?
    var stats: [Stat]
    var route: [CLLocationCoordinate2D] = []
    var splits: [SplitRow] = []
    /// "Pace /mi" or "Speed mph", over the splits' value column.
    var splitColumn = ""
    /// "MI" or "KM".
    var splitUnit = ""
    var exercises: [ExerciseRow] = []
    var heartRate: [Double] = []
    var avgHr: Int?
    var maxHr: Int?
}

extension ShareCardData {
    private static var metric: Bool { Locale.current.measurementSystem == .metric }
    private static var unitMeters: Double { metric ? 1000 : 1609.344 }

    /// Runs, walks and hikes are told by pace; rides and the rest by speed.
    private static func usesPace(_ sport: String) -> Bool { ["running", "walking", "hiking", "swimming"].contains(sport) }

    static func pace(_ speed: Double) -> String {
        guard speed > 0.3 else { return "–" }
        let seconds = Int((unitMeters / speed).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    static func speed(_ speed: Double) -> String { String(format: "%.1f", speed * (metric ? 3.6 : 2.236936)) }

    static func clock(_ seconds: Double?) -> String { WatchFormat.raceTime(Int((seconds ?? 0).rounded())) }

    static func climb(_ meters: Double?) -> String {
        guard let meters else { return "–" }
        return metric ? "\(Int(meters.rounded())) m" : "\(Int((meters * 3.28084).rounded())) ft"
    }

    /// A watch activity, with its route and splits when the file had them.
    init(activity: FitnessActivity, detail: FitnessActivityDetail?, title: String? = nil) {
        let sportType = ActivityNames.sportType(sport: activity.sport, subSport: activity.subSport).type
        self.title = title ?? ActivityNames.defaultName(sportType: sportType, start: activity.start ?? .now)
        date = activity.start ?? .now
        icon = activity.symbol
        sport = ActivityNames.sportName(sportType)
        avgHr = activity.avgHr
        maxHr = activity.maxHr
        heartRate = detail?.points.map(\.1) ?? []
        route = detail?.track?.coordinates ?? []

        if activity.hasDistance, let meters = activity.distanceMeters {
            headline = Stat(label: "Distance", value: String(format: "%.2f", meters / Self.unitMeters))
            headlineUnit = Self.metric ? "km" : "mi"
            let pace = Self.usesPace(activity.sport)
            let average = activity.avgSpeed ?? (activity.duration.map { meters / max($0, 1) } ?? 0)
            stats = [
                pace ? Stat(label: "Pace /\(Self.metric ? "km" : "mi")", value: Self.pace(average))
                    : Stat(label: "Speed \(Self.metric ? "km/h" : "mph")", value: Self.speed(average)),
                Stat(label: "Time", value: Self.clock(activity.duration)),
                Stat(label: "Elev gain", value: Self.climb(activity.ascentMeters)),
                activity.avgHr.map { Stat(label: "Avg HR", value: "\($0)") } ?? Stat(label: "Calories", value: activity.calories.map(String.init) ?? "–"),
            ]
            let all = detail?.track?.splits ?? []
            splits = all.enumerated().map { index, split in
                let whole = split.meters >= Self.unitMeters * 0.98
                return SplitRow(label: whole ? "\(index + 1)" : String(format: "%.1f", split.meters / Self.unitMeters),
                                value: pace ? Self.pace(split.speed) : Self.speed(split.speed),
                                speed: split.speed,
                                elevation: split.elevation.map { e in
                                    let v = Int((Self.metric ? e : e * 3.28084).rounded())
                                    return v > 0 ? "+\(v)" : "\(v)"
                                } ?? "",
                                hr: split.avgHr.map(String.init) ?? "")
            }
            splitColumn = pace ? "Pace" : "Speed"
            splitUnit = Self.metric ? "KM" : "MI"
        } else {
            headline = Stat(label: "Time", value: Self.clock(activity.duration))
            let sets = detail?.extras?.sets.filter { ($0.reps ?? 0) > 0 } ?? []
            stats = [
                Stat(label: "Avg HR", value: activity.avgHr.map(String.init) ?? "–"),
                Stat(label: "Max HR", value: activity.maxHr.map(String.init) ?? "–"),
                Stat(label: "Calories", value: activity.calories.map(String.init) ?? "–"),
                sets.isEmpty ? Stat(label: "Effect", value: activity.trainingEffect.map { String(format: "%.1f", $0) } ?? "–")
                    : Stat(label: "Sets", value: "\(sets.count)"),
            ]
            // Strength sets the watch counted, grouped by exercise in the order they were done.
            var order: [String] = []
            var grouped: [String: [ActivityExtras.StrengthSet]] = [:]
            for set in sets {
                let name = set.exercise.map(WatchFormat.name) ?? "Set"
                if grouped[name] == nil { order.append(name) }
                grouped[name, default: []].append(set)
            }
            exercises = order.map { name in
                let group = grouped[name] ?? []
                return ExerciseRow(name: name, detail: ActivityNames.setSummary(reps: group.map(\.reps), kg: group.map(\.weightKg), unit: .localDefault))
            }
        }
    }

    /// A workout logged in the app.
    init(workout: WorkoutDetail, unit: WeightUnit) {
        title = workout.name
        date = workout.start ?? .now
        icon = WorkoutFormat.icon(name: workout.name)
        sport = "Weight Training"
        let working = workout.exercises.flatMap(\.sets).filter { $0.kind != "warmup" }
        let duration = (workout.end ?? date).timeIntervalSince(date)
        headline = Stat(label: "Time", value: Self.clock(duration))
        stats = [
            Stat(label: "Volume \(unit.rawValue)", value: WorkoutFormat.volumeNumber(workout.volumeKg, unit: unit)),
            Stat(label: "Sets", value: "\(working.count)"),
            Stat(label: "Avg HR", value: workout.avgHr.map(String.init) ?? "–"),
            Stat(label: "PRs", value: "\(working.filter(\.pr).count)"),
        ]
        avgHr = workout.avgHr
        maxHr = workout.maxHr
        heartRate = workout.points.map(\.1)
        exercises = workout.exercises.compactMap { group in
            let sets = group.sets.filter { $0.kind != "warmup" }
            guard !sets.isEmpty else { return nil }
            return ExerciseRow(name: group.name, detail: ActivityNames.setSummary(reps: sets.map(\.reps), kg: sets.map(\.weightKg), unit: unit))
        }
    }
}

// MARK: Layout

/// The card is one fixed size (a 9:16 story, 1080 × 1920 pixels), so every block gets a set height
/// and the map, drawn before the card, is made at exactly the size it's shown.
struct ShareCardLayout {
    static let size = CGSize(width: 360, height: 640)
    static let padding: CGFloat = 18
    static let gap: CGFloat = 12
    static let header: CGFloat = 56
    static let stats: CGFloat = 158
    static let footer: CGFloat = 14
    static let maxSplitRows = 14

    let lower: CGFloat
    let top: CGFloat
    let splitRow: CGFloat
    let showsTop: Bool
    let showsLower: Bool

    init(_ data: ShareCardData) {
        let hasSplits = data.splits.count > 1
        let hasCurve = data.heartRate.count > 4
        let rows = min(data.splits.count, Self.maxSplitRows)
        if hasSplits {
            splitRow = min(20, 180 / CGFloat(max(rows, 1)))
            lower = 52 + CGFloat(rows) * splitRow
        } else {
            splitRow = 0
            lower = hasCurve ? 128 : 0
        }
        showsLower = lower > 0
        showsTop = data.route.count > 1 || !data.exercises.isEmpty || (!showsLower && hasCurve)
        let used = Self.padding * 2 + Self.header + Self.stats + Self.footer + lower
        let gaps = Self.gap * CGFloat(2 + (showsLower ? 1 : 0) + (showsTop ? 1 : 0))
        top = showsTop ? Self.size.height - used - gaps : 0
    }

    var mapSize: CGSize { CGSize(width: Self.size.width - Self.padding * 2, height: top) }
}

// MARK: The card

/// The share card, built from the app's own pieces: Liquid Glass panels floating on the ambient
/// background, light monospaced numbers and caps labels, the activity orange and heart red.
/// Liquid Glass and materials don't draw in an ImageRenderer, so `printGlass` paints the same look:
/// a frosted fill, the top sheen and `GlassLight`'s rim, lit from the top left.
struct ShareCardView: View {
    let data: ShareCardData
    let layout: ShareCardLayout
    var map: UIImage?
    var background: UIImage?

    private let soft = Color.white.opacity(0.72)
    /// Fit.activity and Fit.heart as they are in dark mode.
    private let orange = Color(red: 1, green: 0.6, blue: 0.04)
    private let heart = Color(red: 1, green: 0.38, blue: 0.4)

    var body: some View {
        VStack(spacing: ShareCardLayout.gap) {
            header
            if layout.showsTop { top.frame(height: layout.top) }
            stats
            if layout.showsLower { lower.frame(height: layout.lower) }
            footer
        }
        .padding(ShareCardLayout.padding)
        .frame(width: ShareCardLayout.size.width, height: ShareCardLayout.size.height, alignment: .top)
        .background { backdrop }
        .clipped()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private var backdrop: some View {
        ZStack {
            Group {
                if let background { Image(uiImage: background).resizable().scaledToFill() } else { Image("AmbientWallpaper").resizable().scaledToFill() }
            }
            .frame(width: ShareCardLayout.size.width, height: ShareCardLayout.size.height)
            .blur(radius: 18, opaque: true)
            .clipped()
            LinearGradient(colors: [.black.opacity(0.18), .black.opacity(0.42)], startPoint: .top, endPoint: .bottom)
        }
    }

    // MARK: Header: a floating glass capsule

    private var header: some View {
        HStack(spacing: 12) {
            TablerIcon(name: data.icon, size: 22)
                .frame(width: 40, height: 40)
                .printGlass(in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(data.title).font(.system(size: 17, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.7)
                caps(data.date.formatted(.dateTime.weekday(.wide).month(.abbreviated).day().hour().minute()))
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 8).padding(.trailing, 20)
        .frame(height: ShareCardLayout.header)
        .printGlass(in: Capsule())
    }

    // MARK: Top: the route, else the exercises, else heart rate

    @ViewBuilder private var top: some View {
        if data.route.count > 1 {
            ZStack(alignment: .topLeading) {
                if let map {
                    Image(uiImage: map).resizable().frame(width: layout.mapSize.width, height: layout.mapSize.height)
                } else {
                    Color.black.opacity(0.25)
                    RouteShape(route: data.route).stroke(orange, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)).padding(28)
                }
                caps(data.sport)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .printGlass(in: Capsule())
                    .padding(12)
            }
            .clipShape(.rect(cornerRadius: HubLayout.cardRadius, style: .continuous))
            .printGlass(in: .rect(cornerRadius: HubLayout.cardRadius, style: .continuous), fill: false)
        } else if !data.exercises.isEmpty {
            panel(title: "Exercises", trailing: "\(data.exercises.count)") {
                let rows = max(1, Int((layout.top - 60) / 24))
                let shown = data.exercises.count > rows ? Array(data.exercises.prefix(rows - 1)) : data.exercises
                VStack(spacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.name).font(.system(size: 13)).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(row.detail).font(.system(size: 12)).monospacedDigit().foregroundStyle(soft).lineLimit(1)
                        }
                        .frame(height: 24)
                    }
                    if shown.count < data.exercises.count {
                        Text("+\(data.exercises.count - shown.count) more").font(.system(size: 12)).foregroundStyle(soft)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 24)
                    }
                    Spacer(minLength: 0)
                }
            }
        } else {
            heartPanel
        }
    }

    // MARK: Stats

    private var stats: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(data.headline.value).font(.system(size: 54, weight: .light)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                    if let unit = data.headlineUnit { Text(unit).font(.system(size: 20)).foregroundStyle(soft) }
                }
                caps(data.headline.label)
            }
            Rectangle().fill(.white.opacity(0.16)).frame(height: 1)
            HStack(alignment: .top, spacing: 0) {
                ForEach(Array(data.stats.prefix(4).enumerated()), id: \.offset) { index, stat in
                    VStack(spacing: 3) {
                        Text(stat.value).font(.system(size: 18)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                        Text(stat.label).font(.system(size: 9, weight: .medium)).tracking(0.6).textCase(.uppercase).foregroundStyle(soft).lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .padding(.horizontal, 4)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if index > 0 { Rectangle().fill(.white.opacity(0.16)).frame(width: 1, height: 30) }
                    }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: ShareCardLayout.stats)
        .printGlass(in: .rect(cornerRadius: HubLayout.cardRadius, style: .continuous))
    }

    // MARK: Lower: splits, else heart rate

    @ViewBuilder private var lower: some View {
        if data.splits.count > 1 { splitsPanel } else { heartPanel }
    }

    private var splitsPanel: some View {
        let rows = data.splits.count > ShareCardLayout.maxSplitRows
            ? Array(data.splits.prefix(ShareCardLayout.maxSplitRows - 1)) : data.splits
        let speeds = data.splits.map(\.speed).filter { $0 > 0 }
        let fastest = speeds.max() ?? 1, slowest = speeds.min() ?? 0
        let fastestIndex = data.splits.firstIndex { $0.speed == fastest }
        let size = min(12, max(9, layout.splitRow * 0.62))
        return panel(title: "Splits", trailing: nil) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(data.splitUnit).frame(width: 26, alignment: .leading)
                    Text(data.splitColumn).frame(width: 44, alignment: .leading)
                    Spacer(minLength: 0)
                    Text("Elev").frame(width: 34, alignment: .trailing)
                    Text("HR").frame(width: 28, alignment: .trailing)
                }
                .font(.system(size: 9, weight: .medium)).tracking(0.6).textCase(.uppercase).foregroundStyle(soft)
                .padding(.bottom, 4)
                ForEach(Array(rows.enumerated()), id: \.offset) { index, split in
                    HStack(spacing: 8) {
                        Text(split.label).foregroundStyle(soft).frame(width: 26, alignment: .leading)
                        Text(split.value).frame(width: 44, alignment: .leading)
                        GeometryReader { geo in
                            // Faster splits reach further; the slowest still shows, as on the Laps card.
                            let share = fastest > slowest ? 0.25 + 0.75 * (split.speed - slowest) / (fastest - slowest) : 1
                            Capsule().fill(index == fastestIndex ? orange : orange.opacity(0.55))
                                .frame(width: max(4, geo.size.width * share), height: max(3, layout.splitRow * 0.38))
                                .frame(maxHeight: .infinity)
                        }
                        Text(split.elevation).foregroundStyle(soft).frame(width: 34, alignment: .trailing)
                        Text(split.hr).foregroundStyle(soft).frame(width: 28, alignment: .trailing)
                    }
                    .font(.system(size: size)).monospacedDigit()
                    .frame(height: layout.splitRow)
                }
                if rows.count < data.splits.count {
                    Text("+\(data.splits.count - rows.count) more").font(.system(size: size)).foregroundStyle(soft)
                        .frame(maxWidth: .infinity, alignment: .leading).frame(height: layout.splitRow)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var heartPanel: some View {
        panel(title: "Heart rate", trailing: [data.avgHr.map { "avg \($0)" }, data.maxHr.map { "max \($0)" }].compactMap { $0 }.joined(separator: " · ")) {
            HeartCurve(values: data.heartRate)
                .fill(LinearGradient(colors: [heart.opacity(0.45), heart.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                .overlay { HeartCurve(values: data.heartRate, closed: false).stroke(heart, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)) }
                .frame(maxHeight: .infinity)
        }
    }

    // MARK: Pieces

    private var footer: some View {
        HStack {
            caps("Armstrong Hub")
            Spacer()
            caps(data.sport)
        }
        .frame(height: ShareCardLayout.footer)
        .padding(.horizontal, 8)
    }

    private func caps(_ text: String) -> some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .medium)).tracking(1).foregroundStyle(soft).lineLimit(1)
    }

    private func panel<Content: View>(title: String, trailing: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Spacer()
                if let trailing, !trailing.isEmpty { caps(trailing) }
            }
            content()
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .printGlass(in: .rect(cornerRadius: HubLayout.cardRadius, style: .continuous))
    }
}

/// The route drawn to fit its frame, for when there's no map picture.
private struct RouteShape: Shape {
    var route: [CLLocationCoordinate2D]

    func path(in rect: CGRect) -> Path {
        let points = route.map { MKMapPoint($0) }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return Path() }
        let scale = min(rect.width / max(maxX - minX, 1), rect.height / max(maxY - minY, 1))
        let dx = rect.minX + (rect.width - (maxX - minX) * scale) / 2
        let dy = rect.minY + (rect.height - (maxY - minY) * scale) / 2
        var path = Path()
        for (i, p) in points.enumerated() {
            let point = CGPoint(x: dx + (p.x - minX) * scale, y: dy + (p.y - minY) * scale)
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

/// A heart rate line across its frame; closed, it's the area under it.
private struct HeartCurve: Shape {
    var values: [Double]
    var closed = true

    func path(in rect: CGRect) -> Path {
        guard values.count > 1, let low = values.min(), let high = values.max() else { return Path() }
        let floor = low - (high - low) * 0.15
        let span = max(high - floor, 1)
        var path = Path()
        for (i, v) in values.enumerated() {
            let point = CGPoint(x: rect.minX + rect.width * CGFloat(i) / CGFloat(values.count - 1),
                                y: rect.maxY - rect.height * CGFloat((v - floor) / span))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        if closed {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

extension View {
    /// `glassGlare` for pictures: ImageRenderer can't draw Liquid Glass, so this paints its look,
    /// a frosted fill, the sheen across the top and the rim lit from the top left (GlassLight).
    func printGlass<S: Shape>(in shape: S, fill: Bool = true) -> some View {
        background {
            if fill {
                ZStack {
                    shape.fill(Color.white.opacity(0.10))
                    shape.fill(Color.black.opacity(0.10))
                }
            }
        }
        .overlay {
            shape
                .fill(LinearGradient(colors: [.white.opacity(fill ? 0.20 : 0.10), .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45)))
                .blendMode(.plusLighter)
                .allowsHitTesting(false)
        }
        .overlay {
            Rectangle()
                .fill(AngularGradient(stops: GlassLight.rim, center: .center, angle: .degrees(GlassLight.resting)))
                .mask { shape.stroke(lineWidth: 1.4) }
                .allowsHitTesting(false)
        }
    }
}

// MARK: Rendering and saving

@MainActor
enum ShareCard {
    /// The card as a 1080 × 1920 picture.
    static func render(_ data: ShareCardData) async -> UIImage? {
        let layout = ShareCardLayout(data)
        let map = data.route.count > 1 && layout.top > 40 ? await mapImage(data.route, size: layout.mapSize) : nil
        let background = BackgroundStore.shared.kind == .photo ? BackgroundStore.shared.image : nil
        let renderer = ImageRenderer(content: ShareCardView(data: data, layout: layout, map: map, background: background))
        renderer.scale = 3
        renderer.proposedSize = ProposedViewSize(ShareCardLayout.size)
        return renderer.uiImage
    }

    enum SaveError: LocalizedError {
        case denied
        var errorDescription: String? { "Photos access is off. Allow adding photos for Armstrong Hub in Settings › Privacy › Photos." }
    }

    /// One tap: asks once for add-only access, then saves.
    static func saveToPhotos(_ image: UIImage) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw SaveError.denied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    /// A dark, muted map with no labels for places, and the route drawn on it in the activity orange
    /// with a dark casing, a green start and a white finish.
    static func mapImage(_ route: [CLLocationCoordinate2D], size: CGSize) async -> UIImage? {
        guard size.width > 0, size.height > 0 else { return nil }
        let points = route.map { MKMapPoint($0) }
        guard let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return nil }
        // Pad the route and widen the short side so it fills the picture without stretching.
        var rect = MKMapRect(x: minX, y: minY, width: max(maxX - minX, 200), height: max(maxY - minY, 200))
        rect = rect.insetBy(dx: -rect.width * 0.18, dy: -rect.height * 0.18)
        let aspect = size.width / size.height
        if rect.width / rect.height < aspect {
            let width = rect.height * aspect
            rect = MKMapRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height)
        } else {
            let height = rect.width / aspect
            rect = MKMapRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        }
        let options = MKMapSnapshotter.Options()
        options.mapRect = rect
        options.size = size
        options.scale = 3
        options.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        options.preferredConfiguration = MKStandardMapConfiguration(emphasisStyle: .muted)
        options.pointOfInterestFilter = .excludingAll
        guard let snapshot = try? await MKMapSnapshotter(options: options).start() else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            snapshot.image.draw(at: .zero)
            let cg = context.cgContext
            let line = UIBezierPath()
            for (i, c) in route.enumerated() {
                let p = snapshot.point(for: c)
                if i == 0 { line.move(to: p) } else { line.addLine(to: p) }
            }
            line.lineCapStyle = .round
            line.lineJoinStyle = .round
            cg.setShadow(offset: .zero, blur: 6, color: UIColor.black.withAlphaComponent(0.5).cgColor)
            UIColor.black.withAlphaComponent(0.45).setStroke()
            line.lineWidth = 7
            line.stroke()
            cg.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor(red: 1, green: 0.6, blue: 0.04, alpha: 1).setStroke()
            line.lineWidth = 3.5
            line.stroke()
            func dot(_ c: CLLocationCoordinate2D, _ fill: UIColor) {
                let p = snapshot.point(for: c)
                let ring = UIBezierPath(ovalIn: CGRect(x: p.x - 6, y: p.y - 6, width: 12, height: 12))
                UIColor.black.withAlphaComponent(0.6).setFill(); ring.fill()
                let inner = UIBezierPath(ovalIn: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
                fill.setFill(); inner.fill()
            }
            if let first = route.first { dot(first, UIColor(red: 0.24, green: 0.86, blue: 0.43, alpha: 1)) }
            if let last = route.last { dot(last, .white) }
        }
    }
}

// MARK: Names

/// Names for the card: the sport and a time-of-day title for a watch activity, and a line per exercise.
enum ActivityNames {
    /// A sport type for the watch's sport and sub-sport ("TrailRun", "WeightTraining"), and whether it was indoors.
    static func sportType(sport: String, subSport: String?) -> (type: String, trainer: Bool) {
        switch (sport, subSport) {
        case ("running", "trail"): return ("TrailRun", false)
        case ("running", "treadmill"), ("running", "indoor_running"): return ("Run", true)
        case ("running", "virtual_activity"): return ("VirtualRun", false)
        case ("running", _): return ("Run", false)
        case ("cycling", "mountain"), ("cycling", "downhill"): return ("MountainBikeRide", false)
        case ("cycling", "gravel_cycling"), ("cycling", "cyclocross"): return ("GravelRide", false)
        case ("cycling", "virtual_activity"): return ("VirtualRide", false)
        case ("cycling", "indoor_cycling"), ("cycling", "spin"): return ("Ride", true)
        case ("cycling", "hand_cycling"): return ("Handcycle", false)
        case ("cycling", _): return ("Ride", false)
        case ("e_biking", "e_bike_mountain"): return ("EMountainBikeRide", false)
        case ("e_biking", _): return ("EBikeRide", false)
        case ("walking", "indoor_walking"): return ("Walk", true)
        case ("walking", _): return ("Walk", false)
        case ("hiking", _), ("mountaineering", _): return ("Hike", false)
        case ("swimming", _): return ("Swim", false)
        case ("rowing", "indoor_rowing"), ("fitness_equipment", "indoor_rowing"): return ("Rowing", true)
        case ("rowing", _): return ("Rowing", false)
        case (_, "elliptical"): return ("Elliptical", true)
        case (_, "stair_climbing"), ("floor_climbing", _): return ("StairStepper", true)
        case (_, "strength_training"): return ("WeightTraining", false)
        case (_, "yoga"): return ("Yoga", false)
        case (_, "pilates"): return ("Pilates", false)
        case ("hiit", _), (_, "hiit"), (_, "tabata"), (_, "amrap"), (_, "emom"): return ("HighIntensityIntervalTraining", false)
        case (_, "indoor_climbing"), (_, "bouldering"), ("rock_climbing", _): return ("RockClimbing", false)
        case ("alpine_skiing", "backcountry"): return ("BackcountrySki", false)
        case ("alpine_skiing", _): return ("AlpineSki", false)
        case ("cross_country_skiing", _): return ("NordicSki", false)
        case ("snowboarding", _): return ("Snowboard", false)
        case ("snowshoeing", _): return ("Snowshoe", false)
        case ("ice_skating", _): return ("IceSkate", false)
        case ("inline_skating", _): return ("InlineSkate", false)
        case ("kayaking", _): return ("Kayaking", false)
        case ("paddling", _): return ("Canoeing", false)
        case ("stand_up_paddleboarding", _): return ("StandUpPaddling", false)
        case ("surfing", _): return ("Surfing", false)
        case ("sailing", _): return ("Sail", false)
        case ("windsurfing", _): return ("Windsurf", false)
        case ("kitesurfing", _): return ("Kitesurf", false)
        case ("soccer", _): return ("Soccer", false)
        case ("basketball", _): return ("Basketball", false)
        case ("tennis", _): return ("Tennis", false)
        case ("golf", _): return ("Golf", false)
        case ("dance", _): return ("Dance", false)
        case (_, "pickleball"): return ("Pickleball", false)
        case (_, "padel"): return ("Padel", false)
        default: return ("Workout", false)
        }
    }

    /// "Morning Run", "Evening Weight Training".
    static func defaultName(sportType: String, start: Date) -> String {
        let hour = Calendar.current.component(.hour, from: start)
        let part = switch hour {
        case 4..<12: "Morning"
        case 12..<17: "Afternoon"
        case 17..<21: "Evening"
        default: "Night"
        }
        return "\(part) \(sportName(sportType))"
    }

    /// "WeightTraining" → "Weight Training", with a few shorter words.
    static func sportName(_ type: String) -> String {
        switch type {
        case "HighIntensityIntervalTraining": return "HIIT"
        case "EBikeRide": return "E-Bike Ride"
        case "EMountainBikeRide": return "E-Mountain Bike Ride"
        default:
            return type.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        }
    }

    /// "3 × 8 @ 185 lb".
    static func setSummary(reps: [Int?], kg: [Double?], unit: WeightUnit) -> String {
        let counts = reps.compactMap { $0 }
        let repText = counts.isEmpty ? "\(reps.count) \(reps.count == 1 ? "set" : "sets")"
            : Set(counts).count == 1 ? "\(reps.count) × \(counts[0])" : counts.map(String.init).joined(separator: ", ")
        let top = kg.compactMap { $0 }.max()
        return repText + (top.map { $0 > 0 ? " @ \(unit.text($0)) \(unit.rawValue)" : "" } ?? "")
    }
}
