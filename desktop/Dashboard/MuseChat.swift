import AppKit
import CryptoKit
import WebKit

// Your chat with Muse, live. Muse has no way in for other apps, so the hub keeps its page open out of sight, types what
// you send into its message box, and shows what's in its conversation. When Meta changes the page this can stop
// working: then what you send goes by email (Muse.swift), and "Show Muse's page" still works.

@MainActor
final class MuseChat: ObservableObject {
    /// One message on the page.
    private struct Row: Decodable, Equatable { var mine: Bool; var text: String; var choices: [String]; var stuck: Bool? }
    private struct Look: Decodable { var ready: Bool; var signedOut: Bool; var busy: Bool; var total: Int; var rows: [Row] }

    let page: MuseLive
    /// Shows the conversation: its lines, whether it's waiting, and what to say meanwhile.
    var show: (([ChatLine], Bool, String?) -> Void)?
    var news: ((AgentNotice?) -> Void)?
    var watching: () -> Bool = { false }
    /// Muse's page can't be used now: the message should go another way.
    var fallback: ((String) -> Void)?
    var unread: Bool { fresh > 0 || missed }

    private var lines: [ChatLine] = []
    private var total = 0
    /// Your newest message is on the page but hasn't reached Muse: the page says "Still sending" under it.
    private var stuck = false
    /// Sent, but not in the conversation yet.
    private var pending: ChatLine?
    private var trouble: ChatLine? { didSet { missed = trouble != nil && !watching(); troubleAt = Date(); tell() } }
    /// Something went wrong with a message, and you haven't seen that yet.
    private var missed = false
    private var troubleAt = Date()
    private var sending = false
    private var waiting: Date?
    /// The last message when you sent something: the answer comes after it.
    private var asked: ChatLine.ID?
    private var steady = 0
    private var ready = false
    private var missing: Date?
    private var fresh = 0
    private var newest = Date()
    private var seenLine: ChatLine.ID?
    private var looked = false
    /// The last answer you saw, kept as a fingerprint so the words aren't stored.
    private var seenPrint = UserDefaults.standard.string(forKey: "muse.liveSeen")
    private var loop: Task<Void, Never>?

    init(page: MuseLive) { self.page = page }

    func start() {
        page.arrived = { [weak self] in self?.run() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            // The page's connection doesn't always survive sleep.
            MainActor.assumeIsolated { if let self, self.page.signedIn, !self.page.onScreen, !self.sending { self.ready = false; self.page.load() } }
        }
        if page.signedIn { run() }
    }

