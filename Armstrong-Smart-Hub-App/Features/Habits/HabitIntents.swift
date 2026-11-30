import AppIntents
import Foundation

#if os(iOS)
// Tap the phone on an NFC tag to log a habit: a Shortcuts automation "When NFC tag is scanned" →
// "Log habit", set to Run Immediately, writes to the phone's database without opening the app.
// A twice-a-day habit fills half its circle per tap; a second read of the same tag within ten
// minutes is ignored, so a double read doesn't count twice.

extension Notification.Name {
    /// A habit was logged from outside the app's screens (an NFC tag, Shortcuts or Siri).
    static let habitsChanged = Notification.Name("habitsChanged")
}

/// A habit, as Shortcuts sees it.
struct HabitEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Habit"
    static let defaultQuery = HabitQuery()

    var id: String
    var name: String
    var icon: String?
    var perDay: Int

    var displayRepresentation: DisplayRepresentation {
        let title = [icon, name].compactMap { $0 }.joined(separator: " ")
        return DisplayRepresentation(title: "\(title)", subtitle: perDay > 1 ? "\(perDay) times a day" : "Once a day")
    }

    init(_ row: [String: Any]) {
        id = row["id"] as? String ?? ""
        name = row["name"] as? String ?? "Habit"
        icon = (row["icon"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        perDay = row["perDay"] as? Int ?? 1
    }
}

struct HabitQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [HabitEntity] {
        LocalHabits.habits().map(HabitEntity.init).filter { identifiers.contains($0.id) }
    }

    /// Habits you tick yourself; a workouts habit ticks itself.
    func suggestedEntities() async throws -> [HabitEntity] {
        LocalHabits.habits().filter { ($0["source"] as? String) != "workouts" }.map(HabitEntity.init)
    }
}

/// Logs one more time today, the way tapping its circle does.
struct LogHabitIntent: AppIntent {
    static let title: LocalizedStringResource = "Log habit"
    static let description = IntentDescription("Logs a habit for today. A twice-a-day habit fills half its circle each time.")
    static let openAppWhenRun = false

    @Parameter(title: "Habit") var habit: HabitEntity

    static var parameterSummary: some ParameterSummary { Summary("Log \(\.$habit)") }

    init() {}

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let logged = LocalHabits.log(habit.id) else {
            return .result(dialog: "That habit no longer exists.")
        }
        WidgetSync.habitsFromLocal()
        NotificationCenter.default.post(name: .habitsChanged, object: nil)
        let text: String
        if logged.fromWorkouts {
            text = "\(logged.name) ticks itself when you work out."
        } else if logged.repeated {
            text = logged.count >= logged.target ? "\(logged.name) is already done today." : "\(logged.name) was just logged."
        } else if logged.target == 1 {
            text = "\(logged.name) done."
        } else {
            text = logged.count >= logged.target
                ? "\(logged.name) done, \(logged.target) of \(logged.target)."
                : "\(logged.name): \(logged.count) of \(logged.target) today."
        }
        return .result(dialog: "\(text)")
    }
}
#endif
