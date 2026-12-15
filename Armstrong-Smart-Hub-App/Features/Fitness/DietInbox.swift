import Foundation

/// Meals agents logged through the Pi's food API (/api/food/entries), taken into the
/// diet log whenever the phone is open. Each entry's id becomes the meal's id, so a
/// re-sent entry replaces its meal and a delete removes it. Every op is reported back
/// (imported, or failed with why) so the agent can see what happened.
///
/// Only the phone takes them: the log reaches the wall over iCloud.
@MainActor
enum DietInbox {
    private static var running = false

    static func pull(api: APIClient) async {
        guard !Demo.isOn, !LocalHub.isWall, !running else { return }
        running = true
        defer { running = false }
        guard let data = try? await api.data(api.request("/api/food/inbox", timeout: 20)),
              let ops = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["ops"] as? [[String: Any]],
              !ops.isEmpty
        else { return }

        var results: [[String: Any]] = []
        for op in ops {
            guard let id = op["id"] as? String, let kind = op["op"] as? String else { continue }
            var result: [String: Any] = ["id": id, "op": kind, "ok": true]
            if let created = op["createdAt"] as? String { result["createdAt"] = created }
            if let problem = apply(id: id, kind: kind, entry: op["entry"] as? [String: Any]) {
                result["ok"] = false
                result["error"] = problem
            }
            results.append(result)
        }
        var req = api.request("/api/food/inbox", method: "POST", timeout: 20)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["results": results])
        // If this doesn't arrive the ops come again, and applying them again changes nothing.
        _ = try? await api.data(req)
    }

    /// Applies one op; nil when it worked, else why not.
    private static func apply(id: String, kind: String, entry: [String: Any]?) -> String? {
        let store = DietStore.shared
        switch kind {
        case "delete":
            if let meal = store.meal(id) { store.delete(meal) }
            return nil
        case "log":
            guard let entry, let at = LocalDB.date(entry["at"] as? String) else { return "The entry had no time." }
            var foods: [MealFood] = []
            var slot = (entry["meal"] as? String).flatMap(MealSlot.init(rawValue:))
            if let key = entry["snack"] as? String, !key.isEmpty {
                if let snack = OfficeSnacks.shared.find(key) {
                    foods.append(MealFood(OfficeSnacks.shared.food(for: snack)))
                    slot = slot ?? .snack
                } else if SnackLookup.gtin(key) != nil || key.contains("://") {
                    return "No office snack has the code \(key). Scan it on the phone once to add it."
                } else {
                    foods.append(MealFood(store.addCustomFood(key)))
                }
            }
            for name in entry["foods"] as? [String] ?? [] {
                let food = MealFood(store.addCustomFood(name))
                if !foods.contains(where: { $0.id == food.id }) { foods.append(food) }
            }
            guard !foods.isEmpty else { return "The entry had no foods." }
            let note = (entry["note"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let meal = Meal(id: id, at: at, slot: slot ?? .of(at), foods: foods, note: note ?? store.meal(id)?.note)
            store.save(meal)
            if let feeling = entry["feeling"] as? [String: Any] { saveFeeling(feeling, after: meal) }
            return nil
        default:
            return "The phone doesn't know how to \(kind)."
        }
    }

    /// How he felt, from the entry: about two hours after the meal, or now if that's still ahead.
    private static func saveFeeling(_ feeling: [String: Any], after meal: Meal) {
        let store = DietStore.shared
        var symptoms: [Symptom: Severity] = [:]
        for (name, value) in feeling["symptoms"] as? [String: Any] ?? [:] {
            if let s = Symptom(rawValue: name), let level = LocalHub.int(value).flatMap(Severity.init(rawValue:)) { symptoms[s] = level }
        }
        let existing = store.check(for: meal.id)
        let when = existing?.at ?? max(meal.at, min(.now, meal.at.addingTimeInterval(2 * 3600)))
        store.save(GutCheck(id: existing?.id ?? LocalDB.uuid(), at: when, mealID: meal.id, symptoms: symptoms,
                            note: (feeling["note"] as? String) ?? existing?.note))
    }
}
