import Foundation

/// Daily habits (was lib/habits.ts, /api/mobile/habits and the habit Server
/// Actions). Dates are the local calendar day ("YYYY-MM-DD").
///
/// A habit is done for a day once its count reaches `per_day` (brushing teeth: 2). Counts come from
/// taps in the app or an NFC tag (`log`). A habit whose `source` is "workouts" isn't ticked by hand:
/// any day with a workout in the app or an activity from the watch is done.
nonisolated enum LocalHabits {
    /// How far back completions are loaded; longer streaks show as "365+".
    static let historyDays = 365

    /// Two rows: Notion's palette, then brighter tones (lib/habit-types.ts).
    static let colors = [
        "#E03E3E", "#D9730D", "#DFAB01", "#0F7B6C", "#0B6E99", "#6940A5", "#AD1A72", "#9B9A97",
        "#F87171", "#FB923C", "#FACC15", "#4ADE80", "#22D3EE", "#60A5FA", "#A78BFA", "#F472B6",
    ]

    static func register(_ r: inout [String: LocalHub.Handler]) {
        r["GET /api/mobile/habits"] = { _ in
            .ok(["habits": habits(), "completions": completions(), "counts": partialCounts(),
                 "colors": colors, "historyDays": historyDays])
        }
    }

    static func registerActions(_ a: inout [String: @Sendable ([Any]) -> Any]) {
        a["setCompletion"] = { args in
            guard args.count >= 3, let id = args[0] as? String, LocalHub.isUUID(id) else { return LocalHub.actionError("Not a valid habit.") }
            guard let date = args[1] as? String, LocalHub.isDay(date) else { return LocalHub.actionError("Not a valid date.") }
            setCompletion(id.lowercased(), date, LocalHub.bool(args[2]) ?? false)
            return LocalHub.actionOK()
        }
        a["setHabitCount"] = { args in
            guard args.count >= 3, let id = args[0] as? String, LocalHub.isUUID(id) else { return LocalHub.actionError("Not a valid habit.") }
            guard let date = args[1] as? String, LocalHub.isDay(date) else { return LocalHub.actionError("Not a valid date.") }
            guard let count = LocalHub.int(args[2]), count >= 0 else { return LocalHub.actionError("Not a valid count.") }
            setCount(id.lowercased(), date, count)
            return LocalHub.actionOK()
        }
        a["tapHabit"] = { args in
            guard args.count >= 2, let id = args[0] as? String, LocalHub.isUUID(id) else { return LocalHub.actionError("Not a valid habit.") }
            guard let date = args[1] as? String, LocalHub.isDay(date) else { return LocalHub.actionError("Not a valid date.") }
            guard let r = tap(id.lowercased(), date) else { return LocalHub.actionError("That habit no longer exists.") }
            return LocalHub.actionOK(["count": r.count, "slots": r.slots.sorted()])
        }
        a["createHabit"] = { args in
            switch input(args.first) {
            case .failure(let message): return LocalHub.actionError(message.text)
            case .success(let i): return LocalHub.actionOK(create(i))
            }
        }
        a["updateHabit"] = { args in
            guard let id = args.first as? String, LocalHub.isUUID(id) else { return LocalHub.actionError("Not a valid habit.") }
            switch input(args.count > 1 ? args[1] : nil) {
            case .failure(let message): return LocalHub.actionError(message.text)
            case .success(let i):
                guard let habit = update(id.lowercased(), i) else { return LocalHub.actionError("That habit no longer exists.") }
                return LocalHub.actionOK(habit)
            }
        }
        a["archiveHabit"] = { args in
            guard let id = args.first as? String, LocalHub.isUUID(id) else { return LocalHub.actionError("Not a valid habit.") }
            LocalHub.db.run("update habits set archived = 1 where id = ?", [id.lowercased()])
            return LocalHub.actionOK()
        }
    }

    // MARK: Store

    struct Input { let name: String; let color: String; let icon: String?; let perDay: Int; let source: String }
    struct Message: Error { let text: String }

    /// Validates `{ name, color, icon }` the way habitInputSchema did.
    static func input(_ raw: Any?) -> Result<Input, Message> {
        let o = raw as? [String: Any] ?? [:]
        let name = (o["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .failure(Message(text: "Give the habit a name.")) }
        if name.count > 40 { return .failure(Message(text: "Keep the name under 40 characters.")) }
        let color = o["color"] as? String ?? ""
        guard color.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil else { return .failure(Message(text: "Pick a color.")) }
        let icon = (o["icon"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let perDay = LocalHub.int(o["perDay"]) ?? 1
        guard (1...10).contains(perDay) else { return .failure(Message(text: "Pick 1 to 10 times a day.")) }
        let source = o["source"] as? String ?? "manual"
        guard sources.contains(source) else { return .failure(Message(text: "Not a valid habit source.")) }
        return .success(Input(name: name, color: color, icon: (icon?.isEmpty ?? true) ? nil : String(icon!.prefix(16)),
                              perDay: source == "workouts" ? 1 : perDay, source: source))
    }

    static let sources: Set<String> = ["manual", "workouts"]

    private static let fields = "id, name, color, icon, position, created_at, per_day, source"

    private static func habit(_ row: LocalDB.Row) -> [String: Any] {
        ["id": LocalHub.value(row, "id"), "name": LocalHub.value(row, "name"), "color": LocalHub.value(row, "color"),
         "icon": LocalHub.value(row, "icon"), "position": LocalHub.value(row, "position"), "createdAt": LocalHub.value(row, "created_at"),
         "perDay": LocalHub.int(row["per_day"]) ?? 1, "source": row["source"] as? String ?? "manual"]
    }

    static func habits() -> [[String: Any]] {
        LocalHub.db.query("select \(fields) from habits where not archived order by position, created_at").map(habit)
    }

    /// The days each habit was done: ticked enough times, or (for a workouts habit) worked out.
    static func completions() -> [[String: Any]] {
        let from = LocalDB.addDays(LocalDB.day(), -(historyDays + 1))
        var out = LocalHub.db.query(
            """
            select c.habit_id, c.date from habit_completions c
              join habits h on h.id = c.habit_id and not h.archived
             where c.date >= ? and h.source = 'manual' and c.count >= h.per_day
            """, [from]
        ).map { ["habitId": LocalHub.value($0, "habit_id"), "date": LocalHub.value($0, "date")] as [String: Any] }
        let workoutHabits = LocalHub.db.query("select id from habits where not archived and source = 'workouts'").compactMap { $0["id"] as? String }
        if !workoutHabits.isEmpty {
            let days = workoutDays(from: from)
            for id in workoutHabits { out += days.sorted().map { ["habitId": id, "date": $0] } }
        }
        return out
    }

    /// Days ticked some but not enough times, for the half-filled circles.
    static func partialCounts() -> [[String: Any]] {
        let from = LocalDB.addDays(LocalDB.day(), -(historyDays + 1))
        return LocalHub.db.query(
            """
            select c.habit_id, c.date, c.count, c.slots, h.per_day from habit_completions c
              join habits h on h.id = c.habit_id and not h.archived
             where c.date >= ? and h.source = 'manual' and c.count > 0 and c.count < h.per_day
            """, [from]
        ).map { r -> [String: Any] in
            let count = LocalHub.int(r["count"]) ?? 0
            let target = LocalHub.int(r["per_day"]) ?? 1
            var out: [String: Any] = ["habitId": LocalHub.value(r, "habit_id"), "date": LocalHub.value(r, "date"), "count": count]
            if HabitSlots.names(target) != nil {
                out["slots"] = HabitSlots.parse(r["slots"] as? String, count: count, target: target).sorted()
            }
            return out
        }
    }

    /// Local days with a workout logged in the app or an activity recorded on the watch.
    static func workoutDays(from: String) -> Set<String> {
        var days = Set<String>()
        for row in LocalHub.db.query("select started_at from workouts where started_at >= ?", [LocalDB.addDays(from, -1)]) {
            if let d = LocalDB.date(row["started_at"] as? String) { days.insert(LocalDB.day(d)) }
        }
        let fromMs = (LocalDB.date(from + "T00:00:00Z")?.timeIntervalSince1970 ?? 0) * 1000 - 86_400_000
        for row in LocalHub.db.query("select start_ms from fitness_activities where start_ms >= ?", [Int64(fromMs)]) {
            if let ms = LocalHub.int(row["start_ms"]) { days.insert(LocalDB.day(Date(timeIntervalSince1970: Double(ms) / 1000))) }
        }
        return days.filter { $0 >= from }
    }

    static func create(_ i: Input) -> [String: Any] {
        let id = LocalDB.uuid()
        LocalHub.db.run(
            """
            insert into habits (id, name, color, icon, position, created_at, per_day, source)
            values (?, ?, ?, ?, coalesce((select max(position) + 1 from habits where not archived), 0), ?, ?, ?)
            """, [id, i.name, i.color, i.icon, LocalDB.iso(Date()), i.perDay, i.source])
        return LocalHub.db.one("select \(fields) from habits where id = ?", [id]).map(habit) ?? [:]
    }

    static func update(_ id: String, _ i: Input) -> [String: Any]? {
        let before = LocalHub.db.one("select per_day from habits where id = ? and not archived", [id]).flatMap { LocalHub.int($0["per_day"]) }
        guard let before else { return nil }
        LocalHub.db.transaction {
            LocalHub.db.run("update habits set name = ?, color = ?, icon = ?, per_day = ?, source = ? where id = ?",
                            [i.name, i.color, i.icon, i.perDay, i.source, id])
            // Days that were done stay done when the target changes.
            if before != i.perDay {
                LocalHub.db.run("update habit_completions set count = ?, slots = null where habit_id = ? and count >= ?", [i.perDay, id, before])
            }
        }
        return LocalHub.db.one("select \(fields) from habits where id = ?", [id]).map(habit)
    }

    static func setCompletion(_ id: String, _ date: String, _ done: Bool) {
        if done {
            let target = LocalHub.db.one("select per_day from habits where id = ?", [id]).flatMap { LocalHub.int($0["per_day"]) } ?? 1
            setCount(id, date, target)
        } else {
            setCount(id, date, 0)
        }
    }

    /// Sets how many times a habit was done on a day, at most its target; 0 clears the day.
    static func setCount(_ id: String, _ date: String, _ count: Int) {
        guard count > 0 else {
            LocalHub.db.run("delete from habit_completions where habit_id = ? and date = ?", [id, date])
            return
        }
        let target = LocalHub.db.one("select per_day from habits where id = ?", [id]).flatMap { LocalHub.int($0["per_day"]) } ?? 1
        write(id, date, Set(0..<min(count, target)), count: min(count, target))
    }

    /// Stores a day's count and, for a morning/night habit, which of those were done.
    private static func write(_ id: String, _ date: String, _ slots: Set<Int>, count: Int) {
        guard count > 0 else {
            LocalHub.db.run("delete from habit_completions where habit_id = ? and date = ?", [id, date])
            return
        }
        LocalHub.db.run(
            """
            insert into habit_completions (habit_id, date, count, last_at, slots) values (?, ?, ?, ?, ?)
            on conflict (habit_id, date) do update set count = excluded.count, last_at = excluded.last_at, slots = excluded.slots
            """, [id, date, count, LocalDB.iso(Date()), HabitSlots.text(slots)])
    }

    /// A tap on its circle: fills the slot for now (morning or night) or one more count; a full
    /// circle empties. Nil when the habit is gone.
    static func tap(_ id: String, _ date: String, now: Date = Date()) -> (count: Int, slots: Set<Int>)? {
        guard let h = LocalHub.db.one("select per_day from habits where id = ? and not archived", [id]) else { return nil }
        let target = LocalHub.int(h["per_day"]) ?? 1
        return LocalHub.db.transaction {
            let row = LocalHub.db.one("select count, slots from habit_completions where habit_id = ? and date = ?", [id, date])
            let count = row.flatMap { LocalHub.int($0["count"]) } ?? 0
            if count >= target {
                write(id, date, [], count: 0)
                return (0, [])
            }
            var slots = HabitSlots.parse(row?["slots"] as? String, count: count, target: target)
            if HabitSlots.names(target) != nil, let next = HabitSlots.next(taken: slots, target: target, now: date == LocalDB.day(now) ? now : nil) {
                slots.insert(next)
            }
            let next = HabitSlots.names(target) != nil ? slots.count : count + 1
            write(id, date, slots, count: next)
            return (next, slots)
        }
    }

    /// What one tap of an NFC tag did.
    struct Logged {
        let name: String; let count: Int; let target: Int; let repeated: Bool; let fromWorkouts: Bool
        /// The slot this tap filled (or found already filled), for morning/night habits.
        var slot: Int? = nil
        var slots: Set<Int> = []

        /// What to tell him: "Morning done. Night still to go." No emoji.
        var message: String {
            if fromWorkouts { return "Ticks itself when you work out." }
            if let names = HabitSlots.names(target), let slot {
                if repeated { return "\(names[slot]) already logged." }
                let left = (0..<target).filter { !slots.contains($0) }.map { names[$0].lowercased() }
                if left.isEmpty { return "\(names[slot]) done. All done today." }
                return "\(names[slot]) done. \(left.joined(separator: " and ").capitalizedFirst) still to go."
            }
            if repeated { return count >= target ? "Already done today." : "Just logged." }
            if target == 1 { return "Done for today." }
            return count >= target ? "Done, \(target) of \(target) today." : "\(count) of \(target) today."
        }
    }

    /// One more time today, from an NFC tag. A morning/night habit fills the slot for the time of
    /// day, and a second tap in the same slot doesn't count. Otherwise a second read of the same tag
    /// within a few minutes is the phone seeing it twice, so it doesn't count either.
    static func log(_ id: String, at now: Date = Date(), gap: TimeInterval = 600) -> Logged? {
        guard let h = LocalHub.db.one("select name, per_day, source from habits where id = ? and not archived", [id]) else { return nil }
        let name = h["name"] as? String ?? "Habit"
        let target = LocalHub.int(h["per_day"]) ?? 1
        if (h["source"] as? String) == "workouts" {
            return Logged(name: name, count: 0, target: target, repeated: false, fromWorkouts: true)
        }
        let day = LocalDB.day(now)
        return LocalHub.db.transaction {
            let row = LocalHub.db.one("select count, last_at, slots from habit_completions where habit_id = ? and date = ?", [id, day])
            let count = row.flatMap { LocalHub.int($0["count"]) } ?? 0
            if HabitSlots.names(target) != nil {
                var slots = HabitSlots.parse(row?["slots"] as? String, count: count, target: target)
                let slot = HabitSlots.index(for: now, target: target)
                if slots.contains(slot) {
                    return Logged(name: name, count: count, target: target, repeated: true, fromWorkouts: false, slot: slot, slots: slots)
                }
                slots.insert(slot)
                write(id, day, slots, count: slots.count)
                return Logged(name: name, count: slots.count, target: target, repeated: false, fromWorkouts: false, slot: slot, slots: slots)
            }
            if let last = LocalDB.date(row?["last_at"] as? String), now.timeIntervalSince(last) < gap {
                return Logged(name: name, count: count, target: target, repeated: true, fromWorkouts: false)
            }
            let next = min(count + 1, target)
            setCount(id, day, next)
            return Logged(name: name, count: next, target: target, repeated: count >= target, fromWorkouts: false)
        }
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
