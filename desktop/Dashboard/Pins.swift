import Foundation
import SwiftUI

/// Something you put up so you don't forget it: a text to get back to, or a thing to do.
struct Pin: Codable, Identifiable, Equatable {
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
}

@MainActor
final class PinsModel: ObservableObject {
    @Published private(set) var all: [Pin] = []
    @Published private(set) var problem: String?
    private let messages: MessagesModel
    private let file: URL

    init(messages: MessagesModel) {
        self.messages = messages
        file = messages.testFile.map { URL(fileURLWithPath: $0 + ".pins.json") } ?? URL.applicationSupportDirectory.appending(path: "Armstrong Hub/pins.json")
        load()
    }

    /// What's open in your order, then what you finished today.
    var shown: [Pin] { all.filter { $0.done == nil } + all.filter { $0.done != nil } }
    func pin(for c: Conversation) -> Pin? { all.first { $0.conversation == c.id && $0.done == nil } }

    // MARK: Changing

    func add(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        change { $0.insert(Pin(text: text), at: 0) }
    }

    func add(_ c: Conversation, saying text: String? = nil) {
        change { list in
            list.removeAll { $0.conversation == c.id }
            list.insert(Pin(text: text ?? c.preview, conversation: c.id, name: messages.name(c), message: c.last), at: 0)
        }
    }

    func edit(_ id: UUID, _ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { remove(id) } else { set(id) { $0.text = text } }
    }
    func setDone(_ id: UUID, _ done: Bool) {
        set(id) {
            $0.done = done ? Date() : nil
            // Put back up, it waits for a reply newer than the ones there now.
            if !done, let c = $0.conversation { $0.message = messages.conversations?.first { $0.id == c }?.last ?? $0.message }
        }
    }
    func give(_ id: UUID, to agent: String) { set(id) { $0.given = agent } }
    func remove(_ id: UUID) { change { $0.removeAll { $0.id == id } } }

    /// Puts one pin where another is.
    func move(_ id: UUID, to other: UUID) {
        guard id != other, let from = all.firstIndex(where: { $0.id == id }), let to = all.firstIndex(where: { $0.id == other }) else { return }
        change { $0.insert($0.remove(at: from), at: to) }
    }

    /// A text you've answered, from here or your phone, is done. Yesterday's finished pins come down.
    func refresh() {
        var next = all.filter { $0.done.map(Calendar.current.isDateInToday) ?? true }
        for i in next.indices where next[i].done == nil {
            guard let id = next[i].conversation, let c = messages.conversations?.first(where: { $0.id == id }) else { continue }
            if c.mine, c.last > next[i].message, c.preview != "Reacted to a message" { next[i].done = Date() }
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "pin.fill").font(.system(size: 12)).foregroundStyle(.secondary).rotationEffect(.degrees(35))
                    TextField("Pin something to do…", text: $text).textFieldStyle(.plain).font(.system(size: 14.5)).onSubmit { pins.add(text); text = "" }
                }
                .padding(.horizontal, 16).frame(height: 42).glassEffect(.regular.interactive(), in: .capsule)
                Button { choosing = true } label: {
                    Label("Pin a text", systemImage: "message").font(.system(size: 13.5, weight: .medium)).padding(.horizontal, 16).frame(height: 42).contentShape(.capsule)
                }
                .buttonStyle(.plain).glassEffect(.regular.interactive(), in: .capsule)
                .popover(isPresented: $choosing, arrowEdge: .bottom) { TextPicker { choosing = false } }
            }
            if let problem = pins.problem { Label(problem, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.bad) }
            if pins.all.isEmpty {
                Text("Nothing pinned. Put up a text you owe someone or a thing to do, then drag it onto an agent to hand it over.")
                    .font(.system(size: 13.5)).lineSpacing(3).foregroundStyle(.secondary).frame(maxWidth: 380, alignment: .leading)
                    .padding(18).glassEffect(.regular, in: .rect(cornerRadius: 22))
            } else {
                Loose { ForEach(pins.shown) { PinNote(pin: $0) } }
            }
        }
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
                        TimelineView(.everyMinute) { _ in Caption(pin.done == nil ? "Pinned \(pin.at.ago)" : "Answered") }
                    }
                    Spacer(minLength: 0)
                    giver
                    check
                }
                Text(pin.text).font(.system(size: 13.5)).lineSpacing(2).lineLimit(4).foregroundStyle(.primary.opacity(0.78))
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
                Button { desk.talk(to: spot); if desk.hasConversation { desk.openChat() } } label: {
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
            guard let id = items.first.flatMap(DeskModel.pinned) else { return false }
            pins.move(id, to: pin.id)
            return true
        } isTargeted: { target = $0 }
        .contextMenu {
            Button(pin.conversation == nil ? "Edit" : "Open the conversation", action: open)
            Button(pin.done == nil ? "Mark done" : "Put back up") { pins.setDone(pin.id, pin.done == nil) }
            if pin.done == nil { Menu("Give to") { give } }
            Divider()
            Button("Take down", role: .destructive) { pins.remove(pin.id) }
        }
        .accessibilityElement(children: .contain)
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

/// Recent conversations to pin, the ones where they wrote last first.
private struct TextPicker: View {
    let close: () -> Void
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var pins: PinsModel
    @EnvironmentObject private var messages: MessagesModel
    @State private var search = ""

    var body: some View {
        let agents = Set(desk.board.agents.map(\.id) + [desk.instinct.handle].compactMap { $0 })
        let open = (messages.conversations ?? []).filter { c in
            !agents.contains(c.id) && pins.pin(for: c) == nil && (search.isEmpty || messages.name(c).localizedStandardContains(search) || c.preview.localizedStandardContains(search))
        }
        VStack(alignment: .leading, spacing: 10) {
            if messages.problem == .denied {
                Text("Connect Messages first, so your texts can be pinned.").font(.system(size: 13))
                Button("Open Messages") { close(); desk.open(.messages) }.buttonStyle(.glassProminent).tint(Glass.accent)
            } else {
                TextField("Find a conversation", text: $search).textFieldStyle(.roundedBorder)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach((open.filter { !$0.mine } + open.filter(\.mine)).prefix(40)) { c in
                            Button { pins.add(c); close() } label: {
                                HStack(spacing: 10) {
                                    Face(conversation: c, size: 32)
                                    VStack(alignment: .leading, spacing: 1) { Text(messages.name(c)).font(.system(size: 13, weight: .medium)).lineLimit(1); Caption((c.mine ? "You: " : "") + c.preview) }
                                    Spacer(minLength: 6)
                                    Text(c.at.ago).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 5).contentShape(.rect)
                            }
                            .buttonStyle(.plain).accessibilityLabel("Pin \(messages.name(c))")
                        }
                        if open.isEmpty { Caption("No conversations to pin.").padding(.vertical, 8) }
                    }
                }
                .frame(height: 320)
            }
        }
        .padding(16).frame(width: 360)
    }
}
