// Run: ./scripts/check-local-sync.sh
// Two databases stand in for the phone and the wall; records move between them the way
// LocalSync carries them (row JSON, key, changedAt), without CloudKit.
import Foundation

var failures = 0
func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if ok { print("ok   \(what)") } else { failures += 1; print("FAIL \(what) (line \(line))") }
}

func fresh(_ name: String) -> LocalDB {
    let url = FileManager.default.temporaryDirectory.appending(path: "sync-check-\(name)-\(UUID().uuidString).sqlite")
    return LocalDB(url: url)
}

/// Sends every queued change from one device to the other, as LocalSync would.
@discardableResult
func carry(_ from: LocalDB, _ to: LocalDB) -> [LocalSyncStore.Applied] {
    var results: [LocalSyncStore.Applied] = []
    for c in LocalSyncStore.takeUnqueued(from) {
        if c.deleted {
            // The receiving device knows the record only if it has seen it.
            LocalSyncStore.remember(to, name: c.name, table: c.table, pk: c.pk)
            results.append(LocalSyncStore.applyRemoteDeletion(named: c.name, to))
        } else if let json = LocalSyncStore.rowJSON(table: c.table, pk: c.pk, from) {
            results.append(LocalSyncStore.applyRemote(table: c.table, pk: c.pk, rowJSON: json, at: c.at, system: nil, to))
        }
        LocalSyncStore.sent(c, system: nil, from)
    }
    return results
}

let phone = fresh("phone"), wall = fresh("wall")
let now = LocalDB.iso(Date())

// A to-do made on the phone reaches the wall, and isn't sent back.
phone.run("insert into todos (id, text, created_at) values ('t1', 'Buy milk', ?)", [now])
check(LocalSyncStore.pendingCount(phone) == 1, "a local insert is noted")
carry(phone, wall)
check(wall.one("select text from todos where id = 't1'")?["text"] as? String == "Buy milk", "the to-do reaches the wall")
check(LocalSyncStore.pendingCount(wall) == 0, "a row from the other device isn't queued to go back")
check(LocalSyncStore.pendingCount(phone) == 0, "a sent change is forgotten")

// Ticked on the wall, it shows on the phone.
wall.run("update todos set done = 1 where id = 't1'")
carry(wall, phone)
check(phone.one("select done from todos where id = 't1'")?["done"] as? Int == 1, "an update comes back")

// Both change it: the later one wins on both.
phone.run("update todos set text = 'Buy oat milk' where id = 't1'")
Thread.sleep(forTimeInterval: 0.01)
wall.run("update todos set text = 'Buy almond milk' where id = 't1'")
let fromPhone = LocalSyncStore.takeUnqueued(phone)
let fromWall = LocalSyncStore.takeUnqueued(wall)
// The phone's older edit arrives at the wall: the wall keeps its own.
let r1 = LocalSyncStore.applyRemote(table: "todos", pk: fromPhone[0].pk, rowJSON: LocalSyncStore.rowJSON(table: "todos", pk: fromPhone[0].pk, phone)!, at: fromPhone[0].at, system: nil, wall)
check(r1 == .keptLocal, "an older incoming edit loses")
let r2 = LocalSyncStore.applyRemote(table: "todos", pk: fromWall[0].pk, rowJSON: LocalSyncStore.rowJSON(table: "todos", pk: fromWall[0].pk, wall)!, at: fromWall[0].at, system: nil, phone)
check(r2 == .applied, "a newer incoming edit wins")
check(phone.one("select text from todos where id = 't1'")?["text"] as? String == "Buy almond milk", "both end on the later edit")
LocalSyncStore.sent(fromWall[0], system: nil, wall)

// Children before parents (a habit's completions can arrive first), then a deletion.
phone.run("insert into habits (id, name, color, created_at) values ('h1', 'Stretch', 'blue', ?)", [now])
phone.run("insert into habit_completions (habit_id, date) values ('h1', '2026-12-10')")
let both = LocalSyncStore.takeUnqueued(phone).sorted { $0.table > $1.table } // habit_completions first
for c in both {
    LocalSyncStore.applyRemote(table: c.table, pk: c.pk, rowJSON: LocalSyncStore.rowJSON(table: c.table, pk: c.pk, phone)!, at: c.at, system: nil, wall)
    LocalSyncStore.sent(c, system: nil, phone)
}
check(wall.one("select count(*) as n from habit_completions where habit_id = 'h1'")?["n"] as? Int == 1, "a completion that arrives before its habit is kept")
check(wall.one("select name from habits where id = 'h1'")?["name"] as? String == "Stretch", "then the habit lands")
check(wall.one("pragma foreign_keys")?["foreign_keys"] as? Int == 1, "foreign keys are back on after applying")

