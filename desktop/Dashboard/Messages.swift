import AppKit
import Contacts
import SQLite3
import SwiftUI

// iMessage and SMS on this Mac. Reading is Messages' own database, opened read-only (macOS asks for Full
// Disk Access); sending goes through the Messages app. Nothing leaves the Mac except the text you send.

struct Conversation: Identifiable, Equatable, Sendable {
    struct Unread: Equatable, Sendable { let id: Int64; let at: Date }
    /// The other person's number or email, or the group's id.
    let id: String
    var chats: [Int64] = []
    var guid: String?
    var group = false
    var title: String?
    var people: [String] = []
    var preview = ""
    var mine = false
    var at = Date.distantPast
    var last: Int64 = 0
    var unread: [Unread] = []
}

struct Bubble: Identifiable, Equatable, Sendable {
    struct File: Identifiable, Equatable, Sendable {
        let id: Int64
        let url: URL
        let name: String
        let image: Bool
    }
    let id: Int64
    let guid: String
    let text: String
    let mine: Bool
    let sender: String?
    let at: Date
    var files: [File] = []
    var reactions: [String] = []
    let failed: Bool
    let delivered: Bool
    let read: Bool
}

/// A text on its way out, shown until Messages has it.
struct Outgoing: Identifiable, Equatable {
    let id = UUID()
    let conversation: String
    let text: String
    let at = Date()
    /// The newest message in the conversation when it was sent: the real one comes after it.
    let after: Int64
    var error: String?
}

enum MessagesProblem: Error, Equatable {
    case denied
    case failed(String)
}

// MARK: Reading

