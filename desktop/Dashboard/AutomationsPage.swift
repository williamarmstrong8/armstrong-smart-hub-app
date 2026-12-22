import SwiftUI

struct RunnerFace: View {
    let automation: Automation
    var size: CGFloat = 44
    var body: some View {
        switch automation.runner {
        case .jarvis: Orb(agent: .jarvis, size: size)
        case .claude: Orb(agent: .claude, size: size)
        case .muse: Orb(agent: .muse, size: size)
        case .agent: AgentFace(agent: BoardAgent(id: automation.target ?? "", name: automation.targetName ?? "Agent"), size: size)
        case .notify: Image(systemName: "bell.fill").font(.system(size: size * 0.4)).foregroundStyle(.white).frame(width: size, height: size).background(Glass.accent, in: .circle)
        }
    }
}

/// The automations on the Smart Home page: the hub's own, then Home Assistant's.
struct AutomationsList: View {
    @EnvironmentObject private var desk: DeskModel
    @EnvironmentObject private var automations: AutomationsModel

    var body: some View {
        if let draft = automations.draft { AutomationEditor(saved: draft) }
        else if let all = automations.all {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 18) {
                    Label(automations.clockRunning ? "The clock is running on the Pi" : automations.error ?? "The Pi's clock has stopped", systemImage: automations.clockRunning ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(automations.clockRunning ? AnyShapeStyle(.secondary) : AnyShapeStyle(Glass.warn))
                    Spacer()
                    Toggle("Open this app at login", isOn: Binding(get: { automations.opensAtLogin }, set: { automations.opensAtLogin = $0 })).toggleStyle(.switch).controlSize(.mini)
                        .help("Agent texts and Claude jobs run through this app, so it has to be open.")
                }
                .font(.system(size: 12.5, weight: .medium)).padding(.horizontal, 6)
                if let e = automations.saveError { Label(e, systemImage: "exclamationmark.triangle").font(.system(size: 12.5)).foregroundStyle(Glass.bad).padding(.leading, 6) }
                if let w = desk.whereabouts { WherePanel(whereabouts: w) }
                heading("On a schedule", "The hub runs these")
                LazyVGrid(columns: Self.columns, spacing: Glass.gap) {
                    ForEach(all.sorted { ($0.next ?? .distantFuture) < ($1.next ?? .distantFuture) }) { a in
                        Button { automations.edit(a) } label: { AutomationTile(automation: a) }.buttonStyle(.plain)
                            .contextMenu {
                                Button("Run now") { automations.run(a) }
                                Button(a.paused ? "Resume" : "Pause") { automations.pause(a, !a.paused) }
                            }
                    }
                    Button { automations.edit(nil) } label: {
                        VStack(spacing: 10) {
                            Image(systemName: "plus").font(.system(size: 26, weight: .light))
                            Text("New automation").font(.system(size: 14, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 168).contentShape(.rect(cornerRadius: Glass.radius))
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
                    }
                    .buttonStyle(.plain)
                }
                heading("Around the house", "Home Assistant runs these: buttons, sensors and lights")
                if let house = automations.house {
                    if let e = automations.houseError { Label(e, systemImage: "wifi.exclamationmark").font(.system(size: 12.5)).foregroundStyle(Glass.warn).padding(.leading, 6) }
                    if house.isEmpty { Caption("Home Assistant has none yet.").padding(.leading, 6) }
                    LazyVGrid(columns: Self.columns, spacing: Glass.gap) {
                        ForEach(house) { a in
                            HouseTile(automation: a)
                                .contextMenu {
                                    Button("Run now") { automations.run(a) }
                                    Button(a.on ? "Turn off" : "Turn on") { automations.turn(a, on: !a.on) }
                                }
                        }
                    }
                } else { Quiet(error: automations.houseError).frame(height: 90).panel() }
                if !automations.runs.isEmpty {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Latest runs").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                        RunList(runs: Array(automations.runs.prefix(10)), named: true)
                    }
                    .panel()
                }
            }
        } else { Quiet(error: automations.error).frame(height: 120).panel() }
    }

    private static let columns = [GridItem(.adaptive(minimum: 270), spacing: Glass.gap, alignment: .top)]
    private func heading(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Caption(detail)
        }
        // On glass, or the photograph shows through the words.
        .padding(.horizontal, 16).padding(.vertical, 9).glassEffect(.regular, in: .capsule).padding(.top, 6)
    }
}

