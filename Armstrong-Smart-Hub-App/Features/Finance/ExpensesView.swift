import SwiftUI

// MARK: The math

extension Expenses {
    /// Every transaction that's part of an expensed trip.
    var tripTransactionIds: Set<String> { Set(trips.flatMap(\.transactionIds)) }

    func trip(containing id: String) -> Trip? { trips.first { $0.transactionIds.contains(id) } }

    /// A charge belongs to a stipend when one of its merchant words is on the statement (as a
    /// whole word) or is exactly the name the app shows. Trip charges never count toward a stipend.
    func stipend(for t: Transaction) -> Stipend? {
        guard t.netEffect < 0, !t.hold, !tripTransactionIds.contains(t.id) else { return nil }
        let statement = "\(t.payee) \(t.description) \(t.memo ?? "")"
        let shown = MerchantInfo.resolve(t).name
        return stipends.first { s in
            s.merchants.contains { term in
                if shown.compare(term, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame { return true }
                let words = term.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }
                guard !words.isEmpty else { return false }
                let pattern = "(?i)\\b" + words.joined(separator: "\\W*") + "\\b"
                return statement.range(of: pattern, options: .regularExpression) != nil
            }
        }
    }

    /// This month, of the charges `counted` lets through: what each stipend's merchants cost, what
    /// work covers (each stipend up to its amount, split over its charges' tags), and what went on
    /// expensed trips by tag.
    func month(_ transactions: [Transaction], counted: (Transaction) -> Bool = { _ in true }) -> MonthExpenses {
        var used: [String: Double] = [:]
        var usedByCategory: [String: [String: Double]] = [:]
        var tripsByCategory: [String: Double] = [:]
        let tripped = tripTransactionIds
        for t in transactions where t.netEffect < 0 && !t.hold && counted(t)
            && Calendar.current.isDate(t.date, equalTo: .now, toGranularity: .month) {
            if tripped.contains(t.id) {
                tripsByCategory[t.category, default: 0] += abs(t.netEffect)
            } else if let s = stipend(for: t) {
                used[s.id, default: 0] += abs(t.netEffect)
                usedByCategory[s.id, default: [:]][t.category, default: 0] += abs(t.netEffect)
            }
        }
        var coveredByCategory: [String: Double] = [:]
        for s in stipends {
            let spent = used[s.id] ?? 0
            guard spent > 0 else { continue }
            let share = min(s.amount, spent) / spent
            for (tag, amount) in usedByCategory[s.id] ?? [:] { coveredByCategory[tag, default: 0] += amount * share }
        }
        return MonthExpenses(used: used, coveredByCategory: coveredByCategory, tripsByCategory: tripsByCategory)
    }
}

struct MonthExpenses {
    /// Spent at each stipend's merchants, by stipend id.
    var used: [String: Double]
    /// What the stipends pay back this month, by the tag of the charges they cover.
    var coveredByCategory: [String: Double]
    var covered: Double { coveredByCategory.values.reduce(0, +) }
    /// Expensed-trip charges, by tag.
    var tripsByCategory: [String: Double]
    var trips: Double { tripsByCategory.values.reduce(0, +) }
    /// What comes off each tag's bar: trip charges and what stipends cover.
    var offByCategory: [String: Double] { tripsByCategory.merging(coveredByCategory, uniquingKeysWith: +) }
    /// Everything taken off this month's spending.
    var total: Double { covered + trips }
}

// MARK: The page

/// Expenses: work stipends (gym, Wi-Fi, ...) with how much of each is used this month, and
/// expensed trips made by picking their charges. Stipends come off this month's spending up
/// to their amount; trip charges don't count at all. Charges keep their own tags too.
struct ExpensesView: View {
    let store: FinanceStore
    let toast: Toast

    @Environment(AppSession.self) private var session
    @State private var editingStipend: Expenses.Stipend?
    @State private var editingTrip: Expenses.Trip?

    private var transactions: [Transaction] { store.dashboard?.transactions ?? [] }

