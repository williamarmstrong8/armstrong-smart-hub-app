import SwiftUI

/// The shared memory on the Pi, as /api/brain sends it.
struct Brain: Equatable {
    struct Line: Equatable, Identifiable { let id: String, text: String; var note: String? }
    struct Group: Equatable, Identifiable { let title: String, lines: [Line]; var id: String { title } }

    let facts: [Group], routines: [Group], recent: [Line]
    let moments: Int
    let since: String?

    init?(_ json: [String: Any]) {
        guard let known = json["facts"] as? [[String: Any]], let does = json["routines"] as? [[String: Any]], let counts = json["counts"] as? [String: Any] else { return nil }
        facts = known.map { g in
            Group(title: g["title"] as? String ?? "", lines: (g["facts"] as? [[String: Any]] ?? []).compactMap { f in
                guard let id = f["id"] as? String, let text = f["text"] as? String else { return nil }
                return Line(id: id, text: text, note: (f["source"] as? String).map { "From \($0)" })
            })
        }
        routines = does.map { g in Group(title: g["title"] as? String ?? "", lines: (g["lines"] as? [String] ?? []).map { Line(id: $0, text: $0) }) }
        recent = (json["recent"] as? [[String: Any]] ?? []).compactMap { e in
            guard let id = e["id"] as? String, let line = e["line"] as? String else { return nil }
            return Line(id: id, text: line)
        }
        moments = counts["events"] as? Int ?? 0
        since = counts["since"] as? String
    }
}

/// What your agents and devices know about you. Right-click a line to forget it.
struct BrainPage: View {
    @EnvironmentObject private var desk: DeskModel
    @State private var text = ""
    @State private var saving = false
    @State private var forgetting: Brain.Line?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                TextField("Add something about you", text: $text).textFieldStyle(.plain).font(.system(size: 15)).onSubmit(add)
                Button("Remember", action: add).buttonStyle(.glass).disabled(saving || text.trimmingCharacters(in: .whitespaces).count < 3)
            }
            .padding(.horizontal, 20).frame(height: 52).glassEffect(.regular, in: .capsule)
            if let e = desk.brainError, desk.brain != nil { Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.warn).padding(.leading, 6) }
            if let b = desk.brain {
                if b.facts.isEmpty { Caption("No facts yet. Tell Jarvis or Claude something about you, or add it here.").padding(.leading, 6) }
                HStack(alignment: .top, spacing: Glass.gap) {
                    VStack(spacing: Glass.gap) {
                        ForEach(b.facts) { group($0.title, $0.lines, forgettable: true) }
                        group("Lately", Array(b.recent.prefix(30)), forgettable: true)
                    }
                    VStack(spacing: Glass.gap) { ForEach(b.routines) { group($0.title, $0.lines, forgettable: false) } }
                }
                Caption("\(b.moments.formatted()) moments\(b.since.map { " since \($0)" } ?? ""), kept on your Pi").padding(.leading, 6)
            } else { Quiet(error: desk.brainError).frame(height: 120).panel() }
        }
        .confirmationDialog("Forget this for good?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { line in
            Button("Forget", role: .destructive) { Task { await desk.forgetInBrain(line.id) } }
        } message: { Text($0.text) }
    }

    private func add() {
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard said.count >= 3, !saving else { return }
        saving = true
        Task { if await desk.addToBrain(said) { text = "" }; saving = false }
    }

    @ViewBuilder private func group(_ title: String, _ lines: [Brain.Line], forgettable: Bool) -> some View {
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader)
                ForEach(lines) { l in
                    Text(l.text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                        .help(l.note ?? "")
                        .contextMenu { if forgettable { Button("Forget…", role: .destructive) { forgetting = l } } }
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading).glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        }
    }
}
