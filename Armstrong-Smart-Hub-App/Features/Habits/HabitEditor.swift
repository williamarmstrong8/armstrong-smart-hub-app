import SwiftUI

struct HabitEditor: View {
    enum Result { case saved(Habit), archived(String) }

    let habit: Habit?
    let colors: [String]
    let onDone: (Result) -> Void

    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var icon = ""
    @State private var color = ""
    @State private var perDay = 1
    @State private var fromWorkouts = false
    @State private var working = false
    @State private var error: String?
    @State private var confirmRemove = false

    var body: some View {
        NavigationStack {
            GlassForm {
                HStack {
                    Spacer()
                    ZStack {
                        Circle().strokeBorder(Color(hex: color.isEmpty ? colors[0] : color), lineWidth: 5)
                        Text(String(icon.prefix(2))).font(.system(size: 40))
                    }
                    .frame(width: 96, height: 96)
                    Spacer()
                }

                GlassSection {
                    TextField("Name", text: $name)
                    TextField("Emoji (optional)", text: $icon)
                } footer: {
                    Text("Shows as a circle you tap once it's done for the day.")
                }

                GlassSection {
                    Toggle("Done when I work out", isOn: $fromWorkouts)
                    if !fromWorkouts {
                        Stepper(perDay == 1 ? "Once a day" : perDay == 2 ? "Twice a day" : "\(perDay) times a day",
                                value: $perDay, in: 1...10)
                    }
                } footer: {
                    Text(fromWorkouts
                         ? "Ticks itself on any day with a workout in the app or an activity from the watch."
                         : perDay == 2
                            ? "Morning and night: a tap (or NFC tag) fills the one for the time of day, before or after 3pm."
                            : perDay == 3
                            ? "Morning, midday and night: a tap (or NFC tag) fills the one for the time of day."
                            : perDay > 1
                            ? "Each tap (or NFC tag tap) fills part of the circle; it's done after \(perDay)."
                            : "Tap it, or tap your phone on an NFC tag set up in Shortcuts.")
                }

                GlassSection("Color") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 12) {
                        ForEach(colors, id: \.self) { c in
                            Button {
                                color = c
                            } label: {
                                Circle().fill(Color(hex: c)).frame(width: 30, height: 30)
                                    .overlay(Circle().strokeBorder(.primary, lineWidth: color == c ? 2.5 : 0).padding(-4))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }

                if let error {
                    GlassSection { Text(error).foregroundStyle(HubDesign.danger) }
                }

                if habit != nil {
                    GlassSection {
                        Button("Remove habit", role: .destructive) { confirmRemove = true }
                    } footer: {
                        Text("Its history is kept.")
                    }
                }
            }
            .navigationTitle(habit == nil ? "New habit" : "Edit habit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save).disabled(working || name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Remove \(habit?.name ?? "")?", isPresented: $confirmRemove, titleVisibility: .visible) {
                Button("Remove", role: .destructive, action: archive)
            }
            .onAppear {
                name = habit?.name ?? ""
                icon = habit?.icon ?? ""
                color = habit?.color ?? (colors.count > 3 ? colors[3] : colors[0])
                perDay = habit?.target ?? 1
                fromWorkouts = habit?.fromWorkouts ?? false
            }
        }
        .presentationDetents([.large])
    }

    private func save() {
        working = true
        Task {
            defer { working = false }
            let input: JSONValue = ["name": .string(name), "icon": .string(icon), "color": .string(color),
                                    "perDay": .int(fromWorkouts ? 1 : perDay), "source": .string(fromWorkouts ? "workouts" : "manual")]
            do {
                let saved: Habit?
                if let habit {
                    saved = try await session.api.run("updateHabit", [.string(habit.id), input])
                } else {
                    saved = try await session.api.run("createHabit", [input])
                }
                if let saved { onDone(.saved(saved)) }
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func archive() {
        guard let habit else { return }
        working = true
        Task {
            defer { working = false }
            do {
                let _: Empty? = try await session.api.run("archiveHabit", [.string(habit.id)])
                onDone(.archived(habit.id))
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
