import Foundation
import UIKit
import UserNotifications

/// The check-in, twice a day, on the lock screen: at 8 am with the hub's
/// guess for the morning, and at 6 pm to confirm or correct the day. Each
/// notification answers itself without opening the app (queued in
/// CheckinStore if the hub is out of reach):
/// - a morning with a guess asks "Looks like you might be run down. Right?"
///   with Yes, No (I'm fine) and Edit;
/// - otherwise it's I'm fine, I'm sick and Edit.
/// Edit (or tapping the notification) opens Fitness on the check-in.
/// Mornings are time-sensitive, so they come through a Focus.
///
/// Local notifications can't change their text once scheduled, so the next
/// week is scheduled ahead with plain text and rescheduled whenever the
/// check-in page loads or an answer is saved: then today's carry the guess,
/// and a morning already answered is dropped. A push from the hub with the
/// same category and userInfo (day, guess, offered) is answered the same way.
///
/// This is also the app's notification delegate, so it hands the other kinds
/// (place arrivals, the health briefing) to their owners.
@MainActor
final class CheckinReminders: NSObject, UNUserNotificationCenterDelegate {
    static let shared = CheckinReminders()

    /// Set by the app once signed in, so a button can send its answer.
    var api: APIClient?

    private nonisolated static let category = "checkin"
    /// A morning with a guess: Yes / No, I'm fine / Edit.
    private nonisolated static let guessCategory = "checkin.guess"
    private nonisolated static let fine = "checkin.fine"
    private nonisolated static let sick = "checkin.sick"
    private nonisolated static let yes = "checkin.yes"
    private nonisolated static let no = "checkin.no"
    private nonisolated static let edit = "checkin.edit"
    private static let prefix = "checkin."
    private static let days = 7
    /// The evening one goes out on getting home (PlaceMonitor) once home is set,
    /// so its fixed time moves to 9 pm as a fallback for days you were home already.
    private static var times: [(slot: String, hour: Int)] {
        [("morning", 8), ("evening", PlaceMonitor.shared.places[.home] != nil && PlaceMonitor.shared.homeCheckin ? 21 : 18)]
    }
    /// The day whose evening check-in already went out on getting home.
    private static let sentHomeKey = "checkin.evening.sentOnArrival"

    private let center = UNUserNotificationCenter.current()

    /// A morning with a guess: one button per card the hub offers (the guess
    /// first, as "Yes, run down"), and "Something else…" to open the check-in.
    /// Buttons belong to a category, so each set of cards gets its own,
    /// remembered so a notification delivered earlier keeps its buttons.
    private nonisolated static let optionsPrefix = "checkin.options."
    private nonisolated static let pickPrefix = "checkin.pick."
    private static let optionSetsKey = "checkin.optionSets"

    /// Registers the buttons and takes over notification answers. Call at launch.
    func start() {
        center.delegate = self
        registerCategories()
    }

