import SwiftUI

/// Jarvis on the iPhone: it grows out of the Dynamic Island. The panel wraps around the island
/// and everything in it sits below the island's line, so a Live Activity there never covers it.
/// Listening, it's just the orb and what you said; the app stays usable underneath. With a card
/// to show, it drops further and holds the wall's card, drawn at the wall's proportions and
/// scaled to the phone, over a dimmed app. Jarvis's words are spoken, not shown, unless the
/// volume is down: then the reply appears whole once it's finished. A tap on it ends it.
struct JarvisIsland: View {
    let jarvis: PhoneJarvis
    /// The panel's frame on screen, for the window's hit testing.
    let onPanel: (CGRect) -> Void

    private var agent: VoiceAgent { jarvis.agent }

    @State private var open = false
    @State private var cardHeight: CGFloat = 0
    @State private var replyHeight: CGFloat = 0

    /// The Dynamic Island's size and place (iPhone 14 Pro and later). A Live Activity widens it
    /// but keeps its height.
    private static let island = CGSize(width: 126, height: 37)
    private static let islandTop: CGFloat = 11
    private static let corner: CGFloat = 44

    /// Shown only when the phone can't be heard.
    private var showsReply: Bool { jarvis.quiet && agent.replyDone && !agent.reply.isEmpty }

    var body: some View {
        GeometryReader { geo in
            // Phones with the Dynamic Island have a taller top inset than notched ones.
            let hasIsland = geo.safeAreaInsets.top >= 51
            let full = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing,
                              height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
            let width = min(full.width - 16, 460)
            let showCard = open && agent.hasCard
            let shape = RoundedRectangle(cornerRadius: open ? Self.corner : Self.island.height / 2, style: .continuous)

            ZStack(alignment: .top) {
                if showCard {
                    Color.black.opacity(0.45)
                        .contentShape(.rect)
                        .onTapGesture { agent.end() }
                        .transition(.opacity)
                }

                panel(width: width, maxStage: full.height * 0.6, below: hasIsland ? Self.island.height + 6 : 0)
                    .frame(width: open ? width : Self.island.width, height: open ? nil : Self.island.height, alignment: .top)
                    .background(.black, in: shape)
                    .clipShape(shape)
                    .shadow(color: .black.opacity(open ? 0.35 : 0), radius: 24, y: 10)
                    .contentShape(shape)
                    .onTapGesture { agent.end() }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onPanel($0) }
                    .padding(.top, hasIsland ? Self.islandTop : 8)
                    // On phones without the island there's nothing to hide in, so the pill fades.
                    .opacity(open || hasIsland ? 1 : 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
        }
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.impact(weight: .light), trigger: open) { _, now in now }
        .animation(.spring(duration: 0.5, bounce: 0.18), value: agent.hasCard)
        .animation(.spring(duration: 0.45, bounce: 0.12), value: cardHeight)
        .animation(.spring(duration: 0.45, bounce: 0.15), value: showsReply)
        .animation(.easeOut(duration: 0.25), value: agent.notice)
        .onChange(of: agent.presented, initial: true) { _, up in
            // A beat later, so the window is on screen before the panel grows out of the island.
            DispatchQueue.main.async {
                withAnimation(up ? .spring(duration: 0.55, bounce: 0.3) : .spring(duration: 0.4, bounce: 0.08)) { open = up }
            }
        }
    }

    /// Laid out at full width from the start, so nothing reflows as it grows; the island's
    /// shape crops it on the way out and in. `below`: the island's band at the top, kept empty.
    private func panel(width: CGFloat, maxStage: CGFloat, below: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Orb(phase: agent.phase, levels: agent.levels)
                    .frame(width: 40, height: 40)
                IslandStatus(agent: agent)
            }
            if let notice = agent.notice {
                Label(notice, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            if showsReply {
                ScrollView {
                    Text(agent.reply)
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { replyHeight = $0 }
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(max(replyHeight, 1), agent.hasCard ? 120 : 260))
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if agent.hasCard {
                stage(width: width - 32)
                    .frame(height: min(max(cardHeight, 1), maxStage))
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12 + below)
        .padding(.bottom, 14)
        .frame(width: width, alignment: .topLeading)
        .opacity(open ? 1 : 0)
        .scaleEffect(open ? 1 : 0.55, anchor: .top)
        .blur(radius: open ? 0 : 6)
    }

    /// Centered when it fits; scrolls when a card runs long (a busy day).
    private func stage(width: CGFloat) -> some View {
        ScrollView {
            ZStack(alignment: .topLeading) {
                if let view = agent.view {
                    ScaledCard(width: width) { card(view) }
                        .id(view.kind)
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)),
                            removal: .opacity
                        ))
                } else if let hint = agent.hint {
                    ScaledCard(width: width) { PlaceholderCard(kind: hint) }
                        .id("hint-\(hint.rawValue)")
                        .transition(.opacity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder private func card(_ view: VoiceView) -> some View {
        switch view {
        case .lights(let lights, let changed): LightsCard(lights: lights, changed: changed)
        case .movie(let movie, let stage): MovieCard(movie: movie, stage: stage)
        case .finance(let data): FinanceCard(data: data).id(agent.viewToken)
        case .calendar(let data): CalendarCard(data: data)
        case .habits(let data): HabitsCard(data: data)
        case .weather(let data): WeatherCard(data: data)
        case .fitness(let data): FitnessCard(data: data)
        case .pi(let pi, let changed, let action): PiCard(pi: pi, changed: changed, action: action)
        case .alarm(let data): AlarmCard(data: data)
        case .todos(let items, let changed): TodosCard(items: items, changed: changed)
        case .appChange(let data): AppChangeCard(data: data)
        }
    }
}

/// A wall card drawn at a narrow wall's width and scaled down to the phone's, so it keeps its
/// look and proportions instead of reflowing into something cramped.
private struct ScaledCard<Content: View>: View {
    static var designWidth: CGFloat { 540 }

    let width: CGFloat
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        let scale = width / Self.designWidth
        content
            .frame(width: Self.designWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .scaleEffect(scale, anchor: .topLeading)
            .frame(width: width, height: height * scale, alignment: .topLeading)
    }
}

/// Beside the orb: what you said (one line), or what Jarvis is doing. Its reply is spoken.
private struct IslandStatus: View {
    let agent: VoiceAgent

    var body: some View {
        Text(line)
            .font(agent.heard.isEmpty ? .headline : .subheadline)
            .foregroundStyle(agent.heard.isEmpty ? .white : .secondary)
            .lineLimit(1)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.opacity)
            .animation(.easeOut(duration: 0.25), value: line)
    }

    private var line: String {
        if !agent.heard.isEmpty { return agent.heard }
        switch agent.phase {
        case .idle, .speaking: return ""
        case .connecting: return "Hey"
        case .listening: return "Listening…"
        case .thinking: return "One sec…"
        }
    }
}