actor MessageStore {
    static let standard = Shell.home.appending(path: "Library/Messages/chat.db").path
    private let path: String
    private var db: OpaquePointer?
    private var version: Int64 = -1

    init(path: String = MessageStore.standard) { self.path = path }

    /// True the first time, and whenever Messages has written since the last call.
    func changed() throws -> Bool {
        let now = try rows("PRAGMA data_version") { $0.int(0) }.first ?? 0
        defer { version = now }
        return now != version
    }

    func conversations(limit: Int = 150) throws -> [Conversation] {
        let people = Dictionary(grouping: try rows("SELECT j.chat_id, h.id FROM chat_handle_join j JOIN handle h ON h.ROWID = j.handle_id") { ($0.int(0), $0.text(1) ?? "") }, by: \.0)
        let unread = Dictionary(grouping: try rows("""
            SELECT j.chat_id, m.ROWID, m.date FROM message m JOIN chat_message_join j ON j.message_id = m.ROWID
            WHERE m.is_read = 0 AND m.is_from_me = 0 AND m.item_type = 0 AND m.associated_message_type = 0 AND m.date > \(Self.stamp(Date().addingTimeInterval(-30 * 86400)))
            """) { ($0.int(0), Conversation.Unread(id: $0.int(1), at: Self.date($0.int(2)))) }, by: \.0)
        // With max(), SQLite takes the other columns from that same newest row.
        let found = try rows("""
            SELECT c.ROWID, c.guid, c.chat_identifier, c.display_name, c.style, m.ROWID, m.text, m.attributedBody, m.is_from_me, m.date, m.associated_message_type,
              (SELECT a.mime_type FROM message_attachment_join mj JOIN attachment a ON a.ROWID = mj.attachment_id WHERE mj.message_id = m.ROWID LIMIT 1), m.cache_has_attachments
            FROM (SELECT chat_id, message_id, max(message_date) AS newest FROM chat_message_join GROUP BY chat_id) l
            JOIN chat c ON c.ROWID = l.chat_id JOIN message m ON m.ROWID = l.message_id
            ORDER BY l.newest DESC LIMIT \(limit)
            """) { r in
            let chat = r.int(0), group = r.int(4) == 43
            let kind = r.int(10), mime = r.text(11)
            let said = Self.words(r.text(6), r.data(7))
            let preview = (2000..<4000).contains(kind) ? "Reacted to a message" : !said.isEmpty ? said
                : mime?.hasPrefix("image") == true ? "Photo" : mime?.hasPrefix("video") == true ? "Video" : mime?.hasPrefix("audio") == true ? "Audio" : r.int(12) == 1 ? "Attachment" : "Message"
            let guid = r.text(1)
            return Conversation(id: group ? guid ?? "\(chat)" : r.text(2) ?? guid ?? "\(chat)", chats: [chat], guid: guid, group: group,
                                title: r.text(3).flatMap { $0.isEmpty ? nil : $0 }, people: people[chat]?.map(\.1) ?? [],
                                preview: preview.replacingOccurrences(of: "\n", with: " "), mine: r.int(8) == 1, at: Self.date(r.int(9)), last: r.int(5), unread: unread[chat]?.map(\.1) ?? [])
        }
        // The same person over iMessage and SMS is one conversation, as in Messages.
        var merged: [Conversation] = [], index: [String: Int] = [:]
        for c in found {
            if let i = index[c.id] { merged[i].chats += c.chats; merged[i].unread += c.unread; merged[i].last = max(merged[i].last, c.last) }
            else { index[c.id] = merged.count; merged.append(c) }
        }
        return merged
    }

    /// Whether you've written there since a message. Reactions don't count.
    func answered(in chats: [Int64], after: Int64) throws -> Bool {
        guard !chats.isEmpty else { return false }
        return try !rows("""
            SELECT 1 FROM chat_message_join j JOIN message m ON m.ROWID = j.message_id
            WHERE j.chat_id IN (\(chats.map(String.init).joined(separator: ","))) AND j.message_id > \(after) AND m.is_from_me = 1 AND m.item_type = 0
              AND (coalesce(m.associated_message_type, 0) < 2000 OR m.associated_message_type >= 4000) LIMIT 1
            """) { $0.int(0) }.isEmpty
    }

    /// The number of the newest message anywhere: whatever comes later is higher.
    func newest() throws -> Int64 { try rows("SELECT max(ROWID) FROM message") { $0.int(0) }.first ?? 0 }

    func bubbles(in chats: [Int64], limit: Int, after: Int64 = 0, until: Int64 = .max) throws -> [Bubble] {
        guard !chats.isEmpty else { return [] }
        let list = chats.map(String.init).joined(separator: ",")
        var reactions: [String: [(who: String, emoji: String)]] = [:]
        var out: [Bubble] = []
        try rows("""
            SELECT m.ROWID, m.guid, m.text, m.attributedBody, m.is_from_me, m.date, h.id, m.associated_message_type, m.associated_message_guid,
              m.associated_message_emoji, m.error, m.is_delivered, m.date_read, m.date_retracted, m.item_type, m.cache_has_attachments
            FROM (SELECT DISTINCT message_id, message_date FROM chat_message_join WHERE chat_id IN (\(list)) AND message_id > \(after) AND message_id <= \(until) ORDER BY message_date DESC LIMIT \(limit)) j
            JOIN message m ON m.ROWID = j.message_id LEFT JOIN handle h ON h.ROWID = m.handle_id ORDER BY m.date, m.ROWID
            """) { r in
            let kind = r.int(7), mine = r.int(4) == 1
            if (2000..<4000).contains(kind) {
                // "p:0/GUID" or "bp:GUID": the message it was put on.
                guard let target = r.text(8).map({ String($0.suffix(36)) }) else { return }
                let who = mine ? "me" : r.text(6) ?? "?"
                reactions[target]?.removeAll { $0.who == who }
                let emoji = kind < 2006 ? ["❤️", "👍", "👎", "😂", "‼️", "❓"][Int(kind - 2000)] : kind == 2006 ? r.text(9) : nil
                if let emoji { reactions[target, default: []].append((who, emoji)) }
                return
            }
            guard r.int(14) == 0, kind < 1000 || kind >= 4000 else { return }
            var text = Self.words(r.text(2), r.data(3))
            if r.int(13) > 0 { text = "Unsent message" } else if text.isEmpty, r.int(15) == 0 { text = "Message from an app" }
            out.append(Bubble(id: r.int(0), guid: r.text(1) ?? "", text: text, mine: mine, sender: r.text(6), at: Self.date(r.int(5)),
                              failed: mine && r.int(10) != 0, delivered: r.int(11) == 1, read: r.int(12) > 0))
        }
        guard let first = out.first else { return [] }
        var files: [Int64: [Bubble.File]] = [:]
        try rows("""
            SELECT mj.message_id, a.ROWID, a.filename, a.transfer_name, a.mime_type FROM chat_message_join j
            JOIN message_attachment_join mj ON mj.message_id = j.message_id JOIN attachment a ON a.ROWID = mj.attachment_id
            WHERE j.chat_id IN (\(list)) AND j.message_date >= \(Self.stamp(first.at.addingTimeInterval(-1))) AND a.hide_attachment = 0
            """) { r in
            guard let path = r.text(2) else { return }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            let file = Bubble.File(id: r.int(1), url: url, name: r.text(3) ?? url.lastPathComponent, image: r.text(4)?.hasPrefix("image") == true)
            if files[r.int(0)]?.contains(file) != true { files[r.int(0), default: []].append(file) }
        }
        return out.map { b in
            var b = b
            b.files = files[b.id] ?? []
            b.reactions = reactions[b.guid]?.map(\.emoji) ?? []
            return b
        }
    }

    #if DEBUG
    /// Names for a made-up test database.
    func testNames() -> [String: String] {
        Dictionary((try? rows("SELECT handle, name FROM test_names") { ($0.text(0) ?? "", $0.text(1) ?? "") }) ?? [], uniquingKeysWith: { a, _ in a })
    }
    #endif

    // MARK: SQLite

    private struct Row {
        let s: OpaquePointer
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
        func data(_ i: Int32) -> Data? { sqlite3_column_blob(s, i).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(s, i))) } }
    }

    @discardableResult
    private func rows<T>(_ sql: String, _ read: (Row) -> T) throws -> [T] {
        if db == nil {
            var handle: OpaquePointer?
            let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
            guard code == SQLITE_OK else { sqlite3_close(handle); throw problem(code) }
            sqlite3_busy_timeout(handle, 1500)
            db = handle
        }
        var statement: OpaquePointer?
        var code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard code == SQLITE_OK, let statement else { throw problem(code) }
        var out: [T] = []
        while true {
            code = sqlite3_step(statement)
            if code == SQLITE_DONE { return out }
            guard code == SQLITE_ROW else { throw problem(code) }
            out.append(read(Row(s: statement)))
        }
    }

    private func problem(_ code: Int32) -> MessagesProblem {
        let said = db.map { String(cString: sqlite3_errmsg($0)) }
        // Start over next time rather than keep a connection that failed.
        sqlite3_close_v2(db)
        db = nil
        version = -1
        // Without Full Disk Access the file is there but can't be opened by anyone in this app.
        let file = Darwin.open(path, O_RDONLY)
        if file < 0 { return errno == EPERM || errno == EACCES ? .denied : .failed("There's no Messages history on this Mac. Sign in to Messages first.") }
        Darwin.close(file)
        // SQLite can't join the database's live log unless Messages is running.
        if code & 0xFF == SQLITE_CANTOPEN { return .failed("Open the Messages app once, and your conversations show up here.") }
        return .failed(said ?? "Messages' history couldn't be read.")
    }

    // MARK: Decoding

    private static func date(_ stamp: Int64) -> Date { Date(timeIntervalSinceReferenceDate: Double(stamp) / 1e9) }
    private static func stamp(_ date: Date) -> Int64 { Int64(date.timeIntervalSinceReferenceDate * 1e9) }

    /// The plain column when it's there, else the text inside the archived rich one. Attachment markers are dropped.
    static func words(_ text: String?, _ body: Data?) -> String {
        let raw = text?.isEmpty == false ? text! : body.flatMap(archived) ?? ""
        return raw.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Messages keeps rich text as an old typedstream archive: the class name NSString, a "+", a length, then UTF-8.
    private static func archived(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard let name = data.range(of: Data("NSString".utf8)),
              let plus = bytes[name.upperBound..<min(bytes.count, name.upperBound + 12)].firstIndex(of: 0x2B), plus + 1 < bytes.count else { return nil }
        var at = plus + 2, length = Int(bytes[plus + 1])
        // 0x81 and 0x82 say the length is in the next two or four bytes.
        if let wide = [0x81: 2, 0x82: 4][length] {
            guard at + wide <= bytes.count else { return nil }
            length = (0..<wide).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) }
            at += wide
        }
        guard length >= 0, at + length <= bytes.count else { return nil }
        return String(decoding: bytes[at..<at + length], as: UTF8.self)
    }
}

