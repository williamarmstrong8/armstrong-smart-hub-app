import SwiftUI

// MARK: Editor

/// Creates or edits a warm-up or circuit: a name, what kind it is, the moves with a
/// time each, and how many rounds with what breaks.
struct CircuitEditor: View {
    @Environment(\.dismiss) private var dismiss
    var store: WorkoutStore
    @State private var circuit: Circuit
    private let isNew: Bool
    @State private var picking = false
    @State private var confirmDelete = false

    init(store: WorkoutStore, circuit: Circuit? = nil, kind: Circuit.Kind = .warmup) {
        self.store = store
        _circuit = State(initialValue: circuit ?? Circuit(name: "", kind: kind, items: []))
        isNew = circuit == nil
    }

    private var canSave: Bool {
        !circuit.name.trimmingCharacters(in: .whitespaces).isEmpty && !circuit.items.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                TextField(placeholder, text: $circuit.name)
                    .font(.system(size: 26, weight: .regular))
                    .submitLabel(.done)
                    .workoutRow(top: 12, bottom: 8)

                Picker("Kind", selection: $circuit.kind) {
                    ForEach(Circuit.Kind.allCases) { Text($0.name).tag($0) }
                }
                .pickerStyle(.segmented)
                .workoutRow(top: 4, bottom: 16)

                if circuit.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: circuit.kind.symbol).font(.system(size: 34, weight: .light)).foregroundStyle(BrickLook.soft)
                        Text("Add the moves, then set how long each one runs. They play one after another, by themselves.")
                            .font(.subheadline).foregroundStyle(BrickLook.soft).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .workoutRow(top: 20, bottom: 20)
                } else {
                    Section {
                        ForEach($circuit.items) { $item in
                            itemRow($item)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                        }
                        .onMove { circuit.items.move(fromOffsets: $0, toOffset: $1) }
                        .onDelete { circuit.items.remove(atOffsets: $0) }
                    } header: {
                        Text("Hold and drag to reorder · swipe to remove").font(.caption).foregroundStyle(BrickLook.soft).textCase(nil)
                    }
                }

                Button {
                    ActiveWorkoutView.hideKeyboard()
                    picking = true
                } label: {
                    Label("Add exercises", systemImage: "plus").blueButton()
                }
                .buttonStyle(.borderless)
                .workoutRow(top: 16, bottom: 16)

                settings.workoutRow(top: 4, bottom: 12)

                if !isNew {
                    Button { confirmDelete = true } label: {
                        Text("Delete \(circuit.kind.name)").greyButton(Fit.attention)
                    }
                    .buttonStyle(.borderless)
                    .workoutRow(top: 12, bottom: 24)
                }
            }
            .listStyle(.plain)
            .hubListStyle()
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(isNew ? "New \(circuit.kind.name)" : "Edit \(circuit.kind.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        circuit.name = circuit.name.trimmingCharacters(in: .whitespaces)
                        CircuitLibrary.shared.save(circuit)
                        dismiss()
                    } label: { WorkoutToolbarLabel(title: "Save") }
                        .disabled(!canSave)
                        .opacity(canSave ? 1 : 0.4)
                }
            }
            .sheet(isPresented: $picking, onDismiss: ActiveWorkoutView.hideKeyboard) {
                ExercisePicker(store: store) { picked in
                    let seconds = circuit.items.last?.seconds ?? 30
                    circuit.items += picked.map { Circuit.Item(exerciseId: $0.id, name: $0.name, seconds: seconds) }
                }
            }
            .confirmationDialog("Delete \(circuit.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    CircuitLibrary.shared.delete(circuit.id)
                    dismiss()
                }
            }
        }
        .presentationBackground { AmbientBackdrop() }
        .foregroundStyle(BrickLook.ink)
        .tint(HubDesign.action)
    }

    private var placeholder: String {
        switch circuit.kind {
        case .warmup: "Warm-up name"
        case .core: "Core workout name"
        case .circuit: "Circuit name"
        }
    }

    private func itemRow(_ item: Binding<Circuit.Item>) -> some View {
        HStack(spacing: 12) {
            ExerciseThumb(exerciseId: item.wrappedValue.exerciseId, muscle: store.exercise(item.wrappedValue.exerciseId)?.muscle, size: 40)
            Text(item.wrappedValue.name).font(.body.weight(.medium)).lineLimit(2)
            Spacer(minLength: 8)
            Menu {
                Picker("Time", selection: item.seconds) {
                    ForEach(choices(including: item.wrappedValue.seconds), id: \.self) { Text(WorkoutFormat.rest($0)).tag($0) }
                }
            } label: {
                WorkoutPill(symbol: "timer", title: WorkoutFormat.clock(TimeInterval(item.wrappedValue.seconds)))
            }
            .buttonStyle(.borderless)
        }
    }

    private func choices(including value: Int) -> [Int] {
        Circuit.secondChoices.contains(value) ? Circuit.secondChoices : (Circuit.secondChoices + [value]).sorted()
    }

    private var settings: some View {
        BrickCard(padding: 16) {
            VStack(spacing: 14) {
                Stepper(value: $circuit.rounds, in: 1...10) {
                    LabeledContent("Rounds", value: "\(circuit.rounds)")
                }
                BrickDivider()
                restPicker("Rest between moves", $circuit.restSeconds)
                if circuit.rounds > 1 {
                    BrickDivider()
                    restPicker("Rest between rounds", $circuit.roundRestSeconds)
                }
                BrickDivider()
                LabeledContent("Total time", value: WorkoutFormat.clock(TimeInterval(circuit.totalSeconds)))
                    .monospacedDigit()
            }
        }
    }

    private func restPicker(_ title: String, _ value: Binding<Int>) -> some View {
        LabeledContent(title) {
            Menu {
                Picker(title, selection: value) {
                    ForEach(Circuit.restChoices, id: \.self) { Text($0 == 0 ? "None" : WorkoutFormat.rest($0)).tag($0) }
                }
            } label: {
                Text(value.wrappedValue == 0 ? "None" : WorkoutFormat.rest(value.wrappedValue))
                    .foregroundStyle(HubDesign.action).monospacedDigit()
            }
        }
    }
}

