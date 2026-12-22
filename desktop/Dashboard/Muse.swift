import Foundation
import Security
import SwiftUI

// Muse is an agent that only speaks email. Here it's a chat like the others: what you type goes out from your
// Gmail, and what it answers comes back into the same conversation.

@MainActor
final class MuseModel: ObservableObject {
    struct Line: Codable, Equatable { var mine: Bool; var text: String; var failed = false; var at: Date? = Date() }
    /// The one conversation that's open: an email thread.
    private struct Chat: Codable {
        var subject: String
        var started = Date()
        /// Every message in it, both ways, oldest first.
        var ids: [String] = []
        var lines: [Line] = []
        var validity: UInt32
        var uid: UInt32
        var waiting: Date?
        /// How many of the last lines you haven't looked at.
        var fresh: Int?
    }
    struct Setup: Codable, Equatable { var account = ""; var agent = "" }

    @Published private(set) var setup = Setup()
    @Published private(set) var connected = false
    @Published private(set) var connecting = false
    @Published private(set) var setupError: String?
    /// Shows the address and password fields over the conversation.
    @Published var editing = false
    /// A reply came in that you haven't looked at.
    var unread: Bool { (chat?.fresh ?? 0) > 0 }

    /// Shows the conversation: its lines, whether it's waiting, and what to say meanwhile.
    var show: (([ChatLine], Bool, String?) -> Void)?
    var watching: () -> Bool = { false }
    /// What to notify about, nil when there's nothing new.
    var news: ((AgentNotice?) -> Void)?

    private var chat: Chat?
    private var shown: [ChatLine] = []
    private var sending = false
    private var trouble: String?
    private var server = MailServer()
    private var password: String?
    private var reader: MailReader?
    private var loop: Task<Void, Never>?
    private let folder: URL
    private let testing: Bool

    init() {
        let args = CommandLine.arguments
        var folder = URL.applicationSupportDirectory.appending(path: "Armstrong Hub"), testing = false
        #if DEBUG
        // `--mail-test <folder> <imap port> <smtp port>`: a made-up mail server on this Mac.
        if let i = args.firstIndex(of: "--mail-test"), i + 3 < args.count {
            folder = URL(fileURLWithPath: args[i + 1])
            testing = true
            server = MailServer(imap: "127.0.0.1", smtp: "127.0.0.1", imapPort: UInt16(args[i + 2])!, smtpPort: UInt16(args[i + 3])!, tls: false)
        }
        #endif
        self.folder = folder
        self.testing = testing
        if let data = try? Data(contentsOf: folder.appending(path: "muse.json")), let s = try? JSONDecoder().decode(Setup.self, from: data) { setup = s }
        // A second copy being checked leaves the real mailbox alone.
        guard testing || !args.contains("--no-notch") else { return }
        password = testing ? try? String(contentsOf: folder.appending(path: "password"), encoding: .utf8) : Keychain.read()
        if let data = try? Data(contentsOf: folder.appending(path: "muse-chat.json")) { chat = try? JSONDecoder().decode(Chat.self, from: data) }
        connected = password != nil && !setup.account.isEmpty && !setup.agent.isEmpty
        if connected { open() }
    }

    func start() { publish() }

    // MARK: Connecting

    static func valid(_ address: String) -> Bool { address.range(of: #"^[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil }

    func connect(account: String, password typed: String, agent: String) {
        let next = Setup(account: account.trimmingCharacters(in: .whitespaces).lowercased(), agent: agent.trimmingCharacters(in: .whitespaces).lowercased())
        // Google shows app passwords in groups of four.
        let secret = typed.isEmpty && next.account == setup.account ? password ?? "" : typed.filter { !$0.isWhitespace }
        guard Self.valid(next.account), Self.valid(next.agent) else { setupError = "Check the two email addresses."; return }
        guard !secret.isEmpty else { setupError = "Paste the app password from Google."; return }
        connecting = true
        setupError = nil
        Task {
            defer { connecting = false }
            do {
                let probe = MailReader(server, MailLogin(address: next.account, password: secret))
                _ = try await probe.mark()
                await probe.close()
                if !testing { try Keychain.write(secret) }
                if next != setup { chat = nil; saveChat() }
                setup = next
                password = secret
                try write(next, "muse.json")
                withAnimation(Glass.open) { connected = true; editing = false }
                open()
                publish()
            } catch { setupError = error.localizedDescription }
        }
    }

    func disconnect() {
        loop?.cancel()
        let old = reader
        Task { await old?.close() }
        reader = nil
        password = nil
        if !testing { Keychain.delete() }
        withAnimation(Glass.open) { connected = false; editing = false }
        publish()
    }

    private func open() {
        guard let password else { return }
        let old = reader
        Task { await old?.close() }
        reader = MailReader(server, MailLogin(address: setup.account, password: password))
        trouble = nil
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.look()
                try? await Task.sleep(for: .seconds(self.pause))
            }
        }
    }
    /// Often while you're waiting on an answer, now and then once the conversation has gone quiet.
    private var pause: Double {
        if testing { return 1 }
        guard let since = chat?.waiting else { return 45 }
        return Date().timeIntervalSince(since) < 900 ? 5 : 30
    }

