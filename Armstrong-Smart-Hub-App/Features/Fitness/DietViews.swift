import Charts
import PhotosUI
import SwiftUI

// MARK: Fitness card

/// Diet on the Fitness page: the header (opens the Diet page) and two buttons that
/// turn the card into what they do, with no sheet in between. How I feel becomes the
/// symptoms to tap; Log a meal offers his kitchen (tap what went in), typing or
/// saying it (a live waveform while he talks, then a small model turns it into foods),
/// or a DoorDash receipt screenshot (read on the phone, then the same model), and
/// every way ends on a list to confirm.
struct DietCard: View {
    @Environment(AppSession.self) private var session
    @State private var store = DietStore.shared
    @State private var sheet: DietSheet?
    @State private var mode: Mode = .idle
    @Namespace private var morph

    // How I feel
    @State private var feelingMealID: String?
    @State private var symptoms: [Symptom: Severity] = [:]

    // Logging a meal
    @State private var listener = MealListener()
    @State private var reading: Task<Void, Never>?
    @State private var saved = 0
    @FocusState private var typing: Bool
    /// Kitchen foods ticked for this meal, by pantry id, in the order tapped.
    @State private var picked: [String] = []
    // A delivery receipt
    @State private var pickingReceipt = false
    @State private var receiptPhotos: [PhotosPickerItem] = []
    /// Whether the meal being read came from a receipt, for the reading title and "Try again".
    @State private var fromReceipt = false
    // An office snack: the scanner, then the new-snack sheet the first time a code is seen.
    @State private var snacks = OfficeSnacks.shared
    @State private var scanningSnack = false
    @State private var scannedCode: String?
    @State private var newSnack: ScannedCode?

    private enum Mode: Equatable {
        case idle, feeling, choosing, kitchen, listening
        case reading
        case confirm(MealRead)
        case failed(String)
    }

