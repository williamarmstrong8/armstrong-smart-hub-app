import CryptoKit
import Foundation

/// The database half of iCloud sync (LocalSync is the CloudKit half). No CloudKit here, so it
/// can be tested on its own.
///
/// - Temp triggers note every insert, update and delete on a synced table in `sync_changes`
///   (table, primary key as a JSON array, deleted or not, when). The app's code doesn't change.
/// - Each row is one CloudKit record, named from its table and primary key, carrying the whole
///   row as JSON. Rows from the other device are written back with `LocalDB.applyingRemote`,
///   which the triggers ignore.
/// - The newer change wins: a row changed here after the incoming version stays, and is sent.
nonisolated enum LocalSyncStore {
    /// Tables that stay on each device: secrets and settings, the bank-sync log, raw-file
    /// bookkeeping, which devices Home shows, the voice log (its ids are per device), and the
    /// by-the-minute watch readings (too many rows; daily totals sync).
    static let localOnly: Set<String> = [
        "app_settings", "settings", "sync_runs", "fitness_files", "home_visible", "voice_log",
        "fitness_heart_rate", "fitness_vitals", "fitness_watch_metrics",
        "sync_changes", "sync_records",
    ]

    /// Tables with a second unique rule on a text column (any case), besides the primary key: the
    /// same food or memory made on both devices under different ids.
    static let uniqueText: [String: String] = ["diet_foods": "name", "voice_memories": "text"]

    struct Table: Sendable {
        let name: String
        let columns: [String]
        let primaryKey: [String]
        /// The column that best says when a row last changed, for the first upload.
        let changedColumn: String?
    }

    /// The synced tables and their columns, read from the database.
    static func tables(_ db: LocalDB) -> [Table] {
        let names = db.query("select name from sqlite_master where type = 'table' and name not like 'sqlite_%' order by name")
            .compactMap { $0["name"] as? String }
            .filter { !localOnly.contains($0) }
        return names.compactMap { name in
            let info = db.query("pragma table_info(\(quote(name)))")
            let columns = info.compactMap { $0["name"] as? String }
            let pk = info.filter { ($0["pk"] as? Int ?? 0) > 0 }
                .sorted { ($0["pk"] as? Int ?? 0) < ($1["pk"] as? Int ?? 0) }
                .compactMap { $0["name"] as? String }
            // Rowid-only tables have no key both devices agree on.
            guard !pk.isEmpty else { return nil }
            let changed = ["updated_at", "logged_at", "created_at", "imported_at", "added_at", "received_at"].first(where: columns.contains)
            return Table(name: name, columns: columns, primaryKey: pk, changedColumn: changed)
        }
    }

    nonisolated(unsafe) private static var cache: [String: Table] = [:]
    private static let cacheLock = NSLock()

    static func table(_ name: String, _ db: LocalDB) -> Table? {
        if let t = cacheLock.withLock({ cache[name] }) { return t }
        let all = tables(db)
        cacheLock.withLock { for t in all { cache[t.name] = t } }
        return cacheLock.withLock { cache[name] }
    }

    static func quote(_ identifier: String) -> String { "\"\(identifier.replacingOccurrences(of: "\"", with: "\"\""))\"" }

    private static let now = "strftime('%Y-%m-%dT%H:%M:%fZ', 'now')"

    // MARK: Triggers

    /// Temp triggers live only as long as this connection, so they're made on every open and
    /// always match the current tables.
    static func installTriggers(_ db: LocalDB) {
        db.exec("create temp table if not exists sync_applying (x)")
        for t in tables(db) {
            let q = quote(t.name)
            let key = { (row: String) in "json_array(\(t.primaryKey.map { "\(row).\(quote($0))" }.joined(separator: ", ")))" }
            let lit = "'\(t.name.replacingOccurrences(of: "'", with: "''"))'"
            let skip = "when not exists (select 1 from temp.sync_applying)"
            let upsert = "on conflict (tbl, pk) do update set deleted = excluded.deleted, at = excluded.at, queued = 0"
            db.exec("""
            create temp trigger if not exists "sync_i_\(t.name)" after insert on main.\(q) \(skip) begin
              insert into main.sync_changes (tbl, pk, deleted, at) values (\(lit), \(key("new")), 0, \(now)) \(upsert);
            end;
            create temp trigger if not exists "sync_u_\(t.name)" after update on main.\(q) \(skip) begin
              insert into main.sync_changes (tbl, pk, deleted, at) values (\(lit), \(key("new")), 0, \(now)) \(upsert);
              insert into main.sync_changes (tbl, pk, deleted, at) select \(lit), \(key("old")), 1, \(now)
                where \(key("old")) <> \(key("new")) \(upsert);
            end;
            create temp trigger if not exists "sync_d_\(t.name)" after delete on main.\(q) \(skip) begin
              insert into main.sync_changes (tbl, pk, deleted, at) values (\(lit), \(key("old")), 1, \(now)) \(upsert);
            end;
            """)
        }
    }

    /// Notes every existing row as changed, once per device, so the first sync uploads them.
    /// Their time is the row's own (updated_at and the like), or 1970, so a real edit on the
    /// other device always wins over a first upload.
    static func seed(_ db: LocalDB) {
        db.transaction {
            for t in tables(db) {
                let key = "json_array(\(t.primaryKey.map(quote).joined(separator: ", ")))"
                let at = t.changedColumn.map { "coalesce(\(quote($0)), '1970-01-01T00:00:00.000Z')" } ?? "'1970-01-01T00:00:00.000Z'"
                db.run("""
                insert into sync_changes (tbl, pk, deleted, at) select ?, \(key), 0, \(at) from \(quote(t.name)) where true
                  on conflict (tbl, pk) do nothing
                """, [t.name])
            }
        }
    }

    // MARK: Records

    /// A record's name: the table, then a hash of the key (names must be short ASCII).
    static func recordName(table: String, pk: String) -> String {
        let digest = SHA256.hash(data: Data("\(table)\u{1F}\(pk)".utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(table).\(digest)"
    }

    struct Change: Sendable {
        let table: String
        let pk: String
        let deleted: Bool
        let at: String
        var name: String { recordName(table: table, pk: pk) }
    }

    /// Changes not yet handed to the sync engine; marks them handed over.
    static func takeUnqueued(_ db: LocalDB, limit: Int = 2000) -> [Change] {
        db.transaction {
            let rows = db.query("select tbl, pk, deleted, at from sync_changes where queued = 0 limit ?", [limit])
            let changes = rows.compactMap { r -> Change? in
                guard let t = r["tbl"] as? String, let pk = r["pk"] as? String, let at = r["at"] as? String else { return nil }
                return Change(table: t, pk: pk, deleted: (r["deleted"] as? Int ?? 0) != 0, at: at)
            }
            for c in changes {
                db.run("update sync_changes set queued = 1 where tbl = ? and pk = ?", [c.table, c.pk])
                remember(db, name: c.name, table: c.table, pk: c.pk)
            }
            return changes
        }
    }

    /// Everything still waiting, handed over or not (for Settings).
    static func pendingCount(_ db: LocalDB) -> Int {
        db.one("select count(*) as n from sync_changes")?["n"] as? Int ?? 0
    }

    /// The change waiting for a record, by its name.
    static func change(named name: String, _ db: LocalDB) -> Change? {
        guard let r = db.one("select tbl, pk from sync_records where name = ?", [name]),
              let t = r["tbl"] as? String, let pk = r["pk"] as? String,
              let c = db.one("select deleted, at from sync_changes where tbl = ? and pk = ?", [t, pk]),
              let at = c["at"] as? String else { return nil }
        return Change(table: t, pk: pk, deleted: (c["deleted"] as? Int ?? 0) != 0, at: at)
    }

    static func remember(_ db: LocalDB, name: String, table: String, pk: String, system: Data? = nil) {
        if let system {
            db.run("insert into sync_records (name, tbl, pk, system) values (?, ?, ?, ?) on conflict (name) do update set system = excluded.system", [name, table, pk, system])
        } else {
            db.run("insert into sync_records (name, tbl, pk) values (?, ?, ?) on conflict (name) do nothing", [name, table, pk])
        }
    }

    static func systemFields(named name: String, _ db: LocalDB) -> Data? {
        db.one("select system from sync_records where name = ?", [name])?["system"] as? Data
    }

    static func setSystemFields(named name: String, _ data: Data?, _ db: LocalDB) {
        db.run("update sync_records set system = ? where name = ?", [data, name])
    }

    /// Where a record's row is, from its name (for deletions, which carry only the name).
    static func location(named name: String, _ db: LocalDB) -> (table: String, pk: String)? {
        guard let r = db.one("select tbl, pk from sync_records where name = ?", [name]),
              let t = r["tbl"] as? String, let pk = r["pk"] as? String else { return nil }
        return (t, pk)
    }

    /// The row as JSON text, for sending. Nil when it's gone (or its table no longer syncs).
    static func rowJSON(table: String, pk: String, _ db: LocalDB) -> String? {
        guard let t = Self.table(table, db), let keys = keyValues(pk, t) else { return nil }
        let wh = t.primaryKey.map { "\(quote($0)) = ?" }.joined(separator: " and ")
        guard let row = db.one("select * from \(quote(t.name)) where \(wh)", keys) else { return nil }
        var out: [String: Any] = [:]
        for (k, v) in row {
            if let d = v as? Data { out[k] = ["$b64": d.base64EncodedString()] } else { out[k] = v }
        }
        return (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The key's values, in primary-key order, typed for binding.
    static func keyValues(_ pk: String, _ t: Table) -> [Any?]? {
        guard let array = (try? JSONSerialization.jsonObject(with: Data(pk.utf8))) as? [Any], array.count == t.primaryKey.count else { return nil }
        return array.map(bindable)
    }

    /// JSON values as SQLite wants them: whole numbers as Int, base64 blobs as Data.
    static func bindable(_ v: Any) -> Any? {
        switch v {
        case is NSNull: return nil
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? 1 : 0 }
            return CFNumberIsFloatType(n) ? n.doubleValue : n.intValue
        case let d as [String: Any]:
            if let b = d["$b64"] as? String, let data = Data(base64Encoded: b) { return data }
            return LocalDB.json(d)
        default: return v
        }
    }

    // MARK: Results

    /// A save reached iCloud: forget the change, unless the row changed again since.
    static func sent(_ change: Change, system: Data?, _ db: LocalDB) {
        db.transaction {
            db.run("delete from sync_changes where tbl = ? and pk = ? and at = ? and deleted = ?", [change.table, change.pk, change.at, change.deleted ? 1 : 0])
            if change.deleted {
                db.run("delete from sync_records where name = ?", [change.name])
            } else {
                remember(db, name: change.name, table: change.table, pk: change.pk, system: system)
            }
        }
    }

    enum Applied: Equatable { case applied, keptLocal, unknownTable }

    /// A row from the other device. Kept out when this device changed it later.
    @discardableResult
    static func applyRemote(table: String, pk: String, rowJSON: String, at: String, system: Data?, _ db: LocalDB) -> Applied {
        let name = recordName(table: table, pk: pk)
        return db.applyingRemote {
            remember(db, name: name, table: table, pk: pk, system: system)
            if let system { setSystemFields(named: name, system, db) }
            if let local = db.one("select at from sync_changes where tbl = ? and pk = ?", [table, pk])?["at"] as? String, local > at {
                // Ours is newer: it goes out again with the server's latest fields.
                db.run("update sync_changes set queued = 0 where tbl = ? and pk = ?", [table, pk])
                return .keptLocal
            }
            guard let t = Self.table(table, db),
                  let row = (try? JSONSerialization.jsonObject(with: Data(rowJSON.utf8))) as? [String: Any] else { return .unknownTable }
            // Only columns this version of the app has.
            let cols = t.columns.filter { row[$0] != nil }
            guard !cols.isEmpty else { return .unknownTable }
            let values = cols.map { bindable(row[$0]!) }
            // The same food or memory under two ids: both devices keep the lower id, and the other
            // one's deletion goes out, so they end up the same.
            if let col = uniqueText[table], let text = row[col] as? String {
                let key = "json_array(\(t.primaryKey.map(quote).joined(separator: ", ")))"
                let clashes = db.query("select \(key) as pk from \(quote(t.name)) where lower(\(quote(col))) = lower(?) and \(key) <> ?", [text, pk])
                    .compactMap { $0["pk"] as? String }
                if let ours = clashes.min(), ours < pk {
                    db.run("insert into sync_changes (tbl, pk, deleted, at) values (?, ?, 1, \(now)) on conflict (tbl, pk) do update set deleted = 1, at = excluded.at, queued = 0", [table, pk])
                    return .keptLocal
                }
                for theirs in clashes {
                    if let keys = keyValues(theirs, t) {
                        db.run("delete from \(quote(t.name)) where \(t.primaryKey.map { "\(quote($0)) = ?" }.joined(separator: " and "))", keys)
                    }
                    db.run("insert into sync_changes (tbl, pk, deleted, at) values (?, ?, 1, \(now)) on conflict (tbl, pk) do update set deleted = 1, at = excluded.at, queued = 0", [table, theirs])
                    remember(db, name: recordName(table: table, pk: theirs), table: table, pk: theirs)
                }
            }
            let others = cols.filter { !t.primaryKey.contains($0) }
            let update = others.isEmpty ? "do nothing" : "do update set " + others.map { "\(quote($0)) = excluded.\(quote($0))" }.joined(separator: ", ")
            let list = cols.map(quote).joined(separator: ", ")
            let marks = Array(repeating: "?", count: cols.count).joined(separator: ", ")
            let upsert = "insert into \(quote(t.name)) (\(list)) values (\(marks)) on conflict (\(t.primaryKey.map(quote).joined(separator: ", "))) \(update)"
            if !db.attempt(upsert, values) {
                // Some other unique rule: the incoming row replaces what it clashes with.
                db.attempt("insert or replace into \(quote(t.name)) (\(list)) values (\(marks))", values)
            }
            db.run("delete from sync_changes where tbl = ? and pk = ?", [table, pk])
            return .applied
        }
    }

    /// A row deleted on the other device. Kept when this device changed it later.
    @discardableResult
    static func applyRemoteDeletion(named name: String, _ db: LocalDB) -> Applied {
        guard let (table, pk) = location(named: name, db) else { return .unknownTable }
        return db.applyingRemote {
            if let local = db.one("select at, deleted from sync_changes where tbl = ? and pk = ?", [table, pk]), (local["deleted"] as? Int ?? 0) == 0 {
                // Edited here and not sent yet: it comes back as a new record.
                db.run("update sync_changes set queued = 0 where tbl = ? and pk = ?", [table, pk])
                setSystemFields(named: name, nil, db)
                return .keptLocal
            }
            if let t = Self.table(table, db), let keys = keyValues(pk, t) {
                db.run("delete from \(quote(t.name)) where \(t.primaryKey.map { "\(quote($0)) = ?" }.joined(separator: " and "))", keys)
            }
            db.run("delete from sync_changes where tbl = ? and pk = ?", [table, pk])
            db.run("delete from sync_records where name = ?", [name])
            return .applied
        }
    }

    /// iCloud lost everything (zone deleted, or another account): send it all again.
    static func resendEverything(_ db: LocalDB) {
        db.run("update sync_records set system = null")
        db.run("update sync_changes set queued = 0")
        seed(db)
    }
}