    var body: some View {
        let expenses = store.expenses
        let month = expenses.month(transactions)
        GlassForm {
            VStack(alignment: .leading, spacing: 4) {
                BrickCaps(text: "Off \(Date.now.formatted(.dateTime.month(.wide)))'s spending").foregroundStyle(BrickLook.soft)
                Text(Fmt.compact(month.total, store.currency))
                    .font(.system(size: 44, weight: .light).monospacedDigit())
                Text("\(Fmt.compact(month.covered, store.currency)) from stipends · \(Fmt.compact(month.trips, store.currency)) on trips")
                    .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.horizontal, 8)

            GlassSection {
                ForEach(expenses.stipends) { s in
                    Button { editingStipend = s } label: { stipendRow(s, used: month.used[s.id] ?? 0) }
                        .buttonStyle(.plain)
                }
                Button {
                    editingStipend = Expenses.Stipend(id: UUID().uuidString, name: "", amount: 0, merchants: [])
                } label: {
                    Label("Add stipend", systemImage: "plus").foregroundStyle(HubDesign.action)
                }
            } header: {
                Text("Stipends")
            } footer: {
                Text("Each covers up to its amount a month of charges from its merchants, and that much comes off what you spent.")
            }

            GlassSection {
                ForEach(expenses.trips) { trip in
                    Button { editingTrip = trip } label: { tripRow(trip) }
                        .buttonStyle(.plain)
                }
                Button {
                    editingTrip = Expenses.Trip(id: UUID().uuidString, name: "", transactionIds: [])
                } label: {
                    Label("New trip", systemImage: "plus").foregroundStyle(HubDesign.action)
                }
            } header: {
                Text("Expensed trips")
            } footer: {
                Text("A trip's charges don't count toward what you spent.")
            }
        }
        .navigationTitle("Expenses")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(item: $editingStipend) { s in
            StipendSheet(stipend: s, isNew: !expenses.stipends.contains { $0.id == s.id }, currency: store.currency,
                         transactions: transactions, trips: expenses.trips, tags: store.categoryOptions,
                         onRetag: { t, tag in Task { await store.retag(t, to: tag, api: session.api, toast: toast) } }) { saved in
                var next = store.expenses
                if let saved {
                    if let i = next.stipends.firstIndex(where: { $0.id == saved.id }) { next.stipends[i] = saved } else { next.stipends.append(saved) }
                } else {
                    next.stipends.removeAll { $0.id == s.id }
                }
                Task { await store.saveExpenses(next, api: session.api, toast: toast) }
            }
        }
        .sheet(item: $editingTrip) { trip in
            TripSheet(trip: trip, isNew: !expenses.trips.contains { $0.id == trip.id }, transactions: transactions,
                      otherTrips: expenses.trips.filter { $0.id != trip.id }) { saved in
                var next = store.expenses
                if let saved {
                    if let i = next.trips.firstIndex(where: { $0.id == saved.id }) { next.trips[i] = saved } else { next.trips.insert(saved, at: 0) }
                } else {
                    next.trips.removeAll { $0.id == trip.id }
                }
                Task { await store.saveExpenses(next, api: session.api, toast: toast) }
            }
        }
    }

    private func stipendRow(_ s: Expenses.Stipend, used: Double) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(s.name).font(.body.weight(.medium))
                Spacer()
                Text(Fmt.compact(used, store.currency)).font(.body.weight(.semibold)).monospacedDigit()
                Text("/ " + (s.amount > 0 ? Fmt.compact(s.amount, store.currency) : "set amount"))
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(HubDesign.track)
                    // Green once the month's stipend is used up.
                    Capsule().fill(s.amount > 0 && used >= s.amount ? Color.positive : HubDesign.action)
                        .frame(width: geo.size.width * min(max(s.amount > 0 ? used / s.amount : 0, 0.02), 1))
                }
            }
            .frame(height: 8)
        }
        .contentShape(.rect)
    }

    private func tripRow(_ trip: Expenses.Trip) -> some View {
        let charges = transactions.filter { trip.transactionIds.contains($0.id) }
        let total = charges.reduce(0) { $0 + max(-$1.netEffect, 0) }
        let dates = charges.map(\.date)
        return HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(trip.name).font(.body.weight(.medium))
                Text(dates.min().map { first in
                    let last = dates.max() ?? first
                    let range = Calendar.current.isDate(first, inSameDayAs: last) ? Fmt.shortDate(first) : "\(Fmt.shortDate(first)) – \(Fmt.shortDate(last))"
                    return "\(range) · \(trip.transactionIds.count) charge\(trip.transactionIds.count == 1 ? "" : "s")"
                } ?? "\(trip.transactionIds.count) charges")
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(Fmt.compact(total, store.currency)).font(.body.weight(.semibold)).monospacedDigit()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
        }
        .contentShape(.rect)
    }
}

// MARK: Stipend

