import MapKit
import SwiftUI

// MARK: On a summary page

/// The bottom of an activity or workout page: the share card, with one-tap Save to Photos.
struct ActivityShareSection: View {
    enum Source {
        case activity(FitnessActivity, FitnessActivityDetail?)
        case workout(WorkoutDetail)
    }

    var source: Source
    @AppStorage("workouts.unit") private var unit: WeightUnit = .localDefault

    var body: some View {
        FitSection(title: "Share") {
            ShareCardPreview(data: data)
        }
    }

    private var data: ShareCardData {
        switch source {
        case let .activity(activity, detail): ShareCardData(activity: activity, detail: detail)
        case let .workout(workout): ShareCardData(workout: workout, unit: unit)
        }
    }
}

/// The rendered card, tap to see it full size, with Save to Photos (one tap) and Share.
struct ShareCardPreview: View {
    var data: ShareCardData?
    @State private var image: UIImage?
    @State private var saved = false
    @State private var saving = false
    @State private var error: String?
    @State private var fullScreen = false

    var body: some View {
        VStack(spacing: 14) {
            Group {
                if let image {
                    Button { fullScreen = true } label: {
                        Image(uiImage: image).resizable().scaledToFit()
                            .clipShape(.rect(cornerRadius: 18, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Share card. Opens full size.")
                } else {
                    RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Fit.track)
                        .aspectRatio(ShareCardLayout.size.width / ShareCardLayout.size.height, contentMode: .fit)
                        .overlay { if data != nil { ProgressView() } }
                }
            }
            .frame(maxHeight: 420)
            .frame(maxWidth: .infinity)

            HStack(spacing: 12) {
                Button { Task { await save() } } label: {
                    Label(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(image == nil || saving)
                .glassGlare(.regular.tint(Fit.action.opacity(0.35)).interactive(), in: .rect(cornerRadius: HubLayout.controlRadius, style: .continuous))
                .hubAnimation(value: saved)

                if let image {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("Workout", image: Image(uiImage: image))) {
                        Image(systemName: "square.and.arrow.up").font(.callout.weight(.semibold))
                            .frame(width: HubLayout.minHitTarget + 8, height: HubLayout.minHitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .glassGlare(.regular.interactive(), in: .rect(cornerRadius: HubLayout.controlRadius, style: .continuous))
                    .accessibilityLabel("Share card")
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(HubDesign.danger) }
        }
        .task(id: key) {
            guard let data else { return }
            image = await ShareCard.render(data)
            saved = false
        }
        .fullScreenCover(isPresented: $fullScreen) {
            ZStack(alignment: .topTrailing) {
                Color.black.ignoresSafeArea()
                if let image { Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity) }
                Button { fullScreen = false } label: {
                    Image(systemName: "xmark").font(.headline).foregroundStyle(.white)
                        .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                        .glassGlare(.regular.interactive(), in: .circle)
                }
                .accessibilityLabel("Close")
                .padding()
            }
            .accessibilityAction(.escape) { fullScreen = false }
        }
    }

    /// Re-render when what's on the card changes.
    private var key: String {
        guard let data else { return "" }
        return [data.title, data.date.description, "\(data.route.count)", "\(data.splits.count)", "\(data.heartRate.count)",
                "\(data.exercises.count)", data.headline.value].joined(separator: "|")
    }

    private func save() async {
        guard let image else { return }
        saving = true
        defer { saving = false }
        do {
            try await ShareCard.saveToPhotos(image)
            error = nil
            saved = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: Route and splits on the activity page

/// The route on a map, with start and finish.
struct RouteMapSection: View {
    var track: ActivityTrack

    var body: some View {
        let coordinates = track.coordinates
        FitSection(title: "Route") {
            Map(initialPosition: .rect(Self.rect(coordinates)), interactionModes: [.zoom, .pan]) {
                MapPolyline(coordinates: coordinates).stroke(Fit.activity, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                if let first = coordinates.first {
                    Annotation("Start", coordinate: first) { Circle().fill(Fit.positive).stroke(.white, lineWidth: 2).frame(width: 12, height: 12) }
                }
                if let last = coordinates.last {
                    Annotation("Finish", coordinate: last) { Circle().fill(.white).stroke(.black.opacity(0.6), lineWidth: 2).frame(width: 12, height: 12) }
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted, pointsOfInterest: .excludingAll))
            .frame(height: 240)
            .clipShape(.rect(cornerRadius: 16, style: .continuous))
        }
    }

    static func rect(_ coordinates: [CLLocationCoordinate2D]) -> MKMapRect {
        let points = coordinates.map { MKMapPoint($0) }
        let minX = points.map(\.x).min() ?? 0, maxX = points.map(\.x).max() ?? 0
        let minY = points.map(\.y).min() ?? 0, maxY = points.map(\.y).max() ?? 0
        let rect = MKMapRect(x: minX, y: minY, width: max(maxX - minX, 300), height: max(maxY - minY, 300))
        return rect.insetBy(dx: -rect.width * 0.15, dy: -rect.height * 0.15)
    }
}

/// One row per mile or kilometre: pace, a bar, elevation change and heart rate.
struct SplitsSection: View {
    var track: ActivityTrack
    var pace: Bool

    var body: some View {
        let metric = Locale.current.measurementSystem == .metric
        let unit = metric ? 1000.0 : 1609.344
        let splits = track.splits
        let speeds = splits.map(\.speed).filter { $0 > 0 }
        let fastest = speeds.max() ?? 1, slowest = speeds.min() ?? 0
        FitSection(title: "Splits", trailing: metric ? "per km" : "per mile") {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text(metric ? "Km" : "Mi").frame(width: 30, alignment: .leading)
                    Text(pace ? "Pace" : "Speed").frame(width: 52, alignment: .leading)
                    Spacer()
                    Text("Elev").frame(width: 40, alignment: .trailing)
                    Text("HR").frame(width: 32, alignment: .trailing)
                }
                .font(Fit.axis).foregroundStyle(Fit.muted).padding(.bottom, 6)
                ForEach(Array(splits.enumerated()), id: \.offset) { index, split in
                    VStack(spacing: 0) {
                        HStack(spacing: 12) {
                            Text(split.meters >= unit * 0.98 ? "\(index + 1)" : String(format: "%.1f", split.meters / unit))
                                .font(Fit.label).foregroundStyle(Fit.faint).monospacedDigit().frame(width: 30, alignment: .leading)
                            Text(pace ? ShareCardData.pace(split.speed) : ShareCardData.speed(split.speed))
                                .font(.subheadline).monospacedDigit().frame(width: 52, alignment: .leading)
                            GeometryReader { geo in
                                let share = fastest > slowest ? 0.25 + 0.75 * (split.speed - slowest) / (fastest - slowest) : 1
                                Capsule().fill(split.speed == fastest ? Fit.activity : Fit.activity.opacity(0.55))
                                    .frame(width: max(3, geo.size.width * share), height: 4).frame(maxHeight: .infinity)
                            }
                            .frame(height: 10)
                            Text(split.elevation.map { e in
                                let v = Int((metric ? e : e * 3.28084).rounded())
                                return v > 0 ? "+\(v)" : "\(v)"
                            } ?? "–")
                            .font(.subheadline).monospacedDigit().foregroundStyle(Fit.muted).frame(width: 40, alignment: .trailing)
                            Text(split.avgHr.map(String.init) ?? "–").font(.subheadline).monospacedDigit().foregroundStyle(Fit.muted)
                                .frame(width: 32, alignment: .trailing)
                        }
                        .padding(.vertical, 10)
                        if index < splits.count - 1 { FitDivider() }
                    }
                }
            }
        }
    }
}
