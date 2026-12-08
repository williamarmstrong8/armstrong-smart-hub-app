import SwiftUI

/// The to-do list, on Home under the habits: plain check rows and a field to add one, no card
/// or title. Checking one strikes it through over two seconds, bursts confetti at the end of the
/// line, then the item leaves the list. Long-press an item to delete it.
struct TodoSection: View {
    @Environment(AppSession.self) private var session
    /// Owned by the page, so pull to refresh and coming back to the app reload it with the calendar.
    @Binding var items: [TodoItem]?
    @State private var draft = ""
    @State private var error: String?
    @FocusState private var adding: Bool
    /// Changes sent and not answered yet; the hub's list only replaces the screen's once none are.
    @State private var inFlight = 0
    /// Checked on this screen and still playing their strike and confetti; they leave after.
    @State private var finishing: [String: UUID] = [:]

    /// Open items, plus checked ones still animating.
    private var shown: [TodoItem] {
        (items ?? []).filter { !$0.done || finishing[$0.id] != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(shown) { item in
                TodoRow(item: item) { toggle(item) } onDelete: { remove(item) }
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .leading)))
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(HubDesign.danger)
            }
            addField
        }
    }

    private var addField: some View {
        HStack(spacing: 14) {
            Image(systemName: "plus")
                .font(.title3.weight(.light))
                .foregroundStyle(HubDesign.secondary)
                .frame(width: 30)
            TextField("Add a to-do", text: $draft)
                .font(.title3)
                .focused($adding)
                .submitLabel(.done)
                .onSubmit(add)
        }
        .frame(minHeight: HubLayout.minHitTarget)
    }

    private func add() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        // Shows at once under a temporary id; the hub's list replaces it when it answers.
        let temp = TodoItem(id: "local-\(UUID().uuidString)", text: text, done: false)
        items = (items ?? []) + [temp]
        save()
        Task { await send("POST", New(text: text)) }
    }

    private func toggle(_ item: TodoItem) {
        guard let i = items?.firstIndex(where: { $0.id == item.id }) else { return }
        items?[i] = TodoItem(id: item.id, text: item.text, done: !item.done)
        save()
        if item.done {
            // Tapped again mid-strike: it stays.
            finishing[item.id] = nil
        } else {
            let token = UUID()
            finishing[item.id] = token
            Task {
                // The strike (2 s), then the confetti's flight, then the row goes.
                try? await Task.sleep(for: .seconds(TodoRow.strikeDuration + 0.9))
                guard finishing[item.id] == token else { return }
                withAnimation(.easeInOut(duration: 0.35)) { finishing[item.id] = nil }
            }
        }
        // A to-do the hub hasn't answered for yet has no id there to patch.
        guard !item.id.hasPrefix("local-") else { return }
        Task { await send("PATCH", Change(id: item.id, done: !item.done)) }
    }

    private func remove(_ item: TodoItem) {
        items?.removeAll { $0.id == item.id }
        save()
        guard !item.id.hasPrefix("local-") else { return }
        Task { await send("DELETE", Target(id: item.id)) }
    }

    private func save() {
        if let items { DiskCache.write(items, todoCacheName) }
    }

    private struct New: Encodable { let text: String }
    private struct Change: Encodable { let id: String; let done: Bool }
    private struct Target: Encodable { let id: String }

    /// Every change answers with the whole list.
    private func send(_ method: String, _ body: some Encodable) async {
        inFlight += 1
        defer { inFlight -= 1 }
        do {
            let api = session.api
            let reply: TodoList = try await api.send(api.request("/api/mobile/todos", method: method, body: body))
            error = nil
            if inFlight == 1 {
                items = reply.items
                save()
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
            // Put back what the hub really has.
            if let real: TodoList = try? await session.api.get("/api/mobile/todos"), inFlight == 1 {
                items = real.items
                save()
            }
        }
    }
}

/// One to-do: a small Liquid Glass circle like the habits', and the text. Checking it draws a
/// line through the text from left to right, then confetti bursts where the line ends.
private struct TodoRow: View {
    static let strikeDuration = 2.0

    let item: TodoItem
    let onTap: () -> Void
    let onDelete: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 0 to 1: how far the line has drawn across.
    @State private var strike: CGFloat = 0
    @State private var burst = 0

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 14) {
                Circle()
                    .fill(item.done ? Color.white.opacity(0.22) : .clear)
                    .glassGlare(item.done ? .clear.interactive() : .regular.interactive(), in: .circle)
                    .overlay {
                        if item.done {
                            Image(systemName: "checkmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.35), radius: 3)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.spring(duration: 0.3, bounce: 0.2), value: item.done)
                    .frame(width: 30, height: 30)
                Text(item.text)
                    .font(.title3)
                    .foregroundStyle(HubDesign.ink.opacity(1 - 0.45 * strike))
                    .multilineTextAlignment(.leading)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(HubDesign.ink.opacity(0.8))
                            .frame(height: 2)
                            .scaleEffect(x: strike, anchor: .leading)
                    }
                    .overlay(alignment: .trailing) { TodoConfetti(trigger: burst) }
                Spacer(minLength: 0)
            }
            .frame(minHeight: HubLayout.minHitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: item.done) { old, new in new && !old }
        .sensoryFeedback(.success, trigger: burst)
        .contextMenu {
            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .onChange(of: item.done) { _, done in
            if done {
                strike = 0
                withAnimation(.easeInOut(duration: reduceMotion ? 0.3 : Self.strikeDuration)) {
                    strike = 1
                } completion: {
                    if strike == 1 { burst += 1 }
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) { strike = 0 }
            }
        }
        .accessibilityLabel(item.text)
        .accessibilityValue(item.done ? "Done" : "Not done")
        .accessibilityHint(item.done ? "Tap to keep it on the list" : "Tap to check it off")
    }
}

/// A small burst of confetti flying out from a point and falling away. Fires each time
/// `trigger` changes; shows nothing at rest.
private struct TodoConfetti: View {
    let trigger: Int

    private struct Piece: Identifiable {
        let id: Int
        let dx: CGFloat
        let dy: CGFloat
        let spin: Double
        let color: Color
        let size: CGSize
    }

    @State private var pieces: [Piece] = (0..<18).map { i in
        let angle = Double.random(in: (-Double.pi * 0.95)...(Double.pi * 0.15))
        let distance = CGFloat.random(in: 26...64)
        return Piece(
            id: i,
            dx: CGFloat(cos(angle)) * distance,
            dy: CGFloat(sin(angle)) * distance,
            spin: .random(in: -540...540),
            color: [Color.pink, .yellow, .mint, .cyan, .orange, .purple, .white][i % 7],
            size: i % 3 == 0 ? CGSize(width: 5, height: 5) : CGSize(width: 4, height: 9)
        )
    }

    var body: some View {
        ZStack {
            ForEach(pieces) { p in
                RoundedRectangle(cornerRadius: 1)
                    .fill(p.color)
                    .frame(width: p.size.width, height: p.size.height)
                    .keyframeAnimator(initialValue: 0.0, trigger: trigger) { content, t in
                        content
                            .rotationEffect(.degrees(p.spin * t))
                            // Out fast, then gravity takes over.
                            .offset(x: p.dx * t, y: p.dy * t + 46 * t * t)
                            .opacity(t <= 0 || t >= 1 ? 0 : 1 - t * t)
                    } keyframes: { _ in
                        MoveKeyframe(0.0)
                        CubicKeyframe(1.0, duration: 0.9)
                    }
            }
        }
        .frame(width: 1, height: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct TodoList: Decodable {
    let items: [TodoItem]
}