    var body: some View {
        BrickCard {
            VStack(alignment: .leading, spacing: 16) {
                NavigationLink(value: FitnessPage.diet) { header }
                    .buttonStyle(.plain)
                // The old step fades out fast and the new one fades in just after, so the two
                // never show on top of each other while the buttons slide to their new places.
                content
                    .transition(.asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.22).delay(0.14)),
                        removal: .opacity.animation(.easeOut(duration: 0.12))))
            }
        }
        .sheet(item: $sheet) { $0.view }
        .fullScreenCover(isPresented: $scanningSnack, onDismiss: scannedSnack) {
            SnackScanner { scannedCode = $0 }
        }
        .sheet(item: $newSnack) { item in
            OfficeSnackSheet(code: item.code) { snack in go(.confirm(snacks.meal(of: snack))) }
        }
        .photosPicker(isPresented: $pickingReceipt, selection: $receiptPhotos, maxSelectionCount: 3, matching: .images)
        .onChange(of: receiptPhotos) { _, items in
            guard !items.isEmpty else { return }
            receiptPhotos = []
            readReceipt(items)
        }
        // A notification's "Something else…": ask about its meal right here.
        .onChange(of: store.askAbout, initial: true) { _, id in
            guard let id else { return }
            openFeeling(mealID: id)
            store.askAbout = nil
        }
        .onDisappear { if mode == .listening { cancel() } }
        .sensoryFeedback(.success, trigger: saved)
        .sensoryFeedback(.selection, trigger: symptoms)
        .sensoryFeedback(.selection, trigger: picked)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("🥗").font(.system(size: 26))
            VStack(alignment: .leading, spacing: 2) {
                Text("Diet").font(.system(size: 22, weight: .regular)).foregroundStyle(BrickLook.ink)
                Text(DietPage.planLine(store)).font(.subheadline).foregroundStyle(BrickLook.soft)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 14, weight: .medium)).foregroundStyle(BrickLook.soft)
        }
        .contentShape(.rect)
        .accessibilityHint("Opens the diet log")
    }

    @ViewBuilder private var content: some View {
        switch mode {
        case .idle: idle
        case .feeling: feeling
        case .choosing: choosing
        case .kitchen: kitchen
        case .listening: listening
        case .reading: readingView
        case let .confirm(read): confirm(read)
        case let .failed(message): failed(message)
        }
    }

    private func go(_ next: Mode) {
        withAnimation(.spring(response: 0.52, dampingFraction: 0.9)) { mode = next }
    }

    // MARK: Idle

    private var idle: some View {
        HStack(spacing: 10) {
            DietCardButton(title: "Log a meal", symbol: "fork.knife", primary: true) { go(.choosing) }
                .matchedGeometryEffect(id: "primary", in: morph)
            DietCardButton(title: "How I feel", symbol: "heart.text.square", primary: false) {
                openFeeling(mealID: store.awaitingCheck()?.id)
            }
            .matchedGeometryEffect(id: "secondary", in: morph)
        }
    }

    /// A small title for each step, with a way back.
    private func stepTitle(_ title: String, subtitle: String? = nil, close: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title3.weight(.semibold)).foregroundStyle(BrickLook.ink)
                if let subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(BrickLook.soft).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button(action: close) {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(BrickLook.soft)
                    .frame(width: 32, height: 32)
                    .glassGlare(.regular.interactive(), in: .circle)
                    .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel")
        }
        .transition(.opacity)
    }

    // MARK: How I feel

    private func openFeeling(mealID: String?) {
        feelingMealID = mealID
        symptoms = mealID.flatMap { store.check(for: $0)?.symptoms } ?? [:]
        go(.feeling)
    }

    private var feeling: some View {
        let meal = store.meal(feelingMealID)
        return VStack(alignment: .leading, spacing: 14) {
            stepTitle(meal.map { "How do you feel after \($0.slot.title.lowercased())?" } ?? "How do you feel?",
                      subtitle: meal.map { "\($0.summary) · \($0.at.formatted(date: .omitted, time: .shortened))" } ?? "Tap again for worse") {
                go(.idle)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(Symptom.allCases) { symptom in
                    SymptomTile(symptom: symptom, severity: symptoms[symptom]) {
                        withAnimation(HubMotion.standard) { symptoms[symptom] = symptoms[symptom].map { $0.next } ?? .mild }
                    }
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            DietCardButton(title: symptoms.isEmpty ? "Feeling fine" : "Save \(symptoms.count) \(symptoms.count == 1 ? "symptom" : "symptoms")",
                           symbol: symptoms.isEmpty ? "face.smiling" : "checkmark", primary: true,
                           tint: symptoms.isEmpty ? Fit.positive : Fit.action) { saveFeeling() }
                .matchedGeometryEffect(id: "secondary", in: morph)
        }
    }

    private func saveFeeling() {
        let existing = feelingMealID.flatMap { store.check(for: $0) }
        store.save(GutCheck(id: existing?.id ?? LocalDB.uuid(), at: existing?.at ?? .now, mealID: feelingMealID,
                            symptoms: symptoms, note: existing?.note))
        saved += 1
        go(.idle)
    }

    // MARK: Log a meal

    /// Log a meal morphs into the ways to give it: from the kitchen (when there's
    /// anything in it), or typed or said.
    private var choosing: some View {
        let hasKitchen = !store.pantry.isEmpty
        return VStack(alignment: .leading, spacing: 12) {
            stepTitle("Log a meal", subtitle: hasKitchen ? "Pick from your kitchen, type or say it, scan an office snack, or add a receipt" : "Type or say it, scan an office snack, or add a receipt") { go(.idle) }
            if hasKitchen {
                DietCardButton(title: "From my kitchen", symbol: "refrigerator", primary: true) {
                    picked = []
                    go(.kitchen)
                }
            }
            HStack(spacing: 10) {
                DietCardButton(title: "Type", symbol: "keyboard", primary: false) { startTyping() }
                    .matchedGeometryEffect(id: "primary", in: morph)
                DietCardButton(title: "Record", symbol: "mic.fill", primary: !hasKitchen) { startListening() }
                    .matchedGeometryEffect(id: "secondary", in: morph)
            }
            HStack(spacing: 10) {
                DietCardButton(title: "Office", symbol: "qrcode.viewfinder", primary: false) { scanningSnack = true }
                DietCardButton(title: "Receipt", symbol: "doc.text.viewfinder", primary: false) { pickingReceipt = true }
            }
        }
    }

    // MARK: Office snack

    /// A known snack goes straight to confirm; a new code asks what it is first.
    private func scannedSnack() {
        guard let code = scannedCode else { return }
        scannedCode = nil
        if let snack = snacks.find(code) {
            go(.confirm(snacks.meal(of: snack)))
        } else {
            newSnack = ScannedCode(code: code)
        }
    }

    // MARK: From a receipt

    /// Reads the order screenshots on the phone (the same text recognition as grocery
    /// receipts), then the model picks out the dishes, what's in them and when it came.
    private func readReceipt(_ items: [PhotosPickerItem]) {
        fromReceipt = true
        go(.reading)
        reading = Task {
            var rows: [String] = []
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data),
                      let cg = image.cgImage else { continue }
                let orientation = CGImagePropertyOrientation(image.imageOrientation)
                rows += await Task.detached(priority: .userInitiated) { ReceiptReader.rows(in: cg, orientation: orientation) }.value
            }
            if Task.isCancelled { return }
            do {
                let read = try await DietMealReader.read(receipt: rows, api: session.api)
                if !Task.isCancelled { go(.confirm(read)) }
            } catch {
                if !Task.isCancelled { go(.failed(error.localizedDescription)) }
            }
        }
    }

    // MARK: From the kitchen

    /// What's in his kitchen as chips: tap what went into the meal.
    private var kitchen: some View {
        let items = store.pantry.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return VStack(alignment: .leading, spacing: 14) {
            stepTitle("What went in?", subtitle: picked.isEmpty ? "Tap what you used" : "\(picked.count) picked") { go(.idle) }
            FlowLayout(spacing: 8) {
                ForEach(items) { item in
                    KitchenChip(name: item.name, level: item.foodID.flatMap(store.food)?.level ?? .unknown,
                                on: picked.contains(item.id)) {
                        withAnimation(HubMotion.standard) {
                            if let i = picked.firstIndex(of: item.id) { picked.remove(at: i) } else { picked.append(item.id) }
                        }
                    }
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            HStack(spacing: 10) {
                DietCardButton(title: "Type instead", symbol: "keyboard", primary: false) { startTyping() }
                    .matchedGeometryEffect(id: "primary", in: morph)
                DietCardButton(title: "Next", symbol: "arrow.right", primary: true) { confirmKitchen(items) }
                    .matchedGeometryEffect(id: "secondary", in: morph)
                    .disabled(picked.isEmpty)
            }
        }
    }

    private func confirmKitchen(_ items: [PantryItem]) {
        var seen = Set<String>()
        let names = picked.compactMap { id in items.first { $0.id == id }?.name }
            .filter { seen.insert($0.lowercased()).inserted }
        guard !names.isEmpty else { return }
        go(.confirm(MealRead(slot: .of(.now), at: .now, names: names)))
    }

    private func startTyping() {
        listener.stop()
        listener.text = ""
        go(.listening)
        typing = true
    }

    // MARK: Speak

    private func startListening() {
        fromReceipt = false
        go(.listening)
        Task {
            if let problem = await listener.start() { go(.failed(problem)) }
        }
    }

    private var listening: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepTitle("What did you have?", subtitle: listener.listening ? "Listening… tap the text to type instead" : (typing ? "Type what you had" : "Starting the mic…")) { cancel() }
            if listener.listening {
                MealWaveform(level: listener.level)
                    .frame(height: 96)
                    .frame(maxWidth: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
            // What's heard lands here as text, and tapping it stops the mic so it can be edited or typed.
            TextField("Chicken, rice and some spinach for lunch", text: $listener.text, axis: .vertical)
                .font(.body).foregroundStyle(BrickLook.ink)
                .focused($typing)
                .submitLabel(.done)
                .onSubmit { if !listener.text.trimmingCharacters(in: .whitespaces).isEmpty { finishListening() } }
                .lineLimit(1...5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: typing) { _, on in if on, listener.listening { listener.stop() } }
            DietCardButton(title: "Done", symbol: listener.listening ? "stop.fill" : "checkmark", primary: true, tint: Fit.positive) { finishListening() }
                .matchedGeometryEffect(id: "primary", in: morph)
                .disabled(!listener.listening && listener.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func finishListening() {
        let said = listener.stop()
        typing = false
        guard !said.isEmpty else { go(.failed("Didn't catch anything. Try again a little closer to the phone.")); return }
        fromReceipt = false
        go(.reading)
        reading = Task {
            do {
                let read = try await DietMealReader.read(said: said, api: session.api)
                if !Task.isCancelled { go(.confirm(read)) }
            } catch {
                if !Task.isCancelled { go(.failed(error.localizedDescription)) }
            }
        }
    }

    private func cancel() {
        listener.stop()
        reading?.cancel()
        reading = nil
        guard typing else { go(.idle); return }
        // Let the keyboard start sliding away first, then fold the card, so the two
        // don't fight each other and jump.
        typing = false
        Task {
            try? await Task.sleep(for: .milliseconds(180))
            go(.idle)
        }
    }

    private var readingView: some View {
        VStack(alignment: .leading, spacing: 14) {
            stepTitle(fromReceipt ? "Reading the receipt…" : "Reading what you said…") { cancel() }
            MealWaveform(level: 0.15).frame(height: 56)
        }
    }

    // MARK: Confirm

    private func confirm(_ read: MealRead) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Menu {
                        ForEach(MealSlot.allCases) { slot in
                            Button(slot.title, systemImage: slot.symbol) {
                                var changed = read
                                changed.slot = slot
                                go(.confirm(changed))
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(read.slot.title).font(.title3.weight(.semibold)).foregroundStyle(BrickLook.ink)
                            Image(systemName: "chevron.down").font(.caption.weight(.bold)).foregroundStyle(Fit.action)
                        }
                    }
                    // Any day, not just now: the time it was eaten, back as far as he likes.
                    DatePicker("Eaten at", selection: Binding(get: { read.at }, set: { date in
                        var changed = read
                        // A meal the clock picked follows the new time; one he or the reading named stays.
                        if read.slot == .of(read.at), read.slot != .snack { changed.slot = .of(date) }
                        changed.at = date
                        mode = .confirm(changed)
                    }), in: ...Date.now.addingTimeInterval(3600), displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .datePickerStyle(.compact)
                    .accessibilityLabel("When you ate it")
                }
                Spacer(minLength: 4)
                Button { cancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(BrickLook.soft)
                        .frame(width: 32, height: 32)
                        .glassGlare(.regular.interactive(), in: .circle)
                        .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Discard")
            }
            VStack(spacing: 0) {
                ForEach(Array(read.names.enumerated()), id: \.element) { index, name in
                    foodRow(name, read: read)
                    if index < read.names.count - 1 { BrickDivider() }
                }
            }
            HStack(spacing: 10) {
                DietCardButton(title: "Edit", symbol: "pencil", primary: false) {
                    sheet = .draft(meal(from: read))
                    cancel()
                }
                .matchedGeometryEffect(id: "primary", in: morph)
                DietCardButton(title: "Save meal", symbol: "checkmark", primary: true) {
                    store.save(meal(from: read))
                    saved += 1
                    go(.idle)
                }
                .matchedGeometryEffect(id: "secondary", in: morph)
                .disabled(read.names.isEmpty)
            }
        }
    }

    private func foodRow(_ name: String, read: MealRead) -> some View {
        let rated = store.preview(name)
        let level = rated?.level ?? .unknown
        return HStack(spacing: 12) {
            FodmapDot(level: level)
            Text(rated?.name ?? name).font(.body).foregroundStyle(BrickLook.ink).lineLimit(1)
            Spacer(minLength: 6)
            if level != .low {
                Text(level == .unknown ? "Rated on save" : level.short)
                    .font(.caption.weight(.semibold)).foregroundStyle(level == .unknown ? BrickLook.soft : level.color)
            }
            Button {
                var changed = read
                changed.names.removeAll { $0 == name }
                go(changed.names.isEmpty ? .idle : .confirm(changed))
            } label: {
                Image(systemName: "minus.circle.fill").font(.title3).foregroundStyle(BrickLook.soft.opacity(0.7))
                    .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(name)")
        }
        .frame(minHeight: 46)
        .transition(.opacity.combined(with: .move(edge: .leading)))
    }

    /// The meal as it'll be saved: guide foods where the name is one, else his own food (rated as it's added).
    private func meal(from read: MealRead) -> Meal {
        Meal(id: LocalDB.uuid(), at: read.at, slot: read.slot, foods: read.names.map { MealFood(store.addCustomFood($0)) }, note: nil)
    }

    // MARK: Failed

    private func failed(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            stepTitle("That didn't work", subtitle: message) { cancel() }
            HStack(spacing: 10) {
                DietCardButton(title: "Type it", symbol: "keyboard", primary: false) { startTyping() }
                    .matchedGeometryEffect(id: "primary", in: morph)
                DietCardButton(title: "Try again", symbol: "arrow.clockwise", primary: true) {
                    if fromReceipt { pickingReceipt = true } else { startListening() }
                }
                    .matchedGeometryEffect(id: "secondary", in: morph)
            }
        }
    }
}

/// A kitchen food to tick for a meal: its rating dot and name, tinted when picked.
private struct KitchenChip: View {
    var name: String
    var level: FodmapLevel
    var on: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if on {
                    Image(systemName: "checkmark").font(.caption.weight(.bold))
                } else {
                    FodmapDot(level: level, size: 8)
                }
                Text(name).font(.subheadline.weight(.medium)).lineLimit(1)
            }
            .foregroundStyle(on ? .white : BrickLook.ink)
            .padding(.horizontal, 14)
            .frame(minHeight: HubLayout.minHitTarget)
            .glassGlare(on ? .regular.tint(Fit.action.opacity(0.7)).interactive() : .regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A wide capsule button for the card.
struct DietCardButton: View {
    var title: String
    var symbol: String
    var primary: Bool
    var tint: Color = Fit.action
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(primary ? .white : BrickLook.ink)
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 52)
                .glassGlare(primary ? .regular.tint(tint.opacity(0.7)).interactive() : .regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

/// A meal in a short list: when, what, its worst rating, and how he felt after.
struct MealLine: View {
    var meal: Meal
    var check: GutCheck?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: meal.slot.symbol).font(.body).foregroundStyle(BrickLook.soft).frame(width: 24).padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(meal.slot.title).font(.body.weight(.semibold)).foregroundStyle(BrickLook.ink)
                    Text(meal.at.formatted(date: .omitted, time: .shortened)).font(.subheadline).foregroundStyle(BrickLook.soft)
                    Spacer(minLength: 4)
                    if meal.level != .low {
                        Text(meal.level.short).font(.caption.weight(.semibold)).foregroundStyle(meal.level.color)
                    }
                }
                Text(meal.summary).font(.subheadline).foregroundStyle(BrickLook.ink.opacity(0.85)).lineLimit(2)
                if let check {
                    Label(check.summary, systemImage: check.isFine ? "face.smiling" : "exclamationmark.circle")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(check.worst?.color ?? Fit.positive)
                }
            }
        }
        .padding(.vertical, 12)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

// MARK: Diet page

/// The diet log: the plan and its phase, today, how he's felt lately, the
/// foods that tend to come before symptoms, earlier days, and the food guide.
struct DietPage: View {
    @State private var store = DietStore.shared
    @State private var sheet: DietSheet?
    @State private var changingStart = false
    @State private var importing: ReceiptStart?
    @State private var pickingPhotos = false
    @State private var picked: [PhotosPickerItem] = []
    @State private var addingFood = false
    @State private var changingFood: PantryItem?

    var body: some View {
        let insights = DietInsights(store: store)
        FitPage(title: "Diet") {
            plan
            FitSection(title: "Today", trailing: Date.now.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())) {
                DietDayLog(store: store, day: localDay(), sheet: $sheet)
            }
            kitchen
            OfficeSnacksSection()
            if !store.checks.isEmpty { felt }
            foodsToWatch(insights)
            if !insights.agreeable.isEmpty { agreeable(insights) }
            groups(insights)
            earlier
            FitSection(title: "Food guide") {
                NavigationLink { FoodGuidePage() } label: {
                    LinkRow(title: "Low-FODMAP foods", subtitle: "What's low, what to watch, and what to swap")
                }
                .buttonStyle(.plain)
            }
        }
        .sheet(item: $sheet) { $0.view }
        .sheet(isPresented: $changingStart) { PhaseStartSheet() }
        .photosPicker(isPresented: $pickingPhotos, selection: $picked, maxSelectionCount: 10, matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            importing = ReceiptStart(items: items)
            picked = []
        }
        .sheet(item: $importing) { ReceiptImportSheet(photos: $0.items) }
    }

    // MARK: Kitchen

    /// What he has, as a plain list: tap a food to say what it really is, X when it's
    /// run out. Import a receipt or add a food by hand underneath.
    private var kitchen: some View {
        let items = store.pantry.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return FitSection(title: "Your kitchen") {
            if items.isEmpty {
                Takeaway(text: "Import a grocery receipt (a scan, a screenshot of your Whole Foods order, a PDF or the email's text) and the meal ideas use what you have.")
            } else {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        HStack(spacing: 12) {
                            Button { changingFood = item } label: {
                                HStack(spacing: 12) {
                                    FodmapDot(level: item.foodID.flatMap(store.food)?.level ?? .unknown)
                                    Text(item.name).font(.body).foregroundStyle(BrickLook.ink).lineLimit(1)
                                    Spacer(minLength: 4)
                                }
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Changes which food this is")
                            Button {
                                withAnimation(HubMotion.standard) { store.markGone(item) }
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(BrickLook.soft)
                                    .frame(width: HubLayout.minHitTarget, height: HubLayout.minHitTarget)
                                    .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Ran out of \(item.name)")
                        }
                        .frame(minHeight: 46)
                        .transition(.opacity)
                        if item.id != items.last?.id { BrickDivider() }
                    }
                }
            }
            HStack(spacing: 10) {
                DietCardButton(title: "Import receipt", symbol: "doc.text.viewfinder", primary: items.isEmpty) { pickingPhotos = true }
                DietCardButton(title: "Add a food", symbol: "plus", primary: false) { addingFood = true }
            }
        }
        .sheet(isPresented: $addingFood) {
            FoodPickerSheet(title: "Add to your kitchen") { store.addToPantry($0) }
        }
        .sheet(item: $changingFood) { item in
            FoodPickerSheet(title: "What is “\(item.name)”?") { food in store.setFood(item, food) }
        }
    }

    /// "Low FODMAP · Elimination, day 3".
    static func planLine(_ store: DietStore) -> String {
        let day = store.phaseDay.map { ", day \($0)" } ?? ""
        return "\(store.plan.title) · \(store.phase.title)\(day)"
    }

    // MARK: Plan

    private var plan: some View {
        VStack(spacing: 14) {
            VStack(spacing: 6) {
                Text(store.plan.title).font(.title.weight(.regular)).foregroundStyle(BrickLook.ink)
                Menu {
                    ForEach(store.plan.phases) { phase in
                        Button {
                            store.setPhase(phase)
                        } label: {
                            if phase == store.phase {
                                Label("\(phase.step). \(phase.title)", systemImage: "checkmark")
                            } else {
                                Text("\(phase.step). \(phase.title)")
                            }
                        }
                    }
                    Divider()
                    Button("Change start date…", systemImage: "calendar") { changingStart = true }
                } label: {
                    HStack(spacing: 5) {
                        Text("Step \(store.phase.step) of 3 · \(store.phase.title)\(store.phaseDay.map { ", day \($0)" } ?? "")")
                        Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                    }
                    .font(.subheadline.weight(.medium)).foregroundStyle(Fit.action)
                    .frame(minHeight: HubLayout.minHitTarget)
                }
                .accessibilityHint("Changes the diet phase")
            }
        }
        .padding(.top, 16).padding(.bottom, 28)
    }

    // MARK: How he's felt

    /// The worst symptom of each day, and which symptoms came up most.
    private var felt: some View {
        let days = (0..<14).map { addDays(localDay(), -$0) }
        let points = days.reversed().compactMap { day -> DayValue? in
            let checks = store.checks(on: day)
            guard !checks.isEmpty, let date = MorningCheckin.date(day) else { return nil }
            return DayValue(date: date, value: Double(checks.compactMap(\.worst).max()?.rawValue ?? 0))
        }
        let since = Date.now.addingTimeInterval(-30 * 86400)
        let recent = store.checks.filter { $0.at > since }
        let counts = Symptom.allCases.map { s in (s, recent.filter { $0.symptoms[s] != nil }.count) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        let fine = recent.filter(\.isFine).count
        return FitSection(title: "How you've felt", trailing: "Last 14 days") {
            if points.contains(where: { $0.value > 0 }) {
                DailyBarChart(points: points, tint: Fit.attention, domain: 0...3, yTicks: [1, 2, 3], height: 130,
                              format: { Self.severityWord($0) }, colorFor: { Severity(rawValue: Int($0))?.color ?? Fit.positive },
                              period: 14)
            }
            if counts.isEmpty {
                Takeaway(text: fine > 0 ? "No symptoms logged in the last 30 days: \(fine) \(fine == 1 ? "time" : "times") you felt fine." : "Nothing logged in the last 30 days.")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(counts.enumerated()), id: \.offset) { index, entry in
                        DetailRow(label: "\(entry.0.emoji)  \(entry.0.title)", value: "\(entry.1)×", last: index == counts.count - 1 && fine == 0)
                    }
                    if fine > 0 { DetailRow(label: "😌  Felt fine", value: "\(fine)×", valueColor: Fit.positive, last: true) }
                }
                Takeaway(text: "Worst symptom each day above; how often each came up in the last 30 days below.").font(.caption)
            }
        }
    }

    static func severityWord(_ value: Double) -> String {
        Severity(rawValue: Int(value.rounded()))?.title ?? "Felt fine"
    }

    // MARK: Insights

    private func foodsToWatch(_ insights: DietInsights) -> some View {
        let suspects = Array(insights.suspects.prefix(8))
        let base = insights.baseline.map { Int(($0 * 100).rounded()) }
        return FitSection(title: "Foods to watch", trailing: base.map { "Symptoms after \($0)% of meals" }) {
            if suspects.isEmpty {
                Takeaway(text: insights.checked.count < 6
                         ? "After about a week of meals with how you felt after, foods that keep coming before symptoms show up here."
                         : "Nothing stands out yet: no food has come before symptoms more often than your meals overall.")
            } else {
                VStack(spacing: 0) {
                    ForEach(suspects) { stat in
                        DetailRow(label: stat.name, value: "\(stat.withSymptoms) of \(stat.meals) meals",
                                  valueColor: stat.rate >= 0.75 ? Fit.attention : Fit.fair, last: stat.id == suspects.last?.id)
                    }
                }
                Takeaway(text: "Meals with each food that were followed by symptoms. A pattern isn't proof: test a suspect on its own during reintroduction.")
                    .font(.caption)
            }
        }
    }

    private func agreeable(_ insights: DietInsights) -> some View {
        let foods = Array(insights.agreeable.prefix(8))
        return FitSection(title: "Sitting well", trailing: "No symptoms after") {
            VStack(spacing: 0) {
                ForEach(foods) { stat in
                    DetailRow(label: stat.name, value: "\(stat.meals) meals", valueColor: Fit.positive, last: stat.id == foods.last?.id)
                }
            }
        }
    }

    /// Meals with a FODMAP group against meals without it.
    @ViewBuilder private func groups(_ insights: DietInsights) -> some View {
        let groups = insights.groups.filter { $0.with.meals > 0 }
        if !groups.isEmpty {
            FitSection(title: "FODMAP groups", trailing: "Symptoms after") {
                VStack(spacing: 0) {
                    ForEach(groups) { g in
                        let with = g.rateWith.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
                        let without = g.rateWithout.map { "\(Int(($0 * 100).rounded()))%" } ?? "–"
                        DetailRow(label: g.group.title, value: "\(with) with (\(g.with.meals)) · \(without) without",
                                  valueColor: (g.rateWith ?? 0) > (g.rateWithout ?? 0) + 0.2 && g.with.meals >= 3 ? Fit.attention : nil,
                                  last: g.id == groups.last?.id)
                    }
                }
                Takeaway(text: "From the foods rated high or watch in each meal, against meals without that group. Helps pick what to test first in reintroduction.")
                    .font(.caption)
            }
        }
    }

    // MARK: Earlier days

    @ViewBuilder private var earlier: some View {
        let today = localDay()
        let days = Array(store.loggedDays.filter { $0 != today }.prefix(10))
        if !days.isEmpty {
            FitSection(title: "Earlier") {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(days, id: \.self) { day in
                        VStack(alignment: .leading, spacing: 2) {
                            BrickCaps(text: AlcoholSheet.title(day)).foregroundStyle(BrickLook.soft)
                            DietDayLog(store: store, day: day, sheet: $sheet)
                        }
                    }
                }
            }
        }
    }
}

