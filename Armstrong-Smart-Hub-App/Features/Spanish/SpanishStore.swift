import Foundation
import Observation

/// One sentence to learn: from the bundled starter deck, or one you saved.
nonisolated struct SpanishCard: Identifiable, Equatable, Sendable {
    let id: String
    var es: String
    var en: String
    var note: String?
    /// "deck" or "mine".
    var source: String
    var deckOrder: Int?
    var state: FSRS.State
    var memory: FSRS.Memory?
    var due: Date?
    var lastReview: Date?
    var reps: Int
    var lapses: Int

    /// Days since it was last graded (0 for a card never graded).
    func elapsed(_ now: Date = Date()) -> Double {
        lastReview.map { max(now.timeIntervalSince($0) / 86_400, 0) } ?? 0
    }
}

/// The deck file bundled with the app (Features/Spanish/spanish-deck.json).
nonisolated struct SpanishDeckFile: Decodable, Sendable {
    nonisolated struct Entry: Decodable, Sendable {
        let id: String
        let es: String
        let en: String
        let new: String?
    }
    let cards: [Entry]

    static let bundled: [Entry] = {
        guard let url = Bundle.main.url(forResource: "spanish-deck", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(SpanishDeckFile.self, from: data) else { return [] }
        return file.cards
    }()
}

/// Reads and writes Spanish cards in the phone's database (LocalSchema step 15). The tables sync
/// to the wall over iCloud like the rest, so progress made on either one counts on both.
nonisolated enum LocalSpanish {
    private static var db: LocalDB { .shared }

    static func card(_ row: LocalDB.Row) -> SpanishCard {
        let s = row["stability"] as? Double
        let d = row["difficulty"] as? Double
        return SpanishCard(
            id: row["id"] as? String ?? "",
            es: row["es"] as? String ?? "",
            en: row["en"] as? String ?? "",
            note: row["note"] as? String,
            source: row["source"] as? String ?? "deck",
            deckOrder: row["deck_order"] as? Int,
            state: FSRS.State(rawValue: row["state"] as? Int ?? 0) ?? .new,
            memory: s.flatMap { s in d.map { FSRS.Memory(stability: s, difficulty: $0) } },
            due: LocalDB.date(row["due"] as? String),
            lastReview: LocalDB.date(row["last_review"] as? String),
            reps: row["reps"] as? Int ?? 0,
            lapses: row["lapses"] as? Int ?? 0)
    }

    /// Cards already studied that are due by `now`, oldest due first.
    static func due(_ now: Date = Date()) -> [SpanishCard] {
        db.query("select * from spanish_cards where state > 0 and due <= ? order by due", [LocalDB.iso(now)]).map(card)
    }

    /// Cards you saved and haven't studied yet, oldest first.
    static func newMine() -> [SpanishCard] {
        db.query("select * from spanish_cards where state = 0 order by created_at").map(card)
    }

    /// Ids of every card with a row (studied, or saved by you).
    static func knownIDs() -> Set<String> {
        Set(db.query("select id from spanish_cards").compactMap { $0["id"] as? String })
    }

    /// How many cards were seen for the first time that day.
    static func introduced(on day: String) -> Int {
        (db.one("select count(*) as n from spanish_reviews where day = ? and elapsed_days is null", [day])?["n"] as? Int) ?? 0
    }

    static func reviewed(on day: String) -> Int {
        (db.one("select count(*) as n from spanish_reviews where day = ?", [day])?["n"] as? Int) ?? 0
    }

    /// Days with at least one review, newest first (for the streak).
    static func studyDays(limit: Int = 400) -> [String] {
        db.query("select distinct day from spanish_reviews order by day desc limit ?", [limit]).compactMap { $0["day"] as? String }
    }

    /// Cards remembered at least once and not currently forgotten.
    static func learnedCount() -> Int {
        (db.one("select count(*) as n from spanish_cards where state = 2")?["n"] as? Int) ?? 0
    }

    /// Saves a graded card and logs the grade, in one transaction.
    static func record(_ card: SpanishCard, rating: FSRS.Rating, elapsed: Double?, at now: Date, spoken: String?, score: Double?) {
        let stamp = LocalDB.iso(now)
        db.transaction {
            db.run("""
                insert into spanish_cards (id, es, en, note, source, deck_order, state, stability, difficulty, due,
                  last_review, reps, lapses, created_at, updated_at)
                values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                on conflict (id) do update set state = excluded.state, stability = excluded.stability,
                  difficulty = excluded.difficulty, due = excluded.due, last_review = excluded.last_review,
                  reps = excluded.reps, lapses = excluded.lapses, updated_at = excluded.updated_at
                """, [card.id, card.es, card.en, card.note, card.source, card.deckOrder, card.state.rawValue,
                      card.memory?.stability, card.memory?.difficulty, card.due.map(LocalDB.iso),
                      card.lastReview.map(LocalDB.iso), card.reps, card.lapses, stamp, stamp])
            db.run("insert into spanish_reviews (id, card_id, rating, logged_at, day, elapsed_days, spoken, spoken_score) values (?, ?, ?, ?, ?, ?, ?, ?)",
                   [LocalDB.uuid(), card.id, rating.rawValue, stamp, LocalDB.day(now), elapsed, spoken, score])
        }
    }

    /// A sentence of your own, studied like the rest from tomorrow's session (or today's, if there's room).
    static func add(es: String, en: String, note: String?, source: String = "mine") {
        let stamp = LocalDB.iso(Date())
        db.run("insert into spanish_cards (id, es, en, note, source, state, reps, lapses, created_at, updated_at) values (?, ?, ?, ?, ?, 0, 0, 0, ?, ?)",
               [LocalDB.uuid(), es, en, note, source, stamp, stamp])
    }

    static func update(id: String, es: String, en: String) {
        db.run("update spanish_cards set es = ?, en = ?, updated_at = ? where id = ?", [es, en, LocalDB.iso(Date()), id])
    }

    /// Takes a card out of study for good. Deck cards keep a row (state -1) so they aren't handed out again.
    static func suspend(_ card: SpanishCard) {
        let stamp = LocalDB.iso(Date())
        db.run("""
            insert into spanish_cards (id, es, en, source, deck_order, state, reps, lapses, created_at, updated_at)
            values (?, ?, ?, ?, ?, -1, 0, 0, ?, ?)
            on conflict (id) do update set state = -1, updated_at = excluded.updated_at
            """, [card.id, card.es, card.en, card.source, card.deckOrder, stamp, stamp])
    }
}

/// Today's Spanish: what's due, the new cards for today, grading, and the numbers on the
/// Reflection card. Everything is on the phone: no network, no AI.
@MainActor
@Observable
final class SpanishStore {
    static let shared = SpanishStore()

    /// New cards a day. Reviews have no cap: skipping them only makes tomorrow bigger.
    var newPerDay: Int {
        didSet { UserDefaults.standard.set(newPerDay, forKey: "spanish.newPerDay") }
    }
    /// Ask to say each card out loud before turning it over.
    var speakFirst: Bool {
        didSet { UserDefaults.standard.set(speakFirst, forKey: "spanish.speakFirst") }
    }
    /// Show the English side first (recall Spanish) rather than the Spanish (understand it).
    var englishFirst: Bool {
        didSet { UserDefaults.standard.set(englishFirst, forKey: "spanish.englishFirst") }
    }

    /// This session's cards, the current one first.
    private(set) var queue: [SpanishCard] = []
    private(set) var dueCount = 0
    private(set) var newLeftToday = 0
    private(set) var reviewedToday = 0
    private(set) var learned = 0
    private(set) var streak = 0
    /// Starter deck cards not yet started.
    private(set) var deckLeft = 0

    var current: SpanishCard? { queue.first }
    /// Cards waiting today, for the badge and the button.
    var todayCount: Int { dueCount + newLeftToday }

    init() {
        let d = UserDefaults.standard
        newPerDay = d.object(forKey: "spanish.newPerDay") as? Int ?? 10
        speakFirst = d.object(forKey: "spanish.speakFirst") as? Bool ?? true
        englishFirst = d.bool(forKey: "spanish.englishFirst")
    }

    /// Recounts the Reflection card's numbers.
    func refresh() {
        let now = Date()
        let today = LocalDB.day(now)
        let known = LocalSpanish.knownIDs()
        let mine = LocalSpanish.newMine().count
        deckLeft = SpanishDeckFile.bundled.filter { !known.contains($0.id) }.count
        dueCount = LocalSpanish.due(now).count
        newLeftToday = min(max(newPerDay - LocalSpanish.introduced(on: today), 0), mine + deckLeft)
        reviewedToday = LocalSpanish.reviewed(on: today)
        learned = LocalSpanish.learnedCount()
        streak = Self.streak(days: LocalSpanish.studyDays(), today: today)
    }

    /// Days in a row with a review, counting back from today (or yesterday, while today's still open).
    static func streak(days: [String], today: String) -> Int {
        let set = Set(days)
        var day = set.contains(today) ? today : LocalDB.addDays(today, -1)
        var count = 0
        while set.contains(day) {
            count += 1
            day = LocalDB.addDays(day, -1)
        }
        return count
    }

    /// Builds the session: due reviews, then today's new cards (yours first, then the deck in order),
    /// with a new card slipped in after every few reviews so a long review pile isn't all old.
    func startSession() {
        refresh()
        let now = Date()
        let due = LocalSpanish.due(now)
        let known = LocalSpanish.knownIDs()
        let deckNew = SpanishDeckFile.bundled.enumerated()
            .filter { !known.contains($0.element.id) }
            .map { SpanishCard(id: $0.element.id, es: $0.element.es, en: $0.element.en, note: $0.element.new.flatMap { $0.isEmpty ? nil : "New: \($0)" },
                               source: "deck", deckOrder: $0.offset, state: .new, memory: nil, due: nil, lastReview: nil, reps: 0, lapses: 0) }
        let fresh = Array((LocalSpanish.newMine() + deckNew).prefix(newLeftToday))
        var mixed: [SpanishCard] = []
        var newIndex = 0
        for (i, card) in due.enumerated() {
            mixed.append(card)
            if i % 4 == 3, newIndex < fresh.count {
                mixed.append(fresh[newIndex])
                newIndex += 1
            }
        }
        mixed += fresh[newIndex...]
        queue = mixed
    }

    /// What each grade button would schedule for the current card.
    func preview(_ rating: FSRS.Rating) -> String {
        guard let c = current else { return "" }
        return FSRS.preview(c.memory, state: c.state, rating: rating, elapsed: c.elapsed())
    }

    /// Grades the current card. A card graded Again (or Hard while new) comes back a few cards later.
    func grade(_ rating: FSRS.Rating, spoken: String? = nil, score: Double? = nil) {
        guard var card = queue.first else { return }
        let now = Date()
        let firstTime = card.lastReview == nil
        let elapsed = card.elapsed(now)
        let memory = FSRS.next(card.memory, rating: rating, elapsed: elapsed)
        let (due, state) = FSRS.due(after: rating, state: card.state, memory: memory, now: now)
        if rating == .again && card.state == .review { card.lapses += 1 }
        card.memory = memory
        card.state = state
        card.due = due
        card.lastReview = now
        card.reps += 1
        LocalSpanish.record(card, rating: rating, elapsed: firstTime ? nil : elapsed, at: now, spoken: spoken, score: score)

        queue.removeFirst()
        if due.timeIntervalSince(now) < 20 * 60 {
            // Back after a few others, or straight away when it's the last one left.
            queue.insert(card, at: min(3, queue.count))
        }
        refresh()
    }

    /// Leaves the current card for the end of the session.
    func skip() {
        guard queue.count > 1 else { return }
        queue.append(queue.removeFirst())
    }

    /// Never shows the current card again.
    func suspendCurrent() {
        guard let card = queue.first else { return }
        LocalSpanish.suspend(card)
        queue.removeFirst()
        refresh()
    }

    func endSession() {
        queue = []
        SpanishVoice.shared.stop()
        refresh()
    }

    func add(es: String, en: String) {
        let es = es.trimmingCharacters(in: .whitespacesAndNewlines)
        let en = en.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !es.isEmpty, !en.isEmpty else { return }
        LocalSpanish.add(es: es, en: en, note: nil)
        refresh()
    }

    func edit(_ card: SpanishCard, es: String, en: String) {
        LocalSpanish.update(id: card.id, es: es, en: en)
        if let i = queue.firstIndex(where: { $0.id == card.id }) {
            queue[i].es = es
            queue[i].en = en
        }
    }
}
