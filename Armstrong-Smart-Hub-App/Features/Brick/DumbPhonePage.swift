import SwiftUI

#if os(iOS)
// Dumb Phone: a Brick mode that blocks everything but a few apps, plus the one-time setup iOS
// won't let an app do itself (home screen page, Focus, grayscale).

struct DumbPhonePage: View {
    let store: BrickStore
    @Binding var path: [BrickRoute]

    private var profile: BrickProfile? { store.dumbPhoneProfile }

    var body: some View {
        BrickPage(title: "Dumb Phone") {
            BrickCard {
                Text("Every app and site is blocked except the few you keep. Your home screen becomes plain words on black.")
                    .font(.system(size: 17)).foregroundStyle(BrickLook.soft)
            }

            BrickCard(padding: 0) {
                VStack(spacing: 0) {
                    if let p = profile {
                        NavigationLink(value: BrickRoute.mode(p.id)) {
                            BrickRow(icon: "candybarphone", title: p.name,
                                     value: store.isOn(p.id) ? "On"
                                         : p.blockedCount == 0 ? "Pick apps" : "Allows \(p.blockedCount)")
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button { path.append(.mode(store.addDumbPhone())) } label: {
                            BrickRow(icon: "plus", title: "Make the Dumb Phone mode", value: nil, dot: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.isBlocking)
                    }
                }
                .padding(.horizontal, 24)
            }

            BrickCard {
                Toggle(isOn: Binding(get: { store.switchesFocus }, set: { store.switchesFocus = $0 })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Switch the Dumb Focus too").font(.system(size: 18))
                        Text("Bricking or unbricking Dumb Phone in the app runs your \(BrickStore.focusOnShortcut) or \(BrickStore.focusOffShortcut) shortcut, so the home screen changes with it. Shortcuts flashes up for a moment. Make the shortcuts first (step 6).")
                            .font(.system(size: 15)).foregroundStyle(BrickLook.soft)
                    }
                }
                .tint(BrickLook.bar)
            }

            step(1, "Pick what stays open",
                 "Open the mode and choose Apps that stay open. Phone and Settings are never blocked. Tie it to a tag on My Bricks if you want a tap to start it.")
            step(2, "Make a Dumb Focus",
                 "Settings → Focus → + → Custom, name it Dumb. Under Filters, add Armstrong Hub → Brick mode → Dumb Phone. Turning the Focus on now starts the mode; turning it off ends it unless the mode is strict.")
            step(3, "Give it one home screen page",
                 "Long-press the home screen, add a blank page, and put the Dumb Phone clock (small or medium) and Dumb Phone apps (large) widgets on it. Hold the apps widget → Edit Widget to choose up to eight. Use a plain black wallpaper.")
            step(4, "Show only that page",
                 "Back in the Dumb Focus: Customize Screens → Home Screen → pick only that page. Turn on Hide Notification Badges too.")
            step(5, "Go gray",
                 "Shortcuts → Automation → + → Focus → Dumb, When Turning On, Run Immediately → Set Color Filters On. Add a second one for When Turning Off → Off. Color Filters must be set to Grayscale in Accessibility → Display & Text Size.")
            step(6, "Let bricking switch the Focus",
                 "iOS doesn't let apps turn a Focus on, but Shortcuts can. In Shortcuts make one called \(BrickStore.focusOnShortcut) with a single Set Focus → Dumb → Turn On action, and one called \(BrickStore.focusOffShortcut) with Set Focus → Dumb → Turn Off. Then turn on Switch the Dumb Focus too, above.")
            step(7, "Tags and schedules outside the app",
                 "A tag tapped through a Shortcuts automation, or a schedule, runs while the app is closed, and iOS won't let it open Shortcuts. For a tag, add Set Focus → Dumb → Toggle to the tag's automation. Easiest of all: start Dumb Phone from the Focus (Control Center or the Action button), since the Focus starts the mode.")
        }
    }

    private func step(_ n: Int, _ title: String, _ detail: String) -> some View {
        BrickCard {
            HStack(alignment: .top, spacing: 16) {
                Text("\(n)").font(.system(size: 22, weight: .light)).monospacedDigit().frame(width: 22)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title).font(.system(size: 18))
                    Text(detail).font(.system(size: 15)).foregroundStyle(BrickLook.soft)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
#endif
