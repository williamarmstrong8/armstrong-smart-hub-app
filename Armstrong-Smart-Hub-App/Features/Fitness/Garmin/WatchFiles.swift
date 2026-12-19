import CryptoKit
import Foundation
import Observation
import UIKit

/// Copies FIT files from the watch to the phone: activities, all-day
/// monitoring and sleep. Towards the watch it lists, downloads and, once the
/// hub has a file, marks it synced as Garmin Connect does; it never archives
/// or deletes anything.
///
/// The flow is a port of the Pi collector's fetch_fit.py (FileTransfer and
/// FileSync, after Gadgetbridge; AGPL-3.0-or-later). WatchLink hands every
/// inbound message to `handle` first, so transfer chunks get their own ACKs
/// instead of the generic one.
@MainActor
@Observable
final class WatchFiles {
    struct Summary: Equatable {
        var listed: Int
        var byKind: [String: Int]
        var downloaded: Int
        var uploaded: Int
        var failed: String?
        var finishedAt: Date
        /// Files the watch listed that still aren't on the phone (a sync that was cut short).
        var remaining = 0
    }

    private(set) var isSyncing = false
    private(set) var progress: String?
    /// 0...1 while a sync runs; nil when idle.
    private(set) var fraction: Double?
    private(set) var lastSync: Summary?
    let store = FitStore()

    /// Most files fetched in one sync. The watch closes an all-day file every time
    /// it's synced and after every sleep and workout, about 30 small ones a day,
    /// so a cap near that left holes in the day until several more syncs had run.
    var perSyncLimit = 600
    /// Files go to the hub after this many downloads, so a long sync that is cut
    /// short has already delivered most of what it fetched.
    private let uploadEvery = 20
    private let maxFileBytes = 4 * 1024 * 1024
    private let idleTimeout: TimeInterval = 15

    weak var link: WatchLink?

    // Protobuf requests waiting for their reply, by request id.
    private var pending: [UInt16: [UInt8]] = [:]
    private var inbox: [Protobuf.Fields] = []
    /// Replies to our requests from services other than file sync, as whole Smart messages, by request id.
    private var smartReplies: [UInt16: Protobuf.Fields] = [:]
    /// Requests the watch is sending us in several chunks, by request id.
    private var watchRequests: [UInt16: [UInt8]] = [:]
    /// Uploads the watch is handing us in place of Garmin's servers, one at a time.
    private var watchUploads: [(requestID: UInt16, request: WatchHTTP.Request)] = []
    private var isTakingUploads = false
    /// Answers too big for one reply, offered to the watch through DataTransferService, by id.
    fileprivate var offered: [UInt32: [UInt8]] = [:]
    fileprivate var nextOfferID = UInt32.random(in: 1..<0x4000_0000)
    /// The last calendar answer logged, so the watch's repeated asks log once.
    @ObservationIgnored fileprivate var lastCalendarLine = ""
    /// Files the watch announced with a NewFileNotification during this sync.
    private var announced: [GarminFiles.ListedFile] = []
    private var nextRequestID: UInt16 = 0xC000
    private var lastProgress = Date()
    /// When the watch last asked for a sync on its own, to pace automatic requests.
    private var lastWatchRequest = Date.distantPast

    // The legacy transfer in flight.
    private var legacy: GarminFiles.LegacyDownload?
    private var legacyError: FileError?

    // The 0x2018 stream in flight.
    private var streamHandle: UInt8?
    private var stream: [UInt8]?
    private var streamClosed = false
    private var streamError: FileError?

    // MARK: Sync

    /// Copies new files off the watch, then sends everything the hub doesn't have yet.
    func sync(api: APIClient) async {
        #if DEBUG
        if Demo.isOn { await demoSync(); return }
        #endif
        guard !isSyncing, let link else { return }
        isSyncing = true
        fraction = 0.02
        defer {
            isSyncing = false
            progress = nil
            fraction = nil
            reset()
        }
        var listed: [GarminFiles.ListedFile] = []
        var downloaded = 0
        var uploaded = 0
        var failure: String?
        var remaining = 0
        if link.state == .connected { do {
            progress = "Reading the watch's directory"
            fraction = 0.05
            // Makes the watch flush pending data, as Gadgetbridge does before every sync.
            let directory = try await downloadLegacy(GarminFiles.directoryIndex, maxBytes: 256 * 1024)
            link.note("Legacy directory: \(GarminFiles.directoryFITCount(directory)) FIT files")
            link.note("Legacy directory bytes: \(directory.prefix(512).map { String(format: "%02x", $0) }.joined())") // DIAGNOSTIC
            // The flush can make the watch announce new files; give it a moment.
            try? await Task.sleep(for: .seconds(2))

            progress = "Asking the watch for today"
            fraction = 0.1
            await askForToday()

            progress = "Listing files"
            fraction = 0.15
            listed = try await listFiles()
            store.saveListing(listed)
            noteToday(listed)

            let wanted = listed
                .filter { GarminFiles.healthKinds.contains($0.kind) && $0.size <= maxFileBytes && store.needsDownload($0) }
                // Sleep, HRV and metrics first so the many monitoring files can't use up the
                // per-sync limit; newest first within each kind.
                .sorted {
                    let (a, b) = (Self.priority($0.kind), Self.priority($1.kind))
                    return a != b ? a < b : ($0.date ?? .distantPast) > ($1.date ?? .distantPast)
                }
                .prefix(perSyncLimit)
            remaining = wanted.count
            link.note("Sync wants \(wanted.count) file(s): \(Self.describe(Array(wanted)))")
            for (number, file) in wanted.enumerated() {
                progress = "Downloading \(file.kind.replacingOccurrences(of: "_", with: " ")) \(number + 1) of \(wanted.count)"
                fraction = 0.2 + 0.65 * Double(number) / Double(max(wanted.count, 1))
                do {
                    let refresh = store.saved[file.id] != nil
                    let data = try await download(file)
                    try store.save(file, data: data)
                    downloaded += 1
                    remaining -= 1
                    link.note("Saved \(file.kind)\(refresh ? " again (it grew)" : "") (\(data.count) bytes, FIT \(GarminFiles.isFIT(data) ? "valid" : "INVALID"))")
                } catch {
                    // One bad file shouldn't stop the rest; a lost connection does.
                    link.note("Skipped \(file.kind): \(error.localizedDescription)")
                    failure = failure ?? "\(file.kind): \(error.localizedDescription)"
                    if link.state != .connected { throw error }
                }
                // Hand over what's here so far; an upload problem waits for the end of the sync.
                if downloaded > 0, downloaded % uploadEvery == 0, number + 1 < wanted.count {
                    uploaded += (try? await upload(api: api)) ?? 0
                }
            }
        } catch {
            failure = error.localizedDescription
            link.note("Sync stopped: \(failure!)")
        } }
        // Whatever made it onto the phone goes to the hub, even after a watch error.
        fraction = 0.9
        do {
            await postLive(api: api)
            uploaded += try await upload(api: api)
        } catch is CancellationError {
        } catch {
            failure = failure ?? error.localizedDescription
            link.note("Upload stopped: \(error.localizedDescription)")
        }
        if link.state == .connected { await markSynced(listed) }
        // The first sync that brings a new night gets the day's summary written; later ones are no-ops on the hub.
        lastSync = Summary(listed: listed.count, byKind: Dictionary(grouping: listed, by: \.kind).mapValues(\.count),
                           downloaded: downloaded, uploaded: uploaded, failed: failure, finishedAt: .now, remaining: remaining)
        link.note("Sync done: \(listed.count) listed, \(downloaded) copied, \(uploaded) sent, \(remaining) left on the watch, \(store.pendingUpload) waiting for the hub\(failure.map { ", problem: \($0)" } ?? "")")
        // The hub has parsed what was just sent; put its sleep, HRV and training numbers on the glances.
        progress = "Updating the glances"
        fraction = 0.97
        await link.settings.push(api: api)
    }

