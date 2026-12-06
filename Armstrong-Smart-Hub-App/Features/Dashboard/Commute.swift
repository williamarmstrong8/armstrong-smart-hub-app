import CoreLocation
import MapKit
import SwiftUI

/// The weekday-morning commute on the wall: walk to the L at 1 Av, ride to 14 St–Union Sq,
/// change to the uptown 6 for one stop to 23 St, walk to the office. Live times come from the
/// MTA's realtime feeds (they need a free key, kept in the Keychain from the wall's settings);
/// the door-to-door time falls back to Apple Maps' transit estimate when there's no key or feed.
///
/// The two addresses never go in the repo (it's public): they come from the wall's settings, or
/// from Commute.txt beside this file (gitignored; home on the first line, the office on the second).
enum Commute {
    static let homeKey = "commute.home"
    static let officeKey = "commute.office"

    private static let bundled: [String] = {
        guard let url = Bundle.main.url(forResource: "Commute", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }()

    static var homeAddress: String { address(homeKey, line: 0) }
    static var officeAddress: String { address(officeKey, line: 1) }

    private static func address(_ key: String, line: Int) -> String {
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        return bundled.count > line ? bundled[line] : ""
    }

    /// Platforms from the MTA's stops.txt. On the L "N" is toward 8 Av; on the 6 it's uptown.
    static let lBoard = "L06N"    // 1 Av
    static let lAlight = "L03N"   // 14 St–Union Sq
    static let sixBoard = "635N"  // 14 St–Union Sq (the 4 and 5 stop here too, but not at 23 St)
    static let sixAlight = "634N" // 23 St
    static let board = CLLocationCoordinate2D(latitude: 40.730953, longitude: -73.981628) // 1 Av
    static let exit = CLLocationCoordinate2D(latitude: 40.739864, longitude: -73.986599)  // 23 St

    /// Minutes from the L platform to the uptown 6 platform at Union Square.
    static let transfer: TimeInterval = 4 * 60
    /// When there's no live time for a leg: the L's ride, and the 6's wait plus its one stop.
    static let lRide: TimeInterval = 4 * 60
    static let sixLeg: TimeInterval = 6 * 60

    /// When the wall swaps the lights for the commute: weekdays, 7 to 9 AM.
    static func isCommuteTime(_ date: Date) -> Bool {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: date)
        return (7..<9).contains(hour) && !cal.isDateInWeekend(date)
    }

    static let lFeed = URL(string: "https://api-endpoint.mta.info/Dataservices/mtagtfsfeeds/nyct%2Fgtfs-l")!
    /// The numbered lines (1–6, S), for the 6.
    static let sixFeed = URL(string: "https://api-endpoint.mta.info/Dataservices/mtagtfsfeeds/nyct%2Fgtfs")!
    static let keyAccount = "commute.mtaKey"
    /// The lines' colors.
    static let lColor = Color(red: 0.655, green: 0.663, blue: 0.675)
    static let sixColor = Color(red: 0.0, green: 0.576, blue: 0.235)

    /// Minutes on foot between two points: straight line, stretched for the grid, at 80 m a minute.
    static func walkMinutes(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Int {
        let meters = CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        return max(Int((meters * 1.3 / 80).rounded(.up)), 2)
    }
}

/// One train on a leg: when it leaves the boarding stop, and when that same train reaches the
/// stop you get off at (when the feed says).
struct LegTrain: Equatable, Identifiable {
    let id: String
    let departs: Date
    let arrives: Date?
}

@MainActor
@Observable
final class CommuteStore {
    private(set) var lTrains: [LegTrain] = []
    private(set) var sixTrains: [LegTrain] = []
    /// Apple Maps' door-to-door transit time, for when there are no live trains.
    private(set) var transitETA: TimeInterval?
    /// The stations until the addresses are geocoded (and if there are none).
    private(set) var home = Commute.board
    private(set) var office = Commute.exit
    private(set) var loaded = false
    private(set) var feedError: String?
    var hasKey: Bool { !(Keychain.read(Commute.keyAccount) ?? "").isEmpty }

    /// The addresses last geocoded; looked up again when they change in settings.
    private var geocoded: (String, String)?

    var walkToTrain: Int { Commute.walkMinutes(home, Commute.board) }
    var walkFromTrain: Int { Commute.walkMinutes(Commute.exit, office) }

