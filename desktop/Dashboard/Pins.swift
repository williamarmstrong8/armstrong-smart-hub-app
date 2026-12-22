import Foundation
import SwiftUI

/// Something up so you don't forget it: a text to get back to, a thing to do, or anything else in the app.
struct Pin: Codable, Identifiable, Equatable {
    /// What a pin that isn't a text or a to-do points at.
    struct Thing: Codable, Equatable {
        enum Kind: String, Codable { case link, file, project, session, event, title, reply }
        let kind: Kind
        /// Its address, path or id. For an agent's reply, the agent.
        let id: String
        var starts: Date?
        /// An event comes down once it's over.
        var ends: Date?
        var allDay: Bool?
    }
    var id = UUID()
    var text: String
    /// For a text: whose conversation it is, their name, and the newest message there when you pinned it.
    var conversation: String?
    var name: String?
    var message: Int64 = 0
    var at = Date()
    var done: Date?
    /// The agent you handed it to.
    var given: String?
    var thing: Thing?
    /// It went up by itself, because you hadn't opened the text for two days.
    var auto: Bool?
}

extension Pin.Thing {
    init(project p: Project) { self.init(kind: .project, id: p.id) }
    init(session s: AgentSession) { self.init(kind: .session, id: s.id) }
    init(title t: Title) { self.init(kind: .title, id: t.id) }
    // Every day of a repeating event has the same id.
    init(event e: CalendarEvent) { self.init(kind: .event, id: "\(e.id)@\(Int(e.start.timeIntervalSince1970))", starts: e.start, ends: e.end, allDay: e.allDay) }
}

extension CalendarEvent { var when: String { Pin.Thing(event: self).when } }
extension Pin.Thing {
    /// "Today", "Tue 7:30 PM".
    var when: String {
        guard let starts else { return "" }
        let today = Calendar.current.isDateInToday(starts), day = today ? "Today" : starts.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        return allDay == true ? day : "\(day), \(starts.formatted(date: .omitted, time: .shortened))"
    }
}

@MainActor
final class PinsModel: ObservableObject {
    /// An unopened text goes up after this long.
    static let patience: TimeInterval = 2 * 86400
    /// The most of those shown before you ask for the rest.
    static let few = 6
    @Published private(set) var all: [Pin] = []
    @Published private(set) var problem: String?
    private let messages: MessagesModel
    private let file: URL
    /// The agents you text: what they say isn't a text to get back to.
    var agents: () -> Set<String> = { [] }
    /// The newest message in each conversation when you took its pin down or checked it off, so it doesn't go straight back up.
    private var letGo = UserDefaults.standard.dictionary(forKey: "desk.pinsLetGo") as? [String: Int64] ?? [:]

    init(messages: MessagesModel) {
        self.messages = messages
        file = messages.testFile.map { URL(fileURLWithPath: $0 + ".pins.json") } ?? URL.applicationSupportDirectory.appending(path: "Armstrong Hub/pins.json")
        if messages.testFile != nil { letGo = [:] }
        load()
    }

    /// What's open in your order, then what you finished today.
    var shown: [Pin] { all.filter { $0.done == nil } + all.filter { $0.done != nil } }
    func pin(for c: Conversation) -> Pin? { all.first { $0.conversation == c.id && $0.done == nil && $0.auto != true } }
    func pin(for t: Pin.Thing) -> Pin? { all.first { $0.thing?.kind == t.kind && $0.thing?.id == t.id && $0.done == nil && t.kind != .reply } }

    // MARK: Changing

    func add(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        // A web address on its own is a link to open.
        if !text.contains(where: \.isWhitespace), let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil { return add(url: url) }
        change { $0.insert(Pin(text: text), at: 0) }
    }

