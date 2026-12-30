import SwiftUI

#if os(iOS)
import FamilyControls
import ManagedSettings
import CoreNFC

/// Tap-to-block, like Brick. The shield itself is enforced by iOS (Managed Settings);
/// the tag is a plain NFC tag whose ID is the key. Nothing leaves the phone.
/// One store for the whole app, so timers and schedules are checked whichever tab is open.
@MainActor @Observable
final class BrickStore: NSObject {
    static let shared = BrickStore()

    /// Brick's own allowance: a few unlocks without the tag, for real emergencies.
    static let emergencyAllowance = 5

    private(set) var profiles: [BrickProfile] = []
    private(set) var schedules: [BrickSchedule] = []
    private(set) var tags: [BrickTag] = [] {
        // Shortcuts offers tags by name in its phrases; keep that list current.
        didSet { BrickShortcuts.updateAppShortcutParameters() }
    }
    /// The Brick running now, the one that counts as Brick time.
    private(set) var blockingProfileID: UUID?
    private(set) var endsAt: Date?
    /// Lockdowns on now. Each has its own settings store, so they stack with the Brick and each other.
    private(set) var lockdowns: [BrickLockdown] = []
    private(set) var authorized = false
    private(set) var sessions: [BrickSession] = []
    private(set) var emergencyLeft = BrickStore.emergencyAllowance
    /// Nights from Fitness. Brick time while asleep doesn't count.
    private(set) var sleep: [BrickSleep] = []
    var message: String?
    /// The time the pages count a running session up to. Ticks while bricked, so totals grow live.
    private(set) var now = Date()

    @ObservationIgnored private let defaults = BrickEngine.defaults
    @ObservationIgnored private var session: NFCTagReaderSession?
    /// Handles a scanned tag; returns what to show in the NFC sheet when it didn't work.
    @ObservationIgnored private var onTag: ((String) -> String?)?
    @ObservationIgnored private var ticker: Timer?

    override private init() {
        super.init()
        BrickEngine.moveFromStandardDefaults()
        profiles = load([BrickProfile].self, "brick.profiles") ?? []
        if profiles.isEmpty { profiles = [BrickProfile(name: "Focus")] }
        tags = load([BrickTag].self, "brick.tags") ?? []
        // Tags used to be able to start "whichever mode is selected"; now each has its own,
        // so those take the mode that was selected. The single tag from before tags had names comes along too.
        let wasSelected = defaults.string(forKey: "brick.selected").flatMap(UUID.init(uuidString:))
        let fallback = profiles.first { $0.id == wasSelected }?.id ?? profiles.first?.id
        if tags.isEmpty, let old = defaults.string(forKey: "brick.tag") {
            tags = [BrickTag(id: old, name: "My Brick")]
        }
        if tags.contains(where: { $0.profileID == nil }) {
            for i in tags.indices where tags[i].profileID == nil { tags[i].profileID = fallback }
            save(tags, "brick.tags")
        }
        if defaults.object(forKey: "brick.emergencyLeft") != nil {
            emergencyLeft = defaults.integer(forKey: "brick.emergencyLeft")
        }
        reload()
        // After reload, so a lockdown that's on keeps the tag that started it.
        pairLockdowns()
        authorized = AuthorizationCenter.shared.authorizationStatus == .approved
        if authorized { BrickEngine.syncSchedules() }
        startTicker()
        check()
    }

    var isBlocking: Bool { blockingProfileID != nil }
    /// A Brick or any lockdown is on.
    var anyOn: Bool { isBlocking || !lockdowns.isEmpty }
    func isOn(_ id: UUID) -> Bool { blockingProfileID == id || lockdowns.contains { $0.profileID == id } }
    var activeLockdowns: [BrickProfile] { lockdowns.compactMap { l in profiles.first { $0.id == l.profileID } } }
    var hasTag: Bool { !tags.isEmpty }
    var blockingProfile: BrickProfile? { profiles.first { $0.id == blockingProfileID } }
    /// The session running now, if bricked.
    var current: BrickSession? { sessions.last { $0.end == nil } }

    private func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? { BrickEngine.load(type, key) }
    private func save<T: Encodable>(_ value: T, _ key: String) { BrickEngine.save(value, key) }

    /// What's on, the sessions and the schedules can change from the BrickMonitor extension while the app
    /// is closed, so they're read back from the shared state rather than trusted from memory.
    private func reload() {
        #if DEBUG
        if seeded { return }
        #endif
        let active = BrickEngine.blockingProfileID
        if active != blockingProfileID { blockingProfileID = active }
        let ends = BrickEngine.endsAt
        if ends != endsAt { endsAt = ends }
        let l = BrickEngine.lockdowns
        if l != lockdowns { lockdowns = l }
        let s = BrickEngine.sessions
        if s != sessions { sessions = s }
        let sc = BrickEngine.schedules
        if sc != schedules { schedules = sc }
        let sl = BrickEngine.sleep
        if sl != sleep { sleep = sl }
    }