    // MARK: Watch-initiated sync

    /// The watch asks for a sync after a workout or sleep, on its own schedule,
    /// or from its menu, as it does with Garmin Connect. A manual request runs
    /// straight away; automatic ones at most every 10 minutes. It runs in the
    /// background too: the request's packet wakes the app, and the background
    /// task keeps it awake for the few small files it brings.
    func watchAskedForSync(manual: Bool) {
        guard let api = link?.api, !isSyncing else { return }
        if !manual, Date.now.timeIntervalSince(lastWatchRequest) < 10 * 60 { return }
        lastWatchRequest = .now
        link?.note("Syncing because the watch asked (\(manual ? "manual" : "automatic"))")
        Task {
            let task = UIApplication.shared.beginBackgroundTask(withName: "Watch sync")
            defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
            await sync(api: api)
        }
    }

    // MARK: Marking synced

    /// Sets the synced flag on every listed file the hub has stored, so the
    /// watch treats it as Garmin Connect's: it can start a fresh all-day file
    /// rather than keeping one open until midnight. Only files safely on the
    /// hub are marked; a refusal is logged and tried again next sync.
    private func markSynced(_ listed: [GarminFiles.ListedFile]) async {
        let ready = listed.filter { store.saved[$0.id]?.uploadedAt != nil && store.saved[$0.id]?.markedSyncedAt == nil }
        guard !ready.isEmpty else { return }
        progress = "Marking \(ready.count) file\(ready.count == 1 ? "" : "s") synced"
        var marked = 0
        for file in ready {
            guard link?.state == .connected, let body = GarminFiles.markSyncedRequest(file.entry) else { break }
            do {
                let reply = try await request(body, answer: 16)
                let status = GarminFiles.modifyFlagsStatus(reply) ?? 0
                guard status == 0 else {
                    link?.note("Watch wouldn't mark \(file.kind) synced (status \(status))")
                    continue
                }
                store.markSyncedOnWatch(file.id)
                marked += 1
            } catch {
                link?.note("Marking \(file.kind) synced stopped: \(error.localizedDescription)")
                break
            }
        }
        link?.note("Marked \(marked) of \(ready.count) files synced on the watch")
    }

    // MARK: Hub

    private struct UploadResult: Decodable {
        var duplicate: Bool?
        var parsed: Bool?
        var error: String?
    }