    func add(url: URL) {
        if url.isFileURL { return add(Pin.Thing(kind: .file, id: url.path), FileManager.default.displayName(atPath: url.path)) }
        guard ["http", "https"].contains(url.scheme?.lowercased()), let host = url.host() else { return }
        let path = url.path.split(separator: "/").last.map { " / " + $0.replacingOccurrences(of: "-", with: " ") } ?? ""
        add(Pin.Thing(kind: .link, id: url.absoluteString), (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + path)
    }

    func add(_ thing: Pin.Thing, _ text: String) {
        change { list in
            if thing.kind != .reply { list.removeAll { $0.thing?.kind == thing.kind && $0.thing?.id == thing.id } }
            list.insert(Pin(text: text, thing: thing), at: 0)
        }
    }

    func add(_ c: Conversation, saying text: String? = nil) {
        change { list in
            list.removeAll { $0.conversation == c.id }
            list.insert(Pin(text: text ?? c.preview, conversation: c.id, name: known(c), message: c.last), at: 0)
        }
    }

    func edit(_ id: UUID, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { remove(id) } else { set(id) { $0.text = text } }
    }
    func setDone(_ id: UUID, _ done: Bool) {
        if done { release(id) }
        set(id) {
            $0.done = done ? Date() : nil
            if !done { $0.auto = nil }
            // Put back up, it waits for a reply newer than the ones there now.
            if !done, let c = $0.conversation { $0.message = messages.conversations?.first { $0.id == c }?.last ?? $0.message }
        }
    }
    func give(_ id: UUID, to agent: String) { set(id) { $0.given = agent } }
    func remove(_ id: UUID) { release(id); change { $0.removeAll { $0.id == id } } }
    /// Keeps a text that went up by itself, even once you've opened it.
    func keep(_ id: UUID) { set(id) { $0.auto = nil } }
    private func release(_ id: UUID) {
        guard let c = all.first(where: { $0.id == id })?.conversation, let last = messages.conversations?.first(where: { $0.id == c })?.last else { return }
        letGo[c] = last
        if messages.testFile == nil { UserDefaults.standard.set(letGo, forKey: "desk.pinsLetGo") }
    }

    /// Puts one pin where another is.
    func move(_ id: UUID, to other: UUID) {
        guard id != other, let from = all.firstIndex(where: { $0.id == id }), let to = all.firstIndex(where: { $0.id == other }) else { return }
        change { $0.insert($0.remove(at: from), at: to) }
    }

    /// Nil for a bare number, which is written out where it's shown.
    private func known(_ c: Conversation) -> String? { c.group || c.title != nil || messages.person(c.id) != nil ? messages.name(c) : nil }

    private var looking = false
    /// A text you've answered, from here or your phone, is done, and so is an event that's over. Texts you haven't opened
    /// in two days go up, and come down once you open them. Yesterday's finished pins come down.
    func refresh() async {
        guard !looking else { return }
        looking = true
        defer { looking = false }
        let conversations = messages.conversations ?? [], agents = agents()
        var answered = Set<UUID>(), waiting: [Pin] = [], opened = Set<String>()
        for pin in all where pin.done == nil {
            guard let c = conversations.first(where: { $0.id == pin.conversation }) else { continue }
            // Any reply since counts, even when they've written again after it.
            if c.last > pin.message, await messages.answered(c, after: pin.message) == true { answered.insert(pin.id) }
            else if messages.unopened(c) == nil { opened.insert(c.id) }
        }
        if messages.named {
            for c in conversations where !c.mine && !agents.contains(c.id) && c.last > letGo[c.id] ?? 0 && !all.contains(where: { $0.conversation == c.id }) {
                guard let first = messages.unopened(c), first.at < Date().addingTimeInterval(-Self.patience), await messages.knows(c) else { continue }
                // Answered from the notification, so it was never opened.
                guard await messages.answered(c, after: first.id) == false else { continue }
                waiting.append(Pin(text: c.preview, conversation: c.id, name: known(c), message: c.last, at: first.at, auto: true))
            }
        }
        // You may have changed something while the texts were read, so this starts from what's up now.
        var next = all.filter { $0.done.map(Calendar.current.isDateInToday) ?? true }
        next.removeAll { p in p.auto == true && p.done == nil && p.given == nil && !answered.contains(p.id) && p.conversation.map(opened.contains) == true }
        for i in next.indices where next[i].done == nil {
            if answered.contains(next[i].id) || next[i].thing?.ends.map({ $0 < Date() }) == true { next[i].done = Date() }
            else if next[i].auto == true, let c = conversations.first(where: { $0.id == next[i].conversation }) { next[i].text = c.preview }
        }
        next += waiting.filter { w in !next.contains { $0.conversation == w.conversation } && letGo[w.conversation!] ?? 0 < w.message }
        if next != all { change { $0 = next } }
    }

    private func set(_ id: UUID, _ edit: (inout Pin) -> Void) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        change { edit(&$0[i]) }
    }
    private func change(_ edit: (inout [Pin]) -> Void) {
        var next = all
        edit(&next)
        withAnimation(Glass.open) { all = next }
        save()
    }