    // MARK: Talking

    func send(_ text: String) {
        guard let password, let reader, !sending else { return }
        sending = true
        chat?.fresh = nil
        let mine = (chat?.lines.count ?? 0)
        let first = text.split(whereSeparator: \.isNewline).first.map { String($0.prefix(70)) } ?? "Hello"
        if chat == nil { chat = Chat(subject: first, validity: 0, uid: 0) }
        chat?.lines.append(Line(mine: true, text: text))
        publish()
        let started = chat!.started
        Task {
            defer { sending = false; saveChat(); publish() }
            do {
                // Where the mailbox ends before it goes out, so no reply can slip past.
                if chat?.ids.isEmpty == true {
                    let mark = try await reader.mark()
                    guard chat?.started == started else { return }
                    chat?.validity = mark.validity
                    chat?.uid = mark.uid
                }
                guard let c = chat, c.started == started else { return }
                let domain = setup.account.split(separator: "@").last.map(String.init) ?? "localhost"
                let mail = OutgoingMail(id: "<\(UUID().uuidString.lowercased())@\(domain)>", to: setup.agent, subject: c.ids.isEmpty ? c.subject : "Re: \(c.subject)", text: text, references: c.ids)
                // Written down first: if the app quits now, its answer still finds its way here.
                chat?.ids.append(mail.id)
                saveChat()
                do { try await MailSender.send(mail, server, MailLogin(address: setup.account, password: password)) } catch let e as MailError where e.maybeSent {
                    guard chat?.started == started else { return }
                    chat?.lines.append(Line(mine: false, text: e.message + " If Muse answers, you'll see it here.", failed: true))
                    arrived()
                    chat?.waiting = Date()
                    return
                } catch {
                    if chat?.started == started { chat?.ids.removeAll { $0 == mail.id } }
                    throw error
                }
                guard chat?.started == started else { return }
                chat?.waiting = Date()
            } catch {
                guard chat?.started == started, chat!.lines.count > mine else { return }
                chat?.lines.append(Line(mine: false, text: error.localizedDescription, failed: true))
                arrived()
            }
        }
    }

    /// Stops the spinner. Muse may still be working, and a late answer still shows up.
    func stopWaiting() { chat?.waiting = nil; saveChat(); publish() }
    func newChat() { chat = nil; shown = []; saveChat(); publish() }
    func seen() { if unread { chat?.fresh = nil; saveChat(); tell() } }
    private func arrived() { if !watching() { let n = chat?.fresh ?? 0; chat?.fresh = n + 1 } }
    private func tell() {
        let lines = (chat?.lines ?? []).suffix(chat?.fresh ?? 0).filter { !$0.mine }
        news?(lines.last.map { AgentNotice(agent: .muse, text: $0.text, count: lines.count, at: $0.at ?? Date(), failed: $0.failed) })
    }

    /// Muse sometimes answers in its own app and never by email. Waiting on that forever says it's busy when it isn't.
    private func giveUp() {
        guard let since = chat?.waiting, Date().timeIntervalSince(since) > (testing ? 8 : 900) else { return }
        chat?.waiting = nil
        chat?.lines.append(Line(mine: false, text: "No answer by email yet. Muse may have answered in its own app. If it still emails, you'll see it here."))
        saveChat()
        publish()
    }

    private func look() async {
        defer { giveUp() }
        guard let reader, let c = chat, !c.ids.isEmpty else { return }
        do {
            let got = try await reader.messages(from: [setup.agent, "mailer-daemon@"], after: c.uid, validity: c.validity, since: c.started)
            guard chat?.started == c.started else { return }
            trouble = nil
            var changed = got.validity != chat?.validity
            chat?.validity = got.validity
            if changed { chat?.uid = 0 }
            for f in got.found {
                if f.uid > chat?.uid ?? 0 { chat?.uid = f.uid }
                changed = true
                take(IncomingMail(f.raw), f.raw)
            }
            if changed { saveChat() }
        } catch {
            guard chat?.started == c.started, !Task.isCancelled else { return }
            trouble = (error as? MailError)?.badPassword == true ? "Gmail stopped accepting the app password. Open Email settings." : "Can't reach Gmail. Trying again…"
        }
        publish()
    }