    /// Sends saved files the hub hasn't acknowledged, oldest first. The hub
    /// ignores files it already has, so a retry is harmless.
    private func upload(api: APIClient) async throws -> Int {
        var count = 0
        for item in store.saved.values.filter({ $0.uploadedAt == nil }).sorted(by: { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }) {
            progress = "Sending to the hub (\(count + 1))"
            guard let data = try? Data(contentsOf: store.url(item)) else { continue }
            var query = URLComponents()
            query.queryItems = [
                URLQueryItem(name: "id", value: item.id),
                URLQueryItem(name: "kind", value: item.kind),
                URLQueryItem(name: "tz", value: String(TimeZone.current.secondsFromGMT())),
            ] + (item.date.map { [URLQueryItem(name: "recordedAt", value: $0.formatted(.iso8601))] } ?? [])
            var request = api.request("/api/mobile/fitness?\(query.percentEncodedQuery ?? "")", method: "POST", timeout: 120)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = data
            let result: UploadResult
            do {
                result = try await api.send(request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The hub refused this file; keep going so it doesn't block the ones behind it.
                store.markFailed(item.id, error: error.localizedDescription)
                link?.note("Hub refused \(item.kind): \(error.localizedDescription)")
                continue
            }
            if let error = result.error, result.parsed == nil { throw APIError(message: error) }
            store.markUploaded(item.id, parseError: result.error)
            if let error = result.error { link?.note("Hub couldn't read \(item.kind): \(error)") }
            count += 1
            link?.note("Sent \(item.kind) to the hub\(result.duplicate == true ? " (already there)" : "")")
        }
        return count
    }

    /// Today's live steps, plus every heart rate, stress and Body Battery
    /// reading the phone has that the hub doesn't, in batches. Readings are only
    /// marked sent once the hub says it has them; with no hub in reach they stay
    /// on the phone for next time.
    func postLive(api: APIClient) async {
        guard let link else { return }
        // Packets from the watch wake the app for seconds; ask iOS for long enough to finish.
        let task = UIApplication.shared.beginBackgroundTask(withName: "Send live readings")
        defer { if task != .invalid { UIApplication.shared.endBackgroundTask(task) } }
        struct Live: Encodable {
            var day: String; var steps: Int?; var goal: Int?; var restingHr: Int?; var samples: [Sample]
        }
        struct Sample: Encodable { var kind: String; var at: String; var value: Int }
        var first = true
        while true {
            let batch = link.live.pending(limit: 2000)
            // The first post goes even without readings when there are steps to report.
            let hasDay = first && (link.steps != nil || link.heartRate?.restingBPM != nil)
            guard !batch.isEmpty || hasDay else { return }
            let body = Live(day: localDay(), steps: first ? link.steps?.count : nil,
                            goal: first ? link.steps.flatMap { $0.goal > 0 ? $0.goal : nil } : nil,
                            restingHr: first ? link.heartRate?.restingBPM : nil,
                            samples: batch.map { Sample(kind: $0.kind.rawValue, at: $0.at.formatted(.iso8601), value: $0.value) })
            do {
                // A 400 decodes too, so only the hub's "ok" counts as having them.
                struct Reply: Decodable { var ok: Bool?; var error: String? }
                let reply: Reply = try await api.post("/api/mobile/fitness/live", body: body)
                guard reply.ok == true else { throw APIError(message: reply.error ?? "The hub didn't take them.") }
            } catch {
                link.note("Live readings wait on the phone: \(error.localizedDescription)")
                return
            }
            link.live.markSent(batch)
            first = false
            if batch.count < 2000 { return }
        }
    }

    /// Download order: the data that was missing from the app comes before bulk monitoring.
    private static func priority(_ kind: String) -> Int {
        ["sleep": 0, "hrv_status": 1, "metrics": 2, "sleep_disruption": 3, "activity": 4,
         "monitor_daily": 5, "monitor_a": 6, "monitor": 7, "skin_temp": 8, "weight": 9][kind] ?? 10
    }

    private func reset() {
        pending = [:]
        inbox = []
        smartReplies = [:]
        legacy = nil
        legacyError = nil
        streamHandle = nil
        stream = nil
        streamClosed = false
        streamError = nil
    }

    /// Waits for `done` while the watch keeps making progress.
    private func wait(_ what: String, until done: () throws(FileError) -> Bool) async throws(FileError) {
        lastProgress = .now
        while true {
            if try done() { return }
            guard link?.state == .connected else { throw .disconnected }
            if Date.now.timeIntervalSince(lastProgress) > idleTimeout { throw .timeout(what) }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: Today's all-day data

    /// The watch keeps today's all-day file open until midnight and doesn't
    /// list it. Before listing, ask in every way the protocol has for the watch
    /// to sync now, in case one makes it close the file early:
    /// CoreService.SyncRequest (Smart field 13, a request in Gadgetbridge's
    /// protocol definitions it never sends), then the "app in foreground",
    /// "sync ready" and "new download available" system events. Whatever the
    /// watch answers is logged, and noteToday says whether a file for today
    /// showed up. Nothing on the watch is changed.
    private func askForToday() async {
        guard let link else { return }
        nextRequestID = 0xC000 + (nextRequestID &+ 1) % 0x3000
        let id = nextRequestID
        pending[id] = []
        smartReplies[id] = nil
        let syncRequest = Protobuf.encode([(13, .bytes(Protobuf.encode([(1, .bytes([]))])))])
        link.send(GarminFiles.protobufRequest(.protobufRequest, requestID: id, body: syncRequest))
        let deadline = Date.now.addingTimeInterval(5)
        while smartReplies[id] == nil, Date.now < deadline, link.state == .connected {
            try? await Task.sleep(for: .milliseconds(100))
        }
        pending[id] = nil
        if let reply = smartReplies.removeValue(forKey: id) {
            let core = reply.bytes(13).flatMap(Protobuf.decode)
            let status = core?.bytes(2).flatMap(Protobuf.decode)?.int(1)
            link.note("TODAY core sync request: answered, Smart fields \(reply.values.keys.sorted()), core \(core?.values.keys.sorted() ?? []), status \(status.map(String.init) ?? "-")")
        } else {
            link.note("TODAY core sync request: no answer in 5 s")
        }
        for event in [Garmin.SystemEvent.hostDidEnterForeground, .syncReady, .newDownloadAvailable] {
            link.send(GFDIMessage.systemEvent(event))
        }
        // Room for the watch to close a file and announce it (ItemAddedNotification).
        try? await Task.sleep(for: .seconds(3))
        link.note("TODAY after sync request and events: \(announced.count) file(s) announced")
    }

    /// Logs whether the listing has an all-day file from today, and the newest one it has.
    private func noteToday(_ listed: [GarminFiles.ListedFile]) {
        let monitors = listed.filter { $0.kind == "monitor" }.compactMap(\.date)
        let midnight = Calendar.current.startOfDay(for: .now)
        let newest = monitors.max()
        let today = monitors.filter { $0 > midnight.addingTimeInterval(60) }.count
        link?.note("TODAY listing: \(today) all-day file(s) from after midnight; newest \(newest.map { $0.formatted(.dateTime.month().day().hour().minute()) } ?? "none")")
    }

    // MARK: Legacy download

    private func downloadLegacy(_ index: UInt16, maxBytes: Int) async throws(FileError) -> [UInt8] {
        legacy = GarminFiles.LegacyDownload(maxBytes: maxBytes)
        legacyError = nil
        defer { legacy = nil }
        link?.send(GarminFiles.downloadRequest(index))
        try await wait("file \(index)") { () throws(FileError) in
            if let legacyError { throw legacyError }
            return legacy?.complete == true
        }
        return legacy?.data ?? []
    }

    // MARK: File sync

    private func request(_ body: [UInt8], answer field: UInt64) async throws(FileError) -> Protobuf.Fields {
        nextRequestID = 0xC000 + (nextRequestID &+ 1) % 0x3000
        let id = nextRequestID
        pending[id] = []
        defer { pending[id] = nil }
        inbox = []
        link?.send(GarminFiles.protobufRequest(.protobufRequest, requestID: id, body: body))
        var answer: Protobuf.Fields?
        try await wait("file sync") {
            answer = inbox.first { $0.has(field) }
            return answer != nil
        }
        return answer!
    }

    /// The whole file list: follow the cursor, then newer pages, at most 30 responses.
    /// Lists files not yet synced (where new monitoring and sleep files are),
    /// then everything, and merges the two by id.
    private func listFiles() async throws(FileError) -> [GarminFiles.ListedFile] {
        var files: [GarminFiles.ListedFile] = []
        var ids: Set<String> = []
        for unsyncedOnly in [true, false] {
            let listed = try await listFiles(unsyncedOnly: unsyncedOnly)
            link?.note("Watch lists \(unsyncedOnly ? "unsynced" : "all"): \(Self.describe(listed))")
            for file in listed where ids.insert(file.id).inserted { files.append(file) }
        }
        for file in announced where ids.insert(file.id).inserted { files.append(file) }
        return files
    }

    private func listFiles(unsyncedOnly: Bool) async throws(FileError) -> [GarminFiles.ListedFile] {
        var files: [GarminFiles.ListedFile] = []
        var ids: Set<String> = []
        var cursor: UInt64?
        var page: UInt64?
        var seen: Set<UInt64> = []
        for _ in 0..<30 {
            let reply = try await request(GarminFiles.fileListRequest(cursor: cursor, page: page, unsyncedOnly: unsyncedOnly), answer: 10)
            guard let list = GarminFiles.fileList(reply) else { throw .protocolError("file list didn't decode") }
            link?.note("LIST \(unsyncedOnly ? "unsynced" : "all") page \(page.map(String.init) ?? "-") cursor \(cursor.map(String.init) ?? "-"): \(Self.describeResponse(reply))")
            if let status = list.status, status != 0 { throw .refused("file list status \(status)") }
            let fresh = list.files.filter { ids.insert($0.id).inserted }
            files += fresh
            progress = "Listing files (\(files.count))"
            cursor = list.cursor
            if cursor == nil {
                // Some watches leave out next_page_id; it matches the highest page id
                // listed (Gadgetbridge #5461).
                let next = list.nextPage ?? list.files.compactMap(\.page).max()
                guard !fresh.isEmpty, let next, seen.insert(next).inserted else { break }
                page = next
            }
        }
        return files
    }

    // MARK: Diagnostic probes (read-only list requests)

    /// DIAGNOSTIC: run with launch argument -probeFiles; lists and probes, downloads nothing.
    func probeOnly() async {
        guard !isSyncing, link?.state == .connected else { return }
        isSyncing = true
        defer { isSyncing = false; reset() }
        // -probeSend=6,8: system events to send first, then wait for the watch to react.
        if let arg = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix("-probeSend=") }) {
            for raw in arg.dropFirst(11).split(separator: ",").compactMap({ UInt8($0) }) {
                link?.send(GFDIMessage.frame(Garmin.Message.systemEvent.rawValue, [raw, 0]))
                link?.note("PROBE sent system event \(raw)")
            }
            try? await Task.sleep(for: .seconds(20))
        }
        await probeHealthTypes("before flush")
        do {
            let directory = try await downloadLegacy(GarminFiles.directoryIndex, maxBytes: 256 * 1024)
            link?.note("Legacy directory bytes: \(directory.prefix(512).map { String(format: "%02x", $0) }.joined())")
            try? await Task.sleep(for: .seconds(2))
            let listed = try await listFiles()
            link?.note("PROBE listed \(listed.count): \(Self.describe(listed))")
        } catch {
            link?.note("PROBE list failed: \(error.localizedDescription)")
        }
        try? await Task.sleep(for: .seconds(10))
        await probeHealthTypes("after flush+10s")
        link?.note("PROBE done")
    }

    /// Asks for the file list in ways the normal sync doesn't, and logs the raw answers.
    private func probeListing() async {
        func type(_ fields: [(UInt64, Protobuf.Value)]) -> (UInt64, Protobuf.Value) { (6, .bytes(Protobuf.encode(fields))) }
        let synced = Protobuf.encode([(1, .fixed64(GarminFiles.syncedFlag)), (2, .fixed64(GarminFiles.syncedFlag))])
        let probes: [(String, [(UInt64, Protobuf.Value)])] = [
            ("plain", []),
            ("plain+meta", [(7, .varint(0))]),
            ("excl-synced flags1 only", [(4, .bytes(synced)), (7, .varint(0))]),
            ("type name SLEEP", [type([(2, .bytes(Array("SLEEP".utf8)))]), (7, .varint(0))]),
            ("type name FIT_TYPE_49", [type([(2, .bytes(Array("FIT_TYPE_49".utf8)))]), (7, .varint(0))]),
            ("type code0 FIT_TYPE_49", [type([(1, .varint(0)), (2, .bytes(Array("FIT_TYPE_49".utf8)))]), (7, .varint(0))]),
            ("type name MONITOR", [type([(2, .bytes(Array("MONITOR".utf8)))]), (7, .varint(0))]),
            ("type name FIT_TYPE_32", [type([(2, .bytes(Array("FIT_TYPE_32".utf8)))]), (7, .varint(0))]),
            ("type name ACTIVITY", [type([(2, .bytes(Array("ACTIVITY".utf8)))]), (7, .varint(0))]),
            ("max_count 500", [(3, .varint(500)), (7, .varint(0))]),
        ]
        for (label, request) in probes {
            do {
                let reply = try await self.request(GarminFiles.fileSync([(9, .bytes(Protobuf.encode(request)))]), answer: 10)
                link?.note("PROBE \(label): \(Self.describeResponse(reply))")
            } catch {
                link?.note("PROBE \(label): \(error.localizedDescription)")
            }
        }
    }

    /// Lists only health types (code 0 + FIT_TYPE_n is the filter form the watch accepts).
    private func probeHealthTypes(_ label: String) async {
        for number in [32, 44, 49, 68, 70, 15, 28] {
            let type = Protobuf.encode([(1, .varint(0)), (2, .bytes(Array("FIT_TYPE_\(number)".utf8)))])
            do {
                let reply = try await self.request(GarminFiles.fileSync([(9, .bytes(Protobuf.encode([(6, .bytes(type)), (7, .varint(0))])))]), answer: 10)
                link?.note("PROBE \(label) type \(number): \(Self.describeResponse(reply))")
            } catch {
                link?.note("PROBE \(label) type \(number): \(error.localizedDescription)")
            }
        }
    }

    /// Status, cursor, page ids, extra fields and the raw (code, name, name id) of each type.
    private static func describeResponse(_ sync: Protobuf.Fields) -> String {
        guard let raw = sync.bytes(10), let fields = Protobuf.decode(raw) else { return "no FileListResponse, fields \(sync.values.keys.sorted())" }
        var types: [String: Int] = [:]
        var pages: [UInt64] = []
        for entry in fields.all(4).compactMap(\.bytes) {
            guard let file = Protobuf.decode(entry) else { continue }
            let type = file.bytes(2).flatMap(Protobuf.decode) ?? Protobuf.Fields()
            let name = type.bytes(2).map { String(decoding: $0, as: UTF8.self) } ?? "-"
            types["\(type.int(1).map(String.init) ?? "-")/\(name)/\(type.int(3).map(String.init) ?? "-")", default: 0] += 1
            if let page = file.int(5) { pages.append(page) }
        }
        let extra = fields.values.keys.filter { ![1, 2, 3, 4].contains($0) }.sorted().map { "f\($0)=\(fields.values[$0]!.map { $0.int.map(String.init) ?? "bytes" })" }
        return "status \(fields.int(1).map(String.init) ?? "-") cursor \(fields.int(2).map(String.init) ?? "-") next \(fields.int(3).map(String.init) ?? "-") files \(fields.all(4).count) pages \(pages.min().map(String.init) ?? "-")…\(pages.max().map(String.init) ?? "-") \(extra) types \(types.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))"
    }

    /// "activity 12, sleep 3, …", most first.
    private static func describe(_ files: [GarminFiles.ListedFile]) -> String {
        let counts = Dictionary(grouping: files, by: \.kind).mapValues(\.count).sorted { $0.value > $1.value }
        return counts.isEmpty ? "none" : counts.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
    }

    private func download(_ file: GarminFiles.ListedFile) async throws(FileError) -> [UInt8] {
        let reply = try await request(GarminFiles.fileRequest(file.entry), answer: 2)
        guard let response = GarminFiles.fileResponse(reply), response.status == 0, let handle = response.handle else {
            throw .refused("file request status \(GarminFiles.fileResponse(reply)?.status ?? 0)")
        }
        guard let link, let serviceHandle = await link.register(GarminFiles.fileTransferService) else {
            throw .refused("file-transfer service")
        }
        streamHandle = serviceHandle
        stream = nil
        streamClosed = false
        streamError = nil
        defer { streamHandle = nil }
        link.write([serviceHandle] + GarminFiles.streamRequest(handle: UInt16(truncatingIfNeeded: handle)))
        let cap = maxFileBytes
        try await wait("file stream") { () throws(FileError) in
            if let streamError { throw streamError }
            if (stream?.count ?? 0) > cap { throw .tooLarge }
            return streamClosed
        }
        guard let stream, !stream.isEmpty else { throw .protocolError("file stream closed with no data") }
        return try GarminFiles.inflate(stream, maxBytes: maxFileBytes)
    }

    // MARK: Inbound

    /// A multi-link packet. True when it belongs to the file stream.
    func handle(_ packet: MLRPacket) -> Bool {
        switch packet {
        case let .closedHandle(service) where service == GarminFiles.fileTransferService && streamHandle != nil:
            streamClosed = true
            return true
        case let .data(handle, payload) where handle == streamHandle:
            if stream == nil {
                guard payload.starts(with: GarminFiles.streamStart) else {
                    streamError = .protocolError("file stream didn't start with 00 00 00")
                    return true
                }
                stream = Array(payload.dropFirst(3))
            } else {
                stream! += payload
            }
            lastProgress = .now
            return true
        default:
            return false
        }
    }

    /// A GFDI message. True when consumed here, so WatchLink sends no generic ACK.
    func handle(_ message: GFDIMessage) -> Bool {
        guard let link else { return false }
        switch Garmin.Message(rawValue: message.type) {
        case .response:
            guard let status = GarminFiles.downloadStatus(message.payload) else { return false }
            switch status {
            case let .success(size) where legacy != nil:
                if size > legacy!.maxBytes { legacyError = .tooLarge } else { legacy!.size = size }
                lastProgress = .now
            case let .failure(error):
                legacyError = error
            default:
                break
            }
            return true
        case .fileTransferData:
            guard legacy != nil, legacyError == nil, let chunk = GarminFiles.Chunk(message.payload) else {
                link.send(GarminFiles.transferAck(nextOffset: 0, abort: true))
                return true
            }
            do {
                let next = try legacy!.append(chunk)
                lastProgress = .now
                link.send(GarminFiles.transferAck(nextOffset: next))
            } catch {
                link.send(GarminFiles.transferAck(nextOffset: UInt32(legacy!.data.count), abort: true))
                legacyError = error
            }
            return true
        case .protobufRequest, .protobufResponse:
            return handleProtobuf(message)
        default:
            return false
        }
    }

    private func handleProtobuf(_ message: GFDIMessage) -> Bool {
        guard let link, let chunk = GarminFiles.ProtobufChunk(message.payload) else { return false }
        let ours = message.type == Garmin.Message.protobufResponse.rawValue && pending[chunk.requestID] != nil
        let fromWatch = message.type == Garmin.Message.protobufRequest.rawValue
        let body: [UInt8]
        if fromWatch, !(chunk.offset == 0 && Int(chunk.total) == chunk.data.count) {
            // A request in several chunks: ACK each, handle it once whole.
            if chunk.offset == 0 { watchRequests[chunk.requestID] = [] }
            guard watchRequests[chunk.requestID]?.count == Int(chunk.offset) else { return true }
            watchRequests[chunk.requestID]! += chunk.data
            link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: chunk.offset))
            guard watchRequests[chunk.requestID]!.count >= Int(chunk.total) else { return true }
            let whole = watchRequests.removeValue(forKey: chunk.requestID)!
            if GarminFiles.fileSyncFields(whole) == nil, let smart = Protobuf.decode(whole) {
                handleWatchRequest(chunk.requestID, smart)
                return true
            }
            body = whole
        } else if ours {
            guard Int(chunk.offset) == pending[chunk.requestID]!.count else { return true } // out of order: no ACK
            pending[chunk.requestID]! += chunk.data
            lastProgress = .now
            link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: chunk.offset))
            guard pending[chunk.requestID]!.count >= Int(chunk.total) else { return true }
            body = pending.removeValue(forKey: chunk.requestID)!
        } else if chunk.offset == 0, Int(chunk.total) == chunk.data.count {
            body = chunk.data
        } else {
            return false
        }
        guard let sync = GarminFiles.fileSyncFields(body) else {
            guard let smart = Protobuf.decode(body) else { return ours }
            if ours {
                // Another service's reply to one of our requests (askForToday, upload chunks).
                smartReplies[chunk.requestID] = smart
                return true
            }
            if fromWatch {
                link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: 0))
                handleWatchRequest(chunk.requestID, smart)
                return true
            }
            return false
        }
        if !ours { link.send(GFDIMessage.protobufAck(message.type, requestID: chunk.requestID, offset: 0)) }
        if sync.has(5) { // TransferStatusRequest: answer as Gadgetbridge does
            link.send(GarminFiles.protobufRequest(.protobufResponse, requestID: chunk.requestID, body: GarminFiles.transferStatusResponse()))
        }
        if sync.has(22) { // SyncButtonNotification: sync pressed on the watch
            link.note("Watch asks for a sync")
            watchAskedForSync(manual: true)
        }
        if sync.has(17) { link.note("Watch updated a file's flags") } // ItemUpdatedNotification, after marking synced
        let unhandled = sync.values.keys.filter { ![2, 5, 10, 12, 16, 17, 22].contains($0) }.sorted()
        if !unhandled.isEmpty { link.note("Watch file sync message, fields \(unhandled)") }
        if sync.has(12) {
            let files = GarminFiles.newFiles(sync)
            announced += files
            link.note("Watch announced \(files.count) new file(s): \(Self.describe(files))")
        }
        inbox.append(sync)
        return true
    }
}