    private func run() {
        page.keepRunning()
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.page.signedIn else { return }
                await self.look()
                try? await Task.sleep(for: .seconds(self.waiting != nil || self.watching() || !self.ready ? 1 : 4))
            }
        }
    }

    // MARK: Reading

    private func look() async {
        // While you use the page yourself it's left alone, except for reading it.
        guard let json = try? await page.web.callAsyncJavaScript(Self.read, arguments: ["scroll": !page.onScreen], contentWorld: .defaultClient) as? String,
              let look = try? JSONDecoder().decode(Look.self, from: Data(json.utf8)), look.ready else { return notThere(await signedOut()) }
        missing = nil
        ready = true
        let old = lines
        lines = Self.match(old, look.rows.suffix(40))
        total = look.total
        stuck = look.rows.last { $0.mine }?.stuck == true
        // The first look after opening the app: everything up to what you'd seen is old.
        if !looked, let last = lines.last(where: { $0.role == .jarvis }) {
            looked = true
            seenLine = seenPrint == nil ? last.id : lines.last { $0.role == .jarvis && Self.print($0.text) == seenPrint }?.id
        }
        if lines == old, !look.busy { steady += 1 } else { steady = 0 }
        // An answer counts once it has stopped growing.
        let settled = steady >= 1
        if let at = waiting, settled, pending == nil, lines.last?.role == .jarvis && lines.last?.id != asked || Date().timeIntervalSince(at) > 900 { waiting = nil }
        if settled { count() }
        publish()
    }

    private func signedOut() async -> Bool {
        guard page.web.url?.host() == MuseLive.home.host(), !page.loading else { return false }
        return await (try? page.web.evaluateJavaScript("!document.querySelector('textarea') && [...document.querySelectorAll('input')].some(i => /number or email/i.test(i.placeholder + i.name + (i.getAttribute('aria-label') || '')))")) as? Bool ?? false
    }

    private func notThere(_ signedOut: Bool) {
        ready = false
        let since = missing ?? Date()
        missing = since
        let gone = Date().timeIntervalSince(since)
        if signedOut, gone > 15 { page.signedIn = false; waiting = nil; lines = []; publish(); return }
        // Offline, or stuck halfway.
        if gone > 45, !page.onScreen, !sending { missing = nil; page.load() }
        publish()
    }

    /// Keeps the lines you already see as they are, so only what's new moves.
    private static func match(_ old: [ChatLine], _ rows: some Collection<Row>) -> [ChatLine] {
        let rows = Array(rows)
        var best = (shift: old.count, hits: 0)
        for shift in -rows.count..<max(old.count, 1) {
            var hits = 0, ok = true
            for (i, r) in rows.enumerated() where old.indices.contains(i + shift) {
                let o = old[i + shift], same = o.text == r.text
                // The last ones may still be growing.
                guard (o.role == .you) == r.mine, same || i + shift >= old.count - 2 && r.text.hasPrefix(o.text.prefix(12)) else { ok = false; break }
                hits += same ? 2 : 1
            }
            if ok, hits > best.hits { best = (shift, hits) }
        }
        return rows.enumerated().map { i, r in
            var line = best.hits > 0 && old.indices.contains(i + best.shift) ? old[i + best.shift] : ChatLine(role: r.mine ? .you : .jarvis, text: r.text)
            line.text = r.text
            line.choices = r.choices
            return line
        }
    }

    // MARK: What's new

    private static func print(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func count() {
        guard lines.contains(where: { $0.role == .jarvis }) else { return }
        // You're looking at it here, or in Muse's own app.
        if watching() || NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.meta.endo" { return seen() }
        // What you've answered, you've read.
        let from = max(lines.lastIndex { $0.id == seenLine } ?? -1, lines.lastIndex { $0.role == .you } ?? -1)
        let new = lines.suffix(from: from + 1).filter { $0.role == .jarvis }.count
        // Without anything to go by, only the newest counts.
        let now = from < 0 ? 1 : new
        if now != fresh { if now > fresh { newest = Date() }; fresh = now }
        tell()
    }

    func seen() {
        if let last = lines.last(where: { $0.role == .jarvis }), last.id != seenLine || seenPrint == nil {
            seenLine = last.id
            seenPrint = Self.print(last.text)
            if !page.testing { UserDefaults.standard.set(seenPrint, forKey: "muse.liveSeen") }
        }
        fresh = 0
        missed = false
        tell()
    }

    private func tell() {
        if missed, let trouble { news?(AgentNotice(agent: .muse, text: trouble.text, count: 1, at: troubleAt, failed: true)); return }
        guard fresh > 0, let last = lines.last(where: { $0.role == .jarvis }) else { news?(nil); return }
        news?(AgentNotice(agent: .muse, text: last.text, count: fresh, at: newest))
    }

    private func publish() {
        var all = lines
        if let pending { all.append(pending) }
        if let trouble { all.append(trouble) }
        let busy = sending || waiting != nil
        show?(all, busy, busy ? (sending ? "Sending…" : ready ? "Muse is on it…" : "Reconnecting to Muse…") : nil)
    }

    // MARK: Talking

    func send(_ text: String) {
        guard !sending else { return }
        sending = true
        Task { if await deliver(text) == .unavailable { fallback?(text) } }
    }

    private enum Delivery { case sent, unavailable, refused, unsure }

    /// Types it into the page and watches for it in the conversation. `sending` is already set.
    private func deliver(_ text: String) async -> Delivery {
        trouble = nil
        pending = ChatLine(role: .you, text: text)
        publish()
        defer { sending = false; pending = nil; publish() }
        // The page may still be opening.
        for _ in 0..<20 where !ready { try? await Task.sleep(for: .milliseconds(500)) }
        guard ready, page.signedIn, !page.onScreen else { return .unavailable }
        let before = total, last = lines.last?.id
        let result = try? await page.web.callAsyncJavaScript(Self.type, arguments: ["text": text], contentWorld: .defaultClient) as? String
        if result == "nobox" { return .unavailable }
        guard result == "sent" else {
            trouble = ChatLine(role: .jarvis, text: "Muse's page didn't take the message, so it wasn't sent. “Show Muse's page” is in the menu above.", failed: true)
            await page.saveLayout()
            return .refused
        }
        waiting = Date()
        asked = last
        steady = 0
        let mine = Self.plain(text)
        var shown = false
        for _ in 0..<40 where !shown {
            shown = total > before && lines.contains { $0.role == .you && Self.plain($0.text) == mine }
            if !shown { try? await Task.sleep(for: .milliseconds(400)) }
        }
        // The page shows a message before it has gone out, and says so under it only after a while.
        if shown {
            if await wentOut(mine) { return .sent }
            // Its connection has died. A fresh page shows only what Muse has, so what's missing there is safe to send again.
            await reopen()
            if await wentOut(mine) { return .sent }
            if ready, !page.onScreen, !lines.contains(where: { $0.role == .you && Self.plain($0.text) == mine }),
               (try? await page.web.callAsyncJavaScript(Self.type, arguments: ["text": text], contentWorld: .defaultClient) as? String) == "sent" {
                try? await Task.sleep(for: .seconds(4))
                if await wentOut(mine) { return .sent }
            }
        }
        waiting = nil
        trouble = ChatLine(role: .jarvis, text: "That may not have reached Muse. Check “Show Muse's page” in the menu above before sending it again.", failed: true)
        await page.saveLayout()
        return .unsure
    }

    /// True once the message has stood in the conversation for a while without "Still sending", or Muse has answered it.
    private func wentOut(_ mine: String) async -> Bool {
        var clean = 0
        for _ in 0..<30 {
            if ready, let i = lines.lastIndex(where: { $0.role == .you && Self.plain($0.text) == mine }) {
                if !stuck, lines[(i + 1)...].contains(where: { $0.role == .jarvis }) { return true }
                clean = stuck ? 0 : clean + 1
                if clean >= 15 { return true }
            } else { clean = 0 }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    private func reopen() async {
        ready = false
        page.load()
        // The old page can still answer for a moment.
        try? await Task.sleep(for: .seconds(4))
        for _ in 0..<30 where !ready { try? await Task.sleep(for: .seconds(1)) }
        try? await Task.sleep(for: .seconds(3))
    }

    // MARK: Automations

    enum Answer { case said(String), notSent(String), unclear(String) }
    private var asking = false

    /// Sends an automation's message and waits for the whole answer. Muse is asked to end with a line saying DONE;
    /// without one, a long silence counts as the end. Only live: an emailed answer can take too long to wait for.
    func ask(_ text: String) async -> Answer {
        while asking { try? await Task.sleep(for: .seconds(2)) }
        asking = true
        defer { asking = false }
        guard page.signedIn else { return .notSent("Muse isn't signed in on this Mac. Open Muse in Armstrong Hub and sign in.") }
        // After the Mac wakes, the page takes a moment. A message of yours on its way goes first.
        for _ in 0..<90 where !ready || sending || page.onScreen { try? await Task.sleep(for: .seconds(1)) }
        guard ready, !sending, !page.onScreen else { return .notSent("Muse's page wasn't ready.") }
        sending = true
        switch await deliver(text) {
        case .sent: break
        case .unavailable, .refused: return .notSent("Muse's page didn't take the message.")
        case .unsure: return .unclear("It may not have reached Muse. Check your chat with Muse.")
        }
        let mine = Self.plain(text), start = Date()
        var said = "", changed = Date()
        while Date().timeIntervalSince(start) < 40 * 60 {
            try? await Task.sleep(for: .seconds(2))
            guard ready, let i = lines.lastIndex(where: { $0.role == .you && Self.plain($0.text) == mine }) else { continue }
            let answer = lines.suffix(from: i + 1).filter { $0.role == .jarvis }
            let now = answer.map(\.text).joined(separator: "\n\n")
            if now != said { said = now; changed = Date() }
            guard !said.isEmpty else { continue }
            if let end = said.range(of: #"(^|\n)\W*DONE\W*$"#, options: .regularExpression) { return .said(String(said[..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)) }
            let quiet = Date().timeIntervalSince(changed)
            if let choices = answer.last?.choices, !choices.isEmpty, quiet > 30 { return .said("Muse needs an answer from you: \(choices.joined(separator: " or ")).\n\n\(said)") }
            if quiet > 10 * 60 { break }
        }
        return said.isEmpty ? .unclear("Muse got the message but hadn't answered after 40 minutes. When it does, it's in your chat with Muse.") : .said(said)
    }
    /// What a message says, for finding it on the page, where an address you typed has become a link.
    private static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: #"\[([^\[\]]*)\]\(https?:[^)\s]*\)"#, with: "$1", options: .regularExpression).filter { !$0.isWhitespace }
    }

    /// Presses one of the buttons Muse put under a message: an answer to pick, or its request for your OK.
    func choose(_ choice: String, under line: ChatLine) {
        guard !sending, ready else { return }
        sending = true
        publish()
        let last = lines.last?.id
        Task {
            defer { sending = false; publish() }
            let pressed = try? await page.web.callAsyncJavaScript(Self.press, arguments: ["text": line.text, "label": choice], contentWorld: .defaultClient) as? Bool
            if pressed == true { waiting = Date(); asked = last; steady = 0; trouble = nil }
            else { trouble = ChatLine(role: .jarvis, text: "“\(choice)” isn't there any more. “Show Muse's page” is in the menu above.", failed: true) }
        }
    }

    func stopWaiting() { waiting = nil; publish() }

    // MARK: On the page

    /// Shared by the scripts: the messages, each with its words and the buttons under them.
    private static let common = """
    const log = document.querySelector('[role=log][aria-label="Chat messages"]') || document.querySelector('[role=log]');
    const box = document.querySelector('textarea[aria-label="Message"], textarea[placeholder="Message"]') || document.querySelector('textarea');
    const words = (e, keep) => {
      if (e.nodeType === 3) return keep ? e.data : e.data.replace(/\\s+/g, ' ');
      if (e.nodeType !== 1 || /^(BUTTON|SVG|STYLE|SCRIPT|VIDEO)$/i.test(e.tagName) || e.classList.contains('sr-only')) return '';
      const k = keep || /whitespace-pre/.test(e.getAttribute('class') || '') || e.tagName === 'PRE';
      const t = [...e.childNodes].map(c => words(c, k)).join('');
      switch (e.tagName) {
        case 'BR': return '\\n';
        case 'STRONG': case 'B': case 'H1': case 'H2': case 'H3': case 'H4': { const b = t.trim() ? '**' + t.trim() + '**' : ''; return /^H/.test(e.tagName) ? '\\n\\n' + b + '\\n\\n' : b; }
        case 'LI': return '\\n• ' + t.trim();
        case 'P': case 'PRE': case 'UL': case 'OL': case 'TABLE': return '\\n\\n' + t.trim() + '\\n\\n';
        case 'TR': return '\\n' + t.trim();
        case 'TD': case 'TH': return t.trim() + '  ';
        case 'A': return /^https?:/.test(e.href) && t.trim() && !/[\\[\\]\\n]/.test(t) && !/[()\\s]/.test(e.href) ? '[' + t.trim() + '](' + e.href + ')' : t;
        case 'DIV': case 'SECTION': return '\\n' + t + '\\n';
        default: return t;
      }
    };
    const tidy = s => s.replace(/[ \\t]+\\n/g, '\\n').replace(/\\n[ \\t]+/g, '\\n').replace(/\\n{3,}/g, '\\n\\n').trim();
    const buttons = e => [...e.querySelectorAll('button')].filter(b => !b.disabled && b.getAttribute('aria-disabled') !== 'true' && b.getAttribute('aria-label') !== 'More options' && b.textContent.trim() && b.textContent.trim().length <= 80 && b.getClientRects().length);
    const cards = [...document.querySelectorAll('[role=dialog], [role=alertdialog]')].filter(d => d.getClientRects().length && !(log && log.contains(d)));
    const messages = () => {
      const all = log ? [...log.children] : [];
      let out = [], drawn = false;
      for (const r of all) {
        const m = r.querySelector('[class~="group/msg"]');
        if (m || r.querySelector('.opacity-100')) {
          drawn = true;
          const mine = !!m && m.classList.contains('ms-auto');
          let text = tidy(words(r)), stuck = false;
          if (mine) { const t = text.replace(/\\n+(still sending|sending|not sent|not delivered|failed to send|couldn.t send)[^\\n]*$/i, ''); stuck = t !== text; text = t; }
          out.push({ e: r, mine, stuck, text, buttons: mine ? [] : buttons(r) });
        } else if (drawn) {
          const s = r.querySelector('.sr-only');
          if (s && s.textContent.trim()) out.push({ e: r, mine: false, text: s.textContent.trim(), buttons: [] });
        }
      }
      for (const d of cards) out.push({ e: d, mine: false, text: tidy(words(d)), buttons: buttons(d) });
      return out.filter(m => m.text || m.buttons.length);
    };
    """
    private static let read = common + """
    const s = document.getElementById('hatch-chat-scroll');
    if (scroll && s) s.scrollTop = s.scrollHeight;
    return JSON.stringify({ ready: !!(log && box), signedOut: false, busy: !!(log && log.querySelector('[aria-busy=true]')), total: log ? log.children.length : 0,
      rows: messages().map(m => ({ mine: m.mine, stuck: !!m.stuck, text: m.text, choices: m.buttons.slice(0, 6).map(b => b.textContent.trim()) })) });
    """
    private static let type = common + """
    if (!box || box.disabled) return 'nobox';
    const pause = ms => new Promise(r => setTimeout(r, ms));
    const put = t => { box.value = t; box.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: t })); };
    box.focus();
    put(text);
    let around = box;
    for (let i = 0; i < 10 && around.parentElement && !around.querySelector('button[aria-label="Attach file"]'); i++) around = around.parentElement;
    let go;
    for (let i = 0; i < 15 && !go; i++) {
      await pause(100);
      go = [...around.querySelectorAll('button')].find(b => /^send\\b/i.test(b.getAttribute('aria-label') || b.textContent.trim()) && !b.disabled && b.getAttribute('aria-disabled') !== 'true');
    }
    if (go) go.click();
    else for (const k of ['keydown', 'keypress', 'keyup']) box.dispatchEvent(new KeyboardEvent(k, { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true }));
    for (let i = 0; i < 30; i++) { if (!box.isConnected || box.value !== text) return 'sent'; await pause(100); }
    // Not left behind for something else to send later.
    put('');
    return 'stuck';
    """
    private static let press = common + """
    const m = messages().reverse().find(m => m.text === text && m.buttons.some(b => b.textContent.trim() === label));
    if (!m) return false;
    m.buttons.find(b => b.textContent.trim() === label).click();
    return true;
    """
}
