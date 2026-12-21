import SwiftUI

struct MessagesCard: View {
    @EnvironmentObject private var messages: MessagesModel
    var body: some View {
        Card(page: .messages) {
            if messages.problem == .denied {
                VStack(alignment: .leading, spacing: 6) {
                    Image(systemName: "lock").font(.system(size: 22, weight: .light))
                    Text("Needs your OK").font(.system(size: 20, weight: .light))
                    Caption("Open to connect Messages")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            } else if let all = messages.conversations, let latest = all.first {
                let unread = all.count { messages.unread($0) > 0 }
                VStack(alignment: .leading, spacing: 10) {
                    Spacer(minLength: 0)
                    HStack(spacing: 10) { ForEach(all.prefix(4)) { Face(conversation: $0, size: 48) } }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unread == 0 ? messages.name(latest) : unread == 1 ? "1 new conversation" : "\(unread) new conversations").font(.system(size: 20, weight: .light)).lineLimit(1)
                        Caption(unread == 0 ? (latest.mine ? "You: " : "") + latest.preview : "Latest from \(messages.name(latest))")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if messages.conversations != nil { Quiet(error: "No conversations on this Mac yet.") }
            else if case .failed(let why)? = messages.problem { Quiet(error: why) }
            else { Quiet(error: nil) }
        }
    }
}

/// Who a conversation is with: their photo, their initials, or a group.
struct Face: View {
    let conversation: Conversation
    var size: CGFloat = 52
    @EnvironmentObject private var messages: MessagesModel

    var body: some View {
        FaceCircle(photo: conversation.group ? nil : messages.photo(conversation.id), name: conversation.group ? nil : messages.person(conversation.id)?.name, group: conversation.group, size: size)
            .overlay(alignment: .topTrailing) {
                if messages.unread(conversation) > 0 {
                    Circle().fill(Glass.accent).stroke(.white, lineWidth: 2).frame(width: size * 0.27, height: size * 0.27)
                        .accessibilityLabel("Unread")
                }
            }
            .help(messages.name(conversation))
    }
}

struct FaceCircle: View {
    var photo: NSImage?
    var name: String?
    var group = false
    let size: CGFloat
    var body: some View {
        ZStack {
            if let photo { Image(nsImage: photo).resizable().scaledToFill() } else {
                LinearGradient(colors: [Color(hex: 0x8FA6B8), Color(hex: 0x566B7C)], startPoint: .top, endPoint: .bottom)
                if let name, !group {
                    Text(name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()).font(.system(size: size * 0.36, weight: .medium))
                } else { Image(systemName: group ? "person.2.fill" : "person.fill").font(.system(size: size * 0.38)) }
            }
        }
        .foregroundStyle(.white)
        .frame(width: size, height: size).clipShape(.circle)
        .accessibilityHidden(true)
    }
}

/// Every conversation as a pane of glass.
struct MessagesPage: View {
    @EnvironmentObject private var messages: MessagesModel
    var body: some View {
        if messages.problem == .denied { ConnectMessages() }
        else if messages.conversations != nil {
            let shown = messages.shown
            if shown.isEmpty { Quiet(error: messages.search.isEmpty ? "No conversations on this Mac yet." : "Nobody and nothing matches “\(messages.search)”.").frame(height: 120).panel() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: Glass.gap, alignment: .top)], spacing: Glass.gap) {
                ForEach(shown) { c in
                    Button { messages.show(c) } label: { tile(c) }.buttonStyle(.plain)
                }
            }
        } else if case .failed(let why)? = messages.problem { Quiet(error: why).frame(height: 120).panel() }
        else { Quiet(error: nil).frame(height: 120).panel() }
    }

    private func tile(_ c: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Face(conversation: c, size: 54)
                Spacer()
                if c.last > 0 { Text(c.at.ago).font(.system(size: 11.5)).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(messages.name(c)).font(.system(size: 16, weight: messages.unread(c) > 0 ? .semibold : .medium)).lineLimit(1)
                Text((c.mine ? "You: " : "") + c.preview).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
            }
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect(cornerRadius: Glass.radius))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
    }
}

struct MessageSearch: View {
    @EnvironmentObject private var messages: MessagesModel
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Find or write to someone", text: $messages.search).textFieldStyle(.plain)
            if !messages.search.isEmpty {
                Button { messages.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("Clear")
            }
        }
        .font(.system(size: 14)).padding(.horizontal, 16).frame(width: 270, height: 42)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}