// MARK: Requests from the watch

/// The watch's own requests to the phone (Smart services other than file
/// sync). Garmin Connect answers these; with them answered the watch can make
/// web requests through the phone, including uploads to Garmin's servers.
/// Nothing goes to Garmin from here: an upload's data is copied off the watch
/// and kept (and sent to the hub when it's a FIT file), and the watch is told
/// the server is unavailable, so it keeps its own copy.
enum WatchHTTP {
    struct Form { var name: String?; var filename: String?; var contentType: String?; var transferID: UInt64?; var size: UInt64? }

    struct Request {
        var url: String
        var method: UInt64?
        var headers: [(String, String)]
        var body: [UInt8]
        var useDataTransfer: Bool
        var forms: [Form]

        var summary: String {
            let methods = [1: "GET", 2: "PUT", 3: "POST", 4: "DELETE", 5: "PATCH", 6: "HEAD"]
            let name = method.flatMap { methods[Int($0)] } ?? "?"
            let form = forms.map { "[\($0.name ?? "-") \($0.filename ?? "-") \($0.contentType ?? "-") xfer \($0.transferID.map(String.init) ?? "-") \($0.size.map(String.init) ?? "-") B]" }.joined(separator: " ")
            return "\(name) \(url) headers \(headers.map(\.0)) body \(body.count) B\(useDataTransfer ? " via data transfer" : "") \(form)"
        }
    }

