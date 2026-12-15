import { CATEGORIES, UNCATEGORIZED, type Category } from "@/lib/categories";
import {
  accountSetErrors,
  institutionName,
  type SimpleFinAccountSet,
  type SimpleFinTransaction,
} from "@/lib/simplefin";

export { CATEGORIES, UNCATEGORIZED, type Category };

/**
 * Turns a raw SimpleFIN account set into the shapes the dashboard renders.
 * Everything here is pure so the results can be serialized to Client Components.
 */

export type AccountKind = "cash" | "credit" | "loan" | "investment";

export type NormalizedAccount = {
  id: string;
  name: string;
  institution: string;
  currency: string;
  kind: AccountKind;
  /** True when the account represents money owed. */
  isLiability: boolean;
  /** A liability that reports what's owed as positive, so its signs are flipped to match. */
  flipped: boolean;
  /** Balance exactly as reported, signed. */
  rawBalance: number;
  /** Always positive: the magnitude of what is held or owed. */
  magnitude: number;
  /** Signed contribution to net worth (negative for debt). */
  contribution: number;
  availableBalance: number | null;
  balanceDate: number;
  transactionCount: number;
  /** Whether the balance agrees with the transactions; null for investment accounts. */
  check: AccountCheck | null;
};

export type NormalizedTransaction = {
  id: string;
  accountId: string;
  accountName: string;
  institution: string;
  currency: string;
  posted: number;
  /** Signed as reported by the institution. */
  amount: number;
  /** Effect on net worth, sign-corrected for liability accounts. */
  netEffect: number;
  description: string;
  payee: string;
  memo: string | null;
  pending: boolean;
  /** A pending $1 card check (Lyft, gas pumps) that drops off or becomes the real charge. */
  hold: boolean;
  category: Category;
  /**
   * What this adds to spending: positive for a charge, negative for a refund or payback,
   * zero for income, transfers and card checks (see spendingAmount).
   */
  spend: number;
  /** "manual" once the user has picked or confirmed the category. */
  categorySource: "auto" | "manual";
  /**
   * False only when the app is guessing: no rule matched, or only a weak one did. Confident
   * tags are applied without asking; the rest are what the Tag card puts to the user.
   */
  confident: boolean;
};

/** Dividends aren't counted as income anywhere, even if one lands in checking. */
const DIVIDEND = /\bdividends?\b/i;

/** Categories that are internal money movement, not real income or spending. */
const NEUTRAL_CATEGORIES = new Set<Category>(["Transfers"]);

/**
 * Accounts left out of the dashboard entirely: balances, net worth, spending
 * and transactions. The long-term Wells Fargo brokerage is matched by its
 * masked number so the sweep account beside it ("BROKERAGE CASH ...9770")
 * stays in.
 */
const EXCLUDED_ACCOUNTS = [/^brokerage \.\.\.5639\b/i];

export function isExcludedAccount(name: string): boolean {
  return EXCLUDED_ACCOUNTS.some((pattern) => pattern.test(name.trim()));
}

const LIABILITY_PATTERNS =
  /\b(credit|card|visa|mastercard|amex|american express|discover|loan|mortgage|heloc|line of credit|auto ?loan|student)\b/i;
const INVESTMENT_PATTERNS =
  /\b(brokerage|invest|401k|401\(k\)|ira|roth|hsa|portfolio|vanguard|fidelity|schwab|robinhood|etrade|securities)\b/i;

/** The processor prefix rule: a lean, not a match. Toast and Square rows are asked about. */
const WEAK_PATTERN = /\btst ?\*|\bsq ?\*/i;

