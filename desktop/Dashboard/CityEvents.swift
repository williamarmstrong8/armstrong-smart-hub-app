import SwiftUI

/// Something to do in New York that Muse found, as /api/mobile/events sends it.
struct CityEvent: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let type: String
    let start: Double
    let place: String
    let price: String
    let url: String?
    /// What happens there. Events from before Dec 22 have only why he might like them.
    let summary: String?
    let why: String?
    let image: String?
    var pick: String?

    /// In New York's time, wherever this Mac is.
    var when: String {
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()
        style.timeZone = TimeZone(identifier: "America/New_York")!
        return Date(timeIntervalSince1970: start / 1000).formatted(style)
    }
    var site: String { let host = link?.host() ?? "Open"; return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    var link: URL? { Self.web(url) }
    var photo: URL? { Self.web(image) }
    private static func web(_ s: String?) -> URL? { s.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil } }
}

struct CityEvents: Decodable, Equatable {
    var events: [CityEvent]
    var liked: Int
    var passed: Int
}

/// The Events page: like or pass, and Muse hears it the next time it looks.
struct CityEventsPanel: View {
    let found: CityEvents?
    @EnvironmentObject private var desk: DeskModel
    @State private var showsPassed = false

    var body: some View {
        if let found { list(found) } else { Waiting(error: desk.eventsError) }
    }

    private func list(_ found: CityEvents) -> some View {
        let passed = found.events.filter { $0.pick == "pass" }, rest = found.events.filter { $0.pick != "pass" }
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("Out in New York").font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Caption(found.liked + found.passed == 0 ? "Like or pass, and Muse learns what you enjoy" : "\(found.liked) liked, \(found.passed) passed. Muse learns from these")
                Spacer()
                if !passed.isEmpty { Button(showsPassed ? "Hide passed" : "Show passed (\(passed.count))") { withAnimation(Glass.open) { showsPassed.toggle() } }.buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(.secondary) }
            }
            if let e = desk.eventsError { Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.bad) }
            if rest.isEmpty { Caption(passed.isEmpty ? "Muse hasn't found any yet. It looks on Mondays, Tuesdays and Wednesdays." : "Nothing left to rate.") }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 14, alignment: .top)], spacing: 14) {
                ForEach(rest + (showsPassed ? passed : [])) { card($0) }
            }
        }
        .panel()
    }

    private func card(_ e: CityEvent) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            photo(e)
            words(e).padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.primary.opacity(0.05)).clipShape(.rect(cornerRadius: 20))
        .opacity(e.pick == "pass" ? 0.6 : 1)
    }

    /// The event's own picture, or a ticket where there isn't one.
    private func photo(_ e: CityEvent) -> some View {
        Color.primary.opacity(0.06).frame(height: 150).overlay {
            AsyncImage(url: e.photo, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
                if let image = phase.image { image.resizable().scaledToFill() }
                else { Image(systemName: "ticket").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary) }
            }
        }
        .clipped().accessibilityHidden(true)
    }

    private func words(_ e: CityEvent) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Caption([e.when, e.price].joined(separator: " · "))
            Text(e.title).font(.system(size: 15, weight: .medium)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Caption([e.type.capitalized, e.place].filter { !$0.isEmpty }.joined(separator: " · "))
            Text(e.summary ?? e.why ?? "").font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(7).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                choice(e, "like", "hand.thumbsup", "Like")
                choice(e, "pass", "hand.thumbsdown", "Pass")
                Spacer()
                if let link = e.link { Link(destination: link) { Text(e.site).lineLimit(1).truncationMode(.middle) }.font(.system(size: 12.5)).help(link.absoluteString) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func choice(_ e: CityEvent, _ pick: String, _ symbol: String, _ label: String) -> some View {
        let on = e.pick == pick
        return Button { withAnimation(Glass.open) { desk.rate(e, pick) } } label: {
            Label(label, systemImage: on ? symbol + ".fill" : symbol).font(.system(size: 12.5, weight: .medium)).foregroundStyle(on ? .white : .primary)
                .padding(.horizontal, 11).padding(.vertical, 6).background(on ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.08)), in: .capsule).contentShape(.capsule)
        }
        .buttonStyle(.plain).accessibilityLabel("\(label) \(e.title)").accessibilityAddTraits(on ? .isSelected : [])
    }
}