    /// Card sets in use, newest last: "key|label" per card.
    private var optionSets: [[String]] {
        get { UserDefaults.standard.array(forKey: Self.optionSetsKey) as? [[String]] ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(12)), forKey: Self.optionSetsKey) }
    }

    private static func optionsCategory(_ cards: [String]) -> String {
        optionsPrefix + cards.map { $0.split(separator: "|").first.map(String.init) ?? $0 }.joined(separator: ".")
    }

    /// The category for this morning's cards, registered if it's new.
    private func category(for options: [CheckinOption], guess: String) -> String {
        let cards = ([guess] + options.map(\.key).filter { $0 != guess }).prefix(3).map { key in
            "\(key)|\(options.first { $0.key == key }?.label ?? Feeling.label(key))"
        }
        let id = Self.optionsCategory(Array(cards))
        if !optionSets.contains(where: { Self.optionsCategory($0) == id }) {
            optionSets = optionSets + [Array(cards)]
            registerCategories()
        }
        return id
    }

    private func registerCategories() {
        let something = UNNotificationAction(identifier: Self.edit, title: "Something else…", options: [.foreground],
                                             icon: UNNotificationActionIcon(systemImageName: "square.and.pencil"))
        let options = optionSets.map { cards in
            UNNotificationCategory(identifier: Self.optionsCategory(cards), actions: cards.enumerated().map { i, card in
                let parts = card.split(separator: "|", maxSplits: 1).map(String.init)
                let key = parts[0], label = parts.count > 1 ? parts[1] : Feeling.label(key)
                return UNNotificationAction(identifier: Self.pickPrefix + key, title: i == 0 ? "Yes, \(label.lowercased())" : label,
                                            options: [], icon: UNNotificationActionIcon(systemImageName: Feeling.icon(key)))
            } + [something], intentIdentifiers: [])
        }
        let edit = UNNotificationAction(identifier: Self.edit, title: "Edit", options: [.foreground],
                                        icon: UNNotificationActionIcon(systemImageName: "square.and.pencil"))
        center.setNotificationCategories(Set([
            UNNotificationCategory(identifier: Self.category, actions: [
                UNNotificationAction(identifier: Self.fine, title: "I'm fine", options: [], icon: UNNotificationActionIcon(systemImageName: "face.smiling")),
                UNNotificationAction(identifier: Self.sick, title: "I'm sick", options: [], icon: UNNotificationActionIcon(systemImageName: "thermometer.medium")),
                edit,
            ], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.guessCategory, actions: [
                UNNotificationAction(identifier: Self.yes, title: "Yes", options: [], icon: UNNotificationActionIcon(systemImageName: "checkmark")),
                UNNotificationAction(identifier: Self.no, title: "No, I'm fine", options: [], icon: UNNotificationActionIcon(systemImageName: "face.smiling")),
                edit,
            ], intentIdentifiers: []),
            PlaceMonitor.notificationCategory,
            HealthBriefing.notificationCategory,
            LifeContext.notificationCategory,
            DietStore.notificationCategory,
        ]).union(options))
    }

    /// Replaces the next week of check-in notifications from what the store knows now.
    func schedule(_ store: CheckinStore) async {
        guard !Demo.isOn else { return }
        guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(Self.prefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: .now)
        for offset in 0..<Self.days {
            guard let date = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            let day = Self.dayString(date)
            let answer = store.entry(for: day).flatMap(MorningCheckin.sick)
            for (slot, hour) in Self.times {
                guard let fire = calendar.date(bySettingHour: hour, minute: 0, second: 0, of: date), fire > .now else { continue }
                // Nothing to ask in the morning once the day is answered.
                if slot == "morning", answer != nil { continue }
                // Already asked when you got home.
                if slot == "evening", UserDefaults.standard.string(forKey: Self.sentHomeKey) == day { continue }
                let content = content(slot: slot, day: day, today: offset == 0, answer: answer, store: store)
                let trigger = UNCalendarNotificationTrigger(dateMatching: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fire), repeats: false)
                try? await center.add(UNNotificationRequest(identifier: "\(Self.prefix)\(slot).\(day)", content: content, trigger: trigger))
            }
        }
    }

    /// One check-in notification's text and buttons.
    private func content(slot: String, day: String, today: Bool, answer: Bool?, store: CheckinStore) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.userInfo = ["day": day]
        content.title = slot == "morning" ? "Morning check-in" : "Evening check-in"
        // Only today's morning knows the guess; later days get the plain question.
        if slot == "morning", today, let top = Self.topGuess(store) {
            content.categoryIdentifier = category(for: store.options, guess: top.key)
            content.userInfo["guess"] = top.key
            content.userInfo["offered"] = Array(Set(store.options.map(\.key) + [top.key]))
            content.title = "\(top.label)?"
            content.body = Self.why(top, store) + " Is that right, or how do you feel?"
        } else {
            content.categoryIdentifier = Self.category
            content.body = Self.text(slot: slot, answer: answer, guessedFine: today && store.guess != nil)
        }
        // Mornings come through a Focus: the check-in is only useful on the day.
        if slot == "morning" { content.interruptionLevel = .timeSensitive }
        return content
    }

    // MARK: Tests (Account › Test features)

    enum Test { case morning, sampleGuess, evening, home }

    /// Sends a check-in notification in a few seconds, as it would really look.
    /// Its buttons don't save anything: they answer with a "Test:" notification
    /// saying what would have been saved.
    func sendTest(_ test: Test, after seconds: TimeInterval = 5) async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        let store = CheckinStore.shared
        let day = Self.dayString(.now)
        let answer = store.entry(for: day).flatMap(MorningCheckin.sick)
        let content: UNMutableNotificationContent
        switch test {
        case .morning: content = self.content(slot: "morning", day: day, today: true, answer: answer, store: store)
        case .evening: content = self.content(slot: "evening", day: day, today: true, answer: answer, store: store)
        case .home:
            content = self.content(slot: "evening", day: day, today: true, answer: answer, store: store)
            content.title = "Welcome home"
            content.interruptionLevel = .timeSensitive
        case .sampleGuess:
            content = UNMutableNotificationContent()
            content.sound = .default
            let options = ["run_down", "fine", "sick"].map { CheckinOption(key: $0, label: Feeling.label($0)) }
            content.categoryIdentifier = category(for: options, guess: "run_down")
            content.userInfo = ["day": day, "guess": "run_down", "offered": options.map(\.key)]
            content.title = "Run down?"
            content.body = "Looks like you might be run down: HRV 38 ms (usually 52 ms), sleep 5h 40m (usually 7h 10m) and resting heart rate 61 bpm (usually 55 bpm). Is that right, or how do you feel?"
            content.interruptionLevel = .timeSensitive
        }
        content.userInfo["test"] = true
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        try? await center.add(UNNotificationRequest(identifier: "test.checkin.\(UUID().uuidString)", content: content, trigger: trigger))
    }

    /// A test notification's button: says what it would have saved.
    private func reportTest(feeling: String?) async {
        let content = UNMutableNotificationContent()
        content.title = "Test: button worked"
        content.body = feeling.map { "This would have saved today's check-in as \(Feeling.label($0).lowercased()). Nothing was saved." }
            ?? "This would have opened the check-in."
        content.sound = .default
        content.categoryIdentifier = "jarvis"
        try? await center.add(UNNotificationRequest(identifier: "test.checkin.answer", content: content, trigger: nil))
    }

    /// Getting home from 3 pm on: the evening check-in now, instead of at its fixed time.
    func arrivedHome() async {
        guard !Demo.isOn else { return }
        let hour = Calendar.current.component(.hour, from: .now)
        guard (15..<23).contains(hour) else { return }
        let day = Self.dayString(.now)
        guard UserDefaults.standard.string(forKey: Self.sentHomeKey) != day else { return }
        UserDefaults.standard.set(day, forKey: Self.sentHomeKey)
        let answer = CheckinStore.shared.entry(for: day).flatMap(MorningCheckin.sick)
        let content = UNMutableNotificationContent()
        content.sound = .default
        content.userInfo = ["day": day]
        content.title = "Welcome home"
        content.body = Self.text(slot: "evening", answer: answer, guessedFine: false)
        content.categoryIdentifier = Self.category
        content.interruptionLevel = .timeSensitive
        // Same identifier as the fixed-time one, so this replaces it.
        try? await center.add(UNNotificationRequest(identifier: "\(Self.prefix)evening.\(day)", content: content, trigger: nil))
    }

    /// Morning without a guess to put to the person. Evening: confirm the morning's answer, or ask.
    private static func text(slot: String, answer: Bool?, guessedFine: Bool) -> String {
        if slot == "morning" { return guessedFine ? "Looks like a normal day. Feeling fine?" : "Feeling fine today?" }
        switch answer {
        case true?: return "Still feeling sick?"
        case false?: return "Still feeling fine?"
        case nil: return "How was today: fine or sick?"
        }
    }

    /// Why the hub thinks so, from the numbers behind the guess:
    /// "Your HRV is 38 ms (usually 52 ms) and sleep 5h 40m (usually 7h 10m)."
    private static func why(_ top: CheckinOption, _ store: CheckinStore) -> String {
        let reasons = store.guess?.states.first { $0.state == top.key }?.reasons.prefix(3) ?? []
        guard !reasons.isEmpty else {
            if let reason = top.reason, !reason.isEmpty { return "Looks like you might be \(top.label.lowercased()): \(reason)." }
            return "Looks like you might be \(top.label.lowercased())."
        }
        let parts = reasons.map { "\($0.label.lowercased()) \($0.value) (usually \($0.usual))" }
        let list = parts.count == 1 ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts.last!
        return "Looks like you might be \(top.label.lowercased()): \(list)."
    }

    /// The hub's likeliest card for this morning when it isn't "fine": the one to ask about.
    private static func topGuess(_ store: CheckinStore) -> CheckinOption? {
        guard store.guess != nil else { return nil }
        if let first = store.guess?.options?.first, first.key != "fine", (first.probability ?? 1) >= CheckinStore.threshold { return first }
        guard let state = store.likely.first else { return nil }
        return CheckinOption(key: state.state, label: state.label, probability: state.probability, reason: state.reasons.first.map { "\($0.label) \($0.value), usually \($0.usual)" })
    }

    static func dayString(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    // MARK: UNUserNotificationCenterDelegate

    /// The completion-handler form, not `async`: Swift calls an async delegate
    /// method's handler from a background thread, and UIKit then takes its
    /// app-switcher snapshot off the main thread and aborts the app (the crash
    /// on tapping a notification). Here the handler always runs on the main actor.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        nonisolated(unsafe) let response = response
        nonisolated(unsafe) let completionHandler = completionHandler
        Task { @MainActor in
            await Self.shared.handle(response)
            completionHandler()
        }
    }

    /// A button pressed on a check-in: save that day's answer, keeping the rest of its check-in.
    /// Edit, or a tap on the notification itself, opens Fitness. Other kinds go to their owners.
    private func handle(_ response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        let content = response.notification.request.content
        let category = content.categoryIdentifier
        let day = content.userInfo["day"] as? String
        if category.hasPrefix(PlaceMonitor.categoryPrefix) {
            await PlaceMonitor.shared.handle(category: category, action: action)
            return
        }
        if category.hasPrefix(LifeContext.categoryPrefix) {
            let info = content.userInfo
            await LifeContext.shared.answer(action: action, userInfo: info)
            return
        }
        if category == HealthBriefing.category {
            await Self.route(.fitness, card: .briefing)
            return
        }
        if category.hasPrefix(DietStore.categoryPrefix) {
            let meal = content.userInfo["meal"] as? String
            await DietStore.shared.answer(action: action, mealID: meal)
            return
        }
        guard category == Self.category || category == Self.guessCategory || category.hasPrefix(Self.optionsPrefix), let day else { return }
        if content.userInfo["test"] as? Bool == true {
            switch action {
            case Self.fine: await reportTest(feeling: "fine")
            case Self.sick: await reportTest(feeling: "sick")
            case let pick where pick.hasPrefix(Self.pickPrefix): await reportTest(feeling: String(pick.dropFirst(Self.pickPrefix.count)))
            case Self.edit, UNNotificationDefaultActionIdentifier: await Self.route(.fitness, card: .checkin)
            default: break
            }
            return
        }
        switch action {
        case Self.fine: await answer(day: day, feeling: "fine", offered: ["sick"])
        case Self.sick: await answer(day: day, feeling: "sick", offered: ["sick"])
        case Self.yes, Self.no:
            guard let guess = content.userInfo["guess"] as? String else { return }
            let offered = (content.userInfo["offered"] as? [String]) ?? [guess]
            await answer(day: day, feeling: action == Self.yes ? guess : "fine", offered: offered.contains(guess) ? offered : offered + [guess])
        case Self.edit, UNNotificationDefaultActionIdentifier: await Self.route(.fitness, card: .checkin)
        case let pick where pick.hasPrefix(Self.pickPrefix):
            let feeling = String(pick.dropFirst(Self.pickPrefix.count))
            let offered = (content.userInfo["offered"] as? [String]) ?? [feeling]
            await answer(day: day, feeling: feeling, offered: offered.contains(feeling) ? offered : offered + [feeling])
        default: break
        }
    }

    /// Check-ins, the briefing, places, habit NFC taps and Jarvis's build updates show over the open app too;
    /// anything else (the rest timer) stays as it was: not shown.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(Self.presentation(for: notification))
    }

    private nonisolated static func presentation(for notification: UNNotification) -> UNNotificationPresentationOptions {
        let category = notification.request.content.categoryIdentifier
        let shown = [Self.category, Self.guessCategory, HealthBriefing.category, "jarvis", HabitLogBanner.category].contains(category)
            || category.hasPrefix(PlaceMonitor.categoryPrefix) || category.hasPrefix(Self.optionsPrefix)
            || category.hasPrefix(LifeContext.categoryPrefix) || category.hasPrefix(DietStore.categoryPrefix)
        return shown ? [.banner, .sound] : []
    }

    private func answer(day: String, feeling: String, offered: [String]) async {
        let store = CheckinStore.shared
        guard let api else { return }
        let task = UIApplication.shared.beginBackgroundTask(withName: "Check-in answer")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        await store.answer(day: day, feeling: feeling, offered: offered, api: api)
        await schedule(store)
    }

    /// Takes the app to a tab and the card on it (the app is already coming
    /// to the front for a tap or a foreground button).
    static func route(_ tab: HubTab, card: AppRouter.Card? = nil) async {
        AppRouter.shared.open(tab, card: card)
    }
}
