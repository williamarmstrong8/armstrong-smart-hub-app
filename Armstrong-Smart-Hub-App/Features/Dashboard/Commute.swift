import CoreLocation
import MapKit
import SwiftUI

/// The weekday-morning commute on the wall: walk to the L at 1 Av, ride to 14 St–Union Sq, walk
/// to the office. Live L departures come from the MTA's realtime feed (it
/// needs a free key, kept in the Keychain from the wall's settings); the door-to-door time falls
/// back to Apple Maps' transit estimate when there's no key or no feed.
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

    /// The L's Manhattan-bound platforms, from the MTA's stops.txt ("N" is toward 8 Av).
    static let boardStop = "L06N"   // 1 Av
    static let alightStop = "L03N"  // 14 St–Union Sq
    static let stations: [CLLocationCoordinate2D] = [
        .init(latitude: 40.730953, longitude: -73.981628), // 1 Av
        .init(latitude: 40.732849, longitude: -73.986122), // 3 Av
        .init(latitude: 40.734789, longitude: -73.990730), // 14 St–Union Sq
    ]
    static var board: CLLocationCoordinate2D { stations[0] }
    static var alight: CLLocationCoordinate2D { stations[2] }

    /// When the wall swaps the lights for the commute: weekdays, 7 to 9 AM.
    static func isCommuteTime(_ date: Date) -> Bool {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: date)
        return (7..<9).contains(hour) && !cal.isDateInWeekend(date)
    }

    static let feedURL = URL(string: "https://api-endpoint.mta.info/Dataservices/mtagtfsfeeds/nyct%2Fgtfs-l")!
    static let keyAccount = "commute.mtaKey"
    /// L brand grey.
    static let lColor = Color(red: 0.655, green: 0.663, blue: 0.675)

    /// Minutes on foot between two points: straight line, stretched for the grid, at 80 m a minute.
    static func walkMinutes(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Int {
        let meters = CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
        return max(Int((meters * 1.3 / 80).rounded(.up)), 2)
    }
}

/// One Manhattan-bound L: when it leaves 1 Av, and when that same train reaches Union Square.
struct LTrain: Equatable, Identifiable {
    let id: String
    let departs: Date
    let arrives: Date?
}

@MainActor
@Observable
final class CommuteStore {
    private(set) var trains: [LTrain] = []
    /// Apple Maps' door-to-door transit time, for when there are no live trains.
    private(set) var transitETA: TimeInterval?
    /// The stations until the addresses are geocoded (and if there are none).
    private(set) var home = Commute.board
    private(set) var office = Commute.alight
    private(set) var loaded = false
    private(set) var feedError: String?
    var hasKey: Bool { !(Keychain.read(Commute.keyAccount) ?? "").isEmpty }

    /// The addresses last geocoded; looked up again when they change in settings.
    private var geocoded: (String, String)?

    var walkToTrain: Int { Commute.walkMinutes(home, Commute.board) }
    var walkFromTrain: Int { Commute.walkMinutes(Commute.alight, office) }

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
        office = await o ?? Commute.alight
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
            trains = []
            feedError = nil
            return
        }
        var request = URLRequest(url: Commute.feedURL, timeoutInterval: 15)
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                feedError = http.statusCode == 403 ? "The MTA turned down the key" : "MTA feed error \(http.statusCode)"
                trains = []
                return
            }
            let now = Date.now
            trains = GTFSRealtime.trips(data)
                .compactMap { trip -> LTrain? in
                    guard let board = trip.stops[Commute.boardStop], board > now.addingTimeInterval(-60) else { return nil }
                    return LTrain(id: trip.id, departs: board, arrives: trip.stops[Commute.alightStop])
                }
                .sorted { $0.departs < $1.departs }
            feedError = nil
        } catch is CancellationError {
        } catch {
            feedError = "Can't reach the MTA"
        }
    }

    /// The trains you can still walk to, the first one's door-to-door time, and when to leave.
    func plan(at now: Date) -> (catchable: [LTrain], total: Int?, leaveIn: Int?, arrive: Date?) {
        let catchable = trains.filter { $0.departs >= now.addingTimeInterval(Double(walkToTrain) * 60) }
        if let first = catchable.first {
            let atStation = first.arrives ?? first.departs.addingTimeInterval(4 * 60)
            let arrive = atStation.addingTimeInterval(Double(walkFromTrain) * 60)
            let total = Int((arrive.timeIntervalSince(now) / 60).rounded(.up))
            let leave = Int((first.departs.timeIntervalSince(now) / 60 - Double(walkToTrain)).rounded(.down))
            return (catchable, total, max(leave, 0), arrive)
        }
        if let eta = transitETA {
            return ([], Int((eta / 60).rounded(.up)), nil, now.addingTimeInterval(eta))
        }
        return ([], nil, nil, nil)
    }
}

