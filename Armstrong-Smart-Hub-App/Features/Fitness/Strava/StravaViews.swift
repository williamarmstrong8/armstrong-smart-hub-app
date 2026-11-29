import MapKit
import SwiftUI

// MARK: Account › Strava

/// Setup: the Strava API application's Client ID and Secret, then Connect.
struct StravaSettingsPage: View {
    @State private var strava = Strava.shared
    @State private var clientId = Strava.shared.credentials?.clientId ?? ""
    @State private var clientSecret = Strava.shared.credentials?.clientSecret ?? ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        GlassForm {
            GlassSection {
                LabeledContent("Status", value: strava.isConnected ? "Connected" : strava.isSetUp ? "Not connected" : "Not set up")
                if let name = strava.session?.athleteName { LabeledContent("Athlete", value: name) }
                if strava.isConnected {
                    Button("Disconnect", role: .destructive) { Task { await strava.disconnect() } }
                } else {
                    Button {
                        Task { await connect() }
                    } label: {
                        HStack {
                            Label("Connect Strava", systemImage: "link")
                            Spacer()
                            if working { ProgressView() }
                        }
                    }
                    .disabled(working || clientId.isEmpty || clientSecret.isEmpty)
                }
            } header: {
                Text("Strava")
            } footer: {
                Text(error ?? "Runs and workouts from the watch, and workouts logged here, are drafted for Strava. You look each one over on the Fitness tab, then post it.")
                    .foregroundStyle(error == nil ? HubDesign.secondary : HubDesign.danger)
            }

            GlassSection {
                TextField("Client ID", text: $clientId)
                    .keyboardType(.numberPad)
                    .textContentType(.username)
                SecureField("Client Secret", text: $clientSecret)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            } header: {
                Text("API application")
            } footer: {
                Text("At strava.com/settings/api, create an app with Authorization Callback Domain set to localhost. Paste its Client ID and Client Secret here. They stay in this phone's Keychain.")
            }

            GlassSection {
                Link(destination: URL(string: "https://www.strava.com/settings/api")!) {
                    Label("Open Strava API settings", systemImage: "safari")
                }
            }
        }
        .navigationTitle("Strava")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func connect() async {
        working = true
        error = nil
        defer { working = false }
        strava.setCredentials(clientId: clientId, clientSecret: clientSecret)
        do {
            try await strava.connect()
            await StravaDrafts.shared.checkProcessing()
        } catch Strava.Failure.cancelled {
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: Fitness overview

/// Drafts waiting to be looked over, at the top of Fitness. Hidden when there are none.
struct StravaDraftsCard: View {
    @State private var drafts = StravaDrafts.shared
    @State private var open: StravaDraft?

    var body: some View {
        let pending = drafts.pending
        if !pending.isEmpty {
            FitSection(title: "Ready for Strava", trailing: pending.count == 1 ? "1 to post" : "\(pending.count) to post") {
                VStack(spacing: 0) {
                    ForEach(Array(pending.enumerated()), id: \.element.id) { index, draft in
                        Button { open = draft } label: { StravaDraftRow(draft: draft) }
                            .buttonStyle(.plain)
                        if index < pending.count - 1 { FitDivider() }
                    }
                }
            }
            .sheet(item: $open) { StravaPostSheet(draftId: $0.id) }
        }
    }
}

struct StravaDraftRow: View {
    var draft: StravaDraft

    var body: some View {
        HStack(spacing: 14) {
            TablerIcon(name: icon, size: 22)
                .frame(width: 44, height: 44)
                .glassGlare(.regular.tint(Fit.activity.opacity(0.35)), in: .circle)
            VStack(alignment: .leading, spacing: 3) {
                Text(draft.name).font(.headline).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(Fit.muted).monospacedDigit().lineLimit(1)
            }
            Spacer(minLength: 8)
            Text("Review").font(.callout.weight(.medium)).foregroundStyle(HubDesign.action)
        }
        .padding(.vertical, 10)
        .frame(minHeight: HubLayout.minHitTarget)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the Strava draft")
    }

    private var icon: String {
        switch draft.sportType {
        case "Run", "TrailRun", "VirtualRun": "run"
        case "Walk": "walk"
        case "Hike": "mountain"
        case "Swim": "swimming"
        case let t where t.contains("Ride"): "bike"
        case "Yoga", "Pilates": "yoga"
        default: "barbell"
        }
    }

    private var subtitle: String {
        var parts = [draft.start.formatted(.dateTime.weekday(.abbreviated).hour().minute())]
        if let d = draft.distanceMeters, d > 50 { parts.append(FitnessFormat.distance(d)) }
        parts.append(WatchFormat.raceTime(Int(draft.elapsedSeconds.rounded())))
        return parts.joined(separator: " · ")
    }
}

// MARK: The draft

/// Look over a draft, change anything, then post it. After it's posted the same sheet sends edits.
struct StravaPostSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @AppStorage("workouts.unit") private var unit: WeightUnit = .localDefault
    @State private var drafts = StravaDrafts.shared
    @State private var strava = Strava.shared
    @State private var draft: StravaDraft
    @State private var card: ShareCardData?
    @State private var error: String?
    @State private var confirmSkip = false

    init(draftId: String) {
        _draft = State(initialValue: StravaDrafts.shared.draft(draftId)
            ?? StravaDraft(id: draftId, name: "", description: "", sportType: "Workout", start: .now, elapsedSeconds: 0))
    }

    private var posting: Bool { drafts.posting == draft.id }
    private var posted: Bool { draft.stravaActivityId != nil }

    var body: some View {
        NavigationStack {
            GlassForm {
                if !strava.isConnected {
                    GlassSection {
                        NavigationLink { StravaSettingsPage() } label: { Label("Connect Strava", systemImage: "link") }
                    } footer: {
                        Text(strava.isSetUp ? "Sign in to Strava to post." : "Add your Strava API app's Client ID and Secret, then connect. The draft waits here.")
                    }
                }

                GlassSection {
                    TextField("Title", text: $draft.name)
                        .font(.headline)
                    TextField("How did it go?", text: $draft.description, axis: .vertical)
                        .lineLimit(3...12)
                } header: {
                    Text("Post")
                }

                GlassSection {
                    Picker("Sport", selection: $draft.sportType) {
                        ForEach(StravaDrafts.sportTypes, id: \.self) { Text(StravaDrafts.sportName($0)).tag($0) }
                    }
                    Toggle("Commute", isOn: $draft.commute)
                    Toggle("Indoors (trainer or treadmill)", isOn: $draft.trainer)
                    Toggle("Mute from home feeds", isOn: $draft.hideFromHome)
                } header: {
                    Text("Details")
                } footer: {
                    Text(source)
                }

                GlassSection {
                    ShareCardPreview(data: card)
                } header: {
                    Text("Share card")
                } footer: {
                    Text("Strava's API can't attach photos, so save the card and add it in the Strava app.")
                }

                if let error = error ?? draft.error {
                    ErrorBanner(message: error) { Task { await post() } }
                }

                GlassSection {
                    if posted, let id = draft.stravaActivityId {
                        Button("Open in Strava", systemImage: "arrow.up.right.square") { openURL(Strava.activityURL(id)) }
                    }
                    if draft.status == .draft {
                        Button("Don't post this", role: .destructive) { confirmSkip = true }
                    }
                }
            }
            .navigationTitle(posted ? "On Strava" : draft.status == .processing ? "Strava is processing" : "Strava draft")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { save(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if posting {
                        ProgressView()
                    } else {
                        Button(posted ? "Update" : draft.status == .processing ? "Check" : "Post") { Task { await post() } }
                            .fontWeight(.semibold)
                            .disabled(!strava.isConnected || draft.name.trimmingCharacters(in: .whitespaces).isEmpty
                                      || (posted && !draft.editedSincePost && !changed))
                    }
                }
            }
            .confirmationDialog("Don't post this to Strava?", isPresented: $confirmSkip, titleVisibility: .visible) {
                Button("Don't post", role: .destructive) {
                    drafts.skip(draft.id)
                    dismiss()
                }
            } message: {
                Text("It stays in the app. You can still draft it again from its page.")
            }
            .task { await loadCard() }
        }
    }

    /// Edits not yet saved to the store.
    private var changed: Bool { drafts.draft(draft.id)?.details != draft.details }

    private var source: String {
        if posted { return "Already on Strava. Changes here are sent when you tap Update." }
        if draft.hasFit { return "Sends the watch's own file, as Garmin Connect would: GPS, heart rate, laps and all." }
        return "No watch recording, so it's posted as a manual activity with the time and sets."
    }

    private func save() {
        drafts.update(draft)
        if let saved = drafts.draft(draft.id) { draft = saved }
    }

    private func post() async {
        save()
        error = nil
        do {
            try await drafts.post(draft.id)
            if let saved = drafts.draft(draft.id) { draft = saved }
            if draft.status == .posted { dismiss() }
        } catch {
            if let saved = drafts.draft(draft.id) { draft = saved }
            self.error = error.localizedDescription
        }
    }

    private func loadCard() async {
        if let workout = draft.workoutId, let detail = await WorkoutStore.shared.detail(workout, api: session.api) {
            card = ShareCardData(workout: detail, unit: unit)
            // A watch recording of the same session has the route and heart rate; prefer it for runs.
            if let file = draft.activityFileId, draft.distanceMeters ?? 0 > 50,
               let activity = await FitnessStore.shared.detail(file, api: session.api) {
                card = ShareCardData(activity: activity.activity, detail: activity, title: draft.name)
            }
        } else if let file = draft.activityFileId, let detail = await FitnessStore.shared.detail(file, api: session.api) {
            card = ShareCardData(activity: detail.activity, detail: detail, title: draft.name)
        }
    }
}

// MARK: On a summary page

/// The bottom of an activity or workout page: the share card with one-tap Save to Photos, and
/// the Strava post (review the draft, see it's posted, or draft one for an older session).
struct StravaShareSection: View {
    enum Source {
        case activity(FitnessActivity, FitnessActivityDetail?)
        case workout(WorkoutDetail)
    }

    var source: Source
    @AppStorage("workouts.unit") private var unit: WeightUnit = .localDefault
    @Environment(\.openURL) private var openURL
    @State private var drafts = StravaDrafts.shared
    @State private var open: StravaDraft?

    var body: some View {
        FitSection(title: "Share", trailing: status) {
            ShareCardPreview(data: data)
            Button {
                open = existing ?? makeDraft()
            } label: {
                Label(buttonTitle, systemImage: existing?.status == .posted ? "checkmark.circle" : "paperplane")
                    .font(.callout.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassGlare(.regular.tint(Fit.activity.opacity(0.35)).interactive(), in: .rect(cornerRadius: HubLayout.controlRadius, style: .continuous))
            if let id = existing?.stravaActivityId {
                Button("Open in Strava") { openURL(Strava.activityURL(id)) }
                    .font(.callout)
                    .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
            }
        }
        .sheet(item: $open) { StravaPostSheet(draftId: $0.id) }
    }

    private var data: ShareCardData {
        switch source {
        case let .activity(activity, detail): ShareCardData(activity: activity, detail: detail, title: existing?.name)
        case let .workout(workout): ShareCardData(workout: workout, unit: unit)
        }
    }

    private var existing: StravaDraft? {
        switch source {
        case let .activity(activity, _): drafts.draft(activity: activity.id)
        case let .workout(workout): drafts.draft(workout: workout.id) ?? workout.activityId.flatMap { drafts.draft(activity: $0) }
        }
    }

    private var status: String? {
        switch existing?.status {
        case .posted: "On Strava"
        case .processing: "Processing"
        case .draft: "Draft ready"
        default: nil
        }
    }

    private var buttonTitle: String {
        switch existing?.status {
        case .posted: "Edit on Strava"
        case .processing: "Check Strava"
        case .draft: "Review Strava post"
        case .skipped: "Post to Strava after all"
        case nil: "Post to Strava"
        }
    }

    private func makeDraft() -> StravaDraft {
        switch source {
        case let .activity(activity, detail): drafts.makeDraft(for: activity, detail: detail)
        case let .workout(workout): drafts.makeDraft(for: workout)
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

/// The route on a map, like Strava's, with start and finish.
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

/// One row per mile or kilometre: pace, a bar, elevation change and heart rate, as Strava lays them out.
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