// MARK: Sending

enum MessageSender {
    /// Finds where it goes first and sends once at the end, so a miss can never send twice.
    private static let script = """
        on run {chatID, handleID, body}
          tell application "Messages"
            set target to missing value
            if chatID is not "-" then
              try
                set target to first chat whose id is chatID
              end try
            end if
            if target is missing value then
              if handleID is "-" then error "Messages can't find this conversation."
              set target to participant handleID of (first account whose service type is iMessage and enabled is true)
            end if
            send body to target
          end tell
        end run
        """

    /// Nil when Messages took it, else what went wrong.
    static func send(_ text: String, chat: String?, handle: String?) async -> String? {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process(), errors = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script, chat ?? "-", handle ?? "-", text]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = errors
                do { try process.run() } catch { return done.resume(returning: error.localizedDescription) }
                let said = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                if process.terminationStatus == 0 { return done.resume(returning: nil) }
                if said.contains("-1743") { return done.resume(returning: "Allow Armstrong Hub to control Messages in System Settings, Privacy & Security, Automation.") }
                let reason = said.components(separatedBy: "execution error: ").last?.components(separatedBy: " (-").first?.trimmingCharacters(in: .whitespacesAndNewlines)
                done.resume(returning: reason?.isEmpty == false ? reason! : "Messages didn't take it.")
            }
        }
    }
}

