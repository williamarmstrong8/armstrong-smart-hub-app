import PhotosUI
import SwiftUI
import UIKit
import VisionKit

// MARK: Scanner

/// The camera, full screen, reading the first barcode or QR code it sees. Typing the
/// number under a barcode works too, for when the camera can't.
struct SnackScanner: View {
    @Environment(\.dismiss) private var dismiss
    var onCode: (String) -> Void
    @State private var typed = ""
    @State private var typing = false

    private var canScan: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if canScan {
                CodeScannerView { code in
                    onCode(code)
                    dismiss()
                }
                .ignoresSafeArea()
            } else {
                Text("The camera isn't available. Allow it for the app in Settings, or type the code.")
                    .font(.body).foregroundStyle(.white.opacity(0.8)).multilineTextAlignment(.center).padding(32)
            }
            VStack(spacing: 0) {
                HStack {
                    Text("Scan an office snack").font(.headline).foregroundStyle(.white)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 40, height: 40).glassGlare(.regular.interactive(), in: .circle)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                }
                .padding(.horizontal, 20).padding(.top, 12)
                Spacer()
                VStack(spacing: 12) {
                    Text("Point at its QR code or barcode").font(.subheadline.weight(.medium)).foregroundStyle(.white)
                    if typing {
                        HStack(spacing: 10) {
                            TextField("Code", text: $typed)
                                .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never)
                                .submitLabel(.done).onSubmit(submitTyped)
                                .padding(.horizontal, 16).frame(minHeight: 48)
                                .glassGlare(.regular, in: .capsule)
                            Button("Use", action: submitTyped).font(.body.weight(.semibold)).foregroundStyle(.white)
                                .disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    } else {
                        Button { typing = true } label: {
                            Label("Type the code", systemImage: "keyboard").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 18).frame(minHeight: 44).glassGlare(.regular.interactive(), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
        }
        .onAppear { if !canScan { typing = true } }
    }

    private func submitTyped() {
        let code = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        onCode(code)
        dismiss()
    }
}

/// VisionKit's live scanner, for QR codes and the barcodes on packaging.
private struct CodeScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode()], qualityLevel: .balanced,
                                                recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                                isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        controller.stopScanning()
    }

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode) }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Void
        private var done = false
        init(onCode: @escaping (String) -> Void) { self.onCode = onCode }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !done else { return }
            for item in items {
                if case let .barcode(code) = item, let text = code.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    done = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    scanner.stopScanning()
                    onCode(text)
                    return
                }
            }
        }
    }
}

/// The camera, for one photo of a label.
struct CameraPicker: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    var onImage: (UIImage) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

// MARK: A new office snack