    // MARK: Saving

    private func load() {
        guard let data = try? Data(contentsOf: file) else { return }
        if let saved = try? JSONDecoder().decode([Pin].self, from: data) { all = saved } else {
            // Keep a file this version can't read instead of writing over it.
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
        }
    }
    private func save() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            problem = nil
        } catch { problem = "Your pins couldn't be saved: \(error.localizedDescription)" }
    }
}

// MARK: The board of pins

struct PinBoard: View {
    @EnvironmentObject private var pins: PinsModel
    @State private var text = ""
    @State private var choosing = false
    @State private var every = false
    @State private var target = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "pin.fill").font(.system(size: 12)).foregroundStyle(.secondary).rotationEffect(.degrees(35))
                    TextField("Pin a to-do or a link…", text: $text).textFieldStyle(.plain).font(.system(size: 14.5)).onSubmit { pins.add(text); text = "" }
                }
                .padding(.horizontal, 16).frame(height: 42).glassEffect(.regular.interactive(), in: .capsule)
                Button { choosing = true } label: {
                    Label("Pin…", systemImage: "plus").font(.system(size: 13.5, weight: .medium)).padding(.horizontal, 16).frame(height: 42).contentShape(.capsule)
                }
                .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .capsule)
                .popover(isPresented: $choosing, arrowEdge: .bottom) { PinPicker { choosing = false } }
            }
            if let problem = pins.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.bad) }
            if pins.all.isEmpty {
                Text("Nothing pinned. Put up a to-do, a text, an event, a project, or drop a file or link here. Texts you haven't opened in two days show up by themselves.")
                    .font(.system(size: 13.5)).lineSpacing(3).foregroundStyle(.secondary).frame(maxWidth: 380, alignment: .leading)
                    .padding(18).glassEffect(.regular, in: .rect(cornerRadius: 22))
            } else {
                let waiting = pins.all.filter { $0.auto == true && $0.done == nil }, folded = every ? [] : Set(waiting.dropFirst(PinsModel.few).map(\.id))
                Loose { ForEach(pins.shown.filter { !folded.contains($0.id) }) { PinNote(pin: $0) } }
                if waiting.count > PinsModel.few {
                    Button(every ? "Show fewer" : "\(waiting.count - PinsModel.few) more unopened texts") { withAnimation(Glass.open) { every.toggle() } }.buttonStyle(.glass).controlSize(.large)
                }
            }
        }
        .contentShape(.rect)
        .overlay { if target { RoundedRectangle(cornerRadius: 24).stroke(Glass.accent, lineWidth: 2).padding(-8) } }
        .dropDestination(for: URL.self) { urls, _ in urls.reversed().forEach(pins.add(url:)); return !urls.isEmpty } isTargeted: { target = $0 }
    }
}

/// Notes of any height, each under the shortest column.
struct Loose: Layout {
    var minimum: CGFloat = 225
    var gap: CGFloat = 14

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 700
        return CGSize(width: width, height: frames(width, subviews).map(\.maxY).max() ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, f) in zip(subviews, frames(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX + f.minX, y: bounds.minY + f.minY), proposal: ProposedViewSize(f.size))
        }
    }
    private func frames(_ width: CGFloat, _ views: Subviews) -> [CGRect] {
        let columns = max(1, Int((width + gap) / (minimum + gap))), unit = (width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        var bottoms = [CGFloat](repeating: 0, count: columns)
        return views.map { view in
            let at = bottoms.indices.min { bottoms[$0] < bottoms[$1] }!
            let height = view.sizeThatFits(ProposedViewSize(width: unit, height: nil)).height
            defer { bottoms[at] += height + gap }
            return CGRect(x: CGFloat(at) * (unit + gap), y: bottoms[at], width: unit, height: height)
        }
    }
}

