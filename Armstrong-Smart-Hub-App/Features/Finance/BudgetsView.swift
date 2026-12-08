import SwiftUI

/// Budgets & tags, opened by long-pressing the month's bars: fixed income and rent, a monthly budget
/// for any tag, and your own tags (add, rename, delete). Built-in tags keep their
/// names, since the auto-tagging rules use them, but any of them can have a budget.
/// Changes save when you leave the page or press return.
struct BudgetsView: View {
    let store: FinanceStore
    let toast: Toast

    @Environment(AppSession.self) private var session
    /// Typed amounts by tag, as text so a half-typed number is never lost.
    @State private var limits: [String: String] = [:]
    @State private var income = ""
    @State private var rent = ""
    @State private var loaded = false
    @State private var newTag = ""
    @State private var renaming: String?
    @State private var renameText = ""
    @State private var deleting: String?

    /// Tags money goes out under: everything but Income, Transfers and the fixed rent.
    private var spendTags: [String] {
        store.categoryOptions.filter { $0 != "Income" && $0 != "Transfers" && $0 != "Rent" }
    }

    var body: some View {
        GlassForm {
            GlassSection {
                amountField("Monthly income", text: $income, placeholder: "None", symbol: CategoryStyle.symbol("Income"))
                amountField("Rent", text: $rent, placeholder: "As charged", symbol: CategoryStyle.symbol("Rent"))
            } header: {
                Text("Fixed each month")
            } footer: {
                Text("Both show in full from the 1st. Empty income hides the Income and Invest bars; empty rent shows whatever has posted.")
            }

            GlassSection {
                ForEach(spendTags, id: \.self) { tag in
                    amountField(tag, text: binding(for: tag), placeholder: "No budget", symbol: CategoryStyle.symbol(tag))
                }
            } header: {
                Text("Monthly budgets")
            } footer: {
                Text("A bar turns orange once a tag goes over its budget. Leave it empty for no budget.")
            }

            GlassSection {
                if store.customTags.isEmpty {
                    Text("No tags of your own yet.").foregroundStyle(.secondary)
                }
                ForEach(store.customTags, id: \.self) { tag in
                    HStack {
                        Label(tag, systemImage: CategoryStyle.symbol(tag))
                        Spacer()
                        Menu {
                            Button("Rename", systemImage: "pencil") {
                                renameText = tag
                                renaming = tag
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = tag }
                        } label: {
                            Image(systemName: "ellipsis.circle").font(.title3)
                                .frame(minWidth: HubLayout.minHitTarget, minHeight: HubLayout.minHitTarget)
                                .contentShape(.rect)
                        }
                        .accessibilityLabel("Edit \(tag)")
                    }
                }
                HStack {
                    TextField("New tag", text: $newTag).submitLabel(.done).onSubmit(addTag)
                    Button("Add", action: addTag).disabled(newTag.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } header: {
                Text("Your tags")
            } footer: {
                Text("Renaming moves every transaction and budget to the new name; renaming onto an existing tag merges the two.")
            }
        }
        .navigationTitle("Budgets & tags")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .scrollDismissesKeyboard(.interactively)
        .onAppear(perform: fill)
        .onDisappear(perform: save)
        .alert("Rename tag", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                guard let old = renaming else { return }
                let name = renameText.trimmingCharacters(in: .whitespaces)
                renaming = nil
                guard !name.isEmpty, name != old else { return }
                let budgets = draft()
                Task {
                    // The typed budgets land first, so the rename carries the new one along.
                    await store.saveBudgets(budgets, api: session.api, toast: toast)
                    await store.renameTag(old, to: name, api: session.api, toast: toast)
                    loaded = false
                    fill()
                }
            }
        }
        .confirmationDialog(deleting.map { "Delete \($0)?" } ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                guard let tag = deleting else { return }
                deleting = nil
                limits[tag] = nil
                let budgets = draft()
                Task {
                    await store.saveBudgets(budgets, api: session.api, toast: toast)
                    await store.deleteTag(tag, api: session.api, toast: toast)
                }
            }
        } message: {
            if let tag = deleting {
                let count = store.dashboard?.transactions.filter { $0.category == tag }.count ?? 0
                Text(count == 0 ? "Nothing is tagged with it."
                     : "\(count) transaction\(count == 1 ? "" : "s") go back to the app's own guess, or to the Tag card.")
            }
        }
    }

    private func amountField(_ title: String, text: Binding<String>, placeholder: String, symbol: String? = nil) -> some View {
        HStack {
            if let symbol { Label(title, systemImage: symbol).lineLimit(1) } else { Text(title) }
            Spacer(minLength: 12)
            Text(currencySymbol).foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .frame(maxWidth: 110)
                .submitLabel(.done)
                .onSubmit(save)
        }
    }

    private var currencySymbol: String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = store.currency
        return f.currencySymbol ?? "$"
    }

    private func binding(for tag: String) -> Binding<String> {
        Binding(get: { limits[tag] ?? "" }, set: { limits[tag] = $0 })
    }

    private static func text(_ value: Double?) -> String {
        guard let value else { return "" }
        return value.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))
    }

    private static func amount(_ text: String) -> Double? {
        let cleaned = text.filter { $0.isNumber || $0 == "." || $0 == "," }.replacingOccurrences(of: ",", with: "")
        guard let value = Double(cleaned), value > 0 else { return nil }
        return value
    }

    private func fill() {
        guard !loaded else { return }
        loaded = true
        let b = store.budgets
        income = Self.text(b.income)
        rent = Self.text(b.rent)
        limits = b.limits.mapValues { Self.text($0) }
    }

    /// What's typed, as budgets: empty or zero amounts mean none.
    private func draft() -> Budgets {
        var next = Budgets(income: Self.amount(income), rent: Self.amount(rent), limits: [:])
        for (tag, text) in limits { if let value = Self.amount(text) { next.limits[tag] = value } }
        return next
    }

    private func save() {
        guard loaded else { return }
        let budgets = draft()
        Task { await store.saveBudgets(budgets, api: session.api, toast: toast) }
    }

    private func addTag() {
        let name = newTag.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 40 else { return }
        newTag = ""
        Task {
            if let saved = await store.addTag(name, api: session.api, toast: toast) { toast.show("Added \(saved)") }
        }
    }
}
