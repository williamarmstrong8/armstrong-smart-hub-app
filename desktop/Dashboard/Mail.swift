import Foundation
import Network

// Just enough email to talk to an agent that lives in an inbox: send a message over SMTP, and read that one
// sender's replies over IMAP. The mailbox is opened read-only, so nothing in it is ever changed or marked read.

struct MailError: LocalizedError {
    let message: String
    /// The server had the whole message when the line dropped, so it may have gone out.
    var maybeSent = false
    var badPassword = false
    var errorDescription: String? { message }
}

struct MailServer: Sendable {
    var imap = "imap.gmail.com", smtp = "smtp.gmail.com"
    var imapPort: UInt16 = 993, smtpPort: UInt16 = 465
    /// Off only for the made-up server in tests, on this Mac.
    var tls = true
}

struct MailLogin: Sendable { let address: String; let password: String }

/// One connection, read a line or a count of bytes at a time.
private final class MailLine: @unchecked Sendable {
    private let connection: NWConnection
    private var buffer = Data()

    init(host: String, port: UInt16, tls: Bool) {
        connection = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: tls ? .tls : .tcp)
    }

    func open() async throws {
        try await limited {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: self.connection.stateUpdateHandler = nil; done.resume()
                    case .failed, .waiting, .cancelled:
                        self.connection.stateUpdateHandler = nil
                        self.connection.cancel()
                        done.resume(throwing: MailError(message: "Can't reach the mail server right now."))
                    default: break
                    }
                }
                self.connection.start(queue: .global(qos: .utility))
            }
        }
    }
    func close() { connection.cancel() }

    func send(_ text: String) async throws { try await send(Data(text.utf8)) }
    func send(_ data: Data) async throws {
        try await limited {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                self.connection.send(content: data, completion: .contentProcessed { $0.map { done.resume(throwing: $0) } ?? done.resume() })
            }
        }
    }

    func line() async throws -> String {
        while true {
            if let end = buffer.firstRange(of: Data([13, 10])) {
                let line = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
                buffer = Data(buffer[end.upperBound...])
                return line
            }
            guard buffer.count < 1_000_000 else { throw MailError(message: "The mail server sent something unreadable.") }
            try await more()
        }
    }
    func bytes(_ count: Int) async throws -> Data {
        guard count <= 30_000_000 else { throw MailError(message: "That email is too big to read here.") }
        while buffer.count < count { try await more() }
        let out = Data(buffer.prefix(count))
        buffer = Data(buffer.dropFirst(count))
        return out
    }
    private func more() async throws {
        let data = try await limited {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, Error>) in
                self.connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, _, error in
                    if let data, !data.isEmpty { done.resume(returning: data) } else { done.resume(throwing: error ?? MailError(message: "The mail server hung up.")) }
                }
            }
        }
        buffer.append(data)
    }
    /// Hangs up on a server that goes quiet, which ends whatever was waiting on it.
    private func limited<T>(_ work: () async throws -> T) async throws -> T {
        let timer = Task { [connection] in try await Task.sleep(for: .seconds(30)); connection.cancel() }
        defer { timer.cancel() }
        return try await work()
    }
}

