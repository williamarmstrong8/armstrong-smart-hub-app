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
            step(6, "Start it from anywhere",
                 "Shortcuts has Toggle Dumb Phone, so you can put it on the Action button or in Control Center. Or schedule it on Schedules.")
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
