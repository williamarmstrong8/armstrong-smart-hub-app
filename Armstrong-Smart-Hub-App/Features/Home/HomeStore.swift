import Foundation
import Observation

/// Polls /api/home like components/home/use-home.ts: every 3s while something
/// is downloading, 8s otherwise, only while the screen is visible. Local
/// changes win over polls for a few seconds so switches never flicker back.
@MainActor
@Observable
final class HomeStore {
    /// Every change is remembered (here and on disk), so lamps and automations
    /// open in their last known state and the next poll corrects them.
    private(set) var state: HomeState? {
        didSet {
            guard let state else { return }
            Self.lastKnown = state
            DiskCache.write(state, "home")
            WidgetSync.lights(state)
            if let tv = state.entities?.first(where: { $0.isTV && !$0.isUnavailable }) { TVActivityController.shared.tv = tv }
        }
    }
    private(set) var loadError: String?
    /// Polls in a row that failed. One miss is often the network waking up with the app, so
    /// Home only warns from the second (about 8 seconds later).
    private(set) var failures = 0
    private(set) var pending: Set<String> = []

    /// The hub (on the Pi) hasn't answered the last two polls: the lights on screen are only
    /// the last known state and switching them won't work.
    var unreachable: Bool { failures >= 2 }

    private var overrides: [String: (patch: (inout HAEntity) -> Void, check: (HAEntity) -> Bool, until: Date)] = [:]
    private static let overrideSeconds: TimeInterval = 10
    /// Shared between Home and Display so either paints instantly.
    private static var lastKnown: HomeState? = DiskCache.read("home")

    init() { state = Self.lastKnown }

    var entities: [HAEntity] { state?.entities ?? [] }

    /// Until devices are picked, everything that's actually available.
    var shownEntities: [HAEntity] {
        if let visible = state?.visible {
            let picked = Set(visible)
            return entities.filter { picked.contains($0.id) }
        }
        return entities.filter { !$0.isUnavailable }
    }

    var activeDownloads: [MediaRequest] {
        (state?.requests ?? []).filter { $0.stage.isActive || $0.stage == .pendingApproval }
    }

