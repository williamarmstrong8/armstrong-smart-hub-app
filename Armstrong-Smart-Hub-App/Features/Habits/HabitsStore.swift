import Foundation
import Observation

/// The habit board's state, shared by the Habits tab and the iPad dashboard.
/// Dates are this device's local day, like the web board uses the browser's.
@MainActor
@Observable
final class HabitsStore {
    private(set) var habits: [Habit] = []
    private(set) var done: Set<Completion> = []
    /// Days ticked some times but short of the habit's target.
    private(set) var partial: [Completion: Int] = [:]
    /// Which times of day a part-done morning/night habit was done.
    private(set) var partialSlots: [Completion: Set<Int>] = [:]
    private(set) var saving: Set<Completion> = []
    private(set) var colors: [String] = []
    private(set) var historyDays = 365
    /// Has habits to show: the hub's, or the last copy on the phone.
    private(set) var loaded = false
    /// Has heard from the hub since launch.
    private(set) var fetched = false
    private(set) var error: String?
    var today = localDay()

    private static let cacheName = "habits"

    init() {
        if let cached = DiskCache.read(Self.cacheName, as: HabitsResponse.self) { apply(cached) }
    }

    private func apply(_ r: HabitsResponse) {
        habits = r.habits
        done = Set(r.completions)
        partial = Dictionary((r.counts ?? []).map { (Completion(habitId: $0.habitId, date: $0.date), $0.count) }, uniquingKeysWith: max)
        partialSlots = Dictionary((r.counts ?? []).compactMap { c in c.slots.map { (Completion(habitId: c.habitId, date: c.date), Set($0)) } },
                                  uniquingKeysWith: { a, _ in a })
        colors = r.colors
        historyDays = r.historyDays
        loaded = true
    }

    /// Keeps the board as it stands now (ticks included) for the next launch, and for the widgets.
    private func persist() {
        let counts = partial.map { HabitCount(habitId: $0.key.habitId, date: $0.key.date, count: $0.value, slots: partialSlots[$0.key].map { $0.sorted() }) }
        DiskCache.write(HabitsResponse(habits: habits, completions: Array(done), counts: counts, colors: colors, historyDays: historyDays), Self.cacheName)
        WidgetSync.habits(self)
    }

    /// Every tick as "habitId|day", the way the widgets count them.
    var doneKeys: [String] { done.map { HabitsSnapshot.doneKey($0.habitId, $0.date) } }

    var doneToday: Int { habits.filter { isDone($0.id, today) }.count }

    func isDone(_ habitId: String, _ day: String) -> Bool { done.contains(Completion(habitId: habitId, date: day)) }

    /// How many times it's been done that day, up to its target.
    func count(_ habit: Habit, _ day: String) -> Int {
        isDone(habit.id, day) ? habit.target : partial[Completion(habitId: habit.id, date: day)] ?? 0
    }

    /// "Morning done" under a part-full morning/night circle.
    func detail(_ habit: Habit, _ day: String) -> String? {
        guard !isDone(habit.id, day) else { return nil }
        let key = Completion(habitId: habit.id, date: day)
        let slots = partialSlots[key] ?? HabitSlots.parse(nil, count: partial[key] ?? 0, target: habit.target)
        return HabitSlots.detail(slots, target: habit.target)
    }

    /// 0 to 1: how full its circle is.
    func progress(_ habit: Habit, _ day: String) -> Double { Double(count(habit, day)) / Double(habit.target) }
    func isSaving(_ habitId: String, _ day: String) -> Bool { saving.contains(Completion(habitId: habitId, date: day)) }

    /// Counts back from today, or from yesterday while today is still open.
    func streak(_ habit: Habit) -> Int {
        var count = 0
        var day = isDone(habit.id, today) ? today : addDays(today, -1)
        while isDone(habit.id, day) && count <= historyDays {
            count += 1
            day = addDays(day, -1)
        }
        return count
    }

    func streakText(_ habit: Habit) -> String {
        let s = streak(habit)
        guard s > 1 else { return "" }
        return s > historyDays ? "\(historyDays)+ day streak" : "\(s) day streak"
    }

    func load(api: APIClient) async {
        do {
            let r: HabitsResponse = try await api.get("/api/mobile/habits")
            apply(r)
            fetched = true
            error = nil
            persist()
            today = localDay()
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// One more time that day (a morning/night habit fills the slot for now); a full circle
    /// empties. A workouts habit isn't ticked by hand.
    func toggle(_ habit: Habit, _ date: String, api: APIClient, toast: Toast) async {
        if habit.fromWorkouts {
            toast.show("\(habit.name) ticks itself on days you work out.")
            return
        }
        let key = Completion(habitId: habit.id, date: date)
        guard !saving.contains(key) else { return }
        saving.insert(key)
        defer { saving.remove(key) }
        do {
            let r: TapReply? = try await api.run("tapHabit", [.string(habit.id), .string(date)])
            guard let r else { return }
            if r.count >= habit.target {
                done.insert(key)
                partial[key] = nil
                partialSlots[key] = nil
            } else {
                done.remove(key)
                partial[key] = r.count > 0 ? r.count : nil
                partialSlots[key] = r.count > 0 && HabitSlots.names(habit.target) != nil ? Set(r.slots) : nil
            }
            persist()
        } catch {
            toast.error(error)
        }
    }

    private struct TapReply: Decodable { let count: Int; let slots: [Int] }

    func saved(_ habit: Habit) {
        if let i = habits.firstIndex(where: { $0.id == habit.id }) { habits[i] = habit } else { habits.append(habit) }
        persist()
    }

    func archived(_ id: String) {
        habits.removeAll { $0.id == id }
        persist()
    }

    func rollDay() { today = localDay() }
}
