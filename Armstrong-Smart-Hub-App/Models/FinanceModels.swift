import Foundation

/// Mirrors the shapes from lib/finance.ts, lib/recurring.ts and lib/goal.ts.
struct FinanceResponse: Decodable, Sendable {
    let configured: Bool
    let hasData: Bool?
    let sync: SyncStatus?
    let historyDays: Int?
    let dashboard: Dashboard?
    let recurring: [RecurringCharge]?
    let history: History?
    let goal: GoalSettings?
    let customCategories: [String]?
    let quickCategories: QuickCategories?
    /// Monthly income and per-tag budgets; missing from an older hub, so the defaults stand in.
    var budgets: Budgets? = nil
    /// Work stipends and expensed trips; missing from an older hub.
    var expenses: Expenses? = nil
}

/// What work pays back. A stipend covers up to its monthly amount of the charges from its
/// merchants; an expensed trip's charges don't count as spending at all.
struct Expenses: Codable, Equatable, Sendable {
    var stipends: [Stipend]
    var trips: [Trip]

    struct Stipend: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        /// What work pays toward it each month.
        var amount: Double
        /// Words on the statement or in the app's merchant name, any of which puts a charge here.
        var merchants: [String]
    }

    struct Trip: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var name: String
        var transactionIds: [String]
    }

    static let `default` = Expenses(stipends: [
        Stipend(id: "fitness", name: "Fitness", amount: 0, merchants: ["Ave A", "TMPL AVE A"]),
        Stipend(id: "wifi", name: "Wi-Fi", amount: 0, merchants: ["Spectrum"]),
    ], trips: [])
}

/// What the month's bars measure against, as set on the Budgets & tags page.
struct Budgets: Codable, Equatable, Sendable {
    /// Expected monthly take-home; nil hides the Income and Invest bars.
    var income: Double?
    /// Fixed monthly rent, shown in full all month; nil uses whatever Rent has posted.
    var rent: Double?
    /// Monthly limit per tag. A tag that isn't here has no budget.
    var limits: [String: Double]

    static let `default` = Budgets(
        income: 5687, rent: 2508, limits: ["Lifestyle": 300, "Food & Drinks": 300, "Groceries": 200, "Transport": 150])
}

struct SyncStatus: Decodable, Sendable {
    let lastSuccessAt: Double?
    let failureReason: String?
    let notices: [String]
}

struct QuickCategories: Decodable, Sendable {
    let out: [String]
    let `in`: [String]
}

struct History: Decodable, Sendable {
    let series: [SeriesPoint]
    let source: String
}

struct SeriesPoint: Decodable, Identifiable, Sendable {
    let date: String
    let value: Double
    var id: String { date }
    var day: Date { DayFormat.parse(date) ?? .distantPast }
}

enum AccountKind: String, Decodable, Sendable { case cash, credit, loan, investment }

struct Account: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let institution: String
    let currency: String
    let kind: AccountKind
    let isLiability: Bool
    let rawBalance: Double
    let magnitude: Double
    let contribution: Double
    let availableBalance: Double?
    let balanceDate: Double
    /// Whether the balance agrees with the transactions; nil for investments and older data.
    var check: AccountCheck? = nil
}

/// finance.ts AccountCheck: did the balance move by exactly what posted since an earlier reading?
struct AccountCheck: Decodable, Sendable {
    enum Status: String, Decodable, Sendable { case ok, off, stale, waiting }
    let status: Status
    /// The earlier reading it was checked from (epoch seconds).
    var since: Double? = nil
    /// Balance movement the transactions don't explain.
    var gap: Double? = nil
    /// The transactions explain the balance only with their signs flipped.
    var reversed: Bool? = nil
    /// Days since the bank last reported this account.
    var days: Int? = nil

    /// Wants a look: the numbers built on this account may be wrong.
    var needsLook: Bool { status == .off || status == .stale }
}

struct Transaction: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let accountId: String
    let accountName: String
    let institution: String
    let currency: String
    let posted: Double
    let amount: Double
    let netEffect: Double
    let description: String
    let payee: String
    let memo: String?
    let pending: Bool
    let hold: Bool
    var category: String
    var categorySource: String
    /// False when the app is only guessing the tag (so it asks); nil from older data means sure.
    var confident: Bool?

    var date: Date { Date(timeIntervalSince1970: posted) }

    /// What this adds to spending: a charge positive, a refund, return or payback negative,
    /// income, transfers and $1 card checks zero. finance.ts spendingAmount, recomputed here so a
    /// re-tag shows at once; the month's bars use the same rule.
    var spending: Double {
        if hold || category == "Income" || category == "Transfers" { return 0 }
        if netEffect < 0 { return -netEffect }
        return category == "Uncategorized" ? 0 : -netEffect
    }
}

struct CategoryAmount: Decodable, Identifiable, Sendable {
    let category: String
    let amount: Double
    let share: Double?
    var id: String { category }
}

struct CashFlowMonth: Decodable, Identifiable, Sendable {
    let month: String
    let income: Double
    let spending: Double
    let net: Double
    var id: String { month }
}

struct Dashboard: Decodable, Sendable {
    struct Spending: Decodable, Sendable {
        let windowDays: Int
        let total: Double
        let byCategory: [CategoryAmount]
    }

    struct MonthSpending: Decodable, Sendable {
        let total: Double
        let lastMonthToDate: Double
        let byCategory: [CategoryAmount]
    }

    let accounts: [Account]
    var transactions: [Transaction]
    let currency: String
    let netWorth: Double
    let totalAssets: Double
    let totalLiabilities: Double
    let errors: [String]
    let netWorthSeries: [SeriesPoint]
    let cashFlow: [CashFlowMonth]
    let spending: Spending
    let monthSpending: MonthSpending
    let cash: Double
    var toReview: [Transaction]
    let income30d: Double
    let spending30d: Double
    let netFlow30d: Double
    let netWorthChange: Double
}

struct RecurringCharge: Decodable, Identifiable, Sendable {
    let id: String
    let name: String
    let category: String
    let accountName: String
    let cadence: String
    let amount: Double
    let previousAmount: Double?
    let lastCharged: Double
    let nextExpected: Double
    let monthlyCost: Double
    let chargeCount: Int
}

struct GoalSettings: Codable, Equatable, Sendable {
    var target: Double
    var monthlyContribution: Double?
    var annualReturnPct: Double

    static let `default` = GoalSettings(target: 1_000_000, monthlyContribution: nil, annualReturnPct: 7)
}

/// Built-in tags, in the web picker's order (lib/categories.ts).
let builtInCategories = [
    "Income", "Transfers", "Rent", "Groceries", "Food & Drinks", "Transport", "Lifestyle",
    "Fitness", "Wellness", "Bills & Utilities", "Subscriptions & Fees", "Travel",
]

enum DayFormat {
    static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func parse(_ s: String) -> Date? { formatter.date(from: String(s.prefix(10))) }
}
