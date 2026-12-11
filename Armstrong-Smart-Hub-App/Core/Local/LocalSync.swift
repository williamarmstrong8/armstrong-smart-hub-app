import CloudKit
import Foundation
import Observation

/// Keeps the phone's and the wall's databases the same through iCloud (CloudKit, the private
/// database of the Apple ID both are signed in to), so Jarvis on the wall sees the phone's money,
/// habits, to-dos, drinks, diet, workouts and check-ins, and a habit ticked on the wall shows on
/// the phone.
///
/// CKSyncEngine does the scheduling, batching, retries and push notifications. Each row is one
/// `Row` record in the "Hub" zone; the row itself travels in an encrypted field, so it's end-to-end
/// encrypted (only these devices can read it). LocalSyncStore does the database side.
///
/// How fast: a change made while the app is open is sent within a few seconds; the other device
/// hears about it by push and fetches it right away when it's open (the wall always is).
@MainActor
@Observable
final class LocalSync {
    static let shared = LocalSync()

    static let containerID = "iCloud.com.paularmstrong.ArmstrongSmartHubApp"
    private static let zoneID = CKRecordZone.ID(zoneName: "Hub")
    private static let recordType = "Row"
    /// Rows bigger than this (an activity's GPS route) go as a file instead of a field.
    private static let inlineLimit = 700_000
    private static let stateURL = URL.applicationSupportDirectory.appending(path: "LocalSync/engine-state.json")
    private static let seededKey = "localSync.seeded.v1"

    enum Status: Equatable {
        case off(String)
        case syncing
        case upToDate(Date)
        case failed(String)
    }

    private(set) var status: Status = .off("Starting")
    private(set) var pending = 0

    private var engine: CKSyncEngine?
    private var delegate: Delegate?
    private var pump: Task<Void, Never>?
    private var db: LocalDB { .shared }

    /// Starts syncing, once per launch. Off in demo mode (made-up data stays put).
    func start() {
        guard engine == nil, !Demo.isOn else { return }
        Task { await begin() }
    }

    private func begin() async {
        let container = CKContainer(identifier: Self.containerID)
        do {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount: status = .off("Sign in to iCloud on this device to sync."); return
            case .restricted: status = .off("iCloud is restricted on this device."); return
            default: status = .off("iCloud isn't available right now."); return
            }
        } catch {
            status = .failed(error.localizedDescription)
            return
        }

