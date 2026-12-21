import SwiftUI

/// The dashboard's look: Liquid Glass over one photograph, one accent, system type.
enum Glass {
    static let radius: CGFloat = 30
    static let gap: CGFloat = 16
    static let gutter: CGFloat = 32
    static let maxWidth: CGFloat = 1480
    static let open = Animation.spring(response: 0.46, dampingFraction: 0.86)

    /// The lit rock in the photograph. The one accent, for data and what's active.
    static let accent = Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0.95, green: 0.56, blue: 0.36, alpha: 1) : NSColor(srgbRed: 0.76, green: 0.34, blue: 0.16, alpha: 1) })
    static let good = Color(nsColor: .systemGreen)
    static let warn = Color(nsColor: .systemOrange)
    static let bad = Color(nsColor: .systemRed)

    static func image(_ name: String) -> Image {
        images[name].map(Image.init(nsImage:)) ?? Image(systemName: "photo")
    }
    private static let images: [String: NSImage] = Dictionary(uniqueKeysWithValues:
        ["background", "Pi4Board", "Pi5Board", "CardSapphireReserve", "CardVentureX", "CardBlueCashPreferred", "CardDiscoverIt"].compactMap { name in
            (Bundle.main.url(forResource: name, withExtension: name == "background" ? "jpg" : "png")).flatMap(NSImage.init(contentsOf:)).map { (name, $0) }
        })
}

struct Backdrop: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        GeometryReader { geo in
            Glass.image("background").resizable().scaledToFill()
                .frame(width: geo.size.width, height: geo.size.height).clipped()
                .overlay(Color(hex: 0x0A131F).opacity(scheme == .dark ? 0.68 : 0))
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

extension View {
    /// A static panel of glass on a page.
    func panel(_ padding: CGFloat = 22) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .glassEffect(.regular, in: .rect(cornerRadius: Glass.radius))
    }
}

// MARK: The grid

/// How many cells a card covers.
struct CardSpan: LayoutValueKey { static let defaultValue = 1 }

/// A bento grid: cards of one or two columns, placed in the first gap they fit.
struct Bento: Layout {
    let columns: Int
    let rowHeight: CGFloat
    var gap = Glass.gap

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = CGFloat(cells(subviews).map(\.row).max().map { $0 + 1 } ?? 0)
        return CGSize(width: proposal.width ?? 900, height: rows * rowHeight + max(0, rows - 1) * gap)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let unit = (bounds.width - CGFloat(columns - 1) * gap) / CGFloat(columns)
        for (view, cell) in zip(subviews, cells(subviews)) {
            let size = ProposedViewSize(width: unit * CGFloat(cell.span) + gap * CGFloat(cell.span - 1), height: rowHeight)
            view.place(at: CGPoint(x: bounds.minX + CGFloat(cell.column) * (unit + gap), y: bounds.minY + CGFloat(cell.row) * (rowHeight + gap)), proposal: size)
        }
    }

    private func cells(_ views: Subviews) -> [(row: Int, column: Int, span: Int)] {
        var taken = Set<Int>()
        return views.map { view in
            let span = min(view[CardSpan.self], columns)
            var at = 0
            while at % columns + span > columns || (at..<at + span).contains(where: taken.contains) { at += 1 }
            taken.formUnion(at..<at + span)
            return (at / columns, at % columns, span)
        }
    }
}

// MARK: A card

/// One thing in your life as a pane of glass. Clicking it opens its page.
struct Card<Content: View>: View {
    let page: Page
    var span = 1
    @ViewBuilder var content: Content
    @EnvironmentObject private var desk: DeskModel
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var hovering = false
    @State private var frame = CGRect.zero
    @State private var window = CGSize(width: 1, height: 1)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(page.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "arrow.up.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                    .opacity(hovering ? 1 : 0)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(20)
        .contentShape(.rect(cornerRadius: Glass.radius))
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Glass.radius))
        .scaleEffect(hovering && !still ? 1.012 : 1)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: hovering)
        .onHover { hovering = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("window")) } action: { frame = $0 }
        .onGeometryChange(for: CGSize.self) { $0.bounds(of: .named("window"))?.size ?? CGSize(width: 1, height: 1) } action: { window = $0 }
        .onTapGesture(perform: open)
        .layoutValue(key: CardSpan.self, value: span)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(page.title)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }

    private func open() {
        desk.open(page, from: UnitPoint(x: frame.midX / max(1, window.width), y: frame.midY / max(1, window.height)))
    }
}

// MARK: Pieces

struct Hero: View {
    let text: String
    var size: CGFloat = 40
    var body: some View {
        Text(text).font(.system(size: size, weight: .light)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            .contentTransition(.numericText())
    }
}

struct Caption: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1) }
}

