import SwiftUI

// MARK: Reflection card

/// The Spanish card on the Reflection tab: what's waiting today, the streak, and the way in.
struct SpanishSection: View {
    var store: SpanishStore
    var onStart: () -> Void
    var onAdd: () -> Void

    var body: some View {
        BrickCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    BrickCaps(text: "Spanish").foregroundStyle(HubDesign.secondary)
                    Spacer()
                    if store.streak > 0 {
                        Label("\(store.streak) day\(store.streak == 1 ? "" : "s")", systemImage: "flame")
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(HubDesign.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(headline)
                        .font(.title2.weight(.regular))
                        .foregroundStyle(HubDesign.ink)
                        .contentTransition(.numericText())
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(HubDesign.secondary)
                }
                HStack(spacing: 12) {
                    Button(action: onStart) {
                        Label(store.todayCount > 0 ? "Start" : "Done for today", systemImage: store.todayCount > 0 ? "play.fill" : "checkmark")
                            .font(.headline)
                            .foregroundStyle(HubDesign.ink)
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .glassGlare(.regular.tint(HubDesign.action.opacity(store.todayCount > 0 ? 0.55 : 0.15)), in: .capsule)
                            .contentShape(.capsule)
                    }
                    .buttonStyle(.plain)
                    .disabled(store.todayCount == 0)
                    Button(action: onAdd) {
                        Image(systemName: "plus")
                            .font(.headline)
                            .foregroundStyle(HubDesign.ink)
                            .frame(width: 52, height: 52)
                            .glassGlare(.regular, in: .circle)
                            .contentShape(.circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add a Spanish sentence")
                }
            }
        }
        .onAppear { store.refresh() }
    }

    private var headline: String {
        switch store.todayCount {
        case 0: return store.reviewedToday > 0 ? "¡Listo! All caught up" : "Nothing due"
        case 1: return "1 card today"
        default: return "\(store.todayCount) cards today"
        }
    }

    private var detail: String {
        var parts: [String] = []
        if store.dueCount > 0 { parts.append("\(store.dueCount) to review") }
        if store.newLeftToday > 0 { parts.append("\(store.newLeftToday) new") }
        parts.append("\(store.learned) learned")
        return parts.joined(separator: " · ")
    }
}

// MARK: Review

/// A study session: hear and read the card, say it, turn it over, grade it.
struct SpanishReviewPage: View {
    var store: SpanishStore
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable { case front, listening, heard, back }

    @State private var phase: Phase = .front
    @State private var listener = SpanishListener()
    @State private var match: SpanishMatch.Result?
    @State private var problem: String?
    @State private var showingSettings = false
    @State private var startCount = 0

    var body: some View {
        Group {
            if let card = store.current {
                session(card)
                    .id(card.id + "\(card.reps)")
            } else {
                finished
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .hubPageStyle()
        .navigationTitle(store.current == nil ? "" : "\(store.queue.count) left")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if store.current != nil {
                        Button("Skip for now", systemImage: "forward") { resetCard(); store.skip() }
                        Button("Never show this card", systemImage: "eye.slash", role: .destructive) { resetCard(); store.suspendCurrent() }
                    }
                    Button("Settings", systemImage: "slider.horizontal.3") { showingSettings = true }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                        .contentShape(.rect)
                }
                .accessibilityLabel("More")
            }
        }
        .sheet(isPresented: $showingSettings) { SpanishSettingsSheet(store: store) }
        .onAppear {
            store.startSession()
            startCount = store.queue.count
            speakPrompt()
        }
        .onDisappear {
            listener.stop()
            store.endSession()
        }
    }

    // MARK: Card

