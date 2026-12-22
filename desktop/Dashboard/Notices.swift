import SwiftUI

/// Something an agent said that you haven't looked at. One per agent, with its newest words, until you open
/// the chat or put it away.
struct AgentNotice: Identifiable, Equatable {
    let agent: DeskModel.Agent
    let text: String
    let count: Int
    let at: Date
    var failed = false
    /// Which one, when it's an agent from the board.
    var from: BoardAgent?
    var id: String { from?.id ?? agent.rawValue }
    var name: String { from?.name ?? agent.name }
    var spot: DeskModel.Spot { .init(id: id, name: name, role: "", own: from == nil ? agent : nil) }

    /// Its words on a few lines, with the bold kept.
    var preview: AttributedString {
        let flat = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return (try? AttributedString(markdown: String(flat.prefix(400)), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(flat)
    }
    var more: String? { count > 1 ? "\(count) new" : nil }
}

/// The notifications in the window's corner. They stay until you deal with them.
struct NoticeStack: View {
    @EnvironmentObject private var desk: DeskModel
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        VStack(spacing: 10) {
            ForEach(desk.notices) { n in
                NoticeCard(notice: n).transition(still ? .opacity : .move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(width: 360)
        .padding(.top, 44).padding(.trailing, 20)
    }
}

/// At home the agent keeps the badge, so the notification only drops in for a moment.
struct NoticeToast: View {
    @EnvironmentObject private var desk: DeskModel
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        ZStack {
            if let n = desk.toast { NoticeCard(notice: n, lines: 2).id(n.id).transition(still ? .opacity : .move(edge: .top).combined(with: .opacity)) }
        }
        .frame(width: 380).padding(.top, 18)
    }
}

private struct NoticeCard: View {
    let notice: AgentNotice
    var lines = 4
    @EnvironmentObject private var desk: DeskModel

    var body: some View {
        Button { desk.read(notice) } label: {
            HStack(alignment: .top, spacing: 14) {
                SpotFace(spot: notice.spot, size: 38)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(notice.name).font(.system(size: 14, weight: .semibold))
                        if let more = notice.more { Text(more).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Glass.accent) }
                        Spacer(minLength: 0)
                        TimelineView(.everyMinute) { _ in Text(notice.at.ago).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                    }
                    .padding(.trailing, 26)
                    Text(notice.preview).font(.system(size: 13.5)).lineSpacing(2).lineLimit(lines).multilineTextAlignment(.leading)
                        .foregroundStyle(notice.failed ? AnyShapeStyle(Glass.bad) : AnyShapeStyle(.primary)).tint(.primary)
                }
            }
            .padding(16).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect(cornerRadius: 24))
            // It floats over cards and photographs, so it needs more body than plain glass.
            .background(.regularMaterial, in: .rect(cornerRadius: 24))
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 24))
        }
        .buttonStyle(.plain).help("Open the chat")
        .accessibilityLabel("\(notice.name) replied: \(String(notice.preview.characters))")
        .overlay(alignment: .topTrailing) {
            Button { desk.dismiss(notice.id) } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(.rect)
            }
            .buttonStyle(.plain).padding(9).accessibilityLabel("Dismiss")
        }
        .shadow(color: .black.opacity(0.16), radius: 20, y: 8)
    }
}

// MARK: In the notch

/// Drops out of the notch when a reply lands and the window isn't in front.
struct NotchPeek: View {
    let notice: AgentNotice
    @ObservedObject var model: NotchModel

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Orb(agent: notice.agent, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.more.map { "\(notice.name), \($0)" } ?? notice.name).font(.system(size: 12.5, weight: .semibold))
                Text(notice.preview).font(.system(size: 12)).foregroundStyle(notice.failed ? NotchStyle.danger : NotchStyle.secondary).tint(NotchStyle.secondary).lineLimit(2).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
            Button { model.endPeek() } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(NotchStyle.secondary).frame(width: 24, height: 24).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14).padding(.top, model.notchSize.height + 6).padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture { model.openAgent?(notice) }
        .help("Open the chat")
    }
}

/// An unread reply in the open notch's list.
struct NoticeRow: View {
    let notice: AgentNotice
    let open: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            Orb(agent: notice.agent, size: 12)
            VStack(alignment: .leading, spacing: 0) {
                Text("\(notice.name) replied").font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(notice.preview).font(.system(size: 10.5)).foregroundStyle(NotchStyle.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
        }
        .contentShape(Rectangle()).onTapGesture(perform: open).help("Open the chat")
    }
}
