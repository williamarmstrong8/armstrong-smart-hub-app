import Foundation
import Observation

/// Writes hub-only numbers (sleep score and stages, overnight HRV, load,
/// readiness, VO2max) into the Last Night and Training glances' Connect IQ app
/// settings, the way Garmin Connect saves an app's settings: a PROTOBUF_REQUEST
/// carrying Smart.app_config_service.appConfigSet, with the values in Garmin's
/// binary JSON. The glance reads them with Application.Properties. Ported from
/// Gadgetbridge's AppConfigHandler and GarminJson (AGPL-3.0-or-later); the
/// format is written up in watch/README.md.
///
/// Experimental: ported, not yet run against a real Forerunner 965.
@MainActor
@Observable
final class WatchSettings {
    /// One line per glance from the last push, for the diagnostics list.
    private(set) var lastResult: String?
    private(set) var isPushing = false

    weak var link: WatchLink?

    /// The glance apps, by manifest id (watch/glances/<App>/manifest.xml), and which part of the hub's answer each gets.
    static let targets: [(name: String, appID: UUID, part: KeyPath<HubValues, [String: HubValue]>)] = [
        ("Last Night", UUID(uuidString: "41a12dd5-ae16-476d-8d0e-d07e00c36c49")!, \.night),
        ("Training", UUID(uuidString: "5b8fa0a1-f73d-4582-88cc-7b70c5f3149d")!, \.training),
    ]

    private var nextRequestID: UInt16 = 0xB000
    /// Request id -> app, while waiting for the watch's answer.
    private var waiting: [UInt16: UUID] = [:]
    /// App -> status from AppConfigSetStatus (1 = saved).
    private var statuses: [UUID: UInt64] = [:]

    /// The Lights app (watch/glances/Lights): up to 8 lights from the Pi's /api/home.
    static let lightsApp = (name: "Lights", appID: UUID(uuidString: "d4bbb078-ee2c-4195-8b12-2fc1c0f45c0b")!)

    /// Fetches the hub's values and the lights, and writes them to each glance.
    /// Quietly does nothing while disconnected.
    func push(api: APIClient) async {
        guard !isPushing, let link, link.state == .connected else { return }
        isPushing = true
        var writes: [Write] = []
        var lines: [String] = []
        do {
            let values: HubValues = try await api.get("/api/mobile/fitness/watch")
            writes += Self.targets.map { ($0.name, $0.appID, values[keyPath: $0.part]) }
        } catch {
            lines.append("Couldn't get glance values from the hub: \(error.localizedDescription)")
            link.note("Glance settings: hub fetch failed")
        }
        if let lights = await Self.lightValues(api: api) {
            writes.append((Self.lightsApp.name, Self.lightsApp.appID, lights))
        } else {
            lines.append("Lights: couldn't reach the Pi")
        }
        await write(writes, lines: lines)
    }

    /// Writes just the lights, after the watch switched one.
    func pushLights(api: APIClient) async {
        guard let link, link.state == .connected else { return }
        // Another push is running; it will carry the lights too (or the next one will).
        for _ in 0..<50 where isPushing { try? await Task.sleep(for: .milliseconds(200)) }
        guard !isPushing, let lights = await Self.lightValues(api: api) else { return }
        isPushing = true
        await write([(Self.lightsApp.name, Self.lightsApp.appID, lights)], lines: [])
    }

