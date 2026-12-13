import AVKit
import Observation
import SwiftUI

/// The TV's Polaroid wall (the guestbook on the stereo Pi), managed from the phone: every card,
/// hidden ones too, with its photo or video and the note on its back. A card can be hidden from
/// the wall, put back, or deleted from the Pi for good.
///
/// The wall is only on the home Wi-Fi. Its admin key is bundled from GuestbookKey.txt, kept out of
/// git because the repo is public.
struct GuestbookCard: Codable, Identifiable, Hashable {
    let id: String
    var created: Double?
    var hidden: Bool?
    var label: String?
    var note: Bool?
    var thumb: Bool?
    var video: String?

    var isHidden: Bool { hidden == true }
    var title: String { label?.isEmpty == false ? label! : "No name" }
    var date: Date? { created.map { Date(timeIntervalSince1970: $0) } }
}

@MainActor
@Observable
final class GuestbookStore {
    static let base = URL(string: "http://192.168.1.209:8095")!
    static let key: String? = {
        guard let url = Bundle.main.url(forResource: "GuestbookKey", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }()

    private(set) var cards: [GuestbookCard] = []
    private(set) var loaded = false
    private(set) var error: String?
    /// Cards with a change on its way to the Pi.
    private(set) var pending: Set<String> = []

    static func url(_ card: GuestbookCard, _ file: String) -> URL {
        base.appending(path: "cards/\(card.id)/\(file)")
    }

    static func thumbURL(_ card: GuestbookCard) -> URL { url(card, card.thumb == true ? "thumb.jpg" : "photo.jpg") }

    private func request(_ path: String, method: String = "GET") throws -> URLRequest {
        guard let key = Self.key else { throw GuestbookError("This build has no key for the wall. Add GuestbookKey.txt and rebuild.") }
        var c = URLComponents(url: Self.base.appending(path: path), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "key", value: key)]
        var r = URLRequest(url: c.url!, timeoutInterval: 8)
        r.httpMethod = method
        r.cachePolicy = .reloadIgnoringLocalCacheData
        return r
    }

    private func send(_ r: URLRequest) async throws -> Data {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: r)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GuestbookError("Can't reach the wall. It's only on the home Wi-Fi.")
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 403 { throw GuestbookError("The wall turned down this phone's key.") }
        guard (200..<300).contains(code) else { throw GuestbookError("The wall answered \(code).") }
        return data
    }

    func load() async {
        do {
            struct Payload: Decodable { let cards: [GuestbookCard] }
            let data = try await send(request("api/cards"))
            cards = try JSONDecoder().decode(Payload.self, from: data).cards
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
        loaded = true
    }

    func setHidden(_ card: GuestbookCard, _ hidden: Bool, toast: Toast) async {
        pending.insert(card.id)
        defer { pending.remove(card.id) }
        do {
            _ = try await send(request("api/cards/\(card.id)/\(hidden ? "hide" : "show")", method: "POST"))
            if let i = cards.firstIndex(where: { $0.id == card.id }) { cards[i].hidden = hidden }
            toast.show(hidden ? "Taken off the wall" : "Back on the wall")
        } catch {
            toast.error(error)
        }
    }

    /// Deletes each card from the Pi; returns how many went.
    @discardableResult
    func delete(_ ids: [String], toast: Toast) async -> Int {
        pending.formUnion(ids)
        defer { pending.subtract(ids) }
        var gone = 0
        var failure: Error?
        for id in ids {
            do {
                _ = try await send(request("api/cards/\(id)", method: "DELETE"))
                cards.removeAll { $0.id == id }
                gone += 1
            } catch {
                failure = error
            }
        }
        if let failure {
            toast.error(failure)
        } else {
            toast.show(gone == 1 ? "Deleted" : "Deleted \(gone) cards")
        }
        return gone
    }
}

struct GuestbookError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Home's way in: one line, like the Pi card.
struct GuestbookRow: View {
    var body: some View {
        BrickCard {
            HStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled").font(.body).foregroundStyle(BrickLook.soft)
                Text("Guestbook").font(.body)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(BrickLook.soft)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("The Polaroid wall on the TV")
    }
}

struct GuestbookView: View {
    @State private var store = GuestbookStore()
    @State private var toast = Toast()
    @State private var open: GuestbookCard?
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var confirmDelete = false

