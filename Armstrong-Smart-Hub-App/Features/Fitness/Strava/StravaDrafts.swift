import Foundation
import UIKit
import UserNotifications

/// A post waiting for Strava: drafted the moment a run or workout reaches the phone, looked over
/// and edited in the app, then pushed with one tap.
///
/// Two ways in:
/// - The watch hands over an activity file (WatchFiles' sync). Its FIT file is kept here, since
///   FitStore drops raw files once they're read, and goes to Strava as-is, the way Garmin Connect
///   sends it: GPS, heart rate, laps, everything.
/// - A workout logged in the app is finished (WorkoutStore.finish). It becomes a Weight Training
///   draft with the exercises written out. If the watch recorded the same session, its file joins
///   that draft when it arrives, so it's posted once, with heart rate.
struct StravaDraft: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        /// Waiting for him to look it over.
        case draft
        /// Uploaded; Strava is still turning the file into an activity.
        case processing
        case posted
        /// He chose not to post it.
        case skipped
    }

    var id: String
    /// The watch's activity file, when there is one (fitness_activities.file_id).
    var activityFileId: String?
    /// The workout logged in the app, when there is one.
    var workoutId: String?
    var hasFit = false

    var name: String
    var description: String
    var sportType: String
    var trainer = false
    var commute = false
    var hideFromHome = false

    var start: Date
    var elapsedSeconds: Double
    var distanceMeters: Double?

    var status: Status = .draft
    var error: String?
    var uploadId: String?
    var stravaActivityId: Int?
    var createdAt = Date.now
    var postedAt: Date?
    /// Edits made after posting that haven't been sent yet.
    var editedSincePost = false

    var end: Date { start.addingTimeInterval(elapsedSeconds) }
    var isPending: Bool { status == .draft }

    var details: Strava.Details {
        Strava.Details(name: name, description: description, sportType: sportType, trainer: trainer, commute: commute, hideFromHome: hideFromHome)
    }
}

@MainActor
@Observable
final class StravaDrafts {
    static let shared = StravaDrafts()
    static let notificationCategory = "strava.draft"

    private(set) var drafts: [StravaDraft] = []
    /// The draft being sent right now.
    private(set) var posting: String?

    private let root: URL

    /// Only activities this recent are drafted, so history coming off the watch or being read again
    /// doesn't flood the list.
    private static let freshness: TimeInterval = 3 * 86400