// MARK: Names

struct Person: Sendable {
    let name: String
    let first: String
    let handles: [String]
    let photo: Data?
}

enum People {
    /// The same number written two ways is the same person.
    static func key(_ handle: String) -> String {
        handle.contains("@") ? handle.lowercased() : String(handle.filter(\.isNumber).suffix(10))
    }

    /// The way Messages writes a number, so a new conversation matches the one it creates.
    static func address(_ number: String) -> String {
        if number.contains("@") { return number.lowercased() }
        let digits = number.filter(\.isNumber)
        return number.hasPrefix("+") ? "+" + digits : digits.count == 10 ? "+1" + digits : digits.count == 11 && digits.hasPrefix("1") ? "+" + digits : digits
    }

    static func pretty(_ handle: String) -> String {
        let d = handle.filter(\.isNumber)
        guard handle.hasPrefix("+1"), d.count == 11 else { return handle }
        let n = Array(d.dropFirst())
        return "(\(String(n[0..<3]))) \(String(n[3..<6]))-\(String(n[6..<10]))"
    }

    static func load() async -> [Person] {
        let store = CNContactStore()
        guard (try? await store.requestAccess(for: .contacts)) == true else { return [] }
        return await Task.detached(priority: .utility) {
            let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactOrganizationNameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactThumbnailImageDataKey] as [CNKeyDescriptor]
            var out: [Person] = []
            try? store.enumerateContacts(with: CNContactFetchRequest(keysToFetch: keys)) { c, _ in
                let full = [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " "), name = full.isEmpty ? c.organizationName : full
                let handles = c.phoneNumbers.map { address($0.value.stringValue) } + c.emailAddresses.map { address($0.value as String) }
                if !name.isEmpty, !handles.isEmpty { out.append(Person(name: name, first: c.givenName.isEmpty ? name : c.givenName, handles: handles, photo: c.thumbnailImageData)) }
            }
            return out
        }.value
    }
}

