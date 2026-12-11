import AppIntents
import SwiftUI
import WidgetKit

// Dumb Phone's home screen: a list of app names in plain text, and a big clock. Black, no icons, no badges.
// iOS doesn't let an app replace the home screen, so these sit on a page of their own (see Brick → Dumb Phone).

/// The apps the launcher can open. Each is a URL the system opens; there's no way to open an app by its id.
enum DumbApp: String, AppEnum {
    case phone, messages, maps, music, calendar, clock, notes, mail, photos, weather, reminders, wallet,
         podcasts, health, findMy, settings, hub, spotify, whatsapp, googleMaps, citymapper, uber

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "App"
    static let caseDisplayRepresentations: [DumbApp: DisplayRepresentation] = [
        .phone: "Phone", .messages: "Messages", .maps: "Maps", .music: "Music", .calendar: "Calendar",
        .clock: "Clock", .notes: "Notes", .mail: "Mail", .photos: "Photos", .weather: "Weather",
        .reminders: "Reminders", .wallet: "Wallet", .podcasts: "Podcasts", .health: "Health", .findMy: "Find My",
        .settings: "Settings", .hub: "Hub", .spotify: "Spotify", .whatsapp: "WhatsApp", .googleMaps: "Google Maps",
        .citymapper: "Citymapper", .uber: "Uber",
    ]

    var name: String { String(localized: Self.caseDisplayRepresentations[self]?.title ?? "App") }

    /// The scheme that opens it. A few (Phone, Clock, Settings) aren't documented but have worked for years.
    var url: URL {
        let s: String
        switch self {
        case .phone: s = "mobilephone://"
        case .messages: s = "sms://"
        case .maps: s = "maps://"
        case .music: s = "music://"
        case .calendar: s = "calshow://"
        case .clock: s = "clock-worldclock://"
        case .notes: s = "mobilenotes://"
        case .mail: s = "message://"
        case .photos: s = "photos-redirect://"
        case .weather: s = "weather://"
        case .reminders: s = "x-apple-reminderkit://"
        case .wallet: s = "shoebox://"
        case .podcasts: s = "podcasts://"
        case .health: s = "x-apple-health://"
        case .findMy: s = "findmy://"
        case .settings: s = "App-prefs:"
        case .hub: s = "armstronghub://"
        case .spotify: s = "spotify://"
        case .whatsapp: s = "whatsapp://"
        case .googleMaps: s = "comgooglemaps://"
        case .citymapper: s = "citymapper://"
        case .uber: s = "uber://"
        }
        return URL(string: s)!
    }
}

/// Up to eight apps, in order. A medium widget shows the first four, a large one all eight.
struct DumbLauncherIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Dumb Phone apps"
    static let description = IntentDescription("The apps listed, top to bottom.")

    @Parameter(title: "1st", default: .phone) var app1: DumbApp?
    @Parameter(title: "2nd", default: .messages) var app2: DumbApp?
    @Parameter(title: "3rd", default: .maps) var app3: DumbApp?
    @Parameter(title: "4th", default: .music) var app4: DumbApp?
    @Parameter(title: "5th", default: .calendar) var app5: DumbApp?
    @Parameter(title: "6th", default: .notes) var app6: DumbApp?
    @Parameter(title: "7th", default: .hub) var app7: DumbApp?
    @Parameter(title: "8th") var app8: DumbApp?

    init() {}

    var apps: [DumbApp] { [app1, app2, app3, app4, app5, app6, app7, app8].compactMap { $0 } }
}

struct DumbLauncherEntry: TimelineEntry {
    var date: Date
    var apps: [DumbApp]
}

private struct DumbLauncherProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> DumbLauncherEntry {
        DumbLauncherEntry(date: .now, apps: [.phone, .messages, .maps, .music, .calendar, .notes, .hub])
    }

    func snapshot(for configuration: DumbLauncherIntent, in context: Context) async -> DumbLauncherEntry {
        DumbLauncherEntry(date: .now, apps: configuration.apps)
    }

    func timeline(for configuration: DumbLauncherIntent, in context: Context) async -> Timeline<DumbLauncherEntry> {
        Timeline(entries: [DumbLauncherEntry(date: .now, apps: configuration.apps)], policy: .never)
    }
}

struct DumbLauncherWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "DumbLauncherWidget", intent: DumbLauncherIntent.self,
                               provider: DumbLauncherProvider()) { entry in
            DumbLauncherView(entry: entry)
                .containerBackground(.black, for: .widget)
        }
        .configurationDisplayName("Dumb Phone apps")
        .description("Your few apps as plain words. Hold it and choose Edit Widget to pick them.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

private struct DumbLauncherView: View {
    var entry: DumbLauncherEntry
    @Environment(\.widgetFamily) private var family

    private var shown: [DumbApp] { Array(entry.apps.prefix(family == .systemLarge ? 8 : 4)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if shown.isEmpty {
                Text("Hold to pick apps").font(.system(size: 22, weight: .light)).foregroundStyle(.white.opacity(0.6))
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { _, app in
                // A widget's link always opens the hub first (the open-URL intent did nothing at all for
                // another app's scheme). The hub passes it straight on; see HubApp's onOpenURL.
                Link(destination: app.url) {
                    Text(app.name)
                        .font(.system(size: family == .systemLarge ? 30 : 24, weight: .light))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: Clock

struct DumbClockEntry: TimelineEntry {
    var date: Date
    var glance: BrickGlance?
}

private struct DumbClockProvider: TimelineProvider {
    func placeholder(in context: Context) -> DumbClockEntry { DumbClockEntry(date: .now, glance: nil) }

    func getSnapshot(in context: Context, completion: @escaping (DumbClockEntry) -> Void) {
        completion(DumbClockEntry(date: .now, glance: BrickGlance.read()))
    }

    /// One entry a minute for the next hour, so the time reads like a clock rather than a timer.
    func getTimeline(in context: Context, completion: @escaping (Timeline<DumbClockEntry>) -> Void) {
        let glance = BrickGlance.read()
        let cal = Calendar.current
        let minute = cal.dateInterval(of: .minute, for: .now)?.start ?? .now
        let entries = (0..<60).compactMap { i in
            cal.date(byAdding: .minute, value: i, to: minute).map { DumbClockEntry(date: $0, glance: glance) }
        }
        completion(Timeline(entries: entries, policy: .atEnd))
    }
}

struct DumbClockWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DumbClockWidget", provider: DumbClockProvider()) { entry in
            DumbClockView(entry: entry)
                .containerBackground(.black, for: .widget)
        }
        .configurationDisplayName("Dumb Phone clock")
        .description("The time and date, big and plain, and whether Dumb Phone is on.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct DumbClockView: View {
    var entry: DumbClockEntry
    @Environment(\.widgetFamily) private var family

    private var status: String? {
        guard let g = entry.glance, g.isBlocking else { return nil }
        return g.profileName ?? "Bricked"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.date.formatted(.dateTime.hour().minute()))
                .font(.system(size: family == .systemSmall ? 46 : 64, weight: .thin))
                .monospacedDigit()
                .minimumScaleFactor(0.6)
                .lineLimit(1)
            Text(entry.date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(.white.opacity(0.6))
            Spacer(minLength: 0)
            if let status {
                Text(status).font(.system(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.45))
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(URL(string: "clock-worldclock://"))
    }
}