    // MARK: Modes

    func update(_ profile: BrickProfile) {
        guard let i = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[i] = profile
        save(profiles, "brick.profiles")
        if profile.lockdown { pairLockdowns() }
    }

    /// A lockdown belongs to one tag. If several point at one (from before pairing, or a mode just made a
    /// lockdown), the one that started it keeps it, else the first; the rest lose their mode.
    private func pairLockdowns() {
        var changed = false
        for p in profiles where p.lockdown {
            let paired = tags.indices.filter { tags[$0].profileID == p.id }
            guard paired.count > 1 else { continue }
            let starter = lockdowns.first { $0.profileID == p.id }?.tagID
            let keep = paired.first { tags[$0].id == starter } ?? paired[0]
            for i in paired where i != keep { tags[i].profileID = nil }
            changed = true
        }
        if changed { save(tags, "brick.tags") }
    }

    /// The tag a lockdown is paired with, if any.
    func pairedTag(_ id: UUID) -> BrickTag? {
        guard profiles.first(where: { $0.id == id })?.lockdown == true else { return nil }
        return tags.first { $0.profileID == id }
    }

    @discardableResult
    func addProfile() -> UUID {
        let p = BrickProfile(name: "Mode \(profiles.count + 1)")
        profiles.append(p)
        save(profiles, "brick.profiles")
        return p.id
    }

    /// The first Dumb Phone mode, if there is one.
    var dumbPhoneProfile: BrickProfile? { profiles.first { $0.allowList } }

    /// Makes a Dumb Phone mode, or returns the one there is. It starts with nothing allowed, so only
    /// the apps iOS never blocks (Phone, Settings) stay open until some are picked.
    @discardableResult
    func addDumbPhone() -> UUID {
        if let p = dumbPhoneProfile { return p.id }
        var p = BrickProfile(name: "Dumb Phone", strict: false)
        p.allowList = true
        profiles.append(p)
        save(profiles, "brick.profiles")
        return p.id
    }

    /// Starts or ends a mode from an iOS Focus filter. A Focus never ends a strict mode, so the tag still has
    /// to; and it only ends what a Focus started.
    func focusFilter(_ id: UUID?) -> String {
        check()
        guard authorized else { return "Allow Screen Time access first." }
        let started = BrickEngine.defaults.string(forKey: "brick.focusStarted").flatMap(UUID.init(uuidString:))
        guard let id, let p = profiles.first(where: { $0.id == id }) else {
            guard let started, isOn(started), let p = profiles.first(where: { $0.id == started }) else { return "" }
            BrickEngine.defaults.removeObject(forKey: "brick.focusStarted")
            if p.strict { return "\(p.name) is strict, so it stays on until you tap its tag." }
            end(started, fromFocus: true)
            return "Ended \(p.name)."
        }
        if isOn(p.id) { return "\(p.name) is already on." }
        if !p.lockdown, isBlocking { return "\(blockingProfile?.name ?? "A Brick") is on already." }
        start(p, fromFocus: true)
        guard isOn(p.id) else { return message ?? "Couldn't start \(p.name)." }
        BrickEngine.defaults.set(p.id.uuidString, forKey: "brick.focusStarted")
        return "\(p.name) on."
    }

    /// Ends a non-strict mode from Shortcuts.
    func unlockFromShortcut(_ id: UUID) -> String {
        guard let p = profiles.first(where: { $0.id == id }), isOn(id), !p.strict else { return "Can't end that here." }
        if BrickEngine.defaults.string(forKey: "brick.focusStarted") == id.uuidString {
            BrickEngine.defaults.removeObject(forKey: "brick.focusStarted")
        }
        end(id)
        return "Ended \(p.name)."
    }

    func delete(_ profile: BrickProfile) {
        guard !isOn(profile.id) else { message = "Turn it off first."; return }
        profiles.removeAll { $0.id == profile.id }
        // Its tags have no mode until another is picked.
        for i in tags.indices where tags[i].profileID == profile.id { tags[i].profileID = nil }
        save(tags, "brick.tags")
        if profiles.isEmpty { profiles = [BrickProfile(name: "Focus")] }
        save(profiles, "brick.profiles")
    }

    // MARK: Schedules

    @discardableResult
    func addSchedule() -> UUID {
        let s = BrickSchedule(name: "\(profiles.first?.name ?? "Brick") schedule", profileID: profiles.first?.id)
        schedules.append(s)
        save(schedules, "brick.schedules")
        BrickEngine.syncSchedules()
        return s.id
    }

