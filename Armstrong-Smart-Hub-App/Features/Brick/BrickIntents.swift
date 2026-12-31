import AppIntents

#if os(iOS)
// Lets a Shortcuts automation stand in for the in-app scan: "When NFC tag is scanned" → "Tap Brick tag",
// set to Run Immediately, bricks or unbricks without opening the app.

/// A registered tag, as Shortcuts sees it.
struct BrickTagEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Brick tag"
    static let defaultQuery = BrickTagQuery()

    var id: String
    var name: String
    var mode: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(mode)")
    }

    @MainActor init(_ tag: BrickTag, store: BrickStore) {
        id = tag.id
        name = tag.name
        mode = store.profile(for: tag)?.name ?? "No mode"
    }
}

struct BrickTagQuery: EntityQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [BrickTagEntity] {
        let store = BrickStore.shared
        return store.tags.filter { identifiers.contains($0.id) }.map { BrickTagEntity($0, store: store) }
    }

    @MainActor func suggestedEntities() async throws -> [BrickTagEntity] {
        let store = BrickStore.shared
        return store.tags.map { BrickTagEntity($0, store: store) }
    }
}

/// Does what tapping the tag in the app does: starts its mode, or ends the Brick if it's allowed to.
struct TapBrickTagIntent: AppIntent {
    static let title: LocalizedStringResource = "Tap Brick tag"
    static let description = IntentDescription("Starts the tag's mode, or unbricks if that tag can end the running Brick.")

    @Parameter(title: "Tag") var tag: BrickTagEntity

    static var parameterSummary: some ParameterSummary { Summary("Tap \(\.$tag)") }

    init() {}

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let (_, text) = BrickStore.shared.handleTag(tag.id)
        return .result(dialog: "\(text)")
    }
}

/// A Brick mode, as Shortcuts and Focus settings see it.
struct BrickModeEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Brick mode"
    static let defaultQuery = BrickModeQuery()

    var id: UUID
    var name: String
    var dumbPhone: Bool

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: dumbPhone ? "Dumb Phone" : "Blocks chosen apps")
    }

    init(_ p: BrickProfile) {
        id = p.id
        name = p.name
        dumbPhone = p.allowList
    }
}

struct BrickModeQuery: EntityQuery {
    @MainActor func entities(for identifiers: [UUID]) async throws -> [BrickModeEntity] {
        BrickStore.shared.profiles.filter { identifiers.contains($0.id) }.map(BrickModeEntity.init)
    }

    @MainActor func suggestedEntities() async throws -> [BrickModeEntity] {
        // Dumb Phone modes first: that's what a Focus is usually for.
        BrickStore.shared.profiles.sorted { $0.allowList && !$1.allowList }.map(BrickModeEntity.init)
    }
}

/// Settings → Focus → (a Focus) → Add Filter → Armstrong Hub: turning that Focus on starts the mode,
/// and turning it off ends it, unless the mode is strict (then its tag still has to).
/// iOS runs this again with no mode when the Focus ends.
struct BrickFocusFilter: SetFocusFilterIntent {
    static let title: LocalizedStringResource = "Brick mode"
    static let description: IntentDescription? = IntentDescription("Starts a Brick mode, like Dumb Phone, while this Focus is on.")

    @Parameter(title: "Mode") var mode: BrickModeEntity?

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(mode?.name ?? "No mode")", subtitle: "Brick")
    }

    init() {}

    @MainActor func perform() async throws -> some IntentResult {
        _ = BrickStore.shared.focusFilter(mode?.id)
        return .result()
    }
}

/// Starts or ends Dumb Phone from Shortcuts or a Control Center button.
struct ToggleDumbPhoneIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Dumb Phone"
    static let description = IntentDescription("Turns the Dumb Phone mode on, or off if it isn't strict.")

    init() {}

    @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = BrickStore.shared
        guard let p = store.dumbPhoneProfile else { return .result(dialog: "Set up Dumb Phone in Brick first.") }
        if store.isOn(p.id) {
            guard !p.strict else { return .result(dialog: "\(p.name) is strict. Tap its tag to end it.") }
            return .result(dialog: "\(store.unlockFromShortcut(p.id))")
        }
        return .result(dialog: "\(store.focusFilter(p.id))")
    }
}

/// Instagram without Reels (InstagramPage.swift), for a Home Screen icon of its own.
struct OpenInstagramIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Instagram without Reels"
    static let description = IntentDescription("Opens the Brick's Instagram page.")
    static let openAppWhenRun = true

    init() {}

    @MainActor func perform() async throws -> some IntentResult {
        await InstagramLauncher.shared.openWhenReady()
        return .result()
    }
}

struct BrickShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: TapBrickTagIntent(),
                    phrases: ["Tap \(\.$tag) in \(.applicationName)", "Brick with \(\.$tag) in \(.applicationName)"],
                    shortTitle: "Tap Brick tag",
                    systemImageName: "wave.3.right")
        // An app has one shortcuts provider, so habits' NFC tap lives here too (HabitIntents.swift).
        AppShortcut(intent: LogHabitIntent(),
                    phrases: ["Log \(\.$habit) in \(.applicationName)", "Log a habit in \(.applicationName)"],
                    shortTitle: "Log habit",
                    systemImageName: "checkmark.circle")
        AppShortcut(intent: ToggleDumbPhoneIntent(),
                    phrases: ["Toggle Dumb Phone in \(.applicationName)", "Dumb Phone in \(.applicationName)"],
                    shortTitle: "Dumb Phone",
                    systemImageName: "candybarphone")
        AppShortcut(intent: OpenInstagramIntent(),
                    phrases: ["Open Instagram in \(.applicationName)"],
                    shortTitle: "Instagram, no Reels",
                    systemImageName: "camera")
    }
}
#endif
