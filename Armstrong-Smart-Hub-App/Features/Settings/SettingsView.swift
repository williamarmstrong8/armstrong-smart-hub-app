import SwiftUI

struct SettingsView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    /// The demo switch as set here; it takes effect on the next launch.
    @State private var demo = Demo.isOn
    @State private var restartAsk = false

    var body: some View {
        NavigationStack {
            GlassForm {
                if let user = session.user {
                    GlassSection("Signed in") {
                        LabeledContent("Name", value: user.name)
                        LabeledContent("Email", value: user.email)
                    }
                }
                GlassSection("Hub") {
                    LabeledContent("Address", value: session.serverURL?.host() ?? "Not set")
                    if let url = session.webURL("/") {
                        Button("Open the hub in Safari") { openURL(url) }
                    }
                }
                if let url = session.webURL("/calendar") {
                    GlassSection {
                        Button("Reconnect Google Calendar", systemImage: "arrow.triangle.2.circlepath") { openURL(url) }
                    } header: {
                        Text("Google Calendar")
                    } footer: {
                        Text("Opens the hub's Calendar page in Safari, where Google is linked. Reconnect to let Jarvis add events.")
                    }
                }
                ICloudSyncSettings()
                PhoneFeaturesSettings()
                BrainSettings()
                if UIDevice.current.userInterfaceIdiom == .pad {
                    WakeRecordingSettings()
                }
                GlassSection {
                    NavigationLink {
                        TestFeaturesView()
                    } label: {
                        Label("Test features", systemImage: "testtube.2")
                    }
                } footer: {
                    Text("Set off check-ins, briefings, Health, places and background refresh now, to see how they work.")
                }
                #if DEBUG
                GlassSection {
                    Toggle(isOn: Binding(get: { demo }, set: { on in
                        demo = on
                        Demo.setOnAtNextLaunch(on)
                        restartAsk = on != Demo.isOn
                    })) {
                        Label("Demo mode", systemImage: "play.rectangle")
                    }
                } footer: {
                    Text(Demo.isOn
                         ? "Showing made-up data. Turn off and restart to get your own back; nothing of yours was changed."
                         : "Swaps everything for made-up data, for showing the app or filming it. Nothing reaches the hub, the watch or your saved data. Takes effect after a restart.")
                }
                #endif
                GlassSection {
                    Button("Sign out", role: .destructive) {
                        Task {
                            await session.signOut()
                            dismiss()
                        }
                    }
                }
            }
            .alert(demo ? "Restart into demo mode?" : "Restart to leave demo mode?", isPresented: $restartAsk) {
                Button("Restart now") { Demo.restart() }
                Button("Later", role: .cancel) {}
            } message: {
                Text("The app closes; open it again from the Home Screen.")
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

/// The wall's wake-word recordings, kept on this iPad to train Jarvis on your voice.
private struct WakeRecordingSettings: View {
    @State private var on = WakeRecorder.isEnabled
    @State private var summary = WakeRecorder.summary()

    var body: some View {
        GlassSection {
            Toggle(isOn: Binding(get: { on }, set: { value in
                on = value
                WakeRecorder.isEnabled = value
            })) {
                Label("Record wake-word moments", systemImage: "waveform.badge.mic")
            }
            LabeledContent("Saved", value: "\(summary.clips) clips, \(summary.megabytes) MB")
            NavigationLink {
                TeachVoiceView()
            } label: {
                Label("Teach Jarvis your voice", systemImage: "person.wave.2")
            }
            LabeledContent("Wake model", value: FileManager.default.fileExists(atPath: WakeWordDetector.customModelURL.path) ? "Trained on your voice" : "Stock")
        } header: {
            Text("Jarvis training")
        } footer: {
            Text("Keeps a few seconds of audio each time Jarvis wakes, nearly wakes, or is opened by hand, and a short sample of the room every 20 minutes. Conversations aren't recorded. It all stays on this iPad, in Files under On My iPad › Armstrong-Smart-Hub › WakeClips.")
        }
        .onAppear { summary = WakeRecorder.summary() }
    }
}

/// Records William saying "Jarvis" and "Hey Jarvis", one clip each, for train_wake.py.
private struct TeachVoiceView: View {
    private static let perWord = 20
    private enum Step: Equatable { case ready, prompt(String, Int), saved, done }

    @State private var step: Step = .ready
    @State private var counts = WakeRecorder.enrolled()
    @State private var hearing = true
    @State private var run: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            switch step {
            case .ready:
                Text("Say each phrase when it shows, the way you'd say it to the wall.")
                    .font(.title2).multilineTextAlignment(.center)
                Text("20 of each. Move around: a few from the couch, a few quiet, a few with the TV on.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Start") { start() }.buttonStyle(.borderedProminent).controlSize(.large)
            case .prompt(let phrase, let n):
                Text(phrase).font(.system(size: 64, weight: .semibold)).transition(.scale.combined(with: .opacity))
                Text("\(n) of \(Self.perWord)").foregroundStyle(.secondary)
            case .saved:
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
            case .done:
                Text("Done").font(.largeTitle.weight(.semibold))
                Text("Copy WakeClips to your Mac and run the training script (scripts/wake-train).")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            if !hearing {
                Label("The microphone isn't listening. Close Settings, wait for the dashboard, and try again.", systemImage: "mic.slash")
                    .foregroundStyle(.orange).multilineTextAlignment(.center)
            }
            Spacer()
            Text("Recorded so far: \(counts.jarvis) \"Jarvis\", \(counts.hey) \"Hey Jarvis\"").font(.footnote).foregroundStyle(.secondary)
        }
        .padding(40)
        .animation(.spring(duration: 0.3), value: step)
        .navigationTitle("Teach Jarvis your voice")
        .onAppear {
            WakeRecorder.shared.setEnrolling(true)
            hearing = WakeRecorder.shared.isHearing
        }
        .onDisappear {
            run?.cancel()
            WakeRecorder.shared.setEnrolling(false)
        }
    }

    private func start() {
        run?.cancel()
        run = Task {
            for (phrase, kind) in [("Jarvis", "enroll-jarvis"), ("Hey Jarvis", "enroll-hey")] {
                for n in 1...Self.perWord {
                    hearing = WakeRecorder.shared.isHearing
                    step = .prompt(phrase, n)
                    WakeRecorder.shared.enroll(kind)
                    try? await Task.sleep(for: .seconds(2.9))
                    if Task.isCancelled { return }
                    step = .saved
                    counts = WakeRecorder.enrolled()
                    try? await Task.sleep(for: .seconds(0.8))
                    if Task.isCancelled { return }
                }
            }
            step = .done
        }
    }
}

/// Where iCloud sync between the phone and the wall stands.
private struct ICloudSyncSettings: View {
    @State private var sync = LocalSync.shared

    var body: some View {
        GlassSection {
            LabeledContent("Status", value: statusText)
            if sync.pending > 0 { LabeledContent("Waiting to send", value: "\(sync.pending)") }
            Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { Task { await sync.syncNow() } }
        } header: {
            Text("iCloud sync")
        } footer: {
            Text("Keeps the phone and the wall the same: money, habits, to-dos, drinks, diet, workouts, check-ins and Jarvis's memory. Encrypted so only your devices can read it. Watch readings by the minute and settings stay on each device.")
        }
    }

    private var statusText: String {
        switch sync.status {
        case .off(let why): why
        case .syncing: "Syncing…"
        case .upToDate(let at): "Up to date, \(at.formatted(date: .omitted, time: .shortened))"
        case .failed(let why): why
        }
    }
}