// MARK: Model

@MainActor
final class MessagesModel: ObservableObject {
    @Published private(set) var conversations: [Conversation]?
    @Published private(set) var problem: MessagesProblem?
    @Published private(set) var open: Conversation?
    @Published private(set) var bubbles: [Bubble]?
    @Published private(set) var outgoing: [Outgoing] = []
    @Published var drafts: [String: String] = [:]
    @Published var search = ""
    @Published private var people: [String: Person] = [:]
    /// The newest message looked at here, per conversation. Messages keeps its own read marks, which can't be set from outside.
    @Published private var seen = UserDefaults.standard.dictionary(forKey: "desk.messagesSeen") as? [String: Int64] ?? [:]

    private let store: MessageStore
    private let test: Bool
    /// The made-up database in use, if any.
    private(set) var testFile: String?
    private var limit = 120
    private var photos: [String: NSImage] = [:]
    private var askedNames = false
    /// Contacts have been read, so names and who you know can be trusted.
    private(set) var named = false
    /// Nothing counts as looked at while the window is out of sight.
    var hidden = false

    init() {
        #if DEBUG
        // `--messages-db <file>`: a made-up database, and nothing is ever sent.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--messages-db"), i + 1 < args.count { store = MessageStore(path: args[i + 1]); test = true; testFile = args[i + 1]; return }
        #endif
        store = MessageStore()
        test = false
    }

    // MARK: Loading