phone.run("delete from habits where id = 'h1'") // cascades to its completions
let deletions = carry(phone, wall)
check(deletions.allSatisfy { $0 == .applied } && deletions.count == 2, "a deletion and its cascade both travel")
check(wall.one("select count(*) as n from habits where id = 'h1'")?["n"] as? Int == 0, "the habit is gone on the wall")
check(wall.one("select count(*) as n from habit_completions where habit_id = 'h1'")?["n"] as? Int == 0, "and its completions")

// A deletion doesn't remove a row edited here since.
wall.run("insert into todos (id, text, created_at) values ('t2', 'Call mum', ?)", [now])
carry(wall, phone)
phone.run("delete from todos where id = 't2'")
wall.run("update todos set text = 'Call mum back' where id = 't2'")
let del = LocalSyncStore.takeUnqueued(phone)
LocalSyncStore.remember(wall, name: del[0].name, table: del[0].table, pk: del[0].pk)
check(LocalSyncStore.applyRemoteDeletion(named: del[0].name, wall) == .keptLocal, "an unsent local edit survives a remote deletion")
check(wall.one("select text from todos where id = 't2'")?["text"] as? String == "Call mum back", "the edited row is still there")

// The same food made on both devices under different ids: both settle on the lower id.
phone.run("insert into diet_foods (id, name, created_at) values ('f-b', 'Oats', ?)", [now])
wall.run("insert into diet_foods (id, name, created_at) values ('f-a', 'oats', ?)", [now])
let phoneFood = LocalSyncStore.takeUnqueued(phone), wallFood = LocalSyncStore.takeUnqueued(wall)
let toWall = LocalSyncStore.applyRemote(table: "diet_foods", pk: phoneFood[0].pk, rowJSON: LocalSyncStore.rowJSON(table: "diet_foods", pk: phoneFood[0].pk, phone)!, at: phoneFood[0].at, system: nil, wall)
let toPhone = LocalSyncStore.applyRemote(table: "diet_foods", pk: wallFood[0].pk, rowJSON: LocalSyncStore.rowJSON(table: "diet_foods", pk: wallFood[0].pk, wall)!, at: wallFood[0].at, system: nil, phone)
LocalSyncStore.sent(phoneFood[0], system: nil, phone); LocalSyncStore.sent(wallFood[0], system: nil, wall)
check(toWall == .keptLocal && toPhone == .applied, "the lower id wins the clash on both devices")
check(wall.one("select group_concat(id) as ids from diet_foods where lower(name) = 'oats'")?["ids"] as? String == "f-a", "the wall keeps f-a")
check(phone.one("select group_concat(id) as ids from diet_foods where lower(name) = 'oats'")?["ids"] as? String == "f-a", "the phone keeps f-a")
// Each queued the other id's deletion, so the extra record leaves iCloud too.
check(LocalSyncStore.takeUnqueued(wall).contains { $0.deleted && $0.pk == "[\"f-b\"]" }, "the losing id's deletion is sent")
_ = LocalSyncStore.takeUnqueued(phone)

// Numbers, nulls and blobs survive the trip.
phone.run("insert into fitness_daily (day, steps, ascent_m, step_goal, updated_at) values ('2026-12-09', 10423, 12.5, null, ?)", [now])
carry(phone, wall)
let day = wall.one("select steps, ascent_m, step_goal from fitness_daily where day = '2026-12-09'")
check(day?["steps"] as? Int == 10423 && day?["ascent_m"] as? Double == 12.5 && day?["step_goal"] is NSNull, "integers, reals and nulls keep their types")

// Local-only tables never queue.
phone.run("insert into app_settings (key, value) values ('simplefin', 'secret')")
phone.run("insert into voice_log (heard, reply, created_at) values ('hi', 'hello', ?)", [now])
check(LocalSyncStore.takeUnqueued(phone).isEmpty, "settings, secrets and the voice log stay on the device")

// The first sync queues what's already there, with the row's own time.
let old = fresh("old")
_ = old.applyingRemote { old.run("insert into todos (id, text, created_at) values ('t9', 'Old one', '2026-01-01T00:00:00.000Z')") }
check(LocalSyncStore.pendingCount(old) == 0, "rows written while applying aren't noted")
LocalSyncStore.seed(old)
let seeded = LocalSyncStore.takeUnqueued(old)
check(seeded.count == 1 && seeded[0].at == "2026-01-01T00:00:00.000Z", "seeding queues existing rows with their own time")

print(failures == 0 ? "\nAll checks passed." : "\n\(failures) failed.")
exit(failures == 0 ? 0 : 1)