// MARK: Library

/// The saved warm-ups and circuits, on the Workouts page: start one, or tap to edit.
struct CircuitsSection: View {
    var store: WorkoutStore
    @State private var library = CircuitLibrary.shared
    @State private var editing: Circuit?
    @State private var creating = false

    var body: some View {
        FitSection(title: "Warm-ups and circuits", trailing: library.circuits.isEmpty ? nil : "\(library.circuits.count)") {
            Button { creating = true } label: {
                Label("New Warm-up or Circuit", systemImage: "plus").greyButton(.primary)
            }
            .buttonStyle(.plain)
            if library.circuits.isEmpty {
                Takeaway(text: "Save a warm-up or an ab routine as timed moves. Add it to any workout as one group, press start, and it runs each move for its time and goes on to the next by itself.")
            }
            ForEach(library.sorted) { circuit in
                FitDivider()
                CircuitCard(circuit: circuit, actionTitle: store.active == nil ? "Start \(circuit.kind.name)" : "Add to Workout and Start") {
                    run(circuit)
                }
                .contentShape(.rect)
                .onTapGesture { editing = circuit }
            }
        }
        .sheet(isPresented: $creating) { CircuitEditor(store: store) }
        .sheet(item: $editing) { CircuitEditor(store: store, circuit: $0) }
    }

    /// Into the workout in progress, or a new one, and straight into the walk-through.
    private func run(_ circuit: Circuit) {
        if store.active == nil {
            let unit = UserDefaults.standard.string(forKey: "workouts.unit").flatMap { WeightUnit(rawValue: $0) } ?? .localDefault
            store.start(unit: unit)
        }
        guard let run = store.addCircuit(circuit) else { return }
        store.startCircuit(run)
        store.isPresented = true
    }
}

