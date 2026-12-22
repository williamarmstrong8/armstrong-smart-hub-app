import CryptoKit
import Foundation
import Observation

/// Sends the brain on the Pi (/api/brain) what only this phone knows: habits, drinks, check-ins,
/// meals, lifting, the places you've been and what Jarvis remembers. Sleep, runs and steps reach
/// it through the fitness snapshot. Money isn't sent. Everything goes to the Pi over the tailnet.
///
/// Each time, the last two weeks go whole, so an edit or a delete here carries over; all of it goes
/// once a week. The same thing twice changes nothing on the Pi.
@MainActor
@Observable
final class BrainSync {
    static let shared = BrainSync()

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "brain.enabled")
            if !enabled { VisitLog.forgetAll() }
        }
    }
    private(set) var lastSent = UserDefaults.standard.object(forKey: "brain.lastSent") as? Date
    private(set) var problem: String?
    @ObservationIgnored private var running = false

    private init() { enabled = UserDefaults.standard.object(forKey: "brain.enabled") as? Bool ?? true }

    private static let kinds = ["habit", "drinks", "checkin", "meal", "workout", "place"]
    private struct Answer: Decodable { let error: String?; let forgotten: [String]? }
    /// Home, and the time zone of anything from before the phone kept track.
    private static let homeZone = TimeZone(identifier: "America/New_York")!

    func run(api: APIClient) async {
        guard enabled, !running, !Demo.isOn, !LocalHub.isWall else { return }
        running = true
        defer { running = false }
        noteTimeZone()

        let defaults = UserDefaults.standard
        let whole = (defaults.object(forKey: "brain.lastWhole") as? Date).map { $0.timeIntervalSinceNow < -7 * 86_400 } ?? true
        let today = LocalDB.day()
        // A day ahead, in case the Pi's day has already turned.
        let until = LocalDB.addDays(today, 1)
        var events = events(from: whole ? "2000-01-01" : LocalDB.addDays(today, -14))
        events.removeAll { ($0["day"] as? String ?? "") > until }
        let from = whole ? (events.compactMap { $0["day"] as? String }.min() ?? today) : LocalDB.addDays(today, -14)
        do {
            // A month at a time, so a long history isn't one huge request.
            for (first, last) in Self.months(from: from, to: until) {
                let part = events.filter { let d = $0["day"] as? String ?? ""; return d >= first && d <= last }
                try await send(api, "/api/brain/events?source=iphone", "POST",
                               ["events": part, "replace": ["kinds": Self.kinds, "from": first, "to": last]], key: "brain.sent.\(first.prefix(7))")
            }
            // With none, the database may just not have synced yet: that mustn't empty the Pi's list.
            let memories = LocalJarvis.listMemories(1000).map(\.text).filter { (3...400).contains($0.count) }
            if !memories.isEmpty {
                // Forgotten somewhere else, so Jarvis forgets it here too.
                for text in try await send(api, "/api/brain/facts?source=iphone", "PUT", ["facts": memories])?.forgotten ?? [] { Self.forget(text) }
            }
            if whole { defaults.set(Date.now, forKey: "brain.lastWhole") }
            lastSent = .now
            defaults.set(lastSent, forKey: "brain.lastSent")
            problem = nil
        } catch is CancellationError {
        } catch { problem = error.localizedDescription }
    }

    /// Takes a fact out of what Jarvis remembers on this phone.
    static func forget(_ text: String) { LocalDB.shared.run("delete from voice_memories where lower(text) = lower(?)", [text]) }

    /// Sends it. With a key, only when it isn't exactly what went last time.
    @discardableResult
    private func send(_ api: APIClient, _ path: String, _ method: String, _ body: [String: Any], key: String? = nil) async throws -> Answer? {
        let data = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let print = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        if let key, UserDefaults.standard.string(forKey: key) == print { return nil }
        var req = api.request(path, method: method, timeout: 30)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        let answer = try JSONDecoder().decode(Answer.self, from: try await api.data(req))
        if let error = answer.error { throw APIError(message: error) }
        if let key { UserDefaults.standard.set(print, forKey: key) }
        return answer
    }

    static func months(from: String, to: String) -> [(String, String)] {
        var out: [(String, String)] = [], first = from
        while first <= to {
            var last = String(first.prefix(7)) + "-28"
            while LocalDB.addDays(last, 1).prefix(7) == first.prefix(7) { last = LocalDB.addDays(last, 1) }
            out.append((first, min(last, to)))
            first = LocalDB.addDays(last, 1)
        }
        return out
    }

    // MARK: Time zones

    /// Which time zone the phone was in and since when, so a lunch in New York stays at noon after a flight.
    private struct Zone: Codable { var since: Date; var id: String }
    @ObservationIgnored private var zones: [Zone] = UserDefaults.standard.data(forKey: "brain.zones").flatMap { try? JSONDecoder().decode([Zone].self, from: $0) } ?? []

    private func noteTimeZone() {
        guard zones.last?.id != TimeZone.current.identifier else { return }
        zones.append(Zone(since: .now, id: TimeZone.current.identifier))
        if let data = try? JSONEncoder().encode(zones) { UserDefaults.standard.set(data, forKey: "brain.zones") }
    }
    private func zone(at date: Date) -> TimeZone {
        zones.last { $0.since <= date }.flatMap { TimeZone(identifier: $0.id) } ?? Self.homeZone
    }

    // MARK: What happened

    private func events(from: String) -> [[String: Any]] {
        let db = LocalDB.shared
        var out: [[String: Any]] = []
        func add(_ id: String, _ kind: String, at: Date, end: Date? = nil, day: String? = nil, zone: TimeZone? = nil, _ text: String, _ data: [String: Any]) {
            let zone = zone ?? self.zone(at: at)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let day = day ?? LocalDB.day(at, calendar: calendar)
            guard day >= from, !text.isEmpty else { return }
            var e: [String: Any] = ["id": id, "kind": kind, "at": Int(at.timeIntervalSince1970 * 1000), "offset": zone.secondsFromGMT(for: at) / 60,
                                    "day": day, "text": String(text.prefix(400)), "data": data]
            if let end, end >= at { e["end"] = Int(end.timeIntervalSince1970 * 1000) }
            out.append(e)
        }
        /// An hour of a day that has no time of its own.
        func hour(_ hour: Int, of day: String) -> Date? { LocalDB.date("\(day)T00:00:00.000Z").map { $0.addingTimeInterval(Double(hour) * 3600 - Double(zone(at: $0).secondsFromGMT(for: $0))) } }

        for r in db.query("""
            select c.habit_id, c.date, h.name from habit_completions c join habits h on h.id = c.habit_id where c.count >= h.per_day and c.date >= ?
            """, [from]) {
            guard let id = r["habit_id"] as? String, let day = r["date"] as? String, let name = r["name"] as? String, let at = hour(12, of: day) else { continue }
            add("habit:\(id):\(day)", "habit", at: at, day: day, name, ["habit": name, "allDay": true])
        }

        var nights: [String: [(String, Int)]] = [:]
        for r in db.query("select night, kind, sum(count) as n from fitness_drinks where night >= ? group by night, kind order by n desc, kind", [from]) {
            if let night = r["night"] as? String, let kind = r["kind"] as? String, let n = r["n"] as? Int, n > 0 { nights[night, default: []].append((kind, n)) }
        }
        for (night, drinks) in nights {
            guard let at = hour(21, of: night) else { continue }
            let total = drinks.reduce(0) { $0 + $1.1 }
            add("drinks:\(night)", "drinks", at: at, day: night, "\(total) \(total == 1 ? "drink" : "drinks"): " + drinks.map { "\($0.1) \($0.0)" }.joined(separator: ", "), ["count": total, "allDay": true])
        }

        for r in db.query("select day, energy, mood, soreness, tags, note from fitness_checkins where day >= ?", [from]) {
            guard let day = r["day"] as? String, let at = hour(12, of: day) else { continue }
            var data: [String: Any] = ["allDay": true], said: [String] = []
            for key in ["energy", "mood", "soreness"] { if let v = r[key] as? Int { data[key] = v; said.append("\(key) \(v)") } }
            let tags = LocalDB.parse(r["tags"]) as? [String] ?? []
            if !tags.isEmpty { data["tags"] = tags; said += tags }
            if let note = r["note"] as? String, !note.isEmpty { said.append(note) }
            if !said.isEmpty { add("checkin:\(day)", "checkin", at: at, day: day, "Check-in: " + said.joined(separator: ", "), data) }
        }

        var foods: [String: [String]] = [:], symptoms: [String: [String]] = [:]
        for r in db.query("select f.meal_id, f.name from diet_meal_foods f join diet_meals m on m.id = f.meal_id where m.day >= ? order by f.meal_id, f.position", [from]) {
            if let id = r["meal_id"] as? String, let name = r["name"] as? String { foods[id, default: []].append(name) }
        }
        for r in db.query("select distinct c.meal_id, s.symptom from diet_symptoms s join diet_checks c on c.id = s.check_id where c.meal_id is not null and c.day >= ? order by s.symptom", [from]) {
            if let id = r["meal_id"] as? String, let s = (r["symptom"] as? String).flatMap(Symptom.init(rawValue:)) { symptoms[id, default: []].append(s.title.lowercased()) }
        }
        for r in db.query("select id, at, slot from diet_meals where day >= ?", [from]) {
            guard let id = r["id"] as? String, let at = LocalDB.date(r["at"] as? String), let slot = r["slot"] as? String, let ate = foods[id] else { continue }
            var data: [String: Any] = ["slot": slot, "foods": Array(ate.prefix(30))]
            if let s = symptoms[id] { data["symptoms"] = s }
            add("meal:\(id)", "meal", at: at, "\(slot.capitalized): \(ate.joined(separator: ", "))" + (symptoms[id].map { ". After: \($0.joined(separator: ", "))" } ?? ""), data)
        }

        var lifts: [String: [String]] = [:]
        for r in db.query("select workout_id, exercise_name from workout_sets group by workout_id, exercise_order order by workout_id, exercise_order") {
            if let id = r["workout_id"] as? String, let name = r["exercise_name"] as? String { lifts[id, default: []].append(name) }
        }
        for r in db.query("select id, name, started_at, ended_at from workouts where started_at >= ?", [LocalDB.addDays(from, -1)]) {
            guard let id = r["id"] as? String, let name = r["name"] as? String, let at = LocalDB.date(r["started_at"] as? String) else { continue }
            add("lift:\(id)", "workout", at: at, end: LocalDB.date(r["ended_at"] as? String), ([name] + (lifts[id].map { [$0.joined(separator: ", ")] } ?? [])).joined(separator: ": "), ["sport": "Strength training"])
        }

        // Home, work and the gym are all in New York. The ids match the hub's own for the same arrival.
        for v in PlaceMonitor.shared.visits {
            add("place:\(v.kind.rawValue):\(Int(v.arrived.timeIntervalSince1970) / 60)", "place", at: v.arrived, end: v.left, zone: Self.homeZone, v.kind.title, ["place": v.kind.title])
        }
        for s in VisitLog.stops {
            let place = s.name ?? "Somewhere in \(s.city ?? "town")"
            var data: [String: Any] = ["place": place]
            if let city = s.city { data["city"] = city }
            add("place:stop:\(Int(s.arrived.timeIntervalSince1970) / 60)", "place", at: s.arrived, end: s.left, s.name.map { "Near \($0)" + (s.city.map { ", \($0)" } ?? "") } ?? place, data)
        }
        // Always the same order, so an unchanged month is known to be unchanged.
        return out.sorted { ($0["id"] as? String ?? "") < ($1["id"] as? String ?? "") }
    }
}