private struct PinNote: View {
    let pin: Pin
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var pins: PinsModel
    @EnvironmentObject private var messages: MessagesModel
    @EnvironmentObject private var board: BoardModel
    @State private var editing = false
    @State private var draft = ""
    @State private var target = false
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let id = pin.conversation {
                HStack(spacing: 10) {
                    FaceCircle(photo: messages.photo(id), name: pin.name, size: 34)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(pin.name ?? People.pretty(id)).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        TimelineView(.everyMinute) { _ in Caption(pin.done != nil ? "Done" : pin.auto == true ? "Unopened since \(Self.day(pin.at))" : "Pinned \(pin.at.ago)") }
                    }
                    Spacer(minLength: 0)
                    giver
                    check
                }
                Text(pin.text).font(.system(size: 13.5)).lineSpacing(2).lineLimit(4).foregroundStyle(.primary.opacity(0.78))
            } else if let thing = pin.thing {
                HStack(spacing: 10) {
                    ThingIcon(thing: thing)
                    VStack(alignment: .leading, spacing: 1) {
                        if thing.kind != .reply { Text(pin.text).font(.system(size: 14, weight: .semibold)).lineLimit(2) }
                        else { Text(desk.spot(thing.id)?.name ?? "An agent").font(.system(size: 14, weight: .semibold)) }
                        TimelineView(.everyMinute) { _ in Caption(pin.done != nil ? "Done" : about(thing)) }
                    }
                    Spacer(minLength: 0)
                    giver
                    check
                }
                if thing.kind == .reply { Text(pin.text).font(.system(size: 13.5)).lineSpacing(2).lineLimit(6).foregroundStyle(.primary.opacity(0.78)) }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    check
                    if editing {
                        TextField("To do", text: $draft, axis: .vertical).textFieldStyle(.plain).focused($typing).onSubmit(save)
                            .onChange(of: typing) { if !typing { save() } }
                    } else {
                        Text(pin.text).strikethrough(pin.done != nil).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    giver
                }
                .font(.system(size: 15, weight: .medium))
            }
            if pin.done == nil, let spot = pin.given.flatMap(desk.spot) {
                Button { desk.talk(to: spot); if desk.hasConversation, spot.own != .muse { desk.openChat() } } label: {
                    HStack(spacing: 6) { SpotFace(spot: spot, size: 18); Text("With \(spot.name)").font(.system(size: 12, weight: .medium)) }.contentShape(.rect)
                }
                .buttonStyle(.plain).help("Open the chat with \(spot.name)")
            }
        }
        .opacity(pin.done == nil ? 1 : 0.5)
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect(cornerRadius: 22))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
        .overlay { if target { RoundedRectangle(cornerRadius: 22).stroke(Glass.accent, lineWidth: 2) } }
        .onTapGesture(perform: open)
        .draggable(DeskModel.payload(pin)) {
            Text(pin.name ?? pin.text).font(.system(size: 13, weight: .medium)).lineLimit(1).padding(.horizontal, 14).padding(.vertical, 9).background(.regularMaterial, in: .capsule)
        }
        .dropDestination(for: String.self) { items, _ in
            guard let text = items.first else { return false }
            guard let id = DeskModel.pinned(text) else { pins.add(text); return true }
            pins.move(id, to: pin.id)
            return true
        } isTargeted: { target = $0 }
        .contextMenu {
            Button(pin.conversation != nil ? "Open the conversation" : pin.thing != nil ? "Open" : "Edit", action: open)
            if pin.auto == true, pin.done == nil { Button("Keep after I open it") { pins.keep(pin.id) } }
            Button(pin.done == nil ? "Mark done" : "Put back up") { pins.setDone(pin.id, pin.done == nil) }
            if pin.done == nil { Menu("Give to") { give } }
            Divider()
            Button("Take down", role: .destructive) { pins.remove(pin.id) }
        }
        .accessibilityElement(children: .contain)
    }

    private static func day(_ at: Date) -> String {
        Date().timeIntervalSince(at) < 6 * 86400 ? at.formatted(.dateTime.weekday(.abbreviated)) : at.formatted(.dateTime.month(.abbreviated).day())
    }
    /// How it's going now, not when it was pinned.
    private func about(_ t: Pin.Thing) -> String {
        switch t.kind {
        case .link: return "Link"
        case .file: return FileManager.default.fileExists(atPath: t.id) ? URL(fileURLWithPath: t.id).deletingLastPathComponent().lastPathComponent : "Moved or deleted"
        case .event: return t.when
        case .project: return desk.projects?.first { $0.id == t.id }.map { "Changed \($0.last.ago)" } ?? "Project"
        case .session: return desk.sessions?.first { $0.id == t.id }.map { $0.state == .working ? "Claude is working" : $0.state == .needsYou ? "Needs you" : "Finished \($0.at.ago)" } ?? "Claude session"
        case .title: return desk.titles?.first { $0.id == t.id }.map { $0.ready ? "Ready to watch" : $0.stage.capitalized } ?? "Movies & TV"
        case .reply: return "Said \(pin.at.ago)"
        }
    }

    private var check: some View {
        Button { pins.setDone(pin.id, pin.done == nil) } label: {
            Image(systemName: pin.done == nil ? "circle" : "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(pin.done == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Glass.accent)).contentShape(.circle)
        }
        .buttonStyle(.plain).help(pin.done == nil ? "Mark done" : "Put back up").accessibilityLabel(pin.done == nil ? "Mark done" : "Put back up")
    }

    @ViewBuilder private var giver: some View {
        if pin.done == nil {
            Menu { give } label: { Image(systemName: "arrow.turn.up.right").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).frame(width: 22, height: 20).contentShape(.rect) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("Give to an agent").accessibilityLabel("Give to an agent")
        }
    }

    @ViewBuilder private var give: some View {
        ForEach(desk.spots) { s in Button("\(s.name): \(s.role.lowercased())") { desk.hand(pin, to: s) } }
    }

    private func open() {
        if pin.conversation != nil { return desk.openText(pin) }
        if let thing = pin.thing { return desk.open(thing) }
        guard pin.done == nil, !editing else { return }
        draft = pin.text
        editing = true
        typing = true
    }
    private func save() {
        guard editing else { return }
        editing = false
        pins.edit(pin.id, draft)
    }
}