    /// Every 30 seconds while the card is on screen.
    func run() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: .seconds(30))
        }
    }

    func load() async {
        if geocoded == nil || geocoded! != (Commute.homeAddress, Commute.officeAddress) { await geocode() }
        async let live: Void = loadTrains()
        async let eta: Void = loadETA()
        _ = await (live, eta)
        loaded = true
    }

    private func geocode() async {
        let addresses = (Commute.homeAddress, Commute.officeAddress)
        async let h = Self.locate(addresses.0)
        async let o = Self.locate(addresses.1)
        home = await h ?? Commute.board
        office = await o ?? Commute.exit
        geocoded = addresses
    }

    private static func locate(_ address: String) async -> CLLocationCoordinate2D? {
        guard !address.isEmpty else { return nil }
        // Typed as optional so this reads the same whether or not the initializer can fail.
        let made: MKGeocodingRequest? = MKGeocodingRequest(addressString: address)
        guard let request = made else { return nil }
        return try? await request.mapItems.first?.location.coordinate
    }

    private func loadETA() async {
        guard !Commute.homeAddress.isEmpty, !Commute.officeAddress.isEmpty else { transitETA = nil; return }
        let request = MKDirections.Request()
        request.source = MKMapItem(location: CLLocation(latitude: home.latitude, longitude: home.longitude), address: nil)
        request.destination = MKMapItem(location: CLLocation(latitude: office.latitude, longitude: office.longitude), address: nil)
        request.transportType = .transit
        request.departureDate = .now
        if let eta = try? await MKDirections(request: request).calculateETA() {
            transitETA = eta.expectedTravelTime
        }
    }

    private func loadTrains() async {
        guard let key = Keychain.read(Commute.keyAccount), !key.isEmpty else {
            lTrains = []
            sixTrains = []
            feedError = nil
            return
        }
        async let l = Self.leg(Commute.lFeed, key: key, from: Commute.lBoard, to: Commute.lAlight, needsArrival: false)
        async let six = Self.leg(Commute.sixFeed, key: key, from: Commute.sixBoard, to: Commute.sixAlight, needsArrival: true)
        let (lResult, sixResult) = await (l, six)
        switch lResult {
        case .success(let trains): lTrains = trains; feedError = nil
        case .failure(let error):
            if error is CancellationError { return }
            lTrains = []
            feedError = (error as? FeedError)?.message ?? "Can't reach the MTA"
        }
        // The 6 is a bonus on top of the L: without it the leg is an estimate.
        sixTrains = (try? sixResult.get()) ?? []
    }

    private struct FeedError: Error { let message: String }

    private static func leg(_ url: URL, key: String, from: String, to: String, needsArrival: Bool) async -> Result<[LegTrain], Error> {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw FeedError(message: http.statusCode == 403 ? "The MTA turned down the key" : "MTA feed error \(http.statusCode)")
            }
            let now = Date.now
            let trains = GTFSRealtime.trips(data)
                .compactMap { trip -> LegTrain? in
                    guard let board = trip.stops[from], board > now.addingTimeInterval(-60) else { return nil }
                    let arrive = trip.stops[to]
                    // At Union Square the 4 and 5 share the platform but run express past 23 St.
                    if needsArrival, arrive == nil { return nil }
                    return LegTrain(id: trip.id, departs: board, arrives: arrive)
                }
                .sorted { $0.departs < $1.departs }
            return .success(trains)
        } catch {
            return .failure(error)
        }
    }

    /// The L trains you can still walk to, and the first one's door-to-door time and arrival:
    /// the L to Union Square, the change, the first 6 after it, and the walk from 23 St.
    func plan(at now: Date) -> (catchable: [LegTrain], total: Int?, arrive: Date?) {
        let catchable = lTrains.filter { $0.departs >= now.addingTimeInterval(Double(walkToTrain) * 60) }
        if let first = catchable.first {
            let atUnionSquare = first.arrives ?? first.departs.addingTimeInterval(Commute.lRide)
            let ready = atUnionSquare.addingTimeInterval(Commute.transfer)
            let at23 = sixTrains.first { $0.departs >= ready }?.arrives ?? ready.addingTimeInterval(Commute.sixLeg)
            let arrive = at23.addingTimeInterval(Double(walkFromTrain) * 60)
            return (catchable, Int((arrive.timeIntervalSince(now) / 60).rounded(.up)), arrive)
        }
        if let eta = transitETA {
            return ([], Int((eta / 60).rounded(.up)), now.addingTimeInterval(eta))
        }
        return ([], nil, nil)
    }
}

// MARK: Card