/// A day's meals and check-ins in time order. Tap a meal to edit it; a meal with no
/// answer yet offers one.
struct DietDayLog: View {
    var store: DietStore
    var day: String
    @Binding var sheet: DietSheet?

    private enum Item: Identifiable {
        case meal(Meal)
        case check(GutCheck)
        var id: String {
            switch self {
            case let .meal(m): "m.\(m.id)"
            case let .check(c): "c.\(c.id)"
            }
        }
        var at: Date {
            switch self {
            case let .meal(m): m.at
            case let .check(c): c.at
            }
        }
    }

    var body: some View {
        let items = (store.meals(on: day).map(Item.meal) + store.checks(on: day).filter { $0.mealID == nil || store.meal($0.mealID) == nil }.map(Item.check))
            .sorted { $0.at < $1.at }
        if items.isEmpty {
            Takeaway(text: "Nothing logged yet.")
        } else {
            VStack(spacing: 0) {
                ForEach(items) { item in
                    switch item {
                    case let .meal(meal): mealRow(meal)
                    case let .check(check): checkRow(check)
                    }
                    if item.id != items.last?.id { BrickDivider() }
                }
            }
        }
    }

    private func mealRow(_ meal: Meal) -> some View {
        let check = store.check(for: meal.id)
        return VStack(alignment: .leading, spacing: 0) {
            Button { sheet = .meal(meal) } label: { MealLine(meal: meal, check: check) }
                .buttonStyle(.plain)
            if let check {
                Button("Edit how you felt") { sheet = .feeling(mealID: meal.id, check: check) }
                    .font(.footnote).foregroundStyle(Fit.action)
                    .padding(.leading, 36).padding(.bottom, 10)
            } else if meal.at < .now {
                Button { sheet = .feeling(mealID: meal.id, check: nil) } label: {
                    Label("How did you feel after?", systemImage: "plus.circle").font(.footnote.weight(.semibold))
                }
                .foregroundStyle(Fit.action)
                .padding(.leading, 36).padding(.bottom, 10)
            }
        }
    }

