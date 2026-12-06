import SwiftUI

/// The wall's own settings, from holding the weather card: the card demo, the commute's MTA key,
/// and the account (sign out).
struct WallSettingsSheet<Demo: View>: View {
    /// The addresses or the key changed: reload the commute.
    let onKeyChange: () -> Void
    @ViewBuilder let demo: () -> Demo

    @Environment(\.dismiss) private var dismiss
    @State private var key = Keychain.read(Commute.keyAccount) ?? ""
    @State private var home = Commute.homeAddress
    @State private var office = Commute.officeAddress
    @State private var showingDemo = false
    @State private var showingAccount = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        showingDemo = true
                    } label: {
                        Label("Card demo", systemImage: "square.grid.2x2")
                    }
                } footer: {
                    Text("Every card the wall can show, live, in one scrolling grid.")
                }

                Section {
                    TextField("Home address", text: $home)
                        .textContentType(.fullStreetAddress)
                        .onSubmit(save)
                    TextField("Office address", text: $office)
                        .textContentType(.fullStreetAddress)
                        .onSubmit(save)
                    SecureField("MTA API key", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(save)
                } header: {
                    Text("Commute")
                } footer: {
                    Text("Weekdays from 7 to 9 AM the commute takes the lights' place. A free key from api.mta.info adds live L times from 1 Av; without one the card shows Apple Maps' transit time.")
                }

                Section {
                    Button {
                        showingAccount = true
                    } label: {
                        Label("Account", systemImage: "person.crop.circle")
                    }
                }
            }
            .navigationTitle("Wall")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { save(); dismiss() }
                }
            }
        }
        .fullScreenCover(isPresented: $showingDemo) { demo() }
        .sheet(isPresented: $showingAccount) { SettingsView() }
        .onDisappear(perform: save)
    }

    private func save() {
        var changed = false
        for (typed, name, current) in [(home, Commute.homeKey, Commute.homeAddress), (office, Commute.officeKey, Commute.officeAddress)] {
            let value = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            if value != current {
                UserDefaults.standard.set(value, forKey: name)
                changed = true
            }
        }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != (Keychain.read(Commute.keyAccount) ?? "") else {
            if changed { onKeyChange() }
            return
        }
        if trimmed.isEmpty { Keychain.delete(Commute.keyAccount) } else { Keychain.write(trimmed, for: Commute.keyAccount) }
        onKeyChange()
    }
}

/// Every wall card at once, live, in a scrolling grid, each with when it shows up on the wall.
struct WallCardDemo: View {
    let home: HomeStore
    let weather: WeatherStore
    let fitness: FitnessStore
    let music: NowPlayingStore
    let commute: CommuteStore
    let calendar: CalendarResponse?
    let onToggleLight: (HAEntity) -> Void

    @Environment(\.dismiss) private var dismiss

    private static let height: CGFloat = 260
    private let spacing = DashboardView.spacing

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: spacing), GridItem(.flexible(), spacing: spacing)],
                              alignment: .leading, spacing: 28) {
                        item("Weather", "5 AM – 10 PM") { WeatherTile(store: weather) }
                        item("Tomorrow", "10 PM – 5 AM") { ForecastTile(store: weather, now: .now) }
                        item("Commute", "Weekdays 7 – 9 AM, in place of the lights") { CommuteTile(store: commute) }
                        item("Next event", "Always") { NextEventTile(calendar: calendar) }
                        item("Lights", "Except the commute hours") { lights }
                    }
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.height), spacing: spacing), count: 3),
                              alignment: .leading, spacing: 28) {
                        item("Readiness", "8 AM – 10 PM") { FitnessTile(store: fitness) }
                        item("Body Battery", "10 PM – 5 AM") { DayEndTile(store: fitness) }
                        item("Now playing", "While music plays") { nowPlaying }
                    }
                }
                .padding(24)
            }
            .environment(\.wallCardHeight, Self.height)
            .background(BrickLook.page.ignoresSafeArea())
            .foregroundStyle(BrickLook.ink)
            .navigationTitle("Card demo")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    @ViewBuilder
    private var lights: some View {
        let shown = home.shownEntities.filter { $0.control == .light }
        if shown.isEmpty {
            empty("No lights yet")
        } else {
            WallLightStack(lights: shown, onTap: onToggleLight, onAdjust: { _ in })
        }
    }

    @ViewBuilder
    private var nowPlaying: some View {
        if music.playing != nil {
            NowPlayingTile(store: music, onControl: { _ in }, onReconnect: {})
        } else {
            empty("Nothing playing")
        }
    }

    private func empty(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(BrickLook.soft)
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .background(BrickLook.card, in: RoundedRectangle(cornerRadius: BrickLook.cardRadius, style: .continuous))
    }

    private func item<Card: View>(_ name: String, _ when: String, @ViewBuilder card: () -> Card) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            card()
            HStack(spacing: 8) {
                Text(name).font(.system(size: 15, weight: .semibold))
                Text(when).font(.system(size: 15)).foregroundStyle(BrickLook.soft)
            }
            .padding(.leading, 6)
        }
    }
}