/// One of Home Assistant's. It's switched and run from here, and changed by asking Jarvis or in Home Assistant.
private struct HouseTile: View {
    let automation: HouseAutomation
    @EnvironmentObject private var automations: AutomationsModel
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "house.fill").font(.system(size: 15)).foregroundStyle(.white).frame(width: 38, height: 38)
                .background(automation.on ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.gray.opacity(0.6)), in: .circle)
            VStack(alignment: .leading, spacing: 3) {
                Text(automation.name).font(.system(size: 14.5, weight: .medium)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Caption(automations.houseStarted == automation.id ? "Running…" : !automation.on ? "Off" : automation.lastRan.map { "Ran \($0.ago)" } ?? "Hasn't run yet")
            }
            Spacer(minLength: 0)
            Toggle("On", isOn: Binding(get: { automation.on }, set: { automations.turn(automation, on: $0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                .accessibilityLabel("\(automation.name) is on")
        }
        .padding(18).frame(maxWidth: .infinity, minHeight: 84, alignment: .leading).contentShape(.rect(cornerRadius: Glass.radius))
        .opacity(automation.on ? 1 : 0.6)
        .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
        .help(automation.name)
    }
}

private struct AutomationTile: View {
    let automation: Automation
    @EnvironmentObject private var automations: AutomationsModel
    var body: some View {
        let runs = automations.runs(of: automation.id)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                RunnerFace(automation: automation)
                Spacer()
                Toggle("On", isOn: Binding(get: { !automation.paused }, set: { automations.pause(automation, !$0) })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .accessibilityLabel("\(automation.name) is on")
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(automation.name).font(.system(size: 16, weight: .medium)).lineLimit(1)
                Caption(automation.when)
            }
            HStack(spacing: 5) {
                ForEach(Array(runs.prefix(7).reversed())) { r in Circle().fill(RunList.color(r.state)).frame(width: 7, height: 7).help("\(RunList.word(r.state)), \(r.at.ago)") }
                if !runs.isEmpty { Spacer().frame(width: 3) }
                Caption(automation.paused ? "Paused" : automation.next.map { "Next \(Self.soon($0))" } ?? "Finished")
            }
        }
        .padding(20).frame(maxWidth: .infinity, minHeight: 168, alignment: .leading).contentShape(.rect(cornerRadius: Glass.radius))
        .opacity(automation.paused ? 0.6 : 1)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
    }
    static func soon(_ d: Date) -> String {
        let time = d.formatted(date: .omitted, time: .shortened), c = Calendar.current
        return c.isDateInToday(d) ? "today, \(time)" : c.isDateInTomorrow(d) ? "tomorrow, \(time)" : "\(d.formatted(.dateTime.weekday().month().day())), \(time)"
    }
}

private struct RunList: View {
    let runs: [AutomationRun]
    var named = false
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            ForEach(runs) { r in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(Self.color(r.state)).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(named ? "\(r.name): \(Self.word(r.state).lowercased())" : Self.word(r.state)).font(.system(size: 13.5, weight: .medium))
                        if let note = r.note { Text(note).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(4).textSelection(.enabled) }
                    }
                    Spacer()
                    Caption(r.at.ago)
                }
            }
        }
    }
    static func word(_ state: String) -> String {
        ["done": "Ran", "running": "Running", "waiting": "Waiting", "failed": "Failed", "missed": "Missed", "skipped": "Skipped"][state] ?? state.capitalized
    }
    static func color(_ state: String) -> Color {
        switch state {
        case "done": Glass.good
        case "failed", "missed": Glass.bad
        case "running", "waiting": Glass.warn
        default: .gray.opacity(0.5)
        }
    }
}

// MARK: The editor

private struct AutomationEditor: View {
    let saved: Automation
    @EnvironmentObject private var automations: AutomationsModel
    @EnvironmentObject private var board: BoardModel
    @EnvironmentObject private var desk: DeskModel
    @State private var confirming = false

    private var a: Binding<Automation> { Binding(get: { automations.draft ?? saved }, set: { automations.draft = $0 }) }