    /// A schedule whose mode is on can't be opened or changed, so its time can't be moved to end the session.
    func isLocked(_ schedule: BrickSchedule) -> Bool {
        schedule.profileID.map { isOn($0) } ?? false
    }

    func update(_ schedule: BrickSchedule) {
        guard let i = schedules.firstIndex(where: { $0.id == schedule.id }) else { return }
        // While its mode is on nothing changes; a new end time would end the session early.
        if isLocked(schedules[i]) { message = "That schedule's mode is on. Change it once it's off."; return }
        // Renaming (each keystroke) doesn't need iOS to re-register anything.
        var old = schedules[i], new = schedule
        old.name = ""; new.name = ""; old.lastFired = nil; new.lastFired = nil
        schedules[i] = schedule
        save(schedules, "brick.schedules")
        if old != new { BrickEngine.syncSchedules() }
    }

    func delete(_ schedule: BrickSchedule) {
        schedules.removeAll { $0.id == schedule.id }
        save(schedules, "brick.schedules")
        BrickEngine.syncSchedules()
    }

    func endDate(of s: BrickSchedule, on day: Date) -> Date? { BrickEngine.endDate(of: s, on: day) }

    /// Backup for the extension: starts a schedule's mode once a day, within an hour of its start time or any
    /// time before its end time. Checked while the app runs or when it opens.
    private func checkSchedules() {
        guard authorized, !Demo.isOn else { return }
        let cal = Calendar.current
        let now = Date()
        for s in schedules where s.enabled {
            guard let at = cal.date(bySettingHour: s.hour, minute: s.minute, second: 0, of: now) else { continue }
            guard now >= at, now < (endDate(of: s, on: now) ?? at.addingTimeInterval(3600)) else { continue }
            BrickEngine.fire(s.id, now: now)
        }
        reload()
    }

    // MARK: Authorization

    func authorize() async {
        do {
            try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
            authorized = AuthorizationCenter.shared.authorizationStatus == .approved
            if authorized { BrickEngine.syncSchedules() }
        } catch {
            message = "Screen Time access was not granted: \(error.localizedDescription)"
        }
    }

    // MARK: Tag

    /// Tap a new tag to add it as another key. It starts on the first Brick mode, never a lockdown, since those are
    /// paired with their own tag; `added` gets its ID so its page can open.
    func registerTag(added: @escaping (String) -> Void = { _ in }) {
        scan("Hold your phone to the new tag.") { [weak self] id in
            guard let self else { return nil }
            if let known = self.tags.first(where: { $0.id == id }) {
                return "That tag is already registered as \(known.name)."
            }
            self.tags.append(BrickTag(id: id, name: self.tags.isEmpty ? "My Brick" : "Tag \(self.tags.count + 1)",
                                      profileID: self.profiles.first { p in
                                          !p.lockdown && !self.isOn(p.id) && !self.tags.contains { $0.profileID == p.id }
                                      }?.id))
            self.save(self.tags, "brick.tags")
            added(id)
            return nil
        }
    }

    func update(_ tag: BrickTag) {
        guard let i = tags.firstIndex(where: { $0.id == tag.id }) else { return }
        guard !isKey(tags[i]) else { message = "\(tags[i].name) is ending something that's on. Turn it off first."; return }
        if let new = tag.profileID, new != tags[i].profileID {
            // Pointing a tag at a mode that's on would make it a key mid-session.
            guard !isOn(new) else { message = "That mode is on. Pick it once it's off."; return }
            if let other = tags.first(where: { $0.profileID == new && $0.id != tag.id }) {
                message = "\(other.name) already has that mode. One tag per mode."
                return
            }
            if let other = pairedTag(new), other.id != tag.id {
                message = "That lockdown is paired with \(other.name). Only one tag can end it."
                return
            }
        }
        tags[i] = tag
        save(tags, "brick.tags")
    }

    func delete(_ tag: BrickTag) {
        guard !isKey(tag) else { message = "\(tag.name) is ending something that's on. Turn it off first."; return }
        tags.removeAll { $0.id == tag.id }
        save(tags, "brick.tags")
    }

    /// The mode a tag starts and ends.
    func profile(for tag: BrickTag) -> BrickProfile? {
        profiles.first { $0.id == tag.profileID }
    }

    /// Only a mode's own tags end it. A lockdown only ends with the tag that started it, so a tag pointed at it
    /// afterwards can't; one a schedule started ends with its paired tag.
    func canEnd(_ id: UUID, with tag: BrickTag) -> Bool {
        if let l = lockdowns.first(where: { $0.profileID == id }), let starter = l.tagID { return tag.id == starter }
        return tag.profileID == id
    }

    /// The tags that end a mode, by name.
    func keys(for id: UUID) -> String {
        let names = tags.filter { canEnd(id, with: $0) }.map(\.name)
        return names.isEmpty ? "its tag" : names.joined(separator: " or ")
    }