private struct ConnectMessages: View {
    @EnvironmentObject private var messages: MessagesModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "message.fill").font(.system(size: 34)).foregroundStyle(Glass.accent)
            Text("Connect Messages").font(.system(size: 26, weight: .light))
            Text("macOS keeps your texts behind Full Disk Access. Turn on Armstrong Hub there, then reopen the app. If it isn't in the list, add it with the + button from the Applications folder in your home folder. Your messages stay on this Mac.")
                .font(.system(size: 14)).foregroundStyle(.secondary).lineSpacing(3).frame(maxWidth: 520, alignment: .leading)
            HStack(spacing: 10) {
                Button("Open Full Disk Access") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) }
                    .buttonStyle(.glassProminent).tint(Glass.accent)
                Button("Check again") { Task { await messages.refresh(force: true) } }.buttonStyle(.glass)
            }
            .controlSize(.large).padding(.top, 4)
        }
        .panel(28)
    }
}

// MARK: One conversation

struct ThreadPage: View {
    let conversation: Conversation
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var messages: MessagesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 16) {
                RoundButton(symbol: "chevron.left", label: "Back (Esc)", size: 42) { desk.back() }
                Face(conversation: conversation, size: 42)
                Text(messages.name(conversation)).font(.system(size: 34, weight: .light)).lineLimit(1)
                Spacer()
            }
            ScrollView {
                VStack(spacing: 3) {
                    if messages.hasEarlier { Button("Show earlier messages") { messages.earlier() }.buttonStyle(.glass).padding(.bottom, 12) }
                    if let all = messages.bubbles {
                        let lastMine = all.last?.mine == true ? all.last?.id : nil
                        ForEach(Array(all.enumerated()), id: \.element.id) { i, b in
                            let before = i > 0 ? all[i - 1] : nil
                            let gap = before.map { b.at.timeIntervalSince($0.at) > 3600 } ?? true
                            if gap { Text(when(b.at)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).padding(.top, 18).padding(.bottom, 8) }
                            BubbleView(bubble: b, sender: conversation.group && !b.mine && (gap || before?.sender != b.sender || before?.mine == true) ? b.sender : nil,
                                       note: b.failed ? "Not delivered" : b.id == lastMine ? (b.read ? "Read" : b.delivered ? "Delivered" : nil) : nil)
                                .padding(.top, before?.mine == b.mine && before?.sender == b.sender ? 0 : 7)
                        }
                        ForEach(messages.outgoing.filter { $0.conversation == conversation.id }) { o in pending(o) }
                    } else { ProgressView().controlSize(.small).padding(40).accessibilityLabel("Loading…") }
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .scrollIndicators(.never)
            .clipShape(.rect(cornerRadius: Glass.radius))
            .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        }
        .frame(maxWidth: 900)
        .padding(.horizontal, Glass.gutter).padding(.top, 52).padding(.bottom, DashboardView.dock)
        .frame(maxWidth: .infinity)
    }

    private func pending(_ o: Outgoing) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(o.text).foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 9)
                .background(Glass.accent.opacity(o.error == nil ? 0.6 : 0.35), in: .rect(cornerRadius: 19))
            if let error = o.error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(Glass.bad).multilineTextAlignment(.trailing)
                Button("Try again") { messages.retry(o) }.buttonStyle(.glass).controlSize(.small)
            } else { Text("Sending…").font(.system(size: 11)).foregroundStyle(.secondary) }
        }
        .font(.system(size: 14)).frame(maxWidth: .infinity, alignment: .trailing).padding(.leading, 120).padding(.top, 4)
    }

    private func when(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened), c = Calendar.current
        if c.isDateInToday(d) { return time }
        if c.isDateInYesterday(d) { return "Yesterday, \(time)" }
        if d.timeIntervalSinceNow > -6 * 86400 { return "\(d.formatted(.dateTime.weekday(.wide))), \(time)" }
        return "\(d.formatted(.dateTime.month().day().year())), \(time)"
    }
}

private struct BubbleView: View {
    let bubble: Bubble
    let sender: String?
    let note: String?
    @EnvironmentObject private var messages: MessagesModel