/// The first time a code is scanned: say what it is. A barcode is looked up on Open
/// Food Facts right away; otherwise photograph the nutrition label (the front and the
/// ingredients help too), or type the name and have it looked up. Then save, and
/// every later scan logs it in one tap.
struct OfficeSnackSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSession.self) private var session
    @State private var snacks = OfficeSnacks.shared
    private let editing: OfficeSnack?
    private let code: String
    /// After saving: the card offers to log it.
    var onSaved: ((OfficeSnack) -> Void)?

    @State private var name = ""
    @State private var brand = ""
    @State private var serving = ""
    @State private var nutrition = SnackNutrition()
    @State private var ingredients = ""
    @State private var isDrink = false
    @State private var rating: SnackRating?
    @State private var source = "manual"

    @State private var working: String?
    @State private var problem: String?
    @State private var takingPhoto = false
    @State private var photos: [PhotosPickerItem] = []
    @State private var confirmDelete = false

    init(code: String, snack: OfficeSnack? = nil, onSaved: ((OfficeSnack) -> Void)? = nil) {
        self.code = code
        editing = snack
        self.onSaved = onSaved
        if let snack {
            _name = State(initialValue: snack.name)
            _brand = State(initialValue: snack.brand ?? "")
            _serving = State(initialValue: snack.serving ?? "")
            _nutrition = State(initialValue: snack.nutrition)
            _ingredients = State(initialValue: snack.ingredients ?? "")
            _isDrink = State(initialValue: snack.isDrink)
            _source = State(initialValue: snack.source)
        }
    }

    private var canSave: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty && working == nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if editing == nil {
                        Text("New snack. Fill it in once, and from now on a scan logs it.")
                            .font(.subheadline).foregroundStyle(BrickLook.soft)
                    }
                    DietSheetSection(title: "Fill it in", trailing: working) { fillButtons }
                    DietSheetSection(title: "What it is") {
                        VStack(spacing: 10) {
                            field("Name, e.g. RXBAR Blueberry", text: $name)
                            field("Brand (optional)", text: $brand)
                            HStack(spacing: 10) {
                                DietChip(title: "Snack", symbol: "carrot", selected: !isDrink) { isDrink = false }
                                DietChip(title: "Drink", symbol: "cup.and.saucer", selected: isDrink) { isDrink = true }
                            }
                        }
                    }
                    if let level = rating?.level ?? currentLevel {
                        DietSheetSection(title: "FODMAP") {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                FodmapDot(level: level)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(level.title).font(.body.weight(.semibold)).foregroundStyle(level.color)
                                    if let tip = rating?.tip { Text(tip).font(.subheadline).foregroundStyle(BrickLook.soft) }
                                }
                            }
                        }
                    }
                    DietSheetSection(title: "Nutrition facts", trailing: "Per serving") { nutritionFields }
                    DietSheetSection(title: "Ingredients") {
                        TextField("From the label", text: $ingredients, axis: .vertical)
                            .lineLimit(2...8).font(.subheadline)
                            .padding(14).glassGlare(.regular, in: .rect(cornerRadius: 18))
                    }
                    Text("Code: \(code)").font(.caption.monospaced()).foregroundStyle(BrickLook.soft).textSelection(.enabled)
                    if editing != nil {
                        Button(role: .destructive) { confirmDelete = true } label: {
                            Label("Remove snack", systemImage: "trash").font(.body.weight(.medium)).foregroundStyle(HubDesign.danger)
                                .frame(maxWidth: .infinity, minHeight: 50).glassGlare(.regular.interactive(), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, HubLayout.gutter)
                .padding(.top, 8).padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                DietSaveButton(title: editing == nil && onSaved != nil ? "Save and log it" : "Save", enabled: canSave) { save() }
            }
            .hubPageStyle(backdrop: true)
            .navigationTitle(editing == nil ? "New office snack" : "Office snack")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .sheet(isPresented: $takingPhoto) { CameraPicker { readLabel([$0]) }.ignoresSafeArea() }
            .photosPicker(isPresented: $pickingPhotos, selection: $photos, maxSelectionCount: 3, matching: .images)
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                Task {
                    var images: [UIImage] = []
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) { images.append(image) }
                    }
                    readLabel(images)
                }
            }
            .confirmationDialog("Remove this snack?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let editing { snacks.delete(editing) }
                    dismiss()
                }
            } message: {
                Text("Meals that logged it stay in the log.")
            }
            .task { if editing == nil, SnackLookup.gtin(code) != nil { await lookUpBarcode() } }
        }
        .presentationDetents([.large])
        .presentationBackground { AmbientBackdrop() }
    }

    @State private var pickingPhotos = false

    /// The rating its food has now, when editing.
    private var currentLevel: FodmapLevel? {
        editing.flatMap { $0.foodID }.flatMap { DietStore.shared.food($0)?.level }
    }

    private var fillButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                DietCardButton(title: "Photo of label", symbol: "camera", primary: true) { takingPhoto = true }
                DietCardButton(title: "From photos", symbol: "photo.on.rectangle", primary: false) { pickingPhotos = true }
            }
            DietCardButton(title: name.trimmingCharacters(in: .whitespaces).isEmpty ? "Type a name to look it up" : "Look up “\(name)”",
                           symbol: "sparkle.magnifyingglass", primary: false) { lookUpByName() }
                .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || working != nil)
            if let problem {
                Text(problem).font(.subheadline).foregroundStyle(Fit.attention).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Photograph the nutrition facts and the ingredients; the front helps with the name.")
                    .font(.caption).foregroundStyle(BrickLook.soft)
            }
        }
        .disabled(working != nil)
    }

    private func field(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .font(.body).autocorrectionDisabled()
            .padding(.horizontal, 16).frame(minHeight: 50)
            .glassGlare(.regular, in: .capsule)
    }

    private var nutritionFields: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Serving").foregroundStyle(BrickLook.ink)
                Spacer()
                TextField("1 bar (52 g)", text: $serving).multilineTextAlignment(.trailing).foregroundStyle(BrickLook.ink)
            }
            .font(.body).frame(minHeight: 44)
            BrickDivider()
            number("Calories", unit: "kcal", \.calories)
            number("Protein", unit: "g", \.protein)
            number("Carbs", unit: "g", \.carbs)
            number("Sugar", unit: "g", \.sugar)
            number("Fat", unit: "g", \.fat)
            number("Fiber", unit: "g", \.fiber)
            number("Sodium", unit: "mg", \.sodiumMg)
            number("Caffeine", unit: "mg", \.caffeineMg, last: true)
        }
    }

    private func number(_ label: String, unit: String, _ key: WritableKeyPath<SnackNutrition, Double?>, last: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(label).foregroundStyle(BrickLook.ink)
                Spacer()
                TextField("–", value: Binding(get: { nutrition[keyPath: key] }, set: { nutrition[keyPath: key] = $0 }),
                          format: .number.precision(.fractionLength(0...1)))
                    .keyboardType(.decimalPad).multilineTextAlignment(.trailing).frame(maxWidth: 90)
                    .foregroundStyle(BrickLook.ink)
                Text(unit).foregroundStyle(BrickLook.soft).frame(width: 36, alignment: .leading)
            }
            .font(.body).frame(minHeight: 44)
            if !last { BrickDivider() }
        }
    }

    // MARK: Filling in

    private func lookUpBarcode() async {
        working = "Looking it up…"
        defer { working = nil }
        if let found = try? await SnackLookup.openFoodFacts(code, api: session.api) {
            apply(found)
        } else {
            problem = "Not in the Open Food Facts database. Photograph the label, or type the name and look it up."
        }
    }

    private func lookUpByName() {
        let typed = name.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return }
        run("Looking it up…") {
            try await SnackLookup.lookUp(name: typed, brand: brand.trimmingCharacters(in: .whitespaces).nilIfEmpty, api: session.api)
        }
    }

    private func readLabel(_ images: [UIImage]) {
        guard !images.isEmpty else { return }
        run("Reading the label…") {
            var rows: [String] = []
            for image in images {
                guard let cg = image.cgImage else { continue }
                let orientation = CGImagePropertyOrientation(image.imageOrientation)
                rows += await Task.detached(priority: .userInitiated) { ReceiptReader.rows(in: cg, orientation: orientation) }.value
            }
            return try await SnackLookup.read(label: rows, api: session.api)
        }
    }

    private func run(_ status: String, _ work: @escaping () async throws -> SnackDetails) {
        working = status
        problem = nil
        Task {
            do {
                apply(try await work())
            } catch {
                problem = error.localizedDescription
            }
            working = nil
        }
    }

    /// Fills in what was found, keeping anything he typed that it doesn't cover.
    private func apply(_ d: SnackDetails) {
        withAnimation(HubMotion.standard) {
            if let n = d.name { name = n }
            if let b = d.brand { brand = b }
            if let s = d.serving { serving = s }
            if !d.nutrition.isEmpty { nutrition = d.nutrition }
            if let i = d.ingredients { ingredients = i }
            if let drink = d.isDrink { isDrink = drink }
            if let r = d.rating { rating = r }
            source = d.source
            problem = nil
        }
    }

    private func save() {
        let snack = OfficeSnack(code: code, name: name.trimmingCharacters(in: .whitespaces),
                                brand: brand.trimmingCharacters(in: .whitespaces).nilIfEmpty,
                                serving: serving.trimmingCharacters(in: .whitespaces).nilIfEmpty,
                                nutrition: nutrition, ingredients: ingredients.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                                isDrink: isDrink, source: source, foodID: editing?.foodID, createdAt: editing?.createdAt ?? .now)
        let saved = snacks.save(snack, rating: rating)
        dismiss()
        onSaved?(saved)
    }
}