    /// A tag that would end something on now can't be changed or removed, so nothing gets stuck on.
    func isKey(_ tag: BrickTag) -> Bool {
        (blockingProfileID.map { canEnd($0, with: tag) } ?? false) || lockdowns.contains { canEnd($0.profileID, with: tag) }
    }

    /// What an in-app scan is for, so a tag only does what was tapped. `.main` is the Brick button: it unbricks
    /// with the Brick's own tag, or starts a tag's mode that's off. `.ending` is a lockdown's chip: only its tag works.
    enum TagScan { case main, ending(UUID) }

    /// The main gesture: tap a tag to start its mode, or to end what was tapped. A wrong tag says so in the
    /// NFC sheet and changes nothing.
    func tapTag(_ purpose: TagScan = .main) {
        #if DEBUG
        if Demo.isOn { demoTap(); return }
        #endif
        guard authorized else { message = "Allow Screen Time access first."; return }
        guard hasTag else { message = "Register your Brick first."; return }
        let prompt: String
        switch purpose {
        case .main: prompt = isBlocking ? "Tap \(keys(for: blockingProfileID!)) to unbrick." : "Tap a Brick to start blocking."
        case .ending(let target): prompt = "Tap \(keys(for: target)) to end \(profiles.first { $0.id == target }?.name ?? "it")."
        }
        scan(prompt) { [weak self] id in
            guard let self else { return nil }
            let (ok, text) = self.handleTag(id, purpose)
            return ok ? nil : text
        }
    }

    /// An in-app scan: ends only what was tapped, and never a mode that's on with a different tag.
    private func handleTag(_ id: String, _ purpose: TagScan) -> (ok: Bool, text: String) {
        check()
        guard authorized else { return (false, "Allow Screen Time access first.") }
        guard let tag = tags.first(where: { $0.id == id }) else { return (false, "Wrong tag. That one isn't registered.") }
        let target: UUID?
        switch purpose {
        case .ending(let l): target = l
        case .main: target = blockingProfileID
        }
        if let target, canEnd(target, with: tag) {
            let name = profiles.first { $0.id == target }?.name ?? "it"
            end(target)
            return (true, "Ended \(name).")
        }
        let wrong = target.map { t in "Wrong tag. Only \(keys(for: t)) ends \(profiles.first { $0.id == t }?.name ?? "it")." }
        if case .ending = purpose { return (false, wrong ?? "Wrong tag.") }
        // The Brick button with another tag: it can start that tag's mode if it's off, but never end anything.
        guard let p = profile(for: tag) else { return (false, wrong ?? "Pick a mode for \(tag.name) first.") }
        if isOn(p.id) { return (false, wrong ?? "\(p.name) is on. Tap its lockdown to end it.") }
        if !p.lockdown, isBlocking { return (false, wrong ?? "Wrong tag.") }
        guard !p.isEmpty else { return (false, "Pick apps or restrictions for \(p.name) first.") }
        start(p, tagID: tag.id)
        return (true, p.lockdown ? "\(p.name) lockdown on." : "Bricked \(p.name).")
    }

    /// What a tag does from a Shortcuts automation, tapped outside the app: end its mode if it's on, or start it.
    /// Returns whether it did something, and a line saying what.
    @discardableResult
    func handleTag(_ id: String) -> (ok: Bool, text: String) {
        check()
        guard authorized else { return (false, "Allow Screen Time access first.") }
        guard let tag = tags.first(where: { $0.id == id }) else {
            return (false, "That is not one of your registered tags.")
        }
        guard let p = profile(for: tag) else { return (false, "Pick a mode for \(tag.name) first.") }
        if isOn(p.id) {
            guard canEnd(p.id, with: tag) else { return (false, "Only \(keys(for: p.id)) ends \(p.name).") }
            end(p.id)
            return (true, "Ended \(p.name).")
        }
        guard !p.isEmpty else { return (false, "Pick apps or restrictions for \(p.name) first.") }
        if !p.lockdown, isBlocking {
            return (false, "\(blockingProfile?.name ?? "A Brick") is on. End it with \(keys(for: blockingProfileID!)) first.")
        }
        start(p, tagID: tag.id)
        return (true, p.lockdown ? "\(p.name) lockdown on." : "Bricked \(p.name).")
    }

    // MARK: Mac passcode

    /// The Mac's Screen Time passcode, set while it's on screen after a lockdown tag tap.
    var macPasscode: String?