/// A saved circuit: kind, name, its moves and time, and a button.
struct CircuitCard: View {
    var circuit: Circuit
    var actionTitle: String
    var action: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: circuit.kind.symbol).foregroundStyle(Fit.action).frame(width: 22)
                Text(circuit.name).font(.headline).lineLimit(1)
                Spacer(minLength: 8)
                Text(circuit.kind.name.uppercased()).font(.caption2.weight(.semibold)).tracking(0.8).foregroundStyle(Fit.muted)
            }
            Text(circuit.summary).font(.subheadline).foregroundStyle(Fit.muted).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: action) {
                Label(actionTitle, systemImage: "play.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 42)
                    .glassGlare(.regular.tint(Fit.action.opacity(0.7)).interactive(), in: .rect(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
    }
}

/// From inside a workout: pick a saved warm-up or circuit to add as a group.
struct CircuitPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    var store: WorkoutStore
    @State private var library = CircuitLibrary.shared
    @State private var creating = false
    @State private var editing: Circuit?

    var body: some View {
        NavigationStack {
            List {
                if library.circuits.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "flame").font(.system(size: 34, weight: .light)).foregroundStyle(BrickLook.soft)
                        Text("No warm-ups or circuits yet").font(.system(size: 22, weight: .regular))
                        Text("Make one: a list of moves, each with a time. Start it and it walks you through them.")
                            .font(.subheadline).foregroundStyle(BrickLook.soft).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .workoutRow(top: 32, bottom: 16)
                }
                ForEach(library.sorted) { circuit in
                    CircuitCard(circuit: circuit, actionTitle: "Add and Start") { add(circuit, start: true) }
                        .contentShape(.rect)
                        .onTapGesture { editing = circuit }
                        .swipeActions(edge: .leading) {
                            Button("Add", systemImage: "plus") { add(circuit, start: false) }.tint(Fit.action)
                        }
                        .contextMenu {
                            Button("Add without starting", systemImage: "plus") { add(circuit, start: false) }
                            Button("Edit", systemImage: "pencil") { editing = circuit }
                        }
                        .workoutRow(top: 10, bottom: 10)
                }
                Button { creating = true } label: {
                    Label("New Warm-up or Circuit", systemImage: "plus").blueButton()
                }
                .buttonStyle(.borderless)
                .workoutRow(top: 16, bottom: 24)
            }
            .listStyle(.plain)
            .hubListStyle()
            .navigationTitle("Warm-ups and Circuits")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .sheet(isPresented: $creating) { CircuitEditor(store: store) }
            .sheet(item: $editing) { CircuitEditor(store: store, circuit: $0) }
        }
        .presentationBackground { AmbientBackdrop() }
        .foregroundStyle(BrickLook.ink)
        .tint(HubDesign.action)
    }

    private func add(_ circuit: Circuit, start: Bool) {
        guard let run = store.addCircuit(circuit) else { return }
        if start { store.startCircuit(run) }
        dismiss()
    }
}

// MARK: In the workout

/// A circuit in the workout's list: its name, each move with its time and a dot per
/// round, and Start (or Resume) to walk through what's left.
struct CircuitBlock: View {
    var store: WorkoutStore
    var tag: CircuitTag
    var moves: [DraftExercise]
    var onOpen: (DraftExercise) -> Void
    @State private var confirmRemove = false

    private var rounds: Int { moves.map(\.sets.count).max() ?? 1 }
    private var done: Int { moves.reduce(0) { $0 + $1.sets.filter { $0.completedAt != nil }.count } }
    private var total: Int { moves.reduce(0) { $0 + $1.sets.count } }
    private var running: Bool { store.player?.run == tag.run }