    static func string(_ bytes: [UInt8]?) -> String? { bytes.map { String(decoding: $0, as: UTF8.self) } }

    /// HttpService.RawRequest (field 5).
    static func rawRequest(_ fields: Protobuf.Fields) -> Request {
        let headers = fields.all(5).compactMap(\.bytes).compactMap(Protobuf.decode).map { (string($0.bytes(1)) ?? "", string($0.bytes(2)) ?? "") }
        let forms = fields.all(8).compactMap(\.bytes).compactMap(Protobuf.decode).map { form in
            let xfer = form.bytes(5).flatMap(Protobuf.decode)
            return Form(name: string(form.bytes(1)), filename: string(form.bytes(2)), contentType: string(form.bytes(3)),
                        transferID: xfer?.int(1), size: xfer?.int(2))
        }
        return Request(url: string(fields.bytes(1)) ?? "", method: fields.int(3), headers: headers,
                       body: fields.bytes(7) ?? fields.bytes(4) ?? [], useDataTransfer: fields.int(6) == 1, forms: forms)
    }

    /// HttpService.WebRequest (field 1), used by Connect IQ apps.
    static func webRequest(_ fields: Protobuf.Fields) -> Request {
        Request(url: string(fields.bytes(1)) ?? "", method: fields.int(2), headers: [], body: fields.bytes(4) ?? [],
                useDataTransfer: false, forms: [])
    }