    private func checkRow(_ check: GutCheck) -> some View {
        Button { sheet = .feeling(mealID: nil, check: check) } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: check.isFine ? "face.smiling" : "exclamationmark.circle")
                    .font(.body).foregroundStyle(check.worst?.color ?? Fit.positive).frame(width: 24).padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(check.isFine ? "Felt fine" : "Symptoms").font(.body.weight(.semibold)).foregroundStyle(BrickLook.ink)
                        Text(check.at.formatted(date: .omitted, time: .shortened)).font(.subheadline).foregroundStyle(BrickLook.soft)
                    }
                    if !check.isFine { Text(check.summary).font(.subheadline).foregroundStyle(check.worst?.color ?? BrickLook.ink) }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

/// Picks the day the current phase started.
private struct PhaseStartSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var store = DietStore.shared
    @State private var date = Date.now

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                DatePicker("\(store.phase.title) started", selection: $date, in: ...Date.now, displayedComponents: .date)
                    .datePickerStyle(.graphical)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, HubLayout.gutter)
            .hubPageStyle(backdrop: true)
            .navigationTitle("\(store.phase.title) start")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.setPhase(store.phase, since: localDay(date))
                        dismiss()
                    }
                }
            }
            .onAppear { date = store.phaseSince.flatMap(MorningCheckin.date) ?? .now }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground { AmbientBackdrop() }
    }
}

