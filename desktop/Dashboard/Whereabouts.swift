import SwiftUI

/// Where you are, as the hub works it out from your phone and the stereo Pi in your room. Names only:
/// no coordinates reach the hub or this Mac.
struct Whereabouts: Equatable {
    struct Change: Equatable, Identifiable {
        let id: Int
        let at: Date
        let text: String
    }

    let place: String?
    let room: String?
    let city: String?
    let workout: Bool
    /// The phone hasn't been heard from in a day, so this is only the last it said.
    let stale: Bool
    let since: Date?
    let phoneAt: Date?
    let changes: [Change]

    init?(_ json: [String: Any]) {
        // `changes` is always there, so its absence means this isn't the hub's answer.
        guard let list = json["changes"] as? [[String: Any]] else { return nil }
        func date(_ v: Any?) -> Date? { (v as? Double).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil } }
        place = json["place"] as? String
        room = json["room"] as? String
        city = (json["city"] as? [String: Any])?["name"] as? String
        workout = json["workout"] as? Bool ?? false
        stale = json["stale"] as? Bool ?? false
        since = date((json["since"] as? [String: Any])?["place"])
        phoneAt = date(json["phoneAt"])
        // Newest first, numbered from the oldest so a new one doesn't renumber the rest.
        changes = list.enumerated().compactMap { i, c in
            guard let at = date(c["at"]), let what = c["what"] as? String else { return nil }
            return Change(id: list.count - i, at: at, text: Self.say(what, c["from"] as? String, c["to"] as? String))
        }
    }

    static func name(_ place: String?) -> String {
        ["home": "Home", "work": "At work", "gym": "At the gym", "out": "Out"][place ?? ""] ?? "Not known"
    }
    private static func say(_ what: String, _ from: String?, _ to: String?) -> String {
        switch what {
        case "room": to == nil ? "Left your room" : "In your room"
        case "city": to.map { "In \($0)" } ?? "City not known"
        case "workout": to == nil ? "Workout over" : "Workout started"
        default: name(to)
        }
    }

    /// "Home", "Out in San Francisco"; nil when nothing is known.
    var line: String? {
        switch place {
        case nil: city.map { "In \($0)" }
        case "home": room == nil ? "Home" : "In your room"
        case "out": city.map { "Out in \($0)" } ?? "Out"
        default: Self.name(place)
        }
    }
    var symbol: String { ["home": "house.fill", "work": "briefcase.fill", "gym": "dumbbell.fill", "out": "figure.walk"][place ?? ""] ?? "location.slash" }
}

/// The answer and what changed lately, so you can check it against your day.
struct WherePanel: View {
    let whereabouts: Whereabouts
    var body: some View {
        let w = whereabouts
        HStack(alignment: .top, spacing: 28) {
            HStack(spacing: 14) {
                Image(systemName: w.symbol).font(.system(size: 18)).foregroundStyle(.white).frame(width: 46, height: 46)
                    .background(w.place == nil || w.stale ? AnyShapeStyle(.gray.opacity(0.6)) : AnyShapeStyle(Glass.accent), in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text(w.line ?? "Not known yet").font(.system(size: 20, weight: .medium))
                    Caption([w.workout ? "Working out" : nil, w.since.map { "Since \(Self.time($0))" }].compactMap { $0 }.joined(separator: ", "))
                    if w.stale || w.phoneAt == nil {
                        Label(w.phoneAt.map { "Your phone last checked in \($0.ago)" } ?? "Your phone hasn't checked in yet", systemImage: "iphone.slash")
                            .font(.system(size: 12.5)).foregroundStyle(Glass.warn)
                    }
                }
            }
            Spacer(minLength: 0)
            if !w.changes.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(w.changes.prefix(5)) { c in
                        HStack(spacing: 12) { Caption(Self.time(c.at)).frame(width: 110, alignment: .trailing); Text(c.text).font(.system(size: 13, weight: .medium)) }
                    }
                }
            }
        }
        .panel()
    }
    private static func time(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? d.formatted(date: .omitted, time: .shortened) : d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}