    private var loading = false
    func refresh(force: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let changed = try await store.changed()
            if changed || force || conversations == nil {
                let found = try await store.conversations()
                if found != conversations { conversations = found }
                if let id = open?.id, let fresh = found.first(where: { $0.id == id }) { open = fresh }
                await loadBubbles()
            }
            if problem != nil { problem = nil }
        } catch { problem = error as? MessagesProblem ?? .failed(error.localizedDescription) }
        if problem == nil { await loadNames() }
    }

    private func loadBubbles() async {
        guard let c = open else { return }
        guard let found = try? await store.bubbles(in: c.chats, limit: limit), open?.id == c.id else { return }
        if found != bubbles { bubbles = found }
        // The real message replaces the one on its way.
        outgoing.removeAll { o in o.conversation == c.id && o.error == nil && found.contains { $0.mine && $0.id > o.after && $0.text == o.text } }
        markSeen(c)
    }

    private func loadNames() async {
        guard !askedNames else { return }
        askedNames = true
        var found: [Person] = []
        #if DEBUG
        if test { found = await store.testNames().map { Person(name: $1, first: $1.split(separator: " ").first.map(String.init) ?? $1, handles: [$0], photo: nil) } }
        #endif
        if !test { found = await People.load() }
        people = Dictionary(found.flatMap { p in p.handles.map { (People.key($0), p) } }, uniquingKeysWith: { a, _ in a })
        named = true
    }

    func earlier() {
        limit += 200
        Task { await loadBubbles() }
    }
    var hasEarlier: Bool { (bubbles?.count ?? 0) > 0 && limit < 5000 && (bubbles?.count ?? 0) >= limit * 3 / 5 }

    // MARK: Opening

    func show(_ c: Conversation) {
        bubbles = c.chats.isEmpty ? [] : nil
        limit = 120
        withAnimation(Glass.open) { open = c }
        markSeen(c)
        Task { await loadBubbles() }
    }

    func close() { open = nil; bubbles = nil }

    private func markSeen(_ c: Conversation) {
        guard !hidden, c.last > seen[c.id] ?? 0 else { return }
        seen[c.id] = c.last
        if !test { UserDefaults.standard.set(seen, forKey: "desk.messagesSeen") }
    }
    func unread(_ c: Conversation) -> Int { c.unread.count { $0.id > seen[c.id] ?? 0 } }
    /// The oldest message there you haven't opened, here or on another device.
    func unopened(_ c: Conversation) -> Conversation.Unread? { c.unread.filter { $0.id > seen[c.id] ?? 0 }.min { $0.at < $1.at } }

    func answered(_ c: Conversation, after: Int64) async -> Bool? { try? await store.answered(in: c.chats, after: after) }
    private var writes: [String: (last: Int64, wrote: Bool)] = [:]
    /// Someone in your contacts, or someone you've written to. Codes, stores and strangers aren't.
    func knows(_ c: Conversation) async -> Bool {
        if (c.group ? c.people : [c.id]).contains(where: { person($0) != nil }) { return true }
        if let known = writes[c.id], known.wrote || known.last == c.last { return known.wrote }
        guard let wrote = await answered(c, after: 0) else { return false }
        writes[c.id] = (c.last, wrote)
        return wrote
    }

    // MARK: Names

    func person(_ handle: String) -> Person? { people[People.key(handle)] }

    func name(_ c: Conversation) -> String {
        if let title = c.title { return title }
        if !c.group { return person(c.id)?.name ?? People.pretty(c.id) }
        let names = c.people.map { person($0)?.first ?? People.pretty($0) }
        return names.isEmpty ? "Group" : names.count > 3 ? names.prefix(2).joined(separator: ", ") + " and \(names.count - 2) more" : names.formatted(.list(type: .and))
    }

    func photo(_ handle: String) -> NSImage? {
        let key = People.key(handle)
        if let image = photos[key] { return image }
        guard let image = people[key]?.photo.flatMap(NSImage.init(data:)) else { return nil }
        photos[key] = image
        return image
    }

    /// Conversations that match the search, then people you haven't written to yet.
    var shown: [Conversation] {
        let all = conversations ?? [], q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        let found = all.filter { c in name(c).localizedStandardContains(q) || c.preview.localizedStandardContains(q) || c.people.contains { person($0)?.name.localizedStandardContains(q) == true } }
        let have = Set(all.filter { !$0.group }.map { People.key($0.id) })
        var added = Set<String>()
        let new = people.values.filter { $0.name.localizedStandardContains(q) }.sorted { $0.name < $1.name }
            .filter { p in !p.handles.contains { have.contains(People.key($0)) } && added.insert(p.handles[0]).inserted }
            .prefix(12).map { Conversation(id: $0.handles[0], people: [$0.handles[0]], preview: "New message") }
        return found + new
    }

    // MARK: Sending

    func send() {
        guard let c = open else { return }
        let text = (drafts[c.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        drafts[c.id] = nil
        deliver(text, to: c)
    }

    func retry(_ o: Outgoing) {
        guard let c = open, c.id == o.conversation else { return }
        outgoing.removeAll { $0.id == o.id }
        deliver(o.text, to: c)
    }

    // For the agent board, which keeps its own record of what it sent.
    func newest() async throws -> Int64 { try await store.newest() }

    func post(_ text: String, to handle: String) async -> String? {
        guard !test else { return nil }
        return await MessageSender.send(text, chat: conversations?.first { $0.id == handle }?.guid, handle: handle)
    }

    func bubbles(with handle: String, after: Int64, until: Int64?) async throws -> [Bubble] {
        guard let c = conversations?.first(where: { $0.id == handle }) else { return [] }
        return try await store.bubbles(in: c.chats, limit: 200, after: after, until: until ?? .max)
    }

    private func deliver(_ text: String, to c: Conversation) {
        let o = Outgoing(conversation: c.id, text: text, after: c.last)
        outgoing.append(o)
        guard !test else { return }
        Task {
            if let error = await MessageSender.send(text, chat: c.guid, handle: c.group ? nil : c.id) {
                if let i = outgoing.firstIndex(where: { $0.id == o.id }) { outgoing[i].error = error }
                return
            }
            for _ in 0..<5 where outgoing.contains(where: { $0.id == o.id }) {
                await refresh(force: true)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