// MARK: Food guide

/// The low-FODMAP food list: search it, filter by rating, and rate foods of his own.
struct FoodGuidePage: View {
    @State private var store = DietStore.shared
    @State private var query = ""
    @State private var kind: GuideKind?

    /// The filter chips: food types, since meat and fish are all fine.
    private enum GuideKind: String, CaseIterable, Identifiable {
        case fruit = "Fruit", veggies = "Veggies", carbs = "Carbs", other = "Other"
        var id: String { rawValue }
        func includes(_ c: FoodCategory?) -> Bool {
            switch self {
            case .fruit: c == .fruit
            case .veggies: c == .vegetables
            case .carbs: c == .grains
            case .other: c != nil && ![.fruit, .vegetables, .grains, .protein].contains(c!)
            }
        }
    }

    var body: some View {
        FitPage(title: "Food guide") {
            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(BrickLook.soft)
                    TextField("Search foods", text: $query).autocorrectionDisabled()
                }
                .padding(.horizontal, 16).frame(minHeight: 50)
                .glassGlare(.regular, in: .capsule)
                HStack(spacing: 8) {
                    filter(nil, "All")
                    ForEach(GuideKind.allCases) { filter($0, $0.rawValue) }
                }
            }
            .padding(.top, 12).padding(.bottom, 24)