/// "To work": the door-to-door minutes big, when you'd be in under it, then the next three L
/// trains from 1 Av.
struct CommuteTile: View {
    let store: CommuteStore

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let plan = store.plan(at: context.date)
            GlanceTile(title: "To work") {
                HStack(spacing: 6) {
                    LineBullet(line: "L", color: Commute.lColor)
                    LineBullet(line: "6", color: Commute.sixColor)
                }
            } content: {
                VStack(alignment: .leading, spacing: 18) {
                    BigValue(value: plan.total.map { "\($0) min" } ?? "–", note: note(plan.arrive))
                    trainsRow(plan.catchable, now: context.date)
                }
            }
        }
        .task { await store.run() }
    }

    private func note(_ arrive: Date?) -> String {
        guard let arrive else { return store.loaded ? "No trip right now" : "Finding the way" }
        return "In by \(arrive.formatted(date: .omitted, time: .shortened))"
    }

    @ViewBuilder
    private func trainsRow(_ trains: [LegTrain], now: Date) -> some View {
        if !trains.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Next L")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(BrickLook.soft)
                Text(trains.prefix(3).map { "\(max(Int($0.departs.timeIntervalSince(now) / 60), 0))" }.joined(separator: " · ") + " min")
                    .font(.system(size: 26, weight: .light).monospacedDigit())
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
        } else {
            Text(store.hasKey ? (store.feedError ?? "No L trains listed") : "Add an MTA key for live L times")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(BrickLook.soft)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

/// A subway line's round bullet.
struct LineBullet: View {
    let line: String
    let color: Color
    var size: CGFloat = 30
    var body: some View {
        Text(line)
            .font(.system(size: size * 0.6, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: .circle)
            .accessibilityLabel("\(line) train")
    }
}

// MARK: GTFS-realtime

/// Just enough protobuf to read a GTFS-realtime feed: each trip's id and, per stop, the time it
/// gets there (or leaves, when only that is given). Everything else, NYCT's extensions included,
/// is skipped.
enum GTFSRealtime {
    struct Trip { let id: String; var stops: [String: Date] }

    static func trips(_ data: Data) -> [Trip] {
        var reader = ProtoReader(Array(data))
        var trips: [Trip] = []
        while let (field, wire) = reader.tag() {
            if field == 2, wire == 2, let entity = reader.bytes() {
                if let trip = Self.entity(entity) { trips.append(trip) }
            } else if !reader.skip(wire) { break }
        }
        return trips
    }

    private static func entity(_ bytes: ArraySlice<UInt8>) -> Trip? {
        var reader = ProtoReader(bytes)
        while let (field, wire) = reader.tag() {
            if field == 3, wire == 2, let update = reader.bytes() { return tripUpdate(update) }
            if !reader.skip(wire) { return nil }
        }
        return nil
    }

    private static func tripUpdate(_ bytes: ArraySlice<UInt8>) -> Trip? {
        var reader = ProtoReader(bytes)
        var id: String?
        var stops: [String: Date] = [:]
        while let (field, wire) = reader.tag() {
            if field == 1, wire == 2, let descriptor = reader.bytes() {
                id = tripID(descriptor)
            } else if field == 2, wire == 2, let update = reader.bytes() {
                if let (stop, time) = stopTime(update) { stops[stop] = time }
            } else if !reader.skip(wire) { return nil }
        }
        guard let id else { return nil }
        return Trip(id: id, stops: stops)
    }

    private static func tripID(_ bytes: ArraySlice<UInt8>) -> String? {
        var reader = ProtoReader(bytes)
        while let (field, wire) = reader.tag() {
            if field == 1, wire == 2, let raw = reader.bytes() { return String(decoding: raw, as: UTF8.self) }
            if !reader.skip(wire) { return nil }
        }
        return nil
    }

    private static func stopTime(_ bytes: ArraySlice<UInt8>) -> (String, Date)? {
        var reader = ProtoReader(bytes)
        var stop: String?
        var arrival: Int64?
        var departure: Int64?
        while let (field, wire) = reader.tag() {
            if field == 4, wire == 2, let raw = reader.bytes() {
                stop = String(decoding: raw, as: UTF8.self)
            } else if (field == 2 || field == 3), wire == 2, let event = reader.bytes() {
                let time = eventTime(event)
                if field == 2 { arrival = time } else { departure = time }
            } else if !reader.skip(wire) { return nil }
        }
        guard let stop, let seconds = departure ?? arrival, seconds > 0 else { return nil }
        return (stop, Date(timeIntervalSince1970: TimeInterval(seconds)))
    }

    private static func eventTime(_ bytes: ArraySlice<UInt8>) -> Int64? {
        var reader = ProtoReader(bytes)
        while let (field, wire) = reader.tag() {
            if field == 2, wire == 0, let v = reader.varint() { return Int64(bitPattern: v) }
            if !reader.skip(wire) { return nil }
        }
        return nil
    }
}

private struct ProtoReader {
    private let data: ArraySlice<UInt8>
    private var i: Int

    init(_ data: [UInt8]) { self.init(data[...]) }
    init(_ data: ArraySlice<UInt8>) { self.data = data; i = data.startIndex }

    mutating func varint() -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while i < data.endIndex, shift < 64 {
            let byte = data[i]
            i += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return result }
            shift += 7
        }
        return nil
    }

    mutating func tag() -> (field: Int, wire: Int)? {
        guard i < data.endIndex, let key = varint() else { return nil }
        return (Int(key >> 3), Int(key & 7))
    }

    mutating func bytes() -> ArraySlice<UInt8>? {
        guard let length = varint(), length <= UInt64(data.endIndex - i) else { return nil }
        let end = i + Int(length)
        defer { i = end }
        return data[i..<end]
    }

    mutating func skip(_ wire: Int) -> Bool {
        switch wire {
        case 0: return varint() != nil
        case 1: guard data.endIndex - i >= 8 else { return false }; i += 8; return true
        case 2: return bytes() != nil
        case 5: guard data.endIndex - i >= 4 else { return false }; i += 4; return true
        default: return false
        }
    }
}
