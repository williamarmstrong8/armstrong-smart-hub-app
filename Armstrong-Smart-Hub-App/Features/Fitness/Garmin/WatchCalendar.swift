import Foundation

/// Calendar for the watch itself (Garmin's calendar glance and faces that show the next
/// event). The watch asks the phone with CalendarService.CalendarServiceRequest (Smart
/// field 1): a time range in Unix seconds, which fields to include, how long they may be,
/// and how many events. The phone answers from Google Calendar (LocalCalendar), the same
/// calendars the app shows. Layout and behaviour follow Gadgetbridge's
/// gdi_calendar_service.proto and ProtocolBufferHandler (AGPL-3.0-or-later).
@MainActor
enum WatchCalendar {
    struct Ask {
        var begin: Date
        var end: Date
        var location: Bool
        var description: Bool
        var allDay: Bool
        var maxTitle: Int
        var maxLocation: Int
        var maxEvents: Int

        init(_ fields: Protobuf.Fields) {
            let now = Date()
            begin = fields.int(1).map { Date(timeIntervalSince1970: Double($0)) } ?? Calendar.current.startOfDay(for: now)
            end = fields.int(2).map { Date(timeIntervalSince1970: Double($0)) } ?? now.addingTimeInterval(7 * 86_400)
            location = fields.int(5).map { $0 != 0 } ?? true
            description = fields.int(6).map { $0 != 0 } ?? false
            allDay = fields.int(9).map { $0 != 0 } ?? false
            maxTitle = fields.int(11).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil } ?? 64
            maxLocation = fields.int(12).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil } ?? 64
            maxEvents = fields.int(14).map { Int($0) }.flatMap { $0 > 0 ? $0 : nil } ?? 20
        }

        var summary: String {
            let f = DateFormatter()
            f.dateFormat = "MMM d HH:mm"
            return "\(f.string(from: begin))–\(f.string(from: end)), max \(maxEvents)\(allDay ? ", all-day" : "")"
        }
    }

    struct Event {
        var title: String
        var location: String?
        var start: Date
        var end: Date
        var allDay: Bool
    }

    /// The watch asks every few minutes; Google is asked at most every 5 minutes per range.
    private static var cache: [String: (at: Date, events: [Event])] = [:]

    /// The CalendarService reply (Smart field 1 content), or nil when the calendar can't be read
    /// (not signed in to Google, offline), so the watch keeps what it has.
    static func answer(_ ask: Ask) async -> (body: [UInt8], count: Int)? {
        guard let events = await events(from: ask.begin, to: ask.end) else { return nil }
        let chosen = events
            .filter { $0.end >= ask.begin && $0.start <= ask.end }
            .filter { ask.allDay || !$0.allDay }
            .prefix(ask.maxEvents * 2) // Gadgetbridge found double the reported max works
        let encoded: [(UInt64, Protobuf.Value)] = chosen.map { event in
            var fields: [(UInt64, Protobuf.Value)] = [(2, .bytes(Array(String(event.title.prefix(ask.maxTitle)).utf8)))]
            if ask.location, let location = event.location {
                fields.append((3, .bytes(Array(String(location.prefix(ask.maxLocation)).utf8))))
            }
            fields.append((5, .varint(UInt64(max(0, event.start.timeIntervalSince1970)))))
            fields.append((6, .varint(UInt64(max(0, event.end.timeIntervalSince1970)))))
            fields.append((7, .varint(event.allDay ? 1 : 0)))
            return (2, .bytes(Protobuf.encode(fields)))
        }
        let response = Protobuf.encode([(1, .varint(1))] + encoded) // status OK
        return (Protobuf.encode([(2, .bytes(response))]), chosen.count)
    }

    /// Forgets cached events, so the next ask reads Google again.
    static func clear() { cache.removeAll() }

    /// The watch fires dozens of identical asks a second while it waits; they share one fetch.
    private static var inFlight: [String: Task<[Event]?, Never>] = [:]

    private static func events(from: Date, to: Date) async -> [Event]? {
        let key = "\(Int(from.timeIntervalSince1970))-\(Int(to.timeIntervalSince1970))"
        if let hit = cache[key], Date().timeIntervalSince(hit.at) < 300 { return hit.events }
        if let running = inFlight[key] { return await running.value }
        let task = Task { () -> [Event]? in
            guard let list = try? await LocalCalendar.listEvents(from: from, to: to) else { return nil }
            return list.compactMap(event)
        }
        inFlight[key] = task
        let events = await task.value
        inFlight[key] = nil
        guard let events else { return cache[key]?.events }
        if cache.count > 16 { cache.removeAll() }
        cache[key] = (Date(), events)
        return events
    }

    private static func event(_ e: [String: Any]) -> Event? {
        let allDay = (e["allDay"] as? Bool) == true
        guard let start = date(e["start"], allDay: allDay), let end = date(e["end"], allDay: allDay) else { return nil }
        return Event(title: e["title"] as? String ?? "(No title)", location: e["location"] as? String,
                     start: start, end: max(start, end), allDay: allDay)
    }

    /// Timed events come as ISO date-times; all-day ones as "YYYY-MM-DD", which the watch wants as
    /// local midnight (the end is the exclusive next day, as Google gives it).
    private static func date(_ value: Any?, allDay: Bool) -> Date? {
        guard let text = value as? String, !text.isEmpty else { return nil }
        if allDay {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = LocalCalendar.timeZone
            f.dateFormat = "yyyy-MM-dd"
            return f.date(from: String(text.prefix(10)))
        }
        return LocalDB.date(text)
    }
}