// MARK: On the Diet page

/// The office snacks he's scanned: tap one to change it, or scan a new one.
struct OfficeSnacksSection: View {
    @State private var snacks = OfficeSnacks.shared
    @State private var scanning = false
    @State private var scanned: String?
    @State private var editing: OfficeSnack?

    var body: some View {
        FitSection(title: "Office snacks", trailing: snacks.snacks.isEmpty ? nil : "\(snacks.snacks.count)") {
            if snacks.snacks.isEmpty {
                Takeaway(text: "Scan a snack's QR code or barcode at the office. The first time, photograph its label or look it up; after that, Office on the Diet card logs it with one scan.")
            } else {
                VStack(spacing: 0) {
                    ForEach(snacks.snacks) { snack in
                        Button { editing = snack } label: {
                            HStack(spacing: 12) {
                                FodmapDot(level: snack.foodID.flatMap { DietStore.shared.food($0)?.level } ?? .unknown)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(snack.name).font(.body).foregroundStyle(BrickLook.ink).lineLimit(1)
                                    if let line = snack.nutrition.line {
                                        Text(line).font(.caption).foregroundStyle(BrickLook.soft)
                                    }
                                }
                                Spacer(minLength: 4)
                                Image(systemName: snack.isDrink ? "cup.and.saucer" : "carrot").foregroundStyle(BrickLook.soft)
                            }
                            .frame(minHeight: 50).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        if snack.id != snacks.snacks.last?.id { BrickDivider() }
                    }
                }
            }
            DietCardButton(title: "Scan a snack", symbol: "qrcode.viewfinder", primary: snacks.snacks.isEmpty) { scanning = true }
        }
        .fullScreenCover(isPresented: $scanning, onDismiss: {
            guard let code = scanned else { return }
            scanned = nil
            if let known = snacks.find(code) { editing = known } else { newCode = ScannedCode(code: code) }
        }) {
            SnackScanner { scanned = $0 }
        }
        .sheet(item: $editing) { OfficeSnackSheet(code: $0.code, snack: $0) }
        .sheet(item: $newCode) { OfficeSnackSheet(code: $0.code) }
    }

    @State private var newCode: ScannedCode?
}

/// A scanned code waiting for its new-snack sheet.
struct ScannedCode: Identifiable {
    var code: String
    var id: String { code }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