/// The inbox side. Keeps its connection between looks, and opens a new one when it drops.
actor MailReader {
    struct Found: Sendable { let uid: UInt32; let raw: Data }
    private let server: MailServer, login: MailLogin
    private var line: MailLine?
    private var tags = 0
    private var validity: UInt32 = 0, next: UInt32 = 1
    private var busy = false

    init(_ server: MailServer, _ login: MailLogin) { self.server = server; self.login = login }

    func close() { line?.close(); line = nil }

    /// Where the mailbox ends now. Replies are looked for after this.
    func mark() async throws -> (validity: UInt32, uid: UInt32) {
        try await alone { line?.close(); line = nil; _ = try await ready(); return (validity, next - 1) }
    }

    /// Messages from any of `senders` past `uid`, oldest first.
    func messages(from senders: [String], after uid: UInt32, validity known: UInt32, since: Date) async throws -> (validity: UInt32, found: [Found]) {
        try await alone {
            _ = try await ready()
            _ = try await command("NOOP")
            // The server renumbered everything: look again from the start of the conversation.
            let start = known == validity ? uid : 0
            let day = DateFormatter()
            day.locale = Locale(identifier: "en_US_POSIX")
            day.dateFormat = "dd-MMM-yyyy"
            let from = senders.dropFirst().reduce("FROM \(quote(senders[0]))") { "OR \($0) FROM \(quote($1))" }
            let search = try await command("UID SEARCH UID \(start + 1):* SINCE \(day.string(from: since.addingTimeInterval(-86400))) \(from)")
            let uids = search.filter { $0.text.uppercased().hasPrefix("* SEARCH") }.flatMap { $0.text.split(separator: " ").compactMap { UInt32($0) } }.filter { $0 > start }.sorted()
            var found: [Found] = []
            for uid in uids.prefix(50) {
                // PEEK leaves it unread. Three megabytes is plenty for the words; the rest is attachments.
                if let raw = try await command("UID FETCH \(uid) (BODY.PEEK[]<0.3000000>)").compactMap(\.literal).first { found.append(Found(uid: uid, raw: raw)) }
            }
            return (validity, found)
        }
    }

    /// An actor lets a second call in while the first waits on the network; the connection can't take that.
    private func alone<T>(_ work: () async throws -> T) async throws -> T {
        while busy { try await Task.sleep(for: .milliseconds(100)) }
        busy = true
        defer { busy = false }
        do { return try await work() } catch { line?.close(); line = nil; throw error }
    }

    private func ready() async throws -> MailLine {
        if let line { return line }
        let l = MailLine(host: server.imap, port: server.imapPort, tls: server.tls)
        try await l.open()
        line = l
        guard try await l.line().hasPrefix("* OK") else { throw MailError(message: "The mail server isn't taking connections right now.") }
        do { _ = try await command("LOGIN \(quote(login.address)) \(quote(login.password))") } catch let e as MailError where e.badPassword {
            throw MailError(message: "Gmail didn't accept that address and app password.", badPassword: true)
        }
        // All Mail, so a reply you've already archived still counts.
        let all = try await command("LIST \"\" \"*\"").first { $0.text.contains("\\All") }.flatMap { r in
            r.text.hasSuffix("\"") ? r.text.dropLast().components(separatedBy: "\"").last : r.text.components(separatedBy: " ").last
        }
        for r in try await command("EXAMINE \(quote(all ?? "INBOX"))") {
            func number(_ key: String) -> UInt32? { r.text.range(of: "[\(key) ").flatMap { UInt32(r.text[$0.upperBound...].prefix { $0.isNumber }) } }
            if let v = number("UIDVALIDITY") { validity = v }
            if let n = number("UIDNEXT") { next = max(1, n) }
        }
        return l
    }

    private struct Response { let text: String; let literal: Data? }
    private func command(_ text: String) async throws -> [Response] {
        guard let line else { throw MailError(message: "The mail server hung up.") }
        tags += 1
        let tag = "a\(tags)"
        try await line.send("\(tag) \(text)\r\n")
        var out: [Response] = []
        while true {
            var said = try await line.line(), literal: Data?
            // "{123}" at the end of a line means 123 bytes follow, and then the rest of the line.
            while said.hasSuffix("}"), let open = said.lastIndex(of: "{"), let count = Int(said[said.index(after: open)...].dropLast()) {
                let data = try await line.bytes(count)
                if literal == nil { literal = data }
                said = said[..<open] + (try await line.line())
            }
            if said.hasPrefix(tag + " ") {
                if said.uppercased().hasPrefix("\(tag) OK".uppercased()) { return out }
                throw MailError(message: "The mail server said: \(said.dropFirst(tag.count + 1))", badPassword: text.hasPrefix("LOGIN"))
            }
            out.append(Response(text: said, literal: literal))
        }
    }
    private func quote(_ s: String) -> String { "\"" + s.filter { !$0.isNewline }.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
}

struct OutgoingMail: Sendable {
    let id: String, to: String, subject: String, text: String
    /// The conversation so far, oldest first, so the other side sees one thread.
    let references: [String]

    func data(from: String, at date: Date = Date()) -> Data {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        var head = ["From: <\(from)>", "To: <\(to)>", "Subject: \(Self.header(subject))", "Date: \(stamp.string(from: date))", "Message-ID: \(id)"]
        if let last = references.last { head += ["In-Reply-To: \(last)", "References: \(references.suffix(20).joined(separator: "\r\n "))"] }
        head += ["MIME-Version: 1.0", "Content-Type: text/plain; charset=utf-8", "Content-Transfer-Encoding: base64"]
        let body = Data(text.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        return Data((head.joined(separator: "\r\n") + "\r\n\r\n" + body + "\r\n").utf8)
    }
    private static func header(_ s: String) -> String {
        if s.allSatisfy({ $0.isASCII && !$0.isNewline }) { return s }
        let all = Array(s.filter { !$0.isNewline })
        return stride(from: 0, to: all.count, by: 8).map { "=?utf-8?B?\(Data(String(all[$0..<min($0 + 8, all.count)]).utf8).base64EncodedString())?=" }.joined(separator: "\r\n ")
    }
}

enum MailSender {
    static func send(_ mail: OutgoingMail, _ server: MailServer, _ login: MailLogin) async throws {
        let line = MailLine(host: server.smtp, port: server.smtpPort, tls: server.tls)
        defer { line.close() }
        func reply(_ want: String) async throws {
            var said = try await line.line()
            while said.dropFirst(3).first == "-" { said = try await line.line() }
            if said.hasPrefix("535") || said.hasPrefix("534") { throw MailError(message: "Gmail didn't accept the app password.", badPassword: true) }
            guard said.hasPrefix(want) else { throw MailError(message: "The mail server refused it: \(said)") }
        }
        func say(_ text: String, _ want: String) async throws { try await line.send(text + "\r\n"); try await reply(want) }
        try await line.open()
        try await reply("220")
        try await say("EHLO localhost", "250")
        try await say("AUTH PLAIN \(Data("\0\(login.address)\0\(login.password)".utf8).base64EncodedString())", "235")
        try await say("MAIL FROM:<\(login.address)>", "250")
        try await say("RCPT TO:<\(mail.to)>", "250")
        try await say("DATA", "354")
        // No line of it can start with a dot: headers don't, and the body is base64.
        do { try await line.send(mail.data(from: login.address)); try await say(".", "250") } catch let e as MailError where e.message.hasPrefix("The mail server refused") { throw e } catch {
            throw MailError(message: "The connection dropped while it was sending, so it may have gone out.", maybeSent: true)
        }
    }
}

// MARK: Reading a message

/// The parts of an email that matter in a chat: who, which conversation, the new words, and any files' names.
struct IncomingMail {
    let from: String
    let id: String
    let subject: String
    let references: [String]
    let text: String
    let files: [String]

    init(_ raw: Data) {
        let top = Part(raw)
        from = Self.address(top.headers["from"] ?? "")
        id = Self.ids(top.headers["message-id"] ?? "").first ?? ""
        subject = Self.words(top.headers["subject"] ?? "")
        references = Self.ids((top.headers["references"] ?? "") + " " + (top.headers["in-reply-to"] ?? ""))
        var files: [String] = []
        text = Self.newWords(Self.read(top, &files, 0)).trimmingCharacters(in: .whitespacesAndNewlines)
        self.files = files
    }

    /// "Re: Fwd: Trip" is about "trip".
    static func topic(_ subject: String) -> String {
        subject.replacingOccurrences(of: #"^\s*((re|fwd?|aw)\s*(\[\d+\])?:\s*)+"#, with: "", options: [.regularExpression, .caseInsensitive]).trimmingCharacters(in: .whitespaces).lowercased()
    }

    private struct Part {
        var headers: [String: String] = [:]
        var body = Data()
        init(_ raw: Data) {
            // Work on LF lines whatever it arrived with.
            var data = Data(capacity: raw.count)
            for b in raw where b != 13 { data.append(b) }
            let split = data.first == 10 ? data.startIndex..<data.startIndex + 1 : data.firstRange(of: Data([10, 10]))
            let head = split.map { data[..<$0.lowerBound] } ?? data[...]
            body = split.map { Data(data[$0.upperBound...]) } ?? Data()
            var last = ""
            for l in String(decoding: head, as: UTF8.self).split(separator: "\n") {
                if l.first == " " || l.first == "\t" { headers[last]? += " " + l.trimmingCharacters(in: .whitespaces); continue }
                guard let colon = l.firstIndex(of: ":") else { continue }
                last = l[..<colon].lowercased()
                headers[last] = l[l.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        var type: String { (headers["content-type"] ?? "text/plain").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain" }
        func parameter(_ name: String, of header: String = "content-type") -> String? {
            guard let h = headers[header], let r = h.range(of: #"(?i)[;\s]\#(name)\*?=("[^"]*"|[^;\s]+)"#, options: .regularExpression) else { return nil }
            return h[r].split(separator: "=", maxSplits: 1).last.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        var decoded: Data {
            switch headers["content-transfer-encoding"]?.lowercased() {
            case "base64": return Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data()
            case "quoted-printable": return IncomingMail.unquote(body, header: false)
            default: return body
            }
        }
    }

    private static func read(_ part: Part, _ files: inout [String], _ depth: Int) -> String {
        guard depth < 12 else { return "" }
        if part.type.hasPrefix("multipart/"), let boundary = part.parameter("boundary") {
            let parts = split(part.body, boundary).map { Part($0) }
            if part.type == "multipart/alternative" {
                // The same words twice: the plain ones if they're there.
                var unused: [String] = []
                let plain = parts.filter { $0.type == "text/plain" }.map { read($0, &unused, depth + 1) }.joined()
                if !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return plain }
                return parts.map { read($0, &files, depth + 1) }.first { !$0.isEmpty } ?? ""
            }
            return parts.map { read($0, &files, depth + 1) }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        let name = part.parameter("filename", of: "content-disposition") ?? part.parameter("name")
        if part.headers["content-disposition"]?.lowercased().hasPrefix("attachment") == true || !part.type.hasPrefix("text/") {
            if let name { files.append(words(name)) }
            return ""
        }
        let text = string(part.decoded, part.parameter("charset"))
        if part.type == "text/html" { return plain(text) }
        guard part.parameter("format")?.lowercased() == "flowed" else { return text }
        // Flowed text ends a line with a space when the paragraph carries on.
        return text.components(separatedBy: "\n").reduce(into: "") { out, l in out += l.hasSuffix(" ") && l != "-- " ? l : l + "\n" }
    }

    private static func split(_ body: Data, _ boundary: String) -> [Data] {
        var out: [Data] = [], current: Data?
        let mark = Data("--\(boundary)".utf8), end = Data("--\(boundary)--".utf8)
        for line in body.split(separator: 10, omittingEmptySubsequences: false) {
            if line.starts(with: end) { break }
            if line.starts(with: mark), line.dropFirst(mark.count).allSatisfy({ $0 == 32 || $0 == 9 }) { if let current { out.append(current) }; current = Data(); continue }
            current?.append(contentsOf: line)
            current?.append(10)
        }
        if let current { out.append(current) }
        return out
    }

    private static func string(_ data: Data, _ charset: String?) -> String {
        if let charset, charset.lowercased() != "utf-8" {
            let encoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if encoding != kCFStringEncodingInvalidId, let s = String(data: data, encoding: .init(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return s }
        }
        return String(decoding: data, as: UTF8.self)
    }

    fileprivate static func unquote(_ data: Data, header: Bool) -> Data {
        var out = Data(), i = data.startIndex
        func hex(_ b: UInt8) -> UInt8? { Character(UnicodeScalar(b)).hexDigitValue.map(UInt8.init) }
        while i < data.endIndex {
            let b = data[i]
            if b == 61 {
                if i + 1 < data.endIndex, data[i + 1] == 10 { i += 2; continue }
                if i + 2 < data.endIndex, let h = hex(data[i + 1]), let l = hex(data[i + 2]) { out.append(h << 4 | l); i += 3; continue }
            }
            out.append(header && b == 95 ? 32 : b)
            i += 1
        }
        return out
    }

    /// Decodes "=?utf-8?B?…?=" in a header.
    private static func words(_ s: String) -> String {
        guard let find = try? NSRegularExpression(pattern: #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#) else { return s }
        let joined = s.replacingOccurrences(of: #"\?=\s+=\?"#, with: "?==?", options: .regularExpression), whole = joined as NSString
        var out = "", at = 0
        for m in find.matches(in: joined, range: NSRange(location: 0, length: whole.length)) {
            out += whole.substring(with: NSRange(location: at, length: m.range.location - at))
            let body = whole.substring(with: m.range(at: 3))
            let data = whole.substring(with: m.range(at: 2)).lowercased() == "b" ? Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data() : unquote(Data(body.utf8), header: true)
            out += string(data, whole.substring(with: m.range(at: 1)))
            at = m.range.location + m.range.length
        }
        return out + whole.substring(from: at)
    }
    private static func ids(_ s: String) -> [String] {
        var out: [String] = [], rest = s[...]
        while let r = rest.range(of: #"<[^<>\s]+>"#, options: .regularExpression) { out.append(String(rest[r])); rest = rest[r.upperBound...] }
        return out
    }
    /// The address itself, never the display name, which anyone can set to anything.
    private static func address(_ s: String) -> String {
        let bare = s.replacingOccurrences(of: #""(\\.|[^"\\])*""#, with: "", options: .regularExpression)
        if let r = bare.range(of: #"<[^<>]*>\s*$"#, options: .regularExpression) { return bare[r].trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")).lowercased() }
        return bare.trimmingCharacters(in: .whitespaces).lowercased()
    }

    // MARK: Words

    private static func plain(_ html: String) -> String {
        var s = html
        func swap(_ pattern: String, _ with: String) { s = s.replacingOccurrences(of: "(?is)" + pattern, with: with, options: .regularExpression) }
        swap("<!--.*?-->", "")
        swap("<(style|script|head|title)\\b.*?</\\1>", "")
        // What it's replying to.
        swap("<div[^>]*class=\"?[^\">]*gmail_quote.*", "")
        swap("<blockquote[^>]*type=\"?cite.*", "")
        swap("\\s+", " ")
        swap("<a\\b[^>]*href=\"(https?://[^\"\\s]+)\"[^>]*>(.*?)</a>", "[$2]($1)")
        swap("<li\\b[^>]*>", "\n• ")
        swap("<(br|hr)\\b[^>]*>", "\n")
        swap("</(p|h[1-6]|ul|ol|table|blockquote)>", "\n\n")
        swap("</(div|tr)>", "\n")
        swap("</t[dh]>", "  ")
        swap("<[^>]+>", "")
        for (k, v) in ["nbsp": " ", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "rsquo": "’", "lsquo": "‘", "ldquo": "“", "rdquo": "”", "ndash": "–", "mdash": "—", "hellip": "…", "bull": "•"] {
            s = s.replacingOccurrences(of: "&\(k);", with: v)
        }
        while let r = s.range(of: #"&#(x[0-9a-fA-F]{1,6}|[0-9]{1,7});"#, options: .regularExpression) {
            let code = s[r].dropFirst(2).dropLast()
            s.replaceSubrange(r, with: (code.first == "x" ? UInt32(code.dropFirst(), radix: 16) : UInt32(code)).flatMap(UnicodeScalar.init).map { String(Character($0)) } ?? "")
        }
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        return s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "\n").replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
    }

    /// Leaves out the copy of your own message that email puts under a reply.
    private static func newWords(_ text: String) -> String {
        let quote = #"(?m)^[ \t]*(On [^\n]{4,200}(\n[^\n]{0,200})?wrote:|-{2,} ?Original Message ?-{2,}|_{20,})[ \t]*$"#
        guard let mark = text.range(of: quote, options: .regularExpression) else { return text }
        let above = String(text[..<mark.lowerBound]), below = text[mark.upperBound...].components(separatedBy: "\n")
        func quoted(_ l: String) -> Bool { l.trimmingCharacters(in: .whitespaces).hasPrefix(">") }
        // Answers written between the quoted lines are still answers.
        let kept = below.contains(where: quoted) ? below.filter { !quoted($0) }.joined(separator: "\n") : ""
        let out = above + "\n" + kept
        return out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? text : out
    }
}