    private func take(_ m: IncomingMail, _ raw: Data) {
        guard let c = chat, m.id.isEmpty || !c.ids.contains(m.id) else { return }
        if m.from.hasPrefix("mailer-daemon@") {
            // Only a bounce of something said here.
            guard let last = c.ids.last(where: { raw.firstRange(of: Data($0.utf8)) != nil }), !last.isEmpty else { return }
            chat?.lines.append(Line(mine: false, text: "The email couldn't be delivered. Check Muse's address in Email settings.", failed: true))
            arrived()
            chat?.waiting = nil
            return
        }
        guard m.from == setup.agent else { return }
        // Its answers to something else you've emailed it belong in your inbox, not here.
        let ours = !Set(m.references).isDisjoint(with: c.ids) || (m.references.isEmpty && IncomingMail.topic(m.subject) == IncomingMail.topic(c.subject))
        guard ours else { return }
        if !m.id.isEmpty { chat?.ids.append(m.id) }
        let files = m.files.isEmpty ? "" : (m.files.count == 1 ? "Attached: " : "Attached files: ") + m.files.joined(separator: ", ") + ". It's in your Gmail."
        let text = [m.text, files].filter { !$0.isEmpty }.joined(separator: "\n\n")
        chat?.lines.append(Line(mine: false, text: text.isEmpty ? "(An empty email)" : text))
        chat?.waiting = nil
        arrived()
    }

    private func publish() {
        let lines = chat?.lines ?? []
        // Keep each line's identity, so the view only adds what's new.
        if shown.count > lines.count { shown = [] }
        for i in shown.count..<lines.count { shown.append(ChatLine(role: lines[i].mine ? .you : .jarvis, text: lines[i].text, failed: lines[i].failed)) }
        let busy = sending || chat?.waiting != nil
        var activity: String?
        if busy {
            let long = chat?.waiting.map { Date().timeIntervalSince($0) > 120 } ?? false
            activity = trouble ?? (sending ? "Sending…" : long ? "Still waiting. You can leave, the answer will be here." : "Muse is on it…")
        }
        show?(shown, busy, activity)
        tell()
    }

    // MARK: Saving

    private func write(_ value: some Encodable, _ name: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try JSONEncoder().encode(value).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    private func saveChat() {
        if let chat { try? write(chat, "muse-chat.json") } else { try? FileManager.default.removeItem(at: folder.appending(path: "muse-chat.json")) }
    }
}

/// The app password, in your login keychain.
private enum Keychain {
    private static let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "Armstrong Hub mail", kSecAttrAccount: "muse"]

    static func read() -> String? {
        var out: CFTypeRef?
        guard SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &out) == errSecSuccess else { return nil }
        return (out as? Data).map { String(decoding: $0, as: UTF8.self) }
    }
    static func write(_ secret: String) throws {
        SecItemDelete(item as CFDictionary)
        let status = SecItemAdd(item.merging([kSecValueData: Data(secret.utf8), kSecAttrLabel: "Armstrong Hub mail"]) { $1 } as CFDictionary, nil)
        guard status == errSecSuccess else { throw MailError(message: "The app password couldn't be saved in your keychain.") }
    }
    static func delete() { SecItemDelete(item as CFDictionary) }
}

// MARK: Setup

struct MuseSetup: View {
    @EnvironmentObject private var muse: MuseModel
    @EnvironmentObject private var desk: DeskModel
    @State private var account = ""
    @State private var agent = ""
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Orb(agent: .muse, working: muse.connecting, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(muse.connected ? "Email settings" : "Connect Muse").font(.system(size: 22, weight: .light))
                    Text("Muse works by email. Your messages go out from your Gmail, and its answers show up here.").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { withAnimation(Glass.open) { if muse.connected { muse.editing = false } else { desk.barOpen = false } } } label: { Image(systemName: muse.connected ? "xmark" : "chevron.down").padding(4).contentShape(.rect) }
                    .buttonStyle(.plain).accessibilityLabel("Close")
            }
            VStack(spacing: 10) {
                field("Muse's email", TextField("", text: $agent, prompt: Text(verbatim: "name@muse.ai")))
                field("Your Gmail", TextField("", text: $account, prompt: Text(verbatim: "you@gmail.com")))
                field("App password", SecureField(muse.connected ? "Saved. Leave empty to keep it" : "16 letters from Google", text: $password).onSubmit(connect))
            }
            if let e = muse.setupError { Label(e, systemImage: "exclamationmark.circle").font(.system(size: 12.5)).foregroundStyle(Glass.bad) }
            HStack(spacing: 10) {
                Button(muse.connecting ? "Checking…" : muse.connected ? "Save" : "Connect", action: connect).buttonStyle(.glassProminent).tint(Glass.accent).disabled(muse.connecting)
                Link("Get an app password", destination: URL(string: "https://myaccount.google.com/apppasswords")!).buttonStyle(.glass)
                Spacer()
                if muse.connected { Button("Disconnect", role: .destructive) { muse.disconnect() }.buttonStyle(.glass) }
            }
            .controlSize(.large)
        }
        .padding(24)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .shadow(color: .black.opacity(0.14), radius: 26, y: 12)
        .onAppear { account = muse.setup.account; agent = muse.setup.agent }
    }
    private func connect() { muse.connect(account: account, password: password, agent: agent) }
    private func field(_ label: String, _ input: some View) -> some View {
        HStack {
            Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
            input.textFieldStyle(.plain).font(.system(size: 14)).autocorrectionDisabled().accessibilityLabel(label)
        }
        .padding(.horizontal, 14).padding(.vertical, 11).background(.primary.opacity(0.055), in: .rect(cornerRadius: 14))
    }
}
