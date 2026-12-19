import Foundation

/// Weather for the watch itself (Garmin's weather glance, and any face that shows
/// weather). The watch asks the phone for Garmin's weather service as web requests
/// (HttpService.RawRequest, paths /weather/v2/current, /forecast/hour, /forecast/day);
/// Garmin Connect would fetch them from Garmin. Here the phone answers with
/// Open-Meteo for Home (Places), in the JSON Garmin's service sends. Shapes and the
/// icon numbers follow Gadgetbridge's WeatherHandler (AGPL-3.0-or-later).
nonisolated enum WatchWeather {
    static func handles(_ url: String) -> Bool {
        URLComponents(string: url)?.path.hasPrefix("/weather/v2/") == true
    }

    /// The JSON body for one of the watch's weather requests, or nil (no weather, or a path we don't know).
    static func answer(_ url: String) async -> [UInt8]? {
        guard let parts = URLComponents(string: url) else { return nil }
        var query: [String: String] = [:]
        for item in parts.queryItems ?? [] { query[item.name] = item.value }
        let tempUnit = query["tempUnit"] ?? "CELSIUS"
        guard let forecast = await forecast() else { return nil }

        let value: Any
        switch parts.path {
        case "/weather/v2/current":
            value = current(forecast, tempUnit: tempUnit, speedUnit: query["speedUnit"] ?? "METERS_PER_SECOND")
        case "/weather/v2/forecast/hour":
            let count = Int(query["duration"] ?? "") ?? 13
            value = Array(hours(forecast, tempUnit: tempUnit, speedUnit: query["speedUnit"] ?? "METERS_PER_SECOND").prefix(count))
        case "/weather/v2/forecast/day":
            let count = Int(query["duration"] ?? "") ?? 5
            value = Array(days(forecast, tempUnit: tempUnit, speedUnit: query["speedUnit"] ?? "KILOMETERS_PER_HOUR").prefix(count))
        default:
            return nil
        }
        return (try? JSONSerialization.data(withJSONObject: value)).map { Array($0) }
    }

    // MARK: Garmin's JSON

    private static func current(_ f: Forecast, tempUnit: String, speedUnit: String) -> [String: Any] {
        let c = f.current
        return [
            "epochSeconds": Int(Date.now.timeIntervalSince1970),
            "temperature": temperature(c["temperature_2m"], tempUnit),
            "description": LocalWeather.label(int(c["weather_code"]) ?? 3),
            "icon": icon(int(c["weather_code"]) ?? 3),
            "feelsLikeTemperature": temperature(c["apparent_temperature"] ?? c["temperature_2m"], tempUnit),
            "dewPoint": temperature(c["dew_point_2m"], tempUnit),
            "relativeHumidity": int(c["relative_humidity_2m"]) ?? 0,
            "wind": wind(c["wind_speed_10m"], c["wind_direction_10m"], speedUnit),
            "locationName": f.place,
            "visibility": ["value": int(c["visibility"]) ?? 10000, "units": "METER"],
            "pressure": ["value": (number(c["surface_pressure"]) ?? 1013) * 0.02953, "units": "INCHES_OF_MERCURY"],
            "pressureChange": ["value": 0, "units": "INCHES_OF_MERCURY"],
        ]
    }

    private static func hours(_ f: Forecast, tempUnit: String, speedUnit: String) -> [[String: Any]] {
        let h = f.hourly
        let times = list(h, "time")
        let now = Date.now.timeIntervalSince1970 - 3600
        return times.indices.compactMap { i -> [String: Any]? in
            guard let at = int(times[i]), Double(at) >= now else { return nil }
            return [
                "epochSeconds": at,
                "description": LocalWeather.label(int(item(h, "weather_code", i)) ?? 3),
                "temp": temperature(item(h, "temperature_2m", i), tempUnit),
                "precipProb": int(item(h, "precipitation_probability", i)) ?? 0,
                "wind": wind(item(h, "wind_speed_10m", i), item(h, "wind_direction_10m", i), speedUnit),
                "icon": icon(int(item(h, "weather_code", i)) ?? 3),
                "uvIndex": number(item(h, "uv_index", i)) ?? 0,
                "relativeHumidity": int(item(h, "relative_humidity_2m", i)) ?? 0,
            ]
        }
    }

    private static func days(_ f: Forecast, tempUnit: String, speedUnit: String) -> [[String: Any]] {
        let d = f.daily
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return list(d, "time").indices.compactMap { i -> [String: Any]? in
            guard let at = int(item(d, "time", i)) else { return nil }
            // 1 Monday ... 7 Sunday.
            let weekday = calendar.component(.weekday, from: Date(timeIntervalSince1970: Double(at) + 12 * 3600))
            var day: [String: Any] = [
                "dayOfWeek": (weekday + 5) % 7 + 1,
                "description": LocalWeather.label(int(item(d, "weather_code", i)) ?? 3),
                "summary": LocalWeather.label(int(item(d, "weather_code", i)) ?? 3),
                "high": temperature(item(d, "temperature_2m_max", i), tempUnit),
                "low": temperature(item(d, "temperature_2m_min", i), tempUnit),
                "precipProb": int(item(d, "precipitation_probability_max", i)) ?? 0,
                "icon": icon(int(item(d, "weather_code", i)) ?? 3),
                "wind": wind(item(d, "wind_speed_10m_max", i), item(d, "wind_direction_10m_dominant", i), speedUnit),
                "humidity": int(item(d, "relative_humidity_2m_mean", i)) ?? 0,
            ]
            if let rise = int(item(d, "sunrise", i)), let set = int(item(d, "sunset", i)) {
                day["epochSunrise"] = rise
                day["epochSunset"] = set
            }
            return day
        }
    }

    /// Celsius in; the unit the watch asked for out.
    private static func temperature(_ celsius: Any?, _ unit: String) -> [String: Any] {
        let c = number(celsius) ?? 0
        switch unit {
        case "FAHRENHEIT": return ["value": Int((c * 9 / 5 + 32).rounded()), "units": "FAHRENHEIT"]
        case "KELVIN": return ["value": Int((c + 273.15).rounded()), "units": "KELVIN"]
        default: return ["value": Int(c.rounded()), "units": "CELSIUS"]
        }
    }

    /// km/h in; the unit the watch asked for out.
    private static func wind(_ kmh: Any?, _ degrees: Any?, _ unit: String) -> [String: Any] {
        let speed = number(kmh) ?? 0
        let value: [String: Any] = switch unit {
        case "METERS_PER_SECOND": ["value": speed / 3.6, "units": "METERS_PER_SECOND"]
        case "MILES_PER_HOUR": ["value": speed / 1.609344, "units": "MILES_PER_HOUR"]
        default: ["value": speed, "units": "KILOMETERS_PER_HOUR"]
        }
        let direction = int(degrees) ?? 0
        let names = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return ["speed": value, "directionString": names[Int((Double(direction % 360) / 45).rounded()) % 8], "direction": direction]
    }

    /// Open-Meteo's WMO weather code to Garmin's icon number (the same icons
    /// Gadgetbridge maps OpenWeatherMap codes to).
    static func icon(_ wmo: Int) -> Int {
        switch wmo {
        case 0: 5 // clear
        case 1, 2: 8 // sun and cloud
        case 3: 15 // cloudy
        case 45, 48: 47 // fog
        case 51...55, 61...65, 80...82: 17 // drizzle, rain, showers
        case 56, 57, 66, 67: 40 // freezing drizzle or rain
        case 71...77, 85, 86: 38 // snow
        case 95...99: 27 // thunderstorm
        default: 15
        }
    }

    // MARK: Open-Meteo

    struct Forecast {
        var place: String
        var current: [String: Any]
        var hourly: [String: Any]
        var daily: [String: Any]
    }

    private static let cache = Cache()

    /// Open-Meteo in metric for Home, kept 10 minutes; an older copy beats none.
    private static func forecast() async -> Forecast? {
        if let fresh = cache.get(maxAge: 600) { return fresh }
        let place = LocalWeather.home()
        var c = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        c.queryItems = [
            .init(name: "latitude", value: String(place.lat)), .init(name: "longitude", value: String(place.lon)),
            .init(name: "current", value: "temperature_2m,apparent_temperature,weather_code,relative_humidity_2m,dew_point_2m,wind_speed_10m,wind_direction_10m,surface_pressure,visibility"),
            .init(name: "hourly", value: "temperature_2m,weather_code,precipitation_probability,wind_speed_10m,wind_direction_10m,relative_humidity_2m,uv_index"),
            .init(name: "daily", value: "weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset,wind_speed_10m_max,wind_direction_10m_dominant,relative_humidity_2m_mean"),
            .init(name: "timeformat", value: "unixtime"), .init(name: "timezone", value: TimeZone.current.identifier),
            .init(name: "forecast_days", value: "7"), .init(name: "forecast_hours", value: "24"),
        ]
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: c.url!, timeoutInterval: 8))
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let current = json["current"] as? [String: Any], let hourly = json["hourly"] as? [String: Any],
                  let daily = json["daily"] as? [String: Any] else { return cache.get(maxAge: .infinity) }
            let forecast = Forecast(place: place.name, current: current, hourly: hourly, daily: daily)
            cache.put(forecast)
            return forecast
        } catch {
            return cache.get(maxAge: .infinity)
        }
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (at: Date, value: Forecast)?
        func get(maxAge: TimeInterval) -> Forecast? {
            lock.lock(); defer { lock.unlock() }
            guard let e = entry, Date().timeIntervalSince(e.at) < maxAge else { return nil }
            return e.value
        }
        func put(_ value: Forecast) { lock.lock(); entry = (Date(), value); lock.unlock() }
    }

    private static func list(_ o: [String: Any], _ key: String) -> [Any] { o[key] as? [Any] ?? [] }
    private static func item(_ o: [String: Any], _ key: String, _ i: Int) -> Any? {
        let l = list(o, key)
        return i < l.count ? l[i] : nil
    }
    private static func number(_ v: Any?) -> Double? { LocalHub.number(v) }
    private static func int(_ v: Any?) -> Int? { number(v).map { Int($0.rounded()) } }
}