// MARK: Card

/// "To work": the door-to-door minutes big, when to leave and when you'd be in, the next few
/// L trains from 1 Av, and a small map of the way.
struct CommuteTile: View {
    let store: CommuteStore
    @Environment(\.wallCardHeight) private var height

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            let plan = store.plan(at: context.date)
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        BrickCaps(text: "To work").foregroundStyle(BrickLook.soft)
                        Spacer(minLength: 8)
                        LBullet(size: 30)
                    }
                    .frame(height: 36)
                    Spacer(minLength: 10)
                    BigValue(value: plan.total.map { "\($0) min" } ?? "–", note: note(plan))
                    Spacer(minLength: 14)
                    trainsRow(plan.catchable, now: context.date)
                }
                CommuteMap(home: store.home, office: store.office)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: BrickLook.cardRadius - 8, style: .continuous))
            }
            .padding(.leading, 22)
            .padding(.vertical, 16)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
            .foregroundStyle(BrickLook.ink)
        }
        .task { await store.run() }
    }

    private func note(_ plan: (catchable: [LTrain], total: Int?, leaveIn: Int?, arrive: Date?)) -> String {
        guard let arrive = plan.arrive else { return store.loaded ? "No trip right now" : "Finding the way" }
        let inBy = "In by \(arrive.formatted(date: .omitted, time: .shortened))"
        guard let leave = plan.leaveIn else { return inBy }
        return leave <= 0 ? "Leave now · \(inBy)" : "Leave in \(leave) min · \(inBy)"
    }

    @ViewBuilder
    private func trainsRow(_ trains: [LTrain], now: Date) -> some View {
        if !trains.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("1 Av")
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

/// The L's round grey bullet.
struct LBullet: View {
    var size: CGFloat = 28
    var body: some View {
        Text("L")
            .font(.system(size: size * 0.6, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Commute.lColor, in: .circle)
            .accessibilityLabel("L train")
    }
}

/// Home, the walk to 1 Av, the L along 14th Street, and the walk up to the office. Flat, quiet
/// and not touchable: it's a picture of the way, not a map to use.
struct CommuteMap: View {
    let home: CLLocationCoordinate2D
    let office: CLLocationCoordinate2D

    var body: some View {
        Map(initialPosition: .automatic, interactionModes: []) {
            MapPolyline(coordinates: [home, Commute.board])
                .stroke(Color.gray, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 6]))
            MapPolyline(coordinates: Commute.stations)
                .stroke(Commute.lColor, style: StrokeStyle(lineWidth: 6, lineCap: .round))
            MapPolyline(coordinates: [Commute.alight, office])
                .stroke(Color.gray, style: StrokeStyle(lineWidth: 3, lineCap: .round, dash: [2, 6]))
            Annotation("", coordinate: home) { dot(.house) }
            Annotation("", coordinate: office) { dot(.office) }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll, showsTraffic: false))
        .allowsHitTesting(false)
        .id("\(home.latitude),\(office.latitude)") // re-fit once the addresses are geocoded
    }

    private enum Pin { case house, office }

    private func dot(_ pin: Pin) -> some View {
        Image(systemName: pin == .house ? "house.fill" : "building.2.fill")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(BrickLook.ink, in: .circle)
            .overlay(Circle().strokeBorder(.white, lineWidth: 2))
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
