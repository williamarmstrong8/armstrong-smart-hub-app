// Finance math, run through the built bundle the phone loads (Core/Local/finance.js), so the
// test sees exactly what JavaScriptCore runs. Rebuild first: node scripts/hub-js/build.mjs
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

process.env.TZ = "America/New_York";

const bundle = join(dirname(fileURLToPath(import.meta.url)), "../../../../Armstrong-Smart-Hub-App/Core/Local/finance.js");
/** Dec 14 2026, 3pm in New York. */
const NOW = Date.UTC(2026, 11, 14, 20);
const DAY = 86_400;
const now = NOW / 1000;

function load() {
  const RealDate = Date;
  class FixedDate extends RealDate {
    constructor(...args: unknown[]) {
      // @ts-expect-error spread into Date
      super(...(args.length ? args : [NOW]));
    }
    static now() { return NOW; }
  }
  const context: Record<string, unknown> = { console, Intl, Date: FixedDate };
  context.globalThis = context;
  vm.createContext(context);
  vm.runInContext(readFileSync(bundle, "utf8"), context);
  return (context.__require as (name: string) => any)("lib/finance");
}
const finance = load();

type Tx = { id?: string; amount: number; description: string; daysAgo?: number; posted?: number; pending?: boolean };
let nextId = 0;
const tx = ({ id, amount, description, daysAgo = 1, posted, pending }: Tx) => ({
  id: id ?? `t${nextId++}`, amount: String(amount), description, payee: description,
  posted: posted ?? now - daysAgo * DAY, pending,
});
const account = (name: string, balance: number, transactions: ReturnType<typeof tx>[], extra: object = {}) => ({
  id: name, name, currency: "USD", balance: String(balance), "balance-date": now - 3600,
  org: { name: "Bank" }, transactions, ...extra,
});
const board = (accounts: object[], readings: object[] = []) =>
  finance.buildDashboard({ errors: [], accounts }, 90, new Map(), [], readings);
const byPayee = (d: any, payee: string) => d.transactions.find((t: any) => t.payee === payee);

test("utility bills paid by ACH count as spending; card payments by ACH stay transfers", () => {
  assert.equal(finance.categorize("BUSINESS TO BUSINESS ACH CON ED OF NY CECONY", -89), "Bills & Utilities");
  assert.equal(finance.categorize("BUSINESS TO BUSINESS ACH Rocket Money Premium", -6), "Subscriptions & Fees");
  assert.equal(finance.categorize("AMERICAN EXPRESS ACH PMT", -500), "Transfers");
  assert.equal(finance.categorize("CAPITAL ONE CRCARDPMT", -300), "Transfers");
  assert.equal(finance.categorize("DISCOVER E-PAYMENT", -100), "Transfers");
});

test("keyword collisions: gas bills, Rent the Runway, MAX, interest earned", () => {
  assert.equal(finance.categorize("NATIONAL GRID GAS BILL", -60), "Bills & Utilities");
  assert.equal(finance.categorize("SHELL OIL 5521", -40), "Transport");
  assert.notEqual(finance.categorize("RENT THE RUNWAY", -90), "Bills & Utilities");
  assert.notEqual(finance.categorize("MAX BRENNER NYC", -50), "Subscriptions & Fees");
  assert.equal(finance.categorize("HBO MAX", -16), "Subscriptions & Fees");
  assert.equal(finance.categorize("INTEREST PAYMENT", 3), "Income");
  assert.equal(finance.categorize("INTEREST CHARGE", -3), "Subscriptions & Fees");
});

test("Venmo nets both ways under Food & Drinks; Zelle is asked about", () => {
  const out = finance.categorizeWithConfidence("Transfer to Venmo VENMO PAYMENT", -40);
  assert.deepEqual({ ...out }, { category: "Food & Drinks", confident: false });
  const back = finance.categorizeWithConfidence("Transfer from Venmo VENMO CASHOUT", 100);
  assert.deepEqual({ ...back }, { category: "Food & Drinks", confident: true });
  const zelle = finance.categorizeWithConfidence("ZELLE FROM IAN", 42);
  assert.deepEqual({ ...zelle }, { category: "Transfers", confident: false });

  const d = finance.buildDashboard(
    { errors: [], accounts: [account("Checking", 1000, [
      tx({ id: "in", amount: 100, description: "Transfer from Venmo" }),
      tx({ id: "out", amount: -40, description: "Transfer to Venmo" }),
      tx({ amount: -80, description: "Joe's Pizza" }),
    ])] },
    90,
    // Tagged Transfers by hand on both sides: still counted as the split it is.
    new Map([["Checking:in", "Transfers"], ["Checking:out", "Transfers"]]),
  );
  assert.equal(d.monthSpending.byCategory.find((c: any) => c.category === "Food & Drinks").amount, 20);
});