            ForEach(FoodCategory.allCases) { category in
                let foods = filtered(store.plan.foods.filter { $0.category == category })
                if !foods.isEmpty {
                    FitSection(title: category.title, trailing: "\(foods.count)") { list(foods) }
                }
            }
            let mine = filtered(store.customFoods)
            if !mine.isEmpty {
                FitSection(title: "Your foods", trailing: "Hold to rate") {
                    VStack(spacing: 0) {
                        ForEach(mine) { food in
                            FoodRow(food: food)
                                .contextMenu {
                                    ForEach(FodmapLevel.allCases) { l in
                                        Button(l.title) { store.rate(food, l) }
                                    }
                                    Divider()
                                    Button("Remove", role: .destructive) { store.removeCustomFood(food) }
                                }
                            if food.id != mine.last?.id { BrickDivider() }
                        }
                    }
                }
            }
            FitSection(title: "The FODMAP groups") {
                VStack(spacing: 0) {
                    ForEach(FodmapGroup.allCases) { g in
                        DetailRow(label: g.title, value: g.examples, last: g == FodmapGroup.allCases.last)
                    }
                }
                Takeaway(text: "Ratings are for an everyday serving, following Monash University's published low-FODMAP guidance; many \"watch\" foods are low in the serving given. The Monash FODMAP app has exact servings, and a dietitian can tailor the diet to you.")
                    .font(.caption)
            }
        }
    }

    private func filtered(_ foods: [DietFood]) -> [DietFood] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return foods.filter { (kind == nil || kind!.includes($0.category)) && (q.isEmpty || $0.matches(q)) }
    }

    private func list(_ foods: [DietFood]) -> some View {
        VStack(spacing: 0) {
            ForEach(foods) { food in
                FoodRow(food: food)
                if food.id != foods.last?.id { BrickDivider() }
            }
        }
    }

    private func filter(_ value: GuideKind?, _ title: String) -> some View {
        let selected = kind == value
        return Button { withAnimation(HubMotion.standard) { kind = value } } label: {
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(selected ? .white : BrickLook.ink)
            .frame(maxWidth: .infinity, minHeight: 40)
            .glassGlare(selected ? .regular.tint(Fit.action.opacity(0.7)).interactive() : .regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Photos picked on the Diet page, handed to the receipt reader.
struct ReceiptStart: Identifiable {
    let id = UUID()
    var items: [PhotosPickerItem]
}