    var body: some View {
        ScrollView {
            if let error = store.error, store.cards.isEmpty {
                MessageView(title: "Can't load the wall", systemImage: "wifi.exclamationmark", message: error)
            } else if store.loaded, store.cards.isEmpty {
                MessageView(title: "No cards yet", systemImage: "photo.on.rectangle.angled",
                            message: "Guests sign the wall by scanning the QR code on the TV.")
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    if let error = store.error {
                        ErrorBanner(message: error) { Task { await store.load() } }
                    }
                    Text(summary).font(.subheadline).foregroundStyle(BrickLook.soft)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 18) {
                        ForEach(store.cards) { card in
                            tile(card)
                        }
                    }
                }
                .padding(.horizontal, HubLayout.gutter)
                .padding(.vertical, 12)
                .redacted(reason: store.loaded ? [] : .placeholder)
            }
        }
        .navigationTitle(selecting ? (selected.isEmpty ? "Select cards" : "\(selected.count) selected") : "Guestbook")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.cards.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selected = []
                    }
                }
            }
            if selecting {
                ToolbarItem(placement: .bottomBar) {
                    Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
                        .disabled(selected.isEmpty)
                        .tint(HubDesign.danger)
                }
            }
        }
        .confirmationDialog(selected.count == 1 ? "Delete this card?" : "Delete \(selected.count) cards?",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete for good", role: .destructive) {
                let ids = Array(selected)
                Task {
                    await store.delete(ids, toast: toast)
                    selected = []
                    selecting = false
                }
            }
        } message: {
            Text("The photos, videos and notes are removed from the Pi. This can't be undone.")
        }
        .sheet(item: $open) { card in
            GuestbookCardSheet(card: store.cards.first { $0.id == card.id } ?? card, store: store, toast: toast)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await store.load() }
        .task { await store.load() }
        .hubPageStyle()
        .toast(toast)
    }

    private var summary: String {
        let n = store.cards.count, hidden = store.cards.filter(\.isHidden).count
        let videos = store.cards.filter { $0.video != nil }.count
        var parts = [n == 1 ? "1 card" : "\(n) cards"]
        if videos > 0 { parts.append(videos == 1 ? "1 video" : "\(videos) videos") }
        if hidden > 0 { parts.append("\(hidden) hidden") }
        return parts.joined(separator: " · ")
    }

    private func tile(_ card: GuestbookCard) -> some View {
        let isSelected = selected.contains(card.id)
        return Button {
            if selecting {
                if isSelected { selected.remove(card.id) } else { selected.insert(card.id) }
            } else {
                open = card
            }
        } label: {
            PolaroidThumb(card: card)
                .opacity(card.isHidden || store.pending.contains(card.id) ? 0.45 : 1)
                .overlay(alignment: .topTrailing) {
                    if selecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isSelected ? HubDesign.action : .black.opacity(0.35))
                            .padding(8)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if card.isHidden {
                        Label("Hidden", systemImage: "eye.slash")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.black.opacity(0.6), in: .capsule)
                            .foregroundStyle(.white)
                            .padding(8)
                    }
                }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(card.isHidden ? "Put back on the wall" : "Hide from the wall",
                   systemImage: card.isHidden ? "eye" : "eye.slash") {
                Task { await store.setHidden(card, !card.isHidden, toast: toast) }
            }
            Button("Delete…", systemImage: "trash", role: .destructive) {
                selected = [card.id]
                confirmDelete = true
            }
        }
        .accessibilityLabel("\(card.title)\(card.video != nil ? ", video" : "")\(card.isHidden ? ", hidden" : "")")
    }
}

/// A card as a small Polaroid: the picture in a white frame with its name on the strip.
struct PolaroidThumb: View {
    let card: GuestbookCard

    var body: some View {
        VStack(spacing: 8) {
            Color.black.opacity(0.08)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    AsyncImage(url: GuestbookStore.thumbURL(card)) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFill()
                        } else if phase.error != nil {
                            Image(systemName: "photo").foregroundStyle(.gray)
                        } else {
                            ProgressView()
                        }
                    }
                }
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if card.video != nil {
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.45))
                            .padding(6)
                    }
                }
            Text(card.title)
                .font(.footnote)
                .lineLimit(1)
                .foregroundStyle(Color(white: 0.15))
                .padding(.bottom, 4)
        }
        .padding([.top, .horizontal], 8)
        .padding(.bottom, 6)
        .background(Color(white: 0.97), in: .rect(cornerRadius: 4))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }
}

/// One card big: its photo or video, the note on its back, and what can be done with it.
struct GuestbookCardSheet: View {
    let card: GuestbookCard
    let store: GuestbookStore
    let toast: Toast
    @Environment(\.dismiss) private var dismiss
    @State private var showBack = false
    @State private var player: AVPlayer?
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    front
                    if card.note == true {
                        Picker("Side", selection: $showBack) {
                            Text("Front").tag(false)
                            Text("Note").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    if let date = card.date {
                        Text(date.formatted(date: .long, time: .shortened))
                            .font(.subheadline).foregroundStyle(BrickLook.soft)
                    }
                    VStack(spacing: 12) {
                        Button {
                            Task { await store.setHidden(card, !card.isHidden, toast: toast) }
                        } label: {
                            Label(card.isHidden ? "Put back on the wall" : "Hide from the wall",
                                  systemImage: card.isHidden ? "eye" : "eye.slash")
                                .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.pending.contains(card.id))

                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Delete", systemImage: "trash")
                                .frame(maxWidth: .infinity, minHeight: HubLayout.minHitTarget)
                        }
                        .buttonStyle(.bordered)
                        .tint(HubDesign.danger)
                        .disabled(store.pending.contains(card.id))
                    }
                }
                .padding(.horizontal, HubLayout.gutter)
                .padding(.vertical, 12)
            }
            .navigationTitle(card.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Delete this card?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete for good", role: .destructive) {
                    Task {
                        if await store.delete([card.id], toast: toast) == 1 { dismiss() }
                    }
                }
            } message: {
                Text("Its \(card.video != nil ? "video" : "photo") and note are removed from the Pi. This can't be undone.")
            }
            .hubPageStyle()
        }
        .onDisappear { player?.pause() }
    }

    @ViewBuilder
    private var front: some View {
        Group {
            if showBack {
                AsyncImage(url: GuestbookStore.url(card, "note.png")) { image in
                    image.resizable().scaledToFit()
                } placeholder: { ProgressView() }
                .padding(16)
                .background(Color(white: 0.97))
            } else if let video = card.video {
                VideoPlayer(player: player)
                    .aspectRatio(3 / 4, contentMode: .fit)
                    .onAppear {
                        if player == nil {
                            let p = AVPlayer(url: GuestbookStore.url(card, video))
                            player = p
                            p.play()
                        }
                    }
            } else {
                AsyncImage(url: GuestbookStore.url(card, "photo.jpg")) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    Color.black.opacity(0.08).aspectRatio(1, contentMode: .fit).overlay { ProgressView() }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .clipShape(.rect(cornerRadius: 12))
    }
}