/// Edit a stipend: its name and monthly amount. Until it knows a merchant, "Add a charge" picks a
/// past charge and learns its merchant, so that merchant's charges land here from then on. Tap a
/// charge to retag it; long-press it to stop counting its merchant.
private struct StipendSheet: View {
    let stipend: Expenses.Stipend
    let isNew: Bool
    let currency: String
    /// Every charge, to match against and to pick from.
    let transactions: [Transaction]
    /// Trips, whose charges never count toward a stipend.
    let trips: [Expenses.Trip]
    /// Every tag, for retagging a charge.
    let tags: [String]
    let onRetag: (Transaction, String) -> Void
    /// The stipend to save, or nil to delete it.
    let onDone: (Expenses.Stipend?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var amount = ""
    @State private var terms: [String] = []
    @State private var confirmDelete = false
    @State private var addingCharge = false
    @State private var retagging: Transaction?

    /// The stipend as it stands in the fields, so the charges below follow every edit.
    private var draft: Expenses.Stipend {
        var s = stipend
        s.name = String(name.trimmingCharacters(in: .whitespaces).prefix(60))
        s.amount = Double(amount.filter { $0.isNumber || $0 == "." }) ?? 0
        s.merchants = terms
        return s
    }

    private var matched: [Transaction] {
        let probe = Expenses(stipends: [draft], trips: trips)
        return transactions.filter { probe.stipend(for: $0) != nil }.sorted { $0.posted > $1.posted }
    }

    var body: some View {
        let charges = matched
        let thisMonth = charges.filter { Calendar.current.isDate($0.date, equalTo: .now, toGranularity: .month) }
            .reduce(0) { $0 + abs($1.netEffect) }
        NavigationStack {
            GlassForm {
                GlassSection("Stipend") {
                    TextField("Name (Fitness, Wi-Fi…)", text: $name)
                    HStack {
                        Text("Per month")
                        Spacer()
                        TextField("0", text: $amount).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                            .monospacedDigit().frame(maxWidth: 120)
                    }
                }

                if charges.isEmpty {
                    GlassSection {
                        Button { addingCharge = true } label: {
                            Label("Add a charge", systemImage: "plus").foregroundStyle(HubDesign.action)
                        }
                    } footer: {
                        Text("Pick one of its charges and future charges from that merchant land here too.")
                    }
                } else {
                    GlassSection {
                        ForEach(charges) { t in
                            TransactionRow(transaction: t, history: transactions) { retagging = t }
                                .contentShape(.rect)
                                .onTapGesture { retagging = t }
                                .contextMenu {
                                    Button("Retag", systemImage: "tag") { retagging = t }
                                    Button("Stop counting \(MerchantInfo.resolve(t).name)", systemImage: "minus.circle", role: .destructive) {
                                        forget(t)
                                    }
                                }
                        }
                    } header: {
                        Text("Charges · \(Fmt.compact(thisMonth, currency)) this month")
                    } footer: {
                        Text("Tap a charge to retag it. Hold it to stop counting that merchant.")
                    }
                }

                if !isNew {
                    Button("Delete stipend", role: .destructive) { confirmDelete = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle(isNew ? "New stipend" : stipend.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onDone(draft); dismiss() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .confirmationDialog("Delete \(stipend.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { onDone(nil); dismiss() }
            } message: {
                Text("Its charges count as spending again. Their tags don't change.")
            }
            .sheet(isPresented: $addingCharge) {
                ChargePicker(transactions: transactions, matched: Set(charges.map(\.id))) { t in
                    let merchant = MerchantInfo.resolve(t).name
                    if !terms.contains(where: { $0.caseInsensitiveCompare(merchant) == .orderedSame }) { terms.append(merchant) }
                }
            }
            .sheet(item: $retagging) { t in
                CategoryPicker(transaction: t, options: tags, history: transactions) { tag in onRetag(t, tag) }
            }
        }
        .onAppear {
            name = stipend.name
            amount = stipend.amount > 0 ? stipend.amount.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) : ""
            terms = stipend.merchants
        }
    }

    /// Drops every merchant word that catches this charge.
    private func forget(_ t: Transaction) {
        terms = terms.filter { term in
            Expenses(stipends: [Expenses.Stipend(id: "probe", name: "", amount: 0, merchants: [term])], trips: trips).stipend(for: t) == nil
        }
    }
}

/// Recent charges to pick one from, with search.
private struct ChargePicker: View {
    let transactions: [Transaction]
    /// Already on this stipend: shown ticked.
    let matched: Set<String>
    let onPick: (Transaction) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let q = search.trimmingCharacters(in: .whitespaces)
        let charges = transactions
            .filter { $0.netEffect < 0 && !$0.hold }
            .filter { q.isEmpty || "\($0.payee) \($0.description) \($0.category) \(MerchantInfo.resolve($0).name)".localizedCaseInsensitiveContains(q) }
            .sorted { $0.posted > $1.posted }
        NavigationStack {
            GlassForm {
                GlassSection {
                    TextField("Search charges", text: $search)
                    ForEach(charges) { t in
                        Button {
                            onPick(t)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                TransactionRow(transaction: t, history: transactions)
                                if matched.contains(t.id) { Image(systemName: "checkmark").foregroundStyle(HubDesign.action) }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Add a charge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

// MARK: Trip

/// Name a trip and tick its charges. Charges already on another trip are left out. Turn on
/// dates and every charge in that range is ticked, so only the few that weren't the trip need
/// unticking; rent and transfers (card payments) are listed but never ticked for you.
private struct TripSheet: View {
    let trip: Expenses.Trip
    let isNew: Bool
    let transactions: [Transaction]
    let otherTrips: [Expenses.Trip]
    /// The trip to save, or nil to delete it.
    let onDone: (Expenses.Trip?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var picked: Set<String> = []
    @State private var search = ""
    @State private var confirmDelete = false
    @State private var byDates = false
    @State private var from = Calendar.current.date(byAdding: .day, value: -6, to: .now) ?? .now
    @State private var to = Date.now

    /// The chosen days, start of the first to end of the last.
    private var range: ClosedRange<Date> {
        let cal = Calendar.current
        let start = cal.startOfDay(for: min(from, to))
        let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(from, to)))?.addingTimeInterval(-1) ?? max(from, to)
        return start...end
    }

    private var choices: [Transaction] {
        let taken = Set(otherTrips.flatMap(\.transactionIds))
        let q = search.trimmingCharacters(in: .whitespaces)
        return transactions
            .filter { $0.netEffect < 0 && !$0.hold && !taken.contains($0.id) }
            .filter { !byDates || range.contains($0.date) || picked.contains($0.id) }
            .filter { q.isEmpty || "\($0.payee) \($0.description) \($0.category) \(MerchantInfo.resolve($0).name)".localizedCaseInsensitiveContains(q) }
            .sorted { $0.posted > $1.posted }
    }

    var body: some View {
        let total = transactions.filter { picked.contains($0.id) }.reduce(0) { $0 + abs($1.netEffect) }
        NavigationStack {
            GlassForm {
                GlassSection {
                    TextField("Trip name", text: $name)
                    HStack {
                        Text("\(picked.count) selected")
                        Spacer()
                        Text(Fmt.compact(total, transactions.first?.currency ?? "USD")).font(.body.weight(.semibold)).monospacedDigit()
                    }
                    .foregroundStyle(.secondary)
                }

                GlassSection {
                    Toggle("Pick by dates", isOn: $byDates)
                    if byDates {
                        DatePicker("From", selection: $from, displayedComponents: .date)
                        DatePicker("To", selection: $to, in: from..., displayedComponents: .date)
                    }
                } footer: {
                    Text(byDates ? "Every charge in these dates is ticked; untick the ones that weren't the trip. Changing the dates ticks them again."
                         : "Or tick charges one by one below.")
                }

                GlassSection {
                    TextField("Search charges", text: $search)
                    ForEach(choices) { t in
                        Button {
                            if picked.contains(t.id) { picked.remove(t.id) } else { picked.insert(t.id) }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: picked.contains(t.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked.contains(t.id) ? HubDesign.action : .secondary)
                                TransactionRow(transaction: t, history: transactions)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked.contains(t.id) ? .isSelected : [])
                    }
                } header: {
                    Text("Charges")
                } footer: {
                    Text("Tap to add or remove. Charges on another trip aren't shown.")
                }

                if !isNew {
                    Button("Delete trip", role: .destructive) { confirmDelete = true }
                        .frame(maxWidth: .infinity)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(isNew ? "New trip" : trip.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        var t = trip
                        t.name = String(name.trimmingCharacters(in: .whitespaces).prefix(80))
                        // Kept in the order they happened, and any picked earlier that aged out of the list stay.
                        t.transactionIds = transactions.filter { picked.contains($0.id) }.sorted { $0.posted < $1.posted }.map(\.id)
                            + trip.transactionIds.filter { id in picked.contains(id) && !transactions.contains { $0.id == id } }
                        onDone(t)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || picked.isEmpty)
                }
            }
            .confirmationDialog("Delete \(trip.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { onDone(nil); dismiss() }
            } message: {
                Text("Its charges count as spending again.")
            }
        }
        .onAppear {
            name = trip.name
            picked = Set(trip.transactionIds)
        }
        .onChange(of: byDates) { _, on in if on { selectRange() } }
        .onChange(of: from) { selectRange() }
        .onChange(of: to) { selectRange() }
    }

    /// Ticks every charge in the dates (and unticks the rest), leaving out rent, transfers and other trips.
    private func selectRange() {
        guard byDates else { return }
        if to < from { to = from }
        let taken = Set(otherTrips.flatMap(\.transactionIds))
        picked = Set(transactions.filter {
            $0.netEffect < 0 && !$0.hold && !taken.contains($0.id) && range.contains($0.date)
                && $0.category != "Rent" && $0.category != "Transfers"
        }.map(\.id))
    }
}
