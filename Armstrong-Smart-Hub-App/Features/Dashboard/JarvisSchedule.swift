import AlarmKit
import Foundation
import Observation
import SwiftUI

/// Jarvis's timers, reminders and scheduled actions. The Pi keeps the list and fires them:
/// actions run there, reminders are said out loud on the stereo and sent to the phone. The
/// wall copies timers into its own AlarmKit alarms, so they ring here even while it's
/// asleep, and shows what's running next to the clock.
@MainActor
@Observable
final class JarvisSchedule {
    struct Item: Decodable, Identifiable, Equatable {
        let id: String
        let kind: String
        let label: String
        let at: String
        let repeats: String?

        var date: Date? { JarvisSchedule.parse(at) }
        /// Only timers ring here; reminders are announced on the stereo by the Pi.
        var rings: Bool { kind == "timer" }
    }

    private(set) var items: [Item] = []

    /// The tools that change the list: the wall reloads at once after Jarvis runs one.
    static let tools: Set<String> = ["setTimer", "setReminder", "scheduleAction", "cancelScheduled"]

    private let defaults = UserDefaults.standard

    func load(api: APIClient) async {
        struct Reply: Decodable { let items: [Item] }
        guard let reply: Reply = try? await api.get("/api/mobile/schedule") else { return }
        items = reply.items
        await syncAlarms()
    }

    func cancel(_ item: Item, api: APIClient) async {
        let _: Empty? = try? await api.send(api.request("/api/mobile/schedule?id=\(item.id)", method: "DELETE"))
        await load(api: api)
    }

    // MARK: Alarms

    private struct Metadata: AlarmMetadata {}

    /// The AlarmKit alarms this class made, by the Pi's id for each.
    private var mirrored: Set<String> {
        get { Set(defaults.stringArray(forKey: "schedule.alarmIDs") ?? []) }
        set { defaults.set(Array(newValue), forKey: "schedule.alarmIDs") }
    }

    /// Every timer of the next day has an alarm here, and nothing else does (alarms made for
    /// reminders before they were announced instead are cancelled too).
    private func syncAlarms() async {
        let manager = AlarmManager.shared
        let horizon = Date.now.addingTimeInterval(24 * 3600)
        let wanted = items.filter { i in i.rings && (i.date.map { $0 > .now && $0 < horizon } ?? false) }
        var kept = mirrored

        // Gone from the list (cancelled, or already rung): stop its alarm.
        for id in kept where !wanted.contains(where: { $0.id == id }) {
            if let uuid = UUID(uuidString: id) { try? manager.cancel(id: uuid) }
            kept.remove(id)
        }
        let new = wanted.filter { !kept.contains($0.id) }
        if !new.isEmpty {
            if manager.authorizationState == .notDetermined { _ = try? await manager.requestAuthorization() }
            if manager.authorizationState == .authorized {
                for item in new {
                    guard let uuid = UUID(uuidString: item.id), let date = item.date else { continue }
                    let title = item.kind == "timer"
                        ? (item.label == "Timer" ? "Timer done" : "\(item.label) timer done")
                        : item.label
                    let attributes = AlarmAttributes<Metadata>(
                        presentation: AlarmPresentation(alert: .init(title: LocalizedStringResource(stringLiteral: title))),
                        tintColor: item.kind == "timer" ? .orange : .blue
                    )
                    do {
                        _ = try await manager.schedule(id: uuid, configuration: .alarm(schedule: .fixed(date), attributes: attributes))
                        kept.insert(item.id)
                    } catch {
                        #if DEBUG
                        print("Couldn't set the alarm for \(item.label):", error)
                        #endif
                    }
                }
            }
        }
        mirrored = kept
    }

    nonisolated static func parse(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// Next to the clock: running timers counting down, and the next reminder or plan within
/// twelve hours. Tap one to cancel it.
struct ScheduleStrip: View {
    let schedule: JarvisSchedule
    let api: APIClient

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let now = context.date
            let timers = schedule.items.filter { $0.kind == "timer" && ($0.date ?? now) > now }
            let next = schedule.items.first { $0.kind != "timer" && ($0.date.map { $0 > now && $0 < now.addingTimeInterval(12 * 3600) } ?? false) }
            if !timers.isEmpty || next != nil {
                HStack(spacing: 22) {
                    ForEach(timers) { t in
                        chip(t, icon: "timer", text: countdown(to: t.date ?? now, from: now), label: t.label == "Timer" ? nil : t.label)
                    }
                    if let next {
                        chip(next, icon: next.kind == "reminder" ? "bell.fill" : "clock.arrow.circlepath",
                             text: (next.date ?? now).formatted(date: .omitted, time: .shortened), label: next.label)
                    }
                }
                .font(.system(size: 26, weight: .medium))
                .lineLimit(1)
                .transition(.opacity)
            }
        }
    }

    private func chip(_ item: JarvisSchedule.Item, icon: String, text: String, label: String?) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 22))
            Text(text).monospacedDigit()
            if let label { Text(label).foregroundStyle(.secondary) }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Cancel", systemImage: "xmark", role: .destructive) {
                Task { await schedule.cancel(item, api: api) }
            }
        }
    }

    private func countdown(to end: Date, from now: Date) -> String {
        let s = max(0, Int(end.timeIntervalSince(now).rounded(.up)))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}
