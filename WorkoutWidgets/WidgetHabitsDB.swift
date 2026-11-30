import Foundation
import SQLite3

/// The habits widget's window onto the phone's database (the app's LocalDB file in the App Group),
/// so the widget shows what the app and NFC taps logged, and its buttons write there too. The app
/// owns the schema: this only reads and writes rows, and gives up (nil) on a database the app
/// hasn't brought up to schema step 12 yet.
nonisolated enum WidgetHabitsDB {
    private static let appGroup = "group.com.paularmstrong.ArmstrongSmartHubApp"
    private static let historyDays = 365

    private static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appendingPathComponent("Library/Application Support/hub.sqlite")
    }

    // MARK: Read

    /// Today's board, streaks and half-done circles included.
    static func snapshot(today: String = SharedDay.string()) -> HabitsSnapshot? {
        with { db in
            let habits = query(db, "select id, name, color, icon, per_day, source from habits where not archived order by position, created_at")
            let from = SharedDay.shift(today, -(historyDays + 1))
            var done = Set<String>()
            for r in query(db, """
                select c.habit_id, c.date from habit_completions c join habits h on h.id = c.habit_id
                 where c.date >= ? and h.source = 'manual' and c.count >= h.per_day
                """, [from]) {
                done.insert(HabitsSnapshot.doneKey(r["habit_id"] as? String ?? "", r["date"] as? String ?? ""))
            }
            let workoutIds = Set(habits.filter { ($0["source"] as? String) == "workouts" }.compactMap { $0["id"] as? String })
            if !workoutIds.isEmpty {
                let days = workoutDays(db, from: from)
                for id in workoutIds { for d in days { done.insert(HabitsSnapshot.doneKey(id, d)) } }
            }
            var counts: [String: Int] = [:]
            for r in query(db, "select habit_id, count from habit_completions where date = ?", [today]) {
                if let id = r["habit_id"] as? String { counts[id] = r["count"] as? Int }
            }
            let targets = Dictionary(habits.compactMap { h -> (String, Int)? in
                guard let id = h["id"] as? String else { return nil }
                return (id, h["per_day"] as? Int ?? 1)
            }, uniquingKeysWith: { a, _ in a })
            return HabitsSnapshot.build(
                habits: habits.map { h in
                    (id: h["id"] as? String ?? "", name: h["name"] as? String ?? "", color: h["color"] as? String ?? "#0F7B6C", icon: h["icon"] as? String)
                },
                done: done, historyDays: historyDays, today: today,
                targets: targets, counts: counts, fromWorkouts: workoutIds)
        }
    }

    /// Days with a workout in the app or an activity from the watch.
    private static func workoutDays(_ db: OpaquePointer, from: String) -> Set<String> {
        var days = Set<String>()
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        let since = SharedDay.shift(from, -1)
        for r in query(db, "select started_at from workouts where started_at >= ?", [since]) {
            if let s = r["started_at"] as? String, let d = iso.date(from: s) ?? plain.date(from: s) { days.insert(SharedDay.string(d)) }
        }
        let sinceMs = Int64(((plain.date(from: since + "T00:00:00Z") ?? .distantPast).timeIntervalSince1970) * 1000)
        for r in query(db, "select start_ms from fitness_activities where start_ms >= ?", [sinceMs]) {
            if let ms = r["start_ms"] as? Int { days.insert(SharedDay.string(Date(timeIntervalSince1970: Double(ms) / 1000))) }
        }
        return days.filter { $0 >= from }
    }

    // MARK: Write

    /// One more time today, the way tapping its circle in the app does: a morning/night habit fills
    /// the slot for now, and a full circle empties.
    /// Returns false when the database can't be used, so the caller can fall back.
    @discardableResult
    static func tap(_ habitId: String, today: String = SharedDay.string()) -> Bool {
        with { db -> Bool in
            guard let h = query(db, "select per_day, source from habits where id = ?", [habitId]).first else { return true }
            if (h["source"] as? String) == "workouts" { return true }
            let target = h["per_day"] as? Int ?? 1
            let row = query(db, "select count, slots from habit_completions where habit_id = ? and date = ?", [habitId, today]).first
            let count = row?["count"] as? Int ?? 0
            var slots = HabitSlots.parse(row?["slots"] as? String, count: count, target: target)
            let next: Int
            if count >= target {
                next = 0
                slots = []
            } else if HabitSlots.names(target) != nil {
                // The slot for now (morning or night), else whichever is still open.
                if let slot = HabitSlots.next(taken: slots, target: target, now: today == SharedDay.string() ? .now : nil) { slots.insert(slot) }
                next = slots.count
            } else {
                next = count + 1
            }
            if next == 0 {
                run(db, "delete from habit_completions where habit_id = ? and date = ?", [habitId, today])
            } else {
                let now = ISO8601DateFormatter()
                now.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                run(db, """
                    insert into habit_completions (habit_id, date, count, last_at, slots) values (?, ?, ?, ?, ?)
                    on conflict (habit_id, date) do update set count = excluded.count, last_at = excluded.last_at, slots = excluded.slots
                    """, [habitId, today, next, now.string(from: .now), HabitSlots.text(slots)])
            }
            return true
        } ?? false
    }

    // MARK: SQLite

    private static func with<T>(_ body: (OpaquePointer) -> T) -> T? {
        guard let url = fileURL, FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db else {
            sqlite3_close_v2(db)
            return nil
        }
        defer { sqlite3_close_v2(db) }
        sqlite3_busy_timeout(db, 3000)
        // Needs the habit counts and morning/night slots the app added in schema steps 11 and 12.
        let version = query(db, "pragma user_version").first?["user_version"] as? Int ?? 0
        guard version >= 12 else { return nil }
        return body(db)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func prepare(_ db: OpaquePointer, _ sql: String, _ args: [Any]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        for (offset, value) in args.enumerated() {
            let i = Int32(offset + 1)
            switch value {
            case let v as String: sqlite3_bind_text(stmt, i, v, -1, transient)
            case let v as Int: sqlite3_bind_int64(stmt, i, Int64(v))
            case let v as Int64: sqlite3_bind_int64(stmt, i, v)
            default: sqlite3_bind_null(stmt, i)
            }
        }
        return stmt
    }

    private static func query(_ db: OpaquePointer, _ sql: String, _ args: [Any] = []) -> [[String: Any]] {
        guard let stmt = prepare(db, sql, args) else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for c in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, c))
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: row[name] = Int(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(stmt, c)
                case SQLITE_TEXT: row[name] = sqlite3_column_text(stmt, c).map { String(cString: $0) }
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }

    private static func run(_ db: OpaquePointer, _ sql: String, _ args: [Any]) {
        guard let stmt = prepare(db, sql, args) else { return }
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }
}