    var body: some View {
        let v = a.wrappedValue
        HStack(alignment: .top, spacing: Glass.gap) {
            VStack(alignment: .leading, spacing: 24) {
                group("Who does it") {
                    ScrollView(.horizontal) {
                        HStack(spacing: 10) {
                            who("Reminder", .notify); who("Jarvis", .jarvis); who("Claude", .claude); who("Muse", .muse)
                            ForEach(board.agents) { who($0.name, .agent, $0) }
                        }
                        .padding(2)
                    }
                    .scrollIndicators(.never)
                    Text(about(v)).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if v.runner == .claude {
                        Picker("Project", selection: Binding(get: { v.target ?? "" }, set: { p in a.wrappedValue.target = p; a.wrappedValue.targetName = desk.projects?.first { $0.path.path == p }?.name })) {
                            ForEach(desk.projects ?? []) { Text($0.name).tag($0.path.path) }
                        }
                        .fixedSize()
                    }
                }
                group(v.runner == .notify ? "What to say" : "What to do") {
                    TextField(hint(v), text: a.prompt, axis: .vertical).lineLimit(4...12).textFieldStyle(.plain).font(.system(size: 15))
                        .padding(14).background(.primary.opacity(0.055), in: .rect(cornerRadius: 16))
                    TextField("Name (optional)", text: a.name).textFieldStyle(.plain).font(.system(size: 14))
                        .padding(.horizontal, 14).padding(.vertical, 10).background(.primary.opacity(0.055), in: .rect(cornerRadius: 14))
                }
            }
            .panel(26)

            VStack(spacing: Glass.gap) {
                VStack(alignment: .leading, spacing: 22) {
                    group("When") { when(v) }
                    group("Tell me") {
                        Picker("Tell me", selection: a.tell) { Text("Notification").tag("push"); Text("Text").tag("text"); if v.runner != .notify { Text("Only problems").tag("none") } }.pickerStyle(.segmented).labelsHidden()
                    }
                    group("If it can't run on time") {
                        Picker("Run it up to", selection: a.lateMinutes) {
                            ForEach([(30, "30 minutes late"), (60, "1 hour late"), (360, "6 hours late"), (1440, "1 day late")], id: \.0) { Text($0.1).tag($0.0) }
                            if ![30, 60, 360, 1440].contains(v.lateMinutes) { Text("\(v.lateMinutes) minutes late").tag(v.lateMinutes) }
                        }
                        .fixedSize()
                        Text("After that it's skipped and you're told.").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    }
                    if let e = automations.saveError { Text(e).font(.system(size: 12.5)).foregroundStyle(Glass.bad) }
                    HStack(spacing: 10) {
                        Button(automations.saving ? "Saving…" : v.id == nil ? "Schedule it" : "Save") { automations.save() }.buttonStyle(.glassProminent).tint(Glass.accent).disabled(!ready(v) || automations.saving)
                        if v.id != nil {
                            Button("Run now") { automations.run(v) }.buttonStyle(.glass)
                            Spacer()
                            Button("Delete", role: .destructive) { confirming = true }.buttonStyle(.glass)
                                .confirmationDialog("Delete “\(v.name)”?", isPresented: $confirming) { Button("Delete", role: .destructive) { automations.delete(v) } }
                        }
                    }
                    .controlSize(.large)
                }
                .panel(26)
                let runs = automations.runs(of: v.id)
                if v.id != nil, !runs.isEmpty { VStack(alignment: .leading, spacing: 14) { title("History"); RunList(runs: Array(runs.prefix(8))) }.panel(26) }
            }
            .frame(maxWidth: 460)
        }
    }