        let state = (try? Data(contentsOf: Self.stateURL)).flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        let delegate = Delegate(owner: self)
        var config = CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: state, delegate: delegate)
        config.automaticallySync = true
        let engine = CKSyncEngine(config)
        self.delegate = delegate
        self.engine = engine
        status = .syncing

        if state == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        }
        let db = db
        if !UserDefaults.standard.bool(forKey: Self.seededKey) {
            await Task.detached { LocalSyncStore.seed(db) }.value
            UserDefaults.standard.set(true, forKey: Self.seededKey)
        }

        // Local writes land in sync_changes from any process; hand new ones to the engine every
        // couple of seconds (a cheap indexed read when nothing changed).
        pump = Task { [weak self] in
            while !Task.isCancelled {
                await self?.queueLocalChanges()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Fetches and sends now (pull to refresh, Settings' Sync now, the app coming to the front).
    func syncNow() async {
        guard let engine else { return start() }
        await queueLocalChanges()
        status = .syncing
        do {
            try await engine.fetchChanges()
            try await engine.sendChanges()
            finished()
        } catch {
            status = .failed(Self.describe(error))
        }
    }

    private func queueLocalChanges() async {
        guard let engine else { return }
        let db = db
        let (changes, count) = await Task.detached { (LocalSyncStore.takeUnqueued(db), LocalSyncStore.pendingCount(db)) }.value
        pending = count
        guard !changes.isEmpty else { return }
        engine.state.add(pendingRecordZoneChanges: changes.map {
            let id = CKRecord.ID(recordName: $0.name, zoneID: Self.zoneID)
            return $0.deleted ? .deleteRecord(id) : .saveRecord(id)
        })
    }

    private func finished() {
        pending = LocalSyncStore.pendingCount(db)
        status = .upToDate(.now)
    }

    private static func describe(_ error: Error) -> String {
        guard let ck = error as? CKError else { return error.localizedDescription }
        switch ck.code {
        case .notAuthenticated: return "Sign in to iCloud on this device to sync."
        case .quotaExceeded: return "iCloud storage is full."
        case .networkUnavailable, .networkFailure: return "Offline; it'll sync when it's back."
        default: return ck.localizedDescription
        }
    }

    // MARK: Engine events (called by Delegate)

    fileprivate func handle(_ event: CKSyncEngine.Event, engine: CKSyncEngine) async {
        let db = db
        switch event {
        case .stateUpdate(let e):
            try? FileManager.default.createDirectory(at: Self.stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(e.stateSerialization).write(to: Self.stateURL, options: .atomic)

        case .accountChange(let e):
            switch e.changeType {
            case .signIn:
                await Task.detached { LocalSyncStore.resendEverything(db) }.value
            case .signOut:
                try? FileManager.default.removeItem(at: Self.stateURL)
                await Task.detached { LocalSyncStore.resendEverything(db) }.value
                status = .off("Signed out of iCloud.")
            case .switchAccounts:
                // Another Apple ID's iCloud isn't this one's: start over with it.
                try? FileManager.default.removeItem(at: Self.stateURL)
                await Task.detached { LocalSyncStore.resendEverything(db) }.value
                status = .off("Switched iCloud accounts.")
            @unknown default: break
            }

        case .fetchedDatabaseChanges(let e):
            if e.deletions.contains(where: { $0.zoneID == Self.zoneID }) {
                // The zone was deleted (iCloud data reset): make it again and send everything.
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                await Task.detached { LocalSyncStore.resendEverything(db) }.value
            }

        case .fetchedRecordZoneChanges(let e):
            let modifications = e.modifications.map(\.record)
            let deletions = e.deletions.map(\.recordID.recordName)
            await Task.detached {
                for record in modifications { Self.apply(record, db) }
                for name in deletions { LocalSyncStore.applyRemoteDeletion(named: name, db) }
            }.value
            if !modifications.isEmpty || !deletions.isEmpty {
                NotificationCenter.default.post(name: .localSyncChanged, object: nil)
            }

        case .sentRecordZoneChanges(let e):
            await Task.detached {
                for record in e.savedRecords {
                    let name = record.recordID.recordName
                    // Only the version that went up counts as sent; a newer edit stays queued.
                    if let change = LocalSyncStore.change(named: name, db), change.at == record["changedAt"] as? String {
                        LocalSyncStore.sent(change, system: Self.systemFields(record), db)
                    } else {
                        LocalSyncStore.setSystemFields(named: name, Self.systemFields(record), db)
                    }
                }
                for id in e.deletedRecordIDs {
                    if let change = LocalSyncStore.change(named: id.recordName, db), change.deleted { LocalSyncStore.sent(change, system: nil, db) }
                }
            }.value
            var retry: [CKSyncEngine.PendingRecordZoneChange] = []
            for failure in e.failedRecordSaves {
                let id = failure.record.recordID
                switch failure.error.code {
                case .serverRecordChanged:
                    // Both changed it: the newer wins (applyRemote keeps ours when it is).
                    if let server = failure.error.serverRecord {
                        let kept = await Task.detached { Self.apply(server, db) }.value
                        if kept == .keptLocal { retry.append(.saveRecord(id)) }
                    }
                case .zoneNotFound:
                    engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                    retry.append(.saveRecord(id))
                case .unknownItem:
                    // Gone from iCloud: send it as new.
                    await Task.detached { LocalSyncStore.setSystemFields(named: id.recordName, nil, db) }.value
                    retry.append(.saveRecord(id))
                case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .notAuthenticated, .operationCancelled, .requestRateLimited:
                    break // The engine retries these itself.
                default:
                    status = .failed(Self.describe(failure.error))
                }
            }
            if !retry.isEmpty { engine.state.add(pendingRecordZoneChanges: retry) }
            pending = LocalSyncStore.pendingCount(db)

        case .didFetchChanges, .didSendChanges:
            if case .failed = status {} else { finished() }

        case .willFetchChanges, .willSendChanges:
            status = .syncing

        default:
            break
        }
    }

    /// The record for a pending save, built from the row as it is now. Nil drops the save (the
    /// row is gone, and its deletion is queued on its own).
    fileprivate func record(for id: CKRecord.ID) async -> CKRecord? {
        let db = db
        return await Task.detached { () -> CKRecord? in
            guard let change = LocalSyncStore.change(named: id.recordName, db), !change.deleted,
                  let json = LocalSyncStore.rowJSON(table: change.table, pk: change.pk, db) else { return nil }
            let record = LocalSyncStore.systemFields(named: id.recordName, db).flatMap(Self.record(fromSystemFields:))
                ?? CKRecord(recordType: Self.recordType, recordID: id)
            record["table"] = change.table
            record["key"] = change.pk
            record["changedAt"] = change.at
            if json.utf8.count > Self.inlineLimit {
                let url = FileManager.default.temporaryDirectory.appending(path: "sync-\(id.recordName).json")
                try? Data(json.utf8).write(to: url)
                record.encryptedValues["row"] = nil
                record["rowFile"] = CKAsset(fileURL: url)
            } else {
                record.encryptedValues["row"] = json
                record["rowFile"] = nil
            }
            return record
        }.value
    }

    nonisolated private static func apply(_ record: CKRecord, _ db: LocalDB) -> LocalSyncStore.Applied {
        guard let table = record["table"] as? String, let key = record["key"] as? String,
              let at = record["changedAt"] as? String else { return .unknownTable }
        let json = (record.encryptedValues["row"] as? String)
            ?? (record["rowFile"] as? CKAsset)?.fileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        guard let json else { return .unknownTable }
        return LocalSyncStore.applyRemote(table: table, pk: key, rowJSON: json, at: at, system: systemFields(record), db)
    }

    nonisolated private static func systemFields(_ record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    nonisolated private static func record(fromSystemFields data: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }
}

extension Notification.Name {
    /// Rows from the other device were written; screens showing them can reload.
    static let localSyncChanged = Notification.Name("localSyncChanged")
}

/// CKSyncEngine's delegate. Kept apart so the engine can hold it without holding the main actor.
private final class Delegate: CKSyncEngineDelegate, @unchecked Sendable {
    weak var owner: LocalSync?
    init(owner: LocalSync) { self.owner = owner }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        await owner?.handle(event, engine: syncEngine)
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty, let owner else { return nil }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            await owner.record(for: id)
        }
    }
}
