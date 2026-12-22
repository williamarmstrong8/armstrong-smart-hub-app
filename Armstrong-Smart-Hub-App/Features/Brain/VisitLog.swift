import CoreLocation
import Foundation
import MapKit

/// Where you've stopped, besides home, work and the gym (PlaceMonitor has those): the nearest
/// place's name and the city, for the brain on the Pi. Coordinates are only used to look the
/// name up with Apple Maps, and aren't kept. iOS notices the stops itself, with the app closed.
@MainActor
enum VisitLog {
    struct Stop: Codable, Equatable {
        /// What Apple Maps has right there; nil when nothing is close enough to be sure.
        var name: String?
        var city: String?
        var arrived: Date
        var left: Date?
    }

    private static let url = URL.applicationSupportDirectory.appending(path: "Places/stops.json")
    private(set) static var stops: [Stop] = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Stop].self, from: $0) } ?? []

    /// iOS sends a visit on arriving, and again on leaving with the same arrival time.
    static func add(at coordinate: CLLocationCoordinate2D, accuracy: Double, arrived: Date, left: Date) async {
        // An arrival iOS missed has no time, so there's no telling how long it was.
        guard arrived != .distantPast else { return }
        let gone = left == .distantFuture ? nil : left
        if let i = stops.lastIndex(where: { abs($0.arrived.timeIntervalSince(arrived)) < 60 }) {
            stops[i].left = gone
            return save()
        }
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let known = PlaceMonitor.shared.places.values.contains {
            here.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) < $0.radius + 50
        }
        guard !known else { return }
        let city = MKReverseGeocodingRequest(location: here)
        let cityName = try? await city?.mapItems.first?.addressRepresentations?.cityName
        stops.append(Stop(name: await name(near: here, accuracy: accuracy), city: cityName, arrived: arrived, left: gone))
        stops.removeAll { $0.arrived < .now.addingTimeInterval(-60 * 86_400) }
        save()
    }

    private static func name(near here: CLLocation, accuracy: Double) async -> String? {
        let request = MKLocalPointsOfInterestRequest(center: here.coordinate, radius: 100)
        guard let items = try? await MKLocalSearch(request: request).start().mapItems,
              let closest = items.min(by: { $0.location.distance(from: here) < $1.location.distance(from: here) }),
              closest.location.distance(from: here) < max(40, min(accuracy, 75)) else { return nil }
        return closest.name
    }

    static func forgetAll() { stops = []; save() }

    private static func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(stops) { try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
    }
}