test("refunds and statement credits come off their tag instead of counting as income", () => {
  const d = board([account("Blue Cash Preferred", -200, [
    tx({ amount: -120, description: "AMAZON MKTPLACE" }),
    tx({ amount: 30, description: "AMAZON RETURN" }),
    tx({ amount: -90, description: "TST*TACHI" }),
    tx({ amount: 50, description: "DINING CREDIT $300/YEAR" }),
  ])]);
  const spent = Object.fromEntries(d.monthSpending.byCategory.map((c: any) => [c.category, c.amount]));
  assert.equal(spent.Lifestyle, 90);
  assert.equal(spent["Food & Drinks"], 40);
  assert.equal(d.income30d, 0);
  assert.equal(byPayee(d, "AMAZON RETURN").spend, -30);
});

test("a card paid to $0 is still a card, and a flipped card's charges still cost money", () => {
  const paidOff = board([account("Sapphire Reserve (7041)", 0, [tx({ amount: -25, description: "COFFEE" })])]);
  assert.equal(paidOff.accounts[0].kind, "credit");
  assert.equal(byPayee(paidOff, "COFFEE").netEffect, -25);

  // Reports owed as +300, charges positive, payments negative.
  const flipped = board([account("Visa Signature Card", 300, [
    tx({ amount: 80, description: "WHOLE FOODS" }),
    tx({ amount: -500, description: "PAYMENT THANK YOU" }),
  ])]);
  assert.equal(flipped.accounts[0].flipped, true);
  assert.equal(flipped.netWorth, -300);
  assert.equal(byPayee(flipped, "WHOLE FOODS").netEffect, -80);

  // Paid to $0 and flipped: the old balance-sign test read this one as normal.
  const flippedAtZero = board([account("Visa Signature Card", 0, [tx({ amount: 80, description: "WHOLE FOODS" })])]);
  assert.equal(byPayee(flippedAtZero, "WHOLE FOODS").netEffect, -80);

  // Overpaid in the usual convention: money he's owed, not debt.
  const overpaid = board([account("Freedom Card", 50, [tx({ amount: -20, description: "LYFT" })])]);
  assert.equal(overpaid.netWorth, 50);
  assert.equal(overpaid.accounts[0].magnitude, 0);
  assert.equal(overpaid.totalLiabilities, 0);
});

test("months are New York months: 9pm on Nov 30 is November", () => {
  const ninePmNov30 = Date.UTC(2026, 11, 1, 2) / 1000; // 02:00 UTC Dec 1
  const d = board([account("Checking", 1000, [tx({ amount: -100, description: "LATE DINNER BAR", posted: ninePmNov30 })])]);
  assert.equal(d.monthSpending.total, 0);
  assert.equal(d.cashFlow.find((m: any) => m.month === "2026-11").spending, 100);
});

test("cash flow leaves out the month the history only partly covers", () => {
  const d = board([account("Checking", 1000, [
    tx({ amount: -100, description: "BAR ONE", daysAgo: 85 }), // mid-September
    tx({ amount: -100, description: "BAR TWO", daysAgo: 40 }),
  ])]);
  assert.deepEqual([...d.cashFlow.map((m: any) => m.month)], ["2026-11"]);
});

test("pending charges count, $1 holds don't", () => {
  const d = board([account("Checking", 1000, [
    tx({ amount: -60, description: "BAR PENDING", daysAgo: 0.5, pending: true }),
    tx({ amount: -1, description: "LYFT HOLD", daysAgo: 0.5, pending: true }),
  ])]);
  assert.equal(d.monthSpending.total, 60);
});

test("balance check: matches, gaps, reversed signs, waiting and stale", () => {
  const week = { accountId: "Checking", balance: 1000, at: now - 8 * DAY };
  const moves = [tx({ amount: -100, description: "BAR", daysAgo: 3 }), tx({ amount: 250, description: "PAYROLL", daysAgo: 2 })];

  assert.equal(board([account("Checking", 1150, moves)], [week]).accounts[0].check.status, "ok");

  const off = board([account("Checking", 1100, moves)], [week]).accounts[0].check;
  assert.equal(off.status, "off");
  assert.equal(off.gap, -50);
  assert.equal(off.reversed, false);

  assert.equal(board([account("Checking", 850, moves)], [week]).accounts[0].check.reversed, true);

  assert.equal(board([account("Checking", 1150, moves)]).accounts[0].check.status, "waiting");

  const stale = board([account("Checking", 1150, moves, { "balance-date": now - 5 * DAY })], [week]).accounts[0].check;
  assert.deepEqual({ ...stale }, { status: "stale", days: 5 });

  // Investments aren't checked: prices move the balance.
  assert.equal(board([account("Fidelity Brokerage", 5000, [])]).accounts[0].check, null);
});

test("the brokerage stays out entirely", () => {
  const d = board([
    account("Brokerage ...5639", 148_000, [tx({ amount: -5000, description: "BUY VTI" })]),
    account("Checking", 1000, []),
  ]);
  assert.deepEqual([...d.accounts.map((a: any) => a.name)], ["Checking"]);
  assert.equal(d.netWorth, 1000);
});
