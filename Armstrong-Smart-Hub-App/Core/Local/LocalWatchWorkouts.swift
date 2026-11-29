import CryptoKit
import Foundation

/// Strength sessions recorded on the watch become workouts in the log, with
/// the sets the watch counted (exercise, reps, weight), so a session done
/// without the phone still shows up next to the ones logged in the app.
///
/// A session the app already logged (an app workout overlapping it in time)
/// is left alone: that workout already uses the watch's heart rate. Each
/// imported workout has an id made from the watch file's, so reading the
/// file again replaces it instead of adding a copy. Runs and rides stay in
/// Fitness › Activities.
nonisolated enum LocalWatchWorkouts {
    /// The watch's exercise categories (FIT `exercise_category`) mapped to the library.
    static let watchExercises: [String: String] = [
        "bench_press": "bench-press-barbell", "calf_raise": "standing-calf-raise-machine", "curl": "bicep-curl-dumbbell",
        "deadlift": "deadlift-barbell", "squat": "squat-barbell", "pull_up": "pull-up", "push_up": "push-up",
        "row": "dumbbell-row", "shoulder_press": "shoulder-press-dumbbell", "lunge": "lunge-dumbbell", "plank": "plank",
        "lateral_raise": "lateral-raise-dumbbell", "leg_curl": "lying-leg-curl-machine", "shrug": "shrug-dumbbell",
        "triceps_extension": "overhead-triceps-extension-cable", "crunch": "crunch", "sit_up": "decline-sit-up",
        "hip_raise": "hip-raise-bent-knee", "leg_raise": "hanging-leg-raise", "hyperextension": "hyperextension-on-bench",
    ]

    static let note = "Recorded on the watch."
    private static let importedKey = "workouts.watchImport.v1"

    /// Logs one watch activity as a workout if it was a strength session.
    static func importWatch(fileId: String) {
        guard let a = LocalHub.db.one(
            "select file_id, sport, sub_sport, start_time, elapsed_s, hr_series, metrics from fitness_activities where file_id = ?",
            [fileId]) else { return }
        importWatch(a)
    }

    /// Once: the strength sessions the watch sent before this existed.
    static func importEarlierWatchWorkouts() {
        guard !UserDefaults.standard.bool(forKey: importedKey) else { return }
        UserDefaults.standard.set(true, forKey: importedKey)
        let rows = LocalHub.db.query(
            """
            select file_id, sport, sub_sport, start_time, elapsed_s, hr_series, metrics from fitness_activities
             where sub_sport = 'strength_training' or sport in ('training', 'fitness_equipment')
            """)
        for a in rows { importWatch(a) }
    }

    private static func importWatch(_ a: LocalDB.Row) {
        let sport = a["sport"] as? String ?? ""
        let subSport = a["sub_sport"] as? String
        let metrics = LocalDB.parse(a["metrics"]) as? [String: Any]
        let sets = ((metrics?["extras"] as? [String: Any])?["sets"] as? [[String: Any]]) ?? []
        let strength = subSport == "strength_training" || (sport == "training" && (subSport == nil || subSport == "generic")) || !sets.isEmpty
        guard strength, sport != "running", sport != "cycling", sport != "swimming",
              let fileId = a["file_id"] as? String,
              let startText = a["start_time"] as? String, let start = LocalDB.date(startText),
              let seconds = LocalHub.number(a["elapsed_s"]), seconds >= 60 else { return }
        let end = start.addingTimeInterval(seconds)
        let id = workoutId(fileId)

        // Logged in the app already (or imported before under this id): leave it.
        let overlap = LocalHub.db.one(
            "select id from workouts where id <> ? and julianday(started_at) < julianday(?) and julianday(ended_at) > julianday(?) limit 1",
            [id, LocalDB.iso(end), LocalDB.iso(start)])
        guard overlap == nil else { return }

        // Consecutive sets of the same exercise make one exercise.
        var exercises: [[String: Any]] = []
        var current: String?
        var group: [[String: Any]] = []
        func flush() {
            guard let key = current, !group.isEmpty else { return }
            let libraryId = watchExercises[key]
            let name = libraryId.flatMap { lid in LocalWorkouts.library.first(where: { $0["id"] as? String == lid })?["name"] as? String } ?? title(key)
            exercises.append(["exerciseId": libraryId ?? "watch-\(key.replacingOccurrences(of: "_", with: "-"))",
                              "name": name, "sets": group])
            group = []
        }
        for s in sets {
            let key = s["exercise"] as? String ?? "exercise"
            guard key != "warm_up" else { continue }
            if key != current { flush(); current = key }
            let at = LocalDB.date(s["at"] as? String)
            let duration = LocalHub.number(s["seconds"])
            let weight = LocalHub.number(s["weightKg"]).flatMap { $0 > 0 ? $0 : nil }
            let reps = LocalHub.int(s["reps"]).flatMap { $0 > 0 ? $0 : nil }
            let setStart = at.flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil } ?? start
            let done = setStart.addingTimeInterval(duration ?? 0)
            group.append([
                "kind": "normal", "weightKg": weight ?? NSNull(), "reps": reps ?? NSNull(),
                "durationSeconds": reps == nil ? (duration ?? NSNull()) : NSNull(),
                "startedAt": LocalDB.iso(setStart), "completedAt": LocalDB.iso(done),
            ])
        }
        flush()

        let body: [String: Any] = [
            "id": id, "name": defaultName(start), "startedAt": LocalDB.iso(start), "endedAt": LocalDB.iso(end),
            "notes": note, "heartRate": LocalDB.parse(a["hr_series"]) as? [[Any]] ?? [],
            "exercises": exercises,
        ]
        guard let input = LocalWorkouts.WorkoutInput(body) else { return }
        LocalWorkouts.save(input)
    }

    /// A workout logged in the app replaces the watch's copy of the same session.
    static func dropImported(overlapping w: LocalWorkouts.WorkoutInput) {
        let start = LocalWorkouts.ms(w.startedAt), end = LocalWorkouts.ms(w.endedAt)
        let files = LocalHub.db.query(
            "select file_id from fitness_activities where start_ms < ? and start_ms + coalesce(elapsed_s, 0) * 1000 > ?",
            [Int(end), Int(start)])
        for f in files {
            guard let fileId = f["file_id"] as? String else { continue }
            let id = workoutId(fileId)
            if id != w.id { LocalHub.db.run("delete from workouts where id = ?", [id]) }
        }
    }

    /// A stable uuid for a watch file, so re-reading it replaces its workout.
    static func workoutId(_ fileId: String) -> String {
        var b = Array(SHA256.hash(data: Data("watch-workout.\(fileId)".utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        let hex = b.map { String(format: "%02x", $0) }.joined()
        let c = Array(hex)
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(c[$0]) }.joined(separator: "-")
    }

    /// "Morning workout", like a workout started in the app.
    private static func defaultName(_ date: Date) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 4..<12: "Morning workout"
        case 12..<17: "Afternoon workout"
        case 17..<22: "Evening workout"
        default: "Night workout"
        }
    }

    private static func title(_ key: String) -> String {
        key.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }
}