    static let smartNames: [UInt64: String] = [
        1: "calendar", 2: "http", 3: "installed apps", 4: "app config", 7: "data transfer", 8: "device status",
        12: "find my watch", 13: "core", 16: "sms", 22: "explore sync", 24: "push notifications",
        27: "authentication", 39: "ecg", 42: "settings", 43: "file sync", 49: "notifications",
    ]
}

extension WatchFiles {
    /// Answers or logs one request from the watch.
    fileprivate func handleWatchRequest(_ requestID: UInt16, _ smart: Protobuf.Fields) {
        guard let link else { return }
        if let calendar = smart.bytes(1).flatMap(Protobuf.decode), let ask = calendar.bytes(1).flatMap(Protobuf.decode) {
            Task { await answerCalendar(requestID, WatchCalendar.Ask(ask)) }
            return
        }
        let services = smart.values.keys.sorted()
        let names = services.map { WatchHTTP.smartNames[$0] ?? "service \($0)" }
        let raw = Protobuf.encode(smart.values.sorted { $0.key < $1.key }.flatMap { entry in entry.value.map { (entry.key, $0) } })
        link.note("WATCH ASKS \(names.joined(separator: ", ")): \(raw.prefix(48).map { String(format: "%02x", $0) }.joined())")

        if let auth = smart.bytes(27).flatMap(Protobuf.decode), auth.has(1) {
            // OAuthRequest: the watch wants keys before it makes web requests. Give it
            // throwaway ones (as Gadgetbridge's fake OAuth does) so it goes ahead.
            func random(_ count: Int) -> [UInt8] {
                let chars = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".utf8)
                return (0..<count).map { _ in chars.randomElement()! }
            }
            let keys = Protobuf.encode([(1, .bytes(Array(UUID().uuidString.lowercased().utf8))), (2, .bytes(random(35))),
                                        (3, .bytes(Array(UUID().uuidString.lowercased().utf8))), (4, .bytes(random(35)))])
            let response = Protobuf.encode([(1, .bytes(keys)), (2, .varint(0))])
            reply(requestID, Protobuf.encode([(27, .bytes(Protobuf.encode([(2, .bytes(response))])))]))
            link.note("WATCH OAuth: gave it throwaway keys")
            return
        }

        if let transfer = smart.bytes(7).flatMap(Protobuf.decode), let ask = transfer.bytes(1).flatMap(Protobuf.decode) {
            serveTransfer(requestID, ask)
            return
        }

        if let http = smart.bytes(2).flatMap(Protobuf.decode) {
            if let raw = http.bytes(5).flatMap(Protobuf.decode) {
                let request = WatchHTTP.rawRequest(raw)
                link.note("WATCH HTTP \(request.summary)")
                if WatchWeather.handles(request.url) {
                    Task { await answerWeather(requestID, request) }
                    return
                }
                watchUploads.append((requestID, request))
                Task { await takeUploads() }
                return
            }
            if let web = http.bytes(1).flatMap(Protobuf.decode) {
                let request = WatchHTTP.webRequest(web)
                link.note("WATCH WEB \(request.summary)")
                if WatchLights.isForUs(request) {
                    Task { await answerLights(requestID, request, fields: web) }
                    return
                }
                save(request, data: request.body)
                // WebResponse: status NETWORK_REQUEST_TIMED_OUT.
                reply(requestID, Protobuf.encode([(2, .bytes(Protobuf.encode([(2, .bytes(Protobuf.encode([(1, .varint(200))])))])))]))
                return
            }
        }
    }

    private func reply(_ requestID: UInt16, _ body: [UInt8]) {
        link?.sendProtobuf(.protobufResponse, requestID: requestID, body: body)
    }

    /// Smart { http_service { rawResponse } }.
    private func rawResponse(status: UInt64, http: UInt64?, body: [UInt8]? = nil, transfer: (id: UInt32, size: Int)? = nil,
                             headers: [(String, String)] = []) -> [UInt8] {
        var fields: [(UInt64, Protobuf.Value)] = [(1, .varint(status))]
        if let http { fields.append((2, .varint(http))) }
        if let body { fields.append((3, .bytes(body))) }
        if let transfer {
            fields.append((4, .bytes(Protobuf.encode([(1, .varint(UInt64(transfer.id))), (2, .varint(UInt64(transfer.size)))]))))
        }
        for (key, value) in headers {
            fields.append((5, .bytes(Protobuf.encode([(1, .bytes(Array(key.utf8))), (2, .bytes(Array(value.utf8)))]))))
        }
        return Protobuf.encode([(2, .bytes(Protobuf.encode([(6, .bytes(Protobuf.encode(fields)))])))])
    }

    /// The watch's calendar request, answered from Google Calendar (WatchCalendar). When the
    /// calendar can't be read the reply is UNKNOWN_RESPONSE_STATUS with no events. The same
    /// answer repeated is logged once, since the watch asks every few minutes.
    private func answerCalendar(_ requestID: UInt16, _ ask: WatchCalendar.Ask) async {
        guard let answer = await WatchCalendar.answer(ask) else {
            let line = "WATCH calendar: couldn't read Google Calendar (\(ask.summary))"
            if line != lastCalendarLine {
                lastCalendarLine = line
                link?.note(line)
            }
            reply(requestID, Protobuf.encode([(1, .bytes(Protobuf.encode([(2, .bytes(Protobuf.encode([(1, .varint(0))])))])))]))
            return
        }
        reply(requestID, Protobuf.encode([(1, .bytes(answer.body))]))
        let line = "WATCH calendar: \(answer.count) events (\(ask.summary))"
        if line != lastCalendarLine {
            lastCalendarLine = line
            link?.note(line)
        }
    }

    /// The watch's weather request, answered from Open-Meteo (WatchWeather). A body the watch
    /// asked to fetch by data transfer is offered by id; otherwise it goes in the reply.
    private func answerWeather(_ requestID: UInt16, _ request: WatchHTTP.Request) async {
        guard let body = await WatchWeather.answer(request.url) else {
            link?.note("WATCH weather: nothing to answer \(request.url)")
            reply(requestID, rawResponse(status: 0, http: nil)) // UNKNOWN_STATUS, as Gadgetbridge does
            return
        }
        let json = [("Content-Type", "application/json")]
        if request.useDataTransfer {
            nextOfferID &+= 1
            let id = nextOfferID
            offered[id] = body
            if offered.count > 12, let oldest = offered.keys.min() { offered[oldest] = nil }
            reply(requestID, rawResponse(status: 100, http: 200, transfer: (id, body.count), headers: json))
        } else {
            reply(requestID, rawResponse(status: 100, http: 200, body: body, headers: json))
        }
        link?.note("WATCH weather: answered \(URLComponents(string: request.url)?.path ?? "?") (\(body.count) bytes\(request.useDataTransfer ? ", by data transfer" : ""))")
    }