/// Anything here that can go up, by kind, with what's most likely first.
private struct PinPicker: View {
    enum Shelf: String, CaseIterable { case texts = "Texts", calendar = "Calendar", projects = "Projects", claude = "Claude", movies = "Movies" }
    let close: () -> Void
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var pins: PinsModel
    @EnvironmentObject private var messages: MessagesModel
    @State private var shelf = Shelf.texts
    @State private var search = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("What to pin", selection: $shelf) { ForEach(Shelf.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented).labelsHidden()
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            ScrollView { LazyVStack(alignment: .leading, spacing: 2) { rows } }.frame(height: 320)
            Button("Choose a file…", action: chooseFile).buttonStyle(.glass)
        }
        .padding(16).frame(width: 400)
    }

    @ViewBuilder private var rows: some View {
        switch shelf {
        case .texts:
            if messages.problem == .denied {
                Text("Connect Messages first, so your texts can be pinned.").font(.system(size: 13))
                Button("Open Messages") { close(); desk.open(.messages) }.buttonStyle(.glassProminent).tint(Glass.accent)
            } else {
                let agents = pins.agents()
                let open = (messages.conversations ?? []).filter { !agents.contains($0.id) && pins.pin(for: $0) == nil && (fits(messages.name($0)) || fits($0.preview)) }
                ForEach((open.filter { !$0.mine } + open.filter(\.mine)).prefix(40)) { c in
                    row(messages.name(c), (c.mine ? "You: " : "") + c.preview, c.at.ago) { Face(conversation: c, size: 32) } pin: { pins.add(c) }
                }
                if open.isEmpty { none }
            }
        case .calendar:
            let events = (desk.week ?? []).filter { $0.end > Date() && fits($0.title) && pins.pin(for: .init(event: $0)) == nil }
            ForEach(Array(events.prefix(40).enumerated()), id: \.offset) { _, e in
                row(e.title, e.when) { Capsule().fill(e.color).frame(width: 4, height: 30).frame(width: 32) } pin: { pins.add(.init(event: e), e.title) }
            }
            if events.isEmpty { none }
        case .projects:
            let projects = (desk.projects ?? []).filter { fits($0.name) && pins.pin(for: .init(project: $0)) == nil }
            ForEach(projects) { p in row(p.name, p.commits.first?.message ?? "", p.last.ago) { ProjectIcon(project: p, size: 32) } pin: { pins.add(.init(project: p), p.name) } }
            if projects.isEmpty { none }
        case .claude:
            let sessions = (desk.sessions ?? []).filter { fits($0.title) && pins.pin(for: .init(session: $0)) == nil }
            ForEach(sessions) { s in row(s.title, s.detail ?? s.project, s.at.ago) { Orb(agent: .claude, size: 28).frame(width: 32) } pin: { pins.add(.init(session: s), s.title) } }
            if sessions.isEmpty { none }
        case .movies:
            let titles = (desk.titles ?? []).filter { fits($0.name) && pins.pin(for: .init(title: $0)) == nil }
            ForEach(titles) { t in row(t.name, t.ready ? "Ready to watch" : t.stage.capitalized) { Poster(url: t.poster, width: 28).frame(width: 32) } pin: { pins.add(.init(title: t), t.name) } }
            if titles.isEmpty { none }
        }
    }
    private var none: some View { Caption(search.isEmpty ? "Nothing to pin here." : "Nothing matches “\(search)”.").padding(.vertical, 8) }
    private func fits(_ s: String) -> Bool { search.isEmpty || s.localizedStandardContains(search) }

    private func row(_ title: String, _ note: String, _ when: String = "", @ViewBuilder _ icon: () -> some View, pin: @escaping () -> Void) -> some View {
        let icon = icon()
        return Button { pin(); close() } label: {
            HStack(spacing: 10) {
                icon
                VStack(alignment: .leading, spacing: 1) { Text(title).font(.system(size: 13, weight: .medium)).lineLimit(1); Caption(note) }
                Spacer(minLength: 6)
                Text(when).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize()
            }
            .padding(.vertical, 5).contentShape(.rect)
        }
        .buttonStyle(.plain).accessibilityLabel("Pin \(title)")
    }

    private func chooseFile() {
        close()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Pin"
        if panel.runModal() == .OK { panel.urls.reversed().forEach(pins.add(url:)) }
    }
}