    private func title(_ t: String) -> some View { Text(t).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).accessibilityAddTraits(.isHeader) }
    private func group(_ t: String, @ViewBuilder _ content: () -> some View) -> some View { VStack(alignment: .leading, spacing: 12) { title(t); content() } }

    private func who(_ name: String, _ runner: Automation.Runner, _ agent: BoardAgent? = nil) -> some View {
        let v = a.wrappedValue, on = v.runner == runner && (agent == nil || v.target == agent?.id)
        return Button {
            a.wrappedValue.runner = runner
            if runner == .notify, v.tell == "none" { a.wrappedValue.tell = "push" }
            a.wrappedValue.target = agent?.id ?? (runner == .claude ? desk.projects?.first?.path.path : nil)
            a.wrappedValue.targetName = agent?.name ?? (runner == .claude ? desk.projects?.first?.name : nil)
        } label: {
            VStack(spacing: 8) {
                RunnerFace(automation: Automation(runner: runner, target: agent?.id, targetName: agent?.name), size: 44)
                Text(name).font(.system(size: 12, weight: .medium)).lineLimit(1)
            }
            .frame(width: 84).padding(.vertical, 12).contentShape(.rect(cornerRadius: 18))
            .background(.primary.opacity(on ? 0.1 : 0.03), in: .rect(cornerRadius: 18))
            .overlay { if on { RoundedRectangle(cornerRadius: 18).strokeBorder(Glass.accent, lineWidth: 2) } }
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
    }

    private func about(_ v: Automation) -> String {
        switch v.runner {
        case .notify: "Sent as you write it. Runs on the Pi, so it doesn't need this Mac."
        case .jarvis: "Lights, music, TV and weather. Runs on the Pi, so it doesn't need this Mac."
        case .claude: "Works in one project with your usual permissions. Runs when this Mac is awake and the app is open."
        case .muse: "Asks Muse in your chat with it, waits for the answer and logs it. {where} becomes where you are and the time there. Runs when this Mac is awake and the app is open."
        case .agent: "Texts \(v.targetName ?? "the agent") from your number. Runs when this Mac is awake and the app is open."
        }
    }
    private func hint(_ v: Automation) -> String {
        switch v.runner {
        case .notify: "Take the trash out"
        case .jarvis: "Turn off every light and tell me tomorrow's weather"
        case .claude: "Check for failing tests and tell me what broke"
        case .muse: "Check my calendar for today and tell me what clashes"
        case .agent: "Send me anything urgent from my inbox"
        }
    }
    private func ready(_ v: Automation) -> Bool {
        !v.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (v.schedule.type != "weekly" || v.schedule.days?.isEmpty == false) && ([.notify, .jarvis, .muse].contains(v.runner) || v.target != nil)
    }

    @ViewBuilder private func when(_ v: Automation) -> some View {
        Picker("When", selection: Binding(get: { v.schedule.type }, set: { type in
            let hour = Calendar.current.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
            switch type {
            case "every": a.wrappedValue.schedule = .init(type: type, days: nil, time: nil, minutes: 60, from: hour.timeIntervalSince1970 * 1000)
            case "once": a.wrappedValue.schedule = .init(type: type, days: nil, time: nil, at: hour.timeIntervalSince1970 * 1000)
            default: a.wrappedValue.schedule = .init()
            }
        })) { Text("On days").tag("weekly"); Text("Every so often").tag("every"); Text("Once").tag("once") }
            .pickerStyle(.segmented).labelsHidden()

        switch v.schedule.type {
        case "every":
            Picker("Every", selection: Binding(get: { v.schedule.minutes ?? 60 }, set: { a.wrappedValue.schedule.minutes = $0 })) {
                ForEach([(15, "15 minutes"), (30, "30 minutes"), (60, "hour"), (120, "2 hours"), (240, "4 hours"), (480, "8 hours"), (720, "12 hours")], id: \.0) { Text($0.1).tag($0.0) }
            }
            .fixedSize()
            moment("Starting", \.from)
        case "once": moment("At", \.at)
        default:
            HStack(spacing: 6) {
                ForEach(0..<7, id: \.self) { d in
                    let on = v.schedule.days?.contains(d) == true
                    Button {
                        var days = Set(v.schedule.days ?? [])
                        if on { days.remove(d) } else { days.insert(d) }
                        a.wrappedValue.schedule.days = days.sorted()
                    } label: {
                        Text(Calendar.current.veryShortWeekdaySymbols[d]).font(.system(size: 13, weight: .semibold)).foregroundStyle(on ? .white : .primary)
                            .frame(width: 36, height: 36).background(on ? AnyShapeStyle(Glass.accent) : AnyShapeStyle(.primary.opacity(0.07)), in: .circle).contentShape(.circle)
                    }
                    .buttonStyle(.plain).accessibilityLabel(Calendar.current.weekdaySymbols[d]).accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            HStack(spacing: 12) {
                DatePicker("At", selection: Binding(get: { Automation.clock(v.schedule.time ?? "08:00") }, set: { a.wrappedValue.schedule.time = Automation.time($0) }), displayedComponents: .hourAndMinute).fixedSize()
                Picker("Zone", selection: Binding(get: { v.local == true ? "" : v.timeZone }, set: { a.wrappedValue.local = $0.isEmpty; if !$0.isEmpty { a.wrappedValue.timeZone = $0 } })) {
                    Text("Wherever I am").tag("")
                    ForEach(zones(v), id: \.self) { Text("\(Automation.city($0)) time").tag($0) }
                }
                .labelsHidden().fixedSize()
            }
        }
    }
    /// Here, home, and whatever it was made in.
    private func zones(_ v: Automation) -> [String] {
        [TimeZone.current.identifier, "America/New_York", v.timeZone].reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
    private func moment(_ label: String, _ key: WritableKeyPath<Automation.When, Double?>) -> some View {
        DatePicker(label, selection: Binding(get: { Date(timeIntervalSince1970: (a.wrappedValue.schedule[keyPath: key] ?? 0) / 1000) }, set: { a.wrappedValue.schedule[keyPath: key] = $0.timeIntervalSince1970 * 1000 })).fixedSize()
    }
}