    /// DataTransferService.DataDownloadRequest from the watch: a chunk of something we offered.
    private func serveTransfer(_ requestID: UInt16, _ ask: Protobuf.Fields) {
        let id = UInt32(truncatingIfNeeded: ask.int(1) ?? 0)
        let offset = Int(ask.int(2) ?? 0)
        let maxChunk = Int(ask.int(3) ?? UInt64(Int32.max))
        var fields: [(UInt64, Protobuf.Value)]
        if let data = offered[id] {
            if offset >= 0, offset < data.count {
                let chunk = Array(data[offset..<min(data.count, offset + max(1, maxChunk))])
                fields = [(1, .varint(1)), (2, .varint(UInt64(id))), (3, .varint(UInt64(offset))), (4, .bytes(chunk))]
                if offset + chunk.count >= data.count { offered[id] = nil }
            } else {
                fields = [(1, .varint(3)), (2, .varint(UInt64(id))), (3, .varint(UInt64(max(0, offset))))] // INVALID_OFFSET
            }
        } else {
            fields = [(1, .varint(2)), (2, .varint(UInt64(id))), (3, .varint(UInt64(max(0, offset))))] // INVALID_ID
        }
        reply(requestID, Protobuf.encode([(7, .bytes(Protobuf.encode([(2, .bytes(Protobuf.encode(fields)))])))]))
    }

    /// The Lights app's web requests: /state asks for the lights, /light {id, on} switches one
    /// ("all" for every light). Either way the answer is the lights as a flat map (n, at, and
    /// iN / mN / oN per light), with a just-switched light shown in its new state, since Home
    /// Assistant can take a moment to report it.
    private func answerLights(_ requestID: UInt16, _ request: WatchHTTP.Request, fields: Protobuf.Fields) async {
        guard let link else { return }
        let path = URLComponents(string: request.url)?.path ?? ""
        var switched: WatchLights.Command?
        var failed = false
        if path != "/state" {
            if let command = WatchLights.command(request, fields: fields), let api = link.api {
                do {
                    try await WatchLights.run(command, api: api)
                    switched = command
                    link.note("WATCH lights: \(command.id) \(command.on ? "on" : "off")")
                } catch {
                    failed = true
                    link.note("WATCH lights: \(command.id) failed: \(error.localizedDescription)")
                }
            } else {
                failed = true
                let body = fields.bytes(4) ?? []
                link.note("WATCH lights: couldn't read the command\(link.api == nil ? " (not signed in)" : ""): body \(body.prefix(80).map { String(format: "%02x", $0) }.joined())")
            }
        }
        var values: [String: HubValue]?
        if let api = link.api { values = await WatchSettings.lightValues(api: api) }
        if let switched, var known = values {
            for i in 0..<8 {
                guard case let .string(id)? = known["i\(i)"], !id.isEmpty, case let .int(state)? = known["o\(i)"], state >= 0 else { continue }
                if switched.id == "all" || switched.id == id { known["o\(i)"] = .int(switched.on ? 1 : 0) }
            }
            values = known
        }
        if path == "/state" {
            if case let .int(n)? = values?["n"] {
                link.note("WATCH lights: sent \(n) lights")
            } else {
                link.note("WATCH lights: sent nothing (couldn't reach the Pi)")
            }
        }
        // ConnectIQHTTPResponse (Gadgetbridge's gdi_connect_iq_http.proto): status OK (100),
        // http_status_code, http_body as Garmin JSON, inflated_size 0 (not compressed).
        let ok = values != nil && !failed
        let map = values.map { $0.sorted { $0.key < $1.key }.map { ($0.key, $0.value.garmin) } } ?? [("ok", .bool(false))]
        let body = (try? GarminJSON.encode(map)) ?? []
        reply(requestID, Protobuf.encode([(2, .bytes(Protobuf.encode([(2, .bytes(Protobuf.encode([
            (1, .varint(100)), (2, .varint(ok ? 200 : 502)), (3, .bytes(body)), (5, .varint(0)),
        ])))])))]))
    }

    /// Copies each upload's data off the watch, keeps it, then answers the
    /// request with a 503 so the watch holds on to its copy.
    private func takeUploads() async {
        guard !isTakingUploads else { return }
        isTakingUploads = true
        defer { isTakingUploads = false }
        while !watchUploads.isEmpty {
            let (requestID, request) = watchUploads.removeFirst()
            var data = request.body
            for form in request.forms {
                guard let id = form.transferID else { continue }
                do {
                    let part = try await pullTransfer(id: id, size: form.size)
                    link?.note("WATCH upload part \(form.name ?? "-"): \(part.count) bytes, FIT \(GarminFiles.isFIT(part) ? "valid" : "no")")
                    save(request, data: part, filename: form.filename)
                    if GarminFiles.isFIT(part) { keepFIT(part, from: request) }
                    data += part
                } catch {
                    link?.note("WATCH upload part \(form.name ?? "-") failed: \(error.localizedDescription)")
                }
            }
            if request.forms.isEmpty { save(request, data: data) }
            // RawResponse: the proxy worked, the "server" said 503.
            reply(requestID, Protobuf.encode([(2, .bytes(Protobuf.encode([(6, .bytes(Protobuf.encode([(1, .varint(100)), (2, .varint(503))])))])))]))
        }
    }

    /// DataTransferService: asks for the item in chunks until it's all here.
    private func pullTransfer(id: UInt64, size: UInt64?) async throws(FileError) -> [UInt8] {
        var data: [UInt8] = []
        for _ in 0..<4000 {
            nextRequestID = 0xC000 + (nextRequestID &+ 1) % 0x3000
            let requestID = nextRequestID
            pending[requestID] = []
            defer { pending[requestID] = nil; smartReplies[requestID] = nil }
            let ask = Protobuf.encode([(1, .varint(id)), (2, .varint(UInt64(data.count))), (3, .varint(3000))])
            link?.send(GarminFiles.protobufRequest(.protobufRequest, requestID: requestID, body: Protobuf.encode([(7, .bytes(Protobuf.encode([(1, .bytes(ask))])))])))
            var reply: Protobuf.Fields?
            try await wait("upload data") {
                reply = smartReplies[requestID]
                return reply != nil
            }
            guard let response = reply?.bytes(7).flatMap(Protobuf.decode)?.bytes(2).flatMap(Protobuf.decode) else {
                throw .protocolError("data transfer reply didn't decode")
            }
            guard response.int(1) == 1 else { throw .refused("data transfer status \(response.int(1) ?? 0)") }
            let payload = response.bytes(4) ?? []
            data += payload
            if payload.isEmpty || (size.map { data.count >= Int($0) } ?? false) { return data }
            if data.count > maxFileBytes { throw .tooLarge }
        }
        return data
    }