    private func session(_ card: SpanishCard) -> some View {
        VStack(spacing: 0) {
            ProgressView(value: Double(max(startCount - store.queue.count, 0)), total: Double(max(startCount, 1)))
                .tint(HubDesign.action)
                .padding(.horizontal, HubLayout.gutter)
                .padding(.top, 8)

            ScrollView {
                VStack(spacing: HubLayout.sectionGap) {
                    cardFace(card)
                    if phase == .listening || phase == .heard { speakingPanel(card) }
                    if let problem {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(HubDesign.warning)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.horizontal, HubLayout.gutter)
                .padding(.vertical, HubLayout.sectionGap)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .vertical)

            controls(card)
                .padding(.horizontal, HubLayout.gutter)
                .padding(.bottom, 12)
        }
        .onChange(of: listener.heard) { _, heard in
            guard phase == .listening else { return }
            let result = SpanishMatch.compare(expected: card.es, heard: heard)
            match = result
            // Said all of it: no need to tap Done.
            if result.allMatched { finishListening(card) }
        }
    }

    private func cardFace(_ card: SpanishCard) -> some View {
        let showSpanish = !store.englishFirst || phase == .back
        let showEnglish = store.englishFirst || phase == .back
        return BrickCard {
            VStack(alignment: .leading, spacing: 20) {
                if card.state == .new {
                    BrickCaps(text: card.source == "mine" ? "New · yours" : "New").foregroundStyle(HubDesign.action)
                }
                if showSpanish {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        spanishText(card)
                            .font(.title.weight(.regular))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                        audioButtons(card.es)
                    }
                }
                if showSpanish && showEnglish { Divider() }
                if showEnglish {
                    Text(card.en)
                        .font(store.englishFirst && phase != .back ? .title.weight(.regular) : .title3)
                        .foregroundStyle(store.englishFirst && phase != .back ? HubDesign.ink : HubDesign.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if phase == .back, let note = card.note {
                    Text(note).font(.footnote).foregroundStyle(HubDesign.secondary)
                }
            }
        }
    }

    /// The Spanish, each word green or struck-through once you've said it.
    @ViewBuilder
    private func spanishText(_ card: SpanishCard) -> some View {
        if let match, phase != .front {
            match.words.reduce(Text("")) { text, word in
                let piece = Text(word.text + " ")
                return text + (word.matched ? piece.foregroundStyle(HubDesign.positive) : piece.foregroundStyle(HubDesign.danger).strikethrough())
            }
        } else {
            Text(card.es).foregroundStyle(HubDesign.ink)
        }
    }

    private func audioButtons(_ text: String) -> some View {
        VStack(spacing: 4) {
            Button { SpanishVoice.shared.speak(text) } label: {
                Image(systemName: "speaker.wave.2")
                    .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Play")
            Button { SpanishVoice.shared.speak(text, slow: true) } label: {
                Image(systemName: "tortoise")
                    .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                    .contentShape(.rect)
            }
            .accessibilityLabel("Play slowly")
        }
        .font(.title3)
        .foregroundStyle(HubDesign.action)
        .buttonStyle(.plain)
    }

    private func speakingPanel(_ card: SpanishCard) -> some View {
        VStack(spacing: 12) {
            if phase == .listening {
                Circle()
                    .fill(HubDesign.action.opacity(0.25))
                    .frame(width: 64, height: 64)
                    .scaleEffect(1 + CGFloat(listener.level) * 0.6)
                    .overlay { Image(systemName: "mic.fill").font(.title2).foregroundStyle(HubDesign.action) }
                    .animation(.easeOut(duration: 0.12), value: listener.level)
                    .accessibilityHidden(true)
                Text(listener.heard.isEmpty ? "Listening…" : listener.heard)
                    .font(.callout)
                    .foregroundStyle(HubDesign.secondary)
                    .multilineTextAlignment(.center)
            } else if let match {
                Text(verdict(match))
                    .font(.headline)
                    .foregroundStyle(match.score >= 0.9 ? HubDesign.positive : HubDesign.ink)
                if !listener.heard.isEmpty {
                    Text("Heard: \u{201C}\(listener.heard)\u{201D}")
                        .font(.footnote)
                        .foregroundStyle(HubDesign.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func verdict(_ m: SpanishMatch.Result) -> String {
        switch m.score {
        case 1: "¡Perfecto!"
        case 0.75...: "Casi: \(Int((m.score * 100).rounded()))% of the words"
        case 0.01...: "\(Int((m.score * 100).rounded()))% of the words. Try again?"
        default: "Didn't catch that. Try again?"
        }
    }

    // MARK: Controls

    @ViewBuilder
    private func controls(_ card: SpanishCard) -> some View {
        switch phase {
        case .front, .heard:
            HStack(spacing: 12) {
                if store.speakFirst || phase == .heard {
                    pill(phase == .heard ? "Try again" : "Say it", icon: "mic", prominent: phase == .front) {
                        Task { await startListening(card) }
                    }
                }
                pill("Show answer", icon: "arrow.turn.down.right", prominent: phase == .heard || !store.speakFirst) {
                    phase = .back
                    if store.englishFirst { SpanishVoice.shared.speak(card.es) }
                }
            }
        case .listening:
            pill("Done", icon: "stop.fill", prominent: true) { finishListening(card) }
        case .back:
            HStack(spacing: 8) {
                ForEach(FSRS.Rating.allCases, id: \.self) { rating in
                    Button { grade(rating) } label: {
                        VStack(spacing: 2) {
                            Text(rating.label).font(.callout.weight(.semibold))
                            Text(store.preview(rating)).font(.caption2).monospacedDigit().foregroundStyle(HubDesign.secondary)
                        }
                        .foregroundStyle(rating == .again ? HubDesign.danger : HubDesign.ink)
                        .frame(maxWidth: .infinity, minHeight: 56)
                        .glassGlare(rating == suggested ? .regular.tint(HubDesign.action.opacity(0.45)) : .regular,
                                    in: RoundedRectangle(cornerRadius: HubLayout.controlRadius, style: .continuous))
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// The grade the speaking check points to, highlighted (still your call).
    private var suggested: FSRS.Rating? {
        guard let match else { return nil }
        return match.score >= 0.99 ? .good : match.score >= 0.6 ? .hard : .again
    }

    private func pill(_ title: String, icon: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .foregroundStyle(HubDesign.ink)
                .frame(maxWidth: .infinity, minHeight: 52)
                .glassGlare(prominent ? .regular.tint(HubDesign.action.opacity(0.55)) : .regular, in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
    }

    // MARK: Actions

    private func startListening(_ card: SpanishCard) async {
        problem = nil
        match = nil
        if let why = await listener.start(expecting: card.es) {
            problem = why
            return
        }
        phase = .listening
    }

    private func finishListening(_ card: SpanishCard) {
        let heard = listener.stop()
        match = SpanishMatch.compare(expected: card.es, heard: heard)
        phase = .heard
    }

    private func grade(_ rating: FSRS.Rating) {
        store.grade(rating, spoken: match.map { _ in listener.heard }, score: match?.score)
        resetCard()
        speakPrompt()
    }

    private func resetCard() {
        listener.stop()
        SpanishVoice.shared.stop()
        phase = .front
        match = nil
        problem = nil
    }

    /// Reads a Spanish-side card aloud as it comes up.
    private func speakPrompt() {
        guard !store.englishFirst, let card = store.current else { return }
        SpanishVoice.shared.speak(card.es)
    }

    // MARK: Finished

    private var finished: some View {
        VStack(spacing: 16) {
            Text("¡Listo!")
                .font(.largeTitle.weight(.light))
            Text("\(store.reviewedToday) reviews today · \(store.streak)-day streak")
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(HubDesign.secondary)
            if SpanishVoice.hasOnlyBasicVoice {
                Text("For a more natural voice, download a Spanish (Mexico) Enhanced voice in Settings › Accessibility › Spoken Content › Voices.")
                    .font(.footnote)
                    .foregroundStyle(HubDesign.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            Button("Back") { dismiss() }
                .font(.headline)
                .padding(.top, 8)
        }
        .padding(HubLayout.gutter)
    }
}

// MARK: Settings

struct SpanishSettingsSheet: View {
    @Bindable var store: SpanishStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper("\(store.newPerDay) new cards a day", value: $store.newPerDay, in: 0...40, step: 5)
                } footer: {
                    Text("Each new card brings about ten reviews over the next month. Ten a day is a steady pace.")
                }
                Section {
                    Toggle("Say each card out loud", isOn: $store.speakFirst)
                    Toggle("Show English first", isOn: $store.englishFirst)
                } footer: {
                    Text("Saying it checks your pronunciation against what the phone hears, on the device. English first practises remembering the Spanish instead of understanding it.")
                }
                Section {
                    LabeledContent("Starter deck left", value: "\(store.deckLeft)")
                    LabeledContent("Learned", value: "\(store.learned)")
                }
            }
            .hubListStyle()
            .navigationTitle("Spanish")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .onDisappear { store.refresh() }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: Adding

/// A sentence of your own: something you heard, read or want to say.
struct SpanishAddSheet: View {
    var store: SpanishStore
    @Environment(\.dismiss) private var dismiss
    @State private var es = ""
    @State private var en = ""
    @FocusState private var focus: Field?

    private enum Field { case es, en }

    var body: some View {
        NavigationStack {
            Form {
                Section("Spanish") {
                    TextField("Me gusta aprender español.", text: $es, axis: .vertical)
                        .focused($focus, equals: .es)
                        .textInputAutocapitalization(.sentences)
                        .environment(\.locale, Locale(identifier: SpanishLocale.id))
                    if !es.isEmpty {
                        Button("Hear it", systemImage: "speaker.wave.2") { SpanishVoice.shared.speak(es) }
                    }
                }
                Section("English") {
                    TextField("I like learning Spanish.", text: $en, axis: .vertical)
                        .focused($focus, equals: .en)
                }
            }
            .hubListStyle()
            .navigationTitle("New sentence")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.add(es: es, en: en)
                        dismiss()
                    }
                    .disabled(es.trimmingCharacters(in: .whitespaces).isEmpty || en.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear { focus = .es }
        }
    }
}
