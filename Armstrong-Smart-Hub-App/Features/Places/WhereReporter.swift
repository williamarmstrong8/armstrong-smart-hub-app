import CoreLocation
import Foundation
import MapKit
import Observation
import UIKit

/// Tells the hub on the Pi where you are, by name only: home, work, gym or out, the city, the
/// phone's time zone, and whether a workout is going. Coordinates and addresses never leave the phone.
///
/// Places come from PlaceMonitor's geofences. The city comes from iOS's significant location
/// changes, which cost next to no battery and, like the geofences, wake the app when it's closed.
/// A report the hub didn't get goes out again the next time anything here runs.
@MainActor
@Observable
final class WhereReporter: NSObject, CLLocationManagerDelegate {
    static let shared = WhereReporter()

    struct City: Codable, Equatable {
        var id: String
        var name: String
    }

    private struct Report: Encodable, Equatable {
        var at: Int
        var place: String?
        var placeSince: Int
        var city: City?
        var timeZone: String
        var workout: Bool

        /// The hub wants every field there, so nothing known is sent as null instead of left out.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Keys.self)
            try c.encode(at, forKey: .at)
            try c.encode(place, forKey: .place)
            try c.encode(placeSince, forKey: .placeSince)
            try c.encode(city, forKey: .city)
            try c.encode(timeZone, forKey: .timeZone)
            try c.encode(workout, forKey: .workout)
        }
        private enum Keys: String, CodingKey { case at, place, placeSince, city, timeZone, workout }
    }

    private struct Answer: Decodable { let ok: Bool }

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "where.enabled")
            if enabled { start(); refresh() } else { manager?.stopMonitoringSignificantLocationChanges(); manager?.stopMonitoringVisits(); forget() }
        }
    }
    private(set) var lastSent: Date?
    private(set) var problem: String?

    @ObservationIgnored private var city: City? {
        didSet { UserDefaults.standard.set(city.flatMap { try? JSONEncoder().encode($0) }, forKey: "where.city") }
    }
    @ObservationIgnored private var manager: CLLocationManager?
    @ObservationIgnored private var sent: Report?
    @ObservationIgnored private var sending = false
    @ObservationIgnored private var again = false

    override private init() {
        enabled = UserDefaults.standard.object(forKey: "where.enabled") as? Bool ?? true
        city = UserDefaults.standard.data(forKey: "where.city").flatMap { try? JSONDecoder().decode(City.self, from: $0) }
        super.init()
    }

    /// The wall and the demo aren't you.
    private var works: Bool { !Demo.isOn && !LocalHub.isWall }

    /// Call at launch: iOS relaunches a closed app for a move, and hands it over once this is running.
    func start() {
        guard works, enabled, manager == nil else {
            if works, enabled { manager?.startMonitoringSignificantLocationChanges(); manager?.startMonitoringVisits() }
            return
        }
        let m = CLLocationManager()
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyKilometer
        m.startMonitoringSignificantLocationChanges()
        // The places he stops at, by name, for the brain (VisitLog).
        m.startMonitoringVisits()
        manager = m
    }

    /// The app came to the front: a fresh look at the city, and a report if it's been a while.
    func refresh() {
        guard works, enabled else { return }
        if allowed { manager?.requestLocation() }
        report()
    }

    private var allowed: Bool { [.authorizedAlways, .authorizedWhenInUse].contains(manager?.authorizationStatus ?? .notDetermined) }

    // MARK: The city

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last, location.timestamp.timeIntervalSinceNow > -15 * 60 else { return }
        Task { @MainActor in await self.moved(to: location) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let (at, accuracy, arrived, left) = (visit.coordinate, visit.horizontalAccuracy, visit.arrivalDate, visit.departureDate)
        Task { @MainActor in
            guard BrainSync.shared.enabled else { return }
            let task = UIApplication.shared.beginBackgroundTask(withName: "Brain: visit")
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            await VisitLog.add(at: at, accuracy: accuracy, arrived: arrived, left: left)
            if let api = PlaceMonitor.api() { await BrainSync.shared.run(api: api) }
        }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    /// New York and San Francisco go by distance from the middle of town, so Brooklyn, Hoboken and Oakland count.
    private static let known: [(City, CLLocation)] = [
        (City(id: "nyc", name: "New York"), CLLocation(latitude: 40.7128, longitude: -74.0060)),
        (City(id: "sf", name: "San Francisco"), CLLocation(latitude: 37.7749, longitude: -122.4194)),
    ]

    private func moved(to location: CLLocation) async {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Where: city")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        if let near = Self.known.first(where: { $0.1.distance(from: location) < 40_000 }) {
            city = near.0
        } else if let request = MKReverseGeocodingRequest(location: location),
                  let name = try? await request.mapItems.first?.addressRepresentations?.cityName, !name.isEmpty {
            city = City(id: "other", name: String(name.prefix(80)))
        } else {
            // Somewhere else, but no signal to look up its name.
            city = City(id: "other", name: "Somewhere else")
        }
        await send()
    }

    // MARK: Reporting

    /// Something may have changed: say so if it did.
    func report() { Task { await send() } }

    private func current() -> Report {
        let places = PlaceMonitor.shared
        let place: String?, since: Date?
        if manager?.authorizationStatus != .authorizedAlways {
            // The geofences don't run without Always, so what they last saw could be days old.
            place = nil
            since = nil
        } else if let kind = [PlaceMonitor.Kind.home, .gym, .work].first(where: places.inside.contains) {
            place = kind.rawValue
            since = places.openVisit(kind)?.arrived
        } else {
            // Without Home set, not being anywhere known doesn't mean out.
            place = places.places[.home] == nil ? nil : "out"
            since = places.visits.compactMap(\.left).max()
        }
        let now = Date.now
        return Report(at: Self.ms(now), place: place, placeSince: min(Self.ms(now), Self.ms(since ?? .init(timeIntervalSince1970: 0))),
                      city: city, timeZone: TimeZone.current.identifier, workout: WorkoutStore.shared.isActive)
    }
    private static func ms(_ date: Date) -> Int { Int(date.timeIntervalSince1970 * 1000) }

    private func send() async {
        guard works, enabled else { return }
        // One at a time; what changed meanwhile goes right after.
        guard !sending else { again = true; return }
        sending = true
        let task = UIApplication.shared.beginBackgroundTask(withName: "Where: report")
        defer {
            sending = false
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
        repeat {
            again = false
            let report = current()
            // Nothing new: once an hour is enough to show the phone is still there.
            if var last = sent, let at = lastSent, at.timeIntervalSinceNow > -3600 {
                last.at = report.at
                if last == report { continue }
            }
            guard let api = PlaceMonitor.api() else { return }
            for wait in [0, 4] {
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                do {
                    let _: Answer = try await api.send(api.request("/api/mobile/where", method: "POST", body: report, timeout: 10))
                    sent = report
                    lastSent = .now
                    problem = nil
                    break
                } catch { problem = error.localizedDescription }
            }
        } while again
    }

    /// Switched off: the hub is told it no longer knows, once.
    private func forget() {
        guard works, let api = PlaceMonitor.api() else { return }
        sent = nil
        lastSent = nil
        let blank = Report(at: Self.ms(.now), place: nil, placeSince: 0, city: nil, timeZone: TimeZone.current.identifier, workout: false)
        Task { let _: Answer? = try? await api.send(api.request("/api/mobile/where", method: "POST", body: blank, timeout: 10)) }
    }
}