    /// Keeps the request and its data in Application Support/Fitness/watch-http for a look later.
    private func save(_ request: WatchHTTP.Request, data: [UInt8], filename: String? = nil) {
        let folder = URL.applicationSupportDirectory.appending(path: "Fitness/watch-http")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = Date.now.formatted(.iso8601).replacingOccurrences(of: ":", with: "")
        let base = "\(stamp)-\(UUID().uuidString.prefix(6))"
        try? Data("\(request.summary)\n".utf8).write(to: folder.appending(path: "\(base).txt"))
        if !data.isEmpty { try? Data(data).write(to: folder.appending(path: "\(base)-\(filename ?? "body").bin")) }
    }

    /// A FIT file the watch tried to upload goes to the hub like any file from a sync.
    private func keepFIT(_ data: [UInt8], from request: WatchHTTP.Request) {
        let id = SHA256.hash(data: Data(data)).map { String(format: "%02x", $0) }.joined().prefix(32)
        let file = GarminFiles.ListedFile(entry: [], id: String(id), kind: "watch_upload", size: data.count, date: .now, page: nil)
        guard store.saved[file.id] == nil else { return }
        do {
            try store.save(file, data: data)
            link?.note("WATCH upload kept for the hub (\(data.count) bytes)")
            if let api = link?.api, !isSyncing { Task { await sync(api: api) } }
        } catch {
            link?.note("WATCH upload not kept: \(error.localizedDescription)")
        }
    }
}

/// FIT files on the phone, until the hub has them: Application Support/Fitness,
/// excluded from backups and readable after the first unlock (for background sync).
@MainActor
final class FitStore {
    struct Saved: Codable, Equatable {
        var id: String
        var kind: String
        var size: Int
        var date: Date?
        var path: String
        var fitValid: Bool
        var savedAt: Date
        /// When the hub stored it; nil until then (and again after a newer copy replaces it).
        var uploadedAt: Date?
        /// The size the watch listed when this copy was taken, to spot a file that has grown.
        var listedSize: Int?
        /// When the watch accepted the synced flag for this file.
        var markedSyncedAt: Date?
        var parseError: String?
    }

    struct Listed: Codable {
        var id: String
        var kind: String
        var size: Int
        var date: Date?
    }

    private(set) var saved: [String: Saved] = [:]
    private(set) var listing: [Listed] = []
    private let root: URL

    init() {
        root = URL.applicationSupportDirectory.appending(path: "Fitness", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var url = root
        try? url.setResourceValues(values)
        saved = load("saved.json") ?? [:]
        listing = load("listing.json") ?? []
        rereadForLocalHub()
    }

    /// Fitness data moved from the hub into the phone's own database (LocalFitness).
    /// Once, every file still on the phone is marked unsent, so the next sync reads it
    /// into that database and the history comes back without the server.
    private func rereadForLocalHub() {
        let key = "fitness.localReread.v1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        for (id, item) in saved where FileManager.default.fileExists(atPath: url(item).path) {
            saved[id]?.uploadedAt = nil
        }
        write(saved, to: "saved.json")
        UserDefaults.standard.set(true, forKey: key)
    }

    func has(_ file: GarminFiles.ListedFile) -> Bool { saved[file.id] != nil }

    /// Kinds the watch keeps writing to through the day: today's all-day
    /// monitoring file is listed before midnight and grows on every flush.
    static let growingKinds: Set<String> = ["monitor", "monitor_a", "monitor_daily"]

    /// New files, and any day file that has changed since the copy we have:
    /// a different listed size, or (when the watch lists an open file without
    /// a size) a copy over 15 minutes old from the last two days. Older files
    /// are never pulled twice, so history isn't downloaded again.
    func needsDownload(_ file: GarminFiles.ListedFile) -> Bool {
        guard let copy = saved[file.id] else { return true }
        guard Self.growingKinds.contains(file.kind) else { return false }
        let recent = (file.date ?? copy.date).map { Date.now.timeIntervalSince($0) < 2 * 86400 } ?? true
        guard recent else { return false }
        if file.size > 0, let listed = copy.listedSize { return file.size != listed }
        return Date.now.timeIntervalSince(copy.savedAt) > 15 * 60
    }

    func url(_ item: Saved) -> URL { root.appending(path: item.path) }

    func save(_ file: GarminFiles.ListedFile, data: [UInt8]) throws(FileError) {
        let path = "fit/\(file.kind)/\(file.id).fit"
        let url = root.appending(path: path)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(data).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            throw .protocolError("couldn't save the file on the phone")
        }
        saved[file.id] = Saved(id: file.id, kind: file.kind, size: data.count, date: file.date, path: path,
                               fitValid: GarminFiles.isFIT(data), savedAt: .now, listedSize: file.size)
        write(saved, to: "saved.json")
    }

    func markFailed(_ id: String, error: String) {
        saved[id]?.parseError = "not accepted: \(error)"
        write(saved, to: "saved.json")
    }

    func markSyncedOnWatch(_ id: String) {
        saved[id]?.markedSyncedAt = .now
        write(saved, to: "saved.json")
    }

    /// Once a file is read into the database the raw copy isn't kept; the record stays, so
    /// the file isn't downloaded again. One that couldn't be read is kept to look at.
    func markUploaded(_ id: String, parseError: String?) {
        saved[id]?.uploadedAt = .now
        saved[id]?.parseError = parseError
        if parseError == nil, let item = saved[id] {
            try? FileManager.default.removeItem(at: url(item))
        }
        write(saved, to: "saved.json")
    }

    var pendingUpload: Int { saved.values.filter { $0.uploadedAt == nil }.count }

    func saveListing(_ files: [GarminFiles.ListedFile]) {
        listing = files.map { Listed(id: $0.id, kind: $0.kind, size: $0.size, date: $0.date) }
        write(listing, to: "listing.json")
    }

    private func load<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: root.appending(path: name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write(_ value: some Encodable, to name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: root.appending(path: name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

#if DEBUG
extension WatchFiles {
    /// The film's last sync: 12 minutes ago, so opening the page doesn't start one by itself.
    func demoLastSync() {
        lastSync = Summary(listed: 6, byKind: ["activity": 1, "sleep": 1, "monitor": 4], downloaded: 6, uploaded: 6,
                           failed: nil, finishedAt: .now.addingTimeInterval(-12 * 60))
    }

    /// A scripted 2.6 s sync: the ring sweeps the watch face, then "Synced just now".
    fileprivate func demoSync() async {
        guard !isSyncing else { return }
        isSyncing = true
        let steps = 52
        for i in 0...steps {
            let p = Double(i) / Double(steps)
            // Ease out: quick at first, settling into the end.
            fraction = max(0.02, 1 - pow(1 - p, 2.2))
            progress = p < 0.5 ? "Reading the watch…" : "Sending to the hub…"
            try? await Task.sleep(for: .milliseconds(50))
        }
        isSyncing = false
        progress = nil
        fraction = nil
        lastSync = Summary(listed: 3, byKind: ["activity": 1, "monitor": 2], downloaded: 3, uploaded: 3, failed: nil, finishedAt: .now)
    }
}
#endif