const CATEGORY_PATTERNS: [Category, RegExp][] = [
  // Card perks paid back as statement credits. They land on the card as money in, and
  // under the tag of what they cover they offset that spending instead of reading as pay.
  ["Food & Drinks", /\b(dining credit|restaurant credit|doordash credit|dashpass credit)\b/i],
  ["Travel", /\b(travel credit|airline (fee )?credit|global entry credit|tsa ?pre ?check credit)\b/i],
  [
    // First, so a landlord's ACH ("APF SABET MANAGEMENT ... ACH") isn't read as a transfer.
    "Rent",
    /\b(apf\W*sabet|sabet manage|sabet mgmt|landlord|property (management|mgmt)|rent payment|monthly rent)/i,
  ],
  [
    // The gym ("TMPL AVE A" on the statement, Ave A in the app). Early, so nothing else claims it.
    "Fitness",
    /\b(tmpl\W*ave\W*a|gym|fitness|peloton|equinox|planet fitness|crunch|blink fitness|orangetheory|barry'?s|soulcycle|solidcore|classpass|climbing|bouldering|yoga|pilates)\b/i,
  ],
  [
    "Transfers",
    // Not a bare "ach": banks put it on any electronic debit, so Con Ed and Rocket Money
    // ("BUSINESS TO BUSINESS ACH ...") were dropping out of spending as transfers. Card
    // payments by ACH still say so ("ACH PMT", "CRCARDPMT", "E-PAYMENT").
    /\b(transfer|xfer|payment thank you|online payment|autopay|auto ?pay|pymt|ach pmt|crcardpmt|e-?payment|directpay|card payment|credit card|credit crd|bill ?pay|paypal transfer)\b/i,
  ],
  [
    "Subscriptions & Fees",
    /\b(interest|fee|overdraft|nsf|service charge|atm fee|foreign transaction|late charge|annual fee)\b/i,
  ],
  [
    // "market" is deliberately guarded: brokerages report money market fund
    // activity on every settlement, which otherwise reads as a grocery run.
    "Groceries",
    /\b(grocery|groceries|supermarket|whole foods|trader joe|safeway|kroger|aldi|costco|sam'?s club|publix|wegmans|sprouts|heb|food ?lion|(?<!money )(?<!stock )market)\b/i,
  ],
  [
    "Food & Drinks",
    /\b(restaurant|cafe|coffee|starbucks|dunkin|mcdonald|chipotle|pizza|sushi|bar|pub|tavern|lounge|saloon|cocktail|wine bar|beer hall|doordash|ubereats|uber eats|grubhub|seamless|postmates|deli|bakery|brewing|brewery|taqueria|diner)\b/i,
  ],
  [
    "Transport",
    // "gas" but not the gas bill ("gas company", "gas & electric"), which is a utility.
    /\b(uber|lyft|taxi|transit|metro|mta|omny|subway pass|bart|caltrain|parking|gas(?! ?(company|co\b|bill|(and|&) ?electric))|shell|chevron|exxon|bp |mobil|fuel|toll|ez ?pass|car wash|auto ?zone|dmv)\b/i,
  ],
  [
    "Travel",
    /\b(airline|airways|air ?lines|delta air|united air|american air|southwest|jetblue|alaska air|hotel|marriott|hilton|hyatt|airbnb|vrbo|expedia|booking\.com|priceline|amtrak|rental car|hertz|avis|enterprise rent)\b/i,
  ],
  [
    // Recurring software and media. Checked before utilities so "internet" or
    // "phone" in a SaaS name doesn't read as a household bill.
    "Subscriptions & Fees",
    /\b(netflix|hulu|spotify|apple music|icloud|disney ?\+?|hbo|max\.com|paramount|peacock|youtube premium|patreon|amazon prime|prime video|squarespace|google workspace|google one|cursor|openai|chatgpt|anthropic|claude\.ai|github|dropbox|notion|figma|adobe|rocket money|vpn|subscription|membership fee)\b/i,
  ],
  [
    "Bills & Utilities",
    /\b(electric|utility|utilities|water|sewer|gas company|con ?ed(ison)?|cecony|national grid|pseg|comcast|xfinity|spectrum|verizon|at&t|t-?mobile|internet|phone|insurance|rent(?!\W*the\W*runway)|mortgage|hoa|storage|waste|energy)\b/i,
  ],
  [
    "Lifestyle",
    /\b(steam|playstation|xbox|nintendo|cinema|theater|theatre|amc|fandango|concert|ticketmaster|stubhub|comedy)\b/i,
  ],
  [
    "Wellness",
    /\b(pharmacy|cvs|walgreens|rite aid|doctor|dental|dentist|medical|clinic|hospital|health|vision|optometr|therapy|therapist|massage|spa|acupuncture|chiropract|physical therapy|headspace|calm|zocdoc|one medical)\b/i,
  ],
  [
    "Lifestyle",
    /\b(amazon|amzn|target|walmart|best buy|home depot|lowe'?s|ikea|etsy|ebay|apple store|nike|zara|h&m|uniqlo|sephora|ulta|macy|nordstrom|wayfair|shop)\b/i,
  ],
  [
    "Income",
    /\b(payroll|direct ?dep|direct deposit|salary|paycheck|employer|refund|reimburse|cashback|cash back|interest earned|tax ref|irs|treas)\b/i,
  ],
  // Last resort: independent merchants rarely match a brand name above, but the
  // payment processor's prefix survives into the statement. Toast ("TST*") sells
  // only to restaurants. Square ("SQ *") is broader — it also serves small
  // retail — so this leans Food & Drinks on the balance of probability rather than
  // certainty, and a wrong guess is one click to fix on the transaction row.
  ["Food & Drinks", WEAK_PATTERN],
];

/**
 * Venmo is a pot for splitting meals and rounds with friends: paybacks come in, his
 * share of the next one goes out. Both directions default to Food & Drinks so they
 * net against each other there (see isSpendingOffset). Counting only the paybacks,
 * as before, shrank Food & Drinks by everything he paid friends.
 */
const VENMO = /\bvenmo\b/i;

/** Other person-to-person money: could be a split, a gift or his own money moving, so always asked. */
const P2P = /\b(zelle|cash ?app|square cash)\b/i;

/** Tags money never counts as spent under, in either direction. */
const NOT_SPENDING = new Set<Category>(["Income", "Transfers"]);

/**
 * Money coming in under a spending tag (a Venmo payback, a return, a card's dining
 * credit) reduces that tag's spending rather than counting as income.
 */
export function isSpendingOffset(
  transaction: Pick<NormalizedTransaction, "netEffect" | "category">,
): boolean {
  return (
    transaction.netEffect > 0 &&
    transaction.category !== UNCATEGORIZED &&
    !NOT_SPENDING.has(transaction.category)
  );
}

/**
 * What one transaction adds to spending: the charge as a positive amount, an offset
 * (refund, payback, credit) as a negative one, and zero for income, transfers and
 * the $1 card checks. The one rule every spending total uses, on the phone too.
 */
export function spendingAmount(
  transaction: Pick<NormalizedTransaction, "netEffect" | "category" | "hold">,
): number {
  if (transaction.hold || NOT_SPENDING.has(transaction.category)) return 0;
  if (transaction.netEffect < 0) return -transaction.netEffect;
  return isSpendingOffset(transaction) ? -transaction.netEffect : 0;
}

/**
 * Payees whose rule is trusted outright: they take their tag without waiting
 * in the review queue.
 */
const TRUSTED_PAYEES: Record<string, RegExp> = {
  Fitness: /\btmpl\W*ave\W*a\b/i,
  Transport: /\b(mta|omny|lyft)\b/i,
  Rent: /\bapf\W*sabet/i,
};

/**
 * Payees that always take one tag, even over a tag remembered from the same merchant.
 * Only a hand-picked tag on that one transaction wins.
 */
const PINNED_PAYEES: [Category, RegExp][] = [["Fitness", /\btmpl\W*ave\W*a\b/i]];

function pinnedCategory(text: string): Category | undefined {
  return PINNED_PAYEES.find(([, pattern]) => pattern.test(text))?.[0];
}

/**
 * Venmo moving between the bank and the pot is the splitting itself. A remembered or
 * hand-picked "Transfers" tag would take one side out of Food & Drinks and leave the
 * other in, so Venmo tagged Transfers counts under Food & Drinks in both directions.
 * Any other tag picked by hand stands.
 */
function venmoPot(category: Category, text: string): Category {
  return category === "Transfers" && VENMO.test(text) ? "Food & Drinks" : category;
}

export function categorize(description: string, amount: number): Category {
  return categorizeWithConfidence(description, amount).category;
}

/**
 * Like categorize, plus whether the rule is one to trust unasked. Not confident: nothing
 * matched, or only the payment-processor prefix did (see the last pattern), or the money is
 * incoming with no rule at all (assumed income).
 */
export function categorizeWithConfidence(
  description: string,
  amount: number,
): { category: Category; confident: boolean } {
  const text = description.toLowerCase();

  // Paybacks in are nearly always a split; money out to Venmo is usually one, so it's asked.
  if (VENMO.test(text)) return { category: "Food & Drinks", confident: amount > 0 };
  if (P2P.test(text)) return { category: "Transfers", confident: false };

  for (const [category, pattern] of CATEGORY_PATTERNS) {
    if (pattern.test(text)) {
      // A pattern like "refund" can appear on a charge; trust the sign over the word.
      if (category === "Income" && amount < 0) continue;
      // Interest paid to him is income, not a fee.
      if (category === "Subscriptions & Fees" && amount > 0 && /\binterest\b/i.test(text)) {
        return { category: "Income", confident: true };
      }
      return { category, confident: pattern !== WEAK_PATTERN };
    }
  }

  return amount > 0 ? { category: "Income", confident: false } : { category: UNCATEGORIZED, confident: false };
}

/** Card products whose names say nothing about credit ("Sapphire Reserve", "Venture X"). */
const CARD_PRODUCTS =
  /\b(sapphire|freedom|slate|venture|quicksilver|savor|spark|platinum card|gold card|blue cash|everyday|cash preferred|double cash|custom cash|active cash|autograph|bilt|apple card|prime visa|world elite)\b/i;
const BANK_ACCOUNT = /\b(checking|savings|banking|money market|share draft)\b/i;
/** A payment arriving to pay down a balance: only cards and loans receive one. */
const PAYMENT_RECEIVED =
  /\b(payment thank you|payment received|autopay pymt|automatic payment|directpay|mobile payment|internet payment|online payment)\b/i;
/** A transaction that is a payment toward the balance, in either sign convention. */
const ANY_PAYMENT = /\b(payment|pymt|autopay|auto ?pay|directpay)\b/i;

type RawTransaction = SimpleFinTransaction;

const statementText = (t: RawTransaction) => `${t.payee ?? ""} ${t.description ?? ""} ${t.memo ?? ""}`;

function classifyAccount(
  name: string,
  institution: string,
  balance: number,
  transactions: RawTransaction[],
): AccountKind {
  const haystack = `${name} ${institution}`;
  if (INVESTMENT_PATTERNS.test(haystack)) return "investment";
  if (/\b(loan|mortgage|heloc|student)\b/i.test(haystack)) return "loan";
  if (LIABILITY_PATTERNS.test(haystack) || CARD_PRODUCTS.test(name)) return "credit";
  if (BANK_ACCOUNT.test(name)) return "cash";
  // A card paid down to $0 has no negative balance to give it away, but its payments still arrive.
  if (transactions.some((t) => parseAmount(t.amount) > 0 && PAYMENT_RECEIVED.test(statementText(t)))) {
    return "credit";
  }
  return balance < 0 ? "credit" : "cash";
}

/**
 * Whether a card or loan reports what's owed as a positive number. SimpleFIN signs
 * everything from the holder's side (charges negative, payments positive, a balance
 * owed negative), and most institutions follow it; a few flip all three. The old test
 * was the sign of the balance, which goes wrong the day a card is paid to $0 or
 * overpaid, so this reads the charges instead: on a flipped account they're positive.
 */
function owedIsPositive(transactions: RawTransaction[], rawBalance: number): boolean {
  let charges = 0;
  let payments = 0;
  for (const t of transactions) {
    const sign = Math.sign(parseAmount(t.amount));
    if (ANY_PAYMENT.test(statementText(t))) payments += sign;
    else charges += sign;
  }
  if (charges !== 0) return charges > 0;
  if (payments !== 0) return payments < 0;
  return rawBalance > 0;
}

function parseAmount(value: string | undefined): number {
  if (value == null) return 0;
  const parsed = Number.parseFloat(String(value).replace(/[^0-9.\-]/g, ""));
  return Number.isFinite(parsed) ? parsed : 0;
}

export type Dashboard = {
  accounts: NormalizedAccount[];
  transactions: NormalizedTransaction[];
  currency: string;
  netWorth: number;
  totalAssets: number;
  totalLiabilities: number;
  errors: string[];
  netWorthSeries: { date: string; value: number }[];
  cashFlow: { month: string; income: number; spending: number; net: number }[];
  spending: {
    windowDays: number;
    total: number;
    byCategory: { category: Category; amount: number; share: number }[];
  };
  /** Spending since the 1st, by category, largest first. */
  monthSpending: {
    total: number;
    /** Spending in the previous month up to the same day of the month. */
    lastMonthToDate: number;
    byCategory: { category: Category; amount: number }[];
  };
  /** Cash sitting in checking and savings (the brokerage's cash sweep is left out with the brokerage). */
  cash: number;
  /** Newly synced transactions still on their auto-suggested tag, newest first. */
  toReview: NormalizedTransaction[];
  income30d: number;
  spending30d: number;
  netFlow30d: number;
  /** Change in net worth across the loaded history window. */
  netWorthChange: number;
};

export function buildDashboard(
  set: SimpleFinAccountSet,
  historyDays: number,
  categoryOverrides: Map<string, Category> = new Map(),
  reviewQueue: readonly string[] = [],
  balanceHistory: readonly BalanceReading[] = [],
): Dashboard {
  const now = Date.now() / 1000;
  const connections = set.connections ?? [];
  const included = set.accounts.filter((account) => !isExcludedAccount(account.name));

  const accounts: NormalizedAccount[] = included.map((account) => {
    const institution = institutionName(account, connections);
    const rawBalance = parseAmount(account.balance);
    const rawTransactions = account.transactions ?? [];
    const kind = classifyAccount(account.name, institution, rawBalance, rawTransactions);
    const isLiability = kind === "credit" || kind === "loan";
    const flipped = isLiability && owedIsPositive(rawTransactions, rawBalance);

    // Institutions disagree on sign for debt: some report -500 owed, some +500. On a
    // liability, magnitude is what's owed (0 when it's paid off or overpaid), and an
    // overpaid card counts toward net worth rather than against it.
    const contribution = flipped ? -rawBalance : rawBalance;
    const magnitude = isLiability ? Math.max(0, -contribution) : Math.abs(rawBalance);

    return {
      id: account.id,
      name: account.name,
      institution,
      currency: account.currency || "USD",
      kind,
      isLiability,
      flipped,
      rawBalance,
      magnitude,
      contribution,
      availableBalance:
        account["available-balance"] != null
          ? parseAmount(account["available-balance"])
          : null,
      balanceDate: account["balance-date"],
      transactionCount: account.transactions?.length ?? 0,
      check:
        kind === "investment"
          ? null
          : checkAccount(account, rawBalance, balanceHistory.filter((r) => r.accountId === account.id), now),
    };
  });

  const accountsById = new Map(accounts.map((a) => [a.id, a]));
  const remembered = rememberMerchants(included, categoryOverrides);

  /**
   * On a liability reported with positive-owed balances, a purchase raises the
   * balance but lowers net worth, so the sign has to be flipped.
   */
  const netEffectSign = (account: NormalizedAccount) => (account.flipped ? -1 : 1);

  const transactions: NormalizedTransaction[] = [];
  for (const account of included) {
    const normalized = accountsById.get(account.id);
    // Investment accounts only hold dividends, buys and sales: none of it is
    // spending or income, so their balance counts toward net worth and their
    // activity is left out.
    if (!normalized || normalized.kind === "investment") continue;
    const sign = netEffectSign(normalized);

    for (const transaction of account.transactions ?? []) {
      const amount = parseAmount(transaction.amount);
      const description = (transaction.payee || transaction.description || "").trim();
      if (DIVIDEND.test(`${description} ${transaction.description ?? ""} ${transaction.memo ?? ""}`)) {
        continue;
      }
      const id = `${account.id}:${transaction.id}`;
      const override = categoryOverrides.get(id);
      const rememberedCategory =
        pinnedCategory(`${description} ${transaction.description ?? ""}`) ?? remembered.get(merchantKey(description));
      const guess = categorizeWithConfidence(
        `${description} ${transaction.memo ?? ""} ${transaction.description ?? ""}`,
        amount * sign,
      );

      const netEffect = amount * sign;
      const category = venmoPot(
        override ?? rememberedCategory ?? guess.category,
        `${description} ${transaction.description ?? ""}`,
      );
      const hold = Boolean(transaction.pending) && Math.abs(amount) <= 1;
      transactions.push({
        id,
        accountId: account.id,
        accountName: normalized.name,
        institution: normalized.institution,
        currency: normalized.currency,
        posted: transaction.transacted_at ?? transaction.posted,
        amount,
        netEffect,
        description: description || "Transaction",
        payee: description || "Transaction",
        memo: transaction.memo?.trim() || null,
        pending: Boolean(transaction.pending),
        hold,
        category,
        spend: spendingAmount({ netEffect, category, hold }),
        categorySource: override ? "manual" : "auto",
        confident: Boolean(override ?? rememberedCategory) || guess.confident,
      });
    }
  }

  transactions.sort((a, b) => b.posted - a.posted);
  const queued = new Set(reviewQueue);

  const totalAssets = accounts
    .reduce((sum, a) => sum + Math.max(a.contribution, 0), 0);
  const totalLiabilities = accounts
    .filter((a) => a.isLiability)
    .reduce((sum, a) => sum + a.magnitude, 0);
  const netWorth = accounts.reduce((sum, a) => sum + a.contribution, 0);

  const netWorthSeries = buildNetWorthSeries(transactions, netWorth, historyDays);

  return {
    accounts: accounts.sort(
      (a, b) => Number(a.isLiability) - Number(b.isLiability) || b.magnitude - a.magnitude,
    ),
    transactions,
    currency: accounts[0]?.currency ?? "USD",
    netWorth,
    totalAssets,
    totalLiabilities,
    errors: accountSetErrors(set),
    netWorthSeries,
    cashFlow: buildCashFlow(transactions, now - historyDays * 86_400),
    spending: buildSpending(transactions, 30),
    monthSpending: buildMonthSpending(transactions),
    cash: accounts
      .filter((a) => a.kind === "cash")
      .reduce((sum, a) => sum + Math.max(a.rawBalance, 0), 0),
    toReview: transactions.filter(
      (t) =>
        !t.hold &&
        t.categorySource === "auto" &&
        !t.confident &&
        queued.has(t.id) &&
        !TRUSTED_PAYEES[t.category]?.test(`${t.payee} ${t.description}`),
    ),
    income30d: sumWindow(transactions, 30, incomeAmount),
    spending30d: Math.max(0, sumWindow(transactions, 30, (t) => t.spend)),
    netFlow30d: sumWindow(transactions, 30, incomeAmount) - Math.max(0, sumWindow(transactions, 30, (t) => t.spend)),
    netWorthChange: netWorthSeries.length
      ? netWorthSeries[netWorthSeries.length - 1].value - netWorthSeries[0].value
      : 0,
  };
}

/** Payee text with store numbers and punctuation stripped, so "Lsu Von Bar #2" matches "Lsu Von Bar". */
function merchantKey(payee: string): string {
  return payee.toLowerCase().replace(/[^a-z]+/g, " ").trim();
}

/**
 * The category last picked by hand for each merchant. New transactions from a
 * merchant you've tagged before inherit that tag as their suggestion, the way
 * Copilot and Monarch learn from corrections, instead of falling back to the
 * keyword rules every time.
 */
function rememberMerchants(
  accounts: SimpleFinAccountSet["accounts"],
  categoryOverrides: Map<string, Category>,
): Map<string, Category> {
  const latest = new Map<string, { category: Category; posted: number }>();

  for (const account of accounts) {
    for (const transaction of account.transactions ?? []) {
      const category = categoryOverrides.get(`${account.id}:${transaction.id}`);
      if (!category) continue;
      const key = merchantKey((transaction.payee || transaction.description || "").trim());
      if (!key) continue;
      const posted = transaction.transacted_at ?? transaction.posted;
      const seen = latest.get(key);
      if (!seen || posted > seen.posted) latest.set(key, { category, posted });
    }
  }

  return new Map([...latest].map(([key, { category }]) => [key, category]));
}

function dayKey(epochSeconds: number): string {
  return new Date(epochSeconds * 1000).toISOString().slice(0, 10);
}

/**
 * What the totals count: everything but transfers and the $1 card checks. Pending
 * charges count too, so the month is current and matches the big number on the
 * phone; when one settles, the sync drops the pending row the bank stopped reporting,
 * so it isn't counted twice.
 */
export function isCountable(transaction: NormalizedTransaction): boolean {
  return !transaction.hold && !NEUTRAL_CATEGORIES.has(transaction.category);
}

/** Income: money in that isn't a refund or payback against spending. */
function incomeAmount(transaction: NormalizedTransaction): number {
  return isCountable(transaction) && transaction.netEffect > 0 && !isSpendingOffset(transaction)
    ? transaction.netEffect
    : 0;
}

function sumWindow(
  transactions: NormalizedTransaction[],
  days: number,
  amount: (t: NormalizedTransaction) => number,
): number {
  const cutoff = Math.floor(Date.now() / 1000) - days * 86_400;
  return transactions.filter((t) => t.posted >= cutoff).reduce((sum, t) => sum + amount(t), 0);
}

/**
 * Months and days are the phone's own (America/New_York for him), not UTC, so a
 * 9pm dinner on the 31st stays in the month it was eaten in.
 */
function monthKey(epochSeconds: number): string {
  const date = new Date(epochSeconds * 1000);
  return `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}`;
}

/**
 * SimpleFIN reports current balances, not balance history, so the trend is
 * reconstructed by walking today's net worth backwards through each day's
 * transactions.
 */
function buildNetWorthSeries(
  transactions: NormalizedTransaction[],
  netWorth: number,
  days: number,
): { date: string; value: number }[] {
  const deltaByDay = new Map<string, number>();
  for (const transaction of transactions) {
    const key = dayKey(transaction.posted);
    deltaByDay.set(key, (deltaByDay.get(key) ?? 0) + transaction.netEffect);
  }

  const series: { date: string; value: number }[] = [];
  let running = netWorth;
  const today = new Date();
  today.setUTCHours(0, 0, 0, 0);

  for (let offset = 0; offset < days; offset += 1) {
    const day = new Date(today);
    day.setUTCDate(day.getUTCDate() - offset);
    const key = day.toISOString().slice(0, 10);

    series.push({ date: key, value: Number(running.toFixed(2)) });
    // Undo this day's activity to arrive at the previous day's closing balance.
    running -= deltaByDay.get(key) ?? 0;
  }

  return series.reverse();
}

/**
 * Income and spending by month. A month the loaded history only partly covers is
 * left out (it would read as a suspiciously cheap month); the current one is kept.
 */
function buildCashFlow(
  transactions: NormalizedTransaction[],
  windowStart: number,
): { month: string; income: number; spending: number; net: number }[] {
  const byMonth = new Map<string, { income: number; spending: number }>();

  for (const transaction of transactions) {
    const key = monthKey(transaction.posted);
    const bucket = byMonth.get(key) ?? { income: 0, spending: 0 };
    bucket.income += incomeAmount(transaction);
    bucket.spending += transaction.spend;
    byMonth.set(key, bucket);
  }

  const start = new Date(windowStart * 1000);
  const firstFullMonth =
    start.getDate() === 1 && start.getHours() === 0 && start.getMinutes() === 0
      ? monthKey(windowStart)
      : monthKey(new Date(start.getFullYear(), start.getMonth() + 1, 1).getTime() / 1000);

  return [...byMonth.entries()]
    .filter(([month]) => month >= firstFullMonth)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([month, bucket]) => {
      const spending = Math.max(0, bucket.spending);
      return {
        month,
        income: Number(bucket.income.toFixed(2)),
        spending: Number(spending.toFixed(2)),
        net: Number((bucket.income - spending).toFixed(2)),
      };
    });
}

/** Spending by category from `from` (inclusive) to `to` (exclusive), largest first. */
function spendingByCategory(transactions: NormalizedTransaction[], from: number, to = Infinity) {
  const byCategory = new Map<Category, number>();
  for (const transaction of transactions) {
    if (transaction.posted < from || transaction.posted >= to || transaction.spend === 0) continue;
    byCategory.set(transaction.category, (byCategory.get(transaction.category) ?? 0) + transaction.spend);
  }
  // Paybacks can exceed what was spent in a category; floor it at zero.
  const categories = [...byCategory.entries()]
    .map(([category, amount]) => ({ category, amount: Math.max(0, amount) }))
    .filter((entry) => entry.amount > 0)
    .sort((a, b) => b.amount - a.amount);
  return { categories, total: categories.reduce((sum, entry) => sum + entry.amount, 0) };
}

function buildMonthSpending(transactions: NormalizedTransaction[]) {
  const now = new Date();
  const year = now.getFullYear();
  const month = now.getMonth();
  const monthStart = new Date(year, month, 1).getTime() / 1000;
  const lastMonthStart = new Date(year, month - 1, 1).getTime() / 1000;
  // Clamp so March 31st compares against the end of February, not March 3rd.
  const daysInLastMonth = new Date(year, month, 0).getDate();
  const lastMonthCutoff = new Date(year, month - 1, Math.min(now.getDate(), daysInLastMonth) + 1).getTime() / 1000;

  const thisMonth = spendingByCategory(transactions, monthStart);
  const lastMonth = spendingByCategory(transactions, lastMonthStart, lastMonthCutoff);

  return {
    total: Number(thisMonth.total.toFixed(2)),
    lastMonthToDate: Number(lastMonth.total.toFixed(2)),
    byCategory: thisMonth.categories.map(({ category, amount }) => ({
      category,
      amount: Number(amount.toFixed(2)),
    })),
  };
}

function buildSpending(transactions: NormalizedTransaction[], windowDays: number) {
  const { categories, total } = spendingByCategory(transactions, Math.floor(Date.now() / 1000) - windowDays * 86_400);
  return {
    windowDays,
    total: Number(total.toFixed(2)),
    byCategory: categories.map(({ category, amount }) => ({
      category,
      amount: Number(amount.toFixed(2)),
      share: total > 0 ? amount / total : 0,
    })),
  };
}

// MARK: Balance checks

/** One saved reading of an account's balance, from a past sync. */
export type BalanceReading = { accountId: string; balance: number; at: number };

/**
 * Whether an account's balance agrees with its transactions since an earlier reading:
 * the balance should have moved by exactly what posted in between. When it doesn't,
 * something is missing, doubled, or signed the wrong way, and the numbers built on
 * that account can't be trusted until it's looked at.
 */
export type AccountCheck =
  | { status: "ok"; since: number }
  | { status: "off"; since: number; gap: number; reversed: boolean }
  | { status: "stale"; days: number }
  | { status: "waiting" };

const CHECK_TOLERANCE = 1;
const DAY = 86_400;

function checkAccount(
  account: SimpleFinAccountSet["accounts"][number],
  rawBalance: number,
  readings: readonly BalanceReading[],
  now: number,
): AccountCheck {
  const asOf = account["balance-date"];
  const age = Math.floor((now - asOf) / DAY);
  if (age >= 3) return { status: "stale", days: age };

  // The newest reading at least a week old, else the oldest that's at least a day old.
  const earlier = readings
    .filter((r) => r.at <= asOf - DAY && r.at >= asOf - 40 * DAY)
    .sort((a, b) => b.at - a.at);
  const baseline = earlier.find((r) => r.at <= asOf - 7 * DAY) ?? earlier[earlier.length - 1];
  if (!baseline) return { status: "waiting" };

  const moved = rawBalance - baseline.balance;
  const rows = (account.transactions ?? []).map((t) => ({
    posted: t.transacted_at ?? t.posted,
    amount: parseAmount(t.amount),
    pending: Boolean(t.pending),
  }));

  // Banks date a transaction to the day (often noon UTC) and may or may not count
  // pending charges in the balance, so each reasonable reading of the window is tried.
  const startOfDay = Math.floor(baseline.at / DAY) * DAY;
  const starts = [baseline.at, startOfDay, startOfDay + DAY];
  const ends = [asOf, Infinity];
  let best = Infinity;
  let bestSigned = 0;
  let bestReversed = Infinity;
  for (const from of starts) {
    for (const to of ends) {
      for (const withPending of [false, true]) {
        const sum = rows
          .filter((t) => t.posted > from && t.posted <= to && (withPending || !t.pending))
          .reduce((total, t) => total + t.amount, 0);
        const gap = moved - sum;
        if (Math.abs(gap) < best) {
          best = Math.abs(gap);
          bestSigned = gap;
        }
        if (Math.abs(sum) > CHECK_TOLERANCE) bestReversed = Math.min(bestReversed, Math.abs(moved + sum));
      }
    }
  }

  if (best <= CHECK_TOLERANCE) return { status: "ok", since: baseline.at };
  return {
    status: "off",
    since: baseline.at,
    gap: Number(bestSigned.toFixed(2)),
    reversed: bestReversed <= CHECK_TOLERANCE,
  };
}
