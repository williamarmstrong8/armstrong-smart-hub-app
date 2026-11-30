import AppIntents
import Foundation
import UserNotifications

#if os(iOS)
// Tap the phone on an NFC tag to log a habit: a Shortcuts automation "When NFC tag is scanned" →
// "Log habit", set to Run Immediately, writes to the phone's database without opening the app.
// A morning/night habit fills the slot for the time of day; a banner confirms each tap.

extension Notification.Name {
    /// A habit was logged from outside the app's screens (an NFC tag, Shortcuts or Siri).
    static let habitsChanged = Notification.Name("habitsChanged")
}

/// The banner that confirms an NFC tap: "Brush teeth / Morning done. Night still to go." Each
/// habit's replaces its last, so they don't pile up.
enum HabitLogBanner {
    static let category = "habit.log"

    static func post(habitId: String, title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = category
        content.threadIdentifier = category
        content.interruptionLevel = .active
        let id = "\(category).\(habitId)"
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: [id])
        try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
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
    static let description = IntentDescription("Logs a habit for today. A twice-a-day habit fills its morning or night half by the time of day.")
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
        let text = logged.message
        await HabitLogBanner.post(habitId: habit.id, title: logged.name, body: text)
        return .result(dialog: "\(text)")
    }
}
#endif