    var body: some View {
        BrickCard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: tag.kind.symbol).font(.title3).foregroundStyle(Fit.action).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tag.name).font(.system(size: 20, weight: .regular))
                        Text(subtitle).font(.caption).foregroundStyle(BrickLook.soft).monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    Menu {
                        if done > 0 {
                            Button("Start over", systemImage: "arrow.counterclockwise") { restart() }
                        }
                        Button("Remove \(tag.kind.name.lowercased())", systemImage: "trash", role: .destructive) { confirmRemove = true }
                    } label: {
                        Image(systemName: "ellipsis").font(.body.weight(.bold)).rotationEffect(.degrees(90))
                            .frame(width: 36, height: 36).contentShape(.rect)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(BrickLook.ink)
                }

                VStack(spacing: 10) {
                    ForEach(moves) { move in
                        Button { onOpen(move) } label: { moveRow(move) }
                            .buttonStyle(.borderless)
                    }
                }

                Button(action: start) {
                    Label(buttonTitle, systemImage: done == total ? "checkmark" : "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .glassGlare(.regular.tint((done == total ? Fit.faint : Fit.action).opacity(0.7)).interactive(done < total),
                                    in: .rect(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.borderless)
                .disabled(done == total && !running)
            }
        }
        .confirmationDialog("Remove \(tag.name)?", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("Remove", role: .destructive) { store.removeCircuit(tag.run) }
        }
    }

    private var buttonTitle: String {
        if running { return "Show \(tag.kind.name)" }
        if done == total { return "Done" }
        return done == 0 ? "Start \(tag.kind.name)" : "Resume"
    }

    /// "4 moves · 2 rounds · 5:10".
    private var subtitle: String {
        let work = moves.reduce(0) { sum, move in
            sum + move.sets.reduce(0) { $0 + Int(WorkoutFormat.number($1.repsText) ?? WorkoutFormat.number($1.repsHint) ?? 0) }
        }
        let rests = rounds * max(0, moves.count - 1) * tag.restSeconds + max(0, rounds - 1) * tag.roundRestSeconds
        var parts = ["\(moves.count) \(moves.count == 1 ? "move" : "moves")"]
        if rounds > 1 { parts.append("\(rounds) rounds") }
        parts.append(WorkoutFormat.clock(TimeInterval(work + rests)))
        if done > 0 { parts.append("\(done)/\(total) done") }
        return parts.joined(separator: " · ")
    }

    private func moveRow(_ move: DraftExercise) -> some View {
        HStack(spacing: 12) {
            ExerciseThumb(exerciseId: move.exerciseId, muscle: store.exercise(move.exerciseId)?.muscle, size: 36)
            Text(move.name).font(.body).foregroundStyle(BrickLook.ink).lineLimit(1)
            Spacer(minLength: 8)
            Text(WorkoutFormat.clock(WorkoutFormat.number(move.sets.first?.repsText ?? "") ?? WorkoutFormat.number(move.sets.first?.repsHint ?? "") ?? 0))
                .font(.subheadline).foregroundStyle(BrickLook.soft).monospacedDigit()
            HStack(spacing: 4) {
                ForEach(move.sets) { set in
                    Circle()
                        .fill(set.completedAt != nil ? BrickLook.live : BrickLook.line)
                        .frame(width: 8, height: 8)
                }
            }
        }
        .contentShape(.rect)
    }

    private func start() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        ActiveWorkoutView.hideKeyboard()
        if running { store.showPlayer = true } else { store.startCircuit(tag.run) }
    }

    /// Unchecks every round so it can run again from the top.
    private func restart() {
        if running { store.stopCircuit() }
        for move in moves {
            store.updateExercise(move.id) { exercise in
                for i in exercise.sets.indices {
                    exercise.sets[i].completedAt = nil
                    exercise.sets[i].liveHr = nil
                    exercise.sets[i].repsText = ""
                }
            }
        }
    }
}

// MARK: The walk-through