    /// The lights as the Lights app's settings: n, at, and iN / mN / oN per light.
    static func lightValues(api: APIClient) async -> [String: HubValue]? {
        guard let home: HomeState = try? await api.get("/api/home") else { return nil }
        let visible = home.visible.map(Set.init)
        let lights = (home.entities ?? [])
            .filter { $0.control == .light && (visible?.contains($0.id) ?? true) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .prefix(8)
        var values: [String: HubValue] = ["n": .int(Int32(lights.count)), "at": .int(Int32(Date.now.timeIntervalSince1970))]
        for i in 0..<8 {
            let light = i < lights.count ? lights[lights.startIndex + i] : nil
            values["i\(i)"] = .string(light?.id ?? "")
            values["m\(i)"] = .string(String((light?.name ?? "").prefix(20)))
            let state: Int32 = light.map { $0.isUnavailable ? -1 : ($0.isOn ? 1 : 0) } ?? -1
            values["o\(i)"] = .int(state)
        }
        return values
    }

    typealias Write = (name: String, appID: UUID, fields: [String: HubValue])

    private func write(_ writes: [Write], lines: [String]) async {
        guard let link else { isPushing = false; return }
        var lines = lines
        defer {
            isPushing = false
            waiting = [:]
        }
        await listApps(needing: writes.map(\.name))
        for write in writes {
            guard link.state == .connected else { break }
            let fields = write.fields.sorted { $0.key < $1.key }.map { ($0.key, $0.value.garmin) }
            guard let config = try? GarminJSON.encode(fields) else {
                lines.append("\(write.name): couldn't encode")
                continue
            }
            // The watch's own id for the app when it listed one; the manifest id otherwise.
            let appID = storeIDs[write.name] ?? write.appID
            nextRequestID = 0xB000 + (nextRequestID &+ 1) % 0x1000
            let id = nextRequestID
            waiting[id] = appID
            statuses[appID] = nil
            link.sendProtobuf(.protobufRequest, requestID: id, body: GarminAppConfig.set(appID: appID, config: config))
            link.note("→ \(write.name) settings (\(config.count) bytes) to \(appID == write.appID ? "manifest id" : "watch id \(appID.uuidString.lowercased())")")
            let outcome = switch await waitForStatus(appID) {
            case 1: "saved"
            case 2: "failed to save\(storeIDs[write.name] == nil ? " (not in the watch's app list)" : "")"
            case nil: "no answer from the watch"
            case let other?: "refused (status \(other))"
            }
            lines.append("\(write.name): \(outcome)")
        }
        lastResult = lines.joined(separator: "\n")
        link.note("Glance settings: \(lines.joined(separator: "; "))")
    }

    // MARK: Installed apps

    /// The watch's own ids for our apps, by Write name. An app installed over Bluetooth gets an
    /// id from the watch (GetInstalledAppsResponse.store_app_id) that settings writes are keyed
    /// by, as in Gadgetbridge; writing to the manifest id gets FAILED_TO_SAVE.
    private var storeIDs: [String: UUID] = [:]
    private var appsListedAt: Date?
    private var appsRequestID: UInt16?
    private var appsBuffer: [UInt8] = []
    private var appsAnswered = false

    /// Each Write name and the app's name on the watch (watch/glances/*/resources/strings AppName).
    static let watchNames = ["Last Night": "Armstrong Night", "Training": "Armstrong Training", "Lights": "Armstrong Lights"]

    /// Asks the watch for its apps (Smart field 3, GetInstalledAppsRequest, type ALL) when one of
    /// `names` has no id yet, or every 10 minutes; at most every 20 seconds.
    private func listApps(needing names: [String]) async {
        guard let link, link.state == .connected else { return }
        let since = appsListedAt.map { Date.now.timeIntervalSince($0) } ?? .infinity
        let missing = names.contains { storeIDs[$0] == nil }
        guard since > 20, missing || since > 600 else { return }
        nextRequestID = 0xB000 + (nextRequestID &+ 1) % 0x1000
        let id = nextRequestID
        appsRequestID = id
        appsBuffer = []
        appsAnswered = false
        let request = Protobuf.encode([(1, .bytes(Protobuf.encode([(1, .varint(5))])))]) // app_type ALL
        link.sendProtobuf(.protobufRequest, requestID: id, body: Protobuf.encode([(3, .bytes(request))]))
        let deadline = Date.now.addingTimeInterval(8)
        while !appsAnswered, Date.now < deadline, link.state == .connected {
            try? await Task.sleep(for: .milliseconds(100))
        }
        appsRequestID = nil
        appsListedAt = .now
        if !appsAnswered { link.note("Watch apps: no answer to the installed-apps list") }
    }

    private func takeApps(_ smart: [UInt8]) {
        appsAnswered = true
        guard let service = Protobuf.decode(smart)?.bytes(3).flatMap(Protobuf.decode),
              let response = service.bytes(2).flatMap(Protobuf.decode) else {
            link?.note("Watch apps: unexpected answer \(smart.prefix(48).map { String(format: "%02x", $0) }.joined())")
            return
        }
        var ids: [String: UUID] = [:]
        var listed: [String] = []
        for value in response.all(3) {
            guard let bytes = value.bytes, let app = Protobuf.decode(bytes), let raw = app.bytes(1),
                  let id = GarminAppConfig.uuid(raw) else { continue }
            let name = app.bytes(3).map { String(decoding: $0, as: UTF8.self) } ?? "?"
            if let ours = Self.watchNames.first(where: { $0.value == name })?.key { ids[ours] = id }
            // Apps with a file are installed ones (Connect IQ or ours); the rest are built in.
            if app.has(6) { listed.append("\(name) \(id.uuidString.lowercased())") }
        }
        storeIDs = ids
        link?.note("Watch apps: \(listed.isEmpty ? "none installed" : listed.joined(separator: "; "))")
    }

    private func waitForStatus(_ app: UUID) async -> UInt64? {
        let deadline = Date.now.addingTimeInterval(8)
        while statuses[app] == nil, Date.now < deadline, link?.state == .connected {
            try? await Task.sleep(for: .milliseconds(100))
        }
        return statuses[app]
    }

    /// True when the message is the watch's answer to a settings write.
    func handle(_ message: GFDIMessage) -> Bool {
        guard let link else { return false }
        switch Garmin.Message(rawValue: message.type) {
        case .response:
            // The watch's receipt for our PROTOBUF_REQUEST: original type, status, request id, ...
            guard message.payload.readLE(UInt16.self, at: 0) == Garmin.Message.protobufRequest.rawValue,
                  let id = message.payload.readLE(UInt16.self, at: 3), waiting[id] != nil || id == appsRequestID else { return false }
            if message.payload.count >= 11, message.payload[2] != 0 || message.payload[9] != 0 || message.payload[10] != 0 {
                link.note("Watch rejected the settings request (\(message.payload.map { String(format: "%02x", $0) }.joined()))")
            }
            return true
        case .protobufRequest, .protobufResponse:
            if let chunk = GarminFiles.ProtobufChunk(message.payload), let wanted = appsRequestID, chunk.requestID == wanted {
                // The installed-apps list, maybe in several chunks.
                if chunk.offset == 0 { appsBuffer = [] }
                if chunk.offset == UInt32(appsBuffer.count) { appsBuffer += chunk.data }
                link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: chunk.offset))
                if appsBuffer.count >= Int(chunk.total) { takeApps(appsBuffer) }
                return true
            }
            guard let chunk = GarminFiles.ProtobufChunk(message.payload), chunk.offset == 0, Int(chunk.total) == chunk.data.count,
                  let result = GarminAppConfig.setStatus(chunk.data) else { return false }
            link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: 0))
            statuses[result.appID] = result.status
            return true
        default:
            return false
        }
    }
}