/// What a card or page says when it has nothing to show, and why.
struct Quiet: View {
    let error: String?
    var waiting = "Loading…"
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error {
                Label("Not available", systemImage: "wifi.exclamationmark").font(.system(size: 14, weight: .medium))
                Text(error).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(3)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(waiting)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

struct Ring<Center: View>: View {
    let value: Double
    var width: CGFloat = 9
    var color = Glass.accent
    @ViewBuilder var center: Center
    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.1), lineWidth: width)
            Circle().trim(from: 0, to: max(0.001, min(1, value)))
                .stroke(color, style: StrokeStyle(lineWidth: width, lineCap: .round)).rotationEffect(.degrees(-90))
            center
        }
        .padding(width / 2)
        .animation(.easeOut(duration: 0.6), value: value)
    }
}

/// A living dot for an agent: still when it's idle, turning while it works.
struct Orb: View {
    let agent: DeskModel.Agent
    var working = false
    var size: CGFloat = 40
    @Environment(\.accessibilityReduceMotion) private var still

    private var colors: [Color] {
        switch agent {
        case .jarvis: [Color(hex: 0x5AA9E6), Color(hex: 0xBFE3F7), Color(hex: 0x2F6FB0), Color(hex: 0x5AA9E6)]
        case .claude: [Color(hex: 0xD97757), Color(hex: 0xF6CDB6), Color(hex: 0xB4522F), Color(hex: 0xD97757)]
        case .muse: [Color(hex: 0xA58BD6), Color(hex: 0xE6DBF7), Color(hex: 0x6B4FA3), Color(hex: 0xA58BD6)]
        case .instinct: [Color(hex: 0xE0A93B), Color(hex: 0xF8E6B8), Color(hex: 0xA87415), Color(hex: 0xE0A93B)]
        case .team: [Color(hex: 0x6F9E8B), Color(hex: 0xD3E6DC), Color(hex: 0x3F6B5A), Color(hex: 0x6F9E8B)]
        case .builder: [Color(hex: 0x6E7F8D), Color(hex: 0xD5DEE5), Color(hex: 0x3F4E5B), Color(hex: 0x6E7F8D)]
        }
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !working || still)) { context in
            Circle()
                .fill(AngularGradient(colors: colors, center: .center,
                                      angle: .degrees(working ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3) * 120 : 40)))
                .blur(radius: size * 0.09)
                .overlay(Circle().fill(RadialGradient(colors: [.white.opacity(0.75), .clear], center: .init(x: 0.32, y: 0.26), startRadius: 0, endRadius: size * 0.42)))
                .clipShape(Circle())
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct ProjectIcon: View {
    let project: Project
    var size: CGFloat = 52
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                // Its initial, on a slate that stays the same for the same project.
                LinearGradient(colors: [Color(hue: 0.58, saturation: 0.22, brightness: shade + 0.2), Color(hue: 0.6, saturation: 0.34, brightness: shade)],
                               startPoint: .top, endPoint: .bottom)
                Text(project.name.prefix(1)).font(.system(size: size * 0.46, weight: .medium)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size * 0.235))
        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
        .task(id: project.icon) {
            guard let url = project.icon else { image = nil; return }
            image = await Task.detached { NSImage(contentsOf: url) }.value
        }
        .accessibilityHidden(true)
    }
    private var shade: Double { 0.36 + Double(project.id.unicodeScalars.reduce(0) { $0 &+ Int($1.value) } % 5) * 0.06 }
}

struct Poster: View {
    let url: URL?
    var width: CGFloat
    var body: some View {
        AsyncImage(url: url, transaction: Transaction(animation: .easeOut(duration: 0.25))) { phase in
            if let image = phase.image { image.resizable().scaledToFill() } else { Rectangle().fill(.primary.opacity(0.08)) }
        }
        .frame(width: width, height: width * 1.5)
        .clipShape(.rect(cornerRadius: width * 0.1))
        .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
    }
}

struct RoundButton: View {
    let symbol: String
    let label: String
    var size: CGFloat = 38
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size * 0.38, weight: .semibold)).frame(width: size, height: size).contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .help(label)
        .accessibilityLabel(label)
    }
}

extension Double {
    /// Whole dollars, or dots while amounts are hidden.
    func money(hidden: Bool, cents: Bool = false) -> String {
        hidden ? "••••" : formatted(.currency(code: "USD").precision(.fractionLength(cents ? 2 : 0)))
    }
}

extension Date {
    var ago: String {
        if timeIntervalSinceNow > -60 { return "just now" }
        return formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}
