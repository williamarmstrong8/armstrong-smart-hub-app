import Foundation
import Observation

@MainActor
@Observable
final class FinanceStore {
    private(set) var response: FinanceResponse?
    private(set) var error: String?
    private(set) var syncing = false
    /// Has heard from the hub since launch; until then `response` is the last copy on the phone.
    private(set) var fetched = false

    private static let cacheName = "finance"

    init() { response = DiskCache.read(Self.cacheName) }

    var dashboard: Dashboard? { response?.dashboard }
    var currency: String { dashboard?.currency ?? "USD" }

    /// Every tag the picker offers: built-ins first, then custom tags A to Z.
    var categoryOptions: [String] {
        let custom = (response?.customCategories ?? [])
            .filter { !builtInCategories.contains($0) && $0 != "Uncategorized" }
        return builtInCategories + Array(Set(custom)).sorted()
    }

    var budgets: Budgets { response?.budgets ?? .default }
    var expenses: Expenses { response?.expenses ?? .default }

    /// Tags you made yourself, A to Z: the ones that can be renamed or deleted.
    var customTags: [String] { categoryOptions.filter { !builtInCategories.contains($0) } }

    func load(api: APIClient) async {
        do {
            let data = try await api.data(api.request("/api/mobile/finance"))
            response = try APIClient.decoder.decode(FinanceResponse.self, from: data)
            fetched = true
            error = nil
            DiskCache.write(data, Self.cacheName)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The twice-a-day refresh: loads what's on the phone, syncs if the 7 am or 7 pm one hasn't run, loads again.
    func refreshIfDue(api: APIClient) async {
        if !fetched { await load(api: api) }
        guard !Demo.isOn, response?.configured == true, !syncing else { return }
        syncing = true
        let synced = await LocalFinance.syncIfDue()
        syncing = false
        if synced { await load(api: api) }
    }

    func sync(api: APIClient, toast: Toast) async {
        syncing = true
        defer { syncing = false }
        struct Reply: Decodable { let ok: Bool; let message: String?; let error: String? }
        do {
            let r: Reply = try await api.post("/api/mobile/finance")
            if r.ok { toast.show(r.message ?? "Synced") } else { toast.show(r.error ?? "Couldn't refresh.", error: true) }
            await load(api: api)
        } catch {
            toast.error(error)
        }
    }

    /// Connects SimpleFIN with a setup token or access URL: the phone claims it, keeps the access
    /// URL in its Keychain and pulls the last 89 days. Answers an error to show, or nil.
    func connect(token: String, api: APIClient, toast: Toast) async -> String? {
        syncing = true
        defer { syncing = false }
        struct Body: Encodable { let token: String }
        struct Reply: Decodable { let ok: Bool; let message: String?; let error: String? }
        do {
            let r: Reply = try await api.post("/api/mobile/finance/connect", body: Body(token: token))
            guard r.ok else { return r.error ?? "Couldn't connect to SimpleFIN." }
            toast.show(r.message ?? "Connected")
            await load(api: api)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// What the Tag card works through: the hub's review queue, then any other money out that is still
    /// Uncategorized, newest first. The queue alone misses anything that was never queued, and nothing
    /// untagged is left out: the month's bars don't show it, so this card is the only place it surfaces.
    var tagQueue: [Transaction] {
        guard let d = dashboard else { return [] }
        let queued = Set(d.toReview.map(\.id))
        let stray = d.transactions
            .filter { !queued.contains($0.id) && !$0.hold && $0.category == "Uncategorized" }
            .sorted { $0.posted > $1.posted }
        return d.toReview + stray
    }

    /// Re-tags one transaction, optimistically.
    func retag(_ transaction: Transaction, to category: String, api: APIClient, toast: Toast) async {
        let before = response
        mutate { d in
            for i in d.transactions.indices where d.transactions[i].id == transaction.id {
                d.transactions[i].category = category
                d.transactions[i].categorySource = "manual"
            }
            d.toReview.removeAll { $0.id == transaction.id }
        }
        do {
            let r: StatusResult = try await api.action("retagTransaction", [.string(transaction.id), .string(category)])
            if r.status == "error" { throw APIError(message: r.message ?? "Couldn't save that category.") }
        } catch {
            response = before
            toast.error(error)
        }
    }

    /// "Looks good": accept every suggestion in the review list.
    func confirmAll(api: APIClient, toast: Toast) async {
        guard let items = dashboard?.toReview, !items.isEmpty else { return }
        let before = response
        mutate { $0.toReview = [] }
        let args: [JSONValue] = [.array(items.map { .object(["transactionId": .string($0.id), "category": .string($0.category)]) })]
        do {
            let r: StatusResult = try await api.action("confirmCategories", args)
            if r.status == "error" { throw APIError(message: r.message ?? "Couldn't save those categories.") }
            toast.show("Saved \(items.count) categories")
        } catch {
            response = before
            toast.error(error)
        }
    }

    // MARK: Budgets & tags

    /// Saves income and budgets, optimistically.
    func saveBudgets(_ budgets: Budgets, api: APIClient, toast: Toast) async {
        guard budgets != self.budgets else { return }
        let before = response
        replace { $0.budgets = budgets }
        let limits = JSONValue.object(budgets.limits.mapValues { .number($0) })
        let body: JSONValue = .object(["income": budgets.income.map { .number($0) } ?? .null, "rent": budgets.rent.map { .number($0) } ?? .null, "limits": limits])
        do {
            _ = try await api.run("saveBudgets", [body], as: Empty.self)
        } catch {
            response = before
            toast.error(error)
        }
    }

    /// Saves stipends and trips, optimistically.
    func saveExpenses(_ expenses: Expenses, api: APIClient, toast: Toast) async {
        guard expenses != self.expenses else { return }
        let before = response
        replace { $0.expenses = expenses }
        let body: JSONValue = .object([
            "stipends": .array(expenses.stipends.map { s in
                .object(["id": .string(s.id), "name": .string(s.name), "amount": .number(s.amount),
                         "merchants": .array(s.merchants.map(JSONValue.string))])
            }),
            "trips": .array(expenses.trips.map { t in
                .object(["id": .string(t.id), "name": .string(t.name), "transactionIds": .array(t.transactionIds.map(JSONValue.string))])
            }),
        ])
        do {
            _ = try await api.run("saveExpenses", [body], as: Empty.self)
        } catch {
            response = before
            toast.error(error)
        }
    }

    /// Adds a tag with no transactions yet. Answers its stored name, or nil.
    func addTag(_ name: String, api: APIClient, toast: Toast) async -> String? {
        do {
            let saved = try await api.run("addCategory", [.string(name)], as: String.self)
            await load(api: api)
            return saved
        } catch {
            toast.error(error)
            return nil
        }
    }

    func renameTag(_ old: String, to new: String, api: APIClient, toast: Toast) async {
        do {
            _ = try await api.run("renameCategory", [.string(old), .string(new)], as: String.self)
            await load(api: api)
        } catch {
            toast.error(error)
        }
    }

    func deleteTag(_ name: String, api: APIClient, toast: Toast) async {
        do {
            _ = try await api.run("deleteCategory", [.string(name)], as: Empty.self)
            await load(api: api)
            toast.show("Deleted \(name)")
        } catch {
            toast.error(error)
        }
    }

    private func replace(_ change: (inout FinanceResponse) -> Void) {
        guard var r = response else { return }
        change(&r)
        response = r
    }

    private func mutate(_ change: (inout Dashboard) -> Void) {
        guard let r = response, var d = r.dashboard else { return }
        change(&d)
        response = FinanceResponse(
            configured: r.configured, hasData: r.hasData, sync: r.sync, historyDays: r.historyDays, dashboard: d,
            recurring: r.recurring, history: r.history, goal: r.goal,
            customCategories: r.customCategories, quickCategories: r.quickCategories, budgets: r.budgets,
            expenses: r.expenses
        )
    }
}