    /// The passcode locking the Mac's adult-website limit. Bundled from MacPasscode.txt, which is kept out of git.
    private var bundledMacPasscode: String? {
        guard let url = Bundle.main.url(forResource: "MacPasscode", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : code
    }

    /// Shows the Mac passcode, only for a tag paired with a lockdown (any registered tag if there are no lockdowns).
    func revealMacPasscode() {
        guard let code = bundledMacPasscode else { message = "This build has no Mac passcode."; return }
        guard hasTag else { message = "Register your Brick first."; return }
        let lockdownTags = Set(profiles.filter(\.lockdown).compactMap { pairedTag($0.id)?.id })
        let allowed = lockdownTags.isEmpty ? Set(tags.map(\.id)) : lockdownTags
        scan("Tap your lockdown tag to see the Mac passcode.") { [weak self] id in
            guard allowed.contains(id) else { return "Wrong tag. Only your lockdown tag shows it." }
            self?.macPasscode = code
            return nil
        }
    }

    /// Non-strict modes can be ended without the tag.
    func unlockWithoutTag(_ id: UUID) {
        #if DEBUG
        if Demo.isOn { demoTap(); return }
        #endif
        guard let p = profiles.first(where: { $0.id == id }), !p.strict else { return }
        end(id)
    }

    /// Ends the Brick without a tag, from the small allowance. Lockdowns stay on: only their own tag ends them.
    func emergencyUnbrick() {
        guard let id = blockingProfileID, emergencyLeft > 0 else { return }
        emergencyLeft -= 1
        defaults.set(emergencyLeft, forKey: "brick.emergencyLeft")
        end(id)
    }

    /// One-off fix for 2026-11-15: an emergency unbrick used to end lockdowns too. Gives the allowance back
    /// at once, and turns each lockdown that's off back on, keyed to its paired tag, once Screen Time access
    /// is confirmed. Runs from each check, since iOS often confirms access only after launch.
    private func repairEmergencyLockdowns() {
        guard !Demo.isOn else { return }
        let allowanceKey = "brick.repair.emergencyAllowance.v2"
        if !defaults.bool(forKey: allowanceKey) {
            emergencyLeft = BrickStore.emergencyAllowance
            defaults.set(emergencyLeft, forKey: "brick.emergencyLeft")
            defaults.set(true, forKey: allowanceKey)
        }
        let lockdownKey = "brick.repair.emergencyLockdown.v2"
        guard authorized, !defaults.bool(forKey: lockdownKey) else { return }
        for p in profiles where p.lockdown && !p.isEmpty && !isOn(p.id) {
            guard let tag = pairedTag(p.id) else { continue }
            start(p, tagID: tag.id)
        }
        defaults.set(true, forKey: lockdownKey)
    }

    /// One-off for 2026-12-02, asked for by hand: fills the emergency allowance back up, and cancels today's run
    /// of every schedule whose window is open now (ends its mode if on, and marks it fired so it won't start
    /// again today). The schedules stay on for later days. The cancel only applies on 2026-12-02, so a later
    /// first launch doesn't end that day's schedules.
    private func repairDecember2() {
        guard !Demo.isOn else { return }
        let allowanceKey = "brick.repair.refillAllowance.2026-12-02"
        if !defaults.bool(forKey: allowanceKey) {
            emergencyLeft = BrickStore.emergencyAllowance
            defaults.set(emergencyLeft, forKey: "brick.emergencyLeft")
            defaults.set(true, forKey: allowanceKey)
        }
        let cancelKey = "brick.repair.cancelSchedules.2026-12-02"
        guard !defaults.bool(forKey: cancelKey) else { return }
        let cal = Calendar.current
        let now = Date()
        let day = cal.dateComponents([.year, .month, .day], from: now)
        guard day.year == 2026, day.month == 12, day.day == 2 else {
            defaults.set(true, forKey: cancelKey)
            return
        }
        var all = schedules
        var changed = false
        for i in all.indices where all[i].enabled {
            let s = all[i]
            guard let at = cal.date(bySettingHour: s.hour, minute: s.minute, second: 0, of: now) else { continue }
            let firedToday = s.lastFired.map { cal.isDate($0, inSameDayAs: now) } ?? false
            let windowOpen = now >= at && now < (endDate(of: s, on: now) ?? at.addingTimeInterval(3600))
            guard firedToday || windowOpen else { continue }
            if let pid = s.profileID, isOn(pid) {
                // A schedule-started lockdown has no tag of its own; a tag-started one isn't the schedule's.
                let tagStarted = lockdowns.first { $0.profileID == pid }?.tagID != nil
                if !tagStarted { end(pid) }
            }
            all[i].lastFired = now
            changed = true
        }
        if changed { save(all, "brick.schedules") }
        defaults.set(true, forKey: cancelKey)
        reload()
    }

    /// One-off for 2026-12-30, asked for by hand: 5 more emergency unbricks on top of whatever is left.
    /// Runs after the older refills, which set the count rather than add to it.
    private func addUnbricksDecember30() {
        guard !Demo.isOn else { return }
        let key = "brick.repair.addUnbricks.2026-12-30"
        guard !defaults.bool(forKey: key) else { return }
        emergencyLeft += 5
        defaults.set(emergencyLeft, forKey: "brick.emergencyLeft")
        defaults.set(true, forKey: key)
    }

    /// One-off for 2026-12-13, asked for by hand: the lockdown tag was lost, and only that tag ends a lockdown.
    /// Ends every lockdown that's on, and unpairs the tags that were their keys, so the lost one can be deleted
    /// and a new tag paired. Runs once, after Screen Time access is confirmed.
    private func repairLostLockdownTag() {
        guard !Demo.isOn else { return }
        let key = "brick.repair.lostLockdownTag.2026-12-13"
        guard authorized, !defaults.bool(forKey: key) else { return }
        let keyTags = Set(lockdowns.compactMap(\.tagID))
        let lockdownIDs = Set(profiles.filter(\.lockdown).map(\.id))
        for l in lockdowns { end(l.profileID) }
        var changed = false
        for i in tags.indices where keyTags.contains(tags[i].id) || tags[i].profileID.map(lockdownIDs.contains) == true {
            tags[i].profileID = nil
            changed = true
        }
        if changed { save(tags, "brick.tags") }
        defaults.set(true, forKey: key)
        reload()
    }

    // MARK: Sleep

    private struct HubSleep: Decodable {
        var sleep: [Night]
        struct Night: Decodable { var start: String; var end: String }
    }

    /// Every night the hub has (the Fitness snapshot only carries the newest 30), so past days leave sleep out too.
    /// An older hub without the endpoint just leaves what's kept.
    func loadSleep(api: APIClient) async {
        guard let r = try? await api.get("/api/mobile/fitness/sleep", as: HubSleep.self) else { return }
        BrickEngine.saveSleep(r.sleep.compactMap { n in
            guard let s = ISO.parse(n.start), let e = ISO.parse(n.end), e > s else { return nil }
            return BrickSleep(start: s, end: e)
        })
        reload()
    }

    // MARK: Blocking

    /// Starts a mode: a lockdown in its own store, or the Brick. `until` overrides the mode's timer (a schedule's end).
    /// `fromFocus`: the Focus filter started it, so the Focus is already on.
    private func start(_ p: BrickProfile, until: Date? = nil, tagID: String? = nil, fromFocus: Bool = false) {
        guard BrickEngine.start(p, until: until, tagID: tagID) else {
            message = "Pick apps or restrictions for \(p.name) first."
            return
        }
        now = Date()
        reload()
        WidgetSync.brick(self)
        if p.allowList, !fromFocus { runFocusShortcut(on: true) }
    }

    /// Ends whichever kind of mode this is. `fromFocus`: the Focus ending ended it, so it's off already.
    private func end(_ id: UUID, byTimer: Bool = false, fromFocus: Bool = false) {
        let dumb = profiles.first { $0.id == id }?.allowList == true
        BrickEngine.end(id, byTimer: byTimer)
        if BrickEngine.defaults.string(forKey: "brick.focusStarted") == id.uuidString {
            BrickEngine.defaults.removeObject(forKey: "brick.focusStarted")
        }
        now = Date()
        reload()
        WidgetSync.brick(self)
        if dumb, !fromFocus { runFocusShortcut(on: false) }
    }

    // MARK: Dumb Focus

    /// The two shortcuts a Dumb Phone mode runs, which just set the Dumb Focus on and off.
    static let focusOnShortcut = "Dumb Focus On"
    static let focusOffShortcut = "Dumb Focus Off"

    /// Whether starting and ending Dumb Phone here also runs those shortcuts. iOS doesn't let an app set a Focus,
    /// but Shortcuts can, and an app can open a shortcut by name while it's on screen.
    var switchesFocus: Bool {
        get { access(keyPath: \.switchesFocus); return BrickEngine.defaults.bool(forKey: "brick.switchesFocus") }
        set {
            withMutation(keyPath: \.switchesFocus) { BrickEngine.defaults.set(newValue, forKey: "brick.switchesFocus") }
        }
    }

    /// Opens the shortcut, which comes back here when it's done. Only while the app is on screen: from a
    /// schedule or a Shortcuts automation iOS won't open another app, so those set the Focus themselves.
    private func runFocusShortcut(on: Bool) {
        guard switchesFocus, UIApplication.shared.applicationState == .active else { return }
        var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: on ? Self.focusOnShortcut : Self.focusOffShortcut),
                        URLQueryItem(name: "x-success", value: "armstronghub://brick")]
        guard let url = c.url else { return }
        // After the tag sheet has gone, or the open is ignored.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { UIApplication.shared.open(url) }
    }

    /// Timers and schedules are checked while the app runs and each time it opens.
    func check() {
        // The system's answer can arrive after launch, or change in Settings; never trust a single read.
        let approved = Demo.isOn || AuthorizationCenter.shared.authorizationStatus == .approved
        if approved != authorized { authorized = approved }
        reload()
        repairEmergencyLockdowns()
        repairDecember2()
        addUnbricksDecember30()
        repairLostLockdownTag()
        if isBlocking { now = Date() }
        if let endsAt, endsAt <= Date(), let id = blockingProfileID { end(id, byTimer: true) }
        for l in lockdowns where (l.endsAt.map { $0 <= Date() } ?? false) { end(l.profileID, byTimer: true) }
        checkSchedules()
        WidgetSync.brick(self)
    }

    private func startTicker() {
        ticker = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
    }

    #if DEBUG
    @ObservationIgnored private var seeded = false

    /// The film's Focus page: a week of sessions in memory, nothing saved, no Screen Time or NFC.
    func demoSeed() {
        seeded = true
        authorized = true
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func at(_ day: Int, _ h: Double) -> Date { cal.date(byAdding: .day, value: day, to: today)!.addingTimeInterval(h * 3600) }
        profiles = [BrickProfile(name: "Deep Work", strict: false, timerMinutes: nil),
                    BrickProfile(name: "Evenings", strict: false),
                    BrickProfile(name: "Sunday Reset", strict: false)]
        // Ends before launch time whenever the film is shot, so today always reads 2h 30m over 3 sessions.
        let now = Date().timeIntervalSince(today) / 3600
        let todayEnd = max(2.6, now - 0.2)
        sessions = [
            BrickSession(profileName: "Deep Work", start: at(-6, 9), end: at(-6, 11.2)),
            BrickSession(profileName: "Evenings", start: at(-6, 20), end: at(-6, 21.5)),
            BrickSession(profileName: "Deep Work", start: at(-5, 8.5), end: at(-5, 10.4)),
            BrickSession(profileName: "Deep Work", start: at(-4, 13), end: at(-4, 15.1)),
            BrickSession(profileName: "Evenings", start: at(-4, 21), end: at(-4, 22.2)),
            BrickSession(profileName: "Sunday Reset", start: at(-3, 10), end: at(-3, 13.4)),
            BrickSession(profileName: "Deep Work", start: at(-2, 9), end: at(-2, 10.7)),
            BrickSession(profileName: "Evenings", start: at(-2, 20.5), end: at(-2, 21.8)),
            BrickSession(profileName: "Deep Work", start: at(-1, 8), end: at(-1, 10.1)),
            BrickSession(profileName: "Evenings", start: at(-1, 21), end: at(-1, 22)),
            BrickSession(profileName: "Deep Work", start: at(0, todayEnd - 2.6), end: at(0, todayEnd - 1.35)),
            BrickSession(profileName: "Deep Work", start: at(0, todayEnd - 1.25), end: at(0, todayEnd - 0.55)),
            BrickSession(profileName: "Evenings", start: at(0, todayEnd - 0.55), end: at(0, todayEnd)),
        ]
        // Five more weeks behind that, so the lifetime stats under the circle have something to add up.
        let older: [BrickSession] = (7...40).flatMap { back -> [BrickSession] in
            let morning = 1.4 + Double((back * 7) % 5) * 0.3
            var day = [BrickSession(profileName: "Deep Work", start: at(-back, 8.5), end: at(-back, 8.5 + morning))]
            if back % 3 != 0 { day.append(BrickSession(profileName: "Evenings", start: at(-back, 20.5), end: at(-back, 21.4 + Double(back % 4) * 0.2))) }
            if back % 7 == 3 { day.append(BrickSession(profileName: "Sunday Reset", start: at(-back, 10), end: at(-back, 12.5))) }
            return day
        }
        sessions = (older + sessions).sorted { $0.start < $1.start }
        schedules = [BrickSchedule(name: "Weekday mornings", hour: 8, minute: 30, profileID: profiles.first?.id, enabled: true)]
        tags = [BrickTag(id: "04a3b2c1d4e580", name: "Desk", profileID: profiles.first?.id),
                BrickTag(id: "04f1e2d3c4b5a6", name: "Nightstand", profileID: profiles[1].id)]
        emergencyLeft = 4
        blockingProfileID = nil
        endsAt = nil
    }

    /// The film's scan sheet: what it asks, and the line once the tag has read.
    struct DemoScan: Equatable {
        var prompt: String
        var doneText: String
        var done = false
    }
    private(set) var demoScan: DemoScan?

    /// A tap in the film: the scan sheet comes up, the tag "reads", then the mode starts or ends.
    private func demoTap() {
        guard demoScan == nil else { return }
        let ending = isBlocking
        let mode = blockingProfile?.name ?? profiles.first?.name ?? "Focus"
        demoScan = DemoScan(prompt: ending ? "Hold your iPhone near Desk to end \(mode)." : "Hold your iPhone near your Desk tag.",
                            doneText: ending ? "Ended \(mode)." : "\(mode) is on.")
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            demoScan?.done = true
            demoToggle()
            try? await Task.sleep(for: .seconds(1.0))
            demoScan = nil
        }
    }

    /// Starts Deep Work, or ends what's on. In memory only.
    private func demoToggle() {
        now = Date()
        if let id = blockingProfileID, let i = sessions.lastIndex(where: { $0.end == nil }) {
            sessions[i].end = now
            _ = id
            blockingProfileID = nil
        } else if let p = profiles.first {
            sessions.append(BrickSession(profileName: p.name, start: now, end: nil))
            blockingProfileID = p.id
        }
    }

    /// Sample sessions for screenshots, in memory only; the saved state isn't read back while they show.
    func debugSeed() {
        seeded = true
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func at(_ day: Int, _ h: Double) -> Date { cal.date(byAdding: .day, value: day, to: today)!.addingTimeInterval(h * 3600) }
        sessions = [
            BrickSession(profileName: "Mindfulness", start: at(-6, 9), end: at(-6, 10.6)),
            BrickSession(profileName: "Mindfulness", start: at(-4, 20), end: at(-4, 22.9)),
            BrickSession(profileName: "Deep work", start: at(-2, 13.5), end: at(-2, 15.2)),
            BrickSession(profileName: "Deep work", start: at(-1, 8), end: at(-1, 9.1)),
            BrickSession(profileName: "Mindfulness", start: at(-1, 19), end: at(-1, 20.4)),
            BrickSession(profileName: "Mindfulness", start: at(0, 13.5), end: at(0, 16)),
        ]
        profiles = [BrickProfile(name: "Mindfulness"), BrickProfile(name: "Deep work", strict: false, timerMinutes: 90)]
        schedules = [BrickSchedule(name: "Mindfulness schedule", hour: 13, minute: 30, profileID: profiles.first?.id, enabled: false)]
        tags = [BrickTag(id: "04a3b2c1d4e580", name: "Desk", profileID: profiles.last?.id),
                BrickTag(id: "04f1e2d3c4b5a6", name: "Bedroom", profileID: profiles.first?.id)]
        emergencyLeft = 4
    }
    #endif

    // MARK: NFC

    private func scan(_ prompt: String, _ done: @escaping (String) -> String?) {
        guard NFCTagReaderSession.readingAvailable else {
            message = "This device cannot read NFC tags."
            return
        }
        onTag = done
        let s = NFCTagReaderSession(pollingOption: .iso14443, delegate: self, queue: nil)
        s?.alertMessage = prompt
        s?.begin()
        session = s
    }

    /// Hands the tag to whoever asked, once. Runs before the session is invalidated, so cleanup can't drop it.
    /// Returns what went wrong, for the sheet.
    private func deliver(_ id: String) -> String? {
        let cb = onTag
        onTag = nil
        // Done with this scan: its closing invalidation shouldn't show an error.
        session = nil
        return cb?(id)
    }
}