    var body: some View {
        let side: HorizontalAlignment = bubble.mine ? .trailing : .leading
        VStack(alignment: side, spacing: 4) {
            if let sender { Text(messages.person(sender)?.name ?? People.pretty(sender)).font(.system(size: 11.5, weight: .medium)).foregroundStyle(.secondary).padding(.leading, 14) }
            VStack(alignment: side, spacing: 4) {
                ForEach(bubble.files) { FileView(file: $0) }
                if !bubble.text.isEmpty {
                    Text(Self.linked(bubble.text, mine: bubble.mine)).lineSpacing(2).textSelection(.enabled)
                        .foregroundStyle(bubble.mine ? .white : .primary).tint(bubble.mine ? .white : Glass.accent)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(bubble.mine ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(Color.gray.opacity(0.24)), in: .rect(cornerRadius: 19))
                }
            }
            .overlay(alignment: bubble.mine ? .topLeading : .topTrailing) {
                if !bubble.reactions.isEmpty {
                    Text(bubble.reactions.joined()).font(.system(size: 13)).padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.background, in: .capsule).shadow(color: .black.opacity(0.15), radius: 3, y: 1)
                        .offset(x: bubble.mine ? -16 : 16, y: -13)
                }
            }
            .padding(.top, bubble.reactions.isEmpty ? 0 : 13)
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(bubble.failed ? Glass.bad : .secondary).padding(.horizontal, 6) }
        }
        .font(.system(size: 14))
        .frame(maxWidth: .infinity, alignment: bubble.mine ? .trailing : .leading)
        .padding(bubble.mine ? .leading : .trailing, 120)
        .help(bubble.at.formatted(date: .abbreviated, time: .shortened))
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static func linked(_ text: String, mine: Bool) -> AttributedString {
        var out = AttributedString(text)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, ["http", "https"].contains(url.scheme), let r = Range(match.range, in: text), let range = Range(r, in: out) else { continue }
            out[range].link = url
            out[range].underlineStyle = .single
        }
        return out
    }
}

private struct FileView: View {
    let file: Bubble.File
    @State private var image: NSImage?
    @State private var missing = false

    var body: some View {
        Button {
            // Pictures open in Preview; anything else is only shown in Finder, never run.
            if file.image { NSWorkspace.shared.open(file.url) } else { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
        } label: {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 300, maxHeight: 300).clipShape(.rect(cornerRadius: 19))
            } else {
                Label(missing ? "\(file.name) isn't on this Mac" : file.name, systemImage: file.image ? "photo" : "doc").lineLimit(1)
                    .padding(.horizontal, 14).padding(.vertical, 11).background(Color.gray.opacity(0.24), in: .rect(cornerRadius: 19))
            }
        }
        .buttonStyle(.plain).disabled(missing).accessibilityLabel(file.name)
        .task(id: file.id) {
            let url = file.url, picture = file.image
            let found = await Task.detached { () -> (CGImage?, Bool) in
                guard FileManager.default.fileExists(atPath: url.path) else { return (nil, true) }
                guard picture, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return (nil, false) }
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 600] as CFDictionary
                return (CGImageSourceCreateThumbnailAtIndex(source, 0, options), false)
            }.value
            missing = found.1
            image = found.0.map { NSImage(cgImage: $0, size: NSSize(width: $0.width / 2, height: $0.height / 2)) }
        }
    }
}

/// Takes the chat bar's place in a conversation, so what you type goes to that person and nobody else.
struct MessageBar: View {
    let conversation: Conversation
    @EnvironmentObject private var messages: MessagesModel
    @FocusState private var typing: Bool

    var body: some View {
        let draft = Binding(get: { messages.drafts[conversation.id] ?? "" }, set: { messages.drafts[conversation.id] = $0 })
        let ready = !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(spacing: 12) {
            Face(conversation: conversation, size: 30)
            TextField("Message \(messages.name(conversation))", text: draft, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 15)).lineLimit(1...6).focused($typing)
                .onSubmit { messages.send(); typing = true }
            Button { messages.send() } label: {
                Image(systemName: "arrow.up").font(.system(size: 14, weight: .bold)).foregroundStyle(ready ? .white : .secondary)
                    .frame(width: 36, height: 36)
                    .background(Circle().fill(ready ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.08)))).contentShape(.circle)
            }
            .buttonStyle(.plain).disabled(!ready).accessibilityLabel("Send to \(messages.name(conversation))")
        }
        .padding(.leading, 14).padding(.trailing, 9).padding(.vertical, 9)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 27))
        .shadow(color: .black.opacity(0.1), radius: 18, y: 8)
        .frame(maxWidth: 740)
        .onAppear { typing = true }
    }
}