/// `GET /api/mobile/fitness/watch` (lib/fitness/watch-settings.ts in the hub): flat integers and short strings per glance.
struct HubValues: Decodable {
    var v: Int
    var night: [String: HubValue]
    var training: [String: HubValue]
}

enum HubValue: Decodable {
    case int(Int32)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int32.self) {
            self = .int(number)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    var garmin: GarminJSON.Value {
        switch self {
        case let .int(value): .int(value)
        case let .string(value): .string(value)
        }
    }
}

// MARK: AppConfigService

/// Smart field 4 (app_config_service), Gadgetbridge's gdi_app_config_service.proto:
///   1 appConfigGet, 2 appConfigGetStatus, 3 appConfigSet, 4 appConfigSetStatus, 5 appConfigRet
///   AppConfig { 1 appId (16 bytes, big-endian UUID), 2 appConfig (Garmin JSON) }
///   appConfigStatus { 1 appId, 2 status: 1 ok, 2 FAILED_TO_SAVE }
/// (Gadgetbridge's current gdi_connect_iq_app_settings.proto names these Get/Save/SendAppSettings.)
/// The app id is the one the watch lists for the app (installed apps, Smart field 3), not
/// necessarily the manifest id.
@MainActor
enum GarminAppConfig {
    static let smartField: UInt64 = 4

    static func set(appID: UUID, config: [UInt8]) -> [UInt8] {
        let appConfig = Protobuf.encode([(1, .bytes(uuidBytes(appID))), (2, .bytes(config))])
        return Protobuf.encode([(smartField, .bytes(Protobuf.encode([(3, .bytes(appConfig))])))])
    }

    static func setStatus(_ smart: [UInt8]) -> (appID: UUID, status: UInt64)? {
        guard let service = Protobuf.decode(smart)?.bytes(smartField).flatMap(Protobuf.decode),
              let status = service.bytes(4).flatMap(Protobuf.decode),
              let id = status.bytes(1) else { return nil }
        guard let uuid = uuid(id) else { return nil }
        return (uuid, status.int(2) ?? 0)
    }

    /// 16 bytes, big-endian, as the watch sends app ids.
    static func uuid(_ id: [UInt8]) -> UUID? {
        guard id.count == 16 else { return nil }
        return UUID(uuid: (id[0], id[1], id[2], id[3], id[4], id[5], id[6], id[7],
                           id[8], id[9], id[10], id[11], id[12], id[13], id[14], id[15]))
    }

    static func uuidBytes(_ uuid: UUID) -> [UInt8] {
        withUnsafeBytes(of: uuid.uuid) { Array($0) }
    }
}

// MARK: Garmin JSON

/// Monkey C's serialized-object format, big-endian: an optional string section
/// (magic ABCDABCD, length, then length-prefixed NUL-terminated UTF-8 strings),
/// then a data section (magic DA7ADA7A, length, values). A value is a type
/// byte and its payload; strings are offsets into the string section, and a
/// map's keys and values follow it breadth-first.
enum GarminJSON {
    enum Value: Equatable {
        case int(Int32)
        case string(String)
        case bool(Bool)
    }