/// Full screen while a circuit runs: the move in big type with its picture, a ring
/// counting it down, what's next, and pause, back and skip. It moves on by itself.
struct CircuitPlayerView: View {
    var store: WorkoutStore
    var player: CircuitPlayer

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 12)
            if let phase = player.current {
                main(phase)
                    .id(player.index)
                    .transition(.blurReplace)
            } else {
                finished.transition(.blurReplace)
            }
            Spacer(minLength: 12)
            if !player.isFinished { controls }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { AmbientBackdrop().ignoresSafeArea() }
        .foregroundStyle(BrickLook.ink)
        .animation(.snappy, value: player.index)
        .animation(.snappy, value: player.isFinished)
    }

    private var topBar: some View {
        HStack {
            Button { store.showPlayer = false } label: {
                Image(systemName: "chevron.down").font(.body.weight(.semibold)).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Back to the workout")
            Spacer()
            VStack(spacing: 2) {
                Text(player.name).font(.headline).lineLimit(1)
                Text("\(player.movesDone) of \(player.moveCount) moves · \(WorkoutFormat.clock(player.totalLeft)) left")
                    .font(.caption).foregroundStyle(BrickLook.soft).monospacedDigit()
            }
            Spacer()
            Button { player.speaks.toggle() } label: {
                Image(systemName: player.speaks ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.body).frame(width: 44, height: 44)
            }
            .accessibilityLabel(player.speaks ? "Turn off spoken cues" : "Turn on spoken cues")
        }
        .buttonStyle(.borderless)
        .padding(.top, 8)
    }

    private func main(_ phase: CircuitPlayer.Phase) -> some View {
        let tint: Color = switch phase.kind {
        case .work: Fit.action
        case .rest: Fit.positive
        case .ready: Fit.fair
        }
        return VStack(spacing: 22) {
            if phase.rounds > 1 {
                Text("Round \(phase.round) of \(phase.rounds)")
                    .font(.subheadline.weight(.medium)).foregroundStyle(BrickLook.soft).monospacedDigit()
            }
            if let id = phase.exerciseId {
                ExerciseThumb(exerciseId: id, muscle: store.exercise(id)?.muscle, size: 120)
            } else {
                Image(systemName: phase.kind == .ready ? "figure.stand" : "pause.circle")
                    .font(.system(size: 64, weight: .light)).foregroundStyle(tint)
                    .frame(height: 120)
            }
            Text(phase.title)
                .font(.system(size: 34, weight: .regular))
                .multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.6)
            ZStack {
                Circle().stroke(BrickLook.line, lineWidth: 10)
                Circle()
                    .trim(from: 0, to: 1 - player.progress)
                    .stroke(tint, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 4) {
                    Text(WorkoutFormat.clock(player.remaining.rounded(.up)))
                        .font(.system(size: 64, weight: .light)).monospacedDigit()
                        .contentTransition(.numericText(countsDown: true))
                    if player.isPaused {
                        Text("Paused").font(.subheadline.weight(.semibold)).foregroundStyle(Fit.fair)
                    }
                }
            }
            .frame(width: 240, height: 240)
            if let next = player.upNext {
                HStack(spacing: 8) {
                    Text("Next").foregroundStyle(BrickLook.soft)
                    Text(next.title).fontWeight(.medium)
                    Text(WorkoutFormat.clock(next.seconds)).foregroundStyle(BrickLook.soft).monospacedDigit()
                }
                .font(.subheadline)
                .lineLimit(1)
            } else if phase.kind == .work {
                Text("Last one").font(.subheadline.weight(.medium)).foregroundStyle(BrickLook.soft)
            }
        }
    }

    private var controls: some View {
        HStack(spacing: 28) {
            controlButton("backward.end.fill", size: 58, label: "Back") { player.back() }
            controlButton(player.isPaused ? "play.fill" : "pause.fill", size: 84, label: player.isPaused ? "Resume" : "Pause", primary: true) {
                player.togglePause()
            }
            controlButton("forward.end.fill", size: 58, label: "Skip") { player.skip() }
        }
    }

    private func controlButton(_ symbol: String, size: CGFloat, label: String, primary: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size * 0.34, weight: .semibold))
                .foregroundStyle(primary ? .white : BrickLook.ink)
                .frame(width: size, height: size)
                .glassGlare(primary ? .regular.tint(Fit.action.opacity(0.8)).interactive() : .regular.interactive(), in: .circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var finished: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 72)).foregroundStyle(BrickLook.live)
            Text("\(player.name) done").font(.system(size: 30, weight: .regular)).multilineTextAlignment(.center)
            Text("\(player.movesDone) of \(player.moveCount) moves logged")
                .font(.subheadline).foregroundStyle(BrickLook.soft)
            Button {
                store.stopCircuit()
            } label: {
                Label("Back to workout", systemImage: "arrow.down").blueButton()
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
            Button("Go back a move") { player.back() }
                .font(.subheadline).foregroundStyle(BrickLook.soft)
        }
    }
}