extension BrickStore: NFCTagReaderSessionDelegate {
    nonisolated func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {}

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        Task { @MainActor in
            // Only clear if this is still the current scan; an older session must not clear a newer one.
            guard self.session === session else { return }
            self.session = nil
            self.onTag = nil
            // Cancelling, or closing after a good read, isn't worth a message; anything else is.
            let code = (error as? NFCReaderError)?.code
            if code != .readerSessionInvalidationErrorUserCanceled,
               code != .readerSessionInvalidationErrorFirstNDEFTagRead {
                self.message = "NFC scan failed: \(error.localizedDescription)"
            }
        }
    }

    nonisolated func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        guard let first = tags.first else { return }
        var uid: Data?
        switch first {
        case .miFare(let t): uid = t.identifier
        case .iso7816(let t): uid = t.identifier
        case .iso15693(let t): uid = t.identifier
        case .feliCa(let t): uid = t.currentIDm
        @unknown default: break
        }
        guard let uid else {
            session.invalidate(errorMessage: "Could not read this tag.")
            return
        }
        let id = uid.map { String(format: "%02x", $0) }.joined()
        session.connect(to: first) { error in
            if error != nil {
                session.invalidate(errorMessage: "Could not read this tag.")
                return
            }
            Task { @MainActor in
                // A wrong tag shows in the sheet itself, so it's clear nothing changed.
                if let problem = self.deliver(id) {
                    session.invalidate(errorMessage: problem)
                } else {
                    session.alertMessage = "Done."
                    session.invalidate()
                }
            }
        }
    }
}
#endif