    enum Failure: Error { case tooLong }

    private static let stringMagic: [UInt8] = [0xAB, 0xCD, 0xAB, 0xCD]
    private static let dataMagic: [UInt8] = [0xDA, 0x7A, 0xDA, 0x7A]

    /// One flat map, keys in the given order.
    static func encode(_ map: [(String, Value)]) throws -> [UInt8] {
        var offsets: [String: UInt32] = [:]
        var strings: [UInt8] = []
        func intern(_ string: String) throws {
            guard offsets[string] == nil else { return }
            let utf8 = Array(string.utf8)
            guard utf8.count < 0xFFFF else { throw Failure.tooLong }
            offsets[string] = UInt32(strings.count)
            strings.appendBE(UInt16(utf8.count + 1))
            strings += utf8 + [0]
        }
        for (key, value) in map {
            try intern(key)
            if case let .string(s) = value { try intern(s) }
        }

        var data: [UInt8] = [0x0B]
        data.appendBE(UInt32(map.count))
        for (key, value) in map {
            data.append(0x03)
            data.appendBE(offsets[key]!)
            switch value {
            case let .int(n):
                data.append(0x01)
                data.appendBE(UInt32(bitPattern: n))
            case let .string(s):
                data.append(0x03)
                data.appendBE(offsets[s]!)
            case let .bool(b):
                data += [0x09, b ? 1 : 0]
            }
        }

        var out: [UInt8] = []
        if !strings.isEmpty {
            out += stringMagic
            out.appendBE(UInt32(strings.count))
            out += strings
        }
        out += dataMagic
        out.appendBE(UInt32(data.count))
        return out + data
    }

    /// One flat map of numbers, strings and booleans, as a Connect IQ app sends its web
    /// request parameters (ConnectIQHTTPRequest.http_body). Nil for anything else.
    /// Floats and 64-bit numbers are truncated to Int32.
    static func decodeMap(_ bytes: [UInt8]) -> [String: Value]? {
        var i = 0
        func u32() -> UInt32? {
            guard i + 4 <= bytes.count else { return nil }
            defer { i += 4 }
            return bytes[i..<i + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        func u64() -> UInt64? {
            guard let high = u32(), let low = u32() else { return nil }
            return UInt64(high) << 32 | UInt64(low)
        }
        var strings: [UInt32: String] = [:]
        if bytes.starts(with: stringMagic) {
            i = 4
            guard let length = u32(), i + Int(length) <= bytes.count else { return nil }
            let start = i, end = i + Int(length)
            while i + 2 <= end {
                let offset = UInt32(i - start)
                let size = Int(bytes[i]) << 8 | Int(bytes[i + 1])
                i += 2
                guard size >= 1, i + size <= end else { return nil }
                strings[offset] = String(decoding: bytes[i..<i + size - 1], as: UTF8.self)
                i += size
            }
            i = end
        }
        guard i + 4 <= bytes.count, Array(bytes[i..<i + 4]) == dataMagic else { return nil }
        i += 4
        guard u32() != nil, i < bytes.count, bytes[i] == 0x0B else { return nil }
        i += 1
        guard let count = u32(), count < 1000 else { return nil }
        func whole(_ x: Double) -> Int32 {
            x.isFinite ? Int32(max(min(x, Double(Int32.max)), Double(Int32.min))) : 0
        }
        /// nil: unreadable. .some(nil): a null value.
        func value() -> Value?? {
            guard i < bytes.count else { return nil }
            let type = bytes[i]
            i += 1
            let read: Value?
            switch type {
            case 0x00: return .some(nil)
            case 0x01: read = u32().map { Value.int(Int32(bitPattern: $0)) }
            case 0x02: read = u32().map { Value.int(whole(Double(Float(bitPattern: $0)))) }
            case 0x03: read = u32().flatMap { strings[$0] }.map { Value.string($0) }
            case 0x09:
                guard i < bytes.count else { return nil }
                read = .bool(bytes[i] != 0)
                i += 1
            case 0x0E: read = u64().map { Value.int(Int32(clamping: Int64(bitPattern: $0))) }
            case 0x0F: read = u64().map { Value.int(whole(Double(bitPattern: $0))) }
            default: read = nil // nested maps and arrays aren't flat
            }
            guard let read else { return nil }
            return .some(read)
        }
        var map: [String: Value] = [:]
        for _ in 0..<count {
            guard case let .string(key)?? = value(), let entry = value() else { return nil }
            if let entry { map[key] = entry }
        }
        return map
    }
}

extension Array where Element == UInt8 {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
