import Foundation

/// Light switches from the watch's Lights app (watch/glances/Lights). The app makes
/// a Connect IQ web request to a made-up host, `https://watch.armstrong/light` with {id, on};
/// the watch hands it to the phone (ConnectIQHTTPRequest) and the phone, not the
/// internet, answers it: it switches the light with the Pi (the same setLight action
/// the Home screen uses) and answers with the lights' states (WatchFiles.answerLights).
@MainActor
enum WatchLights {
    static let host = "watch.armstrong"

    struct Command {
        /// A Home Assistant entity id, or "all".
        var id: String
        var on: Bool
    }

    static func isForUs(_ request: WatchHTTP.Request) -> Bool {
        URLComponents(string: request.url)?.host == host
    }

    /// Reads id and on. The FR965 sends a GET's parameters as Garmin binary JSON in
    /// ConnectIQHTTPRequest.http_body (field 4), not in the URL; the URL's query and any
    /// text field are tried after that.
    static func command(_ request: WatchHTTP.Request, fields: Protobuf.Fields) -> Command? {
        if let body = fields.bytes(4), let params = GarminJSON.decodeMap(body), case let .string(id)? = params["id"], !id.isEmpty {
            let on: Bool = switch params["on"] {
            case let .int(n)?: n != 0
            case let .bool(b)?: b
            case let .string(text)?: text == "1" || text == "true"
            case nil: false
            }
            return Command(id: id, on: on)
        }
        var candidates = [request.url]
        for number in fields.values.keys.sorted() where number != 1 {
            for value in fields.all(number) {
                if let bytes = value.bytes, let text = String(bytes: bytes, encoding: .utf8) { candidates.append(text) }
            }
        }
        for text in candidates {
            let query = text.contains("?") ? String(text[text.index(after: text.firstIndex(of: "?")!)...]) : text
            var parts = URLComponents()
            parts.percentEncodedQuery = query
            var items: [String: String] = [:]
            for item in parts.queryItems ?? [] { items[item.name] = item.value }
            if let id = items["id"], !id.isEmpty, let on = items["on"] {
                return Command(id: id, on: on == "1" || on == "true")
            }
        }
        return nil
    }

    static func run(_ command: Command, api: APIClient) async throws {
        if command.id == "all" {
            let home: HomeState = try await api.get("/api/home")
            for light in (home.entities ?? []) where light.control == .light && !light.isUnavailable && light.isOn != command.on {
                try await set(light.id, on: command.on, api: api)
            }
        } else {
            try await set(command.id, on: command.on, api: api)
        }
    }

    private static func set(_ id: String, on: Bool, api: APIClient) async throws {
        let _: Empty? = try await api.run("setLight", [.string(id), .object(["on": .bool(on)])], timeout: 15)
    }
}
