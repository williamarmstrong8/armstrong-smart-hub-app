import SwiftUI

/// Everything the brain on the Pi knows: facts, routines and the last few days. Hold a line to forget it.
struct BrainView: View {
    struct Fact: Decodable, Identifiable { let id, text, source: String }
    struct Topic: Decodable, Identifiable { let title: String; let facts: [Fact]; var id: String { title } }
    struct Routine: Decodable, Identifiable { let title: String; let lines: [String]; var id: String { title } }
    struct Moment: Decodable, Identifiable { let id, line: String }
    struct Counts: Decodable { let facts, events: Int; let since: String? }
    struct Profile: Decodable { let facts: [Topic]; let routines: [Routine]; let recent: [Moment]; let counts: Counts }
    private struct Done: Decodable { let error: String? }
    private struct New: Encodable { let text: String }

    @Environment(AppSession.self) private var session
    @State private var profile: Profile?
    @State private var problem: String?
    @State private var adding = false
    @State private var text = ""
    @State private var forgetting: (id: String, text: String)?

    var body: some View {
        GlassForm {
            if let problem { GlassSection { Label(problem, systemImage: "wifi.exclamationmark").foregroundStyle(HubDesign.secondary) } }
            if let p = profile {
                if p.facts.isEmpty && p.routines.isEmpty { GlassSection { Text("Nothing yet. It fills in as you go.") } }
                ForEach(p.facts) { topic in
                    GlassSection(topic.title) { ForEach(topic.facts) { f in row(f.id, f.text) } }
                }
                ForEach(p.routines) { r in
                    GlassSection(r.title) { ForEach(r.lines, id: \.self) { Text($0) } }
                }
                if !p.recent.isEmpty {
                    GlassSection("Lately") { ForEach(p.recent.prefix(30)) { m in row(m.id, m.line) } }
                }
                GlassSection {
                    LabeledContent("Moments kept", value: p.counts.events.formatted())
                } footer: {
                    Text("Kept on your Pi\(p.counts.since.map { ", from \($0) on" } ?? ""). Hold a line to forget it.")
                }
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Brain")
        .toolbar { Button("Add a fact", systemImage: "plus") { adding = true } }
        .task { await load() }
        .refreshable { await load() }
        .alert("Add a fact", isPresented: $adding) {
            TextField("Allergic to cats", text: $text)
            Button("Add") { let t = text; text = ""; Task { await add(t) } }
            Button("Cancel", role: .cancel) { text = "" }
        } message: { Text("Jarvis, Claude and your apps will all know it.") }
        .confirmationDialog("Forget this for good?", isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), titleVisibility: .visible, presenting: forgetting) { f in
            Button("Forget", role: .destructive) { Task { await forget(f.id, f.text) } }
        } message: { Text($0.text) }
    }

    private func row(_ id: String, _ line: String) -> some View {
        Text(line).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
            .contextMenu { Button("Forget", systemImage: "trash", role: .destructive) { forgetting = (id, line) } }
    }

    private func load() async {
        do { profile = try await session.api.get("/api/brain"); problem = nil } catch is CancellationError {} catch { problem = error.localizedDescription }
    }
    private func add(_ fact: String) async {
        do {
            let done: Done = try await session.api.post("/api/brain/facts?source=iphone-app", body: New(text: fact))
            if let error = done.error { problem = error } else { await load() }
        } catch { problem = error.localizedDescription }
    }
    private func forget(_ id: String, _ text: String) async {
        var query = URLComponents()
        query.path = "/api/brain/facts"
        query.queryItems = [URLQueryItem(name: "id", value: id)]
        do {
            let done: Done = try await session.api.send(session.api.request(query.string ?? "", method: "DELETE"))
            if let error = done.error { problem = error } else { BrainSync.forget(text); await load() }
        } catch { problem = error.localizedDescription }
    }
}

/// Account's section for it.
struct BrainSettings: View {
    @State private var sync = BrainSync.shared
    var body: some View {
        GlassSection {
            NavigationLink { BrainView() } label: { Label("What it knows about me", systemImage: "brain") }
            if !LocalHub.isWall {
                Toggle("Add to it from this phone", isOn: $sync.enabled)
                if let problem = sync.problem { Text(problem).font(.footnote).foregroundStyle(.red) }
                else if sync.enabled, let at = sync.lastSent { LabeledContent("Last added", value: at.formatted(.relative(presentation: .named))) }
            }
        } header: { Text("Brain") } footer: {
            Text("One memory on your Pi that Jarvis, Claude and your apps share. This phone adds habits, drinks, check-ins, meals, workouts, what Jarvis remembers, and the names of places you stop at. No money, addresses or coordinates.")
        }
    }
}