    /// When each request was first seen waiting for a release, kept on disk so a relaunch
    /// doesn't give a stuck title another five minutes up front.
    private var searchingSince: [Int: Date] = {
        let raw = UserDefaults.standard.dictionary(forKey: "home.searchingSince") as? [String: Double] ?? [:]
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in Int(k).map { ($0, Date(timeIntervalSince1970: v)) } })
    }()
    private static let stalledAfter: TimeInterval = 5 * 60

    private func waitingForRelease(_ r: MediaRequest) -> Bool { r.stage == .searching || r.stage == .approved }

    /// Starts the clock for anything on the shelf that's waiting and ends it for the rest.
    func trackSearching(_ requests: [MediaRequest]?) {
        let waiting = Set((requests ?? []).filter(waitingForRelease).map(\.id))
        var next = searchingSince.filter { waiting.contains($0.key) }
        for id in waiting where next[id] == nil { next[id] = Date() }
        guard next != searchingSince else { return }
        searchingSince = next
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: next.map { (String($0.key), $0.value.timeIntervalSince1970) }),
                                  forKey: "home.searchingSince")
    }

    /// Still waiting for a release after five minutes: nothing's coming, so it drops to the end.
    func isStalled(_ r: MediaRequest) -> Bool {
        guard waitingForRelease(r), let since = searchingSince[r.id] else { return false }
        return Date().timeIntervalSince(since) > Self.stalledAfter
    }

    /// Shelf order: downloads, then ready titles, then anything stuck searching.
    func shelfOrdered(_ list: [MediaRequest]) -> [MediaRequest] {
        list.filter { !isStalled($0) } + list.filter { isStalled($0) }
    }

    var ready: [MediaRequest] { (state?.requests ?? []).filter { $0.stage == .available } }

    var isBusy: Bool { (state?.requests ?? []).contains { $0.stage.isActive } }

    func entity(_ id: String) -> HAEntity? { entities.first { $0.id == id } }

    func poll(api: APIClient) async {
        while !Task.isCancelled {
            await refresh(api: api)
            try? await Task.sleep(for: .seconds(isBusy ? 3 : 8))
        }
    }

    func refresh(api: APIClient) async {
        do {
            let next: HomeState = try await api.get("/api/home")
            var merged = next
            merged.entities = next.entities.map(applyOverrides) ?? state?.entities
            // A failed requests fetch must not leave last poll's downloads on screen as if current.
            merged.requests = next.requests ?? (next.errors.requests == nil ? state?.requests : nil)
            merged.automations = next.automations ?? state?.automations
            trackSearching(merged.requests)
            state = merged
            loadError = nil
            failures = 0
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
            failures += 1
        }
    }

    private func applyOverrides(_ list: [HAEntity]) -> [HAEntity] {
        let now = Date()
        return list.map { e in
            guard let o = overrides[e.id] else { return e }
            if o.until < now || o.check(e) {
                overrides[e.id] = nil
                return e
            }
            var copy = e
            o.patch(&copy)
            return copy
        }
    }

    /// Applies a change on screen now and keeps it until a poll confirms it.
    func patch(_ id: String, _ change: @escaping (inout HAEntity) -> Void, confirmedWhen check: @escaping (HAEntity) -> Bool) {
        let previous = overrides[id]?.patch
        let combined: (inout HAEntity) -> Void = { e in previous?(&e); change(&e) }
        overrides[id] = (combined, check, Date().addingTimeInterval(Self.overrideSeconds))
        guard var s = state, var list = s.entities, let i = list.firstIndex(where: { $0.id == id }) else { return }
        change(&list[i])
        s.entities = list
        state = s
    }

    private func revert(_ original: HAEntity) {
        overrides[original.id] = nil
        guard var s = state, var list = s.entities, let i = list.firstIndex(where: { $0.id == original.id }) else { return }
        list[i] = original
        s.entities = list
        state = s
    }

    /// How long a switch waits for the Pi before it flips back. Home Assistant answers in well
    /// under a second, so this only runs out when the Pi can't be reached.
    private static let changeTimeout: TimeInterval = 15

    /// While the Pi is out of reach a switch can't do anything, so it stays put and says so
    /// (and checks again, in case the Pi just came back) instead of flipping on screen only.
    private func blockedOffline(api: APIClient, toast: Toast) async -> Bool {
        guard unreachable else { return false }
        toast.error(APIError(message: "Can't reach the Pi, so this can't change. Check that Tailscale is connected on this phone and on the Pi."))
        await refresh(api: api)
        return true
    }

    func toggle(_ entity: HAEntity, api: APIClient, toast: Toast) async {
        if await blockedOffline(api: api, toast: toast) { return }
        let next = entity.isOn ? (entity.control == .lock ? "locked" : "off") : (entity.control == .lock ? "unlocked" : "on")
        patch(entity.id, { $0.state = next }, confirmedWhen: { $0.state == next })
        pending.insert(entity.id)
        defer { pending.remove(entity.id) }
        do {
            let _: Empty? = try await api.run("toggleEntity", [.string(entity.id)], timeout: Self.changeTimeout)
        } catch {
            revert(entity)
            toast.error(error)
        }
    }

    struct LightChange {
        var on: Bool?
        var brightnessPct: Int?
        var rgb: [Int]?
        var kelvin: Int?
    }

    func setLight(_ entity: HAEntity, _ change: LightChange, api: APIClient, toast: Toast) async {
        if await blockedOffline(api: api, toast: toast) { return }
        patch(entity.id, { e in
            e.state = change.on == false ? "off" : "on"
            if let b = change.brightnessPct { e.brightness = Double(b) / 100 * 255 }
            if let rgb = change.rgb { e.rgbColor = rgb }
            if let k = change.kelvin { e.colorTempKelvin = k }
        }, confirmedWhen: { e in
            (change.on == false ? e.state == "off" : e.state == "on")
                && (change.rgb == nil || e.rgbColor == change.rgb)
                && (change.kelvin == nil || e.colorTempKelvin == change.kelvin)
        })
        var body: [String: JSONValue] = [:]
        if let on = change.on { body["on"] = .bool(on) }
        if let b = change.brightnessPct { body["brightnessPct"] = .int(b) }
        if let rgb = change.rgb { body["rgb"] = .array(rgb.map { .int($0) }) }
        if let k = change.kelvin { body["kelvin"] = .int(k) }
        do {
            let _: Empty? = try await api.run("setLight", [.string(entity.id), .object(body)], timeout: Self.changeTimeout)
        } catch {
            revert(entity)
            toast.error(error)
        }
    }

    func setAutomation(_ automation: HAAutomation, enabled: Bool, api: APIClient, toast: Toast) async {
        updateAutomation(automation.id) { $0.state = enabled ? "on" : "off" }
        do {
            let _: Empty? = try await api.run("setAutomationEnabled", [.string(automation.id), .bool(enabled)])
        } catch {
            updateAutomation(automation.id) { $0.state = automation.state }
            toast.error(error)
        }
    }

    private func updateAutomation(_ id: String, _ change: (inout HAAutomation) -> Void) {
        guard var s = state, var payload = s.automations,
              let i = payload.automations.firstIndex(where: { $0.id == id }) else { return }
        change(&payload.automations[i])
        s.automations = payload
        state = s
    }
}