/// In a right-click menu: puts this up at home, or takes it down.
struct PinItem: View {
    let thing: Pin.Thing
    let text: String
    @EnvironmentObject private var pins: PinsModel
    init(_ thing: Pin.Thing, _ text: String) { self.thing = thing; self.text = text }
    var body: some View {
        let pin = pins.pin(for: thing)
        Button(pin == nil ? "Pin to home" : "Unpin", systemImage: pin == nil ? "pin" : "pin.slash") { if let pin { pins.remove(pin.id) } else { pins.add(thing, text) } }
    }
}

/// What a pinned thing looks like, small.
private struct ThingIcon: View {
    let thing: Pin.Thing
    @EnvironmentObject private var desk: DeskModel
    var body: some View {
        Group {
            switch thing.kind {
            case .link: symbol("link")
            case .event: symbol("calendar")
            case .file: Image(nsImage: NSWorkspace.shared.icon(forFile: thing.id)).resizable().scaledToFit()
            case .session: Orb(agent: .claude, size: 32)
            case .project: if let p = desk.projects?.first(where: { $0.id == thing.id }) { ProjectIcon(project: p, size: 34) } else { symbol("folder") }
            case .title: if let t = desk.titles?.first(where: { $0.id == thing.id }) { Poster(url: t.poster, width: 32) } else { symbol("film") }
            case .reply: if let s = desk.spot(thing.id) { SpotFace(spot: s, size: 34) } else { symbol("bubble.left") }
            }
        }
        .frame(width: 34).frame(minHeight: 34).accessibilityHidden(true)
    }
    private func symbol(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary).frame(width: 34, height: 34).background(.primary.opacity(0.08), in: .rect(cornerRadius: 9))
    }
}