    private init() {
        root = URL.applicationSupportDirectory.appending(path: "Strava", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root.appending(path: "fit"), withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = root
        try? url.setResourceValues(values)
        if let data = try? Data(contentsOf: root.appending(path: "drafts.json")),
           let saved = try? JSONDecoder().decode([StravaDraft].self, from: data) {
            drafts = saved
        }
        prune()
    }

    var pending: [StravaDraft] { drafts.filter(\.isPending).sorted { $0.start > $1.start } }

    func draft(_ id: String) -> StravaDraft? { drafts.first { $0.id == id } }
    func draft(activity fileId: String) -> StravaDraft? { drafts.first { $0.activityFileId == fileId } }
    func draft(workout workoutId: String) -> StravaDraft? { drafts.first { $0.workoutId == workoutId } }

    // MARK: From the watch

    /// Called once an activity file has been read into the phone's database, just before FitStore
    /// drops the raw file.
    func watchActivityRead(fileId: String, fit: Data) {
        guard draft(activity: fileId) == nil,
              let row = LocalDB.shared.one(
                "select sport, sub_sport, start_time, elapsed_s, distance_m, avg_hr, metrics from fitness_activities where file_id = ?", [fileId]),
              let start = ISO.parse(row["start_time"] as? String ?? ""),
              Date.now.timeIntervalSince(start) < Self.freshness else { return }
        let sport = row["sport"] as? String ?? "generic"
        let subSport = row["sub_sport"] as? String
        let elapsed = (row["elapsed_s"] as? Double) ?? Double(row["elapsed_s"] as? Int ?? 0)
        let distance = (row["distance_m"] as? Double) ?? (row["distance_m"] as? Int).map(Double.init)
        let metrics = LocalDB.parse(row["metrics"]) as? [String: Any]
        let mapped = Self.sportType(sport: sport, subSport: subSport)

        // The same session logged in the app: give that draft the watch's file.
        if let index = drafts.firstIndex(where: { $0.activityFileId == nil && $0.workoutId != nil && Self.overlaps($0, start: start, seconds: elapsed) }) {
            guard drafts[index].status == .draft else { return }
            guard writeFit(fit, id: drafts[index].id) else { return }
            drafts[index].activityFileId = fileId
            drafts[index].hasFit = true
            drafts[index].elapsedSeconds = max(drafts[index].elapsedSeconds, elapsed)
            save()
            return
        }

        let id = "activity-\(fileId)"
        guard writeFit(fit, id: id) else { return }
        let draft = StravaDraft(
            id: id, activityFileId: fileId, workoutId: nil, hasFit: true,
            name: Self.defaultName(sportType: mapped.type, start: start),
            description: Self.describe(sport: sport, distance: distance, elapsed: elapsed, metrics: metrics),
            sportType: mapped.type, trainer: mapped.trainer,
            start: start, elapsedSeconds: elapsed, distanceMeters: distance)
        drafts.append(draft)
        save()
        notify(draft)
    }

    // MARK: From the app

    /// A workout logged in the app was finished.
    func workoutFinished(_ workout: ActiveWorkout) {
        let workoutId = workout.id.uuidString.lowercased()
        guard draft(workout: workoutId) == nil else { return }
        let end = workout.endedAt ?? .now
        let elapsed = end.timeIntervalSince(workout.startedAt)
        let description = Self.describe(workout)

        // The watch's recording already came in: put the workout's name and sets on its draft.
        if let index = drafts.firstIndex(where: { $0.workoutId == nil && $0.activityFileId != nil && Self.overlaps($0, start: workout.startedAt, seconds: elapsed) }) {
            guard drafts[index].status == .draft else { return }
            drafts[index].workoutId = workoutId
            drafts[index].name = workout.name
            drafts[index].description = [description, drafts[index].description].filter { !$0.isEmpty }.joined(separator: "\n\n")
            save()
            return
        }

        let draft = StravaDraft(
            id: "workout-\(workoutId)", activityFileId: nil, workoutId: workoutId, hasFit: false,
            name: workout.name, description: description, sportType: "WeightTraining",
            start: workout.startedAt, elapsedSeconds: elapsed, distanceMeters: nil)
        drafts.append(draft)
        save()
        notify(draft)
    }

    /// A draft for an older activity or workout, from its page.
    func makeDraft(for activity: FitnessActivity, detail: FitnessActivityDetail?) -> StravaDraft {
        if let existing = draft(activity: activity.id) { return existing }
        let mapped = Self.sportType(sport: activity.sport, subSport: activity.subSport)
        let start = activity.start ?? .now
        let draft = StravaDraft(
            id: "activity-\(activity.id)", activityFileId: activity.id, workoutId: nil, hasFit: hasFit("activity-\(activity.id)"),
            name: Self.defaultName(sportType: mapped.type, start: start),
            description: Self.describe(sport: activity.sport, distance: activity.distanceMeters, elapsed: activity.elapsedSeconds ?? 0, extras: detail?.extras),
            sportType: mapped.type, trainer: mapped.trainer,
            start: start, elapsedSeconds: activity.elapsedSeconds ?? activity.duration ?? 0, distanceMeters: activity.distanceMeters)
        drafts.append(draft)
        save()
        return draft
    }

    func makeDraft(for workout: WorkoutDetail) -> StravaDraft {
        if let existing = draft(workout: workout.id) { return existing }
        let start = workout.start ?? .now
        let draft = StravaDraft(
            id: "workout-\(workout.id)", activityFileId: workout.activityId, workoutId: workout.id,
            hasFit: false, name: workout.name, description: Self.describe(workout), sportType: "WeightTraining",
            start: start, elapsedSeconds: (workout.end ?? start).timeIntervalSince(start), distanceMeters: nil)
        drafts.append(draft)
        save()
        return draft
    }

    // MARK: Editing

    func update(_ draft: StravaDraft) {
        guard let index = drafts.firstIndex(where: { $0.id == draft.id }) else { return }
        var draft = draft
        if draft.status == .posted, drafts[index].details != draft.details { draft.editedSincePost = true }
        drafts[index] = draft
        save()
    }

    func skip(_ id: String) {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[index].status = .skipped
        removeFit(id)
        save()
    }

    func restore(_ id: String) {
        guard let index = drafts.firstIndex(where: { $0.id == id }), drafts[index].status == .skipped else { return }
        drafts[index].status = .draft
        save()
    }

    // MARK: Posting

    /// Sends a draft to Strava: its FIT file when it has one, else a manual activity. Once it's
    /// there, a second call sends any edits.
    func post(_ id: String) async throws {
        guard posting == nil, var draft = draft(id) else { return }
        let strava = Strava.shared
        guard strava.isSetUp else { throw Strava.Failure.notSetUp }
        guard strava.isConnected else { throw Strava.Failure.notConnected }
        posting = id
        defer { posting = nil }
        do {
            if let activity = draft.stravaActivityId {
                try await strava.update(activityId: activity, details: draft.details)
                draft.editedSincePost = false
            } else if draft.status == .processing, let upload = draft.uploadId {
                try await finishProcessing(&draft, upload: upload)
            } else if draft.hasFit, let fit = try? Data(contentsOf: fitURL(id)) {
                do {
                    let result = try await strava.upload(fit: fit, externalId: draft.activityFileId ?? draft.id, details: draft.details)
                    draft.uploadId = result.uploadId
                    if let activity = result.activityId {
                        try await posted(&draft, activity: activity)
                    } else {
                        draft.status = .processing
                    }
                } catch Strava.Failure.strava(let message) {
                    // Already on Strava (uploaded from somewhere else, or a retry): take that activity.
                    guard let activity = Self.duplicateActivity(message) else { throw Strava.Failure.strava(message) }
                    try await posted(&draft, activity: activity, sendDetails: true)
                }
            } else {
                let activity = try await strava.createActivity(details: draft.details, start: draft.start,
                                                               elapsedSeconds: Int(draft.elapsedSeconds.rounded()),
                                                               distanceMeters: draft.distanceMeters)
                try await posted(&draft, activity: activity, sendDetails: draft.hideFromHome)
            }
            draft.error = nil
        } catch {
            draft.error = error.localizedDescription
            store(draft)
            throw error
        }
        store(draft)
    }

    /// Uploads Strava was still working on when the app last looked.
    func checkProcessing() async {
        for draft in drafts where draft.status == .processing && draft.uploadId != nil {
            try? await post(draft.id)
        }
    }

    private func finishProcessing(_ draft: inout StravaDraft, upload: String) async throws {
        let status = try await Strava.shared.uploadStatus(upload)
        if let activity = status.activity_id {
            try await posted(&draft, activity: activity)
        } else if let error = status.error {
            if let activity = Self.duplicateActivity(error) {
                try await posted(&draft, activity: activity, sendDetails: true)
            } else {
                // Strava couldn't read it; back to a draft so it can go again.
                draft.status = .draft
                draft.uploadId = nil
                throw Strava.Failure.strava(error)
            }
        }
    }

    /// Marks it posted and drops the FIT copy. Settings the upload can't carry (muting it from
    /// the home feed) go in a follow-up edit.
    private func posted(_ draft: inout StravaDraft, activity: Int, sendDetails: Bool? = nil) async throws {
        draft.stravaActivityId = activity
        draft.status = .posted
        draft.postedAt = .now
        draft.editedSincePost = false
        removeFit(draft.id)
        if sendDetails ?? draft.hideFromHome {
            try? await Strava.shared.update(activityId: activity, details: draft.details)
        }
    }

    private func store(_ draft: StravaDraft) {
        guard let index = drafts.firstIndex(where: { $0.id == draft.id }) else { return }
        drafts[index] = draft
        save()
    }

    /// "… duplicate of activity 21234316" → 21234316.
    static func duplicateActivity(_ message: String) -> Int? {
        guard message.localizedCaseInsensitiveContains("duplicate"),
              let range = message.range(of: "activity[^0-9]*([0-9]+)", options: .regularExpression) else { return nil }
        return Int(message[range].filter(\.isNumber))
    }

    // MARK: Files

    private func fitURL(_ id: String) -> URL { root.appending(path: "fit/\(id).fit") }

    func hasFit(_ id: String) -> Bool { FileManager.default.fileExists(atPath: fitURL(id).path) }

    private func writeFit(_ data: Data, id: String) -> Bool {
        do {
            try data.write(to: fitURL(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    private func removeFit(_ id: String) { try? FileManager.default.removeItem(at: fitURL(id)) }

    private func save() {
        guard let data = try? JSONEncoder().encode(drafts) else { return }
        try? data.write(to: root.appending(path: "drafts.json"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Posted and skipped drafts are kept a month (so a page still knows it's on Strava), then go.
    private func prune() {
        let cutoff = Date.now.addingTimeInterval(-30 * 86400)
        let old = drafts.filter { ($0.status == .posted || $0.status == .skipped) && ($0.postedAt ?? $0.createdAt) < cutoff }
        guard !old.isEmpty else { return }
        for draft in old { removeFit(draft.id) }
        drafts.removeAll { old.map(\.id).contains($0.id) }
        save()
    }

    // MARK: Notification

    private func notify(_ draft: StravaDraft) {
        let content = UNMutableNotificationContent()
        content.title = "Ready for Strava"
        let distance = draft.distanceMeters.flatMap { $0 > 50 ? FitnessFormat.distance($0) : nil }
        content.body = [draft.name, distance].compactMap { $0 }.joined(separator: " · ") + ". Look it over and post it."
        content.categoryIdentifier = Self.notificationCategory
        content.userInfo = ["draft": draft.id]
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "strava-\(draft.id)", content: content, trigger: nil))
    }

    // MARK: Wording

    static func overlaps(_ draft: StravaDraft, start: Date, seconds: Double) -> Bool {
        let end = start.addingTimeInterval(seconds)
        let shared = min(draft.end, end).timeIntervalSince(max(draft.start, start))
        return shared > 0.5 * max(1, min(draft.elapsedSeconds, seconds))
    }

    /// Strava's sport type for the watch's sport and sub-sport, and whether it was indoors.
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

    /// Strava's own default: "Morning Run", "Evening Weight Training".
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

    /// "WeightTraining" → "Weight Training", with a few of Strava's own words.
    static func sportName(_ type: String) -> String {
        switch type {
        case "HighIntensityIntervalTraining": return "HIIT"
        case "EBikeRide": return "E-Bike Ride"
        case "EMountainBikeRide": return "E-Mountain Bike Ride"
        default:
            return type.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
        }
    }

    static let sportTypes = [
        "Run", "TrailRun", "VirtualRun", "Walk", "Hike", "Ride", "MountainBikeRide", "GravelRide", "EBikeRide",
        "EMountainBikeRide", "VirtualRide", "Velomobile", "Handcycle", "Swim", "WeightTraining", "Workout", "Crossfit",
        "HighIntensityIntervalTraining", "Yoga", "Pilates", "Elliptical", "StairStepper", "Rowing", "VirtualRow",
        "RockClimbing", "AlpineSki", "BackcountrySki", "NordicSki", "Snowboard", "Snowshoe", "IceSkate", "InlineSkate",
        "RollerSki", "Skateboard", "Wheelchair", "Canoeing", "Kayaking", "StandUpPaddling", "Surfing", "Kitesurf",
        "Windsurf", "Sail", "Soccer", "Basketball", "Tennis", "Pickleball", "Padel", "Squash", "Racquetball",
        "Badminton", "TableTennis", "Volleyball", "Cricket", "Golf", "Dance", "PhysicalTherapy",
    ]

    /// A first line for a watch activity: what it trained and any records, from the watch's own verdicts.
    private static func describe(sport: String, distance: Double?, elapsed: Double, metrics: [String: Any]?) -> String {
        let extras = metrics?["extras"] as? [String: Any]
        let benefit = extras?["primaryBenefit"] as? String
        let efforts = (extras?["bestEfforts"] as? [[String: Any]] ?? []).compactMap { e -> (Double, Double)? in
            guard e["personalRecord"] as? Bool == true, let m = e["meters"] as? Double, let s = e["seconds"] as? Double else { return nil }
            return (m, s)
        }
        let effect = (metrics?["watch"] as? [String: Any])?["trainingEffect"] as? Double
        return describe(benefit: benefit, records: efforts, effect: effect)
    }

    private static func describe(sport: String, distance: Double?, elapsed: Double, extras: ActivityExtras?) -> String {
        describe(benefit: extras?.primaryBenefit,
                 records: (extras?.bestEfforts ?? []).filter(\.personalRecord).map { ($0.meters, $0.seconds) }, effect: nil)
    }

    private static func describe(benefit: String?, records: [(Double, Double)], effect: Double?) -> String {
        var lines: [String] = []
        for (meters, seconds) in records.sorted(by: { $0.0 < $1.0 }) {
            lines.append("PR: \(effortName(meters)) in \(WatchFormat.raceTime(Int(seconds.rounded())))")
        }
        if let benefit, benefit != "none" {
            let word = benefit == "vo2max" ? "VO2 max" : benefit.replacingOccurrences(of: "_", with: " ").capitalized
            lines.append("Trained: \(word)" + (effect.map { String(format: " · aerobic %.1f", $0) } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    private static func effortName(_ meters: Double) -> String {
        switch Int(meters.rounded()) {
        case 400: "400 m"
        case 805, 804: "½ mile"
        case 1000: "1K"
        case 1609: "1 mile"
        case 3219: "2 mile"
        case 5000: "5K"
        case 10000: "10K"
        case 15000: "15K"
        case 16093: "10 mile"
        case 20000: "20K"
        case 21097, 21098: "half marathon"
        case 42195: "marathon"
        default: FitnessFormat.distance(meters)
        }
    }

    /// Each exercise's working sets: "Bench Press: 3 × 8 @ 185 lb".
    static func describe(_ workout: ActiveWorkout) -> String {
        workout.exercises.compactMap { exercise -> String? in
            let sets = exercise.sets.filter { $0.completedAt != nil && $0.kind != .warmup }
            guard !sets.isEmpty else { return nil }
            if exercise.isDuration { return "\(exercise.name): \(sets.count) \(sets.count == 1 ? "set" : "sets")" }
            return line(exercise.name, reps: sets.map(\.repCount), kg: sets.map { $0.weight(workout.unit) }, unit: workout.unit)
        }.joined(separator: "\n")
    }

    static func describe(_ workout: WorkoutDetail) -> String {
        let unit = WeightUnit.localDefault
        return workout.exercises.compactMap { group -> String? in
            let sets = group.sets.filter { $0.kind != "warmup" }
            guard !sets.isEmpty else { return nil }
            return line(group.name, reps: sets.map(\.reps), kg: sets.map(\.weightKg), unit: unit)
        }.joined(separator: "\n")
    }

    private static func line(_ name: String, reps: [Int?], kg: [Double?], unit: WeightUnit) -> String {
        "\(name): \(setSummary(reps: reps, kg: kg, unit: unit))"
    }

    /// "3 × 8 @ 185 lb", or "8, 8, 6 @ 185 lb" when the reps differ; the weight is the heaviest.
    static func setSummary(reps: [Int?], kg: [Double?], unit: WeightUnit) -> String {
        let counts = reps.compactMap { $0 }
        let repText = counts.isEmpty ? "\(reps.count) \(reps.count == 1 ? "set" : "sets")"
            : Set(counts).count == 1 ? "\(reps.count) × \(counts[0])" : counts.map(String.init).joined(separator: ", ")
        let top = kg.compactMap { $0 }.max()
        return repText + (top.map { $0 > 0 ? " @ \(unit.text($0)) \(unit.rawValue)" : "" } ?? "")
    }
}
