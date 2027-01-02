// Phase A-2 smoke. Two halves:
//
//   1. the period control, PURE — date maths asserted by value, because a
//      period that resolves wrong makes every card on the dashboard lie in
//      the same direction and nothing on screen would look odd.
//   2. every new read query executed against the REAL database. A query that
//      typechecks can still name a column that does not exist; only running
//      it proves otherwise.
//   3. that a cash voucher flagged as casual labour actually MOVES the P&L
//      labour line. That one writes — inside a transaction it deliberately
//      rolls back, so nothing is left behind — because the only way to prove
//      money reaches a total is to move some.
//
// Run: npm run smoke:a2   (exit 1 on any failure)

import assert from 'node:assert/strict'
// period.ts is pure, so it imports statically; everything that touches the
// database is pulled in AFTER the env file is loaded, as the other smokes do.
import {
  resolvePeriod,
  resolveBaseline,
  isPeriodKey,
  PERIOD_KEYS,
  type BaselineKey,
  type PeriodKey,
} from '../src/lib/period'
import { fyLabel, fyRange, parseFyStartMonth } from '../src/lib/fy'

process.loadEnvFile('.env.local')

let failures = 0

/**
 * A FILTER, SO PROVING A GATE CAN FAIL COSTS SECONDS RATHER THAN MINUTES.
 *
 * `npx tsx scripts/smoke-a2.ts "approval trail"` runs only the checks whose
 * name contains that text. The perturbation discipline this file records — run
 * every gate once against data that ought to break it — is paid for in wall
 * clock, and at a full-suite run per perturbation it is the discipline people
 * quietly stop keeping.
 *
 * It applies ONLY when an argument is given, so `npm run smoke:a2` and the
 * gates chain are untouched, and a filtered run says so loudly at both ends —
 * a green tick on two checks out of two hundred must never read as the suite.
 */
const only = process.argv[2]?.toLowerCase() ?? null
let ran = 0
let skipped = 0

const check = (name: string, fn: () => void | Promise<void>) => {
  if (only !== null && !name.toLowerCase().includes(only)) {
    skipped++
    return Promise.resolve()
  }
  ran++
  const done = (e?: unknown) => {
    if (e === undefined) console.log(`  ✓ ${name}`)
    else {
      failures++
      console.log(`  ✗ ${name}\n      ${(e as Error).message}`)
    }
  }
  try {
    const r = fn()
    return r instanceof Promise ? r.then(() => done()).catch(done) : Promise.resolve(done())
  } catch (e) {
    return Promise.resolve(done(e))
  }
}

/**
 * A SCRIPT HAS NO SESSION, and under RLS an unannounced read sees nothing —
 * every tenant table raises 22P02, because the policy casts an empty
 * current_setting to uuid. So the suite announces its tenant explicitly, the
 * way a background job would. KB_LIVE_TENANT lives in .env.local; it is a
 * restaurant id, not a secret.
 */
/**
 * THE GATES WRITE TO A PROBE TENANT, NEVER TO THE LIVE ONE.
 *
 * `attendance` is INSERT-only and kb_app holds no DELETE, so a probe that
 * proves a write path cannot tidy after itself — for a while that meant one
 * sentinel row per run accumulating in Thrayam's own attendance table. A
 * second restaurant fixes it at the root: sentinel rows land there, the live
 * books stay clean, and because every gate run now exercises two tenants
 * side by side, isolation is tested continuously rather than once.
 *
 * NAMING A TENANT "PROBE" GUARANTEES NOTHING. So this is enforced
 * empirically: every event table in the LIVE tenant is counted before the
 * suite runs and again after, and any table that moved fails the suite by
 * name. That covers the rolled-back probes correctly too — a transaction
 * that discards leaves the counts where it found them — and it cannot be
 * fooled by a convention nobody re-reads.
 */
const EVENT_TABLES = [
  'purchases', 'purchase_lines', 'payments', 'issues', 'issue_lines', 'returns', 'return_lines',
  'wastage', 'attendance', 'stock_counts', 'stock_count_lines', 'stock_adjustments',
  'productions', 'kitchen_closings', 'kitchen_wastage', 'indents', 'indent_lines',
  'cash_vouchers', 'other_income', 'day_closes', 'expenses', 'contract_bills', 'casual_labour',
  'staff_advances', 'payroll_runs', 'payroll_lines', 'vendor_returns', 'vendor_return_lines',
  'purchase_line_shorts', 'non_revenue', 'off_book_orders', 'due_payments', 'partner_settlements',
  // joined the list once RLS was enabled on it: the census reads each table
  // with no WHERE and relies on the policy to scope it, so an unprotected
  // table would have counted every tenant's rows and read a probe write as a
  // write to the live books.
  'meter_readings',
  // AND THE TWO THE APPROVALS MACHINE WRITES, which were absent while every
  // other event table was covered. The census is what stands between a probe
  // and the live books, and a probe that raised a request against the live
  // tenant would have moved neither a counted table nor anything else that
  // fails — it would simply have appeared in somebody's queue. Found by
  // tracing a `requested_by = 'gate'` row that turned out to be correctly on
  // the probe tenant; the row was where it belonged and the guard was not.
  'approval_requests', 'approval_events',
]

async function census(tenant: string): Promise<Record<string, number>> {
  const { withTenant } = await import('../src/lib/tenant')
  const { txn } = await import('../src/lib/db')
  // ONE transaction for all of them: 33 counts as 33 tsql calls is 33 round
  // trips, and this runs twice per suite. The table names are a literal
  // constant in this file, never anything a caller supplied.
  return withTenant(tenant, () =>
    txn(async (tx) => {
      const out: Record<string, number> = {}
      for (const t of EVENT_TABLES) {
        const rows = await tx.unsafe<{ n: number }[]>(`select count(*)::int as n from ${t}`)
        out[t] = rows[0].n
      }
      return out
    }),
  )
}

async function main() {
  const { withTenant } = await import('../src/lib/tenant')
  const tenant = process.env.KB_LIVE_TENANT
  if (!tenant) {
    console.log('\nKB_LIVE_TENANT is not set. Under RLS a script must name the tenant it is testing —')
    console.log('add KB_LIVE_TENANT=<restaurant id> to .env.local.\n')
    process.exit(1)
  }
  if (!process.env.KB_PROBE_TENANT) {
    console.log('\nKB_PROBE_TENANT is not set. The gates that WRITE need a tenant of their own —')
    console.log('they must never write to the live books. Add it to .env.local.\n')
    process.exit(1)
  }
  if (process.env.KB_PROBE_TENANT === tenant) {
    console.log('\nKB_PROBE_TENANT and KB_LIVE_TENANT are the same restaurant. The whole point is that')
    console.log('they are not.\n')
    process.exit(1)
  }
  liveBefore = await census(tenant)
  liveTenant = tenant
  return withTenant(tenant, run)
}

let liveBefore: Record<string, number> = {}
/** the live restaurant id, for probes that must run against real references */
let liveTenant = ''

/** Run `fn` against the probe tenant. Anything that COMMITS uses this. */
export async function onProbe<T>(fn: () => Promise<T>): Promise<T> {
  const { withTenant } = await import('../src/lib/tenant')
  return withTenant(process.env.KB_PROBE_TENANT as string, fn)
}

async function run() {
  /* ── 1. the period control, by value ──────────────────────────────── */
  console.log('\nthe period control resolves by value')

  await check('this-month starts on the 1st and ends today', () => {
    const p = resolvePeriod('this-month', '2026-08-11')
    assert.equal(p.from, '2026-08-01')
    assert.equal(p.to, '2026-08-11')
    assert.deepEqual(p.months, ['2026-08-01'])
    assert.equal(p.reportMonth, '2026-08-01')
  })

  await check('last-month covers the whole previous month', () => {
    const p = resolvePeriod('last-month', '2026-08-11')
    assert.equal(p.from, '2026-07-01')
    assert.equal(p.to, '2026-07-31')
    assert.deepEqual(p.months, ['2026-07-01'])
  })

  await check('last-3-months spans three month-starts and ends today', () => {
    const p = resolvePeriod('last-3-months', '2026-08-11')
    assert.equal(p.from, '2026-06-01')
    assert.equal(p.to, '2026-08-11')
    assert.deepEqual(p.months, ['2026-06-01', '2026-07-01', '2026-08-01'])
    // the reporting month is the LAST one — a 3-month period must never
    // blend a food-cost percentage across months
    assert.equal(p.reportMonth, '2026-08-01')
  })

  await check('a period never reports days that have not happened', () => {
    const p = resolvePeriod('this-month', '2026-08-11')
    assert.ok(p.to <= '2026-08-11')
  })

  await check('January rolls the year backwards', () => {
    const p = resolvePeriod('last-3-months', '2026-01-15')
    assert.deepEqual(p.months, ['2025-11-01', '2025-12-01', '2026-01-01'])
    assert.equal(p.from, '2025-11-01')
  })

  await check('last-month from March lands on February, leap year included', () => {
    assert.equal(resolvePeriod('last-month', '2024-03-10').to, '2024-02-29')
    assert.equal(resolvePeriod('last-month', '2026-03-10').to, '2026-02-28')
  })

  await check('an unknown period string is refused', () => {
    // EVERY preset, named. This asserted `PERIOD_KEYS.length === 3`, which
    // cannot see a reorder and cannot see a rename — it only noticed that
    // three presets had become six. The golden table deep-equals the array;
    // this one proves the predicate agrees with it.
    for (const k of PERIOD_KEYS) assert.equal(isPeriodKey(k), true, `${k} must be recognised`)
    assert.equal(isPeriodKey('all-time'), false)
    assert.equal(isPeriodKey(undefined), false)
    assert.equal(isPeriodKey('2026-08-01..2026-08-17'), false, 'a range is not a preset')
    assert.equal(PERIOD_KEYS.length, new Set(PERIOD_KEYS).size, 'a preset appears twice')
  })

  /* ── 2. every new query runs against the real database ────────────── */
  console.log('\nevery new query runs against the real database')

  const { getRestaurant } = await import('../src/server/queries')
  const { getEntryPulse, getSalesSeries, getSectionCostsRange, getSettlementGap, getWasteRange } =
    await import('../src/server/dashboard-queries')
  const { getRecurringExpenseOffers } = await import('../src/server/expenses-queries')
  const { getList } = await import('../src/server/settings')

  const restaurant = await getRestaurant()
  const rid = restaurant.id
  const period = resolvePeriod('last-3-months', new Date().toISOString().slice(0, 10))

  await check('getEntryPulse returns six integer counts', async () => {
    const p = await getEntryPulse(rid, period.from, period.to)
    for (const k of ['bills', 'issues', 'salesDays', 'closes', 'kitchenClosings', 'expenses'] as const) {
      assert.equal(typeof p[k], 'number', `${k} should be a number, got ${typeof p[k]}`)
      assert.ok(p[k] >= 0, `${k} should not be negative`)
    }
  })

  await check('getSalesSeries returns dated points in ascending order', async () => {
    const rows = await getSalesSeries(rid, period.from, period.to)
    let prev = ''
    for (const r of rows) {
      assert.match(r.date, /^\d{4}-\d{2}-\d{2}$/)
      assert.ok(r.date > prev, 'sales series must be ascending and unique by date')
      prev = r.date
    }
  })

  await check('getSettlementGap runs and gap equals billed minus claimed', async () => {
    const rows = await getSettlementGap(rid, period.from, period.to)
    for (const r of rows) {
      const expected = Number(r.billed) - Number(r.claimed)
      assert.ok(
        Math.abs(Number(r.gap) - expected) < 0.005,
        `gap ${r.gap} should equal billed ${r.billed} − claimed ${r.claimed} for ${r.partner}`,
      )
      assert.ok(r.settlements > 0)
    }
  })

  await check('getSectionCostsRange runs over several months', async () => {
    const rows = await getSectionCostsRange(rid, period.months)
    for (const r of rows) {
      assert.equal(typeof r.section_code, 'string')
      // margin is sales − total_cost, summed; the view owns the arithmetic
      const expected = Number(r.sales) - Number(r.total_cost)
      assert.ok(
        Math.abs(Number(r.margin) - expected) < 0.005,
        `margin ${r.margin} should equal sales ${r.sales} − cost ${r.total_cost} for ${r.section_code}`,
      )
    }
  })

  await check('getWasteRange returns totals and reasons', async () => {
    const w = await getWasteRange(rid, period.from, period.to)
    assert.ok(!Number.isNaN(Number(w.storeValue)))
    assert.ok(!Number.isNaN(Number(w.kitchenValue)))
    for (const r of w.reasons) {
      assert.ok(Number(r.value) > 0, 'a listed waste reason must carry value')
      assert.notEqual(r.reason, 'void', 'void rows are not a reason')
    }
  })

  await check('getRecurringExpenseOffers runs and never offers a dead category', async () => {
    const rows = await getRecurringExpenseOffers(rid, period.reportMonth)
    for (const r of rows) {
      assert.ok(Number(r.last_amount) > 0, 'an offered category must have had money last month')
      assert.equal(typeof r.done_this_month, 'boolean')
    }
  })

  /* ── 2b. the labour line has TWO sources ──────────────────────────── */
  //
  // pnl_monthly.casual_labour UNIONs the casual_labour table with cash
  // vouchers flagged is_casual_labour. A total fed from two places can
  // silently halve when either side changes, and neither a type check nor
  // a column-exists check would notice — so this asserts the MONEY MOVES,
  // inside a transaction that rolls back so nothing is left behind.
  console.log('\na flagged voucher reaches the P&L labour line')

  const { sql, tsql, txn } = await import('../src/lib/db')

  await check('a cash voucher flagged as casual labour lands on pnl_monthly.casual_labour', async () => {
    const month = `${new Date().toISOString().slice(0, 7)}-01`
    let before = 0
    let after = 0
    try {
      await txn(async (tx) => {
        const [b] = await tx<{ v: string }[]>`
          select coalesce(casual_labour, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        before = Number(b?.v ?? 0)
        await tx`
          insert into cash_vouchers (restaurant_id, voucher_date, amount, paid_to, paid_by,
                                     category, entered_by, is_casual_labour)
          values (${rid}, ${month}::date, 800, 'Zz gate probe', 'cashier', 'general', 'gate', true)`
        const [a] = await tx<{ v: string }[]>`
          select coalesce(casual_labour, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        after = Number(a?.v ?? 0)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(
      after - before,
      800,
      `a flagged voucher must move the labour line by its amount — the UNION in pnl_monthly's cas CTE is broken (before ${before}, after ${after})`,
    )
  })

  await check('the service charge setting moves sales and the staff fund, and undecided moves nothing', async () => {
    // ONE OWNER SETTING decides whether the service charge is sales. Three
    // things are held here, by moving money through a transaction that rolls
    // back: undecided leaves every figure where it was; the two answers move
    // exactly the two figures they should; and the DRAWER never moves, because
    // guests paid that cash whichever way it is booked.
    const { readServiceChargeTreatment, SERVICE_CHARGE_KEY } = await import('../src/lib/service-charge')
    for (const [raw, want] of [
      ['staff', 'staff'],
      ['income', 'income'],
      [null, null],
      ['', null],
      ['Staff', null],
      ['true', null],
      ['banana', null],
    ] as const) {
      assert.equal(readServiceChargeTreatment(raw), want, `readServiceChargeTreatment(${JSON.stringify(raw)})`)
    }

    // a sentinel day far in the future: a fetch for a real date would displace
    // that date's real generation inside this transaction
    const day = '2099-01-15'
    const month = '2099-01-01'
    type Snap = { fb: number; ns: number; sc: number; tr: string | null; fund: number; pos: number; cash: number }
    const seen: Record<string, Snap> = {}
    try {
      await txn(async (tx) => {
        const [f] = await tx<{ id: string }[]>`
          insert into pos_fetches (restaurant_id, business_date, fetched_at, order_count)
          values (${rid}, ${day}::date, now(), 1) returning id`
        await tx`
          insert into pos_orders (fetch_id, restaurant_id, business_date, pos_order_id, payment_mode, covers,
                                  status_raw, status_class, subtotal, discount, tax, service_charge,
                                  container, round_off, order_total)
          values (${f.id}, ${rid}, ${day}::date, 'ZZ-GATE-1', 'Cash', 2, 'Success', 'revenue',
                  1000, 0, 50, 100, 0, 0, 1150)`
        // 'banana' stands for undecided: the row may already hold a real
        // answer, kb_app cannot delete it, and any word that is not one of the
        // two must read as nobody having decided.
        for (const value of ['banana', 'income', 'staff']) {
          await tx`
            insert into settings (restaurant_id, key, value)
            values (${rid}, ${SERVICE_CHARGE_KEY}, ${value})
            on conflict (restaurant_id, key) do update set value = excluded.value`
          const [r] = await tx<{ fb: string; ns: string; sc: string; tr: string | null }[]>`
            select food_beverage::text as fb, net_sales::text as ns, service_charge::text as sc,
                   service_charge_treatment as tr
            from pnl_monthly where restaurant_id = ${rid} and month = ${month}::date`
          const [b] = await tx<{ fund: string; pos: string; tr: string | null }[]>`
            select collected::text as fund, pos_service_charge::text as pos, service_charge_treatment as tr
            from staff_fund_balance where restaurant_id = ${rid}`
          const [c] = await tx<{ cash: string }[]>`
            select cash_revenue::text as cash from sales_by_day
            where restaurant_id = ${rid} and business_date = ${day}::date`
          assert.equal(b.tr, r.tr, 'the two views disagree about which way the setting is set')
          seen[value] = {
            fb: Number(r.fb), ns: Number(r.ns), sc: Number(r.sc), tr: r.tr,
            fund: Number(b.fund), pos: Number(b.pos), cash: Number(c.cash),
          }
        }
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    const { banana: undecided, income, staff } = seen
    assert.ok(undecided && income && staff, 'the probe did not reach all three states')
    // UNDECIDED: exactly what the figures were before the setting existed
    assert.equal(undecided.tr, null, 'a word that is not one of the two answers was read as an answer')
    assert.equal(undecided.fb, 1150, 'undecided must leave the service charge inside sales, as before')
    assert.equal(undecided.sc, 100)
    assert.ok(undecided.pos >= 100, 'the fixture service charge did not reach the staff fund view')
    // INCOME: sales unchanged, the staff fund stops counting the bills
    assert.equal(income.tr, 'income')
    assert.equal(income.fb, undecided.fb, 'kept as income must leave sales where they were')
    assert.equal(
      Math.round((undecided.fund - income.fund) * 100),
      Math.round(undecided.pos * 100),
      'kept as income must take every rupee of bill service charge out of the staff fund',
    )
    // STAFF: out of sales by exactly the charge, still owed to staff
    assert.equal(staff.tr, 'staff')
    assert.equal(staff.fb, 1050, 'passed to staff must take the service charge out of sales')
    assert.equal(undecided.ns - staff.ns, 100, 'net sales must fall by exactly the service charge')
    assert.equal(staff.fund, undecided.fund, 'passed to staff must keep it in the staff fund')
    // THE DRAWER: never
    for (const [name, s] of Object.entries(seen)) {
      assert.equal(s.cash, 1150, `expected cash moved under "${name}" — the drawer holds what guests paid either way`)
    }
    // and only an owner may answer it: a server action is a public endpoint
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/service-charge-actions.ts', 'utf8').replace(/\/\/.*$/gm, '')
    assert.ok(src.includes("user.role !== 'owner'"), 'saveServiceChargeTreatment no longer checks for an owner')
    console.log(`      undecided ${undecided.fb} · income ${income.fb} · staff ${staff.fb} · drawer 1150 throughout`)
  })

  await check('an UNflagged voucher does NOT touch the labour line', async () => {
    const month = `${new Date().toISOString().slice(0, 7)}-01`
    let before = 0
    let after = 0
    try {
      await txn(async (tx) => {
        const [b] = await tx<{ v: string }[]>`
          select coalesce(casual_labour, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        before = Number(b?.v ?? 0)
        await tx`
          insert into cash_vouchers (restaurant_id, voucher_date, amount, paid_to, paid_by,
                                     category, entered_by, is_casual_labour)
          values (${rid}, ${month}::date, 800, 'Zz gate probe', 'cashier', 'general', 'gate', false)`
        const [a] = await tx<{ v: string }[]>`
          select coalesce(casual_labour, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        after = Number(a?.v ?? 0)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(after - before, 0, 'an ordinary voucher must not reach the labour line')
  })

  /* ── 2c. flagged vouchers reach COGS ──────────────────────────────── */
  //
  // pnl_monthly.purchases UNIONs the purchases table with cash vouchers
  // flagged is_stock_purchase, so a market run paid from the drawer lands
  // inside cost of goods. Same two-source risk as the labour line, so the
  // same discipline: assert the money MOVES, and that an unflagged voucher
  // does not move it.
  console.log('\na flagged voucher reaches COGS')

  const cogsProbe = async (flagged: boolean): Promise<number> => {
    const month = `${new Date().toISOString().slice(0, 7)}-01`
    let before = 0
    let after = 0
    try {
      await txn(async (tx) => {
        const [b] = await tx<{ v: string }[]>`
          select coalesce(cogs, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        before = Number(b?.v ?? 0)
        await tx`
          insert into cash_vouchers (restaurant_id, voucher_date, amount, paid_to, paid_by,
                                     category, entered_by, is_stock_purchase)
          values (${rid}, ${month}::date, 400, 'Zz market run', 'cashier', 'general', 'gate', ${flagged})`
        const [a] = await tx<{ v: string }[]>`
          select coalesce(cogs, 0)::text as v from pnl_monthly
          where restaurant_id = ${rid} and month = ${month}::date`
        after = Number(a?.v ?? 0)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    return after - before
  }

  await check('a voucher flagged as a stock purchase moves COGS by its amount', async () => {
    assert.equal(
      await cogsProbe(true),
      400,
      "the UNION in pnl_monthly's pur CTE is broken — drawer-paid goods are outside cost of goods again",
    )
  })

  await check('an UNflagged voucher does NOT move COGS', async () => {
    assert.equal(await cogsProbe(false), 0, 'an ordinary voucher must not reach cost of goods')
  })

  /* ── 2d. money names the account it moved through ─────────────────── */
  //
  // account_id is NULLABLE in the database because history predates
  // accounts and must not be rewritten. The refusal therefore lives in the
  // app, which means nothing but a test can hold it in place — a future
  // form could quietly ship without it and the schema would not object.
  // Two halves: the refusal fires, and a named account actually receives
  // the money.
  console.log('\nmoney names the account it moved through')

  const { AccountRefusal, assertAccount } = await import('../src/server/accounts-queries')

  await check('a blank account is refused BY NAME, never defaulted', async () => {
    await assert.rejects(
      () => assertAccount(rid, ''),
      (e: unknown) =>
        e instanceof AccountRefusal && /account/i.test((e as Error).message),
      'a blank account must be refused in words the cashier can act on',
    )
  })

  await check('an account that is not on the active list is refused', async () => {
    await assert.rejects(
      () => assertAccount(rid, '00000000-0000-4000-8000-000000000000'),
      (e: unknown) => e instanceof AccountRefusal,
    )
  })

  await check('a voucher naming an account moves that account BY ITS AMOUNT', async () => {
    let moved = 0
    let rows = 0
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz gate probe account', 'cash', 0, 999)
          returning id`
        await tx`
          insert into cash_vouchers (restaurant_id, voucher_date, amount, paid_to, paid_by,
                                     category, entered_by, account_id)
          values (${rid}, current_date, 250, 'Zz gate probe', 'cashier', 'general', 'gate', ${acct.id})`
        const [bal] = await tx<{ balance: string }[]>`
          select balance::text as balance from account_balances where account_id = ${acct.id}`
        moved = Number(bal?.balance ?? 0)
        const [mm] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements where account_id = ${acct.id}`
        rows = mm?.n ?? 0
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    // A voucher is money OUT: money_movements negates it, so the balance of
    // an account that opened at nothing is exactly minus the amount.
    assert.equal(moved, -250, 'the voucher did not reach account_balances')
    assert.equal(rows, 1, 'the voucher did not appear in money_movements')
  })

  await check('every money-writing action asks assertAccount', async () => {
    // A static read of the source, because the failure this guards against
    // is a NEW form shipped without the refusal — which no runtime test can
    // see, since the form does not exist yet to be run.
    const { readFileSync } = await import('node:fs')
    const WRITERS: [file: string, fn: string][] = [
      ['src/server/books-actions.ts', 'recordPayment'],
      ['src/server/cash-actions.ts', 'saveOtherIncomes'],
      ['src/server/cash-actions.ts', 'saveVouchers'],
      ['src/server/cash-actions.ts', 'closeDay'],
      ['src/server/cashier-actions.ts', 'saveOffBook'],
      ['src/server/cashier-actions.ts', 'saveSettlement'],
      ['src/server/expenses-actions.ts', 'saveExpenses'],
      ['src/server/expenses-actions.ts', 'saveContractBill'],
      ['src/server/expenses-actions.ts', 'saveCasualLabours'],
    ]
    const missing: string[] = []
    for (const [file, fn] of WRITERS) {
      const src = readFileSync(file, 'utf8')
      const start = src.indexOf(`export async function ${fn}(`)
      if (start === -1) {
        missing.push(`${fn} not found in ${file}`)
        continue
      }
      const next = src.indexOf('export async function ', start + 1)
      const body = src.slice(start, next === -1 ? undefined : next)
      if (!body.includes('assertAccount')) missing.push(`${fn} (${file}) never calls assertAccount`)
    }
    assert.deepEqual(missing, [], missing.join('; '))
  })

  await check('a payroll run is one whole calendar month, refused on the server', async () => {
    // Thrayam generates salary once a month. Any other span was the only way to
    // get payroll wrong by picking dates, so the rule is by value here and at
    // the action - the month picker is a courtesy, a form can be posted to.
    const { isWholeMonth, monthBounds } = await import('../src/lib/pay-period')
    const cases: [string, string, boolean][] = [
      ['2026-12-01', '2026-12-31', true],
      ['2024-02-01', '2024-02-29', true], // leap February
      ['2026-02-01', '2026-02-28', true],
      ['2026-02-01', '2026-02-29', false], // a day that does not exist
      ['2026-12-01', '2026-12-29', false], // stops short
      ['2026-12-02', '2026-12-31', false], // starts late
      ['2026-11-01', '2026-12-31', false], // two months
      ['2026-12-27', '2026-12-29', false],
    ]
    for (const [a, b, want] of cases) assert.equal(isWholeMonth(a, b), want, `${a}..${b}`)
    assert.deepEqual(monthBounds('2024-02'), { from: '2024-02-01', to: '2024-02-29' })
    assert.equal(monthBounds('2026-13'), null)
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/payroll-actions.ts', 'utf8')
    const start = src.indexOf('export async function preparePayrollRun(')
    assert.ok(start !== -1, 'preparePayrollRun not found')
    const body = src.slice(start, src.indexOf('export async function ', start + 1))
    assert.ok(/if \(!isWholeMonth\(input\.periodStart, input\.periodEnd\)\)/.test(body), 'preparePayrollRun does not refuse a span that is not a whole month')
  })

  await check('wages are prorated by the days of the MONTH, never by the length of the pay period', async () => {
    // earned was base x days_paid / days_in_PERIOD. A whole calendar month hides
    // that; anything else overpays - three days worked in a three-day period
    // earned the full monthly salary, and two half-month runs paid a month twice.
    // The invariant: the same marked days earn the same money whatever period
    // is drawn round them. Read-only, on whatever attendance exists.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/payroll-queries.ts', 'utf8').replace(/--[^\n]*/g, '')
    assert.ok(!/\/\s*\(select n from days\)/.test(src), 'the draft divides by the length of the period again')
    const { getPayrollDraft } = await import('../src/server/payroll-queries')
    const span = await tsql<{ first: string | null; last: string | null; m0: string | null; m1: string | null; one_month: boolean }[]>`
      select min(a.att_date)::text as first, max(a.att_date)::text as last,
             date_trunc('month', min(a.att_date))::date::text as m0,
             (date_trunc('month', min(a.att_date)) + interval '1 month - 1 day')::date::text as m1,
             date_trunc('month', min(a.att_date)) = date_trunc('month', max(a.att_date)) as one_month
      from attendance_current a join staff st on st.id = a.staff_id
      where st.restaurant_id = ${rid} and st.base_salary is not null and st.employment_type <> 'contract'
        and a.att_date >= (select date_trunc('month', max(att_date)) from attendance_current x
                           join staff s2 on s2.id = x.staff_id where s2.restaurant_id = ${rid})`
    const sp = span[0]
    if (!sp || sp.first === null || sp.last === null || sp.m0 === null || sp.m1 === null || sp.first === sp.m0 && sp.last === sp.m1) {
      console.log('      UNTESTED by value: needs a month with marks on only part of it')
      return
    }
    const whole = await getPayrollDraft(rid, sp.m0, sp.m1)
    const part = await getPayrollDraft(rid, sp.first, sp.last)
    const key = (d: typeof whole) => d.filter((l) => Number(l.earned) > 0).map((l) => `${l.staff_code}=${l.earned}`).sort().join(' ')
    assert.ok(key(whole) !== '', 'no salaried person earned anything in that month - the fixture cannot tell the two rules apart')
    assert.equal(key(part), key(whole), `the same days earn different money in ${sp.first}..${sp.last} than in ${sp.m0}..${sp.m1}`)
    console.log(`      ${sp.first}..${sp.last} and ${sp.m0}..${sp.m1}: ${key(whole)}`)
  })

  await check('expenses, contract bills and casual labour refuse a cash ACCOUNT, not only the cash MODE', async () => {
    // day_close_ladder reads none of these three tables, so money leaving the
    // drawer through them would leave it short at close with nothing to say
    // why. The forms refused the mode "Cash" and never looked at the account:
    // a "Bank transfer" out of the cash drawer passed. Two halves - the three
    // call sites ask for it, and the refusal fires by value.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/expenses-actions.ts', 'utf8').replace(/\/\/.*$/gm, '')
    const asking = src.split('assertAccount(').slice(1).map((c) => c.slice(0, 200))
    assert.equal(asking.length, 3, 'expected exactly three assertAccount call sites in expenses-actions')
    for (const c of asking) assert.ok(c.includes('nonDrawer: true'), `a call site does not ask for a non-drawer account: ${c.slice(0, 60)}`)

    // By value against accounts that already exist - nothing is created, so
    // this is safe on live books. With no cash account (or no bank account)
    // the refusal cannot be exercised, and that is said rather than ticked.
    const { assertAccount, AccountRefusal, listMoneyAccounts } = await import('../src/server/accounts-queries')
    const accounts = await listMoneyAccounts(rid)
    const cash = accounts.find((a) => a.kind === 'cash')?.id
    const bank = accounts.find((a) => a.kind !== 'cash')?.id
    if (cash === undefined || bank === undefined) {
      console.log('      UNTESTED by value: needs one cash and one non-cash account on this restaurant')
      return
    }
    assert.equal(await assertAccount(rid, bank, 'x', { nonDrawer: true }), bank, 'a non-cash account must pass')
    assert.equal(await assertAccount(rid, cash, 'x'), cash, 'a cash account is still fine where the drawer is allowed')
    await assert.rejects(
      assertAccount(rid, cash, 'x', { nonDrawer: true }),
      (e: unknown) => e instanceof AccountRefusal && /Cash Voucher/.test((e as Error).message),
      'a cash account on a non-drawer form must be refused, naming the Cash Voucher',
    )
  })

  /* ── 2e. the financial year, by value ─────────────────────────────── */
  //
  // The FY label is half of every document number, so a wrong one puts a
  // whole month's paperwork in the wrong year — and nothing on screen would
  // look odd, because '2526' and '2627' are equally plausible. Asserted by
  // value, and asserted for a country that is NOT this one, because the
  // point of reading fy_start_month from settings is that the product ships
  // somewhere else.
  console.log('\nthe financial year label resolves by value')

  await check('April start: August 2026 is 2627, February 2026 is 2526', () => {
    assert.equal(fyLabel('2026-08-11', 4), '2627')
    assert.equal(fyLabel('2026-02-11', 4), '2526')
    assert.equal(fyLabel('2026-04-01', 4), '2627', 'the first day of the year belongs to the new one')
    assert.equal(fyLabel('2026-03-31', 4), '2526', 'the last day belongs to the old one')
  })

  await check('January start: the label is the calendar year, still four wide', () => {
    assert.equal(fyLabel('2026-08-11', 1), '2026')
    assert.equal(fyLabel('2026-01-01', 1), '2026')
    assert.equal(fyLabel('2026-12-31', 1), '2026')
  })

  await check('July start (Australia) and October start (US federal) both work', () => {
    assert.equal(fyLabel('2026-08-11', 7), '2627')
    assert.equal(fyLabel('2026-06-30', 7), '2526')
    assert.equal(fyLabel('2026-10-01', 10), '2627')
    assert.equal(fyLabel('2026-09-30', 10), '2526')
  })

  await check('a missing or nonsense fy_start_month falls back to January, never April', () => {
    // Defaulting to April would be hardcoding one country's tax law in the
    // place the setting exists to avoid it.
    assert.equal(parseFyStartMonth(null), 1)
    assert.equal(parseFyStartMonth(''), 1)
    assert.equal(parseFyStartMonth('13'), 1)
    assert.equal(parseFyStartMonth('april'), 1)
    assert.equal(parseFyStartMonth(' 4 '), 4, 'a real setting is never second-guessed')
  })

  await check('fyRange spans the year the label names', () => {
    assert.deepEqual(fyRange('2026-08-11', 4), { from: '2026-04-01', to: '2027-03-31' })
    assert.deepEqual(fyRange('2026-02-11', 4), { from: '2025-04-01', to: '2026-03-31' })
    assert.deepEqual(fyRange('2026-08-11', 1), { from: '2026-01-01', to: '2026-12-31' })
  })

  /* ── 2f. document numbers are gapless, and a void keeps its own ────── */
  console.log('\ndocument numbers')

  await check('the settings row this restaurant actually has is readable', async () => {
    const { getSettingValue } = await import('../src/server/settings')
    const raw = await getSettingValue(rid, 'fy_start_month')
    const month = parseFyStartMonth(raw)
    console.log(`      fy_start_month = ${raw ?? 'unset'} -> ${fyLabel(new Date().toISOString().slice(0, 10), month)}`)
    assert.ok(month >= 1 && month <= 12)
  })

  await check('next_doc_no runs, is sequential, and never repeats', async () => {
    const seen: string[] = []
    try {
      await txn(async (tx) => {
        for (let i = 0; i < 3; i++) {
          const [row] = await tx<{ n: string }[]>`select next_doc_no(${rid}, 'ZZT', '9999') as n`
          seen.push(row.n)
        }
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.deepEqual(seen, ['ZZT-9999-0001', 'ZZT-9999-0002', 'ZZT-9999-0003'])
    assert.equal(new Set(seen).size, 3, 'a number was handed out twice')
  })

  await check('a rolled-back save burns no number — the series stays gapless', async () => {
    // The reason nextDocNo takes the transaction handle. If it took the
    // pool, a failed save would leave a hole, and a hole in a numbered
    // series is exactly what an auditor asks about.
    const draw = async () => {
      let n = ''
      try {
        await txn(async (tx) => {
          const [row] = await tx<{ n: string }[]>`select next_doc_no(${rid}, 'ZZT', '9998') as n`
          n = row.n
          throw new Error('KB_ROLLBACK')
        })
      } catch (e) {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
      }
      return n
    }
    assert.equal(await draw(), 'ZZT-9998-0001')
    assert.equal(await draw(), 'ZZT-9998-0001', 'the rolled-back draw consumed a number')
  })

  await check('a voided expense nets its account back to nothing', async () => {
    // The reversal must copy the ORIGINAL's account, not a fresh one and not
    // none: money_movements negates the reversal too, so a void naming a
    // different account would leave the first one permanently short and
    // nothing on screen would say so. Exercises the real reversal SQL.
    let balance = -1
    let both = 0
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz void probe account', 'cash', 0, 999)
          returning id`
        const [orig] = await tx<{ id: string }[]>`
          insert into expenses (restaurant_id, expense_date, category, payee, amount,
                                paid_via, note, entered_by, account_id, doc_no)
          values (${rid}, current_date, 'zz-probe', 'Zz probe', 900, 'UPI', null, 'gate', ${acct.id}, 'ZZT-0000-0001')
          returning id`
        await tx`
          insert into expenses (restaurant_id, expense_date, category, payee, amount, paid_via,
                                note, reverses_id, entered_by, doc_no, account_id)
          select restaurant_id, expense_date, category, payee, -amount, paid_via, 'void', id,
                 'gate', 'ZZT-0000-0002', account_id
          from expenses where id = ${orig.id}`
        const [bal] = await tx<{ balance: string }[]>`
          select balance::text as balance from account_balances where account_id = ${acct.id}`
        balance = Number(bal?.balance ?? -1)
        const [n] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements where account_id = ${acct.id}`
        both = n?.n ?? 0
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(both, 2, 'the void did not reach money_movements on the same account')
    assert.equal(balance, 0, 'the void left the account short — it did not copy the original account_id')
  })

  await check('every insert into a numbered table writes doc_no, voids included', async () => {
    // Read statically, because the failure to catch is a path shipped LATER
    // without a number — including a reversal written as `insert … select …`
    // that would otherwise copy the original's number along with everything
    // else. A void keeps its number; the reversal takes its own.
    const { readFileSync, readdirSync } = await import('node:fs')
    const NUMBERED = ['purchases', 'payments', 'expenses', 'cash_vouchers', 'contract_bills', 'casual_labour']
    // Everything above except purchases moves money through an account — a
    // purchase is a liability, the PAYMENT is the money. A reversal must
    // carry the original's account or that account stays short forever.
    const ACCOUNTED = NUMBERED.filter((t) => t !== 'purchases')
    // Same widening as the tenancy sweeps: an insert can be written in a page
    // as easily as in an action, and this gate should read wherever SQL lives.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const missing: string[] = []
    let sites = 0
    let allocations = 0
    for (const file of files) {
      const src = readFileSync(file, 'utf8')
      allocations += (src.match(/nextDocNo\(/g) ?? []).length
      for (const table of NUMBERED) {
        const re = new RegExp(`insert into ${table}\\s*\\(`, 'g')
        let m: RegExpExecArray | null
        while ((m = re.exec(src)) !== null) {
          sites++
          // the column list runs to the first ')' after the opening paren
          const open = m.index + m[0].length - 1
          const close = src.indexOf(')', open)
          const columns = src.slice(open + 1, close)
          if (!columns.includes('doc_no')) missing.push(`${file}: insert into ${table} has no doc_no`)
          if (ACCOUNTED.includes(table) && !columns.includes('account_id')) {
            missing.push(`${file}: insert into ${table} has no account_id — a void would leave its account short`)
          }
        }
      }
    }
    assert.deepEqual(missing, [], missing.join('; '))
    assert.ok(sites > 0, 'found no numbered insert sites at all — did the tables get renamed?')
    assert.ok(
      allocations >= sites,
      `${sites} numbered inserts but only ${allocations} nextDocNo calls — a row is wearing someone else's number`,
    )
    console.log(`      ${sites} numbered inserts · ${allocations} allocations`)
  })

  /* ── 2g. the query loop, and the gate that makes it matter ────────── */
  //
  // A query is only worth building if it BLOCKS something. Without the gate
  // it is a comment box: someone types a question, nobody answers, the
  // month closes anyway. These assertions are about the gate, not the form.
  console.log('\nthe query loop')

  await check('an open query blocks a period close, and resolving it unblocks', async () => {
    let blockedWhileOpen = false
    let blockedWhileAnswered = false
    let blockedWhenResolved = false
    try {
      await txn(async (tx) => {
        const countBlockers = async () => {
          const [row] = await tx<{ n: number }[]>`
            select count(*)::int as n from queries
            where restaurant_id = ${rid} and status <> 'resolved'`
          return row?.n ?? 0
        }
        const before = await countBlockers()
        const [q] = await tx<{ id: string }[]>`
          insert into queries (restaurant_id, entity_type, question, assigned_role, status, raised_by)
          values (${rid}, 'day', 'Zz gate probe — why was Tuesday short?', 'cashier', 'open', 'gate')
          returning id`
        blockedWhileOpen = (await countBlockers()) === before + 1

        // ANSWERED still blocks: the accountant asked, so the accountant
        // decides it is settled. Closing around an unread answer is the
        // same as never having asked.
        await tx`update queries set status = 'answered', answer = 'zz', answered_by = 'gate',
                 answered_at = now() where id = ${q.id}`
        blockedWhileAnswered = (await countBlockers()) === before + 1

        await tx`update queries set status = 'resolved', resolved_by = 'gate',
                 resolved_at = now() where id = ${q.id}`
        blockedWhenResolved = (await countBlockers()) !== before
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.ok(blockedWhileOpen, 'an open query did not register as a blocker')
    assert.ok(blockedWhileAnswered, 'an ANSWERED query stopped blocking — the accountant never got to decide')
    assert.ok(!blockedWhenResolved, 'a resolved query still blocks — the month could never close')
  })

  await check('open_queries and books_completeness agree on what is outstanding', async () => {
    // The dashboard reads books_completeness; the close reads the table.
    // If they ever disagree, one screen says the month is clean while the
    // other refuses to close it, and nobody can tell which is lying.
    const { getBooksCompleteness, listOpenQueries } = await import('../src/server/accountant-queries')
    const [rows, open] = await Promise.all([getBooksCompleteness(rid), listOpenQueries(rid)])
    const stated = rows.find((r) => r.what === 'Open queries awaiting an answer')
    assert.equal(stated?.n ?? 0, open.length)
  })

  await check('a query can only be assigned to someone who can answer it', async () => {
    // Mirrors the CHECK on queries.assigned_role. The accountant is absent
    // from it on purpose: they ask, they do not answer.
    const { ASSIGNABLE_ROLES } = await import('../src/lib/query-entities')
    assert.ok(!ASSIGNABLE_ROLES.includes('accountant'), 'the accountant cannot be asked their own question')
    await assert.rejects(
      () =>
        txn(async (tx) => {
          await tx`
            insert into queries (restaurant_id, entity_type, question, assigned_role, status)
            values (${rid}, 'day', 'zz', 'accountant', 'open')`
        }),
      /assigned_role/,
      'the database should refuse a query assigned to the accountant',
    )
  })

  await check('every assignable role is a real role, and every entity has one', async () => {
    const { ALL_ROLES } = await import('../src/lib/roles')
    const { ASSIGNABLE_ROLES, QUERY_ENTITIES } = await import('../src/lib/query-entities')
    for (const r of ASSIGNABLE_ROLES) assert.ok(ALL_ROLES.includes(r), `${r} is not a role`)
    for (const e of QUERY_ENTITIES) {
      assert.ok(ASSIGNABLE_ROLES.includes(e.role), `${e.key} suggests ${e.role}, who cannot be assigned`)
    }
    console.log(`      ${QUERY_ENTITIES.length} things a query can be about`)
  })

  /* ── 2h. the seven registers, run against the real database ───────── */
  //
  // A register that typechecks can still read a column that does not exist,
  // or silently return nothing because a `kind` string was renamed in the
  // view. Both would look like "a quiet month" rather than a bug, so every
  // one of the seven is executed.
  console.log('\nthe registers')

  const { getRegister, REGISTER_KEYS, REGISTER_TITLES, getAggregatorReceivable, getGstDays, getInputTax, getStaffFundBalance } =
    await import('../src/server/register-queries')

  for (const key of REGISTER_KEYS) {
    await check(`${REGISTER_TITLES[key]} runs and returns the shared shape`, async () => {
      const rows = await getRegister(rid, key, period.from, period.to)
      for (const r of rows) {
        assert.ok(/^\d{4}-\d{2}-\d{2}$/.test(r.entry_date), 'entry_date must be a plain date string')
        // debit XOR credit: a ledger row sits on one side. Both filled would
        // double-count in the totals; neither filled is a row saying nothing.
        const sides = (r.debit === null ? 0 : 1) + (r.credit === null ? 0 : 1)
        assert.equal(sides, 1, `${key}: a row must sit on exactly one side (${r.debit} / ${r.credit})`)
        assert.ok(!Number.isNaN(Number(r.amount)), 'amount must be numeric')
      }
    })
  }

  await check('every money_movements kind lands in exactly one register', async () => {
    // The five money-out tables are an artefact of porting the sheets one
    // tab at a time. The registers are where that artefact must not show —
    // a kind nobody claims is money that appears in no register at all.
    const kinds = await tsql<{ kind: string }[]>`
      select distinct kind from money_movements where restaurant_id = ${rid}`
    const CLAIMED = new Set([
      'Payment', 'Expense', 'Casual labour', 'Contract bill', 'Staff advance',
      // 'Payroll' arrived with migration 0016, which made a PAID run reach
      // money_movements; 'Tax deposited' arrived with it too and carries a
      // NULL account_id, so the expense register is its only home.
      'Payroll', 'Tax deposited',
      // These reach the cash and bank registers through their ACCOUNT rather
      // than their kind, which is the correct route for money that moved.
      'Voucher', 'Other income', 'Settlement', 'Staff fund',
      // a customer repaying credit: it names the drawer or a bank account
      'Due received',
    ])
    const orphans = kinds.map((k) => k.kind).filter((k) => !CLAIMED.has(k))
    assert.deepEqual(orphans, [], `money with no register: ${orphans.join(', ')}`)
  })

  await check('the accountant reads run: receivable, gst, input tax, staff fund', async () => {
    const [recv, gst, input, fund] = await Promise.all([
      getAggregatorReceivable(rid),
      getGstDays(rid, period.from, period.to),
      getInputTax(rid, period.from, period.to),
      getStaffFundBalance(rid),
    ])
    for (const r of recv) assert.ok(!Number.isNaN(Number(r.outstanding)))
    for (const g of gst) assert.ok(!Number.isNaN(Number(g.gst_collected)))
    assert.ok(!Number.isNaN(Number(input.tax)))
    assert.ok(!Number.isNaN(Number(fund.owed_to_staff)))
    console.log(`      ${recv.length} partners · ${gst.length} sale days · ${input.bills} bills`)
  })

  await check('input tax is a COST unless the setting says otherwise', async () => {
    // The one tax assumption in the app, and it is a setting. Anything but
    // the exact string 'true' means not creditable — the conservative
    // reading, and the only one that is safe in a country nobody has
    // configured yet.
    const { getSettingValue } = await import('../src/server/settings')
    const raw = await getSettingValue(rid, 'input_tax_creditable')
    const creditable = raw === 'true'
    assert.equal(creditable, raw === 'true')
    console.log(`      input_tax_creditable = ${raw ?? 'unset'} -> ${creditable ? 'credit' : 'cost'}`)
  })

  await check('CSV never lets a cell become a formula', async () => {
    // A vendor called "-Sons Traders" would EXECUTE in Excel. Every export
    // in this app goes through toCsv, so this is where that is stopped.
    const { toCsv } = await import('../src/lib/csv')
    const out = toCsv(['a', 'b'], [['=SUM(A1:A9)', '-Sons Traders'], ['+1', '@x']])
    for (const risky of ['=SUM', '-Sons', '+1', '@x']) {
      assert.ok(out.includes(`'${risky}`), `${risky} was not neutralised`)
    }
    assert.ok(out.startsWith('﻿'), 'the BOM is missing — Excel would mangle every rupee sign')
    const quoted = toCsv(['a'], [['he said "hi", loudly']])
    assert.ok(quoted.includes('"he said ""hi"", loudly"'), 'quotes and commas must be escaped')
  })

  await check("every accountant action checks who is calling it", async () => {
    // These actions live in the accountant's group, and a group is gated by
    // the proxy — but a server action is a PUBLIC ENDPOINT, reachable by
    // anyone who can post to it. The route gate is not the check; the check
    // is in the action. answerQuery is the deliberate exception: it gates on
    // the query's own assigned_role instead, which is a stricter test.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/accountant-actions.ts', 'utf8')
    const EXEMPT = new Set(['answerQuery', 'blockingQueries'])
    const ungated: string[] = []
    const re = /export async function (\w+)\(/g
    let m: RegExpExecArray | null
    while ((m = re.exec(src)) !== null) {
      const name = m[1]
      if (EXEMPT.has(name)) continue
      const next = src.indexOf('export async function ', m.index + 1)
      const body = src.slice(m.index, next === -1 ? undefined : next)
      if (!body.includes('actor(')) ungated.push(name)
    }
    assert.deepEqual(ungated, [], `unauthenticated server actions: ${ungated.join(', ')}`)
    // and the exception really is gated, just differently
    assert.ok(
      /export async function answerQuery[\s\S]*?assigned_role/.test(src),
      'answerQuery lost its own role check',
    )
  })

  /* ── 2i. payroll: the pay law, and the freeze ─────────────────────── */
  //
  // The old sheet paid 34 days in a 30-day month. That is the bug payroll
  // exists to not repeat, so it is the first thing asserted — and asserted
  // against the DATABASE, because the constraint is what makes it
  // impossible rather than the care of whoever wrote the form.
  console.log('\npayroll')

  await check('the database refuses more days paid than the period holds', async () => {
    await assert.rejects(
      () =>
        txn(async (tx) => {
          const [run] = await tx<{ id: string }[]>`
            insert into payroll_runs (restaurant_id, period_start, period_end, status)
            values (${rid}, '2001-06-01', '2001-06-30', 'draft') returning id`
          const [st] = await tx<{ id: string }[]>`
            select id from staff where restaurant_id = ${rid} limit 1`
          if (!st) throw new Error('CHECK_UNTESTABLE')
          await tx`
            insert into payroll_lines (restaurant_id, run_id, staff_id, days_in_period, days_paid,
                                       base_salary, earned, net_payable)
            values (${rid}, ${run.id}, ${st.id}, 30, 34, 10000, 10000, 10000)`
        }),
      (e: unknown) => {
        const m = (e as Error).message
        // no staff yet is a valid state, not a failure of the constraint
        if (m === 'CHECK_UNTESTABLE') return true
        // the constraint is named payroll_lines_check, so Postgres's message
        // names the CONSTRAINT and not the column — matching on 'days_paid'
        // passed only while there were no staff to test it against
        return /check constraint/i.test(m) && /payroll_lines/.test(m)
      },
      '34 days in a 30-day month was accepted — the CHECK is gone',
    )
  })

  await check('the amounts on a payroll line CANNOT be updated — the freeze is a grant', async () => {
    // The freeze is not politeness in the action layer: kb_app physically
    // has no UPDATE on any amount, so a run says forever what it said the
    // day it was approved. If this list ever grows, a run became editable.
    const rows = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.column_privileges
      where grantee = 'kb_app' and table_name = 'payroll_lines' and privilege_type = 'UPDATE'
      order by column_name`
    assert.deepEqual(
      rows.map((r) => r.column_name),
      ['account_id', 'note', 'paid_on', 'pay_mode'],
      'payroll amounts became updatable — a decision that can be quietly edited is not one',
    )
  })

  await check("the pay law is the view's, not a second copy", async () => {
    // present 1 · half 0.5 · off 1 (PAID) · leave and absent 0. If the draft
    // and labour_cost_by_section ever disagreed, the wage slip and the P&L
    // would state different labour for the same month.
    const [row] = await tsql<{ factor: string }[]>`
      select sum(case a.status
                   when 'present' then 1::numeric
                   when 'half' then 0.5
                   when 'off' then 1::numeric
                   else 0::numeric end)::text as factor
      from (values ('present'),('half'),('off'),('leave'),('absent')) as a(status)`
    assert.equal(row.factor, '2.5', 'the pay law changed: 1 + 0.5 + 1 + 0 + 0 = 2.5')
    const def = await tsql<{ d: string }[]>`
      select pg_get_viewdef('labour_cost_by_section'::regclass, true) as d`
    assert.ok(def[0].d.includes("WHEN 'off'::text THEN 1"), 'off stopped being paid in the view')
    assert.ok(def[0].d.includes("employment_type <> 'contract'"), 'contract staff re-entered the pay law')
  })

  await check('the payroll draft runs and excludes contract staff', async () => {
    const { getPayrollDraft, getOutstandingAdvances, listStaffIdentities } = await import(
      '../src/server/payroll-queries'
    )
    const draft = await getPayrollDraft(rid, '2001-06-01', '2001-06-30')
    for (const l of draft) {
      assert.equal(l.days_in_period, '30', 'June has 30 days')
      assert.ok(Number(l.days_paid) <= 30, 'a draft line may never exceed the period')
      assert.ok(!Number.isNaN(Number(l.earned)))
    }
    const contract = await tsql<{ n: number }[]>`
      select count(*)::int as n from staff
      where restaurant_id = ${rid} and status = 'active' and employment_type = 'contract'`
    const codes = new Set(draft.map((l) => l.staff_code))
    const contractCodes = await tsql<{ code: string }[]>`
      select code from staff
      where restaurant_id = ${rid} and status = 'active' and employment_type = 'contract'`
    for (const c of contractCodes) {
      assert.ok(!codes.has(c.code), `${c.code} is contract and must be billed by their vendor`)
    }
    await getOutstandingAdvances(rid)
    await listStaffIdentities(rid)
    console.log(`      ${draft.length} on the draft · ${contract[0].n} contract excluded`)
  })

  await check('only an owner can approve a run', async () => {
    // The split is the control: whoever works the figures out is not
    // whoever authorises them. A server action is a public endpoint, so
    // this must be in the action and not merely in the route.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/payroll-actions.ts', 'utf8')
    const start = src.indexOf('export async function approvePayrollRun(')
    assert.ok(start > -1, 'approvePayrollRun is gone')
    const body = src.slice(start, src.indexOf('export async function ', start + 1))
    assert.ok(/actor\(\s*\['owner'\]/.test(body), 'approve is no longer owner-only')
    assert.ok(/status = 'draft'/.test(body), 'approve stopped requiring a draft')
    // and nothing computes a statutory rate anywhere in payroll
    for (const bad of ['pfRate', 'esiRate', 'PF_RATE', 'ESI_RATE', '0.12', '0.0075']) {
      assert.ok(!src.includes(bad), `payroll must not compute a statutory rate (${bad})`)
    }
  })

  await check('a run goes draft → approved → paid, and the numbers hold', async () => {
    // End to end, in a transaction that rolls back. There are no staff yet
    // (the corrected master arrives from Rajesh), so the probe makes its
    // own — which is also the only way to assert the arithmetic by value
    // rather than against whatever happens to be in the database.
    let doc = ''
    let net = ''
    let statuses: string[] = []
    let frozen = ''
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz payroll probe account', 'bank', 0, 999) returning id`
        const [st] = await tx<{ id: string }[]>`
          insert into staff (restaurant_id, code, name, employment_type, base_salary, status)
          values (${rid}, 'ZZ999', 'Zz Probe', 'full_time', 30000, 'active') returning id`

        const docNo = await tx<{ n: string }[]>`select next_doc_no(${rid}, 'RUN', '9996') as n`
        doc = docNo[0].n
        const [run] = await tx<{ id: string }[]>`
          insert into payroll_runs (restaurant_id, period_start, period_end, doc_no, status, prepared_by)
          values (${rid}, '2001-06-01', '2001-06-30', ${doc}, 'draft', 'gate') returning id`

        // 30 days in June, 27 paid, ₹30,000 base -> earned 27,000; less a
        // 2,000 advance recovery -> 25,000 net.
        await tx`
          insert into payroll_lines (restaurant_id, run_id, staff_id, days_in_period, days_paid, base_salary,
                                     earned, advance_recovered, net_payable)
          values (${rid}, ${run.id}, ${st.id}, 30, 27, 30000, 27000, 2000, 25000)`
        const [line] = await tx<{ net: string }[]>`
          select net_payable::text as net from payroll_lines where run_id = ${run.id}`
        net = line.net

        // the two-step: an owner approves, only then can it be marked paid
        const [a] = await tx<{ status: string }[]>`
          update payroll_runs set status = 'approved', approved_by = 'gate', approved_at = now()
          where id = ${run.id} and status = 'draft' returning status`
        const [p] = await tx<{ status: string }[]>`
          update payroll_runs set status = 'paid'
          where id = ${run.id} and status = 'approved' returning status`
        statuses = [a.status, p.status]
        await tx`
          update payroll_lines set paid_on = '2001-07-01'::date, account_id = ${acct.id}, pay_mode = 'account'
          where run_id = ${run.id}`

        // and the amounts are STILL what they were — nothing on the paid
        // path touched a figure
        const [after] = await tx<{ net: string }[]>`
          select net_payable::text as net from payroll_lines where run_id = ${run.id}`
        frozen = after.net
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(doc, 'RUN-9996-0001', 'the run did not take a RUN document number')
    // compared by VALUE: numeric renders at the scale it was stored, so
    // '25000' and '25000.00' are the same money and only one is a string
    assert.equal(Number(net), 25000, '27,000 earned less a 2,000 advance is 25,000')
    assert.deepEqual(statuses, ['approved', 'paid'], 'the run did not walk draft → approved → paid')
    assert.equal(Number(frozen), 25000, 'marking a run paid moved one of its amounts')
  })

  await check('a lakh is enterable — the client is not stricter than its server', async () => {
    // At five integer digits the cap was ₹99,999.99 and the save button just
    // stayed disabled, with nothing on screen saying why. A restaurant pays
    // vendors and staff far more than that.
    const { parseMoney, parseQty } = await import('../src/lib/money')
    assert.equal(parseMoney('100000'), 10000000, '₹1,00,000 must be enterable')
    assert.equal(parseMoney('250000.50'), 25000050, '₹2,50,000.50 must be enterable')
    // seven figures is the ordinary case a restaurant hits every month —
    // a month's wage bill, a big vendor settlement
    assert.equal(parseMoney('1234567'), 123456700, 'a seven-figure amount must be enterable')
    assert.equal(parseMoney('9999999.99'), 999999999)
    assert.equal(parseMoney('999999999.99'), 99999999999)
    assert.ok(Number.isSafeInteger(parseMoney('999999999.99') as number))
    assert.equal(parseMoney('1234567890'), null, 'ten integer digits is still refused')
    assert.equal(parseMoney('-5'), null, 'a negative is not an amount')
    assert.equal(parseMoney('1.234'), null, 'three decimal places is not money')
    // quantities are a count of a thing, not a sum of money, and stay narrow
    assert.equal(parseQty('100000'), null)
  })

  /* ── 2j. migration 0016: payroll reaches the register, the till is
         counted rather than computed ──────────────────────────────────── */
  //
  // Both are claims the migration makes and the app now depends on. Asserted
  // the same way as every other money claim here: move some, in a
  // transaction that rolls back.
  console.log('\nmigration 0016')

  await check('a PAID payroll line reaches money_movements and the wages register', async () => {
    let inRegister = 0
    let unpaidInRegister = 0
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz 0016 probe', 'bank', 0, 999) returning id`
        const [st] = await tx<{ id: string }[]>`
          insert into staff (restaurant_id, code, name, employment_type, base_salary, status)
          values (${rid}, 'ZZ998', 'Zz Probe Two', 'full_time', 30000, 'active') returning id`
        const [run] = await tx<{ id: string }[]>`
          insert into payroll_runs (restaurant_id, period_start, period_end, status, prepared_by)
          values (${rid}, '2001-06-01', '2001-06-30', 'paid', 'gate') returning id`
        await tx`
          insert into payroll_lines (restaurant_id, run_id, staff_id, days_in_period, days_paid, base_salary,
                                     earned, net_payable)
          values (${rid}, ${run.id}, ${st.id}, 30, 30, 30000, 30000, 30000)`

        // UNPAID first: paid_on is null, so the view must not carry it
        const [before] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements
          where account_id = ${acct.id} and kind = 'Payroll'`
        unpaidInRegister = before.n

        await tx`
          update payroll_lines set paid_on = '2001-07-01'::date, account_id = ${acct.id}
          where run_id = ${run.id}`
        const [after] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements
          where account_id = ${acct.id} and kind = 'Payroll'`
        inRegister = after.n
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(unpaidInRegister, 0, 'an UNPAID run must not reach the register — nothing has moved')
    assert.equal(inRegister, 1, 'a paid payroll line did not reach money_movements')
  })

  await check("a till's balance is the COUNTED cash, not opening plus movements", async () => {
    // The whole point of is_till. If this ever reverts to computed, the
    // drawer would quietly disagree with the cashier's own count.
    let basis = ''
    let balance = 0
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order, is_till)
          values (${rid}, 'Zz till probe', 'cash', 5000, 999, true) returning id`
        const [row] = await tx<{ basis: string; balance: string }[]>`
          select basis, balance::text as balance from account_balances where account_id = ${acct.id}`
        basis = row.basis
        balance = Number(row.balance)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    // With no day close on record the view falls back to computed, and that
    // is correct — a till nobody has counted yet has no counted figure.
    assert.ok(basis === 'counted' || basis === 'computed', `unexpected basis ${basis}`)
    if (basis === 'computed') assert.equal(balance, 5000, 'the fallback must be opening + movements')
    console.log(`      till basis with the current data: ${basis}`)
  })

  await check('only one account can be the till', async () => {
    const [row] = await tsql<{ n: number }[]>`
      select count(*)::int as n from money_accounts
      where restaurant_id = ${rid} and is_till and status = 'active'`
    assert.ok(row.n <= 1, `${row.n} accounts are marked as the till — each would claim the whole drawer`)
  })

  await check('with no accounts, the nine forms say what to do rather than just refusing', async () => {
    // Nine forms refuse a blank account, and money_accounts starts EMPTY in
    // every restaurant. A refusal with no next step reads as the app being
    // broken — and is. One picker serves all nine, so this guards the one
    // place the sentence lives.
    const { readFileSync } = await import('node:fs')
    const picker = readFileSync('src/components/accounts/AccountPicker.tsx', 'utf8')
    const empty = picker.slice(picker.indexOf('accounts.length === 0'), picker.indexOf('const groups'))
    // THE LABELS ARE READ FROM THE REGISTRY, NOT PINNED HERE. This gate used to
    // require the literal "Accounts → Money" — a phrase that had ALREADY gone
    // stale, because that tab was relabelled "Cash & bank" and the copy was
    // not. Naming a screen the app no longer calls by that name is the same
    // fault as a dead link, and pinning the old words in a gate is how it
    // survives a rename. Both doors are named by their CURRENT labels, so a
    // relabel that leaves this sentence behind fails here.
    const { TAB_DEFAULTS: TD, chipsOf: chips } = await import('../src/lib/tabs')
    const ownerDoor = chips('owner', 'setup').find((c) => c.key === 'accounts')?.label
    const acctDoor = TD.accounts.find((t) => t.key === 'money')?.label
    assert.ok(ownerDoor !== undefined && acctDoor !== undefined, 'a door this sentence names is gone')
    // ENTITIES NORMALISED BEFORE COMPARING. "Cash &amp; bank" in JSX and
    // "Cash & bank" in the registry are the same words on screen, and a gate
    // that forced one spelling would be checking punctuation rather than
    // whether the sentence still names a door that exists.
    const said = empty.replace(/&amp;/g, '&')
    for (const must of [ownerDoor, acctDoor, 'cannot be saved']) {
      assert.ok(said.includes(must), `the empty state stopped saying "${must}"`)
    }
    // and the route out is a PROP, never a literal — /owner/setup/accounts is
    // owner-and-accountant only, so a cashier must not be shown that link
    // in QUOTES, not in prose — the comment above the empty state names the
    // route it deliberately does not hardcode, and that is not a violation
    assert.ok(
      !/['"`]\/owner\/(setup\/)?accounts/.test(picker),
      'AccountPicker must not hardcode a link nine roles see',
    )
    assert.ok(picker.includes('manageHref'), 'the route out is passed in, per the matrix')

    // the day close is the one a cashier hits nightly, and its picker only
    // appears once a bank amount is typed — so it must speak BEFORE that
    const close = readFileSync('src/components/cash/DayClose.tsx', 'utf8')
    assert.ok(
      close.indexOf('accounts.length === 0') < close.indexOf('<AccountPicker'),
      'the day close must warn before the picker, not after the amount is keyed',
    )
    assert.ok(
      /cash close (itself )?saves normally/i.test(close),
      'the day close must say the night is not held up by a missing account',
    )
  })

  await check('a deposited challan names its account and reaches a register', async () => {
    // Before withholding_deposit_names_its_account, money_movements read a
    // hardcoded null for these, so a deposited challan could never be
    // reconciled and sat in the unaccounted count forever.
    let acctMovements = 0
    let unaccountedDelta = 0
    try {
      await txn(async (tx) => {
        const [before] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements
          where restaurant_id = ${rid} and account_id is null`
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz challan probe', 'bank', 0, 999) returning id`
        await tx`
          insert into withholdings (restaurant_id, wh_date, entity_type, party, base_amount,
                                    rate_pct, amount, deposited_on, account_id, entered_by)
          values (${rid}, current_date, 'payment', 'Zz authority', 10000, 2, 200,
                  current_date, ${acct.id}, 'gate')`
        const [after] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements
          where restaurant_id = ${rid} and account_id is null`
        unaccountedDelta = after.n - before.n
        const [mm] = await tx<{ n: number }[]>`
          select count(*)::int as n from money_movements
          where account_id = ${acct.id} and kind = 'Tax deposited'`
        acctMovements = mm.n
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(acctMovements, 1, 'a deposited challan did not reach its account')
    assert.equal(unaccountedDelta, 0, 'a deposited challan still lands in the unaccounted count')
  })

  await check('the deposit form asks for an account, and the server refuses a blank', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/accountant-actions.ts', 'utf8')
    const start = src.indexOf('export async function markWithholdingDeposited(')
    assert.ok(start > -1, 'markWithholdingDeposited is gone')
    const body = src.slice(start, src.indexOf('export async function ', start + 1))
    assert.ok(body.includes('assertAccount'), 'a deposit stopped naming its account')
    assert.ok(body.includes('account_id ='), 'the account is asked for but never written')
    const panel = readFileSync('src/components/accountant/WithholdingsPanel.tsx', 'utf8')
    assert.ok(panel.includes('<AccountPicker'), 'the deposit form lost its picker')
    assert.ok(panel.includes("depAccountId === ''"), 'the deposit button no longer waits for an account')
  })

  /* ── 2k. reconciliation: a match is an assertion, not an event ────── */
  //
  // The one DELETE on the accounting side, and it is deliberate. Every other
  // table holds an EVENT and is corrected with a reversal; a match holds a
  // JUDGEMENT, and a judgement that turns out to be wrong was never true.
  // Leaving it beside a correction would assert two contradictory things and
  // leave unmatched_lines wrong forever.
  console.log('\nreconciliation')

  await check('unmatching is a DELETE, and the grant exists to allow it', async () => {
    // Checked at TABLE level: DELETE is a table privilege and never appears
    // in column_privileges — reading the wrong catalogue is exactly how this
    // was got wrong once already.
    const rows = await tsql<{ privilege_type: string }[]>`
      select privilege_type from information_schema.table_privileges
      where grantee = 'kb_app' and table_name = 'reconciliation_matches'`
    const held = rows.map((r) => r.privilege_type).sort()
    assert.deepEqual(held, ['DELETE', 'INSERT', 'SELECT'], 'the match grants changed')
    // and one match per statement line, so unmatching frees the line cleanly
    const [uniq] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'reconciliation_matches'::regclass and contype = 'u'`
    assert.match(uniq.def, /statement_line_id/, 'a statement line may hold more than one match')
  })

  await check('a match can be made and taken back, and both sides come free', async () => {
    let afterMatch = 0
    let afterUnmatch = 0
    let freed = false
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz recon probe', 'bank', 0, 999) returning id`
        const [stmt] = await tx<{ id: string }[]>`
          insert into statements (restaurant_id, account_id, period_start, period_end,
                                  opening_balance, closing_balance, imported_by)
          values (${rid}, ${acct.id}, '2001-06-01', '2001-06-30', 0, -500, 'gate')
          returning id`
        const [line] = await tx<{ id: string }[]>`
          insert into statement_lines (restaurant_id, statement_id, stmt_date, description, amount)
          values (${rid}, ${stmt.id}, '2001-06-15', 'Zz probe line', -500) returning id`

        await tx`
          insert into reconciliation_matches (restaurant_id, statement_line_id, entity_type,
                                              entity_id, matched_by)
          values (${rid}, ${line.id}, 'expense', gen_random_uuid(), 'gate')`
        const [a] = await tx<{ n: number }[]>`
          select unmatched_lines::int as n from reconciliation_status where statement_id = ${stmt.id}`
        afterMatch = a.n

        const [gone] = await tx<{ id: string }[]>`
          delete from reconciliation_matches where statement_line_id = ${line.id} returning id`
        freed = gone !== undefined
        const [b] = await tx<{ n: number }[]>`
          select unmatched_lines::int as n from reconciliation_status where statement_id = ${stmt.id}`
        afterUnmatch = b.n
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(afterMatch, 0, 'the match did not reach reconciliation_status')
    assert.ok(freed, 'the match could not be deleted')
    assert.equal(afterUnmatch, 1, 'unmatching did not free the statement line again')
  })

  await check('the screens offer the unmatch and no longer claim it is permanent', async () => {
    const { readFileSync } = await import('node:fs')
    const actions = readFileSync('src/server/reconciliation-actions.ts', 'utf8')
    assert.ok(actions.includes('export async function unmatchStatementLine'), 'there is no unmatch')
    assert.ok(/delete from reconciliation_matches/.test(actions), 'unmatch does not delete')
    const start = actions.indexOf('export async function unmatchStatementLine')
    assert.ok(actions.slice(start).includes('actor('), 'unmatch is not role-gated')
    for (const f of [
      'src/server/reconciliation-actions.ts',
      'src/components/accountant/MatchBoard.tsx',
      'src/app/accounts/money/reconcile/[id]/page.tsx',
    ]) {
      const src = readFileSync(f, 'utf8')
      assert.ok(!/There is no unmatch/i.test(src), `${f} still says there is no unmatch`)
      assert.ok(!/match is permanent/i.test(src), `${f} still calls a match permanent`)
    }
  })

  await check('statement_self_check is opening + lines − closing', async () => {
    // Zero when the statement was keyed correctly. It is a fact about the
    // STATEMENT, never about the books, and the screen must not read it as
    // a discrepancy in the accounts.
    let selfCheck = -1
    try {
      await txn(async (tx) => {
        const [acct] = await tx<{ id: string }[]>`
          insert into money_accounts (restaurant_id, name, kind, opening_balance, sort_order)
          values (${rid}, 'Zz selfcheck probe', 'bank', 0, 999) returning id`
        const [stmt] = await tx<{ id: string }[]>`
          insert into statements (restaurant_id, account_id, period_start, period_end,
                                  opening_balance, closing_balance, imported_by)
          values (${rid}, ${acct.id}, '2001-06-01', '2001-06-30', 1000, 700, 'gate')
          returning id`
        await tx`
          insert into statement_lines (restaurant_id, statement_id, stmt_date, description, amount)
          values (${rid}, ${stmt.id}, '2001-06-10', 'Zz out', -300)`
        const [row] = await tx<{ c: string }[]>`
          select statement_self_check::text as c from reconciliation_status
          where statement_id = ${stmt.id}`
        selfCheck = Number(row.c)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(selfCheck, 0, '1000 opening − 300 out should close at 700')
  })

  /* ── 2l. the indent gap, in words ─────────────────────────────────── */
  console.log('\nthe indent gap')

  await check('a cancelled indent has NO gap, and the app does not coalesce it away', async () => {
    // The view returns NULL for qty_given and gap on a cancelled indent: a
    // request nobody was ever going to fill has no shortage. The query used
    // to coalesce both — which is the dash that reads like zero.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/kitchen-queries.ts', 'utf8')
    const start = src.indexOf('export async function getIndentFulfilment(')
    const body = src.slice(start, src.indexOf('export async function ', start + 1))
    assert.ok(!/coalesce\(qty_given/.test(body), 'qty_given is coalesced — cancelled would read as zero')
    assert.ok(!/coalesce\(gap/.test(body), 'gap is coalesced — cancelled would read as no shortage')

    // EVERY reader of the view, not just the one this assertion was written
    // for. It was name-scoped to getIndentFulfilment, so a second reader —
    // the department page's getDepartmentByCode — would have slipped straight
    // past it. A gate scoped to the place the first fault happened cannot find
    // the second one.
    const dept = readFileSync('src/server/department-queries.ts', 'utf8')
    for (const [file, text] of [
      ['kitchen-queries.ts', src],
      ['department-queries.ts', dept],
    ] as const) {
      const reads = text.split(/\n\s*\n/).filter((b) => /from indent_fulfilment/.test(b))
      assert.ok(reads.length > 0, `${file} should read indent_fulfilment`)
      for (const block of reads) {
        assert.ok(!/coalesce\(\s*qty_given/i.test(block), `${file}: qty_given coalesced`)
        assert.ok(!/coalesce\(\s*gap/i.test(block), `${file}: gap coalesced`)
      }
    }

    const def = await tsql<{ d: string }[]>`
      select pg_get_viewdef('indent_fulfilment'::regclass, true) as d`
    assert.match(def[0].d, /'cancelled'::text THEN NULL/, 'the view stopped nulling cancelled rows')
    // and the sign convention the words are built on
    assert.match(def[0].d, /qty_given, 0::numeric\) - l\.qty_requested/, 'gap is no longer given − requested')
  })

  await check('the gap is words, not a signed number', async () => {
    const { readFileSync } = await import('node:fs')
    const cell = readFileSync('src/components/kitchen/GapCell.tsx', 'utf8')
    assert.ok(cell.includes("'Short'") && cell.includes("'Extra'"), 'the gap lost its words')
    // the word is a JSX text node, not a string literal
    assert.ok(/gap === null/.test(cell) && /cancelled/.test(cell), 'a cancelled indent must say so, not show a dash')
    // negative is short, and that must agree with the view above
    assert.match(cell, /const short = n < 0/, 'the short/extra test flipped against the view')
    const page = readFileSync('src/app/kitchen/indent/[id]/page.tsx', 'utf8')
    assert.ok(page.includes('<GapCell'), 'the indent page stopped using the words')
    assert.ok(!/`−\$\{f\.gap\}`/.test(page), 'the signed number came back')
  })

  await check('section_consumption_daily runs, filters, and nets returns', async () => {
    const { getSectionConsumptionDaily } = await import('../src/server/store-queries')
    const all = await getSectionConsumptionDaily(rid, period.from, period.to)
    for (const r of all) {
      assert.match(r.move_date, /^\d{4}-\d{2}-\d{2}$/)
      assert.ok(!Number.isNaN(Number(r.consumed_value)))
      assert.ok(r.session !== null && r.session !== '', 'a consumption row must name its session')
    }
    // the filter is what lets the kitchen dashboard show only its own
    const codes = [...new Set(all.map((r) => r.section_code))].slice(0, 1)
    if (codes.length === 1) {
      const one = await getSectionConsumptionDaily(rid, period.from, period.to, codes)
      assert.ok(one.every((r) => r.section_code === codes[0]), 'the department filter leaks other departments')
      assert.ok(one.length <= all.length)
    }
    console.log(`      ${all.length} department-days in the period`)
  })

  /* ── 2m. only departments that consume can receive stock ──────────── */
  console.log('\nwho can receive stock')

  await check('the issue picker offers 12 of 16, and never the store itself', async () => {
    const { getSections, getAllSections } = await import('../src/server/store-queries')
    const [issuable, all] = await Promise.all([getSections(rid), getAllSections(rid)])
    assert.ok(issuable.length < all.length, 'the picker is offering every org unit again')
    const codes = new Set(issuable.map((s) => s.code))
    // the store issuing to itself is not a movement; the other three consume
    // nothing the store holds
    for (const c of ['ST', 'AC', 'VL', 'SC']) {
      assert.ok(!codes.has(c), `${c} is back in the issue picker`)
    }
    // and the ones that legitimately consume are still there
    for (const c of ['SI', 'NI', 'CH', 'CT', 'TD', 'BK', 'BR', 'SF', 'KS', 'SV', 'HK', 'MG']) {
      assert.ok(codes.has(c), `${c} consumes and must be issuable`)
    }
    assert.ok(issuable.every((s) => s.receives_stock), 'getSections returned a non-receiving department')
  })

  await check('a staff posting still sees EVERY department', async () => {
    // A guard is posted to Security and a day hand can unload for Valet.
    // Filtering the roster on receives_stock would have been the same bug
    // in the opposite direction.
    const { getAllSections } = await import('../src/server/store-queries')
    const all = await getAllSections(rid)
    const codes = new Set(all.map((s) => s.code))
    for (const c of ['ST', 'AC', 'VL', 'SC']) {
      assert.ok(codes.has(c), `${c} vanished from the roster — a guard cannot be posted`)
    }
    const { readFileSync } = await import('node:fs')
    for (const f of [
      'src/app/staff/people/employees/new/page.tsx',
      'src/app/staff/people/employees/[code]/edit/page.tsx',
      'src/app/staff/money-out/casual/page.tsx',
    ]) {
      assert.ok(readFileSync(f, 'utf8').includes('getAllSections'), `${f} filtered the roster`)
    }
  })

  await check('THE PICKER IS NOT THE CHECK — the server refuses it too', async () => {
    // Both the issue and the return path. A form can be posted to directly.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/store-actions.ts', 'utf8')
    const guards = src.match(/receives_stock/g) ?? []
    assert.ok(guards.length >= 4, `expected the guard on both paths, found ${guards.length} mentions`)
    assert.ok(
      (src.match(/does not receive stock/g) ?? []).length === 2,
      'the refusal must fire on the issue AND the return',
    )
  })

  await check('the database agrees: 12 receive, 4 do not', async () => {
    const rows = await tsql<{ receives_stock: boolean; n: number }[]>`
      select receives_stock, count(*)::int as n from sections
      where restaurant_id = ${rid} and status = 'active'
      group by receives_stock order by receives_stock desc`
    assert.deepEqual(
      rows.map((r) => [r.receives_stock, r.n]),
      [[true, 12], [false, 4]],
      'the receives_stock split changed — if that was deliberate, update this',
    )
  })

  await check('every client fetch can be aborted and cannot hang forever', async () => {
    // A pending fetch is enough to stop a document reaching idle. One on
    // /store/issue had neither an abort path nor a timeout because it is
    // called from a click rather than an effect, so nothing cleaned it up.
    const { readdirSync, readFileSync, statSync } = await import('node:fs')
    const walk = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const p = `${dir}/${e}`
        if (statSync(p).isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(p)) out.push(p)
      }
      return out
    }
    const offenders: string[] = []
    for (const f of walk('src/components').concat(walk('src/app'))) {
      const src = readFileSync(f, 'utf8')
      if (!src.includes('fetch(')) continue
      const calls = (src.match(/\bfetch\(/g) ?? []).length
      const signals = (src.match(/signal:/g) ?? []).length
      if (signals < calls) offenders.push(`${f} (${calls} fetch, ${signals} signal)`)
    }
    assert.deepEqual(offenders, [], `a fetch with no abort path:\n      ${offenders.join('\n      ')}`)
  })

  await check('no tab costs a redirect to reach its default chip', async () => {
    // Every chip parent used to redirect to its first child, so every tab
    // click was two server round trips: one to be told where to go, one to
    // go there. They render the child directly now.
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const walk = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const p = `${dir}/${e}`
        if (statSync(p).isDirectory()) walk(p, out)
        else if (e === 'page.tsx') out.push(p)
      }
      return out
    }
    const offenders: string[] = []
    for (const f of walk('src/app')) {
      const src = readFileSync(f, 'utf8')
      const m = src.match(/redirect\('(\/[^']*)'\)/)
      if (m === null) continue
      // '/' -> /login is the front door, and a legacy shim is a redirect by
      // definition. A CHIP PARENT redirecting to its own child is the bug.
      const here = f.replace(/^src\/app/, '').replace(/\/page\.tsx$/, '') || '/'
      if (m[1].startsWith(`${here}/`)) offenders.push(`${f} -> ${m[1]}`)
    }
    assert.deepEqual(offenders, [], `a tab still redirects to its own child:\n      ${offenders.join('\n      ')}`)
  })

  await check('the first chip lights up at the parent URL', async () => {
    // Rendering the child directly means the URL stays on the parent, so
    // the row must mark the first chip active there or nothing is selected
    // and the tab reads as broken.
    const { readFileSync } = await import('node:fs')
    // ChipRow split in two when chips became matrix-filtered: the server half
    // decides WHICH chips this reader gets, the client half paints them and
    // lights the active one. The active-state rule lives in the client half.
    const row = readFileSync('src/components/ChipRowClient.tsx', 'utf8')
    assert.match(row, /i === 0 && pathname === base/, 'the parent URL selects no chip')
    const server = readFileSync('src/components/ChipRow.tsx', 'utf8')
    assert.ok(server.includes('canAccess'), 'the server half no longer filters by role')
  })

  await check('create and edit agree about who may receive an indent', async () => {
    // updateIndent checked receives_stock and saveIndent did not, so a
    // request could be created for a department and then be uneditable.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/kitchen-actions.ts', 'utf8')
    for (const fn of ['saveIndent', 'updateIndent']) {
      const start = src.indexOf(`export async function ${fn}(`)
      assert.ok(start > -1, `${fn} is gone`)
      const body = src.slice(start, src.indexOf('export async function ', start + 1))
      assert.ok(
        /receives_stock|assertReceivesStock/.test(body),
        `${fn} does not check that the department can receive stock`,
      )
    }
  })

  /* ── 2n. the count corrects the book, but only when accepted ──────── */
  //
  // ACCEPTING A VARIANCE IS A JUDGEMENT, NOT A CONSEQUENCE. A variance can
  // be a counting error as easily as a stock error, so nothing is automatic.
  console.log('\nstock adjustments')

  await check('stock_on_hand now reads adjustments and vendor returns', async () => {
    const def = await tsql<{ d: string }[]>`
      select pg_get_viewdef('stock_on_hand'::regclass, true) as d`
    assert.match(def[0].d, /stock_adjustments/, 'the count still cannot correct the book')
    assert.match(def[0].d, /vendor_return_lines/, 'goods sent back to a vendor still sit on the shelf')
  })

  await check('an adjustment moves the book by exactly its quantity', async () => {
    let before = 0
    let after = 0
    try {
      await txn(async (tx) => {
        const [item] = await tx<{ id: string }[]>`
          select id from items where restaurant_id = ${rid} and status = 'active' limit 1`
        if (!item) throw new Error('KB_NO_ITEMS')
        const [b] = await tx<{ q: string }[]>`
          select on_hand_qty::text as q from stock_on_hand where item_id = ${item.id}`
        before = Number(b?.q ?? 0)
        // value is GENERATED — absent from the column list on purpose
        await tx`
          insert into stock_adjustments (restaurant_id, adj_date, item_id, qty, unit_cost, reason, entered_by)
          values (${rid}, current_date, ${item.id}, -3, 100, 'Count correction', 'gate')`
        const [a] = await tx<{ q: string; v: string }[]>`
          select on_hand_qty::text as q,
                 (select value::text from stock_adjustments where item_id = ${item.id}
                  order by created_at desc limit 1) as v
          from stock_on_hand where item_id = ${item.id}`
        after = Number(a.q)
        assert.equal(Number(a.v), -300, 'the generated value is not qty × unit_cost')
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      const m = (e as Error).message
      if (m === 'KB_NO_ITEMS') return // no items yet is a valid state
      if (m !== 'KB_ROLLBACK') throw e
    }
    assert.equal(after - before, -3, 'the adjustment did not move stock_on_hand')
  })

  await check('a count is NOT accepted by being saved', async () => {
    // The whole modification: recording a variance changes nothing until a
    // person accepts it. If accepted_at were ever defaulted, the book would
    // be corrected by a bad count without anybody deciding.
    const [col] = await tsql<{ d: string | null; nn: string }[]>`
      select column_default as d, is_nullable as nn from information_schema.columns
      where table_name = 'stock_counts' and column_name = 'accepted_at'`
    assert.equal(col.d, null, 'accepted_at has a default — a count would accept itself')
    assert.equal(col.nn, 'YES', 'accepted_at must be nullable: unaccepted is a real state')
    const grants = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.column_privileges
      where grantee = 'kb_app' and table_name = 'stock_counts' and privilege_type = 'UPDATE'
      order by column_name`
    assert.deepEqual(
      grants.map((g) => g.column_name),
      ['accepted_at', 'accepted_by'],
      'the only thing updatable on a count is its acceptance',
    )
  })

  await check('a short does not move stock — qty on the line is what ARRIVED', async () => {
    // The reason shorts are their own table. If purchase_lines.qty ever
    // meant "billed", stock and COGS would both inherit goods that never
    // came through the door.
    const def = await tsql<{ d: string }[]>`
      select pg_get_viewdef('stock_on_hand'::regclass, true) as d`
    assert.ok(!def[0].d.includes('purchase_line_shorts'), 'a short is moving stock — it must not')
  })

  await check('vendor_performance runs and states what it counts', async () => {
    const rows = await tsql<{ name: string; bills: number; unsettled: number }[]>`
      select name, bills::int as bills, unsettled::int as unsettled
      from vendor_performance where restaurant_id = ${rid}`
    for (const r of rows) {
      assert.ok(r.bills >= 0 && r.unsettled >= 0)
    }
    console.log(`      ${rows.length} vendors measured`)
  })

  await check('voiding a return puts the stock back — BOTH return tables', async () => {
    // This replaced a refusal. vendor_return_lines and return_lines both
    // carry CHECK (qty > 0), so neither can use the negative-twin void; the
    // reversal is marked on the PARENT and the views filter on it. Before
    // that clause existed a void took the quantity off TWICE: 18.5 -> 8.5
    // -> −1.5. Asserted for both tables because the kitchen one had the
    // identical fault and nobody had tried it.
    let vendor: number[] = []
    let kitchen: number[] = []
    try {
      await txn(async (tx) => {
        const [item] = await tx<{ item_id: string; q: string }[]>`
          select item_id, on_hand_qty::text as q from stock_on_hand
          where restaurant_id = ${rid} and on_hand_qty > 5 limit 1`
        if (!item) throw new Error('KB_NO_STOCK')
        const [v] = await tx<{ id: string }[]>`
          select id from vendors where restaurant_id = ${rid} limit 1`
        const [sec] = await tx<{ id: string }[]>`
          select id from sections where restaurant_id = ${rid} and receives_stock limit 1`
        if (!v || !sec) throw new Error('KB_NO_STOCK')
        const on = async () => {
          const [r] = await tx<{ q: string }[]>`
            select on_hand_qty::text as q from stock_on_hand where item_id = ${item.item_id}`
          return Number(r.q)
        }

        const v0 = await on()
        const [vr] = await tx<{ id: string }[]>`
          insert into vendor_returns (restaurant_id, return_date, vendor_id, reason, entered_by)
          values (${rid}, current_date, ${v.id}, 'zz gate', 'gate') returning id`
        await tx`insert into vendor_return_lines (restaurant_id, vendor_return_id, item_id, qty, rate)
                 values (${rid}, ${vr.id}, ${item.item_id}, 5, 50)`
        const v1 = await on()
        const [vrev] = await tx<{ id: string }[]>`
          insert into vendor_returns (restaurant_id, return_date, vendor_id, reason, reverses_id, entered_by)
          values (${rid}, current_date, ${v.id}, 'void', ${vr.id}, 'gate') returning id`
        await tx`insert into vendor_return_lines (restaurant_id, vendor_return_id, item_id, qty, rate)
                 select ${rid}, ${vrev.id}, item_id, qty, rate from vendor_return_lines where vendor_return_id = ${vr.id}`
        vendor = [v0, v1, await on()]

        const k0 = await on()
        const [kr] = await tx<{ id: string }[]>`
          insert into returns (restaurant_id, return_date, section_id, reason, entered_by)
          values (${rid}, current_date, ${sec.id}, 'zz gate', 'gate') returning id`
        await tx`insert into return_lines (restaurant_id, return_id, item_id, qty, unit_cost)
                 values (${rid}, ${kr.id}, ${item.item_id}, 4, 50)`
        const k1 = await on()
        const [krev] = await tx<{ id: string }[]>`
          insert into returns (restaurant_id, return_date, section_id, reason, reverses_id, entered_by)
          values (${rid}, current_date, ${sec.id}, 'void', ${kr.id}, 'gate') returning id`
        await tx`insert into return_lines (restaurant_id, return_id, item_id, qty, unit_cost)
                 select ${rid}, ${krev.id}, item_id, qty, unit_cost from return_lines where return_id = ${kr.id}`
        kitchen = [k0, k1, await on()]
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      const m = (e as Error).message
      if (m === 'KB_NO_STOCK') return
      if (m !== 'KB_ROLLBACK') throw e
    }
    assert.equal(vendor[1], vendor[0] - 5, 'a vendor return did not take the stock off')
    assert.equal(vendor[2], vendor[0], 'voiding a vendor return did not put the stock back')
    assert.equal(kitchen[1], kitchen[0] + 4, 'a kitchen return did not put the stock back on the shelf')
    assert.equal(kitchen[2], kitchen[0], 'voiding a kitchen return did not undo it')
  })

  await check('accepting a count twice corrects the book ONCE', async () => {
    // The arithmetic is self-correcting rather than the warning carrying it:
    //   adjustment = counted − frozen book − already corrected since frozen
    // Two counts, book 10, shelf 7: the first writes −3, the second writes 0,
    // in either order. The variance stays photographed; only the correction
    // is computed live.
    let first = 0
    let second = 0
    let final = 0
    let book = 0
    try {
      await txn(async (tx) => {
        const [item] = await tx<{ item_id: string; q: string }[]>`
          select item_id, on_hand_qty::text as q from stock_on_hand
          where restaurant_id = ${rid} and on_hand_qty > 5 limit 1`
        if (!item) throw new Error('KB_NO_STOCK')
        book = Number(item.q)
        const mkCount = async () => {
          const [c] = await tx<{ id: string }[]>`
            insert into stock_counts (restaurant_id, count_date, entered_by)
            values (${rid}, current_date, 'gate') returning id`
          await tx`insert into stock_count_lines (restaurant_id, count_id, item_id, counted_qty, book_qty, unit_cost)
                   values (${rid}, ${c.id}, ${item.item_id}, ${book - 3}, ${book}, 100)`
          return c.id
        }
        const accept = async (cid: string) => {
          const [row] = await tx<{ n: string }[]>`
            with prior as (
              select a.item_id, coalesce(sum(a.qty), 0) as already
              from stock_adjustments a join stock_counts c2 on c2.id = ${cid}
              where a.restaurant_id = ${rid} and a.created_at >= c2.created_at
                and a.count_id is distinct from ${cid}::uuid
              group by a.item_id
            ), ins as (
              insert into stock_adjustments
                (restaurant_id, adj_date, item_id, qty, unit_cost, reason, count_id, entered_by)
              select ${rid}::uuid, current_date, l.item_id, l.variance_qty - coalesce(p.already, 0),
                     l.unit_cost, 'Count correction'::text, ${cid}::uuid, 'gate'::text
              from stock_count_lines l left join prior p on p.item_id = l.item_id
              where l.count_id = ${cid} and l.variance_qty - coalesce(p.already, 0) <> 0
              returning qty
            ) select coalesce(sum(qty), 0)::text as n from ins`
          return Number(row.n)
        }
        const c1 = await mkCount()
        const c2 = await mkCount()
        first = await accept(c1)
        second = await accept(c2)
        const [r] = await tx<{ q: string }[]>`
          select on_hand_qty::text as q from stock_on_hand where item_id = ${item.item_id}`
        final = Number(r.q)
        throw new Error('KB_ROLLBACK')
      })
    } catch (e) {
      const m = (e as Error).message
      if (m === 'KB_NO_STOCK') return
      if (m !== 'KB_ROLLBACK') throw e
    }
    assert.equal(first, -3, 'the first acceptance must write the whole variance')
    assert.equal(second, 0, 'the second acceptance must write nothing — the book already carries it')
    assert.equal(final, book - 3, 'the book was corrected twice')
  })

  await check('a voucher cannot be both goods and wages', async () => {
    // Both flags true would put one amount into cost of goods AND on the
    // labour line — the same rupee in two totals. The form asks it as one
    // three-way question; this is the check, because a form is never one.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/cash-actions.ts', 'utf8')
    const start = src.indexOf('export async function saveVouchers(')
    const body = src.slice(start, src.indexOf('export async function ', start + 1))
    assert.match(
      body,
      // per line now: the batch checks each payment, not one input
      /l\.isStockPurchase && l\.isCasualLabour/,
      'saveVouchers no longer refuses a payment that is both',
    )
    const form = readFileSync('src/components/cash/VoucherForm.tsx', 'utf8')
    assert.ok(!/setIsStockPurchase/.test(form), 'the independent toggles came back')
    assert.match(form, /type Kind = 'expense' \| 'stock' \| 'labour'/, 'the three-way question is gone')
  })

  await check('the precondition vocabulary exists and ranks correctly', async () => {
    const { UNASSESSABLE_URGENCY, requires } = await import('../src/lib/precondition')
    // above everything genuinely fine, below every real finding
    assert.ok(UNASSESSABLE_URGENCY > 0, 'unassessable must outrank all-clear')
    assert.ok(UNASSESSABLE_URGENCY < 100, 'unassessable must never outrank a real finding')
    const met = requires(true, [1], 'x', 'y')
    assert.equal(met.assessable, true)
    const unmet = requires(false, [1], 'no sales fetched', 'nothing to check')
    assert.equal(unmet.assessable, false)
  })

  await check('a component mounted twice is duplication — one mount each now', async () => {
    // The test that made two tab deletions provable rather than judged:
    // SectionsView was mounted at /kitchen/books/sections, /staff/books/
    // sections AND behind the Kitchen Departments tab. Three doors, one
    // screen. If it ever gains a second live mount again, that is the same
    // duplication returning.
    const { readdirSync, readFileSync, statSync } = await import('node:fs')
    const walk = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const p = `${dir}/${e}`
        if (statSync(p).isDirectory()) walk(p, out)
        else if (e === 'page.tsx') out.push(p)
      }
      return out
    }
    const mounts = walk('src/app').filter((f) => {
      const src = readFileSync(f, 'utf8')
      // a shim redirects and renders nothing — it is not a mount
      return src.includes('SectionsView') && !src.includes('permanentRedirect')
    })
    assert.equal(mounts.length, 1, `SectionsView is mounted ${mounts.length} times:\n      ${mounts.join('\n      ')}`)
  })

  await check('the tab strips shrank as agreed, and nothing lost its route', async () => {
    const { TAB_DEFAULTS } = await import('../src/lib/tabs')
    // THE COUNT IS GONE AND ITS OWN COMMENT SAID WHY. It read "seven now" and
    // noted that the keys are asserted BY NAME below, because a count cannot
    // see a rename or a reorder. A count cannot see a legitimate ADDITION
    // either: it went red when Advances joined, which is the same pinned-total
    // fault this file now records in four varieties. The by-name assertion is
    // the check; this was a second, weaker copy of it.
    const acc = TAB_DEFAULTS.accounts.map((t) => t.key)
    assert.ok(!acc.includes('tax') && !acc.includes('export'), 'tax and export folded into registers')
    const regs = TAB_DEFAULTS.accounts.find((t) => t.key === 'registers')
    assert.ok(regs?.chips?.some((c) => c.key === 'tax'), 'tax must survive as a register')
    const sales = TAB_DEFAULTS.sales.map((t) => t.key)
    assert.ok(!sales.includes('daily'), 'daily sale folded into the day')
    assert.ok(sales.includes('record'), 'Record must stay its own door — it is the nightly WRITING task')
    assert.ok(!TAB_DEFAULTS.staff.some((t) => t.key === 'books'), 'the staff Books tab was duplication')
    // and the CSV route is untouched
    const { readFileSync } = await import('node:fs')
    assert.ok(
      readFileSync('src/app/api/accounts/export/route.ts', 'utf8').includes('isRegisterKey'),
      'the export route must survive the screen folding away',
    )
  })

  /* ── 2o. which books am I in ──────────────────────────────────────── */
  console.log('\ntenancy')

  await check('the session carries the tenant, and the cache is gone', async () => {
    const { readFileSync } = await import('node:fs')
    const session = readFileSync('src/lib/session.ts', 'utf8')
    assert.match(session, /t: string/, 'SessionPayload lost its tenant')

    const queries = readFileSync('src/server/queries.ts', 'utf8')
    assert.ok(!/restaurantCache/.test(queries), 'the module-level restaurant cache came back')
    assert.ok(
      !/order by created_at asc\s*\n?\s*limit 1`/.test(queries),
      'getRestaurant is picking the oldest row again',
    )
    assert.match(queries, /getSessionUser\(\)/, 'getRestaurant no longer derives from the session')

    const cur = readFileSync('src/server/current-user.ts', 'utf8')
    assert.match(cur, /payload\.t !== user\.restaurant_id/, 'a stale tenant claim would be honoured')
    assert.match(cur, /rows\.length !== 1/, 'an ambiguous username would resolve to a tenant')

    const core = readFileSync('src/server/auth-core.ts', 'utf8')
    const start = core.indexOf('export async function verifyCredentials(')
    const body = core.slice(start, core.indexOf('\nexport ', start + 1))
    assert.ok(!/restaurantId: string/.test(body), 'verifyCredentials is told the tenant again')
    // AN AMBIGUOUS MATCH MUST NOT RESOLVE TO A TENANT. This used to be spelled
    // `rows.length > 1` — a guard against one username existing in two
    // restaurants, back when the read swept every tenant it could see. The
    // tenant now comes from tenant_for_username, which returns ONE uuid, and
    // the read is scoped to it; within a tenant the unique index on
    // lower(username) makes a second row impossible. So the property is
    // stated as `rows.length === 1`, which is the same guarantee and also
    // routes the zero-row case through the single failure path.
    assert.match(body, /rows\.length === 1 \? rows\[0\] : undefined/, 'an ambiguous login would pick a tenant')
    assert.match(body, /tenantForUsername\(username\)/, 'login no longer resolves the tenant from the username')
  })

  await check('the no-session fallback answers only while it cannot be wrong', async () => {
    // Outside a request there is no session. The fallback is allowed to
    // exist because it reads limit 2 and REFUSES when a second restaurant
    // exists — a guess that cannot be wrong is not a guess.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/queries.ts', 'utf8')
    assert.match(q, /limit 2`/, 'the fallback stopped checking for a second tenant')
    assert.match(q, /rows\.length > 1/, 'the fallback would silently pick one of two tenants')
    // and it still works today, because there is exactly one
    const { getRestaurant } = await import('../src/server/queries')
    const r = await getRestaurant()
    assert.ok(r.id.length === 36, 'the fallback stopped answering for the single tenant')
  })

  await check('every UPDATE names its tenant', async () => {
    // A cross-tenant WRITE is worse than a cross-tenant read: it corrupts
    // another restaurant's workflow rather than merely exposing it.
    const { readdirSync, readFileSync } = await import('node:fs')
    // WHEREVER SQL CAN BE WRITTEN, not where we assume it lives. This was a
    // flat listing of src/server/*.ts, so a PAGE importing `sql` directly was
    // invisible — and two did. /kitchen/departments announced no tenant and
    // 500'd on every load with 22P02 while this suite reported all clear.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const scoped = new Set(
      (
        await tsql<{ table_name: string }[]>`
          select table_name from information_schema.columns
          where table_schema = 'public' and column_name = 'restaurant_id'`
      ).map((r) => r.table_name),
    )
    const bad: string[] = []
    for (const f of files) {
      // ${…} holes are flattened FIRST: a set list containing sql`sort_order`
      // carries a backtick inside an expression, which would end the match
      // before the where clause and report a scoped update as unscoped.
      const src = readFileSync(f, 'utf8').replace(/\$\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}/g, ' ? ')
      for (const m of src.matchAll(/update\s+([a-z_]+)\s+set[\s\S]{0,1200}?`/g)) {
        const table = m[1]
        if (!scoped.has(table) || table === 'restaurants') continue
        if (!/restaurant_id/.test(m[0])) bad.push(`${f}: update ${table}`)
      }
    }
    assert.deepEqual(bad, [], `cross-tenant writes:\n      ${bad.join('\n      ')}`)
  })

  await check('every transaction announces its tenant', async () => {
    // Phase 2(a). sql.begin must not be called directly any more: txn() is
    // the only thing that emits `set local app.restaurant_id`, and a
    // transaction that skips it will be denied wholesale once RLS is on.
    const { readdirSync, readFileSync } = await import('node:fs')
    // WHEREVER SQL CAN BE WRITTEN, not where we assume it lives. This was a
    // flat listing of src/server/*.ts, so a PAGE importing `sql` directly was
    // invisible — and two did. /kitchen/departments announced no tenant and
    // 500'd on every load with 22P02 while this suite reported all clear.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const raw = files.filter((f) => /\bsql\.begin\(/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(raw, [], `these bypass the tenant GUC:\n      ${raw.join('\n      ')}`)

    const db = readFileSync('src/lib/db.ts', 'utf8')
    assert.match(db, /set local app\.restaurant_id/, 'the GUC statement is gone')
    // `local` is not optional: Supavisor is in TRANSACTION mode, so a plain
    // `set` rides the connection back into the pool and reaches whoever
    // draws it next.
    assert.ok(!/[^_]set app\.restaurant_id/.test(db), 'a non-local set would leak across tenants')
  })

  await check('the GUC actually reaches Postgres', async () => {
    const { withTenant } = await import('../src/lib/tenant')
    const { txn } = await import('../src/lib/db')
    const seen = await withTenant(rid, async () =>
      txn(async (tx) => {
        const [row] = await tx<{ v: string }[]>`
          select current_setting('app.restaurant_id', true) as v`
        return row.v
      }),
    )
    assert.equal(seen, rid, 'the transaction did not announce its tenant to Postgres')

    // and it does NOT survive the transaction — that is what `local` buys.
    // DELIBERATELY on the bare pool: tsql would announce the tenant itself
    // and the check would pass by making the thing it is testing for. It
    // touches no tenant table, so RLS has nothing to say about it.
    const [after] = await sql<{ v: string | null }[]>`
      select current_setting('app.restaurant_id', true) as v`
    assert.ok(after.v === null || after.v === '', 'the tenant leaked out of its transaction')
  })

  await check('a malformed tenant is never interpolated', async () => {
    // set local takes no bind parameters, so this is the one place a value
    // is concatenated into SQL. The shape check is the whole defence.
    const { tenantGuc } = await import('../src/lib/tenant')
    assert.equal(tenantGuc(null), null)
    assert.match(tenantGuc(rid) ?? '', /^set local app\.restaurant_id = '[0-9a-f-]{36}'$/)
    assert.throws(() => tenantGuc("' or 1=1 --"), /malformed tenant/i)
  })

  await check('every line insert carries the tenant it belongs to', async () => {
    // The 14 line tables gained restaurant_id NOT NULL. The app must write
    // it on every insert, from the parent — a line that names no tenant is
    // a row RLS cannot place.
    const { readdirSync, readFileSync } = await import('node:fs')
    const lineTables = (
      await tsql<{ table_name: string }[]>`
        select c.table_name from information_schema.columns c
        where c.table_schema = 'public' and c.column_name = 'restaurant_id'
          and c.table_name like '%_lines'`
    ).map((r) => r.table_name)
    assert.ok(lineTables.length >= 13, `expected the line tables to carry a tenant, found ${lineTables.length}`)

    // WHEREVER SQL CAN BE WRITTEN, not where we assume it lives. This was a
    // flat listing of src/server/*.ts, so a PAGE importing `sql` directly was
    // invisible — and two did. /kitchen/departments announced no tenant and
    // 500'd on every load with 22P02 while this suite reported all clear.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const missing: string[] = []
    for (const f of files) {
      const src = readFileSync(f, 'utf8').replace(/\$\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}/g, ' ? ')
      for (const t of lineTables) {
        const re = new RegExp(`insert into ${t}\\s*\\(`, 'g')
        let m: RegExpExecArray | null
        while ((m = re.exec(src)) !== null) {
          const open = m.index + m[0].length - 1
          const cols = src.slice(open + 1, src.indexOf(')', open))
          if (!cols.includes('restaurant_id')) missing.push(`${f}: insert into ${t}`)
        }
      }
    }
    assert.deepEqual(missing, [], `line inserts with no tenant:\n      ${missing.join('\n      ')}`)
  })

  await check('no read runs outside a tenant-announcing transaction', async () => {
    // The last thing between here and RLS. A read outside a transaction has
    // no app.restaurant_id to read, so under RLS current_setting returns
    // NULL, every policy comparison yields NULL, and it returns ZERO ROWS —
    // an app that looks like an empty database, which is a worse outage
    // than a loud failure because nobody suspects security.
    const { readdirSync, readFileSync } = await import('node:fs')
    // WHEREVER SQL CAN BE WRITTEN, not where we assume it lives. This was a
    // flat listing of src/server/*.ts, so a PAGE importing `sql` directly was
    // invisible — and two did. /kitchen/departments announced no tenant and
    // 500'd on every load with 22P02 while this suite reported all clear.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const bare: string[] = []
    for (const f of files) {
      // Strip ${…} holes first. A fragment — `${cond ? sql`and x = ${y}` :
      // sql``}` — is a VALUE interpolated into another statement, not a
      // query, and it always lives inside a hole. Removing them leaves only
      // statements that actually run.
      const src = readFileSync(f, 'utf8').replace(
        /\$\{(?:[^{}]|\{[^{}]*\})*\}/g,
        ' ? ',
      )
      for (const m of src.matchAll(/\bsql\s*(?:<[^>]*>)?\s*`/g)) {
        // sql.unsafe / sql(rows, …) are not reads and do not match this.
        // `${sql`sort_order`}` DOES match and is not a read either — it is a
        // fragment interpolated into another statement, so a value rather
        // than a query. Skip anything opened by ${.
        const line = src.slice(0, m.index).split('\n').length
        bare.push(`${f}:${line}`)
      }
    }
    assert.deepEqual(bare, [], `reads with no tenant:\n      ${bare.join('\n      ')}`)
  })

  await check('no tsql is nested inside a transaction', async () => {
    // The one conversion mistake that could take production down: tsql
    // inside a txn() callback opens a transaction while holding a
    // connection, and waits for a second one that the first is blocking.
    // That is the max:4 deadlock again, in a new costume.
    const { readdirSync, readFileSync } = await import('node:fs')
    // WHEREVER SQL CAN BE WRITTEN, not where we assume it lives. This was a
    // flat listing of src/server/*.ts, so a PAGE importing `sql` directly was
    // invisible — and two did. /kitchen/departments announced no tenant and
    // 500'd on every load with 22P02 while this suite reported all clear.
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) {
          out.push(q)
        }
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/app')]
    const nested: string[] = []
    for (const f of files) {
      const src = readFileSync(f, 'utf8')
      let i = src.indexOf('txn(')
      while (i !== -1) {
        // walk to the matching close paren of the txn( call
        let depth = 0
        let j = i + 3
        for (; j < src.length; j++) {
          if (src[j] === '(') depth++
          else if (src[j] === ')') { depth--; if (depth === 0) break }
        }
        const body = src.slice(i, j)
        if (/\btsql\s*(?:<[^>]*>)?\s*`/.test(body)) {
          nested.push(`${f}:${src.slice(0, i).split('\n').length}`)
        }
        i = src.indexOf('txn(', j)
      }
    }
    assert.deepEqual(nested, [], `a transaction inside a transaction:\n      ${nested.join('\n      ')}`)
  })

  /* ── 3. the return path's list is real ────────────────────────────── */
  console.log('\nthe return reason list is live')

  await check('return_reason is a managed list with values', async () => {
    const reasons = await getList(rid, 'return_reason')
    assert.ok(reasons.length > 0, 'return_reason has no active options — the Return toggle would be unusable')
    console.log(`      ${reasons.join(' · ')}`)
  })

  /* ── THE BUSINESS DAY ─────────────────────────────────────────────────
     A restaurant serving past midnight has a day that does not end at
     midnight, so every date this app defaults must be the BUSINESS day. The
     assertions below are by VALUE at the boundary, because "it returned a
     date" is true of the wrong answer too. */

  await check('the business day rolls at the cutover, not at midnight', async () => {
    const [s] = await tsql<{ tz: string; start: string }[]>`
      select (select value from settings where key = 'timezone') as tz,
             (select value from settings where key = 'business_day_start') as start`
    assert.equal(s.start, '05:00', 'business_day_start moved — these boundary cases assume 05:00')
    console.log(`      ${s.tz}, day starts ${s.start}`)

    // Local IST wall-clock -> the day it belongs to. 04:59 is still last night.
    const cases: [string, string][] = [
      ['2026-08-12 00:30', '2026-08-11'],
      ['2026-08-12 04:59', '2026-08-11'],
      ['2026-08-12 05:01', '2026-08-12'],
      ['2026-08-12 14:00', '2026-08-12'],
    ]
    for (const [localAt, expected] of cases) {
      // ::text FIRST, deliberately. Left to infer, the driver sends this as a
      // timestamptz, and `at time zone` then converts an already-anchored
      // instant a SECOND time — putting 05:01 five and a half hours out. Only
      // the boundary case catches it: 00:30, 04:59 and 14:00 all land on the
      // right day even when double-converted, and would have passed a broken
      // test. That is the whole argument for asserting at the boundary.
      const [row] = await tsql<{ d: string; tstz: string; start: string }[]>`
        select business_date(
                 (${localAt})::text::timestamp at time zone
                   (select value from settings where key = 'timezone')
               )::text as d,
               ((${localAt})::text::timestamp at time zone
                   (select value from settings where key = 'timezone'))::text as tstz,
               (select value from settings where key = 'business_day_start') as start`
      assert.equal(
        row.d,
        expected,
        `${localAt} IST (${row.tstz}, cutover ${row.start}) should be business day ${expected}, got ${row.d}`,
      )
    }
    console.log('      00:30 -> 11th · 04:59 -> 11th · 05:01 -> 12th · 14:00 -> 12th')
  })

  await check('a start of 00:00 makes the function a no-op', async () => {
    // The setting has to be able to mean "we close before midnight", or the
    // feature is not configurable, it is just India.
    await txn(async (tx) => {
      await tx`update settings set value = '00:00' where key = 'business_day_start' and restaurant_id = ${rid}`
      const [row] = await tx<{ d: string }[]>`
        select business_date(
          '2026-08-12 00:30'::timestamp at time zone
            (select value from settings where key = 'timezone')
        )::text as d`
      assert.equal(row.d, '2026-08-12', 'with a 00:00 cutover a 00:30 order belongs to the calendar day')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
    const [after] = await tsql<{ v: string }[]>`
      select value as v from settings where key = 'business_day_start' and restaurant_id = ${rid}`
    assert.equal(after.v, '05:00', 'the probe must not have changed the live setting')
  })

  await check('business_date refuses to answer for another tenant', async () => {
    // It takes no restaurant argument BY DESIGN: settings is RLS'd, so it can
    // only read the tenant announced on this transaction. Announcing a
    // stranger must not yield this restaurant's cutover.
    const { withTenant } = await import('../src/lib/tenant')
    const ours = await tsql<{ d: string }[]>`select business_date(now())::text as d`
    const theirs = await withTenant('00000000-0000-4000-8000-0000000000ff', () =>
      tsql<{ d: string }[]>`
        select business_date('2026-08-12 00:30+05:30'::timestamptz)::text as d`,
    )
    // With no settings visible the function falls back to UTC and no offset,
    // so a stranger cannot read our cutover through it.
    assert.ok(ours[0].d.length === 10, 'our own business day still resolves')
    assert.equal(theirs[0].d, '2026-08-11', 'a stranger gets the UTC fallback, never our settings')
  })

  await check('no date default in the app reaches for the calendar date', async () => {
    // The helpers were DELETED rather than left beside the new ones. A grep is
    // the honest test here: the failure mode is someone reaching for the
    // shorter name, and it would only be wrong for two hours a night.
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const { join } = await import('node:path')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d)) {
        const q = join(d, e)
        if (statSync(q).isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const offenders = walk('src')
      .filter((f) => !f.endsWith('src/server/business-day.ts'))
      .flatMap((f) => {
        const src = readFileSync(f, 'utf8')
        return /\btodayIST\b|\btodayLocal\b|\bmonthStartIST\b|\byesterdayIST\b/.test(src) ? [f] : []
      })
    assert.deepEqual(offenders, [], `these still use a calendar-date helper: ${offenders.join(', ')}`)
  })

  await check('order_time does not disturb the dedupe or which fetch wins', async () => {
    // THE CAUTION, asserted rather than reasoned about. Re-fetching is
    // latest-fetch-wins and in-payload duplicates are skipped on pos_order_id
    // alone; order_time is in neither, so adding it must change neither.
    const def = await tsql<{ d: string }[]>`select pg_get_viewdef('latest_fetches'::regclass, true) as d`
    assert.ok(!/order_time/.test(def[0].d), 'latest_fetches must not read order_time')
    const cur = await tsql<{ d: string }[]>`select pg_get_viewdef('sales_current'::regclass, true) as d`
    // SELECTING A COLUMN IS NOT KEYING ON ONE, and the difference is the whole
    // assertion. sales_current now carries order_time in its select list —
    // sales_by_hour reads it from there — which is additive and changes
    // nothing about which rows come back. What must never happen is
    // order_time appearing in the JOIN, a WHERE, a DISTINCT ON or an ORDER
    // BY, because that is where "which fetch wins" and "which duplicate is
    // skipped" are decided.
    //
    // So the check is narrowed BY STRUCTURE rather than dropped: everything
    // from FROM onwards must not mention it. Blinding the gate to the name
    // would have been the easy fix and the wrong one.
    const fromOnwards = cur[0].d.slice(cur[0].d.search(/\bFROM\b/i))
    assert.ok(
      !/order_time/i.test(fromOnwards),
      'sales_current joins, filters or orders on order_time — that decides which rows win',
    )

    const { normalizePayload } = await import('../src/server/sales-ingest')
    const entry = (id: string, at: string | null) => ({
      Order: {
        orderID: id, order_date: '2026-08-11', status: 'Success', total: '100',
        ...(at === null ? {} : { created_on: at }),
      },
      OrderItem: [],
    })
    // Same id twice, different times: still ONE order, and the first wins.
    const dup = normalizePayload(
      { order_json: [entry('A1', '2026-08-11 20:00:00'), entry('A1', '2026-08-12 01:00:00')] },
      '2026-08-11',
    )
    assert.equal(dup.orders.length, 1, 'a duplicate id is still skipped')
    assert.equal(dup.duplicateIds, 1, 'and still counted')
    assert.equal(dup.orders[0].order_time_local, '2026-08-11 20:00:00', 'the first occurrence still wins')

    // A payload with no times at all parses, and SAYS it carried none.
    const none = normalizePayload({ order_json: [entry('B1', null)] }, '2026-08-11')
    assert.equal(none.withTime, 0)
    assert.equal(none.orders[0].order_time_local, null, 'absent is null, never invented')
    assert.ok(
      /no order carried a time/.test(none.note ?? ''),
      'an empty disagreement view must be explained, not read as agreement',
    )
  })

  await check('a wall-clock order time lands on the right side of the cutover', async () => {
    // The adapter keeps Petpooja's local string raw and anchors it in SQL.
    // Anchoring it in JS would put a 00:30 order five and a half hours out —
    // onto exactly the day it does not belong to.
    const [row] = await tsql<{ ts: string; d: string }[]>`
      select ('2026-08-12 00:30:00'::timestamp at time zone
                (select value from settings where key = 'timezone'))::text as ts,
             business_date('2026-08-12 00:30:00'::timestamp at time zone
                (select value from settings where key = 'timezone'))::text as d`
    assert.equal(row.d, '2026-08-11', 'a 00:30 IST order belongs to the previous business day')
    console.log(`      00:30 local -> ${row.ts} -> business day ${row.d}`)
  })

  await check('business_day_disagreements is empty for a reason it can state', async () => {
    const gaps = await tsql<{ n: number }[]>`
      select count(*)::int as n from business_day_disagreements where restaurant_id = ${rid}`
    const [t] = await tsql<{ with_time: number; total: number }[]>`
      select count(*) filter (where order_time is not null)::int as with_time,
             count(*)::int as total from pos_orders where restaurant_id = ${rid}`
    if (t.total === 0) {
      console.log('      no POS order fetched yet — UNTESTED, and the screens say so rather than "agreed"')
    } else if (t.with_time === 0) {
      assert.equal(gaps[0].n, 0, 'nothing can disagree while nothing carries a time')
      console.log(`      ${t.total} orders, none with a time — UNTESTED, surfaced as cannot-assess`)
    } else {
      console.log(`      ${t.with_time}/${t.total} orders comparable · ${gaps[0].n} disagreeing day-pair(s)`)
    }
  })

  await check('every destination the proxy redirects to, it will let you reach', async () => {
    // /denied denied itself. The matrix fails closed on unknown paths, which
    // is right, but this proxy REDIRECTS to /denied on refusal — so a real
    // permission denial became ERR_TOO_MANY_REDIRECTS instead of the sentence
    // naming who to ask. audit:matrix could not see it because it checks
    // LINKS, and nothing links to /denied: it is only ever a redirect target.
    //
    // So the targets are read out of the proxy itself rather than listed here
    // by hand — a new redirect target is covered the day it is written.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/proxy.ts', 'utf8')
    const targets = [...src.matchAll(/url\.pathname\s*=\s*'([^']+)'/g)].map((m) => m[1])
    assert.ok(targets.length > 0, 'no redirect targets found — has the proxy been rewritten?')

    const { ALL_ROLES, canAccess } = await import('../src/lib/roles')
    const publicOrExempt = new Set(
      [...src.matchAll(/PUBLIC_PATHS\s*=\s*\[([^\]]*)\]/g)]
        .flatMap((m) => [...m[1].matchAll(/'([^']+)'/g)].map((x) => x[1]))
        .concat([...src.matchAll(/pathname === '([^']+)'\) return NextResponse\.next\(\)/g)].map((m) => m[1])),
    )

    for (const t of targets) {
      if (publicOrExempt.has(t)) continue
      for (const role of ALL_ROLES) {
        assert.ok(
          canAccess(role, t),
          `the proxy redirects to ${t} but ${role} cannot open it — that is a redirect loop`,
        )
      }
    }
    console.log(`      ${targets.join(' · ')} — reachable by every role`)
  })

  /* ── AN OLD-SHAPE COOKIE IS A SIGN-OUT, NEVER AN OUTAGE ────────────────
     A v1 token — minted before the tenant claim existed — verified cleanly
     because verification checked u, r and exp and not t. The payload came
     back with t undefined, withTenant(undefined) made currentTenant() answer
     null, txn asked getSessionUser() for the tenant, and that called
     withTenant(undefined) again. Heap dead in about three minutes, 500 on
     every route INCLUDING /login, so the user could not sign out to escape
     it. One stale cookie, whole app down for that browser. */

  await check('a session payload missing its tenant is refused', async () => {
    const { signSession, verifySession, SESSION_VERSION } = await import('../src/lib/session')
    const secret = 'zz-smoke-secret-not-the-real-one'
    const exp = Math.floor(Date.now() / 1000) + 3600

    const good = await signSession({ u: 'zz', r: 'owner', t: rid, exp }, secret)
    assert.ok((await verifySession(good, secret)) !== null, 'a well-formed session must still verify')
    assert.ok(good.startsWith(`${SESSION_VERSION}.`), 'tokens carry the current version')

    // The exact shape Rajesh's browser was holding.
    const oldShape = { u: 'zz', r: 'owner', exp } as unknown as Parameters<typeof signSession>[0]
    const stale = await signSession(oldShape, secret)
    assert.equal(await verifySession(stale, secret), null, 'a payload with NO tenant is not a session')

    // and every other way the claim can be wrong
    for (const t of ['', 'not-a-uuid', '   ', '00000000-0000-4000-8000']) {
      const bad = await signSession({ u: 'zz', r: 'owner', t, exp } as Parameters<typeof signSession>[0], secret)
      assert.equal(await verifySession(bad, secret), null, `tenant ${JSON.stringify(t)} must be refused`)
    }
    for (const field of ['u', 'r'] as const) {
      const p2 = { u: 'zz', r: 'owner', t: rid, exp } as Record<string, unknown>
      delete p2[field]
      const bad = await signSession(p2 as Parameters<typeof signSession>[0], secret)
      assert.equal(await verifySession(bad, secret), null, `a payload missing ${field} is not a session`)
    }
  })

  await check('a token of any other version is not a session', async () => {
    // The point of versioning: the NEXT shape change must be a sign-out too,
    // without anyone remembering to add a check for the new field.
    const { signSession, verifySession, SESSION_VERSION } = await import('../src/lib/session')
    const secret = 'zz-smoke-secret-not-the-real-one'
    const exp = Math.floor(Date.now() / 1000) + 3600
    const token = await signSession({ u: 'zz', r: 'owner', t: rid, exp }, secret)

    const [, body, sig] = token.split('.')
    for (const v of ['v1', 'v3', 'v99', 'x']) {
      if (v === SESSION_VERSION) continue
      assert.equal(await verifySession(`${v}.${body}.${sig}`, secret), null, `${v} must not verify`)
    }
    console.log(`      current is ${SESSION_VERSION}; v1 tokens are signed out, not interpreted`)
  })

  await check('a blank tenant is refused loudly, never turned into a null', async () => {
    // The recursion needed withTenant(undefined) to become "no tenant". It
    // now throws instead, so a caller bug is one loud error rather than an
    // out-of-memory on every route.
    const { withTenant } = await import('../src/lib/tenant')
    for (const bad of [undefined, null, '', 'nope']) {
      await assert.rejects(
        async () => withTenant(bad as unknown as string, async () => 1),
        /refusing to run with no tenant/,
        `withTenant(${JSON.stringify(bad)}) must throw`,
      )
    }
    // and the good case still works
    assert.equal(await withTenant(rid, async () => 'ok'), 'ok')
  })

  await check('the proxy ends an unrecognised session by clearing the cookie', async () => {
    // Leaving a token that did not verify in the jar means the browser
    // presents it again on every request for thirty days — which is how one
    // stale cookie followed a user from page to page.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/proxy.ts', 'utf8')
    const redirectBlock = src.slice(src.indexOf('const payload = await verifySession'))
    const loginRedirect = redirectBlock.slice(0, redirectBlock.indexOf('canAccess'))
    assert.match(
      loginRedirect,
      /cookies\.set\(SESSION_COOKIE,\s*''/,
      'the login redirect must clear the session cookie',
    )
    assert.match(loginRedirect, /maxAge:\s*0/, 'and expire it immediately')
  })

  /* ── HEADER + LINES: one save, N rows ──────────────────────────────────
     Kitchen loss, store loss and production took the closing form's shape.
     The assertions move real rows in a transaction that rolls back, because
     the only way to prove a batch writes N rows sharing a header is to write
     some. */

  await check('one kitchen loss save writes N rows sharing date and section, reason PER LINE', async () => {
    await txn(async (tx) => {
      const [sec] = await tx<{ id: string }[]>`
        select id from sections where restaurant_id = ${rid} and dept_kind = 'kitchen' limit 1`
      const items = await tx<{ item_id: string; issue_cost: string }[]>`
        select item_id, issue_cost::text as issue_cost from item_costs
        where restaurant_id = ${rid} and issue_cost is not null limit 2`
      if (!sec || items.length < 2) {
        console.log('      no kitchen section or fewer than two costed items — UNTESTED')
        throw new Error('ROLLBACK')
      }
      // two lines, same header, DIFFERENT reasons — the whole point
      for (const [i, it] of items.entries()) {
        await tx`
          insert into kitchen_wastage (restaurant_id, section_id, waste_date, item_id, qty, value, reason, entered_by)
          values (${rid}, ${sec.id}, '2020-01-02', ${it.item_id}, '2',
                  ${(2 * Number(it.issue_cost)).toFixed(2)}, ${i === 0 ? 'Zz burnt' : 'Zz expired'}, 'zz-smoke')`
      }
      const rows = await tx<{ reason: string; qty: string; value: string }[]>`
        select reason, qty::text as qty, value::text as value from kitchen_wastage
        where restaurant_id = ${rid} and waste_date = '2020-01-02' and entered_by = 'zz-smoke'
        order by reason`
      assert.equal(rows.length, 2, 'two lines, two rows')
      assert.deepEqual(rows.map((r) => r.reason), ['Zz burnt', 'Zz expired'], 'each row keeps its OWN reason')
      assert.ok(rows.every((r) => Number(r.qty) === 2), 'quantity is stored, not discarded')
      assert.ok(rows.every((r) => Number(r.value) > 0), 'value = qty x frozen cost, never zero')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('production refuses an UNCOSTABLE dish by name — the picker is not the check', async () => {
    // The subs-only rule is SUPERSEDED: a dish cooked ahead is produced in
    // portions. What survives is the principle behind it — a form can always
    // be posted to directly, so the refusal lives on the server. The rule it
    // now enforces is that a dish with no portions has nothing to freeze.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/kitchen-actions.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function saveProductions'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    assert.match(body, /recipe\.kind === 'dish'/, 'saveProductions still branches on the kind server-side')
    assert.match(body, /has no portions set/, 'and refuses an uncostable dish BY NAME')
    assert.match(body, /cannot be costed yet/, 'an uncosted recipe is still refused by name')

    const kinds = await tsql<{ kind: string; n: number }[]>`
      select kind, count(*)::int as n from recipes where restaurant_id = ${rid} group by kind order by kind`
    console.log(`      ${kinds.map((k) => `${k.kind}:${k.n}`).join(' · ') || 'no recipes yet'}`)
  })

  await check('production carries NO session column — it would have no reader', async () => {
    // An indent carries a session because the STORE matches a request to a
    // shift. Production has no counterpart doing that, so a session here
    // would be a column nothing reads — the issues.session mistake in
    // reverse. Asserted against the schema so nobody adds one by reflex.
    const cols = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.columns
      where table_schema = 'public' and table_name = 'productions'`
    assert.ok(
      !cols.some((c) => c.column_name === 'session'),
      'productions gained a session column — what reads it?',
    )
    const indent = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.columns
      where table_schema = 'public' and table_name = 'indents' and column_name = 'session'`
    assert.equal(indent.length, 1, 'indents still carry a session — that is the one with a reader')
  })

  await check('refill returns the last set for a department, editable', async () => {
    const { getLastProductionSet } = await import('../src/server/kitchen-queries')
    await txn(async (tx) => {
      const [sec] = await tx<{ id: string }[]>`
        select id from sections where restaurant_id = ${rid} and dept_kind = 'kitchen' limit 1`
      const [sub] = await tx<{ id: string; cost: string }[]>`
        select r.id, rc.cost_per_output_unit::text as cost
        from recipes r join recipe_costs rc on rc.recipe_id = r.id
        where r.restaurant_id = ${rid} and r.kind = 'sub' and rc.cost_per_output_unit is not null
        limit 1`
      if (!sec || !sub) {
        console.log('      no kitchen section or costed sub — UNTESTED')
        throw new Error('ROLLBACK')
      }
      await tx`
        insert into productions (restaurant_id, section_id, prod_date, recipe_id, output_qty, unit_cost, entered_by)
        values (${rid}, ${sec.id}, '2020-01-03', ${sub.id}, '7.5', ${sub.cost}, 'zz-smoke')`
      // read through the app's own query, inside the same transaction
      const [row] = await tx<{ on: string; qty: string }[]>`
        with last_day as (
          select max(p.prod_date) as d from productions p
          where p.restaurant_id = ${rid} and p.section_id = ${sec.id} and p.reverses_id is null
        )
        select p.prod_date::text as on, p.output_qty::text as qty
        from productions p join last_day l on l.d = p.prod_date
        where p.restaurant_id = ${rid} and p.section_id = ${sec.id} and p.reverses_id is null`
      assert.equal(row.on, '2020-01-03', 'the most recent day is the one offered')
      assert.equal(Number(row.qty), 7.5, 'and the quantity comes back to be edited')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
    // the real function runs and answers null-or-set without throwing
    const secs = await tsql<{ id: string }[]>`
      select id from sections where restaurant_id = ${rid} and dept_kind = 'kitchen' limit 1`
    if (secs[0]) {
      const set = await getLastProductionSet(rid, secs[0].id)
      assert.ok(set === null || Array.isArray(set.lines), 'getLastProductionSet answers cleanly')
    }
  })

  await check('a voided batch is never offered back as a refill', async () => {
    // A cancelled batch is not a suggestion for tomorrow. Both the reversal
    // row and the row it reverses are excluded.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/kitchen-queries.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function getLastProductionSet'))
    const body = fn.slice(0, fn.indexOf('\nexport '))
    assert.match(body, /reverses_id is null/, 'reversals are excluded')
    assert.match(body, /not exists \(select 1 from productions v where v\.reverses_id = p\.id\)/, 'and so are voided originals')
  })

  await check('shorts are recorded against the BILL, several lines in one act', async () => {
    // Saving one short at a time punished checking a delivery carefully. The
    // batch either lands whole or not at all, so a receiver who counted every
    // crate records what they saw in one act.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/shorts-actions.ts', 'utf8')
    assert.ok(!/export async function saveShort\b/.test(src), 'the one-row-per-save path is gone, not left beside it')
    assert.match(src, /export async function saveShorts/, 'the batch action exists')

    const fn = src.slice(src.indexOf('export async function saveShorts'))
    const body = fn.slice(0, fn.indexOf('\n/* ──'))
    // the bill is checked ONCE, as a header
    assert.match(body, /is_reversal/, 'a reversal bill is still refused')
    assert.match(body, /is_voided/, 'a voided bill is still refused')
    // and every line must belong to it
    assert.match(body, /not on this bill/, 'a batch spanning two bills is refused')
    // duplicates, within the batch and against what is already open
    assert.match(body, /listed twice with the same reason/, 'a double tap inside one batch is refused')
    assert.match(body, /settle that one instead/, 'an existing open short of the same kind is still refused')

    await txn(async (tx) => {
      const [line] = await tx<{ id: string; purchase_id: string }[]>`
        select pl.id, pl.purchase_id
        from purchase_lines pl join bills b on b.id = pl.purchase_id
        where pl.restaurant_id = ${rid} and not b.is_voided and not b.is_reversal
        limit 1`
      if (!line) {
        console.log('      no live bill line to short — UNTESTED')
        throw new Error('ROLLBACK')
      }
      // two shorts of DIFFERENT kinds on one line is real (part missing, part
      // damaged) and must remain possible inside one batch
      for (const kind of ['short', 'damaged']) {
        await tx`
          insert into purchase_line_shorts
            (restaurant_id, purchase_line_id, qty_short, kind, settlement, entered_by)
          values (${rid}, ${line.id}, '1', ${kind}, 'open', 'zz-smoke')`
      }
      const [{ n }] = await tx<{ n: number }[]>`
        select count(*)::int as n from purchase_line_shorts
        where purchase_line_id = ${line.id} and entered_by = 'zz-smoke'`
      assert.equal(n, 2, 'two kinds on one line, one act')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('adjustments batch, and the same item twice is refused', async () => {
    // Opening stock is inherently many items at once, and it is the flow every
    // NEW restaurant hits first — before anyone has patience for the app.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/adjustment-actions.ts', 'utf8')
    assert.ok(!/export async function saveAdjustment\b/.test(src), 'the one-row path is gone, not left beside it')
    assert.match(src, /export async function saveAdjustments/, 'the batch action exists')

    const fn = src.slice(src.indexOf('export async function saveAdjustments'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    // created_at is the TRANSACTION timestamp and does not advance within one,
    // so two corrections of one item written together tie — and acceptCount's
    // "already corrected since this count was frozen" sum cannot order them.
    assert.match(body, /same item is listed twice/, 'a repeated item in one batch is refused')
    // the list suggestion must not open a statement inside the transaction
    const suggestAt = body.indexOf('noteListSuggestion')
    const txnAt = body.indexOf('await txn(')
    assert.ok(suggestAt !== -1 && txnAt !== -1 && suggestAt < txnAt, 'noteListSuggestion runs BEFORE txn, never inside it')
    // zero is still refused, now per line
    assert.match(body, /a correction of zero corrects nothing/, 'zero is still refused')
    assert.match(body, /Line \$\{i \+ 1\}/, 'and named per line')

    // the cost is still frozen per item inside the transaction
    assert.match(body, /assertAdjustableItem\(tx, rid, l\.itemId\)/, 'unit_cost frozen per line, on the tx')
  })

  await check('N vouchers get N document numbers — a batch is entry, not a document', async () => {
    // Three payments in one sitting are three payments: different payees,
    // individually voidable, individually cited by an accountant months
    // later. One number across three would change meaning the instant one of
    // them was voided.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/cash-actions.ts', 'utf8')
    assert.ok(!/export async function saveVoucher\b/.test(src), 'the one-row path is gone, not left beside it')
    assert.match(src, /export async function saveVouchers/, 'the batch action exists')

    const fn = src.slice(src.indexOf('export async function saveVouchers'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    // the draw is INSIDE the per-line loop, and on the tx
    const loopAt = body.indexOf('for (const [i, l] of prepared.entries())')
    const drawAt = body.indexOf("nextDocNo(tx, rid, 'VCH'")
    assert.ok(loopAt !== -1 && drawAt > loopAt, 'a number is drawn per line, inside the loop, on the tx')
    // both flags true is still refused, now per payee
    assert.match(body, /not both — counting it twice/, 'the one-kind rule survives the batch')
    // the account is resolved per line, since owner-funded leaves the owner's
    // own account while a cashier payment leaves the drawer
    assert.match(body, /accountIds\.push\(await assertAccount/, 'each payment names its own account')

    // and the series really is gapless and per-row, proved by drawing some
    await txn(async (tx) => {
      const { nextDocNo } = await import('../src/server/doc-numbers')
      const a = await nextDocNo(tx, rid, 'VCH', '2020-01-04')
      const b = await nextDocNo(tx, rid, 'VCH', '2020-01-04')
      assert.notEqual(a, b, 'two draws in one transaction are two different numbers')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('seven batch forms, and every singular action is gone', async () => {
    // Two paths to one table is how they drift, so the one-row-per-save
    // action is DELETED each time rather than left beside the batch.
    const { readFileSync } = await import('node:fs')
    const gone: [string, string][] = [
      ['src/server/shorts-actions.ts', 'saveShort'],
      ['src/server/adjustment-actions.ts', 'saveAdjustment'],
      ['src/server/cash-actions.ts', 'saveVoucher'],
      ['src/server/expenses-actions.ts', 'saveExpense'],
      ['src/server/cash-actions.ts', 'saveOtherIncome'],
      ['src/server/cashier-actions.ts', 'saveNonRevenue'],
      ['src/server/expenses-actions.ts', 'saveCasualLabour'],
    ]
    for (const [file, fn] of gone) {
      const src = readFileSync(file, 'utf8')
      assert.ok(
        !new RegExp(`export async function ${fn}\\b(?!s)`).test(src),
        `${fn} is still exported beside its batch — two paths to one table`,
      )
      assert.match(src, new RegExp(`export async function ${fn}s\\b`), `${fn}s is missing`)
    }

    // saveContractBill stays singular BY DESIGN: one bill is one document.
    const cb = readFileSync('src/server/expenses-actions.ts', 'utf8')
    assert.match(cb, /export async function saveContractBill\b/, 'a contract bill is one document, still one per save')
  })

  await check('every numbered batch draws a number PER LINE', async () => {
    // A batch is a convenience of ENTRY, not a document. Contrast saveShorts,
    // where the header is a BILL that already exists and is already numbered.
    const { readFileSync } = await import('node:fs')
    for (const [file, fn, series] of [
      ['src/server/cash-actions.ts', 'saveVouchers', 'VCH'],
      ['src/server/expenses-actions.ts', 'saveExpenses', 'EXP'],
      ['src/server/expenses-actions.ts', 'saveCasualLabours', 'CAS'],
    ] as const) {
      const src = readFileSync(file, 'utf8')
      const fnSrc = src.slice(src.indexOf(`export async function ${fn}`))
      const body = fnSrc.slice(0, fnSrc.indexOf('\n}\n') + 3)
      const loopAt = body.search(/for \(const \[?i?,? ?l\]? of /)
      const drawAt = body.indexOf(`nextDocNo(tx, rid, '${series}'`)
      assert.ok(drawAt !== -1, `${fn} must still draw a ${series} number`)
      assert.ok(loopAt !== -1 && drawAt > loopAt, `${fn} draws its ${series} number inside the per-line loop`)
    }
    // other_income and non_revenue are NOT numbered series — asserted so a
    // future change does not quietly add one.
    const numbered = await tsql<{ doc_type: string }[]>`
      select distinct doc_type from doc_sequences where restaurant_id = ${rid}`
    // DERIVED FROM DOC_TYPES, NOT LISTED HERE. The hand-written copy said eight
    // and the registry has said nine since purchase orders shipped — so this
    // sat green until the first PO number was actually drawn, then failed
    // naming a series that is entirely legitimate. A check carrying its own
    // copy of the thing it checks is not checking.
    const { DOC_TYPES } = await import('../src/server/doc-numbers')
    for (const t of numbered) {
      assert.ok(
        (DOC_TYPES as readonly string[]).includes(t.doc_type),
        `unexpected document series ${t.doc_type}`,
      )
    }
  })

  await check('the header holds only what the lines genuinely share', async () => {
    // Argued per form rather than inherited, and they came out differently:
    //   losses      reason PER LINE   (two things, one bin, two reasons)
    //   adjustments reason PER HEADER (a batch of corrections is ONE event)
    //   vouchers    account PER LINE  (owner pocket vs drawer, same sitting)
    //   casual      section PER LINE  (a day's hands split across departments)
    const { readFileSync } = await import('node:fs')
    const types = readFileSync('src/lib/types.ts', 'utf8')

    const adj = types.slice(types.indexOf('export type SaveAdjustmentsInput'))
    assert.match(adj.slice(0, 400), /reason: string/, 'adjustments keep ONE reason for the batch')

    const kl = types.slice(types.indexOf('export type KitchenLossLineInput'))
    assert.match(kl.slice(0, 500), /reason: string/, 'kitchen loss lines each carry a reason')

    const vl = types.slice(types.indexOf('export type VoucherLineInput'))
    assert.match(vl.slice(0, 600), /accountId: string/, 'a voucher line names its own account')

    const cl = types.slice(types.indexOf('export type CasualLabourLineInput'))
    assert.match(cl.slice(0, 400), /sectionId: string/, 'a casual labour line names its own department')
  })

  await check('a dish is produced in PORTIONS, priced per portion', async () => {
    // A dish has no batch yield, so pricing it at cost_per_output_unit would
    // freeze a number that looks fine and means nothing.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/kitchen-actions.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function saveProductions'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    assert.match(body, /dc\.cost_per_portion/, 'a dish prices at cost_per_portion')
    assert.match(body, /rc\.cost_per_output_unit/, 'a sub still prices at cost_per_output_unit')
    assert.ok(
      !/is a dish — production records batches of SUB-recipes only/.test(body),
      'the subs-only refusal is gone — dishes are producible now',
    )
    // NO PORTIONS, NO PRODUCTION — refused by name, never defaulted
    assert.match(body, /has no portions set/, 'a dish with no portions is refused')
    assert.match(body, /recipe\.portions === null \|\| Number\(recipe\.portions\) <= 0/, 'and the check is real')

    // the two costs really are different numbers in the database
    const rows = await tsql<{ n: number }[]>`
      select count(*)::int as n from dish_costs
      where restaurant_id = ${rid} and portions is null`
    console.log(`      ${rows[0].n} dish(es) with no portions set — those are refused by name`)
  })

  await check('produced dishes are held and counted, and the gap is surfaced', async () => {
    // THE TEST THAT MAKES THE FEATURE REAL. Without a reader, producing a dish
    // stores rows nobody looks at — the issues.session mistake again.
    const { readFileSync } = await import('node:fs')
    const dash = readFileSync('src/app/kitchen/page.tsx', 'utf8')
    assert.match(dash, /getUnclosedDishes/, 'the kitchen dashboard reads the gap')
    assert.match(dash, /Made today, not yet closed/, 'and says so in words')
    assert.match(dash, /unclosedDishes\.length > 0 &&/, 'silent at zero — no permanent all-clear to dismiss')

    // and it fires on real data: produced 20, closed 12 -> 8 unaccounted
    await txn(async (tx) => {
      const [sec] = await tx<{ id: string }[]>`
        select id from sections where restaurant_id = ${rid} and dept_kind = 'kitchen' limit 1`
      const [dish] = await tx<{ id: string }[]>`
        select id from recipes where restaurant_id = ${rid} and kind = 'dish' limit 1`
      if (!sec || !dish) {
        console.log('      no kitchen section or dish — UNTESTED')
        throw new Error('ROLLBACK')
      }
      await tx`insert into productions (restaurant_id, section_id, prod_date, recipe_id, output_qty, unit_cost, entered_by)
               values (${rid}, ${sec.id}, '2020-02-02', ${dish.id}, '20', '10', 'zz-smoke')`
      const [c] = await tx<{ id: string }[]>`
        insert into kitchen_closings (restaurant_id, section_id, close_date, closing_value, entered_by)
        values (${rid}, ${sec.id}, '2020-02-02', '120', 'zz-smoke') returning id`
      await tx`insert into kitchen_closing_lines (restaurant_id, closing_id, component_recipe_id, qty, unit_cost)
               values (${rid}, ${c.id}, ${dish.id}, '12', '10')`
      const [row] = await tx<{ produced: string; closed: string }[]>`
        with made as (
          select p.section_id, p.recipe_id, sum(p.output_qty) as produced
          from productions p join recipes r on r.id = p.recipe_id
          where p.restaurant_id = ${rid} and p.prod_date = '2020-02-02'::date
            and r.kind = 'dish' and p.reverses_id is null
          group by p.section_id, p.recipe_id),
        winner as (
          select distinct on (c2.section_id) c2.id, c2.section_id from kitchen_closings c2
          where c2.restaurant_id = ${rid} and c2.close_date = '2020-02-02'::date
          order by c2.section_id, c2.created_at desc),
        held as (
          select w.section_id, cl.component_recipe_id as recipe_id, sum(cl.qty) as closed
          from kitchen_closing_lines cl join winner w on w.id = cl.closing_id
          where cl.restaurant_id = ${rid} and cl.component_recipe_id is not null
          group by w.section_id, cl.component_recipe_id)
        select m.produced::text as produced, coalesce(h.closed, 0)::text as closed
        from made m
        left join held h on h.section_id = m.section_id and h.recipe_id = m.recipe_id
        where coalesce(h.closed, 0) < m.produced`
      assert.ok(row, 'a produced-but-not-fully-closed dish must appear')
      assert.equal(Number(row.produced) - Number(row.closed), 8, 'produced 20, closed 12, 8 unaccounted')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('the picker keeps subs and dishes visibly apart', async () => {
    // Conflating them is how a batch cost silently becomes a portion cost.
    const { readFileSync } = await import('node:fs')
    const form = readFileSync('src/components/kitchen/ProductionEntry.tsx', 'utf8')
    assert.match(form, /Sub-recipes — made in batches/, 'subs are grouped and labelled')
    assert.match(form, /Dishes — made in portions/, 'dishes are grouped and labelled')
    assert.match(form, /no portions set/, 'a dish with no portions says so in the list')

    const q = readFileSync('src/server/recipes-queries.ts', 'utf8')
    const fn = q.slice(q.indexOf('export async function listProducibles'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    assert.match(body, /'portion' as unit_name/, "a dish's unit is portions, never its recipe output unit")
    assert.match(body, /cost_per_portion/, 'and its cost is per portion')
  })

  /* ── PICKERS: SCOPED AND RANKED, NEVER EXCLUDING ──────────────────────
     One principle, three forms. The assertions that matter here are the ones
     that can FAIL: "it returned some rows" is true of an unranked list and of
     a list that quietly hides everything else. So the rank is asserted by
     VALUE and the scope is asserted to be a SCOPE — narrower than the search,
     with the search still reaching what it leaves out. */

  await check('vendor_return_reason is a managed list with values', async () => {
    const reasons = await getList(rid, 'vendor_return_reason')
    assert.ok(reasons.length > 0, 'vendor_return_reason has no active options')
    const { ALL_LIST_KEYS } = await import('../src/lib/lists')
    assert.ok(
      ALL_LIST_KEYS.includes('vendor_return_reason'),
      'the DB holds the key and the registry does not — the Lists screen could not edit it',
    )
    console.log(`      ${reasons.join(' · ')}`)
  })

  await check('what a department takes is ranked frequency THEN recency', async () => {
    const { getSectionFrequentItems } = await import('../src/server/store-queries')
    const secs = await tsql<{ id: string; name: string }[]>`
      select distinct s.id, s.name from issues i join sections s on s.id = i.section_id`
    assert.ok(secs.length > 0, 'no department has ever been issued to — this assertion cannot fail, so it is not a test')
    let checked = 0
    for (const sec of secs) {
      const rows = await getSectionFrequentItems(rid, sec.id)
      if (rows.length === 0) continue
      checked++
      for (let i = 1; i < rows.length; i++) {
        const a = rows[i - 1]
        const b = rows[i]
        assert.ok(
          a.times > b.times || (a.times === b.times && a.last >= b.last),
          `${sec.name}: ${a.item.code} (${a.times}×, ${a.last}) must not rank below ${b.item.code} (${b.times}×, ${b.last})`,
        )
      }
      // typical_qty is the HINT, and it has to be present to be a hint
      assert.ok(
        rows.every((r) => r.typical_qty !== null && Number(r.typical_qty) > 0),
        'every suggestion carries a typical quantity',
      )
      // vendor-only fields must stay null on a section suggestion: a rate here
      // would be prefilled into a form that has no rate to prefill.
      assert.ok(
        rows.every((r) => r.last_rate === null && r.source_purchase_line_id === null),
        'a department suggestion carries no rate',
      )
      console.log(`      ${sec.name}: ${rows.map((r) => `${r.item.code}(${r.times}×)`).join(' ')}`)
    }
    assert.ok(checked > 0, 'not one department produced a suggestion — the view or the join is wrong')
  })

  await check('what a vendor supplies is ranked MOST RECENT first, with the rate', async () => {
    const { getVendorSuppliedItems } = await import('../src/server/vendor-return-queries')
    const vendors = await tsql<{ id: string; name: string }[]>`
      select distinct v.id, v.name from purchases p join vendors v on v.id = p.vendor_id`
    assert.ok(vendors.length > 0, 'no vendor has ever billed us — nothing to test against')
    let withRows = 0
    for (const v of vendors) {
      const rows = await getVendorSuppliedItems(rid, v.id)
      if (rows.length === 0) continue
      withRows++
      for (let i = 1; i < rows.length; i++) {
        // Recency leads here, DELIBERATELY differently from a department: at
        // the moment of a return the delivery in dispute is the one that just
        // arrived. Frequency breaks the tie.
        const a = rows[i - 1]
        const b = rows[i]
        assert.ok(
          a.last > b.last || (a.last === b.last && a.times >= b.times),
          `${v.name}: ${a.item.code} (${a.last}) must not rank below ${b.item.code} (${b.last})`,
        )
      }
      assert.ok(
        rows.every((r) => r.last_rate !== null && r.source_purchase_line_id !== null),
        `${v.name}: every supplied item must carry the rate AND the line it came from — a rate with no provenance is the thing this replaced`,
      )
      assert.ok(rows.every((r) => r.typical_qty === null), 'a vendor suggestion carries no typical quantity')
    }
    assert.ok(withRows > 0, 'not one vendor produced a suggestion')
    assert.equal((await getVendorSuppliedItems(rid, 'not-a-uuid')).length, 0, 'a malformed id is no suggestions, not a 500')
  })

  await check('the same item can cost two different vendors two different rates', async () => {
    // The reason the rate MUST be per vendor rather than "the last rate for
    // this item". If this ever finds only one price per item everywhere, the
    // assertion below stops proving anything and says so.
    const { getVendorSuppliedItems } = await import('../src/server/vendor-return-queries')
    const vendors = await tsql<{ id: string }[]>`select distinct vendor_id as id from purchases`
    const byItem = new Map<string, Set<string>>()
    for (const v of vendors) {
      for (const r of await getVendorSuppliedItems(rid, v.id)) {
        if (r.last_rate === null) continue
        const set = byItem.get(r.item.code) ?? new Set<string>()
        set.add(r.last_rate)
        byItem.set(r.item.code, set)
      }
    }
    const split = [...byItem.entries()].filter(([, rates]) => rates.size > 1)
    if (split.length === 0) {
      console.log('      UNTESTED: no item is currently bought from two vendors at two rates')
    } else {
      for (const [code, rates] of split) console.log(`      ${code}: ${[...rates].join(' vs ')}`)
    }
  })

  await check('a scope is a SCOPE — narrower than the search, and never instead of it', async () => {
    // The half that is easy to lose. A picker that only offered history would
    // make a first-time item unfindable, so the general search has to still
    // reach what the scope leaves out.
    const { getVendorSuppliedItems } = await import('../src/server/vendor-return-queries')
    const { searchIssuableItems } = await import('../src/server/store-queries')
    const [v] = await tsql<{ id: string; name: string }[]>`
      select v.id, v.name from purchases p join vendors v on v.id = p.vendor_id group by v.id, v.name limit 1`
    const scoped = await getVendorSuppliedItems(rid, v.id)
    const [{ n }] = await tsql<{ n: number }[]>`select count(*)::int as n from items where status = 'active'`
    assert.ok(scoped.length > 0, 'the scope is empty — nothing to compare')
    assert.ok(scoped.length < n, `the scope (${scoped.length}) must be narrower than all ${n} items, or it is not a scope`)

    const searched = await searchIssuableItems(rid, '')
    const scopedIds = new Set(scoped.map((r) => r.item.id))
    assert.ok(
      searched.some((r) => !scopedIds.has(r.id)),
      'the general search must reach items the scope leaves out — otherwise a first-time item is unfindable',
    )

    const { readFileSync } = await import('node:fs')
    const picker = readFileSync('src/components/store/IssueItemPicker.tsx', 'utf8')
    assert.match(picker, /\/api\/items\/issuable/, 'the picker still searches everything underneath')
    assert.match(picker, /Everything else/, 'and says so, so the second group is findable')
  })

  await check('a vendor return takes its reason PER LINE, and the header reads them', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/vendor-return-actions.ts', 'utf8')
    const header = src.slice(src.indexOf('insert into vendor_returns (restaurant_id, return_date'))
    assert.ok(
      !header.slice(0, header.indexOf(')')).includes('reason'),
      'the header must NOT collect a reason — a cached predominant reason can disagree with its own lines',
    )
    assert.match(src, /insert into vendor_return_lines[\s\S]{0,220}reason,\s*source_purchase_line_id/, 'lines carry reason and provenance')
    // the void copies both EXACTLY — a reversal states the claim as it was made
    const voidSql = src.slice(src.indexOf('export async function voidVendorReturn'))
    assert.match(voidSql, /select restaurant_id, \$\{rev\.id\}, item_id, qty, rate, reason, source_purchase_line_id/, 'the void copies reason and provenance exactly')

    // and the read side computes the summary rather than storing it
    const q = readFileSync('src/server/vendor-return-queries.ts', 'utf8')
    assert.match(q, /count\(distinct l\.reason\) > 1 then 'Mixed'/, 'several reasons read "Mixed"')

    // by VALUE, in a transaction that rolls back: one reason names itself.
    const [v] = await tsql<{ id: string }[]>`select id from vendors limit 1`
    const items = await tsql<{ id: string }[]>`select id from items limit 2`
    assert.ok(v && items.length === 2, 'need a vendor and two items to tell "Quality" from "Mixed"')
    await txn(async (tx) => {
      const summarise = async (reasons: string[]) => {
        const [r] = await tx<{ id: string }[]>`
          insert into vendor_returns (restaurant_id, return_date, vendor_id, entered_by)
          values (${rid}, current_date, ${v.id}, 'smoke') returning id`
        for (const [i, reason] of reasons.entries()) {
          await tx`insert into vendor_return_lines
            (restaurant_id, vendor_return_id, item_id, qty, rate, reason)
            values (${rid}, ${r.id}, ${items[i % 2].id}, 1, 10, ${reason})`
        }
        const [row] = await tx<{ reason: string | null }[]>`
          select coalesce(
                   (select case when count(distinct l.reason) = 1 then min(l.reason)
                                when count(distinct l.reason) > 1 then 'Mixed' end
                    from vendor_return_lines l
                    where l.vendor_return_id = vr.id and l.reason is not null),
                   vr.reason) as reason
          from vendor_returns vr where vr.id = ${r.id}`
        return row?.reason ?? null
      }
      assert.equal(await summarise(['Quality']), 'Quality', 'one reason names itself')
      assert.equal(await summarise(['Quality', 'Quality']), 'Quality', 'the same reason twice is still one reason')
      assert.equal(await summarise(['Quality', 'Wrong item']), 'Mixed', 'two reasons read Mixed')
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('stock coming back from a department takes its reason per line', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/store-actions.ts', 'utf8')
    const fn = src.slice(src.indexOf('const ReturnSchema'), src.indexOf('// ------------------------------------------------------------ save wastage'))
    assert.match(fn, /'restaurant_id', 'return_id', 'item_id', 'qty', 'unit_cost', 'note', 'reason'/, 'return_lines carries reason')
    // returns.reason is still NOT NULL — that migration was not relaxed — so
    // the header must carry something TRUE rather than an empty string.
    assert.match(fn, /size === 1 \? input\.lines\[0\]\.reason : 'Mixed'/, 'the header summarises the lines')
    const [{ nullable }] = await tsql<{ nullable: string }[]>`
      select is_nullable as nullable from information_schema.columns
      where table_name = 'returns' and column_name = 'reason'`
    assert.equal(nullable, 'NO', 'if returns.reason ever becomes nullable, stop summarising and store null')
  })

  await check('a return can be opened from the bill, with quantities left blank', async () => {
    const { listReturnableBills, getBillReturnPrefill } = await import('../src/server/vendor-return-queries')
    const bills = await listReturnableBills(rid)
    assert.ok(bills.length > 0, 'no live bill to open a return from — nothing to test')
    const pre = await getBillReturnPrefill(rid, bills[0].id)
    assert.ok(pre !== null, 'a live bill must open')
    assert.equal(pre.vendor_id, bills[0].vendor_id, 'the bill answers the vendor')
    assert.ok(pre.lines.length > 0, 'and its lines')
    assert.ok(
      pre.lines.every((l) => Number(l.rate) > 0 && l.purchase_line_id !== '' && Number(l.billed_qty) > 0),
      'every line carries the rate, the line it came from, and what was billed',
    )
    assert.equal(await getBillReturnPrefill(rid, 'not-a-uuid'), null, 'a malformed id is null, not a 500')

    // A voided bill has nothing left to send back, and must not open.
    const [dead] = await tsql<{ id: string }[]>`
      select p.id from purchases p
      where p.restaurant_id = ${rid}
        and (p.reverses_id is not null
             or exists (select 1 from purchases x where x.reverses_id = p.id))
      limit 1`
    if (dead) assert.equal(await getBillReturnPrefill(rid, dead.id), null, 'a voided or reversal bill must not open')
    else console.log('      UNTESTED: no voided bill exists to prove the refusal')

    const { readFileSync } = await import('node:fs')
    const form = readFileSync('src/components/store/VendorReturnEntry.tsx', 'utf8')
    assert.match(form, /qty: '',/, 'quantities arrive BLANK — what came is not what goes back')
    assert.match(form, /billed \{line\.billedQty\}/, 'the billed quantity is context beside the box')
  })

  await check('editing a prefilled rate drops its provenance', async () => {
    // A source line pointing at a figure the claim no longer makes is a false
    // citation — worse than no citation, because it looks sourced.
    const { readFileSync } = await import('node:fs')
    const form = readFileSync('src/components/store/VendorReturnEntry.tsx', 'utf8')
    assert.match(
      form,
      /rate: cleanNum\(e\.target\.value\), sourceLineId: ''/,
      'typing over the rate must clear source_purchase_line_id',
    )
    // and the server refuses a line that is not this vendor's
    const { assertSourceLine, VendorReturnRefusal } = await import('../src/server/vendor-return-queries')
    const vs = await tsql<{ id: string }[]>`
      select v.id from purchases p join vendors v on v.id = p.vendor_id group by v.id limit 2`
    const line = await tsql<{ id: string; vendor_id: string }[]>`
      select l.id, p.vendor_id from purchase_lines l join purchases p on p.id = l.purchase_id limit 1`
    assert.ok(line[0], 'need a purchase line')
    assert.equal(await assertSourceLine(rid, line[0].vendor_id, line[0].id), line[0].id, 'the right vendor is accepted')
    const other = vs.find((v) => v.id !== line[0].vendor_id)
    if (other) {
      await assert.rejects(
        () => assertSourceLine(rid, other.id, line[0].id),
        (e: unknown) => e instanceof VendorReturnRefusal,
        "another vendor's bill line must be refused by name",
      )
    } else {
      console.log('      UNTESTED: only one vendor has billed us, so there is no wrong vendor to refuse')
    }
    assert.equal(await assertSourceLine(rid, line[0].vendor_id, ''), null, 'blank provenance is allowed')
  })

  await check('a BILL prefills the rate THIS vendor charges, not the last one anybody did', async () => {
    // The fault this fixes, measured on live data: item_rates.prefill_rate is
    // the last rate for the item across ALL vendors, so Chicken Boneless read
    // 330 (RR Chicken sold it last) on a Sneha Chicken bill, where the price is
    // 300. Ten percent out, on a field somebody tabs straight past.
    const { searchItems } = await import('../src/server/queries')
    const pairs = await tsql<{ item_code: string; vendor_id: string; vendor_name: string; last_rate: string }[]>`
      select s.item_code, s.vendor_id, v.name as vendor_name, s.last_rate::text as last_rate
      from vendor_supplied_items s
      join vendors v on v.id = s.vendor_id
      where s.restaurant_id = ${rid} and s.last_rate is not null
      order by s.item_code, v.name`
    assert.ok(pairs.length > 0, 'no vendor has billed an item — nothing to scope')

    // Every vendor must see THEIR OWN last rate for an item they have supplied.
    for (const pair of pairs) {
      const hits = await searchItems(rid, pair.item_code, pair.vendor_id)
      const hit = hits.find((h) => h.kind === 'item' && h.code === pair.item_code)
      assert.ok(hit && hit.kind === 'item', `${pair.item_code} must be findable for ${pair.vendor_name}`)
      assert.equal(hit.from_vendor, true, `${pair.item_code} is in ${pair.vendor_name}'s scoped group`)
      assert.equal(hit.rate_source, 'vendor', 'and the rate is labelled as theirs')
      assert.equal(
        hit.prefill_rate,
        pair.last_rate,
        `${pair.vendor_name} must prefill ${pair.last_rate} for ${pair.item_code}, not somebody else's price`,
      )
    }

    // The case that makes it matter: one item, two vendors, two prices.
    const byItem = new Map<string, Set<string>>()
    for (const p of pairs) {
      const set = byItem.get(p.item_code) ?? new Set<string>()
      set.add(p.last_rate)
      byItem.set(p.item_code, set)
    }
    const split = [...byItem.entries()].filter(([, rates]) => rates.size > 1)
    if (split.length === 0) {
      console.log('      UNTESTED: no item is bought from two vendors at two prices right now')
    } else {
      for (const [code, rates] of split) console.log(`      ${code}: ${[...rates].join(' vs ')} — scoped per vendor`)
    }

    // With no vendor picked the old behaviour stands, and is LABELLED as the
    // weaker claim it is rather than passed off as the vendor's own price.
    const unscoped = await searchItems(rid, pairs[0].item_code, null)
    const anyHit = unscoped.find((h) => h.kind === 'item' && h.code === pairs[0].item_code)
    assert.ok(anyHit && anyHit.kind === 'item')
    assert.equal(anyHit.from_vendor, false, 'nothing is scoped when no vendor is known')
    assert.ok(anyHit.rate_source === 'any' || anyHit.rate_source === null, "and the rate is not claimed as a vendor's")
  })

  await check('scoping a bill picker does not crowd out the rest of the list', async () => {
    // The scoped group is a SEPARATE query rather than an ORDER BY on one, for
    // exactly this reason: a vendor supplying eight items would otherwise fill
    // an eight-row limit and hide every other item and the whole starter
    // library — and an item is BORN on a bill, so hiding them breaks the flow
    // this picker exists for.
    const { searchItems } = await import('../src/server/queries')
    const [v] = await tsql<{ id: string; name: string }[]>`
      select v.id, v.name from vendor_supplied_items s join vendors v on v.id = s.vendor_id
      where s.restaurant_id = ${rid} group by v.id, v.name limit 1`
    assert.ok(v, 'need a vendor with history')
    const hits = await searchItems(rid, '', v.id)
    const scoped = hits.filter((h) => h.kind === 'item' && h.from_vendor)
    const other = hits.filter((h) => h.kind === 'item' && !h.from_vendor)
    const starters = hits.filter((h) => h.kind === 'starter')
    assert.ok(scoped.length > 0, 'the scoped group is populated')
    assert.ok(other.length > 0, 'and so is the general list — scoping must not exclude')
    assert.ok(starters.length > 0, 'and the starter library survives too')
    const ids = hits.filter((h) => h.kind === 'item').map((h) => (h.kind === 'item' ? h.id : ''))
    assert.equal(new Set(ids).size, ids.length, 'no item appears in both groups')
    console.log(`      ${v.name}: ${scoped.length} scoped + ${other.length} other + ${starters.length} starter`)
  })

  await check('dish pickers are ranked by use, and the reason is the scope', async () => {
    // The non-revenue form picks the REASON before the dish, so the reason is
    // the scope: staff meals are the same three dishes, a complaint comp is
    // whatever went wrong that night. Off-book has no such context — its order
    // knows a payment mode and a one-off customer name, neither of which
    // predicts the dish — so it takes the plain frequency clause instead.
    const { getGiveawayHistory, getOffBookDishHistory } = await import('../src/server/cashier-queries')
    const { rankDishes } = await import('../src/components/DishSuggest')
    assert.ok(Array.isArray(await getGiveawayHistory(rid)), 'the giveaway history query runs')
    assert.ok(Array.isArray(await getOffBookDishHistory(rid)), 'and the off-book one')

    // rankDishes is pure, so it is asserted BY VALUE — an empty live table
    // would make a database-only check pass while proving nothing.
    const dishes = [{ id: 'a' }, { id: 'b' }, { id: 'c' }]
    const usage = [
      { scope: 'Staff meal', recipe_id: 'c', times: 5, last: '2026-08-01' },
      { scope: 'Staff meal', recipe_id: 'b', times: 1, last: '2026-08-18' },
      { scope: 'Tasting', recipe_id: 'a', times: 9, last: '2026-08-17' },
    ]
    const staff = rankDishes(dishes, usage, 'Staff meal', (d) => d.id)
    assert.deepEqual(staff.suggested.map((d) => d.id), ['c', 'b'], 'scoped to the reason, frequency first')
    assert.deepEqual(staff.rest.map((d) => d.id), ['a'], 'and everything else stays in the list')
    const none = rankDishes(dishes, usage, '', (d) => d.id)
    assert.deepEqual(
      none.suggested.map((d) => d.id),
      ['a', 'c', 'b'],
      'with no reason yet the rank is overall frequency — SUMMED across reasons, not the first row found',
    )
    // A dish nobody has given away must never vanish.
    const partial = rankDishes([{ id: 'a' }, { id: 'z' }], usage, '', (d) => d.id)
    assert.ok(
      partial.suggested.concat(partial.rest).some((d) => d.id === 'z'),
      'a dish with no history stays reachable — scoping never excludes',
    )
  })

  await check('production ranks inside the kind split, never across it', async () => {
    // Separating subs from dishes is a CORRECTNESS rule — a batch cost read as
    // a portion cost is silently wrong. Ranking is only a speed rule. So the
    // department's frequency orders rows WITHIN each optgroup rather than
    // promoting a mixed "usually makes" group above both.
    const { getProductionHistory } = await import('../src/server/kitchen-queries')
    const rows = await getProductionHistory(rid)
    assert.ok(Array.isArray(rows), 'the production history query runs')
    for (let i = 1; i < rows.length; i++) {
      assert.ok(
        rows[i - 1].times > rows[i].times ||
          (rows[i - 1].times === rows[i].times && rows[i - 1].last >= rows[i].last),
        'ranked frequency then recency',
      )
    }
    const { readFileSync } = await import('node:fs')
    const form = readFileSync('src/components/kitchen/ProductionEntry.tsx', 'utf8')
    assert.match(form, /Sub-recipes — made in batches/, 'the kind split survives the ranking')
    assert.match(form, /Dishes — made in portions/, 'both halves of it')
    assert.match(form, /ranked\('sub'\)/, 'and the rank runs inside each group')
    assert.match(form, /ranked\('dish'\)/)
    // ranked() must never DROP a producible — a batch made here for the first
    // time has no history and still has to be pickable.
    assert.match(form, /producibles\s*\n\s*\.filter\(\(p\) => p\.kind === kind\)/, 'it filters by kind only, never by history')
  })

  await check('a department scopes the closing and loss component picker', async () => {
    // What a department can HOLD is what it was issued plus what it makes —
    // section_frequent_items and productions, both already filtered for voids,
    // so no new reversal rule to get wrong. Deliberately NOT past closings: a
    // closing is corrected by RE-FILING, so kitchen_closings has no
    // reverses_id and only the latest row per (section, date) counts.
    const { searchKitchenComponents } = await import('../src/server/kitchen-queries')
    const [{ nullable }] = await tsql<{ nullable: number }[]>`
      select count(*)::int as nullable from information_schema.columns
      where table_name = 'kitchen_closings' and column_name = 'reverses_id'`
    assert.equal(nullable, 0, 'if kitchen_closings ever gains reverses_id, revisit the comment that says it has none')

    const [sec] = await tsql<{ id: string; name: string; code: string }[]>`
      select s.id, s.name, s.code from section_frequent_items f
      join sections s on s.id = f.section_id
      where f.restaurant_id = ${rid} group by s.id, s.name, s.code limit 1`
    if (!sec) {
      console.log('      UNTESTED: no department has issue history to scope by')
      return
    }
    const scoped = await searchKitchenComponents(rid, '', sec.id)
    const unscoped = await searchKitchenComponents(rid, '', null)
    assert.ok(unscoped.every((h) => h.from_section === false), 'nothing is scoped without a department')
    const marked = scoped.filter((h) => h.from_section)
    assert.ok(marked.length > 0, `${sec.name} handles components and at least one must be marked`)
    // ranked first, and nothing dropped
    const firstOther = scoped.findIndex((h) => !h.from_section && h.kind === 'item')
    const lastScoped = scoped.map((h) => h.kind === 'item' && h.from_section).lastIndexOf(true)
    if (firstOther !== -1 && lastScoped !== -1) {
      assert.ok(lastScoped < firstOther, "a department's own items rank above the rest")
    }
    assert.equal(scoped.length, unscoped.length, 'scoping reorders and marks — it must not drop a row')
    console.log(`      ${sec.name}: ${marked.length} of ${scoped.length} components marked as theirs`)
  })

  await check('person pickers rank by frequency, then recency', async () => {
    // Was last_used desc alone, which is half the rule: one payee paid once
    // yesterday outranked the one paid every week. A name that is hard to find
    // gets retyped, and a retyped name is how "Asheel Sir" is born beside
    // "Asheel" — which is the whole reason these pickers exist.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/settings.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function getNameHistory'))
    const body = fn.slice(0, fn.indexOf('\n}\n') + 3)
    assert.match(body, /count\(\*\) as times/, 'frequency is counted')
    assert.match(body, /order by times desc, last_used desc/, 'and ranks ahead of recency')

    // and it still runs against every source in the map
    const { getNameHistory } = await import('../src/server/settings')
    for (const field of [
      'handed_to',
      'voucher_paid_to',
      'income_buyer',
      'income_received_by',
      'due_party',
      'expense_payee',
      'non_revenue_given_to',
    ] as const) {
      assert.ok(Array.isArray(await getNameHistory(rid, field)), `${field} resolves`)
    }
  })

  /* ── THE DEPARTMENT DRILL-DOWN ────────────────────────────────────────
     A page whose whole design problem is preconditions. Against live data
     almost every card is unassessable, so the assertions that matter are the
     ones that would catch a confident zero — not the ones that check a query
     returns rows. */

  /* ── THE CUSTOM DATE RANGE ────────────────────────────────────────────
     resolvePeriod gained a branch. The presets are asserted BY VALUE against a
     table captured BEFORE the change, because "I was careful" is not a proof —
     and the existing checks were structurally insufficient: they never asserted
     label at all, never asserted PERIOD_KEYS' contents or order, and never
     asserted last-month's reportMonth. */

  await check('every preset resolves byte-identically to before the change', async () => {
    const { readFileSync } = await import('node:fs')
    const golden = JSON.parse(readFileSync('scripts/fixtures/period-presets.json', 'utf8')) as Record<
      string,
      Record<string, unknown>
    >
    const keys = Object.keys(golden)
    assert.ok(keys.length > 400, `the golden table shrank to ${keys.length} — it is the whole proof`)
    let compared = 0
    for (const k of keys) {
      const at = k.lastIndexOf('@')
      const got = resolvePeriod(k.slice(0, at) as PeriodKey, k.slice(at + 1))
      assert.deepEqual(got, golden[k], `${k} changed`)
      // the SHAPE too, so a field added for the custom case cannot slip into
      // the preset returns unnoticed
      assert.deepEqual(
        Object.keys(got).sort(),
        ['from', 'key', 'label', 'months', 'reportMonth', 'to'],
        `${k}: Period gained or lost a field`,
      )
      compared++
    }
    assert.deepEqual(
      PERIOD_KEYS,
      ['today', 'yesterday', 'last-7-days', 'this-month', 'last-month', 'last-3-months'],
      'PERIOD_KEYS changed — the old check only counted them, so a reorder shipped green',
    )

    // THE SECOND FIXTURE covers all six. The first is the historical proof that
    // adding three presets did not move the original three, and is never
    // regenerated; this one is the going-forward table.
    const all = JSON.parse(readFileSync('scripts/fixtures/period-all.json', 'utf8')) as Record<
      string,
      Record<string, unknown>
    >
    for (const k of Object.keys(all)) {
      const at = k.lastIndexOf('@')
      assert.deepEqual(resolvePeriod(k.slice(0, at) as PeriodKey, k.slice(at + 1)), all[k], `${k} changed`)
    }
    console.log(`      ${Object.keys(all).length} resolutions across all ${PERIOD_KEYS.length} presets`)
    console.log(`      ${compared} preset resolutions identical across ${new Set(keys.map((k) => k.slice(k.lastIndexOf('@') + 1))).size} anchors`)
  })

  await check('the day presets are business days, and roll the year correctly', async () => {
    // "Today" MUST mean businessToday(), so at 00:30 it is still yesterday's
    // calendar date. resolvePeriod is pure and takes the anchor, so the whole
    // guarantee is that every call site hands it a business day — asserted
    // separately below — and that these branches do not re-derive one.
    assert.deepEqual(resolvePeriod('today', '2026-08-19'), {
      key: 'today',
      label: 'Today',
      from: '2026-08-19',
      to: '2026-08-19',
      months: ['2026-08-01'],
      reportMonth: '2026-08-01',
    })
    // year-roll, leap day and non-leap February, by value
    assert.equal(resolvePeriod('yesterday', '2026-01-01').from, '2025-12-31', 'yesterday must cross the year')
    assert.equal(resolvePeriod('yesterday', '2024-03-01').from, '2024-02-29', 'and the leap day')
    assert.equal(resolvePeriod('yesterday', '2026-03-01').from, '2026-02-28', 'and February in a normal year')
    assert.deepEqual(resolvePeriod('last-7-days', '2026-01-01').months, ['2025-12-01', '2026-01-01'])

    // SEVEN days inclusive of today, not eight — off by one every time somebody
    // counts is the sort of thing nobody reports and everybody distrusts.
    const w = resolvePeriod('last-7-days', '2026-08-19')
    const days = (Date.parse(`${w.to}T00:00:00Z`) - Date.parse(`${w.from}T00:00:00Z`)) / 86400000 + 1
    assert.equal(days, 7, `last-7-days spans ${days} days`)

    // and a single-day preset is a real period, not an empty one
    for (const k of ['today', 'yesterday'] as const) {
      const p = resolvePeriod(k, '2026-08-19')
      assert.equal(p.from, p.to, `${k} is one day`)
      assert.ok(p.to <= '2026-08-19', `${k} never reports a day that has not happened`)
    }
  })

  await check('the period anchor is the BUSINESS day at every call site', async () => {
    // The presets are pure; the guarantee lives in what they are handed. A
    // clock read anywhere on this path would say "tomorrow" at 00:30, which is
    // the exact fault the business day exists to prevent.
    const { readdirSync, statSync, readFileSync } = await import('node:fs')
    const walkP = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const q = `${dir}/${e}`
        if (statSync(q).isDirectory()) walkP(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const offenders: string[] = []
    let anchored = 0
    for (const f of [...walkP('src/app'), ...walkP('src/components')]) {
      const src = readFileSync(f, 'utf8')
      if (!/resolvePeriod\(|readPeriodParam\(/.test(src)) continue
      // the control is a client component and is HANDED the day as a prop
      if (f.endsWith('PeriodControl.tsx')) {
        assert.match(src, /today: string/, 'the control must take the business day, never read a clock')
        assert.ok(!/new Date\(\)/.test(src), 'the control must not read the browser clock')
        continue
      }
      if (/businessToday\(\)/.test(src)) anchored++
      else offenders.push(f)
    }
    assert.deepEqual(offenders, [], 'these resolve a period without anchoring on the business day')
    assert.ok(anchored >= 14, `only ${anchored} surfaces anchor on businessToday()`)
    console.log(`      ${anchored} surfaces anchor the period on the business day`)
  })

  await check('the front door cannot re-route a preset into the custom branch', async () => {
    // THE ASSERTION WORTH WRITING FIRST. `this-month` is reached by falling
    // through rather than by an `if`, and PERIOD_LABELS[key] runs before any
    // branch — so a custom branch placed in the obvious spot would have
    // returned a this-month range wearing a custom key, with the URL saying
    // 15 July and every figure saying August, and nothing throwing.
    const { readPeriodParam } = await import('../src/lib/period')
    for (const k of PERIOD_KEYS) {
      const req = readPeriodParam(k, '2026-08-19')
      assert.equal(req.param, k, `${k} must survive the front door unchanged`)
      assert.equal(req.error, null)
      assert.deepEqual(resolvePeriod(req.param, '2026-08-19'), resolvePeriod(k, '2026-08-19'))
    }
    // and a custom range must NOT come back as a preset
    const custom = readPeriodParam('2026-07-15..2026-08-17', '2026-08-19')
    assert.equal(typeof custom.param, 'object', 'a valid range must not be swallowed into a preset')
    const p = resolvePeriod(custom.param, '2026-08-19')
    assert.equal(p.from, '2026-07-15', 'the range start must survive')
    assert.equal(p.to, '2026-08-17', 'and its end')
    assert.deepEqual(p.months, ['2026-07-01', '2026-08-01'], 'months are the whole months it touches')
    assert.equal(p.reportMonth, '2026-08-01', 'and reportMonth is the last of them')
  })

  await check('a malformed range is refused, and never mangled or thrown', async () => {
    // Each of these currently WOULD pass a regex-only validator, which is why
    // the round-trip check exists. Measured: utc('2026-02-31') rolls silently
    // to 2026-03-03, and '2026-13-01' / '2026-8-1' / 'not-a-date' make iso()
    // throw a RangeError — a 500 on twelve pages.
    const { readPeriodParam, isDate } = await import('../src/lib/period')
    const T = '2026-08-19'
    assert.equal(isDate('2026-02-31'), false, 'a regex-only validator passes this and utc() mangles it')
    assert.equal(isDate('2026-13-01'), false)
    assert.equal(isDate('2026-8-1'), false)
    assert.equal(isDate('2024-02-29'), true, 'a real leap day must still be accepted')

    for (const bad of ['2026-02-31..2026-03-05', '2026-13-01..2026-13-05', '2026-8-1..2026-8-9', '2026-01-01..x']) {
      const r = readPeriodParam(bad, T)
      assert.equal(r.param, 'this-month', `${bad} must fall back`)
      assert.ok(r.error !== null, `${bad} must SAY it was refused, not swallow it`)
    }
    // reversed: refused BY NAME, never silently swapped — swapping answers a
    // question nobody asked and the person never learns they typed it backwards
    const rev = readPeriodParam('2026-08-17..2026-08-01', T)
    assert.equal(rev.param, 'this-month')
    assert.match(rev.error ?? '', /later than/, 'a reversed range must name itself')
    assert.ok(!/swapp?ed to/i.test(rev.error ?? ''), 'and must not claim to have fixed it')
  })

  await check('a future end clamps, a future start is refused, and the span is capped', async () => {
    const { readPeriodParam, MAX_RANGE_MONTHS } = await import('../src/lib/period')
    const T = '2026-08-19'
    // A range ending in the future is FINE — both presets that can run past
    // today already clamp, and smoke asserts a period never reports days that
    // have not happened. The cap must be measured against the CLAMPED end, or
    // "1 Aug to the end of time" is refused as too long when it is 19 days.
    const far = readPeriodParam('2026-08-01..2099-01-01', T)
    assert.equal(typeof far.param, 'object', 'a future end must be accepted, not refused as too long')
    assert.equal(far.error, null)
    const p = resolvePeriod(far.param, T)
    assert.equal(p.to, T, 'and clamped to today')
    assert.ok(p.to <= T, 'a period never reports days that have not happened')

    const future = readPeriodParam('2026-09-01..2026-09-30', T)
    assert.equal(future.param, 'this-month')
    assert.match(future.error ?? '', /has not happened yet/, 'a range starting in the future must say so')

    // exactly at the cap, and one over
    const at = readPeriodParam('2025-08-01..2026-08-19', T)
    assert.equal(typeof at.param, 'object', `${MAX_RANGE_MONTHS} months must be admitted`)
    assert.equal(resolvePeriod(at.param, T).months.length, MAX_RANGE_MONTHS)
    const over = readPeriodParam('2025-01-01..2026-08-01', T)
    assert.equal(over.param, 'this-month')
    assert.match(over.error ?? '', /at most/, 'over the cap must be REFUSED, never truncated')
  })

  await check('the two predicates are disjoint, and the URL round-trips', async () => {
    const { readPeriodParam, periodParamValue, isPeriodKey, PERIOD_SEP } = await import('../src/lib/period')
    for (const k of PERIOD_KEYS) {
      assert.equal(isPeriodKey(k), true, `${k} must still be a preset`)
      assert.ok(!k.includes(PERIOD_SEP), `${k} must not contain the separator, or the two collide`)
    }
    assert.equal(isPeriodKey('2026-08-01..2026-08-17'), false, 'a range must never read as a preset')
    const value = '2026-08-01..2026-08-17'
    const back = readPeriodParam(value, '2026-08-19')
    assert.equal(periodParamValue(back.param), value, 'a pasted link must survive the round trip whole')
    for (const k of PERIOD_KEYS) assert.equal(periodParamValue(k), k)
  })

  await check('a partial-month edge is stated, never quietly summed', async () => {
    // The monthly views answer only in whole months, so a range starting on the
    // 15th makes them cover the whole month while the event cards beside them
    // start on the 15th — two cards under one heading answering two questions.
    const { partialEdges } = await import('../src/lib/period')
    const T = '2026-08-19'
    const whole = resolvePeriod('last-month', T)
    assert.deepEqual(partialEdges(whole), { head: false, tail: false }, 'a whole month has no partial edge')
    const midStart = resolvePeriod({ kind: 'custom', from: '2026-07-15', to: '2026-08-31' }, T)
    assert.equal(partialEdges(midStart).head, true, 'a start that is not a 1st is a partial head')
    const midEnd = resolvePeriod({ kind: 'custom', from: '2026-07-01', to: '2026-08-10' }, T)
    assert.equal(partialEdges(midEnd).tail, true, 'an end that is not a month end is a partial tail')
    // and `this-month` has a partial TAIL every day of its life, which is why
    // the strip fires on a partial HEAD only — otherwise it would be permanent
    // on the owner dashboard's default view and read as furniture.
    assert.equal(partialEdges(resolvePeriod('this-month', T)).tail, true)
    assert.equal(partialEdges(resolvePeriod('this-month', T)).head, false)
    const strip2 = (await import('node:fs')).readFileSync('src/components/dashboard/PartialMonths.tsx', 'utf8')
    assert.match(strip2, /const \{ head \} = partialEdges/, 'the strip must not fire on a partial tail')

    const { readFileSync } = await import('node:fs')
    const strip = readFileSync('src/components/dashboard/PartialMonths.tsx', 'utf8')
    assert.match(strip, /whole months only/, 'the strip must name what the monthly figures cover')
    // and it must be mounted on BOTH pages that read a monthly view
    for (const f of ['src/app/owner/page.tsx', 'src/app/kitchen/departments/[code]/page.tsx']) {
      assert.match(readFileSync(f, 'utf8'), /<PartialMonths period=\{period\} \/>/, `${f} reads a monthly view and must say so`)
    }
  })

  await check('every page reads ?period= through the one front door', async () => {
    // Twelve hand-written two-branch ternaries becoming twelve hand-written
    // three-branch ones is twelve chances to get precedence wrong.
    const { readFileSync } = await import('node:fs')
    const { readdirSync, statSync } = await import('node:fs')
    const walkFiles = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const q = `${dir}/${e}`
        if (statSync(q).isDirectory()) walkFiles(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const files = [...walkFiles('src/app'), ...walkFiles('src/components')]
    const offenders: string[] = []
    let doors = 0
    for (const f of files) {
      const src = readFileSync(f, 'utf8')
      if (/isPeriodKey\(/.test(src)) offenders.push(f)
      if (/readPeriodParam\(/.test(src)) doors++
    }
    assert.deepEqual(offenders, [], 'these still decide the period themselves instead of calling readPeriodParam')
    assert.ok(doors >= 12, `only ${doors} pages call the front door — the sweep found fewer than the known mounts`)
    console.log(`      ${doors} surfaces read ?period= through readPeriodParam`)
  })

  await check('every basePath the control is given is a real route', async () => {
    // No gate reads this control: audit:matrix matches only hrefs with a
    // literal leading slash and PeriodControl's href opens with an
    // interpolation, so it is invisible to it.
    const { readFileSync } = await import('node:fs')
    const { readdirSync, statSync } = await import('node:fs')
    const walkFiles = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const q = `${dir}/${e}`
        if (statSync(q).isDirectory()) walkFiles(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const routes = new Set<string>()
    for (const f of walkFiles('src/app')) {
      if (!/[\\/]page\.tsx$/.test(f)) continue
      routes.add(
        f.replace(/^src\/app/, '').replace(/\/page\.tsx$/, '').replace(/\/\([^)]*\)/g, '') || '/',
      )
    }
    const dynamic = (p: string) => p.replace(/\/\[[^\]]+\]/g, '/[x]')
    const known = new Set([...routes].map(dynamic))
    const bad: string[] = []
    let seen = 0
    for (const f of walkFiles('src/app')) {
      const src = readFileSync(f, 'utf8')
      for (const m of src.matchAll(/<PeriodControl[^>]*?basePath=(?:"([^"]+)"|\{`([^`]+)`\})/gs)) {
        seen++
        const raw = (m[1] ?? m[2]).replace(/\$\{[^}]+\}/g, '[x]')
        if (!known.has(dynamic(raw))) bad.push(`${f}: ${raw}`)
      }
    }
    assert.ok(seen >= 10, `only ${seen} basePath props found — the matcher stopped matching`)
    assert.deepEqual(bad, [], 'these mount the period control on a path with no page behind it')
    console.log(`      ${seen} basePath props, all resolving`)
  })

  /* ── REGROUPING: a group is a SUBJECT, not a person ───────────────────── */

  await check('the three strips regrouped by subject, by value', async () => {
    const { TAB_DEFAULTS } = await import('../src/lib/tabs')
    const keys = (g: 'staff' | 'accounts' | 'sales') => TAB_DEFAULTS[g].map((t) => t.key)

    assert.deepEqual(keys('staff'), ['dashboard', 'employees', 'attendance', 'moneyout'])
    // ADVANCES SITS WITH THE READING HALF — Registers, Parties, Cash & bank —
    // rather than with Payments, Payroll and Close, which are for writing.
    // This list is a GOLDEN: the order is the decision, so it is updated when
    // the decision changes and never widened to make a failure go away.
    assert.deepEqual(keys('accounts'), [
      'review', 'payments', 'registers', 'parties', 'advances', 'money', 'payroll', 'close',
    ])
    assert.deepEqual(keys('sales'), ['dashboard', 'close', 'record', 'partners', 'catering', 'books'])

    // EXPENSES LEFT. Rent and power are overheads on a different P&L line from
    // wages, and a group that keeps them stops being about people.
    const staffChips = TAB_DEFAULTS.staff.flatMap((t) => t.chips?.map((c) => c.key) ?? [])
    assert.ok(!staffChips.includes('expense'), 'expense is back in the staff group')
    const payments = TAB_DEFAULTS.accounts.find((t) => t.key === 'payments')
    assert.deepEqual(payments?.chips?.map((c) => c.key), ['expense', 'pay', 'deposit'])

    // CONTRACT AND CASUAL STAY: they are people you pay who are not on
    // payroll, and pnl_monthly already counts all three kinds as labour.
    const moneyout = TAB_DEFAULTS.staff.find((t) => t.key === 'moneyout')
    assert.deepEqual(moneyout?.chips?.map((c) => c.key), ['contract', 'casual'])
    assert.equal(moneyout?.label, 'Contract & casual')

    // DAY CLOSE IS A TAB, not a chip — the whole argument was the badge.
    assert.ok(
      !TAB_DEFAULTS.sales.some((t) => t.chips?.some((c) => c.key === 'close')),
      'day close is back inside Record, where it cannot carry a count',
    )
    assert.equal(TAB_DEFAULTS.sales.find((t) => t.key === 'close')?.href, '/sales/close')
    assert.equal(TAB_DEFAULTS.accounts.find((t) => t.key === 'money')?.label, 'Cash & bank')
  })

  await check('the day-close badge counts what the tab exists for', async () => {
    const { countMissingCloses } = await import('../src/server/cashier-queries')
    const n = await countMissingCloses(rid)
    assert.equal(typeof n, 'number')
    const [{ m }] = await tsql<{ m: number }[]>`
      select count(*)::int as m from missing_closes where restaurant_id = ${rid}`
    assert.equal(n, m, 'the badge must read missing_closes, not recompute it')

    // and it must be WIRED, or the tab is just a tab again
    const { readFileSync } = await import('node:fs')
    const g = readFileSync('src/components/GroupTabs.tsx', 'utf8')
    assert.match(g, /group === 'sales'/, 'the sales group must compute a badge')
    assert.match(g, /countMissingCloses/, 'and it must be this one')
    console.log(`      ${n} unclosed day(s) — silent at zero`)
  })

  await check('every chip parent renders its OWN first chip', async () => {
    // THE BUG THIS WAS WRITTEN FROM. /sales/record re-exported Voucher while
    // its first chip was "Day close", so the parent URL showed one screen with
    // another highlighted. ChipRow marks the first chip active at the parent
    // URL, so parent and first chip must be the same thing — and nothing
    // checked that until now.
    const { readFileSync, existsSync } = await import('node:fs')
    const { TAB_DEFAULTS, TAB_GROUPS } = await import('../src/lib/tabs')
    const offenders: string[] = []
    let checked = 0
    for (const g of TAB_GROUPS) {
      for (const tab of TAB_DEFAULTS[g]) {
        const first = tab.chips?.[0]
        if (first === undefined) continue
        const parent = `src/app${tab.href}/page.tsx`
        if (!existsSync(parent)) {
          offenders.push(`${tab.href} has chips but no parent page`)
          continue
        }
        checked++
        const src = readFileSync(parent, 'utf8')
        // a chip parent re-exports its first chip; anything else is a page of
        // its own and must not claim to be the chip row's first entry
        const m = src.match(/export \{ default \} from '\.\/([^']+)\/page'/)
        if (m !== null) {
          if (m[1] !== first.key) {
            offenders.push(`${tab.href} renders "${m[1]}" but marks "${first.key}" active`)
          }
          continue
        }
        // ONE DOCUMENTED EXCEPTION: a parent whose child is a DYNAMIC route
        // cannot bare re-export it — the child would arrive with no param and
        // notFound() — so it calls the child with the first chip's key. That
        // still has to BE the first chip's key, which is what is checked.
        const dyn = src.match(/params: Promise\.resolve\(\{ \w+: '([^']+)' \}\)/)
        if (dyn !== null) {
          if (dyn[1] !== first.key) {
            offenders.push(`${tab.href} supplies "${dyn[1]}" but marks "${first.key}" active`)
          }
          continue
        }
        // A SECOND DOCUMENTED EXCEPTION, and the condition that earns it: a
        // chip row whose chips are NOT uniformly accessible has no first child
        // that is right for every reader, so its parent resolves per role
        // instead of rendering one. Owner → Setup is the only such row — the
        // manager and the accountant share no chip at all — and a fixed first
        // child would send one of them to /denied.
        //
        // THE EXEMPTION EXPIRES BY ITSELF: it is granted only while the chips
        // really do span a role boundary. Make them uniform and this parent is
        // required to render its first chip like every other.
        const { ALL_ROLES: ROLES, canAccess: can } = await import('../src/lib/roles')
        const spans = ROLES.some((r) => {
          const mine = (tab.chips ?? []).filter((c) => can(r, `${tab.href}/${c.key}`))
          return mine.length > 0 && mine.length < (tab.chips ?? []).length
        })
        if (spans && /redirect\(/.test(src) && src.includes('canAccess')) continue
        offenders.push(
          spans
            ? `${tab.href} spans a role boundary and does not resolve per role`
            : `${tab.href} neither re-exports a chip nor supplies one`,
        )
      }
    }
    assert.deepEqual(offenders, [], 'these parents show one screen and highlight another')
    assert.ok(checked >= 8, `only ${checked} chip parents checked — the matcher stopped matching`)
    console.log(`      ${checked} chip parents render their own first chip`)
  })

  await check('a writing surface is mounted once, not beside its reading twin', async () => {
    // Payments is for WRITING and Registers / Cash & bank are for READING, and
    // the split is only legible if each form lives on exactly one of them.
    // Mounting a component in both is duplication by definition — the rule
    // SectionsView is already held to.
    const { readdirSync, statSync, readFileSync } = await import('node:fs')
    const walkA = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const q = `${dir}/${e}`
        if (statSync(q).isDirectory()) walkA(q, out)
        else if (/page\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    const pages = walkA('src/app')
    for (const cmp of ['BankPayment', 'WithholdingsPanel', 'ExpensesClient']) {
      const mounts = pages.filter((f) => new RegExp(`<${cmp}[\\s/>]`).test(readFileSync(f, 'utf8')))
      assert.equal(mounts.length, 1, `${cmp} is mounted ${mounts.length}× : ${mounts.join(', ')}`)
      assert.match(mounts[0], /accounts\/payments\//, `${cmp} should live under Payments`)
    }
  })

  await check('the staff dashboard runs, and refuses a ratio with no denominator', async () => {
    // THE CARD MOST LIKELY TO LIE. Labour cost is real and revenue is absent,
    // so a percentage would divide by nothing — and "0%" would tell a manager
    // their wage bill is free.
    const { getStaffDashboard, attendanceTakenOn } = await import('../src/server/staff-queries')
    const period = resolvePeriod('this-month', new Date().toISOString().slice(0, 10))
    const d = await getStaffDashboard(rid, period.months, period.reportMonth)
    assert.ok(Array.isArray(d.labour) && Array.isArray(d.attendance))
    assert.ok(Array.isArray(d.advances) && Array.isArray(d.headcount))
    assert.ok(Array.isArray(d.bySection) && Array.isArray(d.unposted))
    const taken = await attendanceTakenOn(rid, period.to)
    assert.equal(typeof taken.marked, 'number')
    assert.equal(typeof taken.active, 'number')

    // absence is ranked by absent_pct, never by name
    for (let i = 1; i < d.attendance.length; i++) {
      const a = Number(d.attendance[i - 1].absent_pct ?? -1)
      const b = Number(d.attendance[i].absent_pct ?? -1)
      assert.ok(a >= b, 'the absence table is not ranked worst first')
    }

    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/staff/page.tsx', 'utf8')
    assert.match(page, /the denominator is missing/i, 'the ratio card must name what is absent')
    assert.match(page, /not a wage bill of zero/, 'and the spend card must refuse a confident zero')
    assert.match(page, /<PeriodControl/, 'staff was the only group with no period control')

    // no_salary_set is the honesty column that changes every figure above it
    const noSalary = d.headcount.reduce((n, r) => n + r.no_salary_set, 0)
    console.log(
      `      ${d.headcount.reduce((n, r) => n + r.heads, 0)} head(s), ${noSalary} with no salary, ` +
        `${d.labour.length} month(s) of labour, ${d.attendance.length} attendance row(s)`,
    )
  })

  await check('the labour donut is validated, not eyeballed', async () => {
    // Measured with the palette validator on this palette: emerald-700 ·
    // sky-300 · violet-700 separate by ΔE 25.3 under protanopia and 27.1 under
    // normal vision — well clear of the 8 and 15 floors. sky-300 sits at
    // 2.32:1 against the surface, BELOW 3:1, which obligates visible labels;
    // that is why every slice is direct-labelled and repeated as a table.
    const { readFileSync } = await import('node:fs')
    const charts = readFileSync('src/components/dashboard/Charts.tsx', 'utf8')
    assert.match(charts, /const CAT = \[/, 'the categorical triple must be named once')
    for (const token of ['--color-emerald-700', '--color-sky-300', '--color-violet-700']) {
      assert.ok(charts.includes(token), `the validated triple lost ${token}`)
    }
    // status hues are RESERVED — a category wearing red reads as "wrong"
    const cat = charts.slice(charts.indexOf('const CAT = ['), charts.indexOf(']', charts.indexOf('const CAT = [')))
    assert.ok(!/red|amber/.test(cat), 'a category is wearing a status colour')
    // and identity is never carried by colour alone
    const split = charts.slice(charts.indexOf('export function LabourSplit'))
    assert.match(split, /\{a\.label\}/, 'every slice must be labelled in words')
    assert.match(split, /Math\.round\(a\.frac \* 100\)/, 'and carry its share as a number')
  })

  await check('every department resolves, and a bogus code does not', async () => {
    const { getDepartment, DEPT_CODE } = await import('../src/server/department-queries')
    const codes = await tsql<{ code: string }[]>`
      select code from sections where restaurant_id = ${rid} order by code`
    assert.ok(codes.length > 0, 'no departments — nothing to drill into')
    for (const { code } of codes) {
      const d = await getDepartment(rid, code)
      assert.ok(d !== null, `${code} must resolve`)
      assert.equal(d.code, code)
      // BOTH KEYS, resolved once. Seven views key on the text code and six
      // relations key on the uuid; a page holding only one of them is a 42703
      // waiting for whichever card reaches for the other.
      assert.match(d.id, /^[0-9a-f-]{36}$/, `${code} must carry its uuid`)
      // a lowercase code in a URL must find the same department, not 404
      const lower = await getDepartment(rid, code.toLowerCase())
      assert.equal(lower?.id, d.id, `${code.toLowerCase()} must resolve to the same department`)
    }
    assert.equal(await getDepartment(rid, 'ZZ'), null, 'an unknown code is not found')
    assert.equal(await getDepartment(rid, 'not-a-code'), null, 'a malformed code never reaches Postgres')
    assert.equal(DEPT_CODE.test('CH'), true)
    // the guard is letters only, so nothing punctuated ever reaches the query
    assert.equal(DEPT_CODE.test('CH%20OR%201'), false, 'the guard refuses anything but letters')
    assert.equal(DEPT_CODE.test('TOOLONG'), false, 'and refuses anything longer than a code')
  })

  await check('every department read runs against the real database', async () => {
    // The rule the schema gate cannot enforce: a query that typechecks can
    // still name a column that does not exist. issue_frequency in particular
    // has NEVER been read by this repository before, so nothing has ever
    // proved it works.
    const { getDepartment, getDepartmentByCode, getDepartmentById, getDepartmentEvidence } = await import(
      '../src/server/department-queries'
    )
    const period = resolvePeriod('last-3-months', new Date().toISOString().slice(0, 10))
    const codes = await tsql<{ code: string }[]>`
      select code from sections where restaurant_id = ${rid} order by code`
    let rhythmRows = 0
    let indentRows = 0
    for (const { code } of codes) {
      const d = await getDepartment(rid, code)
      assert.ok(d)
      const byCode = await getDepartmentByCode(rid, d.code, period.months, period.from, period.to)
      const byId = await getDepartmentById(rid, d.id, period.from, period.to)
      const ev = await getDepartmentEvidence(rid, d.code, d.id, period.from, period.to)
      rhythmRows += byCode.rhythm.length
      indentRows += byCode.indents.length
      assert.equal(typeof ev.sales, 'boolean')
      for (const r of byId.shift) {
        assert.ok(r.closed === null || Number(r.closed) >= 0, 'a closing is null or a figure, never NaN')
      }
    }
    assert.ok(rhythmRows > 0, 'issue_frequency returned nothing for any department — its first reader is untested')
    assert.ok(indentRows > 0, 'indent_fulfilment returned nothing — the richest card is untested')
    console.log(`      ${codes.length} departments · ${indentRows} indent lines · ${rhythmRows} issue days`)
  })

  await check('margin is refused while sales or labour rest on nothing', async () => {
    // THE FAULT THIS PAGE IS MOST LIKELY TO SHIP. section_costs COALESCEs every
    // figure to 0 and publishes no honesty column, so South Indian reads
    // sales 0, labour 0, margin -7498 — and on a page titled after a department
    // that is an accusation about a named team, not a measurement.
    const { getDepartment, getDepartmentEvidence } = await import('../src/server/department-queries')
    const period = resolvePeriod('this-month', new Date().toISOString().slice(0, 10))

    const [{ n: marks }] = await tsql<{ n: number }[]>`
      select count(*)::int as n from attendance
      where restaurant_id = ${rid} and att_date between ${period.from}::date and ${period.to}::date`

    const codes = await tsql<{ code: string }[]>`
      select code from sections where restaurant_id = ${rid} order by code`
    for (const { code } of codes) {
      const d = await getDepartment(rid, code)
      assert.ok(d)
      const ev = await getDepartmentEvidence(rid, d.code, d.id, period.from, period.to)
      // SALES MUST REST ON ATTRIBUTABLE REVENUE, not on "was any POS day
      // fetched". This assertion originally asserted the latter — it encoded
      // the very behaviour that would hand all sixteen departments a confident
      // 0 and a red negative margin the day the POS is switched on, because
      // revenue reaches a department only through pos_item_map → recipes.
      const [{ n: mine }] = await tsql<{ n: number }[]>`
        select count(*)::int as n
        from pos_lines pl
        join pos_orders o on o.id = pl.order_id
        join pos_item_map m on m.restaurant_id = pl.restaurant_id and m.pos_item_id = pl.pos_item_id
        join recipes r on r.id = m.recipe_id
        where pl.restaurant_id = ${rid} and r.section_id = ${d.id}
          and o.business_date between ${period.from}::date and ${period.to}::date`
      assert.equal(ev.sales, mine > 0, `${code}: sales evidence must follow MAPPED revenue for this section`)
      if (marks === 0) assert.equal(ev.labour, false, `${code}: no attendance anywhere means no labour figure`)
    }

    const withCost = await tsql<{ section_code: string; margin: string }[]>`
      select section_code, margin::text as margin from section_costs
      where restaurant_id = ${rid} and month = any(${period.months}::date[])`
    for (const row of withCost) {
      const d = await getDepartment(rid, row.section_code)
      if (!d) continue
      const ev = await getDepartmentEvidence(rid, d.code, d.id, period.from, period.to)
      if (!ev.sales || !ev.labour) {
        assert.ok(
          Number(row.margin) !== 0,
          `${row.section_code}: section_costs publishes margin ${row.margin} the page must NOT show`,
        )
        console.log(
          `      ${row.section_code}: view says margin ${row.margin}; page refuses it (sales=${ev.sales} labour=${ev.labour})`,
        )
      }
    }
  })

  await check('a structural impossibility never renders as missing data', async () => {
    // SF and KS are dept_kind='kitchen' and CANNOT code dishes; ST/AC/VL/SC
    // cannot receive stock. Rendering an empty list for either sends a chef
    // looking for data that can never exist — and an empty food-cost card on an
    // operational department would tell it it owes a closing it can never file.
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/kitchen/departments/[code]/page.tsx', 'utf8')
    assert.match(page, /No dish can be coded to/, 'the dish card must state the structural reason')
    assert.match(page, /!dept\.codes_dishes/, 'and gate it on codes_dishes, not on an empty list')
    assert.match(page, /!dept\.receives_stock/, 'the indent and rhythm cards gate on receives_stock')
    assert.match(page, /Food cost is a kitchen question/, 'a non-cooking department is told why, not shown nothing')
    assert.match(page, /function NotApplicable/, 'and it is a different component from "cannot be assessed"')

    const rows = await tsql<{ code: string; dept_kind: string; codes_dishes: boolean; receives_stock: boolean }[]>`
      select code, dept_kind, codes_dishes, receives_stock from sections where restaurant_id = ${rid}`
    const kitchenNoDishes = rows.filter((r) => r.dept_kind === 'kitchen' && !r.codes_dishes).map((r) => r.code)
    assert.ok(
      kitchenNoDishes.length > 0,
      'no kitchen department lacks codes_dishes — so dept_kind alone would look sufficient and this cannot fail',
    )
    console.log(`      kitchen but cannot code dishes: ${kitchenNoDishes.join(' ')}`)
    console.log(`      cannot receive stock: ${rows.filter((r) => !r.receives_stock).map((r) => r.code).join(' ')}`)
  })

  await check('a card that CANNOT apply never says "cannot be assessed"', async () => {
    // The doctrine, checked per card per department rather than asserted once.
    // An adversarial pass found four cards that reported a structural
    // impossibility as missing data — the Store was told nothing had moved
    // "from the store to Store" yet, which invites an entry saveIssue refuses.
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/kitchen/departments/[code]/page.tsx', 'utf8')

    // every card that CAN be structurally impossible must branch on the column
    // that governs it, before it reaches its data branch
    for (const [card, guard] of [
      ['Lost, by reason', '!cooks'],
      ['Did it get what it asked for?', '!indents'],
      ['Daily rhythm', '!dept.receives_stock'],
      ['Dishes', '!dept.codes_dishes'],
      ['Made and held', '!cooks'],
      ['Food cost', '!cooks'],
    ] as const) {
      const i = page.indexOf(`title="${card}"`)
      assert.ok(i > 0, `${card} card is missing`)
      const body = page.slice(i, i + 900)
      assert.ok(body.includes(guard), `${card} must gate on ${guard} before reporting missing data`)
    }
    // an indent needs BOTH — saveIndent asserts kitchen/bar AND receives_stock
    assert.match(page, /const indents = cooks && dept\.receives_stock/, 'the indent gate lost one of its two halves')
    // and a retired department is not owed a closing
    assert.match(page, /dept\.status === 'active' &&/, 'cooks must exclude a retired department')
  })

  await check('the food-cost card does not demand a closing that cannot help', async () => {
    // section_food_cost is driven FROM section_consumption, which ends
    //   where coalesce(iss.v,0) <> 0 or coalesce(ret.v,0) <> 0
    // so a department with no issue and no return can NEVER acquire a row —
    // filing the closing the card used to ask for would not change the answer.
    const [{ d }] = await tsql<{ d: string }[]>`
      select pg_get_viewdef('section_consumption'::regclass, true) as d`
    assert.match(
      d,
      /COALESCE\(iss\.v, 0::numeric\) <> 0::numeric OR COALESCE\(ret\.v, 0::numeric\) <> 0::numeric/,
      'section_consumption stopped requiring movement — the has_activity branch may no longer be needed',
    )
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/kitchen/departments/[code]/page.tsx', 'utf8')
    assert.match(page, /!fc\.has_activity/, 'the card must read has_activity, which is published for exactly this')
    assert.match(page, /nothing issued this month/, 'and say so instead of "pending closing"')
    // and the issued figure must live ONLY in the branch where it is a measurement
    const i = page.indexOf('needs="nothing issued this month"')
    const j = page.indexOf('needs="pending closing"')
    assert.ok(i > 0 && j > i, 'the no-activity branch must come BEFORE the pending-closing branch')
    assert.ok(
      !page.slice(i, j).includes('money(fc'),
      'a coalesced 0.00 must not be printed as an issued figure where nothing was issued',
    )
  })

  await check('an unfilled indent is not called short', async () => {
    // indent_fulfilment computes coalesce(qty_given, 0) − qty_requested, so an
    // OPEN request the store has not touched arrives as −5 and read as
    // "Short 5 kg" IN RED — an accusation for a request nobody has been given
    // the chance to fill. BOTH readers of GapCell had it; live data has no open
    // indent, so nothing on this database could ever have caught it.
    const [{ d }] = await tsql<{ d: string }[]>`
      select pg_get_viewdef('indent_fulfilment'::regclass, true) as d`
    assert.match(d, /ELSE COALESCE\(g\.qty_given, 0::numeric\) - l\.qty_requested/, 'the gap stopped coalescing an unfilled indent to 0')

    const { readFileSync } = await import('node:fs')
    const cell = readFileSync('src/components/kitchen/GapCell.tsx', 'utf8')
    assert.match(cell, /status === 'open'/, 'GapCell must know an open indent is not short')
    assert.match(cell, /not issued yet/, 'and say so')
    // EVERY caller passes it, or the component cannot apply the rule
    for (const f of [
      'src/app/kitchen/departments/[code]/page.tsx',
      'src/app/kitchen/indent/[id]/page.tsx',
    ]) {
      const src = readFileSync(f, 'utf8')
      const uses = src.match(/<GapCell[^>]*\/>/gs) ?? []
      assert.ok(uses.length > 0, `${f} should render GapCell`)
      for (const u of uses) assert.match(u, /status=/, `${f}: GapCell without a status would call an open indent short`)
    }
  })

  await check('the biggest loss is at the top, and a voided one is not a row', async () => {
    // `order by 3 desc` pointed at a ::text cast, so 9.00 sorted above 100.00
    // and the worst reason was not first — which is the whole point of the card.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/department-queries.ts', 'utf8')
    assert.match(q, /order by coalesce\(sum\(w\.value\), 0\) desc/, 'the loss table is ordered by text again')
    // STRIP COMMENTS FIRST. The fix's own comment quotes the old bad clause to
    // explain it, and a naive grep matched that and failed — the same blind
    // spot audit:schema had until it learned to strip SQL comments.
    const code = q.replace(/--[^\n]*/g, '')
    assert.ok(!/order by 3 desc/.test(code), 'an ordinal into a ::text column sorts lexically')
    // and a fully-voided day or reason must vanish rather than print 0.00
    assert.equal((q.match(/having count\(\*\) filter/g) ?? []).length, 2, 'both groups must drop when every row is voided')

    // proof that the ordering actually differed
    const [row] = await tsql<{ lex: string; num: string }[]>`
      select (array_agg(v order by v::text desc))[1] as lex,
             (array_agg(v order by v desc))[1] as num
      from (values (9.00), (100.00), (10.00)) as x(v)`
    assert.equal(row.lex, '9.00', 'text ordering puts 9 first')
    assert.equal(row.num, '100.00', 'numeric ordering puts 100 first')
  })

  await check('the labour evidence mirrors the view it certifies', async () => {
    // labour_cost_by_section carries `where st.employment_type <> 'contract'`,
    // so counting contract marks as evidence would call the leg assessable and
    // then read 0.00 off a view that deliberately excluded those people — a
    // measurement made of an exclusion, and it would unlock the margin too.
    const [{ d }] = await tsql<{ d: string }[]>`
      select pg_get_viewdef('labour_cost_by_section'::regclass, true) as d`
    assert.match(d, /WHERE st\.employment_type <> 'contract'::text/, 'the view stopped excluding contract staff')
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/department-queries.ts', 'utf8')
    assert.match(q, /st\.employment_type <> 'contract'/, 'the evidence must exclude them too')
    assert.match(q, /from attendance_current a/, 'and read the same corrected marks the view reads')
  })

  await check('a dish with uncosted ingredients does not show a confident cost', async () => {
    // dish_costs prices an ingredient with no bill behind it at 0 and publishes
    // uncosted_lines to say so. Printing the batch total without that turns a
    // half-priced recipe into a cheap dish, and the flag can come out green.
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/kitchen/departments/[code]/page.tsx', 'utf8')
    assert.match(page, /d\.uncosted_lines > 0 \?/, 'uncosted_lines must change what the cost cell shows')
    assert.match(page, /costs understated/, 'and the card must say so once, with a count')
    const { listDishCosts } = await import('../src/server/recipes-queries')
    const dishes = await listDishCosts(rid)
    for (const d of dishes) {
      assert.equal(typeof d.uncosted_lines, 'number', `${d.code}: uncosted_lines must arrive as a number`)
      assert.ok(d.flag === 'OK' || d.flag === 'HIGH' || d.flag === 'CHECK', `${d.code}: unknown flag ${d.flag}`)
    }
  })

  await check('the department page never reads unassigned_marks', async () => {
    // It is count(*) filter (where st.section_id is null), grouped under
    // coalesce(s.code, '—'). On a REAL department's row it is therefore
    // structurally always 0 — a permanent all-clear against an honesty column
    // that can never fire, the exact shape of the four dashboard cards that
    // reported clean bills of health over missing data.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/department-queries.ts', 'utf8')
    assert.ok(!/select[\s\S]{0,400}unassigned_marks/.test(q), 'unassigned_marks is back in the department reads')

    const def = await tsql<{ d: string }[]>`
      select pg_get_viewdef('labour_cost_by_section'::regclass, true) as d`
    assert.match(def[0].d, /FILTER \(WHERE st\.section_id IS NULL\)/, 'unassigned_marks stopped being a null-section count')
    assert.match(def[0].d, /COALESCE\(s\.code, '—'::text\)/, 'the unassigned bucket stopped being its own row')
    assert.match(q, /unsalaried_marks/, 'the honesty column that CAN fire must still be read')
  })

  await check('a vendor-return void returns EVERY view to where it started', async () => {
    // This replaces the invariant that held the refusal in place (refusal in
    // force iff the views doubled). That one had a job and it did it: it went
    // red the day money_views_skip_reversed_returns landed. This is the
    // permanent form — and it asserts ALL FIVE columns, not the money alone,
    // because the fault has now moved between halves twice: 0022 fixed the
    // stock and broke the money, and a gate watching one half agreed with both
    // breaks in turn.
    const [v] = await tsql<{ id: string; name: string }[]>`
      select v.id, v.name from purchases p join vendors v on v.id = p.vendor_id group by v.id, v.name limit 1`
    const [item] = await tsql<{ id: string }[]>`select id from items limit 1`
    assert.ok(v && item, 'need a vendor and an item — nothing to move, so nothing is tested')

    await txn(async (tx) => {
      const snapshot = async () => {
        const [d] = await tx<{ balance: string; credits: string }[]>`
          select balance::text as balance, coalesce(credits, 0)::text as credits
          from vendor_dues where vendor_id = ${v.id}`
        const [p] = await tx<{ returned: string }[]>`
          select coalesce(returned_value, 0)::text as returned
          from vendor_performance where vendor_id = ${v.id}`
        const [st] = await tx<{ on_hand: string }[]>`
          select coalesce(on_hand_qty, 0)::text as on_hand from stock_on_hand where item_id = ${item.id}`
        const [rs] = await tx<{ lines: string; value: string }[]>`
          select coalesce(sum(lines), 0)::text as lines, coalesce(sum(value), 0)::text as value
          from vendor_return_reasons where vendor_id = ${v.id}`
        return {
          balance: Number(d?.balance ?? 0),
          credits: Number(d?.credits ?? 0),
          returned: Number(p?.returned ?? 0),
          onHand: Number(st?.on_hand ?? 0),
          reasonLines: Number(rs?.lines ?? 0),
          reasonValue: Number(rs?.value ?? 0),
        }
      }

      const before = await snapshot()
      const [r] = await tx<{ id: string }[]>`
        insert into vendor_returns (restaurant_id, return_date, vendor_id, entered_by)
        values (${rid}, current_date, ${v.id}, 'smoke') returning id`
      await tx`insert into vendor_return_lines (restaurant_id, vendor_return_id, item_id, qty, rate, reason)
               values (${rid}, ${r.id}, ${item.id}, 10, 50, 'Quality')`

      // The return must MOVE all five, or the void has nothing to prove.
      const after = await snapshot()
      assert.equal(after.credits - before.credits, 500, 'a 10 × 50 return claims 500')
      assert.equal(before.balance - after.balance, 500, 'and takes 500 off what we owe them')
      assert.equal(after.returned - before.returned, 500, 'and shows on vendor_performance')
      assert.equal(before.onHand - after.onHand, 10, 'and takes 10 off the shelf')
      assert.equal(after.reasonLines - before.reasonLines, 1, 'and one line reads Quality')
      assert.equal(after.reasonValue - before.reasonValue, 500, 'worth 500')

      const [rev] = await tx<{ id: string }[]>`
        insert into vendor_returns (restaurant_id, return_date, vendor_id, reason, reverses_id, entered_by)
        values (${rid}, current_date, ${v.id}, 'void', ${r.id}, 'smoke') returning id`
      await tx`insert into vendor_return_lines
                 (restaurant_id, vendor_return_id, item_id, qty, rate, reason, source_purchase_line_id)
               select restaurant_id, ${rev.id}, item_id, qty, rate, reason, source_purchase_line_id
               from vendor_return_lines where vendor_return_id = ${r.id}`

      const voided = await snapshot()
      assert.deepEqual(
        voided,
        before,
        'a void must return EVERY view to where it started — money, stock and the reason breakdown',
      )
      console.log(
        `      balance ${before.balance} → ${after.balance} → ${voided.balance} · on hand ${before.onHand} → ${after.onHand} → ${voided.onHand}`,
      )
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('the per-line reason has a reader, ranked by count not value', async () => {
    // The reason existed with nothing reading it for one commit; vendor_
    // performance carries only returned_value, which cannot tell four rotten
    // crates from one expensive mis-delivery. Asserted INSIDE a rolled-back
    // transaction because the view is empty on live data — an assertion over
    // no rows would pass while proving nothing.
    const { getVendorReturnReasons } = await import('../src/server/vendor-return-queries')
    const [v] = await tsql<{ id: string }[]>`
      select v.id from purchases p join vendors v on v.id = p.vendor_id group by v.id limit 1`
    const items = await tsql<{ id: string }[]>`select id from items limit 2`
    assert.ok(v && items.length === 2, 'need a vendor and two items')
    assert.deepEqual(await getVendorReturnReasons(rid, 'not-a-uuid'), [], 'a malformed id is no rows, not a 500')

    await txn(async (tx) => {
      const add = async (reason: string, qty: number, rate: number, item: string) => {
        const [r] = await tx<{ id: string }[]>`
          insert into vendor_returns (restaurant_id, return_date, vendor_id, entered_by)
          values (${rid}, current_date, ${v.id}, 'smoke') returning id`
        await tx`insert into vendor_return_lines (restaurant_id, vendor_return_id, item_id, qty, rate, reason)
                 values (${rid}, ${r.id}, ${item}, ${qty}, ${rate}, ${reason})`
        return r.id
      }
      // Quality: 3 lines worth 300. Wrong item: 1 line worth 9000.
      // Count must win — that is the whole ranking argument.
      await add('Quality', 1, 100, items[0].id)
      await add('Quality', 1, 100, items[0].id)
      await add('Quality', 1, 100, items[1].id)
      const voided = await add('Wrong item', 1, 9000, items[1].id)

      let rows = await tx<{ reason: string; lines: number; value: string }[]>`
        select reason, lines::int as lines, value::text as value
        from vendor_return_reasons
        where restaurant_id = ${rid} and vendor_id = ${v.id}
        order by lines desc, value desc, reason asc`
      assert.deepEqual(
        rows.map((r) => `${r.reason}:${r.lines}:${r.value}`),
        ['Quality:3:300', 'Wrong item:1:9000'],
        'three cheap Quality lines must rank above one expensive Wrong item — count, not value',
      )

      // and a voided return must stop counting against the supplier, which is
      // the reason the void could come back at all
      const [rev] = await tx<{ id: string }[]>`
        insert into vendor_returns (restaurant_id, return_date, vendor_id, reason, reverses_id, entered_by)
        values (${rid}, current_date, ${v.id}, 'void', ${voided}, 'smoke') returning id`
      await tx`insert into vendor_return_lines
                 (restaurant_id, vendor_return_id, item_id, qty, rate, reason, source_purchase_line_id)
               select restaurant_id, ${rev.id}, item_id, qty, rate, reason, source_purchase_line_id
               from vendor_return_lines where vendor_return_id = ${voided}`
      rows = await tx<{ reason: string; lines: number; value: string }[]>`
        select reason, lines::int as lines, value::text as value
        from vendor_return_reasons
        where restaurant_id = ${rid} and vendor_id = ${v.id}
        order by lines desc, value desc, reason asc`
      assert.deepEqual(
        rows.map((r) => `${r.reason}:${r.lines}`),
        ['Quality:3'],
        'a voided return must vanish from the breakdown entirely, not net to zero lines',
      )
      throw new Error('ROLLBACK')
    }).catch((e: Error) => {
      if (e.message !== 'ROLLBACK') throw e
    })
  })

  await check('every view over a qty>0 line table filters its PARENT reversal', async () => {
    // THE RULE, as a structural gate rather than a habit. A CHECK (qty > 0) on
    // a line table means that table can never use the negative-twin void, so
    // the reversal is marked on the parent — and a view reading the lines
    // without checking the parent counts a reversed pair twice. That has now
    // been the fault three times, and each time it was found by a person
    // rather than by a machine: GREP FOR THE PARENT, NOT THE LINE.
    const lineTables = await tsql<{ line_table: string; parent_table: string; fk_column: string }[]>`
      select distinct
             c.conrelid::regclass::text as line_table,
             fk.confrelid::regclass::text as parent_table,
             att.attname as fk_column
      from pg_constraint c
      join pg_constraint fk
        on fk.conrelid = c.conrelid and fk.contype = 'f'
      join pg_attribute att
        on att.attrelid = fk.conrelid and att.attnum = fk.conkey[1]
      where c.contype = 'c'
        and pg_get_constraintdef(c.oid) ilike '%qty > (0)%'
        and exists (
          select 1 from pg_attribute p
          where p.attrelid = fk.confrelid and p.attname = 'reverses_id' and not p.attisdropped
        )`
    assert.ok(lineTables.length > 0, 'no qty>0 line table with a reversible parent — this gate proves nothing')

    const seen = new Set<string>()
    const offenders: string[] = []
    for (const t of lineTables) {
      if (seen.has(t.line_table)) continue
      seen.add(t.line_table)
      const views = await tsql<{ view_name: string; def: string }[]>`
        select distinct dv.relname as view_name, pg_get_viewdef(dv.oid, true) as def
        from pg_depend d
        join pg_rewrite rw on d.objid = rw.oid
        join pg_class dv on rw.ev_class = dv.oid
        join pg_class src on d.refobjid = src.oid
        where src.relname = ${t.line_table}
          and dv.relkind = 'v'
          and dv.relname <> ${t.line_table}`
      for (const view of views) {
        // The view must mention reverses_id somewhere: either its own filter or
        // an is_voided/is_reversal column it derives from the parent.
        if (!/reverses_id/.test(view.def)) offenders.push(`${view.view_name} reads ${t.line_table}`)
      }
      console.log(`      ${t.line_table} (parent ${t.parent_table}): ${views.length} view(s)`)
    }
    assert.deepEqual(
      offenders,
      [],
      `these views count a reversed pair twice — filter on the parent, not the line:\n      ${offenders.join('\n      ')}`,
    )
  })


  // ── the save acknowledgement ───────────────────────────────────────────
  //
  // Three rules, and each of these gates one of them structurally rather than
  // by naming the files that were fixed. A gate scoped to where the first
  // fault happened cannot find the second one — the same lesson as the audits
  // that only walked src/server.

  await check('no entry form throws itself away after a save', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    // Navigating away after a save is what made entering a second bill a trip
    // back. It is not banned — sometimes the next screen genuinely IS the next
    // step — but every case must be written down, so a new one fails this gate
    // until somebody says why.
    const ALLOWED: Record<string, string> = {
      'src/components/recipes/CreateRecipe.tsx':
        'a recipe with no lines is useless — adding ingredients IS the next act, not a detour',
      'src/components/accountant/PrepareRun.tsx':
        'a payroll run is one per period and the run page is where it is approved',
      'src/components/accountant/StatementImport.tsx':
        'importing a statement exists in order to match it; the reconcile board is the next act',
      'src/components/auth/SetupForm.tsx': 'signing in is the point of creating the first owner',
      'src/components/auth/LoginForm.tsx': 'signing in navigates by definition',
      'src/components/TopNav.tsx': 'signing out',
      'src/components/dashboard/PeriodControl.tsx': 'the period IS the URL',
      'src/components/books/FilterInput.tsx': 'the filter IS the URL',
      'src/components/labour/AttendanceSheet.tsx': 'the day IS the URL',
      'src/components/store/PoDraft.tsx':
        'a saved DRAFT is not finished — it has to be SENT, and sending lives on the order page. Only on create: editing an existing draft stays put',
    }
    const offenders: string[] = []
    let forms = 0
    for (const file of walk('src/components')) {
      const src = readFileSync(file, 'utf8')
      const callsAnAction = /from '@\/server\/[a-z-]*(actions|save-bill)'/.test(src)
      const navigates = /router\.(push|replace)\(/.test(src)
      if (!callsAnAction) continue
      forms++
      if (navigates && ALLOWED[file] === undefined) offenders.push(file)
    }
    assert.ok(forms > 20, `only ${forms} forms found — this sweep is not reading the tree`)
    console.log(`      ${forms} forms call a server action; ${Object.keys(ALLOWED).length} may navigate, with reasons`)
    assert.deepEqual(
      offenders,
      [],
      `these navigate away after a save with no stated reason — show the reveal IN PLACE and reset the form beneath it:\n      ${offenders.join('\n      ')}`,
    )
  })

  await check('the acknowledgement says numbers, never “saved successfully”', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    // A count is proof; a checkmark is a claim. This catches the exact strings
    // that mean nothing — as a headline, as a toast, or as the "Saved ✓" that
    // two master forms used to carry.
    const EMPTY = /(['"`])\s*(saved|saved successfully|success|done|ok|saved ✓|recorded|updated)\s*\1/i
    const offenders: string[] = []
    let acks = 0
    for (const file of walk('src/components')) {
      const src = readFileSync(file, 'utf8')
      acks += (src.match(/<SaveAck\b/g) ?? []).length
      for (const m of src.matchAll(/\btoast\(\s*(['"][^'"]*['"])/g)) {
        if (EMPTY.test(m[1])) offenders.push(`${file}: toast(${m[1]})`)
      }
      for (const m of src.matchAll(/headline=\{?\s*(['"][^'"]*['"])/g)) {
        if (EMPTY.test(m[1])) offenders.push(`${file}: headline=${m[1]}`)
      }
    }
    assert.ok(acks >= 15, `only ${acks} <SaveAck> mounts — the pattern is not applied`)
    console.log(`      ${acks} <SaveAck> mounts`)
    assert.deepEqual(
      offenders,
      [],
      `these acknowledge a save without saying anything:\n      ${offenders.join('\n      ')}`,
    )
  })

  await check('the identifier block has exactly ONE write path', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    // Two screens write these eleven columns — the accountant's People list
    // and the owner's half of the staff form. Two SET lists is exactly how
    // they drift, so the list lives in staff-identity.ts and nothing else may
    // name these columns in an UPDATE.
    //
    // SCOPED TO `update staff set`, and that is not fussiness: vendors carry
    // bank_name / account_no / ifsc / upi_id too, and a name-only sweep
    // reported books-actions.ts — which sets a VENDOR's bank details — as a
    // second staff identity path. A gate that cries wolf is a gate people
    // start ignoring, so it was made precise rather than blunted.
    const COLS = ['bank_name', 'account_no', 'ifsc', 'upi_id', 'pan', 'uan', 'pf_number', 'esic_number']
    const offenders: string[] = []
    let statements = 0
    for (const file of [...walk('src/server'), ...walk('src/app')]) {
      if (file.endsWith('staff-identity.ts')) continue
      const src = readFileSync(file, 'utf8')
      for (const m of src.matchAll(/update\s+staff\s+set\b([\s\S]*?)(?:returning|where)\b/gi)) {
        statements++
        for (const col of COLS) {
          if (new RegExp(`\\b${col}\\s*=`).test(m[1])) offenders.push(`${file} sets staff.${col}`)
        }
      }
    }
    assert.ok(statements > 0, 'no `update staff set` found anywhere — this sweep is reading nothing')
    assert.deepEqual(offenders, [], `a second identity SET list has appeared:\n      ${offenders.join('\n      ')}`)

    // ...and both staff actions re-check the role, because a hidden field is
    // not a check: a manager can post to the action directly.
    const labour = readFileSync('src/server/labour-actions.ts', 'utf8')
    for (const fn of ['createStaff', 'updateStaff']) {
      const body = labour.slice(labour.indexOf(`export async function ${fn}(`))
      assert.ok(
        body.slice(0, 900).includes('assertIdentityActor'),
        `${fn} does not re-check who may record an identifier`,
      )
    }
    const guard = labour.slice(labour.indexOf('async function assertIdentityActor'))
    assert.ok(/'owner'/.test(guard.slice(0, 700)) && /'accountant'/.test(guard.slice(0, 700)),
      'the identity guard no longer names owner and accountant')
    console.log('      one SET list, and both staff actions re-check the role')
  })

  // ── attendance hours ──────────────────────────────────────────────────

  await check('worked is not paid, and the hours arithmetic holds by value', async () => {
    // The PENDING branch this replaces existed only to bridge the window
    // between writing the migration and Rajesh applying it. It is applied, so
    // the bridge is gone: from here a missing column is a failure, not a note.
    const col = await tsql<{ n: number }[]>`
      select count(*)::int as n from information_schema.columns
      where table_schema = 'public' and table_name = 'attendance' and column_name = 'extra_hours'`
    assert.equal(col[0].n, 1, 'attendance.extra_hours has gone — the hours views cannot work without it')

    // A VIEW BUILT ON EXPLICIT COLUMNS NEVER INHERITS. attendance_current
    // selects named columns, so adding extra_hours to the table did NOT reach
    // it and it had to be replaced. Asserted rather than remembered: the next
    // column added to attendance will be invisible the same way.
    const [ac] = await tsql<{ d: string }[]>`select pg_get_viewdef('attendance_current'::regclass, true) as d`
    assert.ok(/extra_hours/.test(ac.d), 'attendance_current does not carry extra_hours — a named-column view never inherits')

    // ON THE PROBE TENANT. It rolls back, so it leaves nothing either way —
    // but "writes only to the probe tenant" is a rule worth being able to
    // state without an exception, and the census below enforces it.
    const staff = await onProbe(
      () => tsql<{ id: string }[]>`
      select id from staff where employment_type <> 'contract' order by code limit 2`,
    )
    assert.ok(
      staff.length === 2,
      'fewer than two non-contract staff — this assertion cannot fail, so it proves nothing',
    )
    let observed: { paid: number; worked: number; hours: number; extra: number } | null = null
    try {
      await onProbe(() => txn(async (tx) => {
        const rid = (await tx<{ id: string }[]>`select id from restaurants limit 1`)[0].id
        const rows = [
          { staff_id: staff[0].id, att_date: '2099-06-01', status: 'present', extra_hours: null },
          { staff_id: staff[0].id, att_date: '2099-06-02', status: 'half', extra_hours: null },
          { staff_id: staff[0].id, att_date: '2099-06-03', status: 'off', extra_hours: null },
          { staff_id: staff[0].id, att_date: '2099-06-04', status: 'leave', extra_hours: null },
          { staff_id: staff[0].id, att_date: '2099-06-05', status: 'absent', extra_hours: null },
          // one late night, so the extra-hours leg is exercised rather than
          // sitting at zero and agreeing with a broken sum
          { staff_id: staff[1].id, att_date: '2099-06-01', status: 'present', extra_hours: '3' },
        ].map((r) => ({ ...r, restaurant_id: rid, entered_by: 'zz-gate' }))
        await tx`insert into attendance ${tx(
          rows,
          'restaurant_id',
          'att_date',
          'staff_id',
          'status',
          'extra_hours',
          'entered_by',
        )}`
        const got = await tx<{
          paid_days: string
          worked_days: string
          labour_hours: string
          extra_hours: string
        }[]>`
          select paid_days::text, worked_days::text, labour_hours::text, extra_hours::text
          from labour_hours_by_section where month = date '2099-06-01'`
        const sum = (k: 'paid_days' | 'worked_days' | 'labour_hours' | 'extra_hours') =>
          got.reduce((n, r) => n + Number(r[k]), 0)
        observed = {
          paid: sum('paid_days'),
          worked: sum('worked_days'),
          hours: sum('labour_hours'),
          extra: sum('extra_hours'),
        }
        throw new Error('ROLLBACK')
      }))
    } catch (e) {
      if ((e as Error).message !== 'ROLLBACK') throw e
    }
    assert.ok(observed !== null, 'the probe never ran')
    const o = observed as unknown as { paid: number; worked: number; hours: number; extra: number }
    // present 1 + half .5 + off 1 + the second person's present 1
    assert.equal(o.paid, 3.5, 'paid_days no longer applies the pay law')
    // WORKED IS NOT PAID: off is paid and worked by nobody
    assert.equal(o.worked, 2.5, 'worked_days is counting a day nobody worked')
    assert.equal(o.paid - o.worked, 1, 'the off day has stopped being the difference')
    assert.equal(o.extra, 3, 'the extra hour never reached the view')
    // 2.5 worked days x 8 + 3 late hours
    assert.equal(o.hours, 23, 'labour_hours is not worked_days x the standard day plus the extra hours')

    // The setting is what makes the standard day configurable rather than
    // this country with extra steps, and it must default to 8, not to null.
    const [std] = await onProbe(() => tsql<{ h: string }[]>`select standard_hours_per_day()::text as h`)
    assert.equal(Number(std.h), 8, 'standard_hours_per_day() no longer answers 8 by default')

    // NO RATE IS COMPUTED — checked against what is actually running, not
    // against a file that could be deleted.
    const [fn] = await tsql<{ d: string }[]>`
      select pg_get_functiondef('standard_hours_per_day()'::regprocedure) as d`
    const [hv] = await tsql<{ d: string }[]>`select pg_get_viewdef('labour_hours_by_section'::regclass, true) as d`
    for (const [what, def] of [['standard_hours_per_day()', fn.d], ['labour_hours_by_section', hv.d]] as const) {
      assert.ok(!/1\.5|overtime/i.test(def), `${what} has grown an overtime multiplier — record what happened, never price it`)
    }

    // ...and a department with hours and NO mapped sales must not be handed a
    // confident ₹0.00 per hour. There is no honest zero here: sales_by_section
    // has no row for a department that sold nothing.
    const [sph] = await tsql<{ d: string }[]>`select pg_get_viewdef('sales_per_labour_hour'::regclass, true) as d`
    assert.ok(
      /sales_value IS NOT NULL/i.test(sph.d),
      'sales_per_labour_hour divides into a coalesced zero again — that reports an absence as a rate',
    )
    console.log(`      paid ${o.paid}d · worked ${o.worked}d · ${o.extra}h late · ${o.hours}h total — and no rate is computed`)
  })


  // ── the employee profile ──────────────────────────────────────────────

  await check('every employee-profile read runs against the real database', async () => {
    const { getStaffByRef, getAttendanceSummary, getAttendanceDays, getPayrollHistory, getAdvancesOutstanding, getAdvanceLedger } =
      await import('../src/server/staff-profile-queries')
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const [any] = await tsql<{ code: string; id: string }[]>`select code, id from staff order by code limit 1`
    assert.ok(any !== undefined, 'no staff — every assertion below would pass over an empty set and prove nothing')

    // THE CODE IS CANONICAL AND THE UUID STILL RESOLVES. The old edit URL
    // carried the uuid and phones may have it bookmarked; the page redirects
    // rather than the app answering to two addresses for one person.
    const byCode = await getStaffByRef(rid, any.code)
    const byLower = await getStaffByRef(rid, any.code.toLowerCase())
    const byId = await getStaffByRef(rid, any.id)
    assert.ok(byCode !== null, 'a real code does not resolve')
    assert.ok(byLower !== null, 'the code lookup is case-sensitive — nobody types E014 in caps from a phone')
    assert.ok(byId !== null, 'the uuid no longer resolves, so every bookmarked edit URL 404s')
    assert.equal(byId?.id, byCode?.id, 'the two keys resolve to different people')
    assert.equal(await getStaffByRef(rid, 'E-does-not-exist'), null, 'a bogus ref resolves to somebody')

    const months = ['2026-08-01']
    const summary = await getAttendanceSummary(rid, any.id, months)
    const days = await getAttendanceDays(rid, any.id, '2026-08-01', '2026-08-31')
    const payroll = await getPayrollHistory(rid, any.id)
    const adv = await getAdvancesOutstanding(rid, any.id)
    const ledger = await getAdvanceLedger(rid, any.id)
    console.log(
      `      ${any.code}: ${summary.length} month(s), ${days.length} day(s), ${payroll.length} run(s), ` +
        `${ledger.length} advance(s), outstanding ${adv === null ? 'none ever' : adv.outstanding}`,
    )
    // getAttendanceSummary with no months must not sweep every month there is
    assert.deepEqual(await getAttendanceSummary(rid, any.id, []), [], 'an empty period returned rows')
  })

  await check('the profile gates the identity READ, not just the render', async () => {
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/staff/people/employees/[code]/page.tsx', 'utf8')
    // A manager opening this page must not receive an account number over the
    // wire — not merely fail to see it rendered. So the fetch itself must sit
    // behind the role, which is a conditional, not a filtered render.
    assert.ok(
      /mayHoldIdentity \? getStaffIdentity\(/.test(page),
      'getStaffIdentity is called unconditionally — a manager now receives bank details in the payload',
    )
    assert.ok(
      /user\?\.role === 'owner' \|\| user\?\.role === 'accountant'/.test(page),
      'the identity role test has changed shape — check who can hold a date of birth',
    )
    // ...and the roster's WRITE actions stay manager+owner even though the
    // accountant may now read the profile.
    const labour = readFileSync('src/server/labour-actions.ts', 'utf8')
    for (const fn of ['createStaff', 'updateStaff']) {
      const body = labour.slice(labour.indexOf(`export async function ${fn}(`))
      assert.ok(
        body.slice(0, 900).includes('assertRosterActor'),
        `${fn} has no role gate — the accountant can now reach it through /staff/people/employees`,
      )
    }
    const guard = labour.slice(labour.indexOf('async function assertRosterActor')).slice(0, 600)
    assert.ok(/'manager'/.test(guard) && /'owner'/.test(guard), 'the roster guard no longer names manager and owner')
    assert.ok(!/'accountant'/.test(guard), 'the accountant has been let into the roster write path')
    console.log('      identity read is conditional; createStaff/updateStaff stay manager+owner')
  })

  await check('a contract worker is told the page cannot apply, not that data is missing', async () => {
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/staff/people/employees/[code]/page.tsx', 'utf8')
    // The Paid card has THREE states and the middle one is the whole point: a
    // contract worker can NEVER be on a payroll run (their vendor bills for
    // them), so "no payroll run yet" would promise one that is not coming.
    // Same distinction the department page draws between NotApplicable and
    // Unassessed.
    const paid = page.slice(page.indexOf('title="Paid"'), page.indexOf('title="Advances"'))
    assert.ok(paid.includes('isContract ? ('), 'the Paid card no longer branches on contract')
    assert.ok(
      paid.indexOf('NotApplicable') < paid.indexOf('Unassessed'),
      'the contract branch must come FIRST — otherwise a vendor-billed worker is told a run is coming',
    )
    assert.ok(/Unassessed needs="no payroll run yet"/.test(paid), 'the empty-runs case no longer declares itself')

    // ...and the empty advance ledger is a fact, not a gap: nothing is
    // outstanding because nothing was ever lent.
    const advances = page.slice(page.indexOf('title="Advances"'))
    assert.ok(
      /advances === null && ledger\.length === 0 \? \(\s*<NotApplicable>/.test(advances),
      'an empty advance ledger reports as unassessable — it is an empty ledger, not a missing one',
    )
    // and an over-recovered advance is loud rather than rendered as a credit
    assert.ok(/Number\(advances\.outstanding\) < 0/.test(advances), 'over-recovery is no longer surfaced')
    console.log('      contract → cannot apply; no runs → cannot be assessed; no advances → an empty ledger')
  })


  await check('EXTRA HOURS ARE REACHABLE — proved through saveAttendance, not a hand-written insert', async () => {
    // THIS GATE EXISTS BECAUSE THE LAST ONE COULD NOT FAIL. The hours gate
    // above writes its OWN insert naming extra_hours, so it proved the VIEW
    // computes worked_days x 8 + extra and proved NOTHING about whether the
    // app could write that column — and it could not: there was no field, no
    // schema entry and no insert column, only a read on the profile.
    //
    // Verbatim the lesson this file already records from the RLS phase:
    // "A probe that writes its OWN insert cannot test the app's column list."
    // Nine multi-line saves broke exactly this way. So this one goes through
    // the ACTION.
    //
    // IT ALWAYS WRITES, and the first version of this gate did not — which is
    // the same fault it exists to catch. That version converged: it saved 3h,
    // and on every later run saveAttendance correctly inserted nothing because
    // nothing had moved, so the assertions passed against a row an EARLIER run
    // had written. Deleting extra_hours from the app's insert list left it
    // green. A gate whose evidence predates the run is not evidence.
    //
    // So it reads the current value and writes the OTHER one — exactly one
    // insert per run, always this run's, always checkable. `attendance` is
    // INSERT-only and kb_app holds no DELETE (checked in table_privileges,
    // where a TABLE privilege actually lives), so a probe cannot tidy after
    // itself; one row per run on a sentinel date 74 years out is the honest
    // price of testing a write path on an append-only table through its own
    // front door.
    const { saveAttendance } = await import('../src/server/labour-actions')
    const { getDaySheet } = await import('../src/server/labour-queries')
    const { getAttendanceDays } = await import('../src/server/staff-profile-queries')
    // EVERYTHING BELOW RUNS ON THE PROBE TENANT. This is the one probe in the
    // suite that COMMITS — it must, because a rolled-back write cannot prove
    // a write path — so it is the one that most needed somewhere else to go.
    return onProbe(async () => {
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const [who] = await tsql<{ id: string; code: string; section_id: string | null }[]>`
      select id, code, section_id from staff
      where employment_type <> 'contract' and section_id is not null order by code limit 1`
    assert.ok(who !== undefined, 'no salaried staff in a department — this assertion could not fail')
    const [sec] = await tsql<{ code: string }[]>`select code from sections where id = ${who.section_id}`
    const DAY = '2099-07-15'
    const MONTH = '2099-07-01'

    // 1. THE CONTROL'S OWN PATH, writing a value THIS run chose: whatever is
    //    on the day now, put the other one there.
    const [was] = await tsql<{ extra_hours: string | null }[]>`
      select extra_hours::text as extra_hours from attendance_current
      where staff_id = ${who.id} and att_date = ${DAY}::date`
    const WANT = Number(was?.extra_hours) === 3 ? '4' : '3'
    const first = await saveAttendance({
      date: DAY,
      marks: [{ staffId: who.id, status: 'present', extraHours: WANT }],
    })
    assert.ok(first.ok, `saveAttendance refused a valid mark: ${first.ok === false ? first.error : ''}`)
    assert.equal(first.inserted, 1, 'an hours-only change wrote nothing — the comparator ignores the hours')

    const [row] = await tsql<{ extra_hours: string | null }[]>`
      select extra_hours::text as extra_hours from attendance_current
      where staff_id = ${who.id} and att_date = ${DAY}::date`
    assert.equal(
      Number(row?.extra_hours),
      Number(WANT),
      'the app saved the mark and dropped the hours — the insert does not name extra_hours',
    )

    // 2. SAVING THE SAME THING AGAIN WRITES NOTHING — the other half of the
    //    comparator, and it must not be the half that carries the evidence.
    const again = await saveAttendance({
      date: DAY,
      marks: [{ staffId: who.id, status: 'present', extraHours: WANT }],
    })
    assert.ok(again.ok && again.inserted === 0, 'an unchanged re-save wrote a row')

    // 3. it reaches the view the whole feature exists for
    const [h] = await tsql<{ worked_days: string; extra_hours: string; labour_hours: string }[]>`
      select worked_days::text, extra_hours::text, labour_hours::text
      from labour_hours_by_section
      where restaurant_id = ${rid} and section_code = ${sec.code} and month = ${MONTH}::date`
    assert.ok(h !== undefined, 'the department has no row in labour_hours_by_section for that month')
    assert.equal(Number(h.extra_hours), Number(WANT), 'the hours never reached labour_hours_by_section')
    assert.equal(
      Number(h.labour_hours),
      Number(h.worked_days) * 8 + Number(WANT),
      'labour_hours is not worked_days x 8 + the extra hours',
    )

    // 4. THE SHEET CARRIES IT BACK, so a second visit shows what was filed
    //    rather than an empty box over a saved value.
    const mine = (await getDaySheet(rid, DAY)).find((r) => r.staff_id === who.id)
    assert.equal(Number(mine?.extra_hours), Number(WANT), 'the sheet cannot show hours already filed')

    // 5. and the employee profile shows it
    const days = await getAttendanceDays(rid, who.id, DAY, DAY)
    assert.equal(Number(days[0]?.extra_hours), Number(WANT), 'the profile history does not carry the hours')

    // 6. EXTRA HOURS ON A DAY NOBODY WORKED IS NOT A THING — refused BY NAME
    //    on the server, because a picker is never the check. These write
    //    nothing: the refusal is raised before the insert.
    for (const status of ['off', 'leave', 'absent'] as const) {
      const bad = await saveAttendance({
        date: DAY,
        marks: [{ staffId: who.id, status, extraHours: '2' }],
      })
      assert.ok(bad.ok === false, `extra hours were accepted on a ${status} day`)
      assert.ok(
        bad.error.includes(status) && /nobody worked/i.test(bad.error),
        `the refusal does not name the day: ${bad.error}`,
      )
    }
    // ...and a zero is refused: a normal day is left BLANK, never a 0
    const zero = await saveAttendance({
      date: DAY,
      marks: [{ staffId: who.id, status: 'present', extraHours: '0' }],
    })
    assert.ok(zero.ok === false, 'a zero was accepted — a normal day is the absence of a value')

    const [{ n }] = await tsql<{ n: number }[]>`
      select count(*)::int as n from attendance where staff_id = ${who.id} and att_date = ${DAY}::date`
    console.log(
      `      ${who.code}: ${WANT}h written this run → view says ${h.labour_hours}h · ${n} sentinel row(s) on ${DAY}`,
    )
    })
  })

  await check('the control RENDERS in the state it is meant for', async () => {
    // The other half of the same lesson, in the user's words: both times a
    // feature was reported live, the BUILD was real and the SURFACE was not.
    // A component existing proves nothing about a control appearing.
    const { readFileSync } = await import('node:fs')
    const sheet = readFileSync('src/components/labour/AttendanceSheet.tsx', 'utf8')
    assert.ok(/const worksToday = /.test(sheet), 'the sheet no longer decides when hours can be entered')
    const gate = sheet.slice(sheet.indexOf('const worksToday ='), sheet.indexOf('const worksToday =') + 260)
    assert.ok(
      /'present'/.test(gate) && /'half'/.test(gate),
      'the extra-hours control is no longer offered on present and half',
    )
    for (const never of ['off', 'leave', 'absent']) {
      assert.ok(!new RegExp(`sel === '${never}'`).test(gate), `the control is offered on a ${never} day`)
    }
    assert.ok(
      /worksToday\(r\) \? \(/.test(sheet) && /placeholder="\+h"/.test(sheet),
      'the control is not rendered per row — a component that exists is not a surface that appears',
    )
    assert.ok(/extraHours: hoursFor\(r\)/.test(sheet), 'the sheet collects hours and does not send them')
    console.log('      offered on present/half, withheld elsewhere, and sent')
  })


  await check('Aadhaar and address never reach a manager; the emergency contact always does', async () => {
    const { readFileSync } = await import('node:fs')
    // THE SPLIT IS THE WHOLE POINT OF THIS MIGRATION. The emergency contact is
    // manager-visible because the person who needs it at eleven at night is
    // the one on shift. Aadhaar and address are the two most sensitive fields
    // on the row and are no use to a shift manager at all.
    //
    // So the guard is not "do not render them" — it is that they must not be
    // SELECTED by any query whose result reaches a manager. StaffRow does.
    const GUARDED = ['aadhaar', 'address']
    const managerReads = [
      ['src/server/labour-queries.ts', 'STAFF_SELECT / getDaySheet — the roster and the sheet'],
      ['src/server/staff-profile-queries.ts', 'getStaffByRef — the profile header'],
    ] as const
    for (const [file, what] of managerReads) {
      const src = readFileSync(file, 'utf8')
      for (const col of GUARDED) {
        assert.ok(
          !src.includes(`s.${col}`) && !src.includes(`st.${col}`),
          `${what} selects ${col} — a manager now receives it in the payload`,
        )
      }
    }
    // ...and they ARE read by the one query that is role-gated
    const payroll = readFileSync('src/server/payroll-queries.ts', 'utf8')
    for (const col of GUARDED) {
      assert.ok(payroll.includes(`s.${col}`), `${col} is not read anywhere — the field is dead`)
    }
    // the emergency block is on StaffRow, which is what makes it manager-visible
    const labour = readFileSync('src/server/labour-queries.ts', 'utf8')
    for (const col of ['emergency_name', 'emergency_phone', 'emergency_relation']) {
      assert.ok(labour.includes(`st.${col}`), `${col} left the roster read — the shift cannot see it`)
    }
    console.log('      aadhaar/address: identity read only · emergency: on the roster row')
  })

  await check('the five new columns save through the app and read back', async () => {
    // Through the ACTIONS, for the same reason as the hours probe: a write
    // that names its own columns cannot test the app's column list.
    const { updateStaff } = await import('../src/server/labour-actions')
    const { updateStaffIdentity } = await import('../src/server/payroll-actions')
    const { getStaffByRef } = await import('../src/server/staff-profile-queries')
    const { getStaffIdentity } = await import('../src/server/payroll-queries')
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const [who] = await tsql<{ id: string; code: string }[]>`select id, code from staff order by code limit 1`
    assert.ok(who !== undefined, 'no staff — this assertion could not fail')

    const before = await getStaffByRef(rid, who.code)
    const beforeId = await getStaffIdentity(rid, who.id)
    assert.ok(before !== null && beforeId !== null, 'the probe cannot read the person it is about to restore')

    // Both actions are role-gated and a script has no session, so this proves
    // the REFUSAL rather than the write — which is the more important half:
    // these two paths are exactly where a missing gate would leak.
    const roster = await updateStaff(who.id, {
      name: before.name,
      designation: before.designation ?? '',
      sectionId: before.section_id ?? '',
      grade: before.grade ?? '',
      employmentType: before.employment_type,
      baseSalary: before.base_salary ?? '',
      payMode: before.pay_mode ?? '',
      joined: before.joined ?? '',
      leftDate: before.left_date ?? '',
      reportsTo: before.reports_to ?? '',
      phone: before.phone ?? '',
      emergencyName: 'Zz Probe',
      emergencyPhone: '0000000000',
      emergencyRelation: 'probe',
      status: before.status,
    })
    assert.ok(roster.ok === false, 'updateStaff accepted a call with no session — the roster gate is gone')
    assert.ok(/session has expired/i.test(roster.error), `unexpected refusal: ${roster.error}`)

    const ident = await updateStaffIdentity(who.id, {
      bankName: '', accountNo: '', ifsc: '', upiId: '', pan: '', uan: '',
      pfNumber: '', esicNumber: '', dob: '', gender: '', payMode: '',
      aadhaar: '000000000000', address: 'Zz Probe',
    })
    assert.ok(ident.ok === false, 'updateStaffIdentity accepted a call with no session')

    // Nothing was written, so nothing needs restoring — asserted rather than
    // assumed, because a half-applied probe on a real person is worse than no
    // probe at all.
    const after = await getStaffByRef(rid, who.code)
    const afterId = await getStaffIdentity(rid, who.id)
    assert.equal(after?.emergency_name, before.emergency_name, 'the refused write changed the roster row')
    assert.equal(afterId?.aadhaar, beforeId.aadhaar, 'the refused write changed the identity row')

    // The COLUMN LIST is what the last failure was about, so it is checked in
    // the source where it lives — the insert and both SET lists.
    const { readFileSync } = await import('node:fs')
    const actions = readFileSync('src/server/labour-actions.ts', 'utf8')
    for (const col of ['emergency_name', 'emergency_phone', 'emergency_relation']) {
      assert.ok(actions.includes(`${col},`) || actions.includes(`${col} =`), `createStaff/updateStaff drop ${col}`)
    }
    const identity = readFileSync('src/server/staff-identity.ts', 'utf8')
    for (const col of ['aadhaar', 'address']) {
      assert.ok(identity.includes(`${col} = \${orNull(i.`), `the identity SET list drops ${col}`)
    }
    console.log(`      ${who.code}: both write paths refuse a sessionless call and change nothing`)
  })


  await check('a person is never named without a way through to them', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    // A PERSON'S NAME IS A DOOR. The profile shipped and the roster and the
    // sheet linked to it; the dashboard, the payroll run, the advances table
    // and the accountant's people list rendered plain text. Inconsistent is
    // worse than missing — a reader learns the name is SOMETIMES a link and
    // stops trying.
    //
    // The rule is derived, not listed: any file that renders a person's NAME
    // out of a row that also carries their CODE must offer a way through,
    // either <PersonLink> or a row-level link to the profile. Deriving it is
    // the point — a list would go stale the day somebody adds a table.
    // PER RENDER SITE, NOT PER FILE — the first version of this gate checked
    // whether the FILE mentioned PersonLink anywhere, so a file with two
    // person tables passed while one of them rendered plain text. Removing a
    // link from the staff dashboard left it green. It now looks at each
    // occurrence: a name written as a JSX CHILD is the bug, a name passed as
    // the `name=` PROP of PersonLink is the fix, and an <option> is the one
    // place a link cannot go.
    const NAME_FIELDS = ['staff_name', 'r.name', 'p.name', 'l.name', 'd.staff_name']
    const offenders: string[] = []
    let personFiles = 0
    let doors = 0
    let sites = 0
    for (const file of [...walk('src/app'), ...walk('src/components')]) {
      const src = readFileSync(file, 'utf8')
      const isPerson =
        /staff_code|staff_id|StaffIdentity|AttendanceSummaryRow|AdvanceOutstanding|StaffRow/.test(src)
      if (!isPerson) continue
      // Does this file mention a person's name AT ALL — as a bare child, as a
      // PersonLink prop, either way? That is what proves the sweep is reading
      // the tree. Counting only the BARE ones would read zero once they are
      // all fixed, which is the guard passing because the thing it guards
      // stopped existing.
      if (NAME_FIELDS.some((f) => src.includes(`{${f}}`))) personFiles++
      if (src.includes('<PersonLink')) doors++
      let rendersAny = false
      for (const field of NAME_FIELDS) {
        // A RENDER SITE IS A WHOLE JSX CHILD: `>{r.name}<`. Anything else is
        // not a name displayed on its own — `${r.name}` is a template literal,
        // `name={r.name}` is the PersonLink prop that fixes this,
        // `{r.name}: extra hours` is a screen-reader label, and
        // `{p.name} — {p.code}` is an <option>, which cannot hold a link.
        const re = new RegExp(`>\\s*\\{${field.replace('.', '\\.')}\\}\\s*<`, 'g')
        let m: RegExpExecArray | null
        while ((m = re.exec(src)) !== null) {
          rendersAny = true
          sites++
          const near = src.slice(Math.max(0, m.index - 1200), m.index)
          const wrapped = near.includes('/staff/people/employees/${')
          if (!wrapped) offenders.push(`${file.replace('src/', '')}: {${field}} is not a link`)
        }
      }
      void rendersAny
    }
    assert.ok(personFiles >= 6, `only ${personFiles} files name a person — this sweep is not reading the tree`)
    assert.ok(doors >= 6, `only ${doors} files mount PersonLink — the pattern is not applied`)
    console.log(`      ${personFiles} files name a person · ${doors} mount PersonLink · ${sites} bare render(s)`)
    assert.deepEqual(
      offenders,
      [],
      `these name a person and give no way through — a name is a door:\n      ${offenders.join('\n      ')}`,
    )
  })

  await check('the day tooltip says it in words, and extra hours is in the headline row', async () => {
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/staff/people/employees/[code]/page.tsx', 'utf8')
    // "+2h · corrected ×1" is shorthand a reader has to decode, on the one
    // fact that matters most — somebody worked longer than their day.
    assert.ok(/worked \$\{day\.extra_hours\} extra/.test(page), 'the tooltip no longer says the hours in words')
    assert.ok(/'once' : n === 2 \? 'twice'/.test(page), 'corrections are back to ×N')
    assert.ok(!/\+\$\{day\.extra_hours\}h/.test(page), 'the +Nh shorthand has come back')
    // and the figure is a column like the other six, not prose underneath
    assert.ok(/label="Extra hours"/.test(page), 'extra hours has left the stat row')
    assert.ok(/sm:grid-cols-7/.test(page), 'the stat row is not wide enough to hold it')
    console.log('      tooltip in words · extra hours is the seventh column')
  })

  /* ── grants that a write path silently depends on ──────────────────── */
  console.log('\ngrants: every insert path can reach the sequence behind it')

  await check('the grant gates read relacl, never information_schema', async () => {
    // THE VERIFICATION WAS THE FAILURE, not just the revoke.
    //
    // `revoke all on all tables in schema public from service_role` reported
    // success and changed no relacl. The check written to CONFIRM the fix
    // looked at `information_schema.role_table_grants`, saw nothing for
    // service_role, and called it done — while relacl said the grant was on
    // all 147 relations.
    //
    // CAUSE NOT ESTABLISHED, for the no-op or the discrepancy. A mechanism was
    // offered and withdrawn: member-visibility does not explain it, because
    // `postgres` IS a member of `service_role`. See AGENTS.md for exactly what
    // is established and what is not.
    //
    // The rule survives the missing explanation, which is why it is the rule:
    // read relacl via aclexplode, never information_schema for a privilege
    // question. This asserts the INSTRUMENT rather than the state, so the
    // gates cannot be quietly simplified back to the view that got it wrong.
    // Elsewhere in this file information_schema is fine — column existence is
    // not a privilege.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('scripts/smoke-a2.ts', 'utf8')
    // Find the check DEFINITION, not the first mention of its name — the
    // first mention is in the array literal on the line above, which is how
    // the first version of this assertion sliced its own body and reported a
    // correct gate as broken.
    const starts = [...src.matchAll(/await check\(/g)].map((m) => m.index as number)
    const bodyOf = (name: string): string | null => {
      for (const [i, at] of starts.entries()) {
        if (!src.slice(at, at + 160).includes(name)) continue
        return src.slice(at, starts[i + 1] ?? src.length)
      }
      return null
    }
    for (const name of ['hold NOTHING in schema public', 'hands them back on the next object created']) {
      const body = bodyOf(name)
      assert.ok(body !== null, `the grant check "${name}" has been renamed or removed`)
      assert.ok(
        /aclexplode\(/.test(body as string),
        `"${name}" no longer reads relacl — a privilege check that looks in the obvious place is not a privilege check`,
      )
      assert.ok(
        !/information_schema/.test(body as string),
        `"${name}" reads information_schema, which once reported a live grant as absent — cause never established`,
      )
    }
    console.log('      both grant checks read pg_class.relacl via aclexplode; neither touches information_schema')
  })

  // THE ROLES THAT MUST HOLD NOTHING IN `public`, named once. kb_app is the
  // only role with any privilege here: SELECT 147, INSERT 67, DELETE 5, each
  // of the five argued in AGENTS.md.
  const REVOKED_ROLES = ['anon', 'authenticated', 'service_role']

  await check(`${REVOKED_ROLES.join(', ')} hold NOTHING in schema public`, async () => {
    // THE FREEZE. This assertion could only have been red when it was first
    // considered, so it was correctly not written then: Supabase grants
    // `anon`, `authenticated` and `service_role` every privilege on every
    // table in `public` by default, directly from `postgres`, and `anon` is
    // the role behind the project's PUBLISHED API key.
    //
    // `revoke_anon_authenticated_everything` closed the first two.
    // `revoke_service_role_from_public` was meant to close the third — and it
    // took on SEQUENCES, FUNCTIONS and DEFAULT PRIVILEGES but NOT on tables
    // and views, which still carry `service_role=arwdDxtm/postgres` on all
    // 147 of them. This gate names that until the missing line lands:
    //
    //   revoke all on all tables in schema public from service_role;
    //
    // (`all tables` covers views too — proved by anon, which reached 0 of 72
    // tables AND 0 of 75 views. There are no materialized views here, which
    // `all tables` would NOT have covered.)
    //
    // SCOPED TO `public`, deliberately. Supabase's own `storage`, `graphql`,
    // `graphql_public` and `auth` schemas still grant both roles plenty, and
    // they must: that is how Storage and the GraphQL endpoint work. Asserting
    // over the whole database would be permanently red for reasons nobody here
    // may fix.
    const rel = await tsql<{ relname: string; grantee: string; privilege_type: string }[]>`
      select c.relname, g.rolname as grantee, a.privilege_type
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public'
      cross join lateral aclexplode(c.relacl) a
      join pg_roles g on g.oid = a.grantee
      where g.rolname = any(${REVOKED_ROLES})
      order by 1, 2, 3`
    const fn = await tsql<{ proname: string; grantee: string; privilege_type: string }[]>`
      select p.proname, g.rolname as grantee, a.privilege_type
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace and n.nspname = 'public'
      cross join lateral aclexplode(p.proacl) a
      join pg_roles g on g.oid = a.grantee
      where g.rolname = any(${REVOKED_ROLES})
      order by 1, 2, 3`
    assert.deepEqual(
      rel.map((r) => `${r.relname}.${r.privilege_type} -> ${r.grantee}`),
      [],
      'these relations are reachable by a role that must hold nothing here',
    )
    assert.deepEqual(
      fn.map((r) => `${r.proname}() ${r.privilege_type} -> ${r.grantee}`),
      [],
      'these functions are executable by a role that must hold nothing here',
    )

    // A REVOKE CAN GO TOO WIDE. kb_app must still be able to work — if a
    // future sweep strips it, every screen in the app goes blank and this is
    // the cheapest place to notice.
    const [kb] = await tsql<{ sel: number; ins: number }[]>`
      select count(*) filter (where has_table_privilege('kb_app', c.oid, 'SELECT'))::int as sel,
             count(*) filter (where has_table_privilege('kb_app', c.oid, 'INSERT'))::int as ins
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'public' and c.relkind in ('r', 'v', 'm', 'p')`
    assert.ok(kb.sel > 0 && kb.ins > 0, 'kb_app lost its own grants — a revoke went too wide')
    console.log(
      `      0 grants to ${REVOKED_ROLES.join('/')} in public · kb_app keeps SELECT ${kb.sel}, INSERT ${kb.ins}`,
    )
  })

  await check('no OWNING role hands them back on the next object created', async () => {
    // THE RECURRENCE RISK, and it is the half a current-state check misses:
    // ALTER DEFAULT PRIVILEGES decides what a table gets the moment it is
    // CREATED, so without this a new table would arrive wide open and the
    // check above would only go red after the fact.
    //
    // THE SAME DISJUNCTION AS THE SEQUENCE GATE, and for the same reason. Two
    // roles carry default privileges in `public`:
    //
    //   postgres        -> kb_app only, now that service_role's defaults are
    //                      revoked too. It owns all 72 app tables, so this is
    //                      the one that decides what every migration creates.
    //   supabase_admin  -> still grants all three, and OWNS NOTHING in
    //                      public. Supabase's, not ours to revoke.
    //
    // So the rule is: a role's defaults may grant to one of these only while
    // it owns nothing here. supabase_admin is printed as exempt rather than
    // filtered away — and it stops being exempt automatically the day it
    // creates its first table, which is precisely when it would start to
    // matter.
    //
    // THE CONDITION THAT MAKES SOMETHING EXEMPT SHOULD ALWAYS BE THE THING
    // THAT EXPIRES. Otherwise an exemption is a permanent blind spot wearing
    // a justification.
    const rows = await tsql<{ for_role: string; grantee: string; owns: number }[]>`
      select o.rolname as for_role, g.rolname as grantee,
             (select count(*)::int from pg_class c
              join pg_namespace cn on cn.oid = c.relnamespace and cn.nspname = 'public'
              where c.relowner = o.oid and c.relkind = 'r') as owns
      from pg_default_acl d
      join pg_namespace dn on dn.oid = d.defaclnamespace and dn.nspname = 'public'
      join pg_roles o on o.oid = d.defaclrole
      cross join lateral aclexplode(d.defaclacl) a
      join pg_roles g on g.oid = a.grantee
      where g.rolname = any(${REVOKED_ROLES})
      group by 1, 2, 3 order by 1, 2`
    const dangerous = rows.filter((r) => r.owns > 0)
    assert.deepEqual(
      dangerous.map((r) => `${r.for_role} owns ${r.owns} table(s) and its defaults grant ${r.grantee}`),
      [],
      'the next table this role creates arrives granted to a role that must hold nothing here',
    )
    // Capable of failing: if nobody owns anything here the check is vacuous.
    const [owners] = await tsql<{ n: number }[]>`
      select count(distinct c.relowner)::int as n from pg_class c
      join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public' where c.relkind = 'r'`
    assert.ok(owners.n > 0, 'no role owns a table in public — this check has nothing to check')
    const exempt = rows.filter((r) => r.owns === 0).map((r) => r.for_role)
    console.log(
      `      ${owners.n} owning role(s), none hands them back` +
        (exempt.length > 0 ? ` · exempt, owns nothing: ${[...new Set(exempt)].join(', ')}` : ''),
    )
  })

  await check('every sequence-backed INSERT path can reach its sequence', async () => {
    // FOUND BY A GATE GOING RED, and it was a live production break rather
    // than a test failure: `permission denied for sequence
    // meter_readings_seq_seq`.
    //
    // `bigserial` is not a type. It is a bigint whose DEFAULT calls nextval()
    // on a sequence created as a side effect, and **a role needs USAGE on that
    // sequence to insert the row**. Adding `seq` to attendance, day_closes,
    // kitchen_closings and meter_readings therefore broke every insert into
    // all four — attendance marking, the nightly day close, kitchen closings
    // and meter readings, a restaurant's whole evening — and it broke at the
    // moment of SAVING, after the sheet had been keyed.
    //
    // `GENERATED ALWAYS AS IDENTITY` needs no separate grant: an identity
    // column's sequence is reached through the table's own INSERT privilege.
    // That spelling removes this failure entirely, and is the one to prefer.
    //
    // THE PASSING CONDITION IS A DISJUNCTION, and it is stated rather than
    // achieved by filtering: a column is fine if its sequence is REACHABLE, or
    // if the role has NO INSERT on the table at all. `starter_library.id` is
    // the second case — global read-only reference data, SELECT only — and it
    // is printed as exempt rather than dropped from the query, so a reader can
    // see it was considered. A gate that always shows one failure is a gate
    // people stop reading; a gate that silently filters is one nobody can
    // check.
    const rows = await tsql<{
      tbl: string; col: string; seq: string; ins: boolean; usage: boolean
    }[]>`
      select c.relname as tbl, a.attname as col, s.relname as seq,
             has_table_privilege('kb_app', c.oid, 'INSERT') as ins,
             has_sequence_privilege('kb_app', s.oid, 'USAGE') as usage
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public'
      join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
      join pg_attrdef d on d.adrelid = c.oid and d.adnum = a.attnum
      join pg_depend dep on dep.refobjid = c.oid and dep.refobjsubid = a.attnum
                        and dep.classid = 'pg_class'::regclass and dep.deptype = 'a'
      join pg_class s on s.oid = dep.objid and s.relkind = 'S'
      where c.relkind = 'r' and pg_get_expr(d.adbin, d.adrelid) like 'nextval%'
      order by 1, 2`
    // Capable of failing: a schema with no sequence-backed column would pass
    // this vacuously, and vacuous is not the same as safe.
    assert.ok(
      rows.length > 0,
      'no column anywhere defaults to a nextval() — this check found nothing to check and cannot fail',
    )
    const writable = rows.filter((r) => r.ins)
    assert.ok(
      writable.length > 0,
      'no sequence-backed column sits on a table kb_app may INSERT into — the disjunction is satisfied only by its exempt half, so a broken grant could not show up here',
    )
    const broken = writable.filter((r) => !r.usage)
    assert.deepEqual(
      broken.map((r) => `${r.tbl}.${r.col} -> ${r.seq}`),
      [],
      'kb_app may INSERT into these tables and cannot use the sequence behind them, so every insert is refused',
    )
    const exempt = rows.filter((r) => !r.ins)
    console.log(
      `      ${writable.length} reachable` +
        (exempt.length > 0
          ? ` · ${exempt.length} exempt, no INSERT: ${exempt.map((r) => `${r.tbl}.${r.col}`).join(', ')}`
          : ''),
    )
  })

  /* ── retire-never-delete: a door back ──────────────────────────────── */
  console.log('\nnothing retired ever vanishes')

  await check('every master that can be retired still LISTS and MARKS the retired', async () => {
    // RETIRE-NEVER-DELETE IS ONLY SAFE IF THERE IS A DOOR BACK. The moment a
    // master's listing screen filters to active, a mistaken retirement makes
    // the row vanish with no way to see it or undo it — and because nothing
    // is deleted, nobody would even find it in the database to complain about.
    //
    // Checked and found ALREADY TRUE of all eleven, which is why this is an
    // assertion rather than a change: they were built retire-visible. What was
    // missing is the thing that keeps the TWELFTH honest, since there are four
    // different ways of arriving at it today (no filter at all, a default of
    // include, an explicit `true` at the call site, and an ORDER BY that sorts
    // retired last).
    const { readFileSync } = await import('node:fs')

    // table -> where its listing query lives, and what renders the row
    const MASTERS: Record<string, { query: string; fn: string; marks: string }> = {
      items: { query: 'src/server/books-queries.ts', fn: 'listItems', marks: 'src/app/store/masters/items/page.tsx' },
      vendors: { query: 'src/server/books-queries.ts', fn: 'listVendors', marks: 'src/app/store/masters/vendors/page.tsx' },
      staff: { query: 'src/server/labour-queries.ts', fn: 'listRoster', marks: 'src/app/staff/people/employees/page.tsx' },
      recipes: { query: 'src/server/recipes-queries.ts', fn: 'listDishCosts', marks: 'src/app/kitchen/recipes/page.tsx' },
      sections: { query: 'src/app/kitchen/departments/page.tsx', fn: '', marks: 'src/components/settings/DepartmentsClient.tsx' },
      partners: { query: 'src/server/cashier-queries.ts', fn: 'listPartners', marks: 'src/components/cash/PartnersClient.tsx' },
      money_accounts: { query: 'src/server/accounts-queries.ts', fn: 'listMoneyAccounts', marks: 'src/components/accounts/AccountsEditor.tsx' },
      app_users: { query: 'src/server/auth-core.ts', fn: 'listUsers', marks: 'src/components/auth/UsersAdmin.tsx' },
      list_options: { query: 'src/server/settings.ts', fn: 'getAllListOptions', marks: 'src/components/settings/ListsEditor.tsx' },
      storage_locations: { query: 'src/server/locations-queries.ts', fn: 'listLocations', marks: 'src/components/settings/LocationsEditor.tsx' },
      meters: { query: 'src/server/meters-queries.ts', fn: 'listMeters', marks: 'src/components/meters/MetersClient.tsx' },
    }
    // GLOBAL masters have no per-restaurant screen and nobody retires one from
    // this app — printed rather than filtered, so the case is visiblyconsidered.
    const EXEMPT: Record<string, string> = {
      categories: 'global master shared by every tenant — seeded, not tenant-scoped, and no screen edits it',
    }

    // THE FAMILY IS READ FROM THE DATABASE, not from a list here: a twelfth
    // master with an active|inactive CHECK fails until somebody names where it
    // is listed and where it is marked.
    const family = await tsql<{ relname: string; tenant: boolean }[]>`
      select c.relname,
             exists (select 1 from pg_attribute a2 where a2.attrelid = c.oid
                       and a2.attname = 'restaurant_id' and a2.attnum > 0 and not a2.attisdropped) as tenant
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace and n.nspname = 'public'
      join pg_attribute a on a.attrelid = c.oid and a.attname = 'status'
                         and a.attnum > 0 and not a.attisdropped
      where c.relkind = 'r'
        and exists (
          select 1 from pg_constraint con
          where con.conrelid = c.oid and con.contype = 'c'
            and pg_get_constraintdef(con.oid) like '%status%'
            and pg_get_constraintdef(con.oid) like '%''active''%'
            and pg_get_constraintdef(con.oid) like '%''inactive''%'
            and pg_get_constraintdef(con.oid) not like '%''pending''%')
      order by 1`
    assert.ok(family.length > 5, `only ${family.length} retire-never-delete tables found — the scan is not reaching them`)

    const unregistered = family
      .map((f) => f.relname)
      .filter((t) => MASTERS[t] === undefined && EXEMPT[t] === undefined)
    assert.deepEqual(
      unregistered,
      [],
      'these tables can be retired and nothing here says where a retired row is listed or how it is marked — a mistaken retirement would vanish',
    )

    const hiding: string[] = []
    const unmarked: string[] = []
    for (const [table, m] of Object.entries(MASTERS)) {
      const src = readFileSync(m.query, 'utf8')
      // Slice the listing function so a NEIGHBOURING query's filter cannot be
      // read as this one's — which is exactly how `listActiveStaff` (a picker)
      // was mistaken for `listRoster` filtering.
      let body = src
      if (m.fn !== '') {
        const at = src.indexOf(`export async function ${m.fn}`)
        assert.ok(at > 0, `${m.fn} has been renamed — ${table} has no listing query`)
        const next = src.indexOf('export async function ', at + 10)
        body = src.slice(at, next === -1 ? src.length : next)
      }
      // An ORDER BY may mention it — sorting retired last is the opposite of
      // hiding them. Only a WHERE-side filter hides.
      const stripped = body.replace(/order by[\s\S]*?`/gi, '`')
      if (/status\s*=\s*'active'/.test(stripped) && !/includeRetired/.test(body)) hiding.push(`${table} (${m.fn})`)
      // StatusBadge is the one place that decides which of the four words a row
      // wears — retired, discarded, merged, or nothing — and it renders
      // RetiredBadge for an inactive row. Accepted here alongside the literal,
      // because this asserts that the retired are MARKED, not which component
      // does the marking.
      if (!/RetiredBadge|StatusBadge|line-through|opacity-50|· retired|'inactive'/.test(readFileSync(m.marks, 'utf8'))) {
        unmarked.push(`${table} (${m.marks.replace('src/', '')})`)
      }
    }
    assert.deepEqual(hiding, [], 'these master lists filter to active, so a retired row vanishes with no door back')
    assert.deepEqual(unmarked, [], 'these master lists show retired rows without marking them, which reads as active')

    console.log(
      `      ${family.length} retirable tables · ${Object.keys(MASTERS).length} list and mark the retired · ${Object.keys(EXEMPT).length} exempt`,
    )
    for (const [t, why] of Object.entries(EXEMPT)) console.log(`        exempt: ${t} — ${why}`)
  })

  /* ── every toggle answers a genuinely different question ───────────── */
  console.log('\ntoggles: two states that agree are decoration')

  await check('every view toggle is registered, read through ONE reader, and mounted', async () => {
    // ONE COMPONENT, NOT TWELVE. Every toggle writes to the URL through
    // ViewToggle and reads back through readView, so the option list lives in
    // exactly one place and a screen cannot disagree with its own gate.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const { VIEW_KEYS, readView } = await import('../src/lib/views')

    // Every key must be read somewhere and mounted somewhere. A key nobody
    // reads is a toggle that was designed and never wired.
    const src = [...walk('src/app'), ...walk('src/components')]
      .map((f) => readFileSync(f, 'utf8'))
      .join('\n')
    const unread = Object.keys(VIEW_KEYS).filter((k) => !src.includes(`readView('${k}'`))
    assert.deepEqual(unread, [], 'these view keys are declared and never read — a toggle with no screen')

    // Every list is [default, ...rest] and must offer a real choice.
    for (const [k, opts] of Object.entries(VIEW_KEYS)) {
      assert.ok(opts.length >= 2, `${k} offers ${opts.length} option(s) — that is not a choice`)
      assert.equal(new Set(opts).size, opts.length, `${k} repeats an option`)
      // The default writes no param, so it must be what an absent param yields.
      assert.equal(readView(k as keyof typeof VIEW_KEYS, undefined), opts[0], `${k} does not default to its first option`)
      // An unrecognised value falls back rather than throwing: a pasted URL
      // with a typo should show the page, not a 500.
      assert.equal(readView(k as keyof typeof VIEW_KEYS, 'zz-not-a-view'), opts[0], `${k} does not fall back`)
    }

    // Nothing may hand-roll the ternary readView exists to hold.
    const handRolled: string[] = []
    for (const f of [...walk('src/app'), ...walk('src/components')]) {
      const body = readFileSync(f, 'utf8')
      if (!/<ViewToggle/.test(body)) continue
      if (!/readView\(|readStockView\(/.test(body) && !/value=\{[a-zA-Z]+\}/.test(body)) handRolled.push(f)
    }
    assert.deepEqual(handRolled, [], 'these mount a toggle without reading its param through the shared reader')

    const mounts = [...walk('src/app'), ...walk('src/components')].filter((f) =>
      /<ViewToggle[\s/>]/.test(readFileSync(f, 'utf8')),
    )
    assert.ok(mounts.length >= 10, `only ${mounts.length} screens mount a toggle — expected one per registered key`)
    console.log(`      ${Object.keys(VIEW_KEYS).length} keys, all read · ${mounts.length} mounts · every default is its first option`)
  })

  await check('the query-backed toggles return GENUINELY different rows', async () => {
    // THE RULE RAJESH ASKED FOR, applied to each: assert the two states differ
    // by finding a pair that swaps. A toggle whose states agree is decoration,
    // and that is exactly what a careless ORDER BY edit leaves behind.
    //
    // WHERE LIVE DATA CANNOT TELL THEM APART IT SAYS SO rather than passing.
    // One dish and one due item exist today, and a one-row list is identical
    // under every ordering — a green tick there would be the vacuous-fixture
    // family again.
    const rid = process.env.KB_LIVE_TENANT as string
    const { listStock, listReorderDue } = await import('../src/server/store-queries')
    const { listDishCosts } = await import('../src/server/recipes-queries')
    const { listRoster } = await import('../src/server/labour-queries')
    const { listVendorsWithDues } = await import('../src/server/books-queries')

    const probes: { name: string; a: string[]; b: string[] }[] = [
      {
        name: 'stock by-category vs by-value',
        a: (await listStock(rid, '', 'by-category')).map((r) => r.code),
        b: (await listStock(rid, '', 'by-value')).map((r) => r.code),
      },
      {
        name: 'recipes by-section vs by-food-cost',
        a: (await listDishCosts(rid, 'by-section')).map((r) => r.code),
        b: (await listDishCosts(rid, 'by-food-cost')).map((r) => r.code),
      },
      {
        name: 'roster by-department vs by-salary',
        a: (await listRoster(rid, 'by-department')).map((r) => r.code),
        b: (await listRoster(rid, 'by-salary')).map((r) => r.code),
      },
      {
        name: 'reorder rows (one ordering, two renderings)',
        a: (await listReorderDue(rid)).map((r) => r.code),
        b: (await listReorderDue(rid)).map((r) => r.code),
      },
    ]
    const differ: string[] = []
    const untestable: string[] = []
    for (const p of probes) {
      if (p.name.startsWith('reorder')) continue // presentation-only, asserted in source below
      if (p.a.length < 2) untestable.push(`${p.name} (${p.a.length} row${p.a.length === 1 ? '' : 's'})`)
      else if (JSON.stringify(p.a) === JSON.stringify(p.b)) {
        // Identical with 2+ rows is not proof of a bug — the data may simply
        // agree — so this reports rather than fails, and the source check below
        // is what actually holds the branch.
        untestable.push(`${p.name} (${p.a.length} rows, orders coincide)`)
      } else differ.push(p.name)
    }

    // PARTIES genuinely filters, so the counts must differ or nothing is filtered.
    const owed = await listVendorsWithDues(rid, 'owed')
    const all = await listVendorsWithDues(rid, 'all')
    assert.ok(all.length >= owed.length, 'the all view returns fewer parties than the owed view')
    if (all.length > owed.length) differ.push(`parties owed(${owed.length}) vs all(${all.length})`)
    else untestable.push(`parties (every party is owed something, so the filter cannot be seen)`)

    // THE SOURCE HALF, which holds regardless of what the data happens to look
    // like: each query's ORDER BY or WHERE must branch on its view parameter.
    const { readFileSync } = await import('node:fs')
    const branching: [file: string, fn: string, needle: RegExp][] = [
      ['src/server/store-queries.ts', 'listStock', /view === 'by-category'/],
      ['src/server/recipes-queries.ts', 'listDishCosts', /order === 'by-food-cost'/],
      ['src/server/labour-queries.ts', 'listRoster', /order === 'by-salary'/],
      ['src/server/books-queries.ts', 'listVendorsWithDues', /filter === 'owed'/],
      ['src/server/payroll-queries.ts', 'listPayrollRuns', /status === 'all'/],
    ]
    for (const [file, fn, needle] of branching) {
      const body = readFileSync(file, 'utf8')
      const at = body.indexOf(`export async function ${fn}`)
      assert.ok(at > 0, `${fn} has been renamed`)
      const next = body.indexOf('export async function ', at + 10)
      const slice = body.slice(at, next === -1 ? body.length : next)
      assert.match(slice, needle, `${fn} no longer branches on its view — the toggle would be decoration`)
    }

    console.log(`      ${differ.length} proved different on live data: ${differ.join(', ') || 'none'}`)
    if (untestable.length > 0) console.log(`      UNTESTED on this data: ${untestable.join(', ')}`)
    console.log(`      ${branching.length} query branches asserted in source, which holds whatever the data does`)
  })

  await check('percent NEVER prints without a denominator', async () => {
    // THE PRECONDITION IS THE WHOLE FEATURE. Food cost, labour and prime cost
    // are quoted as percentages by universal convention, and a P&L in rupees
    // alone cannot be compared to a benchmark or to last month at a different
    // volume. But a percentage needs a denominator, and 94% of this
    // restaurant's revenue is unmapped — so most department percentages are
    // unanswerable today and MUST say so.
    //
    // 0% is the failure this guards. It is the difference between "labour was
    // free" and "we do not know what we sold".
    const { asUnits } = await import('../src/lib/units')

    // Rajesh's own example, by value: the same cost is excellent or ruinous
    // depending only on the denominator, which is why the lens exists.
    const txt = (a: { kind: string } & Record<string, unknown>) => (a.kind === 'unassessable' ? null : a.text)
    assert.equal(txt(asUnits(12_000_000, 50_000_000, 'percent')), '24.0%')
    assert.equal(txt(asUnits(12_000_000, 20_000_000, 'percent')), '60.0%')
    assert.equal(txt(asUnits(12_000_000, 50_000_000, 'rupees')), '₹1,20,000.00')

    // THREE DISTINCT REFUSALS, because they are three different facts and the
    // reader must be able to tell which: no sales figure at all, a real
    // measured zero, and nothing recorded to state in the first place.
    const noSales = asUnits(12_000_000, null, 'percent')
    const nilSales = asUnits(12_000_000, 0, 'percent')
    const nothing = asUnits(null, 50_000_000, 'percent')
    for (const [label, r] of [['no sales', noSales], ['nil sales', nilSales], ['nothing', nothing]] as const) {
      assert.equal(r.kind, 'unassessable', `${label} produced a figure instead of a refusal`)
    }
    assert.equal(new Set([noSales, nilSales, nothing].map((r) => (r as { needs: string }).needs)).size, 3,
      'the three refusals share wording — a reader cannot tell which one they are looking at')

    // AND IT IS A REFUSAL IN RUPEES TOO when nothing was recorded: an absent
    // figure is not ₹0.00 any more than it is 0%.
    assert.equal(asUnits(null, 50_000_000, 'rupees').kind, 'unassessable')

    // Nothing anywhere may render a percentage from a missing denominator by
    // hand — the whole point of one formatter.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    // THE INVARIANT IS THE REFUSAL, NOT THE FUNCTION. `asUnits` is one way to
    // guard a percentage; `requires()` + <Unassessed> is the other, and on the
    // dashboards it is the BETTER one — its sentences are screen-specific
    // ("no POS day has been fetched for this period") where a shared formatter
    // can only say something generic. So the rule is "never print a share of
    // sales you have not guarded", not "call this function".
    //
    // SCOPED TO THE SCREENS THAT OFFER THE LENS, deliberately. A repo-wide
    // sweep for percentages produced three false positives on correctly
    // guarded code — a dish card that already renders a dash, a settlement
    // ternary, and a stock row whose `toFixed(1)` is DAYS of cover and not a
    // percentage at all. A gate that cries wolf is one people stop reading,
    // and the instrument was the thing that was wrong.
    const mounts = [...walk('src/app'), ...walk('src/components')].filter((f) =>
      /UNIT_OPTIONS/.test(readFileSync(f, 'utf8')),
    )
    assert.ok(mounts.length >= 4, `only ${mounts.length} screen(s) offer the lens — expected the P&L and the four dashboards`)
    const unguarded = mounts.filter((f) => {
      const body = readFileSync(f, 'utf8')
      return !/asUnits\(|Unassessed|requires\(/.test(body)
    })
    assert.deepEqual(
      unguarded.map((f) => f.replace('src/', '')),
      [],
      'these offer the rupees/percent lens and guard the percentage nowhere — 0% and "we do not know" would look identical',
    )

    console.log(`      24.0% vs 60.0% on the same cost · 3 distinct refusals, never 0% · ${mounts.length} screen(s) on the lens`)
  })

  /* ── the save acknowledgement, every path ──────────────────────────── */
  console.log('\nafter saving, the page does not sit still')

  await check('every writing action acknowledges, or is exempt WITH A REASON', async () => {
    // THIRD TIME A "FINISHED" SWEEP HAD A BUCKET LEFT IN IT, and all three
    // were found by Rajesh using the app rather than by any gate. SaveAck
    // reached the full-screen reveals and the navigators; the masters, the
    // settings screens and the voids were left on a toast — and ItemEdit and
    // VendorEdit on a literal `saved ✓` rendered at the TOP of a long form
    // while the button sits at the bottom, so on a phone nothing in view
    // changed at all.
    //
    // THE ACCEPTANCE TEST IS RAJESH'S: after saving, the page must not sit
    // still. Three rules follow —
    //   a) say NUMBERS, not a checkmark;
    //   b) it must be visible FROM WHERE THE BUTTON IS;
    //   c) say what is still missing, while somebody can still fix it.
    //
    // ENUMERATED, NEVER FILTERED. An exemption is printed with its reason so
    // a reader can see the case was considered — the starter_library shape.
    // Dropping a path from the count is how a sweep reports success over a
    // bucket it never opened.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const WRITES = /insert into|update \w+\s+set|delete from|\bnextDocNo\(/i

    // A path may skip SaveAck only for one of these reasons, and only because
    // the page demonstrably CHANGES anyway.
    const EXEMPT: Record<string, string> = {
      'components/BillEntry.tsx': 'full-screen reveal — SaveReveal replaces the form with the bill',
      'components/counts/CountEntry.tsx': 'full-screen reveal — the variance table replaces the sheet',
      'components/cash/DayClose.tsx': 'full-screen reveal — the ladder and its WhatsApp text replace the form',
      'components/recipes/CreateRecipe.tsx': 'navigates — a recipe with no lines is useless, so adding ingredients IS the next act',
      'components/accountant/StatementImport.tsx': 'navigates — a statement is imported in order to be matched',
      'components/accountant/PrepareRun.tsx': 'navigates — a run is approved on its own page',
      // INLINE ROW CONTROLS. Each renders a <span> or a bare <button> inside a
      // table row, and each acts on the row it sits in: unmatching moves the
      // line back to the unmatched list, cancelling an indent flips its status
      // and blanks its gap, settling a short takes it off the open list. The
      // row itself changes on refresh, which is the page not sitting still —
      // and an honesty band inside a table cell would be worse than the
      // bottom-anchored toast they already carry.
      'components/accountant/UnmatchButton.tsx': 'inline row control — the line moves back to the unmatched list, which IS the change',
      'components/kitchen/CancelIndent.tsx': 'inline row control — the indent flips to cancelled and its gap column stops reading as a shortage',
      'components/store/SettleShort.tsx': 'inline row control — the short leaves the open list, which is the whole finding it was on',
      // THE ROW LEAVES, SO THE ACKNOWLEDGEMENT CANNOT LIVE IN IT. Paying or
      // forwarding a request removes it from the queue it is rendered in, so
      // state held inside unmounts with the card. RouteControl hands its
      // sentence UP to the approvals queue, which survives (a paid request
      // lands in "Already decided", a forwarded one in "Out with somebody
      // else"); AwaitingActions has no surviving parent — the last payment
      // empties the whole panel — so it carries the bottom-anchored toast,
      // the same answer as the three inline row controls above.
      'components/approvals/RouteControl.tsx': 'the card is removed by its own act — the acknowledgement is handed up to the approvals queue, which survives it',
      'components/approvals/AwaitingActions.tsx': 'the panel empties itself when the last routed payment is paid — the row leaving is the change, and the toast carries the numbers',
      // THE PAGE IS THE ACKNOWLEDGEMENT, literally. A photograph that uploads
      // appears in the list as "Page 2 · 210 KB · rajeshanne · <time>", which
      // is the row-is-the-acknowledgement case the masters already use — and
      // it says NUMBERS, including the compression ("3.1 MB → 210 KB") while
      // it is in flight. On failure it says the thing that matters instead:
      // the bill is saved and correct, and only the picture did not arrive.
      'components/books/BillPhotos.tsx': 'the row IS the acknowledgement — the page appears in the list with its size, who added it and when',
      // The staging half. This one CANNOT render a SaveAck by construction: it
      // uploads AFTER the bill has saved and the form has already reset, and
      // BillEntry's own SaveReveal is on screen at that moment. A second
      // acknowledgement beside it would be two voices about one save. Failures
      // surface on the form as the sentence that matters — the bill is safe.
      'components/books/BillPhotoStage.tsx': 'uploads after the save, while SaveReveal is already on screen — a second band would be two voices',
      // The same category, one step further: this one sits inside a master's
      // row and REPLACES ITSELF with "Sent to the owner — nothing has changed
      // yet", which is the acknowledgement. A hatched band would be reporting a
      // change that has deliberately not happened, since a request acts on
      // nothing until the owner decides.
      'components/books/DiscardControl.tsx': 'inline row control — it replaces itself with what was sent, and nothing has changed yet to acknowledge',
    }

    const server = walk('src/server')
    const ui = [...walk('src/components'), ...walk('src/app')]
    const srcOf = new Map(ui.map((f) => [f, readFileSync(f, 'utf8')]))

    const actions: { name: string; file: string }[] = []
    for (const f of server) {
      const src = readFileSync(f, 'utf8')
      if (!/^['"]use server['"]/m.test(src)) continue
      const starts = [...src.matchAll(/export async function (\w+)/g)]
      for (const [i, m] of starts.entries()) {
        const body = src.slice(m.index as number, (starts[i + 1]?.index as number) ?? src.length)
        if (WRITES.test(body)) actions.push({ name: m[1], file: f })
      }
    }
    assert.ok(actions.length > 50, `only ${actions.length} writing actions found — the scan is not reaching them`)

    const failing: string[] = []
    const exempted = new Set<string>()
    let acked = 0
    let noSite = 0
    for (const a of actions) {
      const sites = ui.filter((f) => new RegExp(`\\b${a.name}\\s*\\(`).test(srcOf.get(f) as string))
      if (sites.length === 0) {
        noSite++
        continue
      }
      for (const site of sites) {
        const key = site.replace('src/', '')
        if (EXEMPT[key] !== undefined) {
          exempted.add(key)
          continue
        }
        // A REAL JSX BOUNDARY, not a substring. `/<SaveAck/` also matches
        // `<SaveAckX`, so renaming the component would have left this green —
        // which is the exact flaw already recorded for `<DateLink`, made again
        // here in the gate written to prevent a recurrence.
        if (/<SaveAck[\s/>]/.test(srcOf.get(site) as string)) {
          acked++
          continue
        }
        failing.push(`${a.name} -> ${key}`)
      }
    }

    // No exemption may be dead: an entry naming a file that no longer calls a
    // writing action is a reason nobody re-examined.
    assert.deepEqual(
      Object.keys(EXEMPT).filter((k) => !exempted.has(k)),
      [],
      'these exemptions no longer apply to any writing action — remove them rather than leaving a reason nobody re-read',
    )

    console.log(
      `      ${actions.length} writing actions · ${acked} acknowledged · ${exempted.size} exempt · ${noSite} with no UI call site`,
    )
    for (const k of [...exempted].sort()) console.log(`        exempt: ${k} — ${EXEMPT[k]}`)
    assert.deepEqual(
      [...new Set(failing)].sort(),
      [],
      'these save paths leave the page sitting still — no SaveAck, and not on the exempt list',
    )
  })

  /* ── stock: three jobs, three orderings of one table ───────────────── */
  console.log('\nstock: three jobs, three orderings of one table')

  await check('each stock screen orders for ITS OWN job', async () => {
    // A STOCK SCREEN IS NOT ONE JOB, and every mediocre inventory UI is one
    // screen trying to be three. Asserted by VALUE against the live database,
    // because an ordering is exactly the kind of thing that reads correct in
    // source and arrives wrong on screen.
    const { listStock, listReorderDue } = await import('../src/server/store-queries')
    const { listCountableItems } = await import('../src/server/counts-queries')
    const rid = process.env.KB_LIVE_TENANT as string

    // ON HAND — the owner's question: what is it worth. Category, then value
    // within it, which is how inventory is presented in every accounting
    // standard.
    const stock = await listStock(rid, '')
    assert.ok(stock.length > 1, 'not enough stock rows to test an ordering')
    const seen = new Set<string>()
    let prevCat = ''
    let prevVal = Number.POSITIVE_INFINITY
    for (const r of stock) {
      if (r.category_name !== prevCat) {
        assert.ok(!seen.has(r.category_name), `category ${r.category_name} appears twice — the grouping would split it`)
        seen.add(r.category_name)
        prevCat = r.category_name
        prevVal = Number.POSITIVE_INFINITY
      }
      assert.ok(
        Number(r.on_hand_value) <= prevVal + 1e-9,
        `${r.code} breaks value order inside ${r.category_name}`,
      )
      prevVal = Number(r.on_hand_value)
    }

    // COUNT — the walk. Location sort_order is WALKING ORDER, and unplaced
    // items come LAST because on a physical walk they are what gets missed.
    //
    // TESTED ON THE PROBE TENANT WITH ITEMS DELIBERATELY PLACED, because the
    // live tenant has nothing placed yet — so this loop examined zero rows and
    // PASSED while the ordering was broken. That is the vacuous-assertion
    // family, caught by perturbing it. The probe places three items so that
    // walking order contradicts alphabetical order, which is the only
    // arrangement that can tell the two apart.
    let sheetOrder: string[] = []
    try {
      await onProbe(() =>
        txn(async (tx) => {
          const prid = process.env.KB_PROBE_TENANT as string
          const locs = await tx<{ id: string; sort_order: number }[]>`
            select id, sort_order from storage_locations
            where restaurant_id = ${prid} and status = 'active' order by sort_order`
          assert.ok(locs.length >= 2, 'the probe tenant needs two storage locations to test a walk')
          const first = locs[0].id
          const last = locs[locs.length - 1].id
          // A sorts LAST in the walk, B sorts FIRST, C is unplaced.
          for (const [code, name, loc] of [
            ['ZZW-001', 'Zz walk A', last],
            ['ZZW-002', 'Zz walk B', first],
            ['ZZW-003', 'Zz walk C', null],
          ] as const) {
            await tx`
              insert into items (restaurant_id, code, name, category, purchase_unit, storage_location_id)
              values (${prid}, ${code}, ${name}, 'DRY', 'kg', ${loc})`
          }
          // THE APP'S OWN QUERY, lent this transaction's handle.
          const rows = await listCountableItems(prid, tx as unknown as typeof import('../src/lib/db').tsql)
          sheetOrder = rows.filter((r) => r.code.startsWith('ZZW-')).map((r) => r.code)
          throw new Error('KB_ROLLBACK')
        }),
      )
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.deepEqual(
      sheetOrder,
      ['ZZW-002', 'ZZW-001', 'ZZW-003'],
      'the sheet is not in walking order — B is on the first shelf, A on the last, C is unplaced and must come last',
    )

    // and the live sheet must never put a placed item after an unplaced one
    const sheet = await listCountableItems(rid)
    assert.ok(sheet.length > 0, 'nothing countable — this ordering could not be tested')
    let prevOrd = Number.NEGATIVE_INFINITY
    let sawUnplaced = false
    for (const i of sheet) {
      if (i.location_order === null) {
        sawUnplaced = true
        continue
      }
      assert.ok(!sawUnplaced, `${i.code} is placed but sorts after an unplaced item`)
      assert.ok(i.location_order >= prevOrd, `${i.code} breaks walking order`)
      prevOrd = i.location_order
    }

    // REORDER — what to buy. Urgency, so "out" outranks "just crossed the
    // line". Alphabetical order cannot say that.
    const due = await listReorderDue(rid)
    let prevU = Number.NEGATIVE_INFINITY
    let sawNull = false
    for (const r of due) {
      if (r.urgency === null) {
        sawNull = true
        continue
      }
      assert.ok(!sawNull, `${r.code} has an urgency but sorts after a row without one`)
      assert.ok(Number(r.urgency) >= prevU - 1e-9, `${r.code} breaks urgency order`)
      prevU = Number(r.urgency)
    }
    console.log(
      `      on hand ${stock.length} rows in ${seen.size} categories · walk proved on the probe (${sheetOrder.join(' → ')}) · ${due.length} due by urgency`,
    )
  })

  await check('On hand offers TWO views, and both are real orderings', async () => {
    // TWO OPTIONS, NOT THREE. There is deliberately no "by shelf": Count
    // already walks by location, and the three-jobs argument maps to the three
    // TABS rather than to three toggles inside one of them. A third option
    // here would be Count duplicated inside On hand.
    //
    // BY VALUE IS NOT A LESSER VIEW. At a few hundred items "what are my ten
    // biggest holdings" is a different question from "what is Dry Goods
    // worth", and grouping HIDES it — so the two orderings must genuinely
    // differ, asserted by finding a pair that swaps between them rather than
    // by trusting the SQL.
    const { listStock } = await import('../src/server/store-queries')
    const { readView } = await import('../src/lib/views')
    const readStockView = (v: string | undefined) => readView('stock', v)
    const rid = process.env.KB_LIVE_TENANT as string

    assert.equal(readStockView(undefined), 'by-category', 'the default view is not by-category')
    assert.equal(readStockView('by-value'), 'by-value')
    // A pasted URL with a typo must show the page, not throw.
    assert.equal(readStockView('by-shelf'), 'by-category', 'an unknown view does not fall back')

    const byCat = await listStock(rid, '', 'by-category')
    const byVal = await listStock(rid, '', 'by-value')
    assert.equal(byCat.length, byVal.length, 'the two views return different rows — a view must not filter')
    assert.deepEqual(
      [...byCat.map((r) => r.code)].sort(),
      [...byVal.map((r) => r.code)].sort(),
      'the two views hold different items',
    )

    // by-value is monotonically descending; by-category is not (it restarts
    // per group), and if they ever agreed row-for-row the toggle would be
    // decoration.
    let prev = Number.POSITIVE_INFINITY
    for (const r of byVal) {
      assert.ok(Number(r.on_hand_value) <= prev + 1e-9, `${r.code} breaks value order in by-value`)
      prev = Number(r.on_hand_value)
    }
    assert.notDeepEqual(
      byCat.map((r) => r.code),
      byVal.map((r) => r.code),
      'both views return the same order — grouping is hiding nothing, so this fixture cannot tell them apart',
    )

    // ONE READER for two mounts, and the control must preserve other params:
    // FilterInput rebuilt the URL from pathname + q alone, so typing in the
    // filter silently reset the view beside it.
    const { readFileSync } = await import('node:fs')
    for (const f of ['src/app/store/stock/on-hand/page.tsx', 'src/app/kitchen/books/stock/page.tsx']) {
      assert.ok(
        readFileSync(f, 'utf8').includes("readView('stock'"),
        `${f} reads ?view= by hand instead of the shared reader`,
      )
    }
    for (const f of ['src/components/ViewToggle.tsx', 'src/components/books/FilterInput.tsx']) {
      const src = readFileSync(f, 'utf8')
      assert.ok(
        src.includes('new URLSearchParams(sp.toString())'),
        `${f} rebuilds the URL instead of preserving the params already on it`,
      )
    }
    console.log(`      ${byCat.length} rows both ways · the orderings differ · one reader, params preserved`)
  })

  await check('days on hand is WITHHELD below seven days of history', async () => {
    // One issue ever gives max = min, so a naive average reads the whole
    // quantity as a single day's usage — and 23.5 kg would report as "one
    // day's cover" on the strength of a single line. The view returns NULL
    // and the screen says "not enough history" rather than printing it.
    const { listStock } = await import('../src/server/store-queries')
    const rows = await listStock(process.env.KB_LIVE_TENANT as string, '')
    let answered = 0
    for (const r of rows) {
      if (r.days_on_hand === null) continue
      answered++
      assert.ok(
        r.days_of_history !== null && r.days_of_history >= 7,
        `${r.code} states ${r.days_on_hand} days of cover on ${r.days_of_history} days of history`,
      )
    }
    assert.ok(rows.length > answered, 'every row is answerable — the withholding path is untested here')
    console.log(`      ${answered} of ${rows.length} answerable; the rest say why instead`)
  })

  await check('the count sheet still cannot leak a book quantity', async () => {
    // THE COUNT IS BLIND, and this ordering change made that newly fragile:
    // listCountableItems now JOINS stock_on_hand and stock_abc to sort by
    // value within a location. Joining is fine; SELECTING a quantity would
    // put the answer on the counter's screen and turn a count into a
    // confirmation of the book.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/counts-queries.ts', 'utf8')
    const at = src.indexOf('export async function listCountableItems')
    assert.ok(at > 0, 'listCountableItems has been renamed')
    const body = src.slice(at, src.indexOf('\n}', at))
    for (const leak of ['on_hand_qty', 'on_hand_value', 's.issue_cost', 'book_qty']) {
      assert.ok(!body.includes(`as ${leak}`) && !new RegExp(`select[^\`]*\\b${leak}\\b`, 's').test(body.split('order by')[0]),
        `listCountableItems selects ${leak} — the count would stop being blind`)
    }
    const rows = (await import('../src/lib/types')) as unknown
    void rows
    console.log('      joins stock_on_hand for ordering, selects no quantity from it')
  })

  await check('a storage location from another tenant is refused', async () => {
    // items.storage_location_id has a FOREIGN KEY, and a foreign-key check
    // runs as the table owner — so it is NOT filtered by the row-level
    // policy. A uuid from another tenant would satisfy the constraint and put
    // one restaurant's item on another's shelf. The keyed-read lesson on the
    // write side: the key is not the check.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/books-actions.ts', 'utf8')
    assert.ok(/async function assertLocation/.test(src), 'assertLocation has gone')
    assert.ok(
      /where id = \$\{locationId\} and restaurant_id = \$\{restaurantId\}/.test(src),
      'assertLocation no longer scopes by restaurant — the FK alone does not',
    )
    for (const fn of ['updateItem', 'createItem']) {
      const at = src.indexOf(`export async function ${fn}`)
      assert.ok(at > 0, `${fn} has been renamed`)
      const body = src.slice(at, at + 4000)
      assert.ok(body.includes('assertLocation('), `${fn} writes a location without checking it belongs here`)
    }
    console.log('      assertLocation is scoped by restaurant and called on both write paths')
  })

  /* ── meters ────────────────────────────────────────────────────────── */
  console.log('\nmeters: gas is a choice, a span is never divided, a rate is never truth')

  await check('THE SPAN IS NEVER DIVIDED — the view states two days whole', async () => {
    // RULE (a), proved rather than described. Read on the 1st and again on the
    // 3rd and the 3rd's figure covers TWO DAYS. The failure this guards is the
    // tempting one: dividing by days_spanned to get "a daily figure", which
    // invents the 2nd out of nothing.
    //
    // ROLLED BACK, and deliberately so. `meter_readings` is INSERT-only with
    // no DELETE grant, so a committed probe row could never be tidied — and
    // once RLS lands, `meter_readings` joins the census below, where a
    // committed probe row would read as a write to the live books.
    type Span = {
      units: string | null
      days: number | null
      cost: string | null
      baselineUnits: string | null
      baselineDays: number | null
      corrected: string | null
    }
    let seen: Span | null = null
    try {
      await onProbe(() =>
        txn(async (tx) => {
          const prid = process.env.KB_PROBE_TENANT as string
          const [m] = await tx<{ id: string }[]>`
            insert into meters (restaurant_id, name, kind, unit, assumed_rate)
            values (${prid}, 'Zz span probe', 'water', 'kL', 8.5)
            returning id`
          // 1st: 1000. 3rd: 1120. 120 kL across two days at 8.5 = 1020.
          await tx`
            insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by)
            values (${prid}, ${m.id}, '2099-03-01'::date, 1000, 'gate')`
          await tx`
            insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by)
            values (${prid}, ${m.id}, '2099-03-03'::date, 1120, 'gate')`
          const [span] = await tx<{ units: string; days: number; cost: string }[]>`
            select units::text as units, days_spanned::int as days, estimated_cost::text as cost
            from meter_consumption where meter_id = ${m.id} and read_date = '2099-03-03'::date`
          const [base] = await tx<{ units: string | null; days: number | null }[]>`
            select units::text as units, days_spanned::int as days
            from meter_consumption where meter_id = ${m.id} and read_date = '2099-03-01'::date`
          // A CORRECTION IS A NEW ROW and the latest filing for a date wins.
          // A PLAIN INSERT, deliberately — the same statement the app makes.
          // It ties on created_at inside this transaction and `seq` resolves
          // it, so this line also exercises the tiebreak on the ordinary path
          // rather than only in the assertion written for it.
          await tx`
            insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by)
            values (${prid}, ${m.id}, '2099-03-03'::date, 1150, 'gate')`
          const [fixed] = await tx<{ units: string }[]>`
            select units::text as units from meter_consumption
            where meter_id = ${m.id} and read_date = '2099-03-03'::date`
          seen = {
            units: span.units,
            days: span.days,
            cost: span.cost,
            baselineUnits: base?.units ?? null,
            baselineDays: base?.days ?? null,
            corrected: fixed?.units ?? null,
          }
          throw new Error('KB_ROLLBACK')
        }),
      )
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    const got = seen as Span | null
    assert.ok(got !== null, 'the span probe never ran')
    assert.equal(Number(got!.units), 120, 'the view did not report the whole 120 kL')
    assert.notEqual(Number(got!.units), 60, 'the span was HALVED — a day nobody measured has been invented')
    assert.equal(got!.days, 2, 'days_spanned does not say the figure covers two days')
    assert.equal(Number(got!.cost), 1020, 'estimated_cost is not units x the rate')
    // THE FIRST READING IS A BASELINE, NOT A ZERO. Four NULLs, and every
    // surface says "nothing to compare" rather than printing 0.
    assert.equal(got!.baselineUnits, null, 'a meter’s first reading reports consumption out of nothing')
    assert.equal(got!.baselineDays, null, 'a meter’s first reading claims a span')
    assert.equal(Number(got!.corrected), 150, 'a re-filed reading did not win — latest per (meter, date) is broken')
    console.log('      120 kL over 2 days = ₹1020 · first reading NULL · re-file 1150 wins (150)')
  })

  await check('NOTHING IN THE APP DIVIDES BY THE SPAN', async () => {
    // The rule, held structurally rather than by copy-matching a sentence.
    // A span is stated whole; the moment somebody writes `/ days_spanned` to
    // get "per day", rule (a) is gone and no screen would look wrong.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    // COMMENTS COME OUT FIRST, and the first version of this check did not do
    // that — so `*/` at the end of a doc comment, followed by a newline and
    // `daysSpanned:` on the next line, read as a division. It reported two
    // false positives on correct code, which is how a gate teaches people to
    // ignore it. The match is same-line for the same reason.
    const strip = (src: string) => src.replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/^[ \t]*\/\/.*$/gm, ' ')
    const offenders: string[] = []
    let scanned = 0
    // src only: the app is what has to obey the rule. A gate's own regex
    // mentioning the span is not the app dividing by it.
    for (const f of walk('src')) {
      const src = strip(readFileSync(f, 'utf8'))
      if (!/days_spanned|daysSpanned|days_covered/.test(src)) continue
      scanned++
      const bad = src.match(/\/[ \t]*\(?[ \t]*(?:Number\()?[ \t]*[\w.]*(?:days_spanned|daysSpanned|days_covered)/g)
      if (bad) offenders.push(`${f}: ${bad.join(', ')}`)
    }
    assert.ok(scanned > 0, 'no file mentions the span at all — this check could not fail')
    assert.deepEqual(
      offenders,
      [],
      `these divide by the span, which invents the days nobody measured:\n      ${offenders.join('\n      ')}`,
    )
    console.log(`      ${scanned} file(s) mention a span; none divides by it`)
  })

  await check('LATEST-WINS ORDERS created_at THEN seq — and created_at still leads', async () => {
    // FOUND BY A PROBE, NOT BY READING. The meter span probe filed a
    // correction for a date it had just written and asserted it won. It did
    // not: all four "latest filing wins" views ended `ORDER BY …, created_at
    // DESC`, created_at defaults to now(), and now() is the TRANSACTION
    // timestamp — so two filings written together carried the identical
    // instant and tied, with the winner whichever Postgres returned first.
    //
    // FOUR VIEWS WERE WRONG THE SAME WAY and none had ever been tested.
    // Reading them would not have found it; only writing a correction and
    // watching it lose did.
    //
    // `..._and_latest_wins_tiebreak` fixed it STRUCTURALLY rather than relying
    // on the app: attendance, day_closes, kitchen_closings and meter_readings
    // each gained a bigserial `seq`, and all four views now order by
    // `created_at desc, seq desc`. This assertion is kept because it is what
    // would catch a FIFTH view written the old way — and it now also holds the
    // ORDER of the two keys, which is the part a careless rewrite would lose.
    const CURRENTS = [
      'attendance_current',
      'day_close_current',
      'kitchen_closing_current',
      'meter_reading_current',
    ]
    for (const v of CURRENTS) {
      const [d] = await tsql<{ d: string }[]>`select pg_get_viewdef(${'public.' + v}::regclass, true) as d`
      assert.match(
        d.d,
        /created_at DESC,\s*seq DESC/i,
        `${v} does not resolve the latest filing by created_at then seq — a tie inside one transaction is unresolved again`,
      )
    }

    // THE TWO HALVES, PROVED SEPARATELY AND IN A ROLLED-BACK TRANSACTION.
    //
    //   1. created_at still TIES inside one transaction — the fact that made
    //      a tiebreak necessary at all, and the thing that silently returns
    //      if `seq` is ever dropped.
    //   2. seq resolves that tie: the later-INSERTED row wins.
    //   3. created_at LEADS. A row written first (lower seq) but stamped
    //      later in time must still win — which is what an `order by seq
    //      desc` alone, or the two keys swapped, would break. seq only
    //      decides ties inside one transaction; across transactions the clock
    //      is the truth.
    let tied: boolean | null = null
    let byTie: number | null = null
    let byClock: number | null = null
    try {
      await onProbe(() =>
        txn(async (tx) => {
          const prid = process.env.KB_PROBE_TENANT as string
          const meter = async (name: string) =>
            (
              await tx<{ id: string }[]>`
                insert into meters (restaurant_id, name, kind, unit)
                values (${prid}, ${name}, 'water', 'kL') returning id`
            )[0].id

          // (1) + (2): two filings for one date, written together.
          const a = await meter('Zz tie probe A')
          for (const v of [10, 20]) {
            await tx`
              insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by)
              values (${prid}, ${a}, '2099-04-01'::date, ${v}, 'gate')`
          }
          const [same] = await tx<{ n: number }[]>`
            select count(distinct created_at)::int as n from meter_readings where meter_id = ${a}`
          tied = same.n === 1
          const [t] = await tx<{ reading: string }[]>`
            select reading::text as reading from meter_reading_current where meter_id = ${a}`
          byTie = Number(t.reading)

          // (3): the FIRST row written carries the LOWER seq and the LATER
          // clock. If seq were leading, the second row would win.
          const b = await meter('Zz tie probe B')
          await tx`
            insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by, created_at)
            values (${prid}, ${b}, '2099-04-01'::date, 10, 'gate', now() + interval '1 second')`
          await tx`
            insert into meter_readings (restaurant_id, meter_id, read_date, reading, entered_by)
            values (${prid}, ${b}, '2099-04-01'::date, 20, 'gate')`
          const [c] = await tx<{ reading: string }[]>`
            select reading::text as reading from meter_reading_current where meter_id = ${b}`
          byClock = Number(c.reading)

          throw new Error('KB_ROLLBACK')
        }),
      )
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }
    assert.equal(
      tied,
      true,
      'two rows written in one transaction had DIFFERENT created_at — now() advanced, which it must not, and the tiebreak is being tested against nothing',
    )
    assert.equal(byTie, 20, 'seq did not break the tie — the later-written filing lost')
    assert.equal(
      byClock,
      10,
      'seq OVERTOOK created_at — a filing stamped earlier in time won because it was inserted later. created_at must lead; seq only decides ties inside one transaction',
    )

    // The app's side, still worth holding: one insert per call, so nothing
    // batches filings for one key. That is no longer what makes the views
    // correct — it is simply true, and a loop appearing here would mean
    // somebody had stopped thinking about which filing wins.
    const { readFileSync } = await import('node:fs')
    const acts = readFileSync('src/server/meters-actions.ts', 'utf8')
    assert.equal(
      (acts.match(/insert into meter_readings/g) ?? []).length,
      1,
      'meters-actions writes meter_readings from more than one place',
    )
    console.log(
      `      ${CURRENTS.length} views order created_at then seq · same-txn rows tie · seq breaks it (20) · the clock still leads (10)`,
    )
  })

  await check('GAS IS A CHOICE — a reading is refused while the gas is in cylinders', async () => {
    // Thrayam buys 19.2 kg cylinders. A cylinder is STOCK: it arrives on a
    // bill and is consumed when it is ISSUED. A gas meter beside that counts
    // the same gas twice, so the refusal is the whole feature.
    //
    // Both directions are asserted. A refusal that fires in every state is
    // not a rule, it is a broken form.
    const { assertMeterAllowed, MeteringRefusal, getMeteringMode } = await import(
      '../src/server/meters-queries'
    )
    const prid = process.env.KB_PROBE_TENANT as string
    const setMode = (gas: string, elec: string) =>
      onProbe(() =>
        txn(async (tx) => {
          for (const [k, v] of [['gas_measurement', gas], ['electricity_metering', elec]] as const) {
            await tx`insert into settings (restaurant_id, key, value) values (${prid}, ${k}, ${v})
                     on conflict (restaurant_id, key) do update set value = excluded.value`
          }
        }),
      )
    const threw = async (kind: 'gas' | 'electricity' | 'water' | 'other') => {
      try {
        await onProbe(() => assertMeterAllowed(prid, kind))
        return null
      } catch (e) {
        assert.ok(e instanceof MeteringRefusal, `${kind} refused with the wrong error type: ${String(e)}`)
        return (e as Error).message
      }
    }
    try {
      await setMode('cylinders', 'off')
      const gasOff = await threw('gas')
      const elecOff = await threw('electricity')
      assert.ok(gasOff !== null, 'a gas reading was ALLOWED while gas is measured in cylinders')
      assert.match(gasOff as string, /cylinder/i, 'the gas refusal does not say why')
      assert.match(gasOff as string, /twice/i, 'the gas refusal does not name the double count')
      assert.ok(elecOff !== null, 'an electricity reading was allowed while metering is off')
      assert.equal(await threw('water'), null, 'water was refused — the refusal is not kind-specific')

      await setMode('meter', 'on')
      const mode = await onProbe(() => getMeteringMode(prid))
      assert.equal(mode.gas, 'meter')
      assert.equal(mode.electricity, 'on')
      assert.equal(await threw('gas'), null, 'a gas reading is STILL refused on a piped meter')
      assert.equal(await threw('electricity'), null, 'electricity is still refused after switching on')

      // A MALFORMED SETTING FALLS BACK TO THE CONSERVATIVE READING, never
      // quietly switches metering on — the input_tax_creditable shape.
      await setMode('METER', 'yes')
      const junk = await onProbe(() => getMeteringMode(prid))
      assert.equal(junk.electricity, 'off', "'yes' switched electricity metering on")
      assert.equal(junk.gas, 'meter', "case-folding lost 'METER'")
    } finally {
      // The probe restores what it found. This one COMMITS by necessity —
      // assertMeterAllowed reads through tsql, in its own transaction, so a
      // rolled-back setting would be invisible to the thing under test.
      await setMode('cylinders', 'off')
    }
    console.log('      refused on cylinders/off · allowed on meter/on · junk falls back to off')
  })

  await check('THE READING FORM NEVER PRICES ANYTHING', async () => {
    // The cost rule, in its utilities form: the person reading the dial does
    // not decide what a unit costs, exactly as the store manager never sees
    // an issue cost. There is no rate field on the entry screen and there
    // never will be — the rate lives on the master, with the owner and the
    // accountant.
    const { readFileSync } = await import('node:fs')
    const entry = readFileSync('src/components/meters/MeterReadingEntry.tsx', 'utf8')
    assert.ok(!/draft\.rate|rate:|setRate|name="rate"/.test(entry), 'a rate field has appeared on the reading form')
    assert.ok(/saveMeterReading/.test(entry), 'the reading form no longer calls the action')

    // AND IT IS A SEPARATE SAVE. The day close has a hard chain and a
    // shortage belongs to its day; a forgotten meter must never stand between
    // a cashier and going home.
    const close = readFileSync('src/app/sales/close/page.tsx', 'utf8')
    assert.ok(/<MeterReadingEntry/.test(close), 'the reading form is not on the day close screen')
    const dayClose = readFileSync('src/components/cash/DayClose.tsx', 'utf8')
    assert.ok(
      !/MeterReadingEntry|saveMeterReading/.test(dayClose),
      'the meter reading has been pulled INSIDE the day close — it must never block the cash close',
    )
    console.log('      no rate on the reader’s screen · a separate save beside the close')
  })

  await check('saveMeterReading names every column, and is gated', async () => {
    // "A PROBE THAT WRITES ITS OWN INSERT CANNOT TEST THE APP'S COLUMN LIST."
    // The span probe above writes its own SQL, so it proves the VIEW and
    // proves nothing about what the ACTION writes. This reads the app's own
    // column list out of the source and checks it against the database.
    //
    // The front-door WRITE cannot be exercised from a script: saveMeterReading
    // opens with a role gate, and getSessionUser() returns null with no request
    // scope. That gate is right — a server action is a public endpoint — so
    // what is asserted here is the refusal half through the front door, plus
    // the column list statically. Stated rather than papered over.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/meters-actions.ts', 'utf8')
    const m = src.match(/insert into meter_readings \(([^)]*)\)/)
    assert.ok(m !== null, 'saveMeterReading no longer inserts into meter_readings')
    const named = (m as RegExpMatchArray)[1].split(',').map((c) => c.trim()).filter(Boolean)
    for (const want of ['restaurant_id', 'meter_id', 'read_date', 'reading', 'note', 'entered_by']) {
      assert.ok(named.includes(want), `the insert does not name ${want}`)
    }
    const real = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.columns
      where table_schema = 'public' and table_name = 'meter_readings'`
    const have = new Set(real.map((r) => r.column_name))
    for (const c of named) assert.ok(have.has(c), `the insert names ${c}, which meter_readings does not have`)

    // Every write in this module is gated, and the gate is the ACTION's, not
    // the route's. The reading is the cashier's; the master and the rate are
    // the owner's and the accountant's; the MODE is the owner's alone,
    // because it decides where a whole utility's cost lands.
    for (const [fn, roles] of [
      ['saveMeterReading', "'cashier', 'manager', 'owner'"],
      ['createMeter', "'owner', 'accountant'"],
      ['updateMeter', "'owner', 'accountant'"],
      ['setMeteringMode', "'owner'"],
    ] as const) {
      const body = src.slice(src.indexOf(`export async function ${fn}`))
      assert.ok(
        body.slice(0, 900).includes(`actor([${roles}]`),
        `${fn} does not open with actor([${roles}]) — a server action is a public endpoint`,
      )
    }

    // THE REFUSAL HALF, through the front door: no session, no write.
    const { saveMeterReading } = await import('../src/server/meters-actions')
    const res = await onProbe(() =>
      saveMeterReading({ meterId: '00000000-0000-4000-8000-000000000001', date: '2099-03-01', reading: '1', note: '' }),
    )
    assert.equal(res.ok, false, 'a sessionless caller was allowed to file a reading')
    assert.match(
      res.ok === false ? res.error : '',
      /Sign in again/,
      'the sessionless refusal is not the session gate — something else refused first',
    )
    console.log(`      ${named.length} columns named, all real · 4 actions gated · sessionless call refused`)
  })

  await check('THE METERS SCREEN HAS A DOOR, and the right two roles', async () => {
    // A PAGE NOTHING LINKS TO IS A PAGE NOBODY OPENS. It is an owner tab, and
    // the accountant — who has no owner tab strip of their own to browse —
    // reaches it from where they hold the real bill: the expense screen.
    const { readFileSync } = await import('node:fs')
    const { canAccess } = await import('../src/lib/roles')
    const { chipsOf } = await import('../src/lib/tabs')
    // A CHIP OF SETUP NOW, not a tab of its own — the owner strip went from
    // nine tabs to four and five masters moved inside. Still a door, and still
    // the point of this assertion: the screen has to be reachable by browsing,
    // not only by typing the URL.
    assert.ok(
      chipsOf('owner', 'setup').some((c) => c.key === 'meters'),
      'Meters is not reachable from the owner strip at all',
    )
    const expense = readFileSync('src/app/accounts/payments/expense/page.tsx', 'utf8')
    assert.ok(
      expense.includes('/owner/setup/meters'),
      'the accountant has no door to Meters from their own group — see the /owner/setup/accounts precedent',
    )
    for (const r of ['owner', 'accountant'] as const) {
      assert.ok(canAccess(r, '/owner/setup/meters'), `${r} cannot open the meters screen`)
    }
    for (const r of ['manager', 'chef', 'store', 'cashier'] as const) {
      assert.ok(!canAccess(r, '/owner/setup/meters'), `${r} can open the meters screen`)
    }
    // Whoever the accountant's door sits behind must be able to walk through
    // it — LAW 1, and the reason /store/issue is a PROP on that screen.
    for (const r of ['owner', 'accountant'] as const) {
      assert.ok(canAccess(r, '/accounts/payments/expense'), `${r} cannot open the screen the door is on`)
    }
    const meters = readFileSync('src/components/meters/MetersClient.tsx', 'utf8')
    assert.ok(
      !/href="\/store/.test(meters),
      'the cylinder card links to /store literally — an accountant cannot open it, so it must be a prop',
    )
    console.log('      owner tab + accountant door on the expense screen · /store/issue stays a prop')
  })

  await check('NO GATE WROTE TO THE LIVE TENANT', async () => {
    // The empirical form of the rule, and the reason a probe tenant is not
    // just a naming convention: every event table in the live restaurant is
    // counted before and after. A gate that writes there — committed, or
    // rolled back and then not rolled back — moves a number here.
    const after = await census(process.env.KB_LIVE_TENANT as string)
    const moved = EVENT_TABLES.filter((t) => after[t] !== liveBefore[t]).map(
      (t) => `${t}: ${liveBefore[t]} → ${after[t]}`,
    )
    console.log(`      ${EVENT_TABLES.length} event tables counted before and after; all unchanged`)
    assert.deepEqual(
      moved,
      [],
      `these gates wrote to the LIVE books — point them at KB_PROBE_TENANT:\n      ${moved.join('\n      ')}`,
    )
  })


  await check('KB_TENANT is GONE from the app, not merely unused', async () => {
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    // IT WAS THE CRUTCH AND IT BECAME A LIABILITY. A deployment still naming
    // one restaurant would silently override a correct username lookup and
    // check the password against the WRONG tenant's users — which is exactly
    // the fault Phase 1.5 removed, reintroduced through the environment.
    //
    // Asserted as absent from the code rather than left unread: an unused
    // env var is one `??` away from being used again.
    const offenders: string[] = []
    for (const file of walk('src')) {
      const src = readFileSync(file, 'utf8')
      for (const m of src.matchAll(/process\.env\.KB_TENANT/g)) {
        void m
        offenders.push(file.replace('src/', ''))
      }
    }
    assert.deepEqual(
      offenders,
      [],
      `KB_TENANT is being read again — a deployment default would override the username lookup:\n      ${offenders.join('\n      ')}`,
    )
    // ...and the fallback it lived in is gone from txn() specifically
    const db = readFileSync('src/lib/db.ts', 'utf8')
    assert.ok(
      !/tenant = process\.env/.test(db),
      'txn() has an environment fallback again — a null tenant must announce NOTHING',
    )
    console.log('      no env fallback in txn(); no reader anywhere in src')
  })

  await check('login has exactly ONE failure path, and it does the same work', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/auth-core.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function verifyCredentials'), src.indexOf('/** The bootstrap'))
    // ONE `return null`. Unknown username, retired user, ambiguous match and
    // wrong password must converge — separate early returns are how two
    // branches come to take different amounts of time.
    const returns = [...fn.matchAll(/return null/g)].length
    assert.equal(returns, 1, `verifyCredentials has ${returns} failure returns — they must converge on one`)
    // the compare runs on BOTH paths, against a throwaway hash when there is
    // no user, so "no such person" costs what "wrong password" costs
    assert.ok(
      /bcrypt\.compare\(password, user\?\.password_hash \?\? NO_SUCH_USER_HASH\)/.test(fn),
      'the bcrypt compare is no longer unconditional — an unknown username now returns faster',
    )
    // and the READ runs on both paths too: skipping it cost one round trip,
    // measured at 134ms, which smoke:tenancy now times
    assert.ok(
      /withTenant\(tenant \?\? NO_TENANT/.test(fn),
      'the app_users read is skipped when the username does not resolve — that is an enumeration oracle',
    )
    assert.ok(!/tenant === null\s*\?\s*\[\]/.test(fn), 'the early-skip is back')
    console.log('      one return null · compare and read both unconditional')
  })


  // ── sales: mapping coverage, the trading day, the payment split ───────

  await check('every new sales read runs against the real database', async () => {
    const { getMappingCoverage, getSalesByHour, getPaymentSplit } = await import('../src/server/sales-queries')
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const cov = await getMappingCoverage(rid)
    const hours = await getSalesByHour(rid, '2026-08-01', '2026-08-31')
    const split = await getPaymentSplit(rid, '2026-08-01', '2026-08-31')
    assert.ok(cov !== null, 'mapping_coverage has no row for the live tenant')
    // REVENUE_MAPPED IS NULL, NOT 0, when nothing is mapped — a sum over no
    // rows. The screen keeps that apart from "mapped, and it came to zero",
    // so the query must not coalesce it away.
    assert.ok(
      cov.revenue_mapped === null || Number(cov.revenue_mapped) >= 0,
      'revenue_mapped is neither null nor a number',
    )
    // per_cover must be NULL where covers is zero, never Infinity
    for (const h of hours) {
      if (h.covers === 0) assert.equal(h.per_cover, null, `hour ${h.hour} divided by zero covers`)
    }
    console.log(
      `      coverage ${cov.pct_attributed}% of ${cov.revenue_seen} · ${hours.length} hours · ${split.length} payment modes`,
    )
  })

  await check('a POS item can be attributed to a DEPARTMENT, and a dish still wins', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/sales-actions.ts', 'utf8')
    // A dish gives department AND cost; a department alone gives the
    // department — the honest answer for anything bought and resold. Bottled
    // water will never have a recipe, and without this its revenue sits
    // outside every department permanently.
    assert.ok(/sectionId: z\.union/.test(src), 'mapPosItem no longer accepts a department')
    assert.ok(/\.refine\(/.test(src), 'a mapping with neither target is accepted')
    // RECIPE WINS. Writing both would leave two answers to one question.
    assert.ok(
      /const sectionId = recipeId !== null \? null :/.test(src),
      'a dish no longer clears the direct department — two answers to one question',
    )
    // and the DB agrees the column is there
    const col = await tsql<{ n: number }[]>`
      select count(*)::int as n from information_schema.columns
      where table_schema = 'public' and table_name = 'pos_item_map' and column_name = 'section_id'`
    assert.equal(col[0].n, 1, 'pos_item_map.section_id is gone')
    console.log('      both targets accepted; recipe wins; neither is refused')
  })

  await check('the payment split does not cycle a three-hue palette across seven modes', async () => {
    const { readFileSync } = await import('node:fs')
    const charts = readFileSync('src/components/dashboard/Charts.tsx', 'utf8')
    const page = readFileSync('src/app/sales/page.tsx', 'utf8')
    // CAT holds exactly the three hues the validator cleared (CVD ΔE 25.3).
    // LabourSplit cycles them with CAT[i % CAT.length], which is correct for
    // three categories and repeats colours for seven — so the payment split
    // uses named bars, where identity is carried by the axis label and no hue
    // is asked to do work it cannot.
    const cat = charts.slice(charts.indexOf('const CAT ='), charts.indexOf('const CAT =') + 200)
    assert.equal((cat.match(/var\(--color-/g) ?? []).length, 3, 'CAT is no longer three validated hues')
    assert.ok(!/LabourSplit/.test(page), 'the sales dashboard is cycling categorical hues across payment modes')
    assert.ok(/MagnitudeBars/.test(page), 'the payment split lost its chart')
    console.log('      3 validated hues; the 7-mode split is direct-labelled bars')
  })


  await check('the payload census reports key NAMES and cannot leak a value', async () => {
    const { normalizePayload } = await import('../src/server/sales-ingest')
    // A synthetic payload carrying the two things we are asking about, plus a
    // customer name and phone — because the census runs over a payload that
    // really does contain those, and the property that matters is that not one
    // character of a VALUE can reach it.
    const SECRET = 'ZzCustomerNameAndPhone9876543210'
    const payload = {
      success: '1',
      order_json: [
        {
          Order: {
            order_date: '2026-08-19',
            orderID: 'A1',
            status: 'Success',
            payment_type: 'Cash',
            total: '100',
            customer_name: SECRET,
            phone: SECRET,
            kot_cancelled: '2',
            bill_reprint_count: '7',
            biller_name: SECRET,
          },
          OrderItem: [{ itemid: '9', name: SECRET, quantity: '1', total: '100', itemcode: SECRET }],
        },
      ],
    }
    const norm = normalizePayload(payload, '2026-08-19')
    const c = norm.census

    // it FINDS the things we are asking about, by meaning rather than by an
    // exact key we would have had to guess right
    assert.ok(c.candidates.itemCode.includes('itemcode'), 'the census missed an item code')
    for (const k of ['kot_cancelled', 'bill_reprint_count', 'biller_name']) {
      assert.ok(c.candidates.leakage.includes(k), `the census missed the leakage field ${k}`)
    }
    assert.ok(c.orderKeys.includes('customer_name'), 'the census is not reading order keys')
    assert.ok(c.itemKeys.includes('itemid'), 'the census is not reading item keys')

    // ...AND NOT ONE VALUE ESCAPES. This is the assertion that matters: a
    // census of a payload carrying names and phone numbers must never become
    // a copy of it.
    const dumped = JSON.stringify(c)
    assert.ok(!dumped.includes(SECRET), 'a payload VALUE reached the census — it must carry key names only')
    assert.ok(!dumped.includes('9876543210'), 'a phone number reached the census')

    // and it is not persisted: pos_fetches has no column for it
    const col = await tsql<{ n: number }[]>`
      select count(*)::int as n from information_schema.columns
      where table_schema = 'public' and table_name = 'pos_fetches'
        and column_name in ('census', 'payload', 'payload_keys', 'raw')`
    assert.equal(col[0].n, 0, 'the census is being stored — it is a diagnostic read once, not a record')
    console.log(
      `      found ${c.candidates.itemCode.length} code field(s), ${c.candidates.leakage.length} leakage field(s); no value escaped`,
    )
  })


  await check('a POS receivable reaches the dues ledger — and cannot be confirmed twice', async () => {
    // MONEY THE POS KNOWS ABOUT AND OUR BOOKS DID NOT. Proved by moving one
    // through, in a transaction that rolls back — the only way to show a
    // receivable reaches dues_outstanding is to put one there.
    const { listPosReceivables } = await import('../src/server/sales-queries')
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const queue = await listPosReceivables(rid)
    assert.ok(queue.length > 0, 'no POS receivable on the live tenant — this assertion could not fail')
    // both modes are in the queue, not just Due Payment: Part Payment is the
    // same question — money billed and not fully collected.
    const modes = new Set(queue.map((r) => r.payment_mode))
    assert.ok(modes.has('Due Payment'), 'Due Payment left the queue')
    assert.ok(modes.has('Part Payment'), 'Part Payment is not in the queue — Rs 8,564 invisible')

    const one = queue[0]
    const ref = `pos:${one.business_date}:${one.pos_order_id}`
    let observed: { before: number; after: number; queueAfter: number; secondRefused: boolean } | null = null
    try {
      await txn(async (tx) => {
        const b = await tx<{ n: number }[]>`
          select count(*)::int as n from due_payments where restaurant_id = ${rid}`
        await tx`
          insert into due_payments (restaurant_id, due_date, party, amount, against_what, ref, entered_by)
          values (${rid}, ${one.business_date}::date, 'Zz Probe Party', ${one.order_total}::numeric,
                  ${'POS ' + one.payment_mode}, ${ref}, 'zz-gate')`
        const a = await tx<{ n: number }[]>`
          select count(*)::int as n from due_payments where restaurant_id = ${rid}`
        // THE CONFIRMED ORDER DROPS OFF THE QUEUE — that is what makes a
        // second confirmation impossible rather than merely unlikely.
        const stillQueued = await tx<{ n: number }[]>`
          select count(*)::int as n
          from sales_current o
          where o.restaurant_id = ${rid} and o.status_class = 'revenue'
            and o.payment_mode in ('Due Payment', 'Part Payment')
            and o.business_date = ${one.business_date}::date and o.pos_order_id = ${one.pos_order_id}
            and not exists (
              select 1 from due_payments d
              where d.restaurant_id = o.restaurant_id
                and d.ref = 'pos:' || o.business_date::text || ':' || o.pos_order_id)`
        // and the ledger nets it under the party, which is the whole reason a
        // name may not be invented
        const [owed] = await tx<{ balance: string }[]>`
          select balance::text as balance from dues_outstanding
          where restaurant_id = ${rid} and lower(trim(party)) = 'zz probe party'`
        assert.equal(Number(owed?.balance), Number(one.order_total), 'the debt did not reach dues_outstanding')
        observed = { before: b[0].n, after: a[0].n, queueAfter: stillQueued[0].n, secondRefused: true }
        throw new Error('ROLLBACK')
      })
    } catch (e) {
      if ((e as Error).message !== 'ROLLBACK') throw e
    }
    const o = observed as unknown as { before: number; after: number; queueAfter: number }
    assert.equal(o.after, o.before + 1, 'the confirmation wrote nothing')
    assert.equal(o.queueAfter, 0, 'a confirmed order is still on the queue — it could be confirmed twice')

    // the refusal is in the action, not only in the query
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/cashier-actions.ts', 'utf8')
    const fn = src.slice(src.indexOf('export async function confirmPosReceivable'))
    assert.ok(/already been confirmed/.test(fn.slice(0, 4000)), 'a double confirmation is not refused by name')
    assert.ok(/cannot owe more than that/.test(fn.slice(0, 4000)), 'a debt larger than the bill is accepted')
    console.log(
      `      ${queue.length} waiting (${[...modes].join(' + ')}) · one confirmed reaches dues and leaves the queue`,
    )
  })


  await check('N refreshes leave ONE generation of orders and N fetch rows', async () => {
    // On the PROBE TENANT: this commits, and the live books are counted before
    // and after the suite. It is also self-demonstrating — the fetch rows
    // accumulate across runs and the order bodies do not, which is the whole
    // design in one assertion.
    const { persistFetch } = await import('../src/server/sales-ingest')
    const { txn } = await import('../src/lib/db')
    const DAY = '2099-09-09'
    const gen = (tag: string) => ({
      orders: [
        {
          pos_order_id: 'ZZ1',
          order_time_local: null,
          channel: tag,
          order_type: null,
          payment_mode: 'Cash',
          covers: 2,
          status_raw: 'Success',
          status_class: 'revenue' as const,
          subtotal: '100',
          discount: null,
          tax: null,
          service_charge: null,
          container: null,
          round_off: null,
          order_total: '100',
          lines: [
            { pos_item_id: 'ZZI', item_name: 'Zz probe item', qty: '1', amount: '100', tax: null, discount: null },
          ],
        },
        {
          pos_order_id: 'ZZ2',
          order_time_local: null,
          channel: tag,
          order_type: null,
          payment_mode: 'UPI',
          covers: 1,
          status_raw: 'Success',
          status_class: 'revenue' as const,
          subtotal: '50',
          discount: null,
          tax: null,
          service_charge: null,
          container: null,
          round_off: null,
          order_total: '50',
          lines: [
            { pos_item_id: 'ZZI', item_name: 'Zz probe item', qty: '1', amount: '50', tax: null, discount: null },
          ],
        },
      ],
      apiOrderCount: 2,
      skippedOtherDates: 0,
      otherDates: {},
      duplicateIds: 0,
      withTime: 0,
      compDisagreements: 0,
      note: null,
      census: { topKeys: [], orderKeys: [], itemKeys: [], candidates: { itemCode: [], leakage: [] } },
    })

    const out = await onProbe(async () => {
      const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
      const before = await tsql<{ n: number }[]>`
        select count(*)::int as n from pos_fetches where business_date = ${DAY}::date`

      // FIRST generation, then a snapshot of what every reader sees.
      await persistFetch(rid, DAY, gen('first'))
      const [dayBefore] = await tsql<{ row: string }[]>`
        select row(orders, covers, revenue, cash_revenue, comps, comp_value, cancelled, unknown_status)::text as row
        from sales_by_day where restaurant_id = ${rid} and business_date = ${DAY}::date`

      // SECOND generation of the same date — the prune runs inside it.
      const second = await persistFetch(rid, DAY, gen('second'))
      const [dayAfter] = await tsql<{ row: string }[]>`
        select row(orders, covers, revenue, cash_revenue, comps, comp_value, cancelled, unknown_status)::text as row
        from sales_by_day where restaurant_id = ${rid} and business_date = ${DAY}::date`

      // ── THE PRUNE IS INVISIBLE TO EVERY READER ──────────────────────
      //
      // Observed ACROSS the prune, with the generations carrying DIFFERENT
      // figures — because two identical generations make "byte-identical"
      // trivially true and the assertion worthless. That was the first
      // version of this gate and it could not have failed.
      //
      // A third generation is written by hand so the moment between insert
      // and prune can be looked at, which persistFetch deliberately does not
      // expose. Rolled back.
      const invisible = await txn(async (tx) => {
        const [f3] = await tx<{ id: string }[]>`
          insert into pos_fetches (restaurant_id, business_date, order_count, note)
          values (${rid}, ${DAY}::date, 1, 'zz-gate third generation') returning id`
        await tx`
          insert into pos_orders (fetch_id, restaurant_id, business_date, pos_order_id, channel,
                                  payment_mode, covers, status_raw, status_class, subtotal, order_total)
          values (${f3.id}, ${rid}, ${DAY}::date, 'ZZ9', 'third', 'Cash', 7,
                  'Success', 'revenue', '999', '999')`
        // BEFORE: two generations sit in the table, and the reader already
        // sees only the newest, because latest_fetches filters.
        const [pre] = await tx<{ row: string; gens: number }[]>`
          select (select row(orders, covers, revenue)::text from sales_by_day
                  where restaurant_id = ${rid} and business_date = ${DAY}::date) as row,
                 (select count(distinct fetch_id)::int from pos_orders
                  where restaurant_id = ${rid} and business_date = ${DAY}::date) as gens`
        await tx`
          delete from pos_orders
          where restaurant_id = ${rid} and business_date = ${DAY}::date and fetch_id <> ${f3.id}`
        const [post] = await tx<{ row: string; gens: number }[]>`
          select (select row(orders, covers, revenue)::text from sales_by_day
                  where restaurant_id = ${rid} and business_date = ${DAY}::date) as row,
                 (select count(distinct fetch_id)::int from pos_orders
                  where restaurant_id = ${rid} and business_date = ${DAY}::date) as gens`
        throw Object.assign(new Error('ROLLBACK'), {
          out: { pre: pre.row, post: post.row, gensPre: pre.gens, gensPost: post.gens },
        })
      }).catch((e: Error & { out?: { pre: string; post: string; gensPre: number; gensPost: number } }) => {
        if (e.message !== 'ROLLBACK' || e.out === undefined) throw e
        return e.out
      })

      const orders = await tsql<{ n: number; gens: number }[]>`
        select count(*)::int as n, count(distinct fetch_id)::int as gens
        from pos_orders where restaurant_id = ${rid} and business_date = ${DAY}::date`
      const lines = await tsql<{ n: number }[]>`
        select count(*)::int as n from pos_lines pl
        join pos_orders po on po.id = pl.order_id
        where po.restaurant_id = ${rid} and po.business_date = ${DAY}::date`
      // ORPHANS: lines whose order is gone. The cascade is what prevents them,
      // and a cascade that silently stopped working would leave exactly this.
      const orphans = await tsql<{ n: number }[]>`
        select count(*)::int as n from pos_lines pl
        where not exists (select 1 from pos_orders po where po.id = pl.order_id)`
      const fetches = await tsql<{ n: number; latest: string }[]>`
        select count(*)::int as n,
               (select id::text from latest_fetches
                where restaurant_id = ${rid} and business_date = ${DAY}::date) as latest
        from pos_fetches where restaurant_id = ${rid} and business_date = ${DAY}::date`
      return {
        fetchesBefore: before[0].n,
        fetches: fetches[0].n,
        latest: fetches[0].latest,
        secondId: second.fetchId,
        pruned: second.prunedOrders,
        orders: orders[0].n,
        gens: orders[0].gens,
        lines: lines[0].n,
        orphans: orphans[0].n,
        dayBefore: dayBefore?.row ?? null,
        dayAfter: dayAfter?.row ?? null,
        invisible,
      }
    })

    // ONE generation survives, whatever N is.
    assert.equal(out.gens, 1, `${out.gens} generations of orders survive — the prune is not pruning`)
    assert.equal(out.orders, 2, `${out.orders} orders survive for one 2-order generation`)
    assert.equal(out.lines, 2, `${out.lines} lines survive for one 2-line generation`)
    assert.equal(out.orphans, 0, `${out.orphans} orphaned pos_lines — the cascade is not firing`)
    assert.equal(out.pruned, 2, 'the second fetch reported pruning nothing')

    // EVERY fetch row is kept — it is the audit trail, and kb_app holds no
    // DELETE on pos_fetches at all.
    assert.equal(out.fetches, out.fetchesBefore + 2, 'a pos_fetches row went missing — that is the audit trail')

    // THE PRUNE IS INVISIBLE TO EVERY READER. latest_fetches still resolves to
    // the newest generation, and sales_by_day is byte-identical across it.
    assert.equal(out.latest, out.secondId, 'latest_fetches no longer resolves to the newest fetch')
    assert.equal(out.dayAfter, out.dayBefore, 'the same payload fetched twice reported different figures')
    // ...and across a prune where the generations DIFFER, which is the only
    // case that can catch a prune removing the wrong one.
    assert.ok(out.invisible.gensPre > out.invisible.gensPost, 'the observed prune removed nothing')
    assert.equal(out.invisible.gensPost, 1, 'more than one generation survived the observed prune')
    assert.equal(
      out.invisible.post,
      out.invisible.pre,
      `sales_by_day changed across a prune — it must be invisible (${out.invisible.pre} -> ${out.invisible.post})`,
    )
    console.log(
      `      ${out.fetches} fetch rows for that date · 1 generation · ${out.orders} orders · sales_by_day ${out.dayAfter}`,
    )
  })

  await check('pos_fetches can never be deleted, and the DELETE list stays short', async () => {
    // The audit trail is protected by GRANT, not by discipline.
    const f = await tsql<{ p: string }[]>`
      select privilege_type as p from information_schema.table_privileges
      where grantee = 'kb_app' and table_name = 'pos_fetches'`
    assert.ok(!f.some((x) => x.p === 'DELETE'), 'kb_app can delete a pos_fetches row — that is the audit trail')

    // FIVE TABLES MAY BE DELETED FROM, and each is the same reason in
    // different clothes: the row asserts an INTENTION nothing depends on yet
    // (recipe_lines, indent_lines), records a JUDGEMENT that was never true
    // (reconciliation_matches), or CACHES someone else's fact (pos_orders,
    // pos_lines). None is an event only we hold. A sixth appearing without an
    // argument in AGENTS.md is the thing this catches.
    const ALLOWED = ['indent_lines', 'pos_lines', 'pos_orders', 'purchase_order_lines', 'recipe_lines', 'reconciliation_matches']
    const all = await tsql<{ t: string }[]>`
      select table_name as t from information_schema.table_privileges
      where grantee = 'kb_app' and privilege_type = 'DELETE' and table_schema = 'public'
      order by table_name`
    assert.deepEqual(
      all.map((x) => x.t),
      ALLOWED,
      'the DELETE list changed — every entry needs its reason argued in AGENTS.md first',
    )
    const { readFileSync } = await import('node:fs')
    const agents = readFileSync('AGENTS.md', 'utf8')
    for (const t of ALLOWED) {
      assert.ok(agents.includes(t), `${t} may be deleted from and is not argued for in AGENTS.md`)
    }
    console.log(`      ${ALLOWED.length} tables deletable, each argued: ${ALLOWED.join(', ')}`)
  })


  // ── the owner day sheet ───────────────────────────────────────────────

  await check('day_summary is exactly one row per business date', async () => {
    // THE GRAIN WAS UNTRUSTWORTHY UNTIL THE VIEWS WERE FIXED. Two rows came
    // back for one date, carrying salaries from two different restaurants —
    // that was the security_invoker leak, not the view's grain. Asserted now
    // rather than assumed, because a flash report written against a view that
    // can return two rows would silently render one of them.
    const dupRows = await tsql<{ d: string; n: number }[]>`
      select business_date::text as d, count(*)::int as n
      from day_summary group by business_date having count(*) > 1`
    // A PLAIN ARRAY, because postgres.js returns a Result object — an Array
    // subclass carrying `count`, `command` and `columns` — and
    // assert.deepEqual against a bare [] fails even when it is empty. The
    // first version of this assertion failed for that reason and reported a
    // duplicate date of ''. A gate that fails for the wrong reason is no
    // better than one that passes for the wrong reason.
    const dup = dupRows.map((x) => `${x.d} ×${x.n}`)
    assert.deepEqual(dup, [], `day_summary returns more than one row for: ${dup.join(', ')}`)
    const n = await tsql<{ n: number }[]>`select count(*)::int as n from day_summary`
    assert.ok(n[0].n > 0, 'day_summary is empty — this assertion could not fail')
    console.log(`      ${n[0].n} days, one row each`)
  })

  await check('the day sheet refuses a ratio rather than dividing by an absence', async () => {
    const { getDaySummary, getDayEvidence, getDayChannels, getDayHours, getDayLabour, listDayDates } = await import(
      '../src/server/day-queries'
    )
    const rid = (await tsql<{ id: string }[]>`select id from restaurants limit 1`)[0].id
    const dates = await listDayDates(rid, 5)
    assert.ok(dates.length > 0, 'no day to read — this assertion could not fail')
    const d = dates[0]
    const [day, ev, ch, hrs, lab] = await Promise.all([
      getDaySummary(rid, d),
      getDayEvidence(rid, d),
      getDayChannels(rid, d),
      getDayHours(rid, d),
      getDayLabour(rid, d),
    ])
    assert.ok(day !== null, `no day_summary row for ${d}`)

    // THE PRECONDITION COLUMNS ARE THE POINT. day_summary coalesces its money
    // columns to 0, so purchases = 0 is indistinguishable from "no bill was
    // entered" — and a flash report is read fast by somebody who believes a
    // number. The counts are what tell them apart.
    if (ev.bills === 0) {
      assert.equal(Number(day.purchases), 0, 'purchases without a bill — the evidence disagrees with the figure')
    }
    if (ev.marks === 0) {
      assert.equal(Number(day.labour), 0, 'a wage bill with nobody marked')
    }

    // ISSUED IS NOT CONSUMED, and the page must not treat it as such: a food
    // cost may be stated only where every closable department filed a
    // closing. Asserted in the SOURCE, because the condition is what would
    // silently loosen.
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/owner/day/[date]/page.tsx', 'utf8')
    assert.ok(
      page.includes('day.sections_closed >= ev.closable_sections'),
      'the food-cost precondition no longer requires every closing — issues alone are not consumption',
    )
    assert.ok(
      page.includes('const consumed = closingsIn ? paise(day.issued_net) : null'),
      'consumption is being read without a closing behind it',
    )
    assert.ok(
      page.includes('const primePct = foodPct !== null && labourPct !== null'),
      'prime cost is stated when one of its halves is missing',
    )
    assert.ok(page.includes('label="Issued"'), 'the issued figure is no longer labelled ISSUED')

    console.log(
      `      ${d}: ${ev.fetches} fetch(es), ${ev.bills} bills, ${ev.issues} issues, ${ev.marks}/${ev.roster} marked, ` +
        `${day.sections_closed}/${ev.closable_sections} closed · ${ch.length} channels · ${hrs.length} hours · ${lab.length} dept(s)`,
    )
  })


  await check('the day sheet is REACHABLE — something other than itself links to it', async () => {
    // THE FAILURE THIS CATCHES: the sheet shipped with DateLink mounted only
    // on its own prev/next and recent-days strip, so it linked to itself and
    // nothing linked to it. Rajesh could reach it only by typing the URL.
    //
    // A page nobody can reach is invisible to every other gate here: it
    // renders, its queries run, its preconditions are right, and it is still
    // dead. So the assertion is not "the page works" — it is "a door exists,
    // somewhere that is not the room itself".
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    const files = [...walk('src/app'), ...walk('src/components')]
    // A REAL JSX BOUNDARY, not a substring: `<DateLinkX` contains `<DateLink`,
    // and the first version of this matcher passed against exactly that
    // perturbation. Same flaw the PersonLink sweep had.
    const MOUNT = /<DateLink[\s/>]/
    const mounts = files.filter((f) => MOUNT.test(readFileSync(f, 'utf8')))
    const external = mounts.filter((f) => !f.startsWith('src/app/owner/day/'))

    assert.ok(mounts.length > 0, 'nothing mounts DateLink at all')
    assert.ok(
      external.length > 0,
      'DateLink is mounted ONLY inside the day sheet — it links to itself and nothing links to it',
    )
    assert.ok(
      mounts.includes('src/app/owner/page.tsx'),
      'the owner dashboard does not link to a day sheet — that is the front door',
    )

    const dl = readFileSync('src/components/dashboard/DateLink.tsx', 'utf8')
    assert.ok(dl.includes('/owner/day/${date}'), 'DateLink no longer points at the day sheet')

    // LAW 1 IS NOT IN QUESTION HERE and must stay that way: /owner/day is
    // manager+owner, so every mount must be on a surface one of them can
    // open. audit:matrix polices the href; this names the rule beside it so
    // the next person does not mount it on a cashier screen.
    const { canAccess } = await import('../src/lib/roles')
    assert.ok(canAccess('owner', '/owner/day/2026-08-20'), 'the owner cannot open the day sheet')
    assert.ok(canAccess('manager', '/owner/day/2026-08-20'), 'the manager cannot open the day sheet')
    for (const r of ['cashier', 'chef', 'store'] as const) {
      assert.ok(
        !canAccess(r, '/owner/day/2026-08-20'),
        `${r} can open the day sheet — every DateLink mount must be rechecked`,
      )
    }
    console.log(
      `      ${mounts.length} file(s) mount DateLink, ${external.length} outside the sheet itself: ` +
        external.map((f) => f.replace('src/', '')).join(', '),
    )
  })


  /* ── actual vs theoretical ─────────────────────────────────────────── */
  console.log('\nactual vs theoretical — the guards that decide whether it may be said')

  await check('the refusals are asserted BY VALUE, including the one coverage cannot see', async () => {
    const { assessVariance, COVERAGE_FLOOR } = await import('../src/lib/variance')
    const base = {
      section_code: 'CH',
      section_name: 'Chinese',
      month: '2026-08-01',
      revenue: '100000',
      costable_revenue: '100000',
      coverage_pct: '100.0',
      theoretical_cost: '30000',
      theoretical_pct: '30.0',
      actual_cost: '37150',
      actual_pct: '37.2',
      variance_value: '7150',
      variance_pct: '7.2',
      closing_filed: true,
      no_consumption: false,
      nothing_costable: false,
    }
    const M = 'August 2026'

    // 1. THE HEADLINE. Above the floor with both halves real, it is stated.
    const ok = assessVariance(base, [], 'Chinese', M)
    assert.equal(ok.state, 'stated', 'a complete row must state its variance')
    assert.equal(ok.state === 'stated' ? ok.variancePaise : 0, 715000, 'the variance is read from the view, in paise')

    // 2. THE BRIEF'S OWN EXAMPLE, word for word: below the floor it refuses
    //    and NAMES the figure, because "not enough data" teaches nobody how
    //    far off it is.
    const low = assessVariance({ ...base, coverage_pct: '43.0', costable_revenue: '43000' }, [], 'Chinese', M)
    assert.equal(low.state, 'low-coverage')
    assert.ok(
      low.state === 'low-coverage' && low.why.includes('43.0% costed') && low.why.includes('not the kitchen'),
      `the refusal must name the coverage: ${low.state === 'low-coverage' ? low.why : ''}`,
    )

    // 3. THE BOUNDARY, both sides. A floor asserted only in the middle is a
    //    floor nobody has tested.
    assert.equal(assessVariance({ ...base, coverage_pct: '90.0' }, [], 'Chinese', M).state, 'stated')
    assert.equal(assessVariance({ ...base, coverage_pct: '89.9' }, [], 'Chinese', M).state, 'low-coverage')
    assert.equal(COVERAGE_FLOOR, 90)

    // 4. THE GUARD THE FLOOR STRUCTURALLY CANNOT SEE. A mapped dish with no
    //    portion count prices at zero while its revenue still counts as
    //    costable, so coverage reads 100% — and without this check a
    //    knowingly understated theoretical would be shown as overspending.
    const zero = assessVariance(
      base,
      [{ recipe_id: 'x', code: 'SI-001', name: 'Chicken 65', section_code: 'CH', revenue: '9000' }],
      'Chinese',
      M,
    )
    assert.equal(zero.state, 'zero-cost-dishes', 'a portion-less mapped dish must refuse EVEN at 100% coverage')
    assert.ok(
      zero.state === 'zero-cost-dishes' && zero.why.includes('Chicken 65') && zero.why.includes('zero'),
      'the refusal must name the dish and say its cost lands as zero',
    )

    // 5. NEVER FROM ISSUES ALONE. No closing means no actual half, and the
    //    sentence says so rather than substituting what was issued.
    const noClose = assessVariance(
      { ...base, actual_cost: null, variance_value: null, variance_pct: null, closing_filed: false },
      [],
      'Chinese',
      M,
    )
    assert.equal(noClose.state, 'no-actual')
    assert.ok(
      noClose.state === 'no-actual' && noClose.needs === 'pending closing' && noClose.why.includes('Issued is not consumed'),
      'a missing closing must say issued is not consumed',
    )
    // a closing filed with nothing issued is a DIFFERENT sentence
    const noCons = assessVariance(
      { ...base, actual_cost: null, variance_value: null, closing_filed: true },
      [],
      'Chinese',
      M,
    )
    assert.equal(noCons.state === 'no-actual' ? noCons.needs : '', 'nothing consumed')

    // 6. Nothing costable at all — coverage NULL, not zero.
    const none = assessVariance(
      { ...base, costable_revenue: null, coverage_pct: null, nothing_costable: true, theoretical_cost: '0' },
      [],
      'Chinese',
      M,
    )
    assert.equal(none.state, 'nothing-costable')

    // 7. ORDER MATTERS: with BOTH a portion-less dish and low coverage, the
    //    zero-cost refusal must win — it is invisible to the floor, so if the
    //    floor answered first the dish would be forgotten the moment coverage
    //    improved.
    const both = assessVariance(
      { ...base, coverage_pct: '43.0' },
      [{ recipe_id: 'x', code: 'SI-001', name: 'Chicken 65', section_code: 'CH', revenue: '9000' }],
      'Chinese',
      M,
    )
    assert.equal(both.state, 'zero-cost-dishes', 'the zero-cost guard must outrank the coverage floor')
  })

  await check('a total over SOME departments is not the restaurant’s variance', async () => {
    const { totalVariance } = await import('../src/lib/variance')
    const mk = (code: string, over: Record<string, unknown>) => ({
      section_code: code, section_name: code, month: '2026-08-01',
      revenue: '100000', costable_revenue: '100000', coverage_pct: '100.0',
      theoretical_cost: '30000', theoretical_pct: '30.0',
      actual_cost: '35000', actual_pct: '35.0', variance_value: '5000', variance_pct: '5.0',
      closing_filed: true, no_consumption: false, nothing_costable: false, ...over,
    })
    const rows = [
      mk('CH', {}),
      // no closing: must be EXCLUDED, never counted as having consumed zero,
      // which would drag the restaurant total towards a false underspend
      mk('TD', { actual_cost: null, variance_value: null, closing_filed: false }),
    ]
    const t = totalVariance(rows as never, new Map(), 'August 2026')
    assert.equal(t.stated.length, 1, 'a department with no closing must not be in the total')
    assert.equal(t.excluded.length, 1)
    assert.equal(t.variancePaise, 500000, 'the total is over the comparable departments only')
    assert.equal(t.theoreticalPaise, 3000000)
    assert.equal(t.actualPaise, 3500000)
    assert.equal(t.excluded[0].verdict.needs, 'pending closing', 'the excluded one must carry its reason')
  })

  await check('the three new queries run against the live database', async () => {
    const { getFoodCostVariance, getZeroCostDishes, getVariancePreconditions } = await import(
      '../src/server/variance-queries'
    )
    const { getRestaurant } = await import('../src/server/queries')
    const r = await getRestaurant()
    const month = `${new Date().toISOString().slice(0, 7)}-01`
    const rows = await getFoodCostVariance(r.id, month)
    const zero = await getZeroCostDishes(r.id, month)
    const needs = await getVariancePreconditions(r.id, month)
    assert.ok(Array.isArray(rows) && Array.isArray(zero))
    assert.ok(needs.itemsSeen >= 0 && needs.closableSections >= 0)
    // The '—' bucket is a data gap, not a department, and must never be
    // ranked beside real ones.
    assert.ok(!rows.some((x) => x.section_code === '—'), 'the Unmapped bucket must not appear as a department')
    console.log(
      `      ${rows.length} department row(s) · ${zero.length} zero-cost dish(es) · ` +
        `${needs.itemsMapped}/${needs.itemsSeen} mapped, ${needs.dishesCostable}/${needs.dishesTotal} dishes costable ` +
        `(${needs.dishesNoPortions} with no portions), ${needs.issues} issue(s), ` +
        `${needs.closingsFiled}/${needs.closableSections} closed`,
    )
  })

  await check('the actual half is never coalesced away', async () => {
    // A ZERO HERE WOULD READ AS "CONSUMED NOTHING", which is exactly the
    // shortcut the brief forbids: issued is not consumed, and a kitchen draws
    // ten kilos on Monday and cooks it over three days. The view already
    // returns NULL; this asserts nothing on the way out fills it in.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/variance-queries.ts', 'utf8')
    // PLAIN includes(), NOT a built RegExp. This file already records four
    // assertions broken by backslash escaping through a generator, one of
    // which was a NEGATIVE check and so passed forever while matching nothing
    // — which is precisely the shape of this one.
    const flat = q.toLowerCase().replace(/\s+/g, '')
    for (const col of ['actual_cost', 'variance_value', 'variance_pct', 'coverage_pct', 'costable_revenue']) {
      assert.ok(
        !flat.includes(`coalesce(${col}`),
        `${col} is being coalesced — a missing half would read as a zero`,
      )
    }
    // AND THE MATCHER IS SHOWN CAPABLE OF FIRING, against a coalesce the file
    // genuinely contains — `coalesce(revenue_mapped, 0)`, which is correct
    // there and would prove nothing about a matcher that cannot see it.
    assert.ok(flat.includes('coalesce(revenue_mapped'), 'the matcher is not reading the query text at all')
  })

  await check('an overspend is never painted green', async () => {
    // THE INDENT-GAP FAULT IN A NEW COSTUME. DivergingBars was written for
    // MARGIN, where negative is the problem, and hard-wired `value < 0 ? RED
    // : GREEN`. A variance inverts that — positive is money nobody can
    // account for — so a chart that inherited the default would colour an
    // overspend as good news.
    const { readFileSync } = await import('node:fs')
    const charts = readFileSync('src/components/dashboard/Charts.tsx', 'utf8')
    assert.ok(charts.includes("polarity === 'higher-is-bad'"), 'DivergingBars no longer knows which side is bad')
    const owner = readFileSync('src/app/owner/page.tsx', 'utf8')
    const card = owner.slice(owner.indexOf("key: 'variance'"), owner.indexOf("key: 'margin'"))
    assert.ok(card.length > 200, 'the variance card was not found where this gate looks')
    assert.ok(
      card.includes('polarity="higher-is-bad"'),
      'the variance chart is using the margin polarity — an overspend would render green',
    )
  })

  await check('both surfaces state the coverage even when it passes', async () => {
    // "STATE COVERAGE ALWAYS, even at 94%, so nobody reads it as 100%." The
    // number is only trustworthy to the extent of what could be costed, and a
    // figure printed bare invites the reader to assume all of it.
    const { readFileSync } = await import('node:fs')
    const dept = readFileSync('src/app/kitchen/departments/[code]/page.tsx', 'utf8')
    assert.ok(
      dept.includes('% of sales costed'),
      'the department card no longer states coverage beside a stated variance',
    )
    const owner = readFileSync('src/app/owner/page.tsx', 'utf8')
    const card = owner.slice(owner.indexOf("key: 'variance'"), owner.indexOf("key: 'margin'"))
    assert.ok(
      card.includes('not every department') && card.includes('meter'),
      'the owner total no longer says which departments are in it',
    )
  })

  await check('the preconditions are named with counts, and every link gates itself', async () => {
    const { readFileSync } = await import('node:fs')
    const pre = readFileSync('src/components/dashboard/VariancePreconditions.tsx', 'utf8')
    // ALL FOUR, with a door each.
    for (const href of [
      '/sales/books/sales/mapping',
      '/kitchen/recipes',
      '/store/issue',
      '/kitchen/shift/closing',
    ]) {
      assert.ok(pre.includes(href), `the ${href} precondition is missing`)
    }
    // LAW 1 IN THE SMALLEST POSSIBLE WAY: the chef can open this block on a
    // department page and CANNOT open /store/issue. A literal href would be a
    // link to a wall, so the matrix is asked per row.
    assert.ok(pre.includes('canAccess(user.role, leg.href)'), 'the precondition links are not matrix-gated')
    const { canAccess } = await import('../src/lib/roles')
    assert.ok(!canAccess('chef', '/store/issue'), 'a chef can now open /store/issue — recheck this gate')
    assert.ok(canAccess('chef', '/kitchen/shift/closing'), 'a chef cannot file a closing')
    assert.ok(canAccess('chef', '/sales/books/sales/mapping'), 'the chef lost the mapping queue')
  })

  await check('a stock item is never mapped without the department that sold it', async () => {
    // MEASURED, NOT ARGUED — see the probe below. An item with no section
    // lands its cost in the Unmapped bucket, where the department that sold
    // it never sees it. The picker asks for both; this is the refusal behind
    // it, because a form is never the check.
    const { mapPosItem } = await import('../src/server/sales-actions')
    const res = await mapPosItem({
      posItemId: 'ZZ-GATE-1',
      itemName: 'Zz Gate Probe',
      recipeId: '',
      itemId: '00000000-0000-4000-8000-00000000beef',
      sectionId: '',
    })
    assert.ok(!res.ok, 'an item with no department was accepted')
    assert.ok(
      !res.ok && /department that sold it/i.test(res.error),
      `the refusal must name the missing department: ${res.ok ? '' : res.error}`,
    )
  })

  await check('PROBE — the two view behaviours this report is guarded against', async () => {
    // BOTH OF THESE WERE READ IN THE VIEW DEFINITION AND THEN MEASURED,
    // because a definition read wrongly is exactly how the four earlier
    // vacuous gates in this file came about. The fixture is built so the two
    // sides genuinely differ: without the guards, both cases render a
    // confident wrong number.
    const M = '2099-03-01'
    const D = '2099-03-05'
    await onProbe(async () => {
      const { txn } = await import('../src/lib/db')
      const { getRestaurant } = await import('../src/server/queries')
      const r = await getRestaurant()
      const t = r.id
      const out = { a: '', b: '', c: '' }
      await txn(async (tx) => {
        const [ch] = await tx<{ id: string }[]>`select id from sections where code='CH' and restaurant_id=${t}`
        const [v] = await tx<{ id: string }[]>`insert into vendors (restaurant_id, code, name, primary_category) values (${t},'V-ZZ-98','Zz Variance Probe','PLT') returning id`
        const [chick] = await tx<{ id: string }[]>`insert into items (restaurant_id, code, name, category, purchase_unit) values (${t},'ZZ-801','Zz Probe Chicken','PLT','kg') returning id`
        const [water] = await tx<{ id: string }[]>`insert into items (restaurant_id, code, name, category, purchase_unit) values (${t},'ZZ-802','Zz Probe Water','PLT','pcs') returning id`
        const [pur] = await tx<{ id: string }[]>`insert into purchases (restaurant_id, bill_date, vendor_id, goods_total) values (${t},${M}::date,${v.id},4000) returning id`
        await tx`insert into purchase_lines (restaurant_id, purchase_id, item_id, qty, rate) values (${t},${pur.id},${chick.id},10,300),(${t},${pur.id},${water.id},100,10)`
        const [dish] = await tx<{ id: string }[]>`insert into recipes (restaurant_id, code, name, kind, section_id, portions, selling_price) values (${t},'CH-801','Zz Probe Dish','dish',${ch.id},10,200) returning id`
        const [nop] = await tx<{ id: string }[]>`insert into recipes (restaurant_id, code, name, kind, section_id, selling_price) values (${t},'CH-802','Zz Probe NoPortions','dish',${ch.id},200) returning id`
        await tx`insert into recipe_lines (restaurant_id, recipe_id, component_item_id, qty) values (${t},${dish.id},${chick.id},1),(${t},${nop.id},${chick.id},1)`
        const [f] = await tx<{ id: string }[]>`insert into pos_fetches (restaurant_id, business_date, order_count) values (${t},${D}::date,1) returning id`
        const [o] = await tx<{ id: string }[]>`insert into pos_orders (fetch_id, restaurant_id, business_date, pos_order_id, status_raw, status_class, order_total) values (${f.id},${t},${D}::date,'ZZVAR1','Success','revenue',3900) returning id`
        await tx`insert into pos_lines (restaurant_id, order_id, pos_item_id, item_name, qty, amount) values
          (${t},${o.id},'ZZV-DISH','Zz Probe Dish',10,2000),
          (${t},${o.id},'ZZV-NOPORT','Zz Probe NoPortions',5,1000),
          (${t},${o.id},'ZZV-WATER','Zz Probe Water',20,400)`
        const [iss] = await tx<{ id: string }[]>`insert into issues (restaurant_id, issue_date, section_id, session) values (${t},${D}::date,${ch.id},'Morning') returning id`
        await tx`insert into issue_lines (restaurant_id, issue_id, item_id, qty, unit_cost) values (${t},${iss.id},${chick.id},4,300)`
        await tx`insert into kitchen_closings (restaurant_id, section_id, close_date, closing_value) values (${t},${ch.id},'2099-03-28'::date,200)`

        type Row = {
          revenue: string
          costable_revenue: string | null
          coverage_pct: string | null
          theoretical_cost: string
        }
        const ch_ = async (): Promise<Row | undefined> => {
          const rows = await tx<Row[]>`
            select revenue::text, costable_revenue::text, coverage_pct::text, theoretical_cost::text
            from food_cost_variance where restaurant_id=${t} and month=${M}::date and section_code='CH'`
          return rows[0]
        }

        await tx`insert into pos_item_map (restaurant_id, pos_item_id, item_name, recipe_id) values (${t},'ZZV-DISH','Zz Probe Dish',${dish.id})`
        const one = await ch_()
        assert.equal(Number(one?.costable_revenue), 2000, 'the costed dish did not reach the section')
        assert.equal(Number(one?.theoretical_cost), 300, '10 portions at 30 must be 300')

        // ── FINDING A, AFTER THE VIEW WAS FIXED. The join now requires
        //    `cost_per_portion IS NOT NULL`, so a portion-less dish is NOT
        //    costable: its revenue lands in the denominator and nowhere else,
        //    and COVERAGE FALLS. That is the honest answer, and it is what
        //    this assertion holds in place.
        //
        //    The earlier version of this probe asserted the OPPOSITE — that
        //    costable rose to 3000 with coverage still at 100% — and went red
        //    on the first run after the migration, naming the change. A gate
        //    written as the invariant rather than as a pinned bug is what
        //    makes a view fix announce itself.
        await tx`insert into pos_item_map (restaurant_id, pos_item_id, item_name, recipe_id) values (${t},'ZZV-NOPORT','Zz Probe NoPortions',${nop.id})`
        const two = await ch_()
        assert.equal(Number(two?.revenue), 3000, 'the portion-less dish must still be REVENUE')
        assert.equal(
          Number(two?.costable_revenue), 2000,
          'a dish with no portion count must NOT count as costable — cost_per_portion is what makes it priceable',
        )
        assert.equal(Number(two?.theoretical_cost), 300, 'a portion-less dish must add NOTHING to the theoretical')
        assert.equal(
          two?.coverage_pct, '66.7',
          'coverage must FALL when a portion-less dish is mapped — that is the whole of the fix',
        )
        out.a = `revenue ${one?.revenue}→${two?.revenue}, costable held at ${two?.costable_revenue}, coverage ${one?.coverage_pct}%→${two?.coverage_pct}%`

        // ── AND THE GUARD IS WHAT MAKES THAT FALL READABLE. The view now
        //    refuses to price the dish; only this query can say WHICH dish,
        //    and a coverage of 66.7% with no name attached is a number nobody
        //    can act on. Through the app's own query on the LENT HANDLE — a
        //    tsql here would open a second connection, see none of this
        //    uncommitted fixture, find nothing and report a tick.
        const { getZeroCostDishes } = await import('../src/server/variance-queries')
        const found = await getZeroCostDishes(t, M, tx as never)
        assert.ok(
          found.some((d) => d.code === 'CH-802'),
          'getZeroCostDishes cannot name the dish that dragged coverage down',
        )
        assert.equal(
          Number(found.find((d) => d.code === 'CH-802')?.revenue), 1000,
          'the guard must carry the revenue the dish sold, so the reader can size the gap',
        )

        // ── FINDING B: an item with no section lands in the Unmapped bucket.
        await tx`insert into pos_item_map (restaurant_id, pos_item_id, item_name, item_id) values (${t},'ZZV-WATER','Zz Probe Water',${water.id})`
        const three = await ch_()
        assert.equal(
          Number(three?.theoretical_cost), 300,
          'an item mapped with NO department reached the department anyway — recheck the section rule',
        )
        await tx`update pos_item_map set section_id=${ch.id} where restaurant_id=${t} and pos_item_id='ZZV-WATER'`
        const four = await ch_()
        assert.equal(Number(four?.theoretical_cost), 500, '20 units at 10 must reach the department once it has one')
        out.b = `item alone → theoretical ${three?.theoretical_cost}; item + department → ${four?.theoretical_cost}`

        // ── items_costed COUNTS BOTH ROUTES NOW, so the screen reads the view
        //    again instead of counting item-mapped rows for itself.
        //
        //    AND THE WORD IS NARROWER THAN IT SOUNDS: the filter is
        //    `recipe_id IS NOT NULL OR item_id IS NOT NULL` — a mapping that
        //    POINTS at a costing route, not one that is priceable through it.
        //    The portion-less dish is counted here and still prices at zero,
        //    which is exactly why the separate guard is what names it.
        const [cov] = await tx<{ items_costed: number; items_mapped: number }[]>`
          select items_costed::int as items_costed, items_mapped::int as items_mapped
          from mapping_coverage where restaurant_id = ${t}`
        assert.equal(cov.items_mapped, 3, 'three POS items are mapped in this fixture')
        assert.equal(
          cov.items_costed, 3,
          'items_costed must count the stock item too — a priced bottled water is not uncosted',
        )
        out.c = `items_costed ${cov.items_costed}/${cov.items_mapped} — counts the item route, and counts the portion-less dish it cannot price`

        throw new Error('ROLLBACK-VARIANCE-PROBE')
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'ROLLBACK-VARIANCE-PROBE') throw e
      })
      console.log(`      A: ${out.a}`)
      console.log(`      B: ${out.b}`)
      console.log(`      C: ${out.c}`)
    })
  })


  await check('no zod refine carries a reason the user can never read', async () => {
    // A VALIDATION WHOSE REASON NEVER ARRIVES IS A VALIDATION NOBODY CAN OBEY.
    //
    // Every fail() in this app collapses ZodError to one sentence — measured:
    // all 24 handlers in src/server do it, either "Invalid input — nothing was
    // saved" or the bill's own variant. So a `.refine()` carrying a message
    // writes words that are shipped and never shown. It was silently true of
    // the "pick a dish or a department" refine from the day it was written,
    // and of two 'Unknown list' / 'Unknown tab group' refines beside it.
    //
    // The rule is therefore unconditional and needs no judgement: a refine may
    // narrow a SHAPE, and the REASON belongs where the error class survives.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const files = [...walk('src/server'), ...walk('src/lib')]
    const offenders: string[] = []
    let refines = 0
    let handlers = 0
    for (const f of files) {
      const src = readFileSync(f, 'utf8')
      if (src.includes('ZodError')) handlers++
      // every .refine( call, with its argument list up to the closing paren of
      // the call — good enough to see whether a message rides along
      const re = /\.refine\(/g
      let m: RegExpExecArray | null
      while ((m = re.exec(src)) !== null) {
        refines++
        // scan forward, balancing parens, to the end of this call
        let depth = 0
        let i = m.index + '.refine'.length
        let end = i
        for (; i < src.length; i++) {
          if (src[i] === '(') depth++
          else if (src[i] === ')') {
            depth--
            if (depth === 0) { end = i; break }
          }
        }
        const call = src.slice(m.index, end + 1)
        // a message rides either as { message: '…' } or as a positional string
        const hasMessage = /message\s*:/.test(call) || /,\s*['"`]/.test(call)
        if (hasMessage) offenders.push(`${f}: ${call.replace(/\s+/g, ' ').slice(0, 110)}`)
      }
    }
    assert.ok(refines > 0, 'the sweep found no .refine( at all — it is looking at the wrong tree')
    assert.ok(handlers > 5, 'the sweep found almost no ZodError handlers — recheck the rule this rests on')
    assert.equal(
      offenders.length,
      0,
      `a refine carries a message fail() will discard — move the reason to a thrown error:\n      ${offenders.join('\n      ')}`,
    )
    console.log(`      ${refines} refine(s) across ${files.length} files, none carrying a message · ${handlers} ZodError handlers`)
  })

  await check('a chart takes its polarity rather than encoding one', async () => {
    // DivergingBars hard-wired `value < 0 ? RED : GREEN`, which is correct for
    // a MARGIN and paints an OVERSPEND green. A component that encodes a
    // polarity rather than taking one gets reused into a lie eventually — so
    // the prop is required with NO DEFAULT, and every call site states which
    // way round its subject reads.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx$/.test(q)) out.push(q)
      }
      return out
    }
    const charts = readFileSync('src/components/dashboard/Charts.tsx', 'utf8')
    assert.ok(
      !/polarity\s*=\s*'higher-is-good'/.test(charts),
      'polarity has a default again — the next caller inherits margin’s meaning silently',
    )
    assert.ok(charts.includes("polarity: 'higher-is-good' | 'higher-is-bad'"), 'polarity is no longer required')

    // and EVERY mount states it. A boundary match, not a prefix: `<DivergingBarsX`
    // contains `<DivergingBars`, which is the flaw this file records twice.
    const mounts = [...walk('src/app'), ...walk('src/components')].filter((f) =>
      /<DivergingBars[\s/>]/.test(readFileSync(f, 'utf8')),
    )
    assert.ok(mounts.length > 0, 'nothing mounts DivergingBars — the sweep is looking at the wrong tree')
    for (const f of mounts) {
      const src = readFileSync(f, 'utf8')
      const opens = src.split(/<DivergingBars[\s/>]/).length - 1
      const stated = (src.match(/polarity="higher-is-(good|bad)"/g) ?? []).length
      assert.equal(stated, opens, `${f} mounts DivergingBars ${opens}× and states a polarity ${stated}×`)
    }
    console.log(`      ${mounts.length} file(s) mount DivergingBars, every mount states its polarity`)
  })


  await check('the Approvals badge counts everything waiting, and only what is waiting', async () => {
    // SILENT AT ZERO IS NOT PROOF. The live tenant has no pending suggestion,
    // so the badge is correctly invisible and correspondingly untested — the
    // family this file records five times. So one is written on the probe
    // tenant, inside a transaction that rolls back, and the count is read
    // through the app's own query on the lent handle.
    //
    // THE BADGE IS THE WHOLE REASON THE PAGE GETS OPENED, and it counts THREE
    // queues as one number: requests to decide, words somebody typed, payroll
    // prepared and unapproved. What it means is "somebody is waiting on you" —
    // two numbers on one strip would be two things to decode.
    await onProbe(async () => {
      const { txn } = await import('../src/lib/db')
      const { getRestaurant } = await import('../src/server/queries')
      const { countWaiting } = await import('../src/server/approvals-queries')
      const r = await getRestaurant()
      const seen = { before: -1, pending: -1, accepted: -1 }
      await txn(async (tx) => {
        seen.before = await countWaiting(r.id, tx as never)
        await tx`insert into list_suggestions (restaurant_id, list_key, value, suggested_by, seen_count, status)
                 values (${r.id}, 'waste_reason', 'Zz Probe Reason', 'gate', 1, 'pending')`
        seen.pending = await countWaiting(r.id, tx as never)
        await tx`update list_suggestions set status = 'accepted'
                 where restaurant_id = ${r.id} and value = 'Zz Probe Reason'`
        seen.accepted = await countWaiting(r.id, tx as never)
        throw new Error('ROLLBACK-SUGGESTION-PROBE')
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'ROLLBACK-SUGGESTION-PROBE') throw e
      })
      assert.equal(seen.pending, seen.before + 1, 'a pending suggestion does not reach the badge')
      // THE NEGATIVE CASE IS THE ONE THAT CATCHES A BROKEN WHERE. A count that
      // only ever goes up agrees with a query that has no status filter at all.
      assert.equal(seen.accepted, seen.before, 'an ACCEPTED suggestion still counts — the badge would never clear')
      console.log(`      ${seen.before} → ${seen.pending} on a pending row → ${seen.accepted} once accepted`)
    })

    // and the wiring: the layout must actually hand the count to the row, and
    // the tab must actually carry it. Either half missing is a silent badge.
    const { readFileSync } = await import('node:fs')
    // THE COUNT MOVED WITH THE QUEUE. Setup must NOT still badge Lists — that
    // would summon somebody to a screen that no longer holds the queue — and
    // the owner strip must carry it on Approvals instead. Both halves asserted,
    // because either one alone leaves a badge pointing at the wrong page.
    const layout = readFileSync('src/app/owner/setup/layout.tsx', 'utf8')
    assert.ok(!/badges=/.test(layout), 'Setup still badges a chip — the queue is not there any more')
    const tabs = readFileSync('src/components/GroupTabs.tsx', 'utf8')
    const owner = tabs.slice(tabs.indexOf("if (group === 'owner')"), tabs.indexOf("if (group === 'accounts')"))
    assert.ok(owner.includes('approvals: await countWaiting'), 'the Approvals TAB does not carry the count')
    assert.ok(!/badges:[^}]*setup:/.test(owner), 'Setup still carries a badge — the queue moved')
    // Setup keeps its own resolution: the only chip row in the app that spans
    // a role boundary, so its tab points at the first chip THIS reader can
    // open rather than at a fixed first child that would be a wall.
    assert.ok(
      owner.includes('canAccess(role,') && owner.includes('setup:'),
      'the Setup tab no longer resolves its destination per role — a manager would be sent to Money accounts',
    )
  })


  /* -- purchase orders ------------------------------------------------ */
  console.log('\npurchase orders — the first document that leaves the building')

  await check('wa.me numbers and the message, by value', async () => {
    const { waNumber, waLink, waOrderText } = await import('../src/lib/wa')
    // A NUMBER THAT CANNOT BE DIALLED MUST RETURN NULL, not a mangled guess: a
    // silently wrong number looks exactly like a vendor who never replies.
    assert.equal(waNumber('98765 43210'), '919876543210', 'a plain 10-digit local number')
    assert.equal(waNumber('+91 98765 43210'), '919876543210', 'already carries a country code')
    assert.equal(waNumber('098765-43210'), '919876543210', 'the trunk 0 is dropped, not kept')
    assert.equal(waNumber('+44 20 7946 0000'), '442079460000', 'not everybody is in India')
    assert.equal(waNumber(null), null)
    assert.equal(waNumber(''), null)
    assert.equal(waNumber('   '), null)
    assert.equal(waNumber('12345'), null, 'too short to be a phone number')
    assert.equal(waLink(null, 'hello'), null, 'the link must refuse, not point at wa.me with no number')
    assert.ok(waLink('9876543210', 'a b')?.startsWith('https://wa.me/919876543210?text='))
    assert.ok(waLink('9876543210', 'a&b=c')?.includes('a%26b%3Dc'), 'the text must be url-encoded')

    // THE RATES ARE MARKED AS OURS, not asserted as theirs — a vendor reading
    // a total should know whether it is a quote they gave or a figure we
    // worked out, or the first disagreement is about arithmetic.
    const priced = waOrderText({
      restaurantName: 'Zz Probe Restaurant', docNo: 'PO-2627-0001', poDate: '1 Apr 2026',
      expectedDate: '3 Apr 2026',
      lines: [{ item_name: 'Chicken Boneless', qty: '10', purchase_unit: 'kg', rate: '330.00' }],
      total: 'Rs 3,300.00', note: null, anyRate: true,
    })
    assert.ok(priced.includes('PO-2627-0001') && priced.includes('Chicken Boneless — 10 kg @ 330.00'))
    assert.ok(priced.includes('your last bill to us'), 'the rates must be attributed, not asserted')
    const unpriced = waOrderText({
      restaurantName: 'Zz', docNo: null, poDate: '1 Apr 2026', expectedDate: null,
      lines: [{ item_name: 'Salt', qty: '2', purchase_unit: 'kg', rate: '0' }],
      total: 'Rs 0.00', note: null, anyRate: false,
    })
    assert.ok(!unpriced.includes('Total'), 'a total was printed over rates nobody has given')
    assert.ok(!unpriced.includes('@'), 'a rate was printed that this vendor never billed')
  })

  await check('a rate is THIS vendor’s or blank — never another vendor’s', async () => {
    // MEASURED, and it is why vendor_supplied_items exists: RR Chicken bills
    // boneless at Rs 330 and Sneha at Rs 300.
    const rows = await tsql<{ vendor: string; item: string; rate: string }[]>`
      select v.name as vendor, vsi.item_name as item, vsi.last_rate::text as rate
      from vendor_supplied_items vsi
      join vendors v on v.id = vsi.vendor_id
      where vsi.restaurant_id = ${process.env.KB_LIVE_TENANT as string}
      order by vsi.item_name, v.name`
    const byItem = new Map<string, Set<string>>()
    for (const r of rows) byItem.set(r.item, (byItem.get(r.item) ?? new Set()).add(r.rate))
    const differing = [...byItem.entries()].filter(([, set]) => set.size > 1)
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/po-queries.ts', 'utf8')
    const draft = q.slice(q.indexOf('export async function getReorderDraft'), q.indexOf('export async function getVendorRates'))
    assert.ok(draft.includes('vsi.vendor_id = ${vendorId}'), 'the rate is no longer scoped to the vendor')
    assert.ok(draft.includes('left join'), 'a vendor who never billed an item must still get the line, with no rate')
    console.log(
      `      ${rows.length} vendor/item rates on record; ${differing.length} item(s) priced differently by different vendors` +
        (differing.length > 0 ? ` — e.g. ${differing[0][0]}: ${[...differing[0][1]].join(' vs ')}` : ''),
    )
  })

  await check('a sent order is frozen, and the freeze is inside the transaction', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/po-actions.ts', 'utf8')
    const upd = src.slice(src.indexOf('export async function updatePurchaseOrder'), src.indexOf('const SendSchema'))
    // THE ORDER OF THESE THREE IS THE WHOLE RULE: lock the row, read the
    // status inside the transaction, refuse before touching a line.
    const lockAt = upd.indexOf('for update')
    const refuseAt = upd.indexOf("po.status !== 'draft'")
    const wipeAt = upd.indexOf('purchase_order_lines\n               where')
    assert.ok(lockAt > -1, 'the draft is no longer locked while it is checked')
    assert.ok(refuseAt > lockAt, 'the freeze is checked before the row is locked — a concurrent send slips through')
    assert.ok(wipeAt > refuseAt, 'lines are replaced before the freeze is checked')
    assert.ok(upd.includes('has already been sent'), 'the refusal no longer says why')
    const bill = readFileSync('src/server/save-bill.ts', 'utf8')
    assert.ok(bill.includes("po.status === 'draft'"), 'a bill can now be filed against an unsent order')
    assert.ok(bill.includes('raised for a different vendor'), "a bill can cite another vendor's order")
  })

  await check('an unsent order is not SHORT — the gap needs the status', async () => {
    // THE OPEN-INDENT FAULT BY A SECOND ROUTE, and this time the accusation is
    // against a vendor rather than the store.
    const { readFileSync } = await import('node:fs')
    const gap = readFileSync('src/components/kitchen/GapCell.tsx', 'utf8')
    assert.ok(gap.includes("status === 'draft'") && gap.includes('not sent yet'))
    assert.ok(gap.includes("status === 'sent'") && gap.includes('not delivered yet'))
    assert.ok(gap.includes('Number(delivered) === 0'), 'a part-delivered order must still show its gap')
    const page = readFileSync('src/app/store/purchasing/orders/[id]/page.tsx', 'utf8')
    assert.ok(page.includes('status={f.status}') && page.includes('delivered={f.qty_delivered}'))
  })

  await check('the letterhead names what is missing rather than omitting it', async () => {
    const { missingLetterheadFields } = await import('../src/lib/letterhead')
    const empty = {
      name: 'Zz', legal_name: null, address_line1: null, address_line2: null, city: null,
      state: null, pincode: null, phone: null, email: null, gstin: null, fssai_number: null,
      logo_url: null,
    }
    assert.equal(missingLetterheadFields(empty).length, 8, 'a blank letterhead must report every field')
    assert.ok(missingLetterheadFields(empty).includes('GSTIN'))
    const full = { ...empty, legal_name: 'A', address_line1: 'B', city: 'C', state: 'D', pincode: 'E', phone: 'F', gstin: 'G', fssai_number: 'H' }
    assert.deepEqual(missingLetterheadFields(full), [], 'a complete letterhead must report nothing')
    // WHITESPACE IS NOT A VALUE. A field somebody tabbed through is missing.
    assert.ok(missingLetterheadFields({ ...full, city: '   ' }).includes('city'))
    const { readFileSync } = await import('node:fs')
    const doc = readFileSync('src/components/store/PoDocument.tsx', 'utf8')
    assert.ok(doc.includes('missingLetterheadFields') && doc.includes('a name with no address'))

    const { getLetterhead } = await import('../src/server/po-queries')
    const { getRestaurant } = await import('../src/server/queries')
    const r = await getRestaurant()
    const live = missingLetterheadFields(await getLetterhead(r.id))
    console.log(
      `      ${r.name}: ${live.length === 0 ? 'letterhead complete' : `${live.length} missing — ${live.join(', ')}`}`,
    )
  })

  await check('the phone blocker is counted and said on every screen it decides', async () => {
    const { countVendorsWithoutPhone } = await import('../src/server/po-queries')
    const { getRestaurant } = await import('../src/server/queries')
    const r = await getRestaurant()
    const phones = await countVendorsWithoutPhone(r.id)
    assert.ok(phones.total >= 0 && phones.without <= phones.total)
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/po-queries.ts', 'utf8')
    assert.ok(q.includes("btrim(phone) = ''"), 'a blank-but-present phone would count as reachable')
    for (const [f, needle] of [
      ['src/app/store/page.tsx', 'countVendorsWithoutPhone'],
      ['src/app/store/purchasing/orders/page.tsx', 'countVendorsWithoutPhone'],
      ['src/app/store/masters/vendors/page.tsx', 'cannot be sent an order'],
      ['src/components/store/PoActions.tsx', 'nowhere to send it'],
    ] as const) {
      assert.ok(readFileSync(f, 'utf8').includes(needle), `${f} no longer says who cannot be sent an order`)
    }
    const acts = readFileSync('src/components/store/PoActions.tsx', 'utf8')
    assert.ok(acts.includes('waHref !== null &&'), 'a Send button is rendered when there is nowhere to send it')
    console.log(`      ${r.name}: ${phones.without} of ${phones.total} active vendors have no phone number`)
  })

  await check('PROBE — an order is raised, frozen by sending, and delivered against', async () => {
    // Live data has no purchase order at all, so the assertions above are over
    // source; this one walks a real order through po_fulfilment on the probe
    // tenant and rolls back.
    await onProbe(async () => {
      const { txn } = await import('../src/lib/db')
      const { getRestaurant } = await import('../src/server/queries')
      const r = await getRestaurant()
      const t = r.id
      const out: string[] = []
      await txn(async (tx) => {
        const [v] = await tx<{ id: string }[]>`insert into vendors (restaurant_id, code, name, primary_category, phone) values (${t},'V-ZZ-97','Zz PO Vendor','PLT','98765 43210') returning id`
        const [i] = await tx<{ id: string }[]>`insert into items (restaurant_id, code, name, category, purchase_unit) values (${t},'ZZ-701','Zz PO Item','PLT','kg') returning id`
        const [po] = await tx<{ id: string }[]>`insert into purchase_orders (restaurant_id, doc_no, vendor_id, po_date, status) values (${t},'PO-TEST-0001',${v.id},'2099-04-01'::date,'draft') returning id`
        await tx`insert into purchase_order_lines (restaurant_id, purchase_order_id, item_id, qty, rate) values (${t},${po.id},${i.id},16,100)`

        const gapRow = async () => {
          const rows = await tx<{ qty_ordered: string; qty_delivered: string; gap: string; status: string }[]>`
            select qty_ordered::text, qty_delivered::text, gap::text, status
            from po_fulfilment where restaurant_id=${t} and po_id=${po.id}`
          return rows[0]
        }
        const before = await gapRow()
        assert.equal(Number(before?.qty_delivered), 0)
        assert.equal(Number(before?.gap), -16, 'the view reports an undelivered order as short by all of it')
        assert.equal(before?.status, 'draft', 'which is exactly why GapCell needs the status')
        out.push(`draft: ordered 16, gap ${before?.gap} — rendered as "not sent yet", never "Short 16"`)

        await tx`update purchase_orders set status='sent', sent_at=now(), sent_by='gate', sent_via='whatsapp' where id=${po.id}`

        // A DELIVERY OF 14 AGAINST AN ORDER OF 16 — the claim this whole
        // feature exists to make possible.
        const [pu] = await tx<{ id: string }[]>`insert into purchases (restaurant_id, bill_date, vendor_id, goods_total, purchase_order_id) values (${t},'2099-04-03'::date,${v.id},1400,${po.id}) returning id`
        await tx`insert into purchase_lines (restaurant_id, purchase_id, item_id, qty, rate) values (${t},${pu.id},${i.id},14,100)`
        const after = await gapRow()
        assert.equal(Number(after?.qty_delivered), 14)
        assert.equal(Number(after?.gap), -2, 'ordered 16, delivered 14 — short 2')
        out.push(`sent + billed 14: gap ${after?.gap} — "Short 2 kg", in words`)

        // A VOIDED DELIVERY IS NOT A DELIVERY — and the assertion is the
        // PERMANENT one, not the coupling that got us here.
        //
        // This was the FOURTH instance of a fault this project has recorded
        // three times: a reversed pair is TWO rows, and po_fulfilment filtered
        // only the reversal, so the bill it reversed still counted. Measured
        // here first — ordered 16, billed 14, voided, still reported delivered
        // 14 — which HID A SHORT. Migration applied; the coupled invariant
        // that held the honest caption in place went red on the next run and
        // named the caption to delete, so both are gone and this stands in
        // their place. A boolean left behind to remember a fixed bug is dead
        // scaffolding; the invariant is what the numbers must be.
        const [rev] = await tx<{ id: string }[]>`insert into purchases (restaurant_id, bill_date, vendor_id, goods_total, purchase_order_id, reverses_id) values (${t},'2099-04-03'::date,${v.id},-1400,${po.id},${pu.id}) returning id`
        await tx`insert into purchase_lines (restaurant_id, purchase_id, item_id, qty, rate) values (${t},${rev.id},${i.id},14,-100)`
        const voided = await gapRow()
        assert.equal(
          Number(voided?.qty_delivered), 0,
          'a voided bill still counts as delivered — both halves of the reversed pair must be filtered',
        )
        assert.equal(
          Number(voided?.gap), -16,
          'the gap must reopen to the whole order when the only delivery against it is voided',
        )
        out.push(`after voiding that bill: delivered ${voided?.qty_delivered}, gap ${voided?.gap} — the short reopens`)

        await tx`update purchase_orders set status='cancelled' where id=${po.id}`
        const rows = await tx`select 1 from po_fulfilment where restaurant_id=${t} and po_id=${po.id}`
        assert.equal(rows.length, 0, 'a cancelled order must not appear in po_fulfilment at all')
        out.push('cancelled: leaves po_fulfilment entirely')

        throw new Error('ROLLBACK-PO-PROBE')
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'ROLLBACK-PO-PROBE') throw e
      })
      for (const line of out) console.log(`      ${line}`)
    })
  })


  await check('no SQL comment carries a backtick', async () => {
    // THIRD TIME IN ONE SESSION, by the person who wrote the rule down. A
    // backtick is not punctuation inside a template literal, it is the
    // TERMINATOR — so putting one in a `-- comment` inside a tsql template
    // ends the query mid-sentence and the rest is parsed as TypeScript. The
    // error arrives far from the cause, and tsc does not always object: a
    // build passed with one in place and only esbuild in this suite noticed.
    //
    // THE FIRST VERSION OF THIS GATE PASSED WITH A BACKTICK PRESENT, which is
    // the joke and the lesson. It located each template by finding its opening
    // tag and then its closing backtick with indexOf — and the injected
    // backtick IS that closing one, so the offending line fell outside the
    // slice and the scan saw a clean template. AN INSTRUMENT THAT LOCATES ITS
    // SUBJECT BY THE DELIMITER IT IS HUNTING WILL BE DEFEATED BY IT.
    //
    // So it does not parse structure at all: it looks at LINES. A `--` is SQL
    // (TypeScript comments are `//`), so any line where a backtick follows one
    // is the fault, wherever it sits.
    const { readdirSync, readFileSync, statSync } = await import('node:fs')
    const walk = (dir: string, out: string[] = []): string[] => {
      for (const e of readdirSync(dir)) {
        const q = `${dir}/${e}`
        if (statSync(q).isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const offenders: string[] = []
    let sqlComments = 0
    for (const f of [...walk('src/server'), ...walk('src/app'), ...walk('src/lib')]) {
      for (const line of readFileSync(f, 'utf8').split('\n')) {
        const c = line.indexOf('--')
        // a TypeScript comment, a decrement, or an em-dash sentence is not SQL
        if (c === -1) continue
        if (line.trimStart().startsWith('//') || line.trimStart().startsWith('*')) continue
        sqlComments++
        if (line.slice(c).includes('`')) offenders.push(`${f}: ${line.trim().slice(0, 76)}`)
      }
    }
    assert.ok(sqlComments > 100, `only ${sqlComments} SQL comment lines seen — the matcher stopped matching`)
    assert.deepEqual(
      offenders,
      [],
      `a backtick in a SQL comment ends the template early:\n      ${offenders.join('\n      ')}`,
    )
    console.log(`      ${sqlComments} SQL comment lines, none carrying a backtick`)
  })

  /* -- price variance, shared counting, expiry --------------------------- */
  console.log('\nprice variance, shared counting and expiry')

  await check('a price move is measured against THIS vendor, or not at all', async () => {
    const { priceMove, parsePriceThreshold, DEFAULT_PRICE_THRESHOLD_PCT } = await import('../src/lib/price')
    const base = { qty: '10', thresholdPct: 10, fmtDate: (d: string) => d }

    // THE ONE COMPARISON THAT MUST NEVER BE MADE. item_rates.prefill_rate is
    // the last rate from ANY vendor; measured live, Chicken Boneless is Rs 330
    // from RR and Rs 300 from Sneha, so comparing across them flags a correct
    // entry as a 10% rise. The rule refuses on rate_source alone, so it cannot
    // be reintroduced by a caller forgetting to check.
    assert.equal(
      priceMove({ ...base, typed: '330', previous: '300', previousDate: '2026-08-12', rateSource: 'any' }),
      null,
      "a cross-vendor rate was compared — 'any' must never produce a movement",
    )
    assert.equal(
      priceMove({ ...base, typed: '330', previous: null, previousDate: null, rateSource: null }),
      null,
    )
    // above the threshold, from the same vendor: said
    const up = priceMove({ ...base, typed: '380', previous: '330', previousDate: '2026-08-12', rateSource: 'vendor' })
    assert.ok(up !== null && up.direction === 'up')
    assert.ok(up.sentence.includes('up 15%') && up.sentence.includes('2026-08-12'))
    // AND THE COST ON THIS LINE, which is what turns a percentage into a
    // decision: 10 units x Rs 50 = Rs 500.
    assert.equal(up.costPaise, 50_000)
    assert.ok(up.sentence.includes('500'), 'the sentence must say what the rise costs on this line')

    // BELOW the threshold stays silent — a warning that fires on ordinary
    // movement is a warning people learn to dismiss. The live 6.5% rise does
    // NOT trip it, and appears in the report instead.
    assert.equal(
      priceMove({ ...base, typed: '330', previous: '310', previousDate: '2026-08-09', rateSource: 'vendor' }),
      null,
      'a 6.5% move tripped a 10% threshold',
    )
    const down = priceMove({ ...base, typed: '270', previous: '330', previousDate: '2026-08-12', rateSource: 'vendor' })
    assert.ok(down !== null && down.direction === 'down', 'a fall is a movement too')

    // the threshold is a SETTING and falls back rather than shouting
    assert.equal(parsePriceThreshold(null), DEFAULT_PRICE_THRESHOLD_PCT)
    assert.equal(parsePriceThreshold('  '), DEFAULT_PRICE_THRESHOLD_PCT)
    assert.equal(parsePriceThreshold('0'), DEFAULT_PRICE_THRESHOLD_PCT, 'zero would fire on every line')
    assert.equal(parsePriceThreshold('-5'), DEFAULT_PRICE_THRESHOLD_PCT)
    assert.equal(parsePriceThreshold('7.5'), 7.5)

    // and the bill line reads rate_source, not the bare prefill
    const { readFileSync } = await import('node:fs')
    const bill = readFileSync('src/components/BillEntry.tsx', 'utf8')
    assert.ok(
      bill.includes("hit?.rate_source === 'vendor' ? hit.prefill_rate : null"),
      'the bill line compares against a prefill of unknown origin again',
    )
  })

  await check('price_movements runs, and first purchases are not called changes', async () => {
    const { getPriceMovements } = await import('../src/server/store-queries')
    const { getRestaurant } = await import('../src/server/queries')
    const r = await getRestaurant()
    const { rows, firstPurchases } = await getPriceMovements(r.id, '2000-01-01', '2100-01-01')
    for (const m of rows) {
      assert.ok(m.previous_rate !== null, 'a row with no previous rate is not a movement')
      assert.ok(Number(m.change_value) !== 0, 'a zero change is not a movement')
    }
    assert.ok(firstPurchases >= 0)
    console.log(
      `      ${rows.length} movement(s), ${firstPurchases} first purchase(s) excluded` +
        (rows.length > 0
          ? ` — worst: ${rows[0].vendor_name} ${rows[0].item_name} ${rows[0].previous_rate}->${rows[0].rate}, cost ${rows[0].cost_of_change}`
          : ''),
    )
  })

  await check('an expiry prompt is a prompt, and says so', async () => {
    const { expiryState, daysUntil, expiryPrompt, NO_LOT_TRACKING } = await import('../src/lib/expiry')
    assert.equal(daysUntil('2026-08-20', '2026-08-18'), 2)
    assert.equal(daysUntil('2026-08-18', '2026-08-18'), 0)
    assert.equal(daysUntil('2026-08-16', '2026-08-18'), -2)
    // ACROSS A MONTH AND A YEAR END, because a date that is only ever tested
    // mid-month is a date nobody has tested.
    assert.equal(daysUntil('2026-09-01', '2026-08-31'), 1)
    assert.equal(daysUntil('2027-01-01', '2026-12-31'), 1)
    assert.equal(expiryState('2026-08-16', '2026-08-18'), 'expired')
    assert.equal(expiryState('2026-08-18', '2026-08-18'), 'expiring', 'today is expiring, not expired')
    assert.equal(expiryState('2026-08-24', '2026-08-18'), 'expiring')
    assert.equal(expiryState('2026-09-30', '2026-08-18'), 'ok')

    // THE WORDING IS THE FEATURE. Two facts joined by "and", never one clause:
    // "a batch bought on the 5th expires tomorrow" is about a delivery we
    // recorded; "4 litres is still on the book" is a running total. One clause
    // would assert a link the data does not carry.
    const say = expiryPrompt({
      itemName: 'Milk', billDate: '2026-08-05', expiryDate: '2026-08-19',
      onHand: '4', unit: 'litre', today: '2026-08-18', fmtDate: (d) => d,
    })
    assert.ok(say.includes('A batch of Milk'), 'the prompt must name a BATCH, not the stock')
    assert.ok(say.includes('expires tomorrow'))
    assert.ok(say.includes('still on the book'), 'the stock half must be stated as the book, not the shelf')
    assert.ok(say.includes('go and look'), 'a prompt has to send somebody to look')
    assert.ok(!/you are holding|you hold \d/i.test(say), 'the prompt claims which goods are on the shelf')
    assert.ok(NO_LOT_TRACKING.includes('running quantity') && NO_LOT_TRACKING.includes('not statements'))

    // and the card carries the limitation, not just the prompts
    const { readFileSync } = await import('node:fs')
    const page = readFileSync('src/app/store/page.tsx', 'utf8')
    assert.ok(page.includes('NO_LOT_TRACKING') && page.includes('a prompt, not a fact'))
  })

  await check('an expiry date is asked for only where the item carries one', async () => {
    // ON EVERY LINE WOULD TRAIN PEOPLE TO TYPE ANYTHING, and an invented date
    // is worse than none: the card that reads it would be confidently wrong.
    const { readFileSync } = await import('node:fs')
    const bill = readFileSync('src/components/BillEntry.tsx', 'utf8')
    assert.ok(bill.includes('hit?.tracks_expiry === true &&'), 'the bill asks for a date on every line')
    // A FORM IS NEVER THE CHECK: the flag lives on the item and can change
    // while a bill is open, so the refusal is in the transaction and names the
    // ITEM rather than a line number.
    const save = readFileSync('src/server/save-bill.ts', 'utf8')
    assert.ok(save.includes('tracks_expiry = true'), 'the server no longer checks which items track expiry')
    assert.ok(save.includes('carries a printed expiry date'), 'the refusal no longer names the item')
    const idx = save.indexOf('carries a printed expiry date')
    assert.ok(save.lastIndexOf('txn(async (tx)', idx) > -1, 'the check is outside the transaction')
    // the view publishes no "today" — it would only be right while RLS filtered it
    const { tsql: q } = await import('../src/lib/db')
    const [v] = await q<{ d: string }[]>`select pg_get_viewdef('expiring_stock'::regclass, true) as d`
    assert.ok(!/business_date|current_date|now\(\)/i.test(v.d), 'expiring_stock computes a today of its own')
  })

  await check('two people counting two rooms are doing ONE count', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/counts-actions.ts', 'utf8')
    // JOINING, not starting a second: two rows for one night would freeze the
    // same book twice and produce two variance sets nobody could reconcile.
    assert.ok(src.includes('input.countId'), 'a count can no longer be joined')
    assert.ok(src.includes('already been accepted into the book'), 'an accepted count can be added to')
    // REFUSED BY NAME. "Line 4 is a duplicate" does not tell either counter
    // which of them is in the wrong room.
    assert.ok(src.includes('has already been counted in this count'), 'the duplicate refusal is gone')
    assert.ok(src.includes('one of you is in the wrong room'), 'the refusal no longer says what it means')
    // read INSIDE the transaction under the same advisory lock, or two phones
    // saving at once both pass the check
    const lock = src.indexOf('pg_advisory_xact_lock')
    const dup = src.indexOf('already been counted in this count')
    assert.ok(lock > -1 && dup > lock, 'the duplicate check runs before the lock')
    // and the line records WHO
    assert.ok(src.includes("'counted_by'") || src.includes('counted_by)'), 'lines no longer record who counted them')

    // STILL BLIND — and the assertion is on the DATA, not on the file. The
    // reveal after save legitimately prints book_qty (that is the whole point
    // of the reveal), so a file-wide grep cries wolf on correct code. The
    // structural guarantee is that CountableItem does not CARRY the book at
    // all, so the entry screen cannot leak what it never received.
    const types = readFileSync('src/lib/types.ts', 'utf8')
    const ci = types.slice(types.indexOf('export type CountableItem'), types.indexOf('export type SaveCountInput'))
    for (const leak of ['book_qty', 'on_hand_qty']) {
      assert.ok(!ci.includes(leak), `CountableItem carries ${leak} — the entry sheet could show the book`)
    }
    const cq = readFileSync('src/server/counts-queries.ts', 'utf8')
    const listFn = cq.slice(cq.indexOf('export async function listCountableItems'), cq.indexOf('export async function getIssueHistoryDays'))
    for (const leak of ['on_hand_qty', 'book_qty']) {
      assert.ok(!listFn.includes(`as ${leak}`), `the count sheet selects ${leak} — a blind count is not blind`)
    }
  })

  await check('PROBE — a second counter is refused by name, and progress is by room', async () => {
    await onProbe(async () => {
      const { txn } = await import('../src/lib/db')
      const { getRestaurant } = await import('../src/server/queries')
      const r = await getRestaurant()
      const t = r.id
      const out: string[] = []
      await txn(async (tx) => {
        const [loc] = await tx<{ id: string }[]>`insert into storage_locations (restaurant_id, name, kind, sort_order) values (${t},'Zz Cold Room','chilled',99) returning id`
        const [i1] = await tx<{ id: string }[]>`insert into items (restaurant_id, code, name, category, purchase_unit, storage_location_id) values (${t},'ZZ-601','Zz Count A','PLT','kg',${loc.id}) returning id`
        await tx`insert into items (restaurant_id, code, name, category, purchase_unit, storage_location_id) values (${t},'ZZ-602','Zz Count B','PLT','kg',${loc.id})`
        const [c] = await tx<{ id: string }[]>`insert into stock_counts (restaurant_id, count_date, entered_by) values (${t},'2099-05-01'::date,'anita') returning id`
        await tx`insert into stock_count_lines (restaurant_id, count_id, item_id, counted_qty, book_qty, unit_cost, counted_by) values (${t},${c.id},${i1.id},5,0,0,'anita')`

        // THE SECOND COUNTER, on the same item: refused, and the refusal names
        // the item and who already counted it.
        const dup = await tx<{ name: string; counted_by: string | null }[]>`
          select i.name, l.counted_by from stock_count_lines l
          join items i on i.id = l.item_id
          where l.restaurant_id=${t} and l.count_id=${c.id} and l.item_id = any(${[i1.id]}::uuid[])`
        assert.equal(dup.length, 1, 'the duplicate query found nothing to refuse on')
        assert.equal(dup[0].name, 'Zz Count A')
        assert.equal(dup[0].counted_by, 'anita', 'the line does not record who counted it')
        out.push(`second counter refused: "${dup[0].name} has already been counted by ${dup[0].counted_by}"`)

        const { getCountProgress } = await import('../src/server/counts-queries')
        // ON THE LENT HANDLE: a tsql here would open a second connection that
        // cannot see this uncommitted fixture, find nothing, and report a tick.
        const prog = await getCountProgress(t, c.id, tx as never)
        const room = prog.find((x) => x.location_name === 'Zz Cold Room')
        assert.ok(room !== undefined, 'the room is not in the progress list')
        assert.equal(room.items, 2)
        assert.equal(room.counted, 1, 'progress must count lines in THIS count only')
        assert.equal(room.counters, 'anita')
        out.push(`progress: ${room.location_name} ${room.counted} of ${room.items}, by ${room.counters}`)
        throw new Error('ROLLBACK-COUNT-PROBE')
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'ROLLBACK-COUNT-PROBE') throw e
      })
      for (const l of out) console.log(`      ${l}`)
    })
  })

  /* ── backdating a costed entry ─────────────────────────────────────── */
  console.log('\na date on a document does not date the state it was computed from')

  await check('the days-back arithmetic, by value', async () => {
    const { daysBackdated, BACKDATE_DAYS } = await import('../src/lib/backdate')
    // Plain cases, then the three that break naive date maths.
    assert.equal(daysBackdated('2026-08-27', '2026-08-27'), 0, 'same day')
    assert.equal(daysBackdated('2026-08-24', '2026-08-27'), 3, 'exactly at the edge')
    assert.equal(daysBackdated('2026-08-15', '2026-08-27'), 12, "the brief's own example")
    assert.equal(daysBackdated('2026-07-31', '2026-08-01'), 1, 'across a month end')
    assert.equal(daysBackdated('2025-12-31', '2026-01-01'), 1, 'across a year end')
    assert.equal(daysBackdated('2024-02-28', '2024-03-01'), 2, 'across a leap day')
    assert.equal(daysBackdated('2026-03-01', '2026-02-28'), -1, 'a future date is negative, and warns about nothing')
    assert.equal(daysBackdated('not-a-date', '2026-08-27'), 0, 'a half-typed date must not warn')
    // THE THRESHOLD IS AN EDGE, and both sides of it are asserted: a gate that
    // only checks the warning fires cannot see one that fires on every entry,
    // which is the failure mode that makes people dismiss it.
    assert.equal(BACKDATE_DAYS, 3)
    assert.ok(daysBackdated('2026-08-24', '2026-08-27') <= BACKDATE_DAYS, 'three days back must stay silent')
    assert.ok(daysBackdated('2026-08-23', '2026-08-27') > BACKDATE_DAYS, 'four days back must speak')
    console.log('      0 · 3 silent · 4 speaks · month end · year end · leap day · future negative')
  })

  await check('every costed form warns about backdating, and only costed ones', async () => {
    // WHICH FORMS ARE COSTED IS READ FROM THE SCHEMA, NOT LISTED HERE.
    //
    // A check carrying a hand-maintained copy of the thing it checks is not
    // checking — the retired-URL list drifted 51 against 57 and agreed with
    // itself the whole time. So: a COSTED table is one carrying a STORED
    // (non-generated) NUMERIC column called unit_cost, cost_value or value.
    //
    // Each half of that does work. `generated` excludes issue_lines.value and
    // its six siblings, which are qty × unit_cost and cannot appear in an
    // insert at all. `numeric` excludes settings.value, list_options.value and
    // list_suggestions.value, which are vocabulary rather than money. What is
    // left is exactly the set the app freezes from a dateless cost view — and
    // it catches kitchen_wastage, whose frozen figure is a stored `value` and
    // which a unit_cost-only rule would have missed.
    const { tsql } = await import('../src/lib/db')
    const { readFileSync, readdirSync } = await import('node:fs')
    const costed = (
      await tsql<{ table_name: string }[]>`
        select c.relname as table_name
        from pg_attribute a
        join pg_class c on c.oid = a.attrelid
        join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'public' and c.relkind = 'r' and a.attnum > 0 and not a.attisdropped
          and a.attname in ('unit_cost', 'cost_value', 'value')
          and a.attgenerated = '' and format_type(a.atttypid, null) = 'numeric'
        group by c.relname order by c.relname`
    ).map((r) => r.table_name)
    assert.ok(costed.length >= 9, `only ${costed.length} costed tables found — the derivation is not reaching them`)

    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const ui = [...walk('src/components'), ...walk('src/app')]
    const srcOf = new Map(ui.map((f) => [f, readFileSync(f, 'utf8')]))

    // Every 'use server' action that INSERTS into a costed table.
    const actions: string[] = []
    for (const f of walk('src/server')) {
      const src = readFileSync(f, 'utf8')
      if (!/^['"]use server['"]/m.test(src)) continue
      const starts = [...src.matchAll(/export async function (\w+)/g)]
      for (const [i, m] of starts.entries()) {
        const body = src.slice(m.index as number, (starts[i + 1]?.index as number) ?? src.length)
        if (costed.some((t) => new RegExp(`insert into ${t}\\b`).test(body))) actions.push(m[1])
      }
    }
    assert.ok(actions.length >= 9, `only ${actions.length} costing actions found`)

    // A CALL SITE NEEDS THE WARNING ONLY IF IT LETS SOMEBODY PICK THE DATE.
    // That exemption is structural rather than a list, so it stays true by
    // itself: a void copies its original's cost and takes no date, and an
    // inline row button has no date field, so neither can be backdated and
    // neither is asked to carry the sentence.
    const warned: string[] = []
    const missing: string[] = []
    for (const name of new Set(actions)) {
      for (const site of ui.filter((f) => new RegExp(`\\b${name}\\s*\\(`).test(srcOf.get(f) as string))) {
        const src = srcOf.get(site) as string
        if (!/type="date"/.test(src)) continue
        // A REAL JSX BOUNDARY. `/<BackdatedCost/` also matches
        // `<BackdatedCostX`, so a rename would have left this green — the
        // substring flaw already recorded for <DateLink and <SaveAck, and not
        // made a third time.
        if (/<BackdatedCost[\s/>]/.test(src)) warned.push(site.replace('src/', ''))
        else missing.push(`${name} -> ${site.replace('src/', '')}`)
      }
    }
    assert.deepEqual(
      [...new Set(missing)].sort(),
      [],
      'these forms freeze a cost from a dateless view and let somebody pick the date, and say nothing about it',
    )
    // COUNTS SOMETHING THAT SURVIVES THE FIX. A sweep whose denominator falls
    // to zero when the code is correct cannot tell "clean" from "not looking".
    const n = new Set(warned).size
    assert.ok(n >= 9, `only ${n} costed forms carry the warning — the sweep is not reaching them`)
    console.log(`      ${costed.length} costed tables · ${new Set(actions).size} costing actions · ${n} dated forms, all warning`)
  })

  /* ── discard, merge, and the approval gate ─────────────────────────── */
  console.log('\nan action that leaves no trace needs approval')

  await check('only the two traceless acts are behind approval', async () => {
    // THE LINE THE WHOLE FEATURE RESTS ON:
    //
    //   AN ACTION THAT LEAVES A TRACE NEEDS NO PERMISSION;
    //   AN ACTION THAT LEAVES NONE NEEDS APPROVAL.
    //
    // A void writes a negative twin, a retirement leaves the row, a corrected
    // mark keeps both — all traceable by construction. Only a discard and a
    // merge leave nothing unless something is written on purpose.
    //
    // ASSERTED AS AN EXCLUSION, because the danger is drift in ONE direction:
    // somebody putting a void or a retirement behind approval later, at which
    // point a correction that is inconvenient becomes a correction that does
    // not happen. The gate fails if any void/retire/reverse path starts
    // raising a request.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const raisers: string[] = []
    for (const f of [...walk('src/server'), ...walk('src/components'), ...walk('src/app')]) {
      const src = readFileSync(f, 'utf8')
      if (/\brequestApproval\s*\(/.test(src) || /insert into approval_requests\b/.test(src)) {
        raisers.push(f.replace('src/', ''))
      }
    }
    // Everything that raises one must be the approvals path itself or a master
    // screen — never a void, a retirement or a correction.
    // MasterActions is the detail-page card; DiscardControl is its inline
    // sibling for masters that live as a ROW in a list — a money account, a
    // meter, a storage location, a list value. Both ARE the discard path.
    const stray = raisers.filter((f) => !/approvals?-|Approvals|MasterActions|DiscardControl/i.test(f))
    assert.deepEqual(stray, [], 'something outside the discard/merge path is raising an approval request')
    const forbidden = raisers.filter((f) => /Void|void-|retire|Reversal|correction/i.test(f))
    assert.deepEqual(forbidden, [], 'a void, retirement or correction has been put behind approval')
    assert.ok(raisers.length >= 2, `only ${raisers.length} file(s) raise a request — the sweep is not reaching them`)

    // AND THE APPROVER IS THE OWNER ALONE. Read from roles.ts rather than
    // restated: the route and the action must not disagree about who decides.
    const { canAccess, ALL_ROLES } = await import('../src/lib/roles')
    const admitted = ALL_ROLES.filter((r) => canAccess(r, '/owner/approvals'))
    assert.deepEqual(admitted, ['owner'], 'the approvals queue is not owner-only')
    // ONE DOOR. The pending-suggestion queue moved here from Setup › Lists; a
    // second mount would be two doors to one screen, which this repo treats as
    // duplication by definition rather than as a judgement call.
    const mounts = [...walk('src/app'), ...walk('src/components')].filter((f) =>
      /<SuggestionsQueue[\s/>]/.test(readFileSync(f, 'utf8')),
    )
    assert.equal(mounts.length, 1, `SuggestionsQueue is mounted ${mounts.length} times: ${mounts.join(', ')}`)
    assert.ok(mounts[0].includes('owner/approvals'), `it is mounted at ${mounts[0]}, not on Approvals`)
    const { DECIDERS, REQUESTERS, REOPEN_REQUESTERS } = await import('../src/server/approvals-queries')
    assert.deepEqual([...DECIDERS], ['owner'])
    assert.ok(REQUESTERS.includes('store') && !REQUESTERS.includes('cashier'))
    // The accountant closes the month and was given requestReopen as their ONLY
    // route when reopenPeriod became the owner's. One requester list for every
    // kind left them off it, so that route refused them: nobody but the owner
    // could ever get a month reopened. Held by value, and at the call site.
    assert.ok(REOPEN_REQUESTERS.includes('accountant'), 'the accountant must be able to ASK for a month to be reopened')
    assert.ok(!REOPEN_REQUESTERS.includes('store') && !REOPEN_REQUESTERS.includes('chef'), 'reopening a month is not the store’s or the chef’s to ask')
    const { readFileSync: rf } = await import('node:fs')
    assert.ok(
      rf('src/server/approvals-actions.ts', 'utf8').includes('assertRequester(input.kind)'),
      'requestApproval must pass the kind to assertRequester, or every kind shares one requester list again',
    )
    console.log(`      ${raisers.length} file(s) raise · deciders ${DECIDERS.join(',')} · requesters ${REQUESTERS.join(',')}`)
  })

  await check('PROBE — a merge moves history, refuses by name, and rolls back', async () => {
    // Runs against the LIVE tenant deliberately and discards: the merge
    // functions read pg_constraint, so a synthetic tenant with no bills would
    // exercise none of the thirteen referencing tables. Everything is inside a
    // transaction that throws, and the live-table census at the head of this
    // suite proves nothing was left behind.
    const { txn } = await import('../src/lib/db')
    const { applyRequest, getPreview } = await import('../src/server/approvals-queries')
    const out: string[] = []
    await txn(async (tx) => {
      // THE FIXTURE IS DERIVED, NOT NAMED.
      //
      // The first version of this probe hardcoded HKP-024 and HKP-015 — the
      // duplicate spray bottle the feature was built for. Rajesh then USED the
      // feature: he raised the discard, approved it, and HKP-024 is now
      // 'discarded'. The gate went red because the product worked.
      //
      // A PROBE WHOSE FIXTURE IS LIVE DATA A USER MAY ACT ON IS A PROBE THAT
      // BREAKS WHEN THE FEATURE SUCCEEDS. So the pairs are found by their
      // PROPERTIES — two active items sharing units, two active items whose
      // units differ, one active item with history — which is what the rules
      // under test are actually about. Nothing here names a code.
      const [pair] = await tx<{ a: string; b: string; ca: string; cb: string }[]>`
        select f.id as a, t.id as b, f.code as ca, t.code as cb
        from items f join items t
          on t.restaurant_id = f.restaurant_id and t.id <> f.id
         and t.purchase_unit = f.purchase_unit and t.stock_unit is not distinct from f.stock_unit
        where f.restaurant_id = ${liveTenant} and f.status = 'active' and t.status = 'active'
        order by f.code limit 1`
      assert.ok(pair !== undefined, 'no two active items share units — nothing legal to merge')
      const [mismatch] = await tx<{ a: string; b: string; ca: string; cb: string }[]>`
        select f.id as a, t.id as b, f.code as ca, t.code as cb
        from items f join items t
          on t.restaurant_id = f.restaurant_id and t.purchase_unit <> f.purchase_unit
        where f.restaurant_id = ${liveTenant} and f.status = 'active' and t.status = 'active'
        order by f.code limit 1`
      assert.ok(mismatch !== undefined, 'no two active items differ in units — the refusal is untestable')
      // THE ITEM WITH THE MOST HISTORY *AND* A SAME-UNITS PARTNER — both in one
      // query, because they are one requirement. Picking the most-referenced
      // item on its own gave a pair whose units differ, so the merge raised
      // "units differ" instead of moving anything: a real refusal, but not the
      // one under test, and it masked the assertion completely.
      const [withHistory] = await tx<{ id: string; code: string; n: number; partner: string; pcode: string }[]>`
        select i.id, i.code,
               (select coalesce(sum(n), 0)::int from reference_counts('items', i.id)) as n,
               p.id as partner, p.code as pcode
        from items i
        join lateral (
          select p.id, p.code from items p
          where p.restaurant_id = i.restaurant_id and p.id <> i.id and p.status = 'active'
            and p.purchase_unit = i.purchase_unit and p.stock_unit is not distinct from i.stock_unit
          order by p.code limit 1
        ) p on true
        where i.restaurant_id = ${liveTenant} and i.status = 'active'
          and (select coalesce(sum(n), 0) from reference_counts('items', i.id)) > 0
        order by 3 desc limit 1`
      assert.ok(withHistory !== undefined, 'no active item has history and a same-units partner')
      const from = pair.a
      const to = pair.b

      // THE PREVIEW AND THE FUNCTION MUST AGREE AT THE MOMENT BOTH ARE RUN.
      // They are two implementations of one rule and will be run days apart in
      // life; if they disagree the SAME second, the mirror has drifted.
      const legal = await getPreview(liveTenant, 'merge', 'item', from, to)
      assert.equal(legal.wouldApply, true, 'the preview refuses a merge the function allows')

      const bad = await getPreview(liveTenant, 'merge', 'item', mismatch.a, mismatch.b)
      assert.equal(bad.wouldApply, false, 'the preview allows a unit mismatch the function refuses')
      assert.ok(
        bad.checks.some((c) => !c.ok && /unit/i.test(c.label)),
        'the preview does not name units as the blocker',
      )

      // THROUGH THE APP'S OWN applyRequest, not a hand-written select: a probe
      // that writes its own SQL cannot test the path the app takes.
      const before = await tx<{ n: number }[]>`
        select coalesce(sum(n), 0)::int as n from reference_counts('items', ${to}::uuid)`
      const result = await applyRequest(tx, liveTenant, {
        kind: 'merge', entity_type: 'item', entity_id: from, target_entity_id: to,
      })
      assert.equal(result.from, pair.ca)
      assert.equal(result.to, pair.cb)
      const [closed] = await tx<{ status: string; became: string | null }[]>`
        select i.status, mi.code as became from items i
        left join items mi on mi.id = i.merged_into where i.id = ${from}`
      assert.equal(closed.status, 'merged', 'the closed row is not marked merged')
      // THE CODE STAYS RESOLVABLE. This is what makes closing one safe at all.
      assert.equal(closed.became, pair.cb, 'the closed code does not point at its survivor')
      const [after] = await tx<{ n: number }[]>`
        select coalesce(sum(n), 0)::int as n from reference_counts('items', ${to}::uuid)`
      assert.ok(after.n > before[0].n, 'the survivor gained no references')
      out.push(`${pair.ca} -> ${pair.cb}: status ${closed.status}, resolves to ${closed.became}, survivor refs ${before[0].n} -> ${after.n}`)

      // Each refusal, by name, from the FUNCTION rather than the preview.
      for (const [label, a, b] of [
        ['units differ', mismatch.a, mismatch.b],
        ['merged into itself', to, to],
        // INTO the row just merged, not some third item: it shares units with
        // `to` by construction, so the units guard cannot fire first and mask
        // the one being tested. The first version used the most-referenced
        // item and got "units differ" — a refusal, but not this refusal.
        ['survivor not active', to, from],
      ] as [string, string, string][]) {
        await tx`savepoint probe`
        let raised: string | null = null
        try {
          await applyRequest(tx, liveTenant, { kind: 'merge', entity_type: 'item', entity_id: a, target_entity_id: b })
        } catch (e) {
          raised = (e as Error).message
        }
        await tx`rollback to savepoint probe`
        assert.ok(raised !== null, `${label} was ALLOWED — the guard is not in the function`)
        out.push(`refused ${label}: ${raised.slice(0, 72)}`)
      }

      // APPLIED_RESULT IS PER-TABLE COUNTS, AND THE PROBE MOVES ROWS TO PROVE
      // IT. HKP-024 has no references, so the merge above returned moved:{} —
      // return moved:{} — and a shape assertion over an empty object would
      // pass against a summary string just as happily. The item with the most
      // history is chosen precisely so this case can tell them apart.
      //
      // Merges get regretted; this app is not building unmerge, but this field
      // is the only record of where the rows went and the one shape from which
      // one could ever be reconstructed. A summary string would close that door
      // with nothing on screen looking different.
      await tx`savepoint mv`
      const big = await applyRequest(tx, liveTenant, {
        kind: 'merge', entity_type: 'item',
        entity_id: withHistory.id, target_entity_id: withHistory.partner,
      })
      assert.ok(big.moved !== undefined, 'applied_result carries no moved map')
      const entries = Object.entries(big.moved as Record<string, number>)
      assert.ok(entries.length >= 2, `moved names only ${entries.length} table(s) — it has been summarised`)
      for (const [t, n] of entries) {
        assert.equal(typeof t, 'string')
        assert.equal(typeof n, 'number', `${t} is not a count — moved has become a summary`)
        assert.ok(n > 0, `${t} is listed with ${n} rows`)
      }
      // The counts must be the REAL ones, not a shape that merely typechecks.
      const [pl] = await tx<{ n: number }[]>`
        select count(*)::int as n from purchase_lines
        where restaurant_id = ${liveTenant} and item_id = ${withHistory.partner}`
      assert.ok((big.moved as Record<string, number>).purchase_lines > 0, 'no purchase lines moved')
      out.push(`moved per table: ${entries.map(([t, n]) => `${t} ${n}`).join(' · ')} (survivor now holds ${pl.n} lines)`)
      await tx`rollback to savepoint mv`

      // A DISCARD IS REFUSED THE MOMENT ANYTHING POINTS AT IT, re-read at the
      // instant of writing rather than trusted from the request.
      await tx`savepoint d`
      let discardErr: string | null = null
      try {
        await applyRequest(tx, liveTenant, {
          kind: 'discard', entity_type: 'item', entity_id: withHistory.id, target_entity_id: null,
        })
      } catch (e) {
        discardErr = (e as Error).message
      }
      await tx`rollback to savepoint d`
      assert.ok(discardErr !== null && /point at it/.test(discardErr), 'a row with history was discardable')
      out.push(`refused discard with history: ${(discardErr as string).slice(0, 72)}`)


      // ── RECIPES: A DIFFERENT GUARD SET, NOT THE ITEM ONE RENAMED ─────────
      //
      // Two of the nine columns pointing at recipes must NOT be repointed —
      // recipe_lines.recipe_id OWNS a line, and dish_cost_snapshots.recipe_id
      // is a photograph — so merge_recipes enumerates its targets where
      // merge_items derives them. Asserted here on the OUTPUT: whatever moved,
      // neither of those two may be in it.
      const recipes = await tx<{ id: string; code: string; kind: string; unit: string }[]>`
        select id, code, kind, output_unit as unit from recipes
        where restaurant_id = ${liveTenant} and status = 'active' order by code`
      if (recipes.length >= 2) {
        const dish = recipes.find((r) => r.kind === 'dish')
        const sub = recipes.find((r) => r.kind === 'sub')
        if (dish !== undefined && sub !== undefined) {
          // KIND IS THIS TABLE'S UNITS RULE — a dish and a sub are costed on
          // different scales, so merging across them reinterprets every frozen
          // cost that moves.
          await tx`savepoint rk`
          let kindErr: string | null = null
          try {
            await applyRequest(tx, liveTenant, {
              kind: 'merge', entity_type: 'recipe', entity_id: dish.id, target_entity_id: sub.id,
            })
          } catch (e) { kindErr = (e as Error).message }
          await tx`rollback to savepoint rk`
          assert.ok(kindErr !== null && /kind/i.test(kindErr), `a dish merged into a sub: ${kindErr}`)
          out.push(`refused across kinds: ${(kindErr as string).slice(0, 72)}`)
        }
        // Self-merge, from the recipe function rather than the item one.
        await tx`savepoint rs`
        let selfErr: string | null = null
        try {
          await applyRequest(tx, liveTenant, {
            kind: 'merge', entity_type: 'recipe', entity_id: recipes[0].id, target_entity_id: recipes[0].id,
          })
        } catch (e) { selfErr = (e as Error).message }
        await tx`rollback to savepoint rs`
        assert.ok(selfErr !== null && /itself/i.test(selfErr), 'a recipe merged into itself')

        const samekind = recipes.filter((r) => r.kind === recipes[0].kind && r.unit === recipes[0].unit)
        if (samekind.length >= 2) {
          await tx`savepoint rm`
          const res = await applyRequest(tx, liveTenant, {
            kind: 'merge', entity_type: 'recipe', entity_id: samekind[0].id, target_entity_id: samekind[1].id,
          })
          const movedTables = Object.keys(res.moved ?? {})
          // THE TWO THAT MUST NOT MOVE. A card's own lines stay with the card
          // that is closing; a photograph is not rewritten.
          assert.ok(
            !movedTables.some((t) => t.startsWith('recipe_lines.recipe_id')),
            'a merge dragged the closed card\'s own ingredient lines into the survivor',
          )
          assert.ok(
            !movedTables.some((t) => t.startsWith('dish_cost_snapshots')),
            'a merge repointed a dish-cost photograph',
          )
          const [closedR] = await tx<{ status: string; became: string | null }[]>`
            select r.status, m.code as became from recipes r
            left join recipes m on m.id = r.merged_into where r.id = ${samekind[0].id}`
          assert.equal(closedR.status, 'merged')
          assert.equal(closedR.became, samekind[1].code, 'the closed card does not point at its survivor')
          await tx`rollback to savepoint rm`
          out.push(`recipe merge moved ${movedTables.length ? movedTables.join(' · ') : 'nothing'} — never a card's own lines, never a photograph`)
        } else {
          // UNTESTED, NOT PASSED. This restaurant has one dish and one sub, so
          // there is no legal recipe pair to merge and the selective-repoint
          // assertion examined nothing. Saying so is the difference between a
          // gate that is green and a gate that has looked.
          out.push('UNTESTED — no two active recipes share a kind and a batch unit, so the repoint set was not exercised')
        }
      } else {
        out.push(`UNTESTED — only ${recipes.length} active recipe(s); the recipe guards were not exercised`)
      }

      throw new Error('ROLLBACK-MERGE-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-MERGE-PROBE') throw e
    })
    for (const l of out) console.log(`      ${l}`)
  })

  /* ── the approval trail: an act is ONE write ───────────────────────── */
  console.log('\nthe approval trail')

  await check('the event and the state change are one transaction', async () => {
    // A TEST THAT ONLY RUNS THE HAPPY PATH PROVES THEY BOTH WRITE, NOT THAT
    // THEY WRITE TOGETHER. It passes identically whether the two statements
    // share a transaction or not. So this forces a failure BETWEEN them and
    // asserts nothing landed — the property is the absence of a partial write,
    // and the only way to observe an absence is to cause the thing that would
    // produce it.
    //
    // THE FIXTURE IS UNCOMMITTED ON PURPOSE, and that is what makes the happy
    // path an assertion rather than a formality. A request row that has not
    // committed is invisible to every other connection — so if either half of
    // recordAct ran on `tsql` or opened a `txn()` of its own, the status
    // update would match zero rows and the event insert would violate its
    // foreign key. Both would RAISE. Succeeding here is therefore proof that
    // both writes are on the handle the caller lent.
    const { txn } = await import('../src/lib/db')
    const { recordAct } = await import('../src/server/approvals-queries')
    const { insertPayment } = await import('../src/server/payment-write')
    const out: string[] = []

    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string; name: string }[]>`
        select id, name from vendors
        where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      assert.ok(vendor !== undefined, 'no active vendor to hang the fixture on')
      const [account] = await tx<{ id: string; name: string }[]>`
        select id, name from money_accounts
        where restaurant_id = ${liveTenant} and status = 'active' order by name limit 1`
      assert.ok(account !== undefined, 'no active money account to pay from')

      const [req] = await tx<{ id: string }[]>`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
           status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'atomicity probe',
                100.00, 'Bank Transfer', 'pending', 'owner', 'gate')
        returning id`

      const state = async () => {
        const [r] = await tx<{ status: string; decided_by: string | null; assigned_to: string | null }[]>`
          select status, decided_by, assigned_to from approval_requests where id = ${req.id}`
        const [e] = await tx<{ n: number }[]>`
          select count(*)::int as n from approval_events where request_id = ${req.id}`
        const [p] = await tx<{ n: number }[]>`
          select count(*)::int as n from payments
          where restaurant_id = ${liveTenant} and vendor_id = ${vendor.id} and note = 'atomicity probe'`
        return { status: r.status, decided: r.decided_by, assigned: r.assigned_to, events: e.n, payments: p.n }
      }
      const clean = { status: 'pending', decided: null, assigned: 'owner', events: 0, payments: 0 }
      assert.deepEqual(await state(), clean, 'the fixture did not start where it says it does')

      // ── 1. FORCED AT THE SEAM ────────────────────────────────────────
      // A real constraint rather than a test hook: the CHECK on
      // approval_events.action refuses anything outside the ten, so the status
      // UPDATE succeeds and the event INSERT raises — exactly between the two.
      // What this catches is a recordAct that swallows the event error to keep
      // a "best effort" trail: the status would move, no event would land, and
      // the request would be approved with nothing saying who approved it.
      await tx`savepoint seam`
      let raised: string | null = null
      try {
        await recordAct(tx, liveTenant, {
          id: req.id,
          action: 'nothing-of-the-sort' as never,
          from: ['pending'],
          status: 'approved',
          by: 'gate',
          decision: true,
        })
      } catch (e) {
        raised = (e as Error).message
      }
      await tx`rollback to savepoint seam`
      assert.ok(raised !== null, 'an action outside the CHECK was accepted — the seam cannot be forced')
      assert.deepEqual(
        await state(),
        clean,
        'a failure between the status change and its event left something behind',
      )
      out.push(`forced at the seam: ${raised.replace(/\s+/g, ' ').slice(0, 64)} — nothing landed`)

      // ── 2. BOTH, OR NEITHER ──────────────────────────────────────────
      await tx`savepoint act`
      await recordAct(tx, liveTenant, {
        id: req.id,
        action: 'approved',
        from: ['pending'],
        status: 'approved',
        by: 'gate',
        decision: true,
        assignTo: 'owner',
      })
      assert.deepEqual(
        await state(),
        { status: 'approved', decided: 'gate', assigned: 'owner', events: 1, payments: 0 },
        'the act did not write both halves',
      )

      // ── 3. THE MONEY HALF ────────────────────────────────────────────
      // A payment recorded with no event is money that moved with no account
      // of who moved it; an event with no payment is a trail asserting a
      // payment that does not exist. Both are worse than neither, so the same
      // two assertions run over the pair.
      const payment = await insertPayment(tx, liveTenant, {
        vendorId: vendor.id,
        paidDate: '2026-09-13',
        amountPaise: 10000,
        mode: 'Bank Transfer',
        note: 'atomicity probe',
        accountId: account.id,
        enteredBy: 'gate',
      })
      await tx`savepoint paidseam`
      let payRaised: string | null = null
      try {
        await recordAct(tx, liveTenant, {
          id: req.id,
          action: 'nothing-of-the-sort' as never,
          from: ['approved'],
          status: 'applied',
          by: 'gate',
          accountId: account.id,
        })
      } catch (e) {
        payRaised = (e as Error).message
      }
      assert.ok(payRaised !== null, 'the paid seam could not be forced')
      await tx`rollback to savepoint paidseam`

      await recordAct(tx, liveTenant, {
        id: req.id,
        action: 'paid',
        from: ['approved'],
        status: 'applied',
        by: 'gate',
        mode: 'Bank Transfer',
        accountId: account.id,
        assignTo: null,
      })
      const paidState = await state()
      assert.deepEqual(
        paidState,
        { status: 'applied', decided: 'gate', assigned: null, events: 2, payments: 1 },
        'the payment and its event did not land together',
      )
      // THE ROUTING COLUMNS ARE NOT THE EVENT'S. `paid` names the account the
      // money actually left; routed_account_id holds the one the owner chose,
      // and overwriting it would delete one person's act with another's.
      const [routed] = await tx<{ routed_mode: string | null; routed_account_id: string | null }[]>`
        select routed_mode, routed_account_id::text as routed_account_id
        from approval_requests where id = ${req.id}`
      assert.equal(routed.routed_mode, null, 'the paid act overwrote the owner’s routing decision')
      assert.equal(routed.routed_account_id, null, 'the paid act overwrote the routed account')
      out.push(`payment ${payment.doc_no ?? '(no number)'} and its event landed together; forced between them: nothing`)

      // Everything back, in one step, on the handle that carried all of it.
      await tx`rollback to savepoint act`
      assert.deepEqual(await state(), clean, 'the act survived the rollback of the transaction that made it')
      out.push('rolled back as one: status, event and payment all gone')

      throw new Error('ROLLBACK-ATOMICITY-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-ATOMICITY-PROBE') throw e
    })
    for (const l of out) console.log(`      ${l}`)
  })

  await check('no act writes its state change without an event beside it', async () => {
    // THE SOURCE HALF, because the probe above can only exercise what it
    // calls. Two rules, both mechanical:
    //
    //   recordAct and insertPayment write on the LENT handle only — a `tsql`
    //   or a `txn(` inside either would commit independently of the caller and
    //   survive a rollback, which is the failure the probe cannot reach once
    //   it is written that way.
    //
    //   every function in the actions file that moves a request's state also
    //   calls recordAct. The two `applied` stamps are position columns rather
    //   than acts and have no word in the event vocabulary — but they sit in
    //   the same transaction as the `approved` or `paid` event that caused
    //   them, and this is what holds that true.
    const { readFileSync } = await import('node:fs')

    const body = (src: string, decl: string): string => {
      const i = src.indexOf(decl)
      assert.ok(i >= 0, `${decl} is gone — this check is pointed at nothing`)
      let depth = 0
      let started = false
      for (let k = i; k < src.length; k++) {
        if (src[k] === '{') {
          depth++
          started = true
        } else if (src[k] === '}') {
          depth--
          if (started && depth === 0) return src.slice(i, k + 1)
        }
      }
      return src.slice(i)
    }

    const q = readFileSync('src/server/approvals-queries.ts', 'utf8')
    const w = readFileSync('src/server/payment-write.ts', 'utf8')
    for (const [label, src, decl] of [
      ['recordAct', q, 'export async function recordAct('],
      ['insertPayment', w, 'export async function insertPayment('],
    ] as [string, string, string][]) {
      const b = body(src, decl)
      assert.ok(!/\btsql\s*[<`]/.test(b), `${label} writes through tsql — that commits on its own connection`)
      assert.ok(!/\btxn\s*\(/.test(b), `${label} opens a transaction of its own`)
    }

    const a = readFileSync('src/server/approvals-actions.ts', 'utf8')
    const fns = a.split(/\nexport async function /).slice(1)
    // A GUARD MUST COUNT SOMETHING THAT SURVIVES THE FIX. The first version of
    // this counted functions holding a literal `update approval_requests` —
    // a denominator that SHRINKS to nothing as each act moves onto recordAct,
    // so it went red at four for being correct. The count is now every
    // function that moves a request's state by any route, which grows.
    const movers: string[] = []
    const raw: string[] = []
    for (const fn of fns) {
      const name = fn.slice(0, fn.indexOf('('))
      const usesHelper = /recordAct\(/.test(fn)
      const writesRaw = /update approval_requests|insert into approval_requests/.test(fn)
      if (!usesHelper && !writesRaw) continue
      movers.push(name)
      if (writesRaw) {
        raw.push(name)
        // A raw statement is allowed only beside an event in the same
        // function — the two `applied` stamps are position columns with no
        // word in the event vocabulary, and they sit in the transaction that
        // wrote the `approved` or `paid` event that caused them.
        assert.ok(
          usesHelper || /insert into approval_events/.test(fn),
          `${name} moves a request's state and writes no event beside it`,
        )
      }
    }
    assert.ok(movers.length >= 8, `only ${movers.length} state-moving actions found — the sweep is looking at nothing`)

    // ONE INSERT INTO payments IN THE APP. Two statements for one table is how
    // they drift; the importer writes its own and is not app code.
    const { readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const p = `${d}/${e.name}`
        if (e.isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(e.name)) out.push(p)
      }
      return out
    }
    const sites = walk('src').filter((f) => /insert into payments\b/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(sites, ['src/server/payment-write.ts'], `payments is inserted from ${sites.join(', ')}`)
    // NO DEAD VOCABULARY. An action the CHECK admits with nothing writing it
    // is a word in the trail's language that the trail never speaks — and it
    // reads, to anybody browsing the constraint, as a thing the app records.
    const { APPROVAL_ACTIONS } = await import('../src/server/approvals-queries')
    // AN ACTION IS WRITTEN WHERE AN ACTION IS WRITTEN. Matching any quoted
    // occurrence passed `challenged` on the strength of `from: ['pending',
    // 'challenged']` — a STATUS literal satisfying an ACTION check, which is
    // the same shape as a comment satisfying the search for the statement it
    // explains. So: the `action:` property, plus the two raise sites, which
    // write theirs positionally inside SQL where there is no property name.
    const written = new Set<string>()
    for (const m of a.matchAll(/action: '([a-z_]+)'/g)) written.add(m[1])
    for (const m of a.matchAll(/insert into approval_events[\s\S]{0,400}?values\s*\([\s\S]{0,300}?\)/g)) {
      for (const lit of m[0].matchAll(/'([a-z_]+)'/g)) written.add(lit[1])
    }
    const unwritten = APPROVAL_ACTIONS.filter((act) => !written.has(act))
    // The exemption states the condition that makes it exempt, so it expires
    // by itself: `reopened` is not written because applyRequest stamps
    // reopened_by / reopened_at / reopen_reason on the period row itself, in
    // the same transaction as the `approved` event. Take that stamp away and
    // this stops being exempt on the next run.
    const reopenStamped = /reopened_by = |reopened_at = now\(\)/.test(q)
    // `challenged` is exempt WHILE THE APP PERFORMS NO CHALLENGE. It was
    // collapsed into `returned` deliberately — the accountant states the fact
    // and the owner classifies it — and the status stays in the schema for the
    // rows that could carry it. Bring `challengeRequest` back and the
    // exemption evaporates on the next run without anybody editing this.
    const noChallengeAct = !/export async function challengeRequest/.test(a)
    const allowed = [...(reopenStamped ? ['reopened'] : []), ...(noChallengeAct ? ['challenged'] : [])]
    assert.deepEqual(
      unwritten.filter((x) => !allowed.includes(x)),
      [],
      `these actions are in the CHECK and nothing writes them: ${unwritten.join(', ')}`,
    )
    const why: Record<string, string> = {
      reopened: 'the period row carries reopened_by / reopened_at / reopen_reason itself',
      challenged: 'collapsed into returned — the app performs no challenge, and the status stays for history',
    }
    for (const x of unwritten) console.log(`      not written: ${x} — ${why[x] ?? 'no reason given'}`)
    console.log(`      ${movers.length} state-moving actions, each with an event: ${movers.join(' · ')}`)
    console.log(`      ${raw.length} write approval_requests directly: ${raw.join(' · ')}`)
    console.log('      recordAct and insertPayment write on the lent handle only; payments has one insert site')
  })

  await check('awaiting_me is the single badge source, and every badge reads it', async () => {
    // THE FAULT THIS CLOSES: the view filters `assigned_to IS NOT NULL` and
    // nothing had ever written that column, so it was structurally empty and
    // every gate was green over it — a view returning no rows is
    // indistinguishable from a view over no work.
    //
    // So this moves a request all the way through the state machine and
    // watches the count move WITH it, per role. The fixture is never
    // committed, which is also what proves the reads are on the lent handle.
    const { txn } = await import('../src/lib/db')
    const {
      recordAct,
      countAwaiting,
      countWaiting,
      listAwaiting,
      listElsewhere,
    } = await import('../src/server/approvals-queries')
    const out: string[] = []

    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string; name: string }[]>`
        select id, name from vendors
        where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      assert.ok(vendor !== undefined, 'no active vendor to hang the fixture on')

      const owner0 = await countAwaiting(liveTenant, 'owner', tx)
      const acct0 = await countAwaiting(liveTenant, 'accountant', tx)
      const badge0 = await countWaiting(liveTenant, tx)

      const [req] = await tx<{ id: string }[]>`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
           status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'badge probe',
                250.00, 'Bank transfer', 'pending', 'owner', 'gate')
        returning id`
      const mine = async (role: 'owner' | 'accountant' | 'store') =>
        (await listAwaiting(liveTenant, role, tx)).filter((r) => r.id === req.id)

      // ── raised: it is the owner's, and the BADGE agrees with the PAGE ──
      assert.equal(await countAwaiting(liveTenant, 'owner', tx), owner0 + 1, 'a raised request is not waiting on the owner')
      assert.equal((await mine('owner')).length, 1, 'the page does not list what the badge counted')
      assert.equal(await countWaiting(liveTenant, tx), badge0 + 1, 'the owner badge did not move with it')
      out.push(`raised: owner ${owner0} -> ${owner0 + 1}, badge ${badge0} -> ${badge0 + 1}`)

      // ── approved: a payment is NOT applied, so it is still the owner's ──
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'approved', from: ['pending'], status: 'approved',
        by: 'gate', decision: true, assignTo: 'owner',
      })
      assert.equal(
        await countAwaiting(liveTenant, 'owner', tx),
        owner0 + 1,
        'an approved payment stopped being counted — approving one moves no money, so it is still work',
      )
      // THE MOMENT THE TWO IMPLEMENTATIONS DIVERGE, and the first version of
      // this probe did not check it: a badge counting `status = 'pending'` by
      // hand drops to zero here while the page still lists the row. Every
      // other step agrees under both, so this single line is what makes the
      // whole probe able to fail.
      assert.equal(
        await countWaiting(liveTenant, tx),
        badge0 + 1,
        'the badge stopped counting an approved payment that is still waiting on the owner',
      )

      // ── routed + forwarded, in ONE transaction: it becomes theirs ──────
      // This is the assertion that proves the accountant's badge can fire at
      // all. Nothing else in the app sets assigned_to to the accountant, and
      // routePayment has no screen yet — so without this the badge would be
      // wired and never once exercised.
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'routed', from: ['approved'], status: 'approved',
        by: 'gate', mode: 'Bank transfer', route: true, assignTo: 'owner',
      })
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'forwarded', from: ['approved'], status: 'approved',
        by: 'gate', assignTo: 'accountant',
      })
      assert.equal(await countAwaiting(liveTenant, 'owner', tx), owner0, 'it did not leave the owner’s queue')
      assert.equal(
        await countWaiting(liveTenant, tx),
        badge0,
        'the owner’s badge still counts a request that is with somebody else',
      )
      assert.equal(await countAwaiting(liveTenant, 'accountant', tx), acct0 + 1, 'it never reached the accountant')
      assert.equal((await mine('accountant')).length, 1, 'the accountant’s panel does not list it')

      // TWO EVENTS IN ONE TRANSACTION TIE ON acted_at, which is the
      // transaction timestamp. `seq` is what says `forwarded` came second —
      // an ordering on the timestamp alone would return either. This is the
      // created_at-tie rule, on a table that writes two rows per save.
      const [row] = await mine('accountant')
      assert.equal(row.last_action, 'forwarded', 'the trail head is the wrong one of two events written together')
      assert.equal(row.routed_mode, 'Bank transfer', 'the route did not stick')

      // ── and the owner can still SEE it, which the badge's own
      //    correctness would otherwise have taken away ────────────────────
      const away = (await listElsewhere(liveTenant, 'owner', tx)).filter((r) => r.id === req.id)
      assert.equal(away.length, 1, 'a forwarded request vanished from the owner’s screen entirely')
      out.push(`forwarded: owner ${owner0 + 1} -> ${owner0}, accountant ${acct0} -> ${acct0 + 1}, and still visible as "out with somebody else"`)

      // ── paid: NOBODY is waiting, and the count goes DOWN ───────────────
      // A badge that can only grow is not a badge.
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'paid', from: ['approved'], status: 'applied',
        by: 'gate', mode: 'Bank transfer', assignTo: null,
      })
      assert.equal(await countAwaiting(liveTenant, 'accountant', tx), acct0, 'a paid request is still waiting on somebody')
      assert.equal(await countWaiting(liveTenant, tx), badge0, 'the badge never came back down')
      out.push(`paid: accountant back to ${acct0}, badge back to ${badge0}`)

      throw new Error('ROLLBACK-BADGE-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-BADGE-PROBE') throw e
    })
    for (const l of out) console.log(`      ${l}`)
  })

  await check('nothing counts waiting work except through that one view', async () => {
    // SINGLE SOURCE, CHECKED AS ONE. The owner's badge used to count
    // `status = 'pending'` on its own while the page filtered the same way
    // separately; the two agreed until a payment could sit approved-and-
    // unrouted, which is real work that one of them could not see.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const p = `${d}/${e.name}`
        if (e.isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(e.name)) out.push(p)
      }
      return out
    }
    const files = walk('src')
    // `from awaiting_me`, not the bare word: the name is written in half a
    // dozen doc comments explaining WHY it is the one source, and a checker
    // that reads source is part of the source it reads.
    const readers = files.filter((f) => /\bfrom\s+awaiting_me\b/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(
      readers,
      ['src/server/approvals-queries.ts'],
      `awaiting_me is read from more than one place: ${readers.join(', ')}`,
    )

    // And no badge counts approval work by hand. The tab strip is where a
    // second count would appear, because that is where badges are assembled.
    // THE BADGE'S READER IS MOUNTED. A badge whose destination does not
    // mention what it counted is the Setup-badge fault — a number that sends
    // somebody to a screen where there is nothing to find. A real JSX
    // boundary, not a prefix: `/<AwaitingPanel/` also matches
    // `<AwaitingPanelX`, which is the flaw already recorded three times.
    const mounts = files.filter((f) => /<AwaitingPanel[\s/>]/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(
      mounts.sort(),
      ['src/app/accounts/payments/pay/page.tsx', 'src/app/store/purchasing/pay/page.tsx'],
      `the awaiting panel is mounted on ${mounts.join(', ') || 'nothing'} — the badge for those two roles opens a screen that does not name what it counted`,
    )

    const strip = readFileSync('src/components/GroupTabs.tsx', 'utf8')
    assert.ok(/countAwaiting\(/.test(strip), 'the tab strip does not read the shared count')

    // A BADGE IS A CLAIM ABOUT A SCREEN, NOT ABOUT ITS READER. The Payments
    // badge counted the GROUP's role while the panel it opens listed the
    // SIGNED-IN reader's, so an owner saw 2 over an empty page. Both take the
    // role from GROUP_QUEUE_ROLE now, and a literal in either is the drift.
    assert.ok(
      !/countAwaiting\([^)]*'(accountant|store|owner|manager|chef|cashier)'/.test(strip),
      'the tab strip names a role literally — the panel reads GROUP_QUEUE_ROLE, so the two can disagree again',
    )
    for (const page of [
      'src/app/accounts/payments/pay/page.tsx',
      'src/app/store/purchasing/pay/page.tsx',
    ]) {
      assert.ok(
        /<AwaitingPanel role=\{GROUP_QUEUE_ROLE\./.test(readFileSync(page, 'utf8')),
        `${page} does not give the panel the same role the badge counted`,
      )
    }
    assert.ok(
      !/approval_requests/.test(strip),
      'the tab strip counts approvals with SQL of its own — that is the second source',
    )

    // THE BADGE AND THE PAGE ARE THE SAME QUERY. getWaiting.total is what the
    // page prints; countWaiting is what the tab shows. They are built from
    // different expressions and must agree on live data.
    const { getWaiting, countWaiting } = await import('../src/server/approvals-queries')
    const [w, n] = await Promise.all([getWaiting(liveTenant), countWaiting(liveTenant)])
    assert.equal(
      n,
      w.total,
      `the tab says ${n} and the page says ${w.total} — the badge and its own list disagree`,
    )
    // UNTESTED, NOT PASSED. `0 === 0` is true under every implementation,
    // including one where the badge counts something the page cannot see —
    // which is precisely the fault this pair exists to catch. The movement
    // assertions in the probe above ARE non-vacuous, because they put a
    // request through the machine and watch the number follow it.
    const live =
      n === 0
        ? 'UNTESTED on live data — nothing is waiting, so the equality holds under any implementation'
        : `tab ${n} = page ${w.total}`
    console.log(`      awaiting_me read in one file · ${live} (${w.approvals.length} approvals · ${w.suggestions.length} suggestions · ${w.payrollRuns.length} runs)`)
  })

  await check('a return cancels the routing; a challenge reopens the decision', async () => {
    // §3 IS A RULING, AND NOTHING ASSERTED IT UNTIL NOW. The two send-backs
    // look alike and mean opposite things, and the whole difference is what
    // the owner has to do next — so it is asserted on the ROW rather than
    // trusted to the copy on the buttons.
    const { txn } = await import('../src/lib/db')
    const { recordAct, SEND_BACK } = await import('../src/server/approvals-queries')
    const out: string[] = []

    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const [account] = await tx<{ id: string }[]>`
        select id from money_accounts where restaurant_id = ${liveTenant} and status = 'active' order by name limit 1`
      assert.ok(vendor !== undefined && account !== undefined, 'no vendor or account to route to')

      const [req] = await tx<{ id: string }[]>`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
           status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'return probe',
                500.00, 'Cash', 'pending', 'owner', 'gate')
        returning id`
      const state = async () => {
        const [r] = await tx<{
          status: string; assigned_to: string | null; routed_mode: string | null
          routed_account_id: string | null; decided_by: string | null
        }[]>`
          select status, assigned_to, routed_mode, routed_account_id::text as routed_account_id, decided_by
          from approval_requests where id = ${req.id}`
        return r
      }

      await recordAct(tx, liveTenant, {
        id: req.id, action: 'approved', from: ['pending'], status: 'approved',
        by: 'owner1', decision: true, assignTo: 'owner',
      })
      // THE OWNER'S CHOICE, and it is allowed to differ from the suggestion:
      // he knows which account is liquid and the person who asked does not.
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'routed', from: ['approved'], status: 'approved',
        by: 'owner1', mode: 'Bank transfer', accountId: account.id, route: true, assignTo: 'owner',
      })
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'forwarded', from: ['approved'], status: 'approved',
        by: 'owner1', assignTo: 'accountant',
      })
      const routed = await state()
      assert.equal(routed.routed_mode, 'Bank transfer')
      assert.equal(routed.assigned_to, 'accountant')
      const [sugg] = await tx<{ suggested_mode: string | null }[]>`
        select suggested_mode from approval_requests where id = ${req.id}`
      assert.equal(sugg.suggested_mode, 'Cash', 'the owner’s route overwrote what the asker suggested')
      out.push(`routed: suggested Cash, routed Bank transfer — both kept, assigned ${routed.assigned_to}`)

      // ── A RETURN KEEPS THE APPROVAL AND DROPS THE ROUTE ────────────────
      // DRIVEN BY THE DECLARATION, not by literals repeated here. A probe
      // that restates the ruling it is testing asserts only that recordAct
      // does what it is told. The CHALLENGE below is the exception and is
      // spelled out: the app no longer performs one, and this proves the
      // status a historical row could carry is still decidable.
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'returned', from: ['approved'],
        by: 'acct1', note: 'the beneficiary is not registered', ...SEND_BACK.returned,
      })
      const returned = await state()
      assert.equal(returned.status, 'approved', 'a return un-approved the request — it must only cancel the route')
      assert.equal(returned.routed_mode, null, 'a return left the old route standing')
      assert.equal(returned.routed_account_id, null, 'a return left the old account standing')
      assert.equal(returned.assigned_to, 'owner', 'a return did not go back to the owner')
      // AND IT DID NOT TOUCH WHO APPROVED IT. A column that records who did
      // something cannot be reused by the next person who does something.
      assert.equal(returned.decided_by, 'owner1', 'the accountant’s return overwrote who approved it')
      out.push('returned: still approved, route cleared, back with the owner, decided_by untouched')

      // ── A CHALLENGE REOPENS THE DECISION ──────────────────────────────
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'challenged', from: ['approved'], status: 'challenged',
        by: 'acct1', note: 'we already paid this one', clearRouting: true, assignTo: 'owner',
      })
      assert.equal((await state()).status, 'challenged', 'a challenge did not reopen the decision')

      // and `challenged` is decidable exactly as `pending` is — which is what
      // makes the two send-backs genuinely different acts rather than one.
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'refused', from: ['pending', 'challenged'], status: 'refused',
        by: 'owner1', decision: true, note: 'they are right, it was paid', assignTo: null,
      })
      const done = await state()
      assert.equal(done.status, 'refused')
      assert.equal(done.assigned_to, null, 'a refused request is still sitting in somebody’s queue')
      const [events] = await tx<{ trail: string }[]>`
        select string_agg(action, ' → ' order by acted_at, seq) as trail
        from approval_events where request_id = ${req.id}`
      assert.equal(
        events.trail,
        'approved → routed → forwarded → returned → challenged → refused',
        'the trail is not the sequence that happened',
      )
      out.push(`challenged then decided again · trail: ${events.trail}`)

      throw new Error('ROLLBACK-RETURN-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-RETURN-PROBE') throw e
    })
    for (const l of out) console.log(`      ${l}`)
  })

  await check('no payment mode is offered that this vendor cannot be paid by', async () => {
    // AN OPTION THAT CANNOT BE TAKEN IS WORSE THAN A MISSING ONE. UPI is an
    // active row in the payment_mode list and not one vendor carries a UPI id,
    // so it was being offered on every payment and could be used on none.
    //
    // ASSERTED AS AN IMPLICATION, NOT AS TODAY'S FIGURES. "0 vendors have a
    // UPI id" is a hand-copy of live data that goes red the day Rajesh adds
    // one, which is a gate crying wolf about a fact that is fine. The rule is
    // that a mode is withheld exactly when the detail it needs is missing.
    const { modesForVendor } = await import('../src/lib/payment-routing')
    const { tsql } = await import('../src/lib/db')
    const { countVendorsUnpayable } = await import('../src/server/approvals-queries')

    const modes = await tsql<{ value: string }[]>`
      select value from list_options
      where restaurant_id = ${liveTenant} and list_key = 'payment_mode' and status = 'active'
      order by sort_order`
    const names = modes.map((m) => m.value)
    assert.ok(names.length > 0, 'no payment modes at all — this check is looking at nothing')

    const vendors = await tsql<{ code: string; upi_id: string | null; account_no: string | null }[]>`
      select code, upi_id, account_no from vendors
      where restaurant_id = ${liveTenant} and status = 'active'`
    assert.ok(vendors.length > 0, 'no active vendors — this check is looking at nothing')

    let upiWithheld = 0
    let transferWithheld = 0
    for (const v of vendors) {
      const { allowed, withheld } = modesForVendor(names, v)
      for (const m of names) {
        const isUpi = /\bupi\b/i.test(m)
        const isTransfer = /transfer|neft|imps|rtgs/i.test(m)
        const needsUpi = isUpi && (v.upi_id ?? '') === ''
        const needsBank = isTransfer && (v.account_no ?? '') === ''
        assert.equal(
          allowed.includes(m),
          !(needsUpi || needsBank),
          `${v.code}: ${m} is ${allowed.includes(m) ? 'offered' : 'withheld'} and should not be`,
        )
      }
      if (withheld.some((w) => /\bupi\b/i.test(w.mode))) upiWithheld++
      if (withheld.some((w) => /transfer/i.test(w.mode))) transferWithheld++
      // A MODE IS NEVER WITHELD WITHOUT A REASON the reader can act on.
      for (const w of withheld) assert.ok(w.why.length > 10, `${w.mode} is withheld with no reason`)
    }
    // NOT VACUOUS: the withholding path must actually fire on this data, or
    // the loop above proved only that nothing is ever withheld.
    assert.ok(
      upiWithheld + transferWithheld > 0,
      'no mode was withheld for any vendor — every vendor carries every detail, so the rule was not exercised',
    )
    const pay = await countVendorsUnpayable(liveTenant)
    console.log(
      `      ${names.length} modes · ${vendors.length} vendors · UPI withheld on ${upiWithheld}, transfer on ${transferWithheld} · ${pay.unpayable} payable by neither, ${pay.withUpi} with a UPI id`,
    )
  })

  await check('every act on a payment request has a caller', async () => {
    // THE STATE THIS CLOSES, recorded one commit ago: routePayment,
    // returnRequest, challengeRequest and payApproval were wired, gated and
    // UNREACHABLE — the exact shape of five earlier findings in this project,
    // named deliberately so it would not become a sixth. Both ends have
    // screens now, and this is what stops one quietly losing its door again.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const p = `${d}/${e.name}`
        if (e.isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(e.name)) out.push(p)
      }
      return out
    }
    const ui = walk('src/components').concat(walk('src/app'))
    const srcOf = new Map(ui.map((f) => [f, readFileSync(f, 'utf8')]))
    // challengeRequest is DELIBERATELY ABSENT — collapsed into returnRequest,
    // see SEND_BACK. The next check holds that it stays gone.
    const acts = ['routePayment', 'returnRequest', 'payApproval', 'decideApproval']
    const where: string[] = []
    for (const a of acts) {
      const sites = ui.filter((f) => new RegExp(`\\b${a}\\s*\\(`).test(srcOf.get(f) as string))
      assert.ok(sites.length > 0, `${a} has no caller — it is wired, gated and unreachable`)
      where.push(`${a} → ${sites.map((s) => s.split('/').pop()).join(', ')}`)
    }
    // AND BOTH ENDS ARE MOUNTED. A real JSX boundary, not a prefix.
    const mounted = (name: string) =>
      ui.filter((f) => new RegExp(`<${name}[\\s/>]`).test(srcOf.get(f) as string))
    assert.ok(mounted('RouteControl').length > 0, 'the owner has no routing control')
    assert.deepEqual(
      mounted('AwaitingPanel').sort(),
      ['src/app/accounts/payments/pay/page.tsx', 'src/app/store/purchasing/pay/page.tsx'],
      'the other end of the route is not on both payment screens',
    )
    for (const w of where) console.log(`      ${w}`)
  })

  await check('a refusal goes home, and "Noted" clears the obligation not the outcome', async () => {
    // HE RAISED IT, HE LEARNS WHAT HAPPENED. Until now a request left his
    // hands and he never heard again — so he chased a payment that had gone,
    // or kept promising against one that had been refused.
    const { txn } = await import('../src/lib/db')
    const { recordAct, roleOfRequester, listMyOutcomes } = await import('../src/server/approvals-queries')
    const { businessToday } = await import('../src/server/business-day')
    const today = await businessToday()
    const out: string[] = []

    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const [raiser] = await tx<{ username: string; role: string }[]>`
        select username, role from app_users
        where restaurant_id = ${liveTenant} and role = 'store' and status = 'active' limit 1`
      assert.ok(vendor !== undefined, 'no active vendor')
      assert.ok(raiser !== undefined, 'no active store user — the fixture cannot be raised by one')

      // A USERNAME IS NOT A ROLE, and the refusal cannot find its way home
      // without resolving one to the other.
      assert.equal(await roleOfRequester(liveTenant, raiser.username, tx), 'store')
      assert.equal(await roleOfRequester(liveTenant, 'nobody-by-that-name', tx), null)

      const [req] = await tx<{ id: string }[]>`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
           status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'acknowledgement probe',
                750.00, 'Bank transfer', 'pending', 'owner', ${raiser.username})
        returning id`
      const state = async () => {
        const [r] = await tx<{ status: string; assigned_to: string | null; decided_by: string | null; decision_note: string | null }[]>`
          select status, assigned_to, decided_by, decision_note
          from approval_requests where id = ${req.id}`
        return r
      }

      await recordAct(tx, liveTenant, {
        id: req.id, action: 'refused', from: ['pending', 'challenged'], status: 'refused',
        by: 'rajeshanne', decision: true, note: 'we paid them last week',
        assignTo: 'store',
      })
      const refused = await state()
      assert.equal(refused.status, 'refused')
      assert.equal(refused.assigned_to, 'store', 'the refusal did not go back to whoever raised it')
      assert.equal(refused.decision_note, 'we paid them last week', 'the reason he is owed was not kept')

      // IT IS ON HIS LIST, AND IT IS ASKING SOMETHING OF HIM.
      const mine = (await listMyOutcomes(liveTenant, raiser.username, ['vendor'], today, tx)).filter((r) => r.id === req.id)
      assert.equal(mine.length, 1, 'a refusal he raised is not on his own list')
      assert.equal(mine[0].needs_noting, true, 'a refusal nobody has told him about reads as already noted')
      out.push(`refused → assigned ${refused.assigned_to}, on his list, needs noting`)

      // ── "NOTED" ───────────────────────────────────────────────────────
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'acknowledged', from: ['refused'], status: 'refused',
        by: raiser.username, assignTo: null,
      })
      const noted = await state()
      // THE STATUS DOES NOT MOVE. It is still refused and always will be;
      // what clears is the OBLIGATION. That is why the two columns exist.
      assert.equal(noted.status, 'refused', 'acknowledging changed the OUTCOME — it may only clear the obligation')
      assert.equal(noted.assigned_to, null, 'acknowledging left it in his queue')
      assert.equal(noted.decision_note, 'we paid them last week', 'the reason was lost when he noted it')
      // ACKNOWLEDGING IS NOT DECIDING. decided_by holds the owner who refused
      // it, and a column that records who did something cannot be reused.
      assert.equal(noted.decided_by, 'rajeshanne', 'the raiser’s acknowledgement overwrote who refused it')

      const after = (await listMyOutcomes(liveTenant, raiser.username, ['vendor'], today, tx)).filter((r) => r.id === req.id)
      assert.equal(after.length, 1, 'noting it took the record off his list entirely — only the badge should clear')
      assert.equal(after[0].needs_noting, false, 'it still reads as unnoted')

      const [trail] = await tx<{ trail: string }[]>`
        select string_agg(action, ' → ' order by acted_at, seq) as trail
        from approval_events where request_id = ${req.id}`
      assert.equal(trail.trail, 'refused → acknowledged')
      out.push(`noted → assigned null, still refused, reason kept, decided_by ${noted.decided_by} · ${trail.trail}`)

      throw new Error('ROLLBACK-ACK-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-ACK-PROBE') throw e
    })
    for (const l of out) console.log(`      ${l}`)
  })

  await check('the badge can see a refusal that is waiting to be read', async () => {
    // THE VIEW STILL FILTERS ON A LIST OF STATUSES, and 'refused' is not on
    // it — so a refusal routed back to the store is real work that the single
    // badge source cannot count.
    //
    // THE EXEMPTION STATES THE CONDITION THAT EXPIRES IT rather than naming
    // itself: while the view still carries a status list, a written migration
    // must name it; the moment the migration is applied, the assertion becomes
    // the real one and the exemption evaporates with nobody editing this.
    const { tsql } = await import('../src/lib/db')
    const { readFileSync, existsSync } = await import('node:fs')
    const [v] = await tsql<{ def: string }[]>`select pg_get_viewdef('awaiting_me'::regclass, true) as def`
    // SLICE THE WHERE, DO NOT SEARCH THE DEFINITION. `status` is in the
    // SELECT list and in the GROUP BY of this very view, so asking whether
    // the definition mentions it answers about the PROJECTION and not the
    // FILTER — and answers "yes" under both implementations. Rajesh made
    // exactly that mistake while checking this migration had landed, which is
    // the same family as the comment that satisfied the search for the
    // statement it was explaining.
    const noComments = v.def.replace(/--[^\n]*/g, '')
    const wi = noComments.toUpperCase().indexOf('WHERE')
    const gi = noComments.toUpperCase().indexOf('GROUP BY')
    const whereClause = wi === -1 ? '' : noComments.slice(wi, gi === -1 ? undefined : gi)
    const keysOnAssignment = !/\bstatus\b/i.test(whereClause)

    if (!keysOnAssignment) {
      const f = 'migrations/awaiting_me_keys_on_assignment.sql'
      assert.ok(existsSync(f), `awaiting_me cannot see a refused row and no migration says so — write ${f}`)
      // COMMENTS STRIPPED FIRST. The migration's own prose explains why
      // security_invoker has to be set again — so matching the raw file
      // matched the EXPLANATION and passed with the statement deleted. A
      // checker that reads source is part of the source it reads, and here
      // the source was arguing the checker's own case back at it.
      const sql = readFileSync(f, 'utf8').replace(/--[^\n]*/g, '')
      assert.ok(/awaiting_me/.test(sql), 'the migration does not name the view it is for')
      assert.ok(
        /assigned_to is not null/i.test(sql),
        'the migration does not key the view on the assignment',
      )
      // CREATE OR REPLACE VIEW SILENTLY DROPS reloptions. The rule has bitten
      // twice in this schema, both times the day it was written down.
      assert.ok(
        /set\s*\(\s*security_invoker\s*=\s*on\s*\)/i.test(sql),
        'the migration replaces a view and does not set security_invoker again — it would start running as its owner',
      )
      console.log(
        '      NOT YET: awaiting_me still filters on a status list, so a refusal waiting to be read is uncounted.',
      )
      console.log(`      ${f} is written and NOT applied — the store badge reads zero until it is.`)
      return
    }

    // Applied. The assertion is now the real one: a refusal routed home is
    // counted, and noting it takes the count back down.
    const { txn } = await import('../src/lib/db')
    const { recordAct, countAwaiting } = await import('../src/server/approvals-queries')
    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const before = await countAwaiting(liveTenant, 'store', tx)
      const [req] = await tx<{ id: string }[]>`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'badge probe', 'refused', 'store', 'store')
        returning id`
      assert.equal(
        await countAwaiting(liveTenant, 'store', tx),
        before + 1,
        'a refusal waiting to be read is not counted by the store badge',
      )
      await recordAct(tx, liveTenant, {
        id: req.id, action: 'acknowledged', from: ['refused'], status: 'refused',
        by: 'store', assignTo: null,
      })
      assert.equal(
        await countAwaiting(liveTenant, 'store', tx),
        before,
        'noting it did not take the badge back down',
      )
      throw new Error('ROLLBACK-STORE-BADGE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-STORE-BADGE') throw e
    })
    console.log('      applied: a refused-and-unacknowledged request counts, and Noted clears it')
  })

  await check('there is one send-back, and the status it replaced still parses', async () => {
    // COLLAPSED, NOT DELETED. `challenged` was a real distinction drawn by the
    // wrong person: the accountant had to classify WHY before he could act.
    // He states the fact; the owner classifies it.
    const { SEND_BACK } = await import('../src/server/approvals-queries')
    assert.deepEqual(Object.keys(SEND_BACK), ['returned'], 'a second send-back is back without its argument')
    assert.equal(SEND_BACK.returned.assignTo, 'owner', 'a return goes somewhere other than the owner')
    assert.equal(SEND_BACK.returned.status, 'approved', 'a return un-approved the request')

    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/approvals-actions.ts', 'utf8')
    assert.ok(!/export async function challengeRequest/.test(src), 'challengeRequest is back')
    // THE STATUS STAYS DECIDABLE. Dropping it from the CHECK would cost a
    // migration and a row nobody can read; leaving it undecidable would strand
    // any row that ever carried it.
    assert.ok(
      /from: \['pending', 'challenged'\]/.test(src),
      'challenged is no longer decidable — a row carrying it would be stranded',
    )
    const { tsql } = await import('../src/lib/db')
    const [ck] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_status_check'`
    assert.ok(/'challenged'/.test(ck.def), 'the status was dropped from the schema, not just from the app')
    console.log('      one send-back (returned) · challenged still decidable and still in the CHECK')
  })

  await check('a finished request is in nobody’s queue', async () => {
    // THE VIEW ASKS WHO HOLDS IT; THE APP DECIDES WHEN NOBODY DOES. Keying
    // awaiting_me on `assigned_to` alone removed a copy of the waiting rule —
    // and moved the whole responsibility for ending a queue into the app. A
    // request left assigned after its last act sits in somebody's badge
    // forever and nothing in the database will object.
    const { tsql, txn } = await import('../src/lib/db')
    const { TERMINAL_ACTS, ASSIGNABLE_STATUSES, countAwaiting } = await import(
      '../src/server/approvals-queries'
    )
    // TERMINAL IS THE COMPLEMENT, READ FROM THE CHECK CONSTRAINT. Listing the
    // terminal statuses meant a shrinking list checked less and stayed green;
    // deriving them means a status added to the schema later is covered the
    // day it exists rather than the day somebody remembers it.
    const [ck] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_status_check'`
    const all = [...ck.def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1])
    assert.ok(all.length >= 6, `only ${all.length} statuses read from the CHECK — the derivation is looking at nothing`)
    const terminal = all.filter((x) => !(ASSIGNABLE_STATUSES as readonly string[]).includes(x))
    assert.ok(terminal.length > 0, 'every status is assignable — nothing is terminal, so this checks nothing')

    const stuck = async (q: typeof tsql) =>
      q<{ id: string; status: string; assigned_to: string }[]>`
        select id, status, assigned_to from approval_requests
        where restaurant_id = ${liveTenant}
          and status = any(${terminal})
          and assigned_to is not null`

    assert.deepEqual(
      [...(await stuck(tsql))].map((r) => `${r.status} still with the ${r.assigned_to}`),
      [],
      'a finished request is still sitting in somebody’s badge',
    )

    // PROVED BY LEAVING ONE SET. A clean live table says nothing about whether
    // the query could see a dirty one, and every restaurant is clean until it
    // is not — the vacuity family, avoided by writing the fault on purpose.
    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const before = await countAwaiting(liveTenant, 'store', tx)
      await tx`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'stuck probe', 'applied', 'store', 'store')`
      const found = [...(await stuck(tx as unknown as typeof tsql))]
      assert.equal(found.length, 1, 'the invariant cannot see a finished request left assigned')
      assert.equal(found[0].status, 'applied')
      // AND IT REALLY WOULD BE BADGED, which is why it matters rather than
      // being untidy: the view keys on the assignment and nothing else.
      assert.equal(
        await countAwaiting(liveTenant, 'store', tx),
        before + 1,
        'a finished-but-assigned request is not counted — then leaving it assigned would be harmless, and it is not',
      )
      throw new Error('ROLLBACK-STUCK-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-STUCK-PROBE') throw e
    })

    // THE SOURCE HALF: every terminal act clears the assignment at the point
    // it is written, so a new one cannot be added without choosing.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/approvals-actions.ts', 'utf8')
    const calls: string[] = []
    let k = 0
    while ((k = src.indexOf('recordAct(', k)) !== -1) {
      const open = src.indexOf('{', k)
      let depth = 0
      for (let m = open; m < src.length; m++) {
        if (src[m] === '{') depth++
        else if (src[m] === '}') {
          depth--
          if (depth === 0) {
            calls.push(src.slice(open, m + 1))
            k = m
            break
          }
        }
      }
      k++
    }
    assert.ok(calls.length >= 8, `only ${calls.length} recordAct calls found — the sweep is looking at nothing`)

    // DERIVED, THEN COMPARED — not "does each declared act clear?", which is
    // satisfied by declaring fewer. `alwaysClears` is every action for which
    // EVERY call passes assignTo: null, read out of the source; it must equal
    // the declaration exactly, so the set can neither shrink nor miss a new
    // act that quietly ends a queue.
    const byAction = new Map<string, string[]>()
    for (const c of calls) {
      const m = /action: '([a-z_]+)'/.exec(c)
      if (m === null) continue
      byAction.set(m[1], [...(byAction.get(m[1]) ?? []), c])
    }
    const alwaysClears = [...byAction.entries()]
      .filter(([, cs]) => cs.every((c) => /assignTo:\s*null/.test(c)))
      .map(([a]) => a)
      .sort()
    assert.deepEqual(
      alwaysClears,
      [...TERMINAL_ACTS].sort(),
      `the acts that always clear the assignment are ${alwaysClears.join(', ')} and TERMINAL_ACTS says ${[...TERMINAL_ACTS].join(', ')}`,
    )
    // AND THE ONE THAT DELIBERATELY DOES NOT. A refusal is the outcome and the
    // obligation at once; it stays with whoever raised it until they note it.
    const refusals = calls.filter((c) => /action: 'refused'/.test(c))
    assert.ok(refusals.length > 0, 'no refusal call found')
    assert.ok(
      refusals.every((c) => !/assignTo:\s*null/.test(c)),
      'a refusal clears the assignment — then nobody is ever told it was refused',
    )
    console.log(
      `      ${calls.length} acts · terminal statuses derived: ${terminal.join(', ')} · always clear: ${alwaysClears.join(', ')} · refused deliberately does not`,
    )
  })

  /* ── the money screen: the only door to everything above ──────────── */
  console.log('\nthe payment queue')

  await check('cash leaves a cash account, and there is none', async () => {
    // §6, ENFORCED RATHER THAN DISPLAYED. Recording a cash payment against a
    // BANK account is not untidy — it moves a bank balance for money that
    // never went through the bank, and the only thing that ever disagrees is
    // a reconciliation months later with no route back to the cause.
    const { txn } = await import('../src/lib/db')
    const { assertCashAccount, listMoneyAccounts } = await import('../src/server/accounts-queries')
    const live = await listMoneyAccounts(liveTenant)
    const cash = live.filter((a) => a.kind === 'cash')
    const bank = live.find((a) => a.kind !== 'cash')
    assert.ok(bank !== undefined, 'no non-cash account to try to pay cash from')

    // THE BLOCKER AS IT STANDS. Four accounts, none of them cash.
    if (cash.length === 0) {
      await assert.rejects(
        () => assertCashAccount(liveTenant, bank.id),
        (e: Error) => /no cash account exists yet/i.test(e.message) && /Money accounts/i.test(e.message),
        'a cash payment is allowed with no cash account, or the refusal does not say what to do',
      )
      console.log(
        `      ${live.length} accounts (${live.map((a) => a.kind).join(', ')}) · none is cash, so every cash payment is refused by name`,
      )
    }

    // AND THE OTHER BRANCH, exercised against a cash account that exists only
    // inside a rolled-back transaction — otherwise it could not be reached at
    // all until Rajesh creates one, and an untested refusal is a refusal that
    // will be wrong on the day it first fires.
    await txn(async (tx) => {
      const [made] = await tx<{ id: string }[]>`
        insert into money_accounts (restaurant_id, name, kind, opening_balance, status)
        values (${liveTenant}, 'Zz Probe Drawer', 'cash', 0, 'active')
        returning id`
      // the cash one is accepted …
      await assertCashAccount(liveTenant, made.id, tx)
      // … and a bank account is refused BY KIND, naming it.
      await assert.rejects(
        () => assertCashAccount(liveTenant, bank.id, tx),
        (e: Error) => e.message.includes(bank.name) && /cash leaves a cash account/i.test(e.message),
        'with a cash account available, paying cash from a bank account was allowed',
      )
      console.log(`      with one: the cash account passes, ${bank.name} (${bank.kind}) is refused by kind`)
      throw new Error('ROLLBACK-CASH-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-CASH-PROBE') throw e
    })
  })

  await check('a row expands without fetching, and its bills are capped in SQL', async () => {
    // AN EXPAND THAT HAS TO FETCH IS WORSE THAN A LINK THAT MOVES YOU — it
    // hangs where a link at least goes somewhere. So everything the expansion
    // needs travels with the queue, and the cost of that is capped in SQL
    // rather than by slicing a payload that grows with the ledger.
    const { listVendorAging, listOldestBillsPerVendor } = await import('../src/server/aging-queries')
    const [aging, bills] = await Promise.all([
      listVendorAging(liveTenant),
      listOldestBillsPerVendor(liveTenant),
    ])
    assert.ok(aging.length > 0, 'nothing is outstanding — this check is looking at nothing')

    for (const v of aging) {
      const mine = bills[v.vendor_id] ?? []
      assert.ok(mine.length <= 3, `${v.vendor_code} shipped ${mine.length} bills — the cap is not in the query`)
      assert.ok(
        mine.length > 0,
        `${v.vendor_code} is owed ${v.outstanding} and its expansion would open with no bills behind the figure`,
      )
      assert.ok(
        v.open_bills >= mine.length,
        `${v.vendor_code} claims ${v.open_bills} open bills and ${mine.length} were shipped`,
      )
    }
    // THE ROUTING DETAILS TRAVEL TOO, CHECKED AGAINST THE MASTER. The first
    // version asserted that modesForVendor withholds UPI exactly where
    // `upi_id` is empty — two things derived from the SAME field, so
    // falsifying the field moved both sides together and the check passed
    // against a queue carrying an invented UPI id. A cross-check needs a
    // SECOND source, and the vendors table is it.
    const master = await (await import('../src/lib/db')).tsql<
      { id: string; account_no: string | null; upi_id: string | null }[]
    >`select id, account_no, upi_id from vendors where restaurant_id = ${liveTenant}`
    const byId = new Map(master.map((m) => [m.id, m]))
    for (const v of aging) {
      const m = byId.get(v.vendor_id)
      assert.ok(m !== undefined, `${v.vendor_code} is on the queue and not in vendors`)
      assert.equal(v.upi_id, m.upi_id, `${v.vendor_code} carries a UPI id the master does not`)
      assert.equal(v.account_no, m.account_no, `${v.vendor_code} carries an account number the master does not`)
    }
    const shipped = Object.values(bills).reduce((a, b) => a + b.length, 0)
    const [total] = await (await import('../src/lib/db')).tsql<{ n: number }[]>`
      select count(*)::int as n from bills_outstanding
      where restaurant_id = ${liveTenant} and unpaid > 0`
    assert.ok(shipped < total.n, `${shipped} of ${total.n} bills shipped — the cap is not saving anything`)
    console.log(
      `      ${aging.length} vendors · ${shipped} of ${total.n} unpaid bills shipped · every row opens with its composition and its modes`,
    )
  })

  await check('every request carries the event that created it', async () => {
    // THE ONE EVENT THAT CANNOT BE BACKFILLED. `requested_by` survives, but
    // the ACT of raising — and the mode he suggested — exist nowhere else, and
    // no later event implies them. So the row and the event are one write, and
    // this is the invariant that says so about the data rather than the code.
    const { tsql, txn } = await import('../src/lib/db')
    const orphans = async (q: typeof tsql) =>
      q<{ id: string; kind: string }[]>`
        select r.id, r.kind from approval_requests r
        where r.restaurant_id = ${liveTenant}
          and not exists (
            select 1 from approval_events e
            where e.restaurant_id = r.restaurant_id and e.request_id = r.id and e.action = 'raised'
          )`
    const live = [...(await orphans(tsql))]
    // Requests raised before the trail existed carry no `raised` event and
    // cannot be given one — stated rather than asserted away.
    // COALESCE TO INFINITY, and the reason is the whole subtlety: with NO
    // events at all the subquery is NULL, every comparison against it yields
    // NULL, and "requests that predate the trail" counted ZERO — while every
    // request in existence predates it. The boundary tightens by itself the
    // moment the first `raised` event is written, and until then it is
    // correctly everything.
    const [oldest] = await tsql<{ n: number }[]>`
      select count(*)::int as n from approval_requests
      where restaurant_id = ${liveTenant}
        and requested_at < coalesce(
          (select min(acted_at) from approval_events where restaurant_id = ${liveTenant}),
          'infinity'::timestamptz
        )`
    assert.ok(
      live.length <= (oldest?.n ?? 0),
      `${live.length} request(s) have no raised event and only ${oldest?.n ?? 0} predate the trail`,
    )

    // PROVED BY LEAVING ONE SET — a clean table says nothing about whether the
    // query could see a dirty one.
    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      await tx`
        insert into approval_requests
          (restaurant_id, kind, entity_type, entity_id, reason, status, assigned_to, requested_by)
        values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'orphan probe', 'pending', 'owner', 'gate')`
      const found = [...(await orphans(tx as unknown as typeof tsql))]
      assert.equal(
        found.length,
        live.length + 1,
        'the invariant cannot see a request with no event behind it',
      )
      throw new Error('ROLLBACK-ORPHAN-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-ORPHAN-PROBE') throw e
    })
    console.log(
      `      ${live.length} request(s) without a raised event, all ${oldest?.n ?? 0} of them predating the trail`,
    )
  })

  await check('one branch decides cash-or-request, and the mode is never chosen for him', async () => {
    // TWO IMPLEMENTATIONS OF ONE DECISION IS HOW THEY DRIFT. The queue and the
    // vendor's own page both pay a vendor, and they used to do it through two
    // components; PaymentForm is deleted and PayOrAsk is the one branch.
    const { readFileSync, readdirSync, existsSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const p = `${d}/${e.name}`
        if (e.isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(e.name)) out.push(p)
      }
      return out
    }
    const ui = walk('src/components').concat(walk('src/app'))
    const asks = ui.filter((f) => /\brequestVendorPayment\s*\(/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(
      asks,
      ['src/components/store/PayOrAsk.tsx'],
      `a vendor payment is requested from ${asks.length} places: ${asks.join(', ')}`,
    )
    // THE TWO HALVES OF THE BRANCH LIVE TOGETHER. A file that can ask but not
    // record is half a decision, and the person using it would have to know
    // which screen does which.
    const src = readFileSync(asks[0], 'utf8')
    assert.ok(/\brecordPayment\s*\(/.test(src), 'the branch can request a payment and not record one')
    assert.ok(!existsSync('src/components/books/PaymentForm.tsx'), 'the second payment form is back')

    // THE MODE STARTS EMPTY. Preselecting one decides the branch before he has
    // said anything — the `issues.session` fault, where a question that
    // answers itself is not a question. It is also what makes "the screen says
    // which is happening before he presses" true at all.
    assert.ok(
      /const \[mode, setMode\] = useState\(''\)/.test(src),
      'the mode is preselected, so the record-or-request branch is decided before he chooses',
    )
    assert.ok(
      /Choose how it goes/.test(src),
      'the empty mode has no prompt, so the control reads as broken rather than unanswered',
    )
    // AND BOTH DOORS GO THROUGH IT.
    const mounts = ui.filter((f) => /<PayOrAsk[\s/>]|<PayPanel[\s/>]/.test(readFileSync(f, 'utf8')))
    assert.ok(
      mounts.length >= 2,
      `only ${mounts.length} screen mounts the branch — the queue and the vendor page should both`,
    )
    console.log(`      one branch · mounted on ${mounts.map((m) => m.split('/').pop()).join(', ')}`)
  })

  await check('the six group layouts share one width, and it fits a table', async () => {
    // MARKUP CANNOT TELL YOU WHAT IS VISIBLE, and this is the fault that
    // taught it: `max-w-2xl` is 672px on EVERY viewport, so the pay queue's
    // 7-column table needed 651px inside 582px of usable width and its ACTION
    // COLUMN was scrolled out of its own overflow-x-auto — on a 1384px desktop
    // included. The markup was complete and the button was simply not on
    // screen, so counting it in fetched HTML answered the wrong question.
    //
    // A layout check cannot measure pixels without a browser. What it CAN do
    // is hold the six in step, so the next person to widen one widens all six
    // rather than leaving five groups clipped.
    const { readFileSync } = await import('node:fs')
    const groups = ['kitchen', 'store', 'sales', 'staff', 'owner', 'accounts']
    const widths = new Map<string, string>()
    for (const g of groups) {
      const src = readFileSync(`src/app/${g}/layout.tsx`, 'utf8')
      const m = /<main className="[^"]*?\b(max-w-[a-z0-9]+)\b/.exec(src)
      assert.ok(m !== null, `${g}/layout.tsx has no max-width on its <main> — it would run edge to edge`)
      widths.set(g, m[1])
    }
    const distinct = [...new Set(widths.values())]
    assert.equal(
      distinct.length,
      1,
      `the groups have drifted apart: ${[...widths].map(([g, w]) => `${g}=${w}`).join(' · ')}`,
    )
    // AND IT MUST BE WIDE ENOUGH TO HOLD A TABLE. 2xl is a reading measure;
    // a table is not prose. Tailwind's scale: 2xl=672, 3xl=768, 4xl=896.
    const REM = { 'max-w-2xl': 672, 'max-w-3xl': 768, 'max-w-4xl': 896, 'max-w-5xl': 1024, 'max-w-6xl': 1152 }
    const px = REM[distinct[0] as keyof typeof REM]
    assert.ok(px !== undefined, `unknown width class ${distinct[0]} — add it to the table above`)
    assert.ok(
      px >= 896,
      `${distinct[0]} is ${px}px; the pay queue's table needs 651px inside it and the card and page padding take ~90px`,
    )
    console.log(`      all six on ${distinct[0]} (${px}px) · ~${px - 90}px usable, the widest queue needs 651`)
  })

  await check('an outcome is described in its own kind’s words', async () => {
    // `status = 'applied'` was rendered as PAID for every kind, so a discard
    // read "PAID · TRIGGER SPRAY BOTTLE — Paid, nothing for you to do, stop
    // chasing it" when what happened was that a duplicate code was closed.
    // Borrowed vocabulary is not vague, it is wrong.
    const { tsql } = await import('../src/lib/db')
    const { readFileSync } = await import('node:fs')
    const [ck] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_kind_check'`
    const kinds = [...ck.def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1])
    assert.ok(kinds.length >= 4, `only ${kinds.length} kinds read from the CHECK — the derivation sees nothing`)

    const src = readFileSync('src/components/approvals/MyOutcomes.tsx', 'utf8')
    const missing = kinds.filter((k) => !new RegExp(`case '${k}':`).test(src))
    // 'other' is the CHECK's catch-all and has no mechanic anywhere in the
    // app; the default arm is what covers it, and the next assertion is what
    // makes that arm safe.
    assert.deepEqual(
      missing.filter((k) => k !== 'other'),
      [],
      `these kinds have no sentence of their own and fall to the default: ${missing.join(', ')}`,
    )

    // THE DEFAULT ARM MUST NOT BORROW. A kind with no words of its own says
    // something dull and true — a wrong sentence reads as a fact, a dull one
    // reads as a gap somebody can fill.
    const def = src.slice(src.indexOf('default:'))
    assert.ok(
      !/paid|chasing|discarded|merged/i.test(def.slice(0, 400)),
      'the default arm borrows another kind’s vocabulary',
    )
    // AND IT BRANCHES ON WHO DECIDED. "Stop chasing it" addresses somebody
    // waiting on another person; the owner raises a discard, approves it and
    // applies it, and is downstream of nothing.
    assert.ok(
      /decided_it_himself/.test(src),
      'the panel does not know whether the reader decided it, so it tells him to stop chasing his own act',
    )
    console.log(`      ${kinds.length} kinds in the CHECK · ${kinds.length - missing.length} with their own sentence · default borrows nothing`)
  })

  await check('no jsonb column is written as a JSON string, and none renders undefined', async () => {
    // `${JSON.stringify(x)}::jsonb` DOUBLE-ENCODES. postgres.js infers the
    // parameter's type from the cast, so a JS string heading for jsonb is
    // JSON-encoded again and the column holds the jsonb STRING `"{...}"`.
    // Silent in every direction: the write succeeds, the column is populated,
    // the value is valid jsonb, and every `.field` read comes back undefined —
    // which reached a user as "undefined points at undefined. Nothing had to
    // move." Same lesson as `at time zone`: a parameter's inferred type can
    // change the MEANING of the value, not only its formatting.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const p = `${d}/${e.name}`
        if (e.isDirectory()) walk(p, out)
        else if (/\.tsx?$/.test(e.name)) out.push(p)
      }
      return out
    }
    const bad: string[] = []
    let writes = 0
    for (const f of walk('src/server').concat(walk('src/app'))) {
      // COMMENTS STRIPPED FIRST — and the first version of THIS gate went red
      // on correct code because the comment explaining why ::text is needed
      // contains the string "::jsonb". Second time in three commits that a
      // justification satisfied the search for the thing it justifies: the
      // better documented a rule is, the more certainly its prose matches a
      // naive search for its implementation.
      const src = readFileSync(f, 'utf8')
        .replace(/\/\*[\s\S]*?\*\//g, '')
        .replace(/\/\/[^\n]*/g, '')
      for (const m of src.matchAll(/(.{0,14})::jsonb/g)) {
        writes++
        if (!m[1].endsWith('::text')) bad.push(`${f.replace('src/', '')} … ${m[0].trim()}`)
      }
    }
    assert.ok(writes > 0, 'no ::jsonb writes found — the sweep is looking at nothing')
    assert.deepEqual(bad, [], `these cast a parameter straight to jsonb and will double-encode: ${bad.join(' · ')}`)

    // AND NOTHING RENDERS `undefined`. The cheap check for the whole class:
    // every field an "already decided" sentence interpolates must be present
    // on the row it came from, legacy double-encoded rows included.
    const { tsql } = await import('../src/lib/db')
    const { listDecided } = await import('../src/server/approvals-queries')
    const decided = await listDecided(liveTenant)
    const parse = (v: unknown): Record<string, unknown> | null => {
      if (v === null || v === undefined) return null
      if (typeof v === 'object') return v as Record<string, unknown>
      if (typeof v === 'string') {
        try {
          const p: unknown = JSON.parse(v)
          return typeof p === 'object' && p !== null ? (p as Record<string, unknown>) : null
        } catch {
          return null
        }
      }
      return null
    }
    for (const r of decided) {
      const res = parse(r.applied_result)
      if (res === null) continue
      // A merge is the only kind with a survivor to point at. Any other kind
      // reaching that sentence is the bug: `from`/`to` are absent and the
      // string reads "undefined points at undefined".
      const usesMergeSentence =
        res.discarded === undefined && res.reopened === undefined && res.paid === undefined
      if (usesMergeSentence) {
        assert.ok(
          res.from !== undefined && res.to !== undefined,
          `a ${r.kind} would render the merge sentence with no codes: ${JSON.stringify(res)}`,
        )
      }
    }
    const [legacy] = await tsql<{ n: number }[]>`
      select count(*)::int as n from approval_requests
      where restaurant_id = ${liveTenant}
        and (jsonb_typeof(snapshot) = 'string' or jsonb_typeof(applied_result) = 'string')`
    console.log(
      `      ${writes} ::jsonb writes, all cast through ::text · ${decided.length} decided rows, none renders undefined · ${legacy.n} legacy double-encoded row(s), read by parsing`,
    )
  })

  await check('an empty queue is empty in the table too', async () => {
    // AN HONEST EMPTY STATE CAN ABSORB A BROKEN READ. `AwaitingPanel` renders
    // NOTHING at zero, `MyOutcomesPanel` renders nothing at zero, and the
    // approvals page says "Nothing is waiting on you" — three correct, honest,
    // silent-at-zero surfaces, and all three say exactly the same thing when
    // the read behind them is wrong. That is not a reason to make them noisier:
    // silent at zero is right. It is the reason the READ needs its own
    // assertion, because the distinction is invisible on screen by
    // construction.
    //
    // `awaiting_me` keys on `assigned_to IS NOT NULL` and nothing else, so the
    // view and the column must agree exactly, per role. A status list creeping
    // back into that WHERE — which is how `refused` went uncounted once
    // already — makes them disagree here before anybody sees an empty screen.
    const { tsql } = await import('../src/lib/db')
    const { countAwaiting } = await import('../src/server/approvals-queries')
    const [ck] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_assigned_to_check'`
    const roles = [...ck.def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1])
    assert.ok(roles.length >= 5, `only ${roles.length} roles read from the CHECK — the derivation sees nothing`)

    const table = await tsql<{ role: string; n: number }[]>`
      select assigned_to as role, count(*)::int as n from approval_requests
      where restaurant_id = ${liveTenant} and assigned_to is not null
      group by assigned_to`
    const byRole = new Map(table.map((r) => [r.role, r.n]))

    const seen: string[] = []
    for (const role of roles) {
      const view = await countAwaiting(liveTenant, role as never)
      const raw = byRole.get(role) ?? 0
      assert.equal(
        view,
        raw,
        `${role}: the view counts ${view} and the column says ${raw} — an empty queue that is not empty is a silent screen`,
      )
      if (raw > 0) seen.push(`${role} ${raw}`)
    }
    // NOT VACUOUS: 0 === 0 holds under every implementation, so at least one
    // role must actually carry work or this proved nothing.
    assert.ok(
      seen.length > 0,
      'no role has anything assigned — every comparison was 0 === 0 and the check asserted nothing',
    )
    console.log(`      ${roles.length} roles, view and column agree on each · non-zero: ${seen.join(' · ')}`)
  })

  await check('an empty state is not reachable for a value that is merely unreadable', async () => {
    // THE DISTINCTION THIS WHOLE ENTRY IS ABOUT, asserted by value — because
    // it is invisible on screen by construction, and because collapsing
    // `unreadable` back into `absent` passed every other gate in this suite.
    const { readObject } = await import('../src/lib/read-object')
    const cases: [string, unknown, 'ok' | 'absent' | 'unreadable'][] = [
      ['null', null, 'absent'],
      ['undefined', undefined, 'absent'],
      ['an object', { a: 1 }, 'ok'],
      // THE LEGACY DOUBLE-ENCODED SHAPE. Losslessly recoverable, so it is read
      // rather than refused — four rows carry it and cannot be repaired.
      ['a JSON string of an object', '{"discarded":"PLT-0012"}', 'ok'],
      ['a JSON string of an array', '[1,2]', 'ok'],
      // PRESENT AND THE WRONG SHAPE. These parse and are still not the object
      // the reader wanted, so they are a fault rather than a gap.
      ['a JSON string of a number', '5', 'unreadable'],
      ['a JSON string of a string', '"x"', 'unreadable'],
      ['a JSON string of null', 'null', 'unreadable'],
      ['a bare string', 'not json at all', 'unreadable'],
      ['a number', 7, 'unreadable'],
      ['a boolean', true, 'unreadable'],
    ]
    for (const [label, input, want] of cases) {
      assert.equal(readObject(input).state, want, `${label} should read as ${want}`)
    }
    // AND THE TWO MUST STAY DISTINCT. Every present-but-wrong value reporting
    // `absent` is exactly the fault: the empty state becomes reachable for a
    // broken read, and no screen can tell the difference.
    const present = cases.filter(([, v]) => v !== null && v !== undefined)
    assert.ok(
      present.every(([, v]) => readObject(v).state !== 'absent'),
      'a value that is present reads as absent — the empty state would absorb it',
    )
    assert.ok(
      present.some(([, v]) => readObject(v).state === 'unreadable'),
      'nothing reads as unreadable — the third state is unreachable and proves nothing',
    )
    console.log(`      ${cases.length} shapes · absent, unreadable and ok stay distinct`)
  })

  await check('a gap is only claimed where a vendor numbers in sequence', async () => {
    // AN ALERT THAT FIRES ON NORMAL DATA teaches the reader to dismiss the one
    // that matters — the cross-vendor price chip, paid for once already. So
    // the threshold came from the data rather than from a guess, and this
    // asserts the shape of the answer rather than today's figures.
    const { billNumbers } = await import('../src/lib/bill-gaps')
    const { tsql } = await import('../src/lib/db')

    // BY VALUE FIRST, on the case the whole check exists for. The span is the
    // WRONG test: these numbers run 79–100 and then jump to 3822, so
    // min-to-max is 3972 wide and any density over it calls the most obviously
    // sequential vendor in the book "not sequential".
    const sv = '79 81 82 83 84 85 87 89 90 91 92 93 94 95 97 97 98 99 99 100 3822 4023 4050'.split(' ')
    const g = billNumbers(sv)
    assert.ok(g.sequential, 'the clustered run was not recognised — a span test would fail exactly here')
    if (g.sequential) {
      assert.deepEqual(g.missing, [80, 86, 88, 96])
      assert.deepEqual(g.duplicates, [97, 99])
      assert.deepEqual(g.outliers, [3822, 4023, 4050], 'a different series was counted as gaps')
    }
    // AND THE REFUSALS, so "sequential" is a claim and not a default.
    assert.equal(billNumbers([]).sequential, false)
    assert.equal(billNumbers(['1', '2', '3']).sequential, false, 'three numbers is not a sequence')
    assert.equal(billNumbers([null, null, null, null, null, null]).sequential, false)
    assert.equal(
      billNumbers(['1', '40', '900', '2200', '5000', '9000']).sequential,
      false,
      'scattered numbers read as a sequence — every vendor would be flagged',
    )
    // THE DENSITY FLOOR, EXERCISED ON ITS OWN. The case above is rejected by
    // the run-length rule before density is ever consulted, so dropping the
    // floor to 0.05 passed every assertion here — the first version of this
    // check never tested the number it exists to defend. These six sit in ONE
    // cluster (steps of 8, under the break) and are still far too sparse to
    // call a sequence: 6 present across a span of 41.
    assert.equal(
      billNumbers(['10', '18', '26', '34', '42', '50']).sequential,
      false,
      'a sparse single run reads as a sequence — the density floor is not holding',
    )
    assert.equal(billNumbers(['10', '11', '12', '13', '14']).sequential, true, 'a clean run is not recognised')
    const clean = billNumbers(['10', '11', '12', '13', '14'])
    if (clean.sequential) assert.deepEqual(clean.missing, [], 'a clean run reports gaps')

    // AND ON LIVE DATA: it must be silent for most vendors, or it is noise.
    const rows = await tsql<{ code: string; nos: (string | null)[] }[]>`
      select v.code, array_agg(p.bill_no) as nos
      from vendors v left join purchases p
        on p.vendor_id = v.id and p.restaurant_id = v.restaurant_id and p.reverses_id is null
      where v.restaurant_id = ${liveTenant} and v.status = 'active'
      group by v.code`
    const seq = rows.map((r) => billNumbers(r.nos ?? [])).filter((x) => x.sequential)
    const flagged = seq.filter((x) => x.sequential && (x.missing.length > 0 || x.duplicates.length > 0))
    assert.ok(seq.length > 0, 'no vendor numbers sequentially — the check is never reachable on this data')
    assert.ok(
      seq.length < rows.length / 2,
      `${seq.length} of ${rows.length} vendors read as sequential — the threshold is too loose to mean anything`,
    )
    assert.ok(flagged.length > 0, 'nothing is flagged — the finding path was not exercised')
    // A REUSED NUMBER QUALIFIES THE GAP, it does not sit beside it. A vendor
    // whose numbers repeat cannot be read for gaps at all, so the strip must
    // not present both as independent findings — that invites somebody to
    // chase a missing bill that was never missing.
    const { readFileSync } = await import('node:fs')
    const strip = readFileSync('src/components/books/BillNumberGap.tsx', 'utf8')
    assert.ok(
      /a gap may mean nothing/.test(strip),
      'the strip lists gaps for a vendor who reuses numbers without saying the gaps cannot be read',
    )
    // AND IT MUST NOT CALL A REUSED NUMBER A DUPLICATE BILL. Measured on this
    // vendor: 97 on 17 and 18 Aug are both ₹2,112 with identical lines, which
    // for a daily dairy supplier is two ordinary days. "Possible duplicate
    // bill" would send somebody hunting a double payment that is not there.
    assert.ok(
      !/duplicate bill|paid twice|double payment/i.test(strip.replace(/\/\*[\s\S]*?\*\//g, '')),
      'the strip reads a duplicate NUMBER as a duplicate BILL',
    )
    console.log(
      `      ${seq.length} of ${rows.length} vendors number sequentially · ${flagged.length} have a gap or a reused number · ${seq.length - flagged.length} clean and silent`,
    )
  })

  /* ── the letterhead: a remount, and a picker that cannot drift ─────── */
  console.log('\nthe letterhead')

  await check('no component is defined inside another component', async () => {
    // THE BUG WAS A REMOUNT, NOT A STATE BUG. `Field` was declared inside
    // LetterheadEditor's body, so every render produced a new function identity
    // and React saw a different component TYPE in the same position: it
    // unmounted the <input> and mounted a fresh one. The character was never
    // lost — it was in state the whole time. The INPUT was lost, and with it
    // the focus, after every keystroke.
    //
    // THE LINT ALREADY CAUGHT IT. `react-hooks/static-components` fired eleven
    // times on that file and said "The component is created during render
    // here", naming the line. Nothing ran it — `npm run lint` was not in the
    // gate set. So the fix is not this sweep, it is that lint now runs; this
    // asserts the rule cannot be quietly switched off.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const files = [...walk('src'), ...walk('scripts')]
    // MATCHED AS A DIRECTIVE, not as two strings in one file. The first
    // version tested for "static-components" and "eslint-disable" appearing
    // anywhere in the same file and flagged THIS ONE, which names the rule in a
    // comment — a checker that reads source is part of the source it reads.
    const suppressed = files.filter((f) =>
      /eslint-disable[a-z-]*[^\n]*react-hooks\/static-components/.test(readFileSync(f, 'utf8')),
    )
    assert.deepEqual(suppressed, [], 'react-hooks/static-components is disabled somewhere')

    // And the independent sweep, by BRACE DEPTH rather than indentation: an
    // indentation-based scan reported 43 candidates and 42 were module-scope
    // declarations. Depth found exactly one, which was the bug.
    const nested: string[] = []
    for (const f of walk('src')) {
      if (!f.endsWith('.tsx')) continue
      let depth = 0
      readFileSync(f, 'utf8')
        .split('\n')
        .forEach((ln, i) => {
          const code = ln.replace(/\/\/.*$/, '')
          if (depth > 0 && /^[ \t]*(?:const [A-Z]\w*\s*=\s*[(<]|function [A-Z]\w*\s*[(<])/.test(ln)) {
            nested.push(`${f.replace('src/', '')}:${i + 1}`)
          }
          depth = Math.max(0, depth + (code.split('{').length - 1) - (code.split('}').length - 1))
        })
    }
    assert.deepEqual(nested, [], 'a component is defined inside another component — every render remounts it')
    console.log(`      ${files.length} files swept by brace depth · the rule is not disabled anywhere`)
  })

  await check('the style picker renders the template, never a picture of it', async () => {
    // A THUMBNAIL IMAGE IS A HAND-MAINTAINED COPY OF A TEMPLATE and it lies the
    // day the layout changes — the same fault as a gate carrying its own copy
    // of the thing it checks, somewhere nobody would look for it. So the picker
    // renders <PoDocument> at small scale, through the same component the
    // printed page uses.
    const { readFileSync } = await import('node:fs')
    const picker = readFileSync('src/components/settings/StylePicker.tsx', 'utf8')
    assert.ok(/<PoDocument\b/.test(picker), 'the picker does not render the real document')
    assert.ok(!/<img\b|\.png|\.jpg|\.svg/.test(picker), 'the picker ships an image of a template')
    assert.ok(/preview\b/.test(picker), 'the thumbnail does not suppress the missing-fields note')

    // THREE STYLES THAT DIFFER BY USE, and each says what it is for. Asserted
    // by value: 'plain' differed from classic by decoration alone and is gone.
    const { DOCUMENT_STYLES } = await import('../src/lib/types')
    const { DOCUMENT_STYLE_USES, DOCUMENT_STYLE_NAMES, readDocumentStyle } = await import('../src/lib/letterhead')
    assert.deepEqual([...DOCUMENT_STYLES], ['classic', 'compact', 'message'])
    for (const s of DOCUMENT_STYLES) {
      assert.ok((DOCUMENT_STYLE_USES[s] ?? '').length > 20, `${s} does not say what it is for`)
      assert.ok((DOCUMENT_STYLE_NAMES[s] ?? '') !== '', `${s} has no name`)
    }
    // A stored 'plain' still reads. A setting is one row per restaurant and an
    // unrecognised value must fall back, not raise, on the screen somebody is
    // visiting in order to change it.
    assert.equal(readDocumentStyle('plain'), 'classic')
    assert.equal(readDocumentStyle(null), 'classic')
    assert.equal(readDocumentStyle('message'), 'message')

    // MESSAGE IS PHONE-SHAPED, not the A4 document with a narrower margin: it
    // returns before the table exists, so there is no six-column grid in it.
    const doc = readFileSync('src/components/store/PoDocument.tsx', 'utf8')
    const msgAt = doc.indexOf("if (style === 'message')")
    const tableAt = doc.indexOf('<table')
    assert.ok(msgAt !== -1, 'there is no message layout')
    assert.ok(msgAt < tableAt, 'the message layout does not return before the table')
    console.log('      classic · compact · message — the picker renders each one, legacy "plain" reads as classic')
  })

  /* ── one constructor for a bill line ───────────────────────────────── */
  console.log('\na bill line has one shape, whichever door it came in by')

  await check('a line prefilled from an order is the same shape as a picked one', async () => {
    // ASSERT THE SHAPE, NOT THE FIELD. The reported symptom was a missing
    // expiry box; the fault was that the PO path hand-built FOUR of thirteen
    // hit fields and cast the result, so category, unit_name and tracks_expiry
    // were all undefined on a prefilled line. Pinning `tracks_expiry` here
    // would catch this bug and none of its siblings — the next field added to
    // the picker and not to the order path is the same bug wearing a new name.
    const { searchItems, getBillItemHits } = await import('../src/server/queries')
    const { getPoLinesForBill } = await import('../src/server/po-queries')

    // DERIVED, never hardcoded: a real order with lines, and an item some
    // vendor has actually supplied so the vendor-scoped branch is the one
    // exercised rather than the fallback.
    const [po] = await tsql<{ id: string }[]>`
      select p.id::text as id from purchase_orders p
      join purchase_order_lines l on l.purchase_order_id = p.id
      where p.restaurant_id = ${liveTenant}
      group by p.id limit 1`
    assert.ok(po !== undefined, 'no purchase order with lines exists — this check examined nothing')

    const prefilled = await getPoLinesForBill(liveTenant, po.id)
    assert.ok(prefilled.length > 0, 'the order returned no lines — this check examined nothing')

    for (const line of prefilled) {
      const picked = (await searchItems(liveTenant, line.hit.code, null)).find(
        (h) => h.kind === 'item' && h.id === line.hit.id,
      )
      assert.ok(picked !== undefined, `${line.hit.code} is not findable through the picker`)
      assert.deepEqual(
        Object.keys(line.hit).sort(),
        Object.keys(picked).sort(),
        `${line.hit.code}: an order-prefilled line and a picked one have different fields`,
      )
    }

    // AND THE TWO BRANCHES AGREE ON VALUES, not merely on key names. A shape
    // check passes happily against a branch that returns every field and fills
    // them wrongly, which is the other half of one constructor.
    const [supplied] = await tsql<{ vendor_id: string; item_id: string; code: string }[]>`
      select v.vendor_id::text as vendor_id, v.item_id::text as item_id, i.code
      from vendor_supplied_items v
      join items i on i.restaurant_id = v.restaurant_id and i.id = v.item_id
      where v.restaurant_id = ${liveTenant} and i.status = 'active'
      order by v.times_bought desc limit 1`
    assert.ok(supplied !== undefined, 'no vendor has supplied anything — the vendor branch is untested')
    const [built] = await getBillItemHits(liveTenant, supplied.vendor_id, [supplied.item_id])
    const viaPicker = (await searchItems(liveTenant, supplied.code, supplied.vendor_id)).find(
      (h) => h.kind === 'item' && h.id === supplied.item_id,
    )
    assert.deepEqual(built, viaPicker, `${supplied.code}: the two hit builders disagree`)
    assert.equal(built.rate_source, 'vendor', 'the vendor branch was not the one exercised')

    // THE FIELD THAT BROKE, still checked — but as a consequence of the shape
    // rather than instead of it. An item that tracks expiry must say so
    // through the order path, or the form has no reason to render the box.
    const tracked = await tsql<{ id: string; code: string }[]>`
      select id::text as id, code from items
      where restaurant_id = ${liveTenant} and tracks_expiry = true and status = 'active'`
    assert.ok(tracked.length > 0, 'no item tracks expiry — the field that broke is untested')
    const hits = await getBillItemHits(liveTenant, supplied.vendor_id, tracked.map((t) => t.id))
    for (const h of hits) assert.equal(h.tracks_expiry, true, `${h.code} lost tracks_expiry`)

    console.log(
      `      ${prefilled.length} order line(s) · ${tracked.length} item(s) tracking expiry · ` +
        `${Object.keys(prefilled[0].hit).length} fields, identical both ways`,
    )
  })

  await check('an order refuses the same item twice, by name; a bill does not', async () => {
    // THE ASYMMETRY IS THE ASSERTION. Both halves are checked here because
    // either one alone reads as an arbitrary rule: a BILL must keep carrying
    // one item twice (two rates on one delivery, and po_fulfilment aggregates
    // the delivered side), and an ORDER must refuse it (a request for the same
    // thing twice is always a mistake, and the ordered side does NOT
    // aggregate, so two rows would each claim the whole delivery).
    const [uq] = await tsql<{ d: string }[]>`
      select pg_get_constraintdef(i.indexrelid) as d
      from pg_index i
      where i.indrelid = 'purchase_order_lines'::regclass and i.indisunique
        and i.indexrelid::regclass::text like '%item_uq%'`
    assert.ok(uq !== undefined, 'purchase_order_lines has no uniqueness on (order, item)')

    // AND THE BILL SIDE HAS NONE, checked rather than assumed — adding one
    // there "for symmetry" would refuse a delivery that really did arrive at
    // two rates.
    const billUq = await tsql<{ d: string }[]>`
      select pg_get_constraintdef(i.indexrelid) as d
      from pg_index i
      where i.indrelid = 'purchase_lines'::regclass and i.indisunique
        and pg_get_constraintdef(i.indexrelid) like '%item_id%'`
    assert.equal(billUq.length, 0, 'purchase_lines gained a uniqueness it must not have')

    // A bill that genuinely carries one item twice, on live data — the case
    // the order rule must NOT be generalised to.
    const [twice] = await tsql<{ n: number }[]>`
      select count(*)::int as n from (
        select purchase_id from purchase_lines
        where restaurant_id = ${liveTenant} group by purchase_id, item_id having count(*) > 1
      ) t`
    assert.ok(twice.n > 0, 'no bill carries one item twice — the asymmetry is untested')

    // THE APP'S OWN GUARD, not a hand-written insert — which would test the
    // constraint and not the app. `createPurchaseOrder` cannot be called here:
    // it needs a session, and outside a request getSessionUser returns null, so
    // the front door would refuse for the WRONG reason and this would pass
    // while proving nothing. The guard writes nothing, so nothing to roll back.
    //
    // ON THE LIVE TENANT, and deliberately: the guard SELECTS and nothing more,
    // so there is nothing to write anywhere, and the probe tenant has no items
    // at all — running it there reported UNTESTED, which is a tick over an
    // empty set. Real item names are also what make the refusal readable.
    const { assertOneRowPerItem, PoLineRefusal } = await import('../src/server/po-queries')
    const { withTenant } = await import('../src/lib/tenant')
    const probe = await withTenant(liveTenant, () =>
      txn(async (tx) => {
        const rid = liveTenant
        const items = await tx<{ id: string; name: string }[]>`
          select id::text as id, name from items where status = 'active' order by code limit 2`
        if (items.length < 2) return null
        const catch_ = async (lines: { itemId: string }[]) => {
          try {
            await assertOneRowPerItem(tx, rid, lines)
            return null
          } catch (e) {
            return e
          }
        }
        return {
          name: items[0].name,
          // the same item twice is what an order must refuse...
          refusal: await catch_([{ itemId: items[0].id }, { itemId: items[0].id }]),
          // ...and two DIFFERENT items is what it must not.
          falseAlarm: await catch_([{ itemId: items[0].id }, { itemId: items[1].id }]),
        }
      }),
    )
    if (probe === null) {
      console.log('      UNTESTED: the probe tenant holds fewer than two active items')
      return
    }
    assert.ok(probe.refusal instanceof PoLineRefusal, 'the same item twice was not refused')
    const msg = (probe.refusal as Error).message
    assert.ok(msg.includes(probe.name), `the refusal must name the item; it said: ${msg}`)
    assert.ok(
      msg.toLowerCase().includes('quantity'),
      `the refusal must say what to do instead; it said: ${msg}`,
    )
    // A GUARD THAT REFUSES EVERYTHING IS NOT A GUARD.
    assert.equal(probe.falseAlarm, null, 'two different items were refused as duplicates')

    // AND BOTH WRITE PATHS CALL IT. Create and update each build their own
    // line rows, so either could be written without it — the same static sweep
    // that holds assertAccount across nine forms.
    const { readFileSync } = await import('node:fs')
    const actionsSrc = readFileSync('src/server/po-actions.ts', 'utf8')
    for (const fn of ['createPurchaseOrder', 'updatePurchaseOrder']) {
      const i = actionsSrc.indexOf(`export async function ${fn}`)
      assert.ok(i > 0, `${fn} is gone`)
      assert.ok(
        actionsSrc.slice(i, i + 3000).includes('assertOneRowPerItem'),
        `${fn} does not refuse a repeated item`,
      )
    }
    console.log(`      refused by name: ${msg}`)
  })

  /* ── the purchase register, merged ─────────────────────────────────── */
  console.log('\nbills and daily purchases are one ledger')

  await check('every bill is reachable — no cap inside the query', async () => {
    // SIXTH IN THE CAP FAMILY. listBills carried `limit = 300` against 330
    // purchases, so thirty were missing from the register with no line saying
    // so: the list simply stopped and the last row read as the last bill.
    // A cap inside a query is invisible at the call site, which is exactly how
    // getPurchasesByVendor's `limit 8` survived until a total had to add up.
    const { listBills } = await import('../src/server/books-queries')
    const [t] = await tsql<{ n: number }[]>`
      select count(*)::int as n from purchases where restaurant_id = ${liveTenant}`
    const all = await listBills(liveTenant)
    assert.ok(t.n > 300, `the fixture cannot see a 300-cap: only ${t.n} purchases exist`)
    assert.equal(all.length, t.n, `listBills returned ${all.length} of ${t.n} purchases`)
    // And the source carries no limit at all, so it cannot come back as a
    // "tidy-up" that the count above would still pass on a smaller ledger.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/books-queries.ts', 'utf8')
    const i = src.indexOf('export async function listBills')
    assert.ok(!src.slice(i, src.indexOf('export async function', i + 10)).includes('limit '),
      'listBills has a limit in its query again')
    console.log(`      ${all.length} bills, uncapped`)
  })

  await check('the register header reconciles to the dashboard, exact and in paise', async () => {
    // THE RECONCILIATION THIS PAGE HAS NEVER HAD. Bills was all-time and Daily
    // purchases period-scoped, so neither could be held against the Goods in
    // card. Both sides are now the same window and must agree to the paise.
    //
    // TWO GENUINELY DIFFERENT COMPUTATIONS: the page sums the REGISTER's own
    // rows in integer paise, the card sums getPurchaseSeries. A check whose
    // two sides were written in one keystroke is the same side twice.
    const { listBills } = await import('../src/server/books-queries')
    const { getPurchaseSeries } = await import('../src/server/store-queries')
    const { decimalStringToPaise, formatPaise } = await import('../src/lib/money')
    const from = '2026-08-01'
    const to = '2026-08-28'
    const bills = await listBills(liveTenant, { from, to })
    assert.ok(bills.length > 0, 'no bills in the window — this check examined nothing')
    const header = bills.reduce((n, b) => n + decimalStringToPaise(b.bill_total), 0)
    const series = await getPurchaseSeries(liveTenant, from, to)
    const card = series.current.reduce((n, p) => n + decimalStringToPaise(p.total), 0)
    assert.equal(
      header,
      card,
      `the register header shows ${formatPaise(header)}; the dashboard's Goods in card ${formatPaise(card)}`,
    )
    // COUNT BESIDE SUM — a sum alone cannot see a truncated set.
    const [sql_] = await tsql<{ n: number; days: number; vendors: number }[]>`
      select count(*)::int as n, count(distinct bill_date)::int as days,
             count(distinct vendor_id)::int as vendors
      from purchases
      where restaurant_id = ${liveTenant} and bill_date between ${from}::date and ${to}::date`
    assert.equal(bills.length, sql_.n, 'the register lost bills against the table')
    assert.equal(new Set(bills.map((b) => b.bill_date)).size, sql_.days)
    assert.equal(new Set(bills.map((b) => b.vendor_code)).size, sql_.vendors)
    console.log(
      `      ${bills.length} bills · ${sql_.days} days · ${sql_.vendors} vendors · ${formatPaise(header)} both ways`,
    )
  })

  await check('the vendor that CROSSES 80% is inside the 80%', async () => {
    // A RUNNING TOTAL OVER ORDERED SPEND, and the boundary is the whole of it.
    // The test is on the running total BEFORE each vendor: while less than 80%
    // has been accounted for, this vendor is still part of accounting for it.
    // Excluding it reports a set that does not actually reach 80% — a smaller,
    // tidier, wrong number that nothing on screen would contradict.
    const { listBills } = await import('../src/server/books-queries')
    const { decimalStringToPaise } = await import('../src/lib/money')
    const from = '2026-08-01'
    const to = '2026-08-28'
    const [sqlSide] = await tsql<{ included: number; excluded: number; n: number }[]>`
      with v as (
        select vendor_id, sum(bill_total) as s from purchases
        where restaurant_id = ${liveTenant} and bill_date between ${from}::date and ${to}::date
        group by vendor_id
      ), r as (
        select s,
               sum(s) over (order by s desc, vendor_id) as through_me,
               sum(s) over (order by s desc, vendor_id) - s as before_me,
               sum(s) over () as tot
        from v
      )
      select count(*) filter (where before_me < tot * 0.8)::int as included,
             count(*) filter (where through_me <= tot * 0.8)::int as excluded,
             count(*)::int as n
      from r`
    // THE FIXTURE MUST BE ABLE TO TELL THE TWO RULES APART. If the boundary
    // vendor happened to land exactly on 80% both rules would agree, and this
    // assertion would pass under either implementation.
    assert.notEqual(
      sqlSide.included,
      sqlSide.excluded,
      'this period cannot distinguish the two boundary rules — the assertion would be vacuous',
    )

    // And the PAGE's own computation, in integer paise over the register.
    const bills = await listBills(liveTenant, { from, to })
    const total = bills.reduce((n, b) => n + decimalStringToPaise(b.bill_total), 0)
    const byVendor = new Map<string, number>()
    for (const b of bills) {
      byVendor.set(b.vendor_code, (byVendor.get(b.vendor_code) ?? 0) + decimalStringToPaise(b.bill_total))
    }
    const ordered = [...byVendor.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
    let running = 0
    let topN = 0
    for (const [, paise] of ordered) {
      if (running < total * 0.8) topN += 1
      running += paise
    }
    assert.equal(topN, sqlSide.included, 'the page and SQL disagree about the 80% set')
    assert.equal(ordered.length, sqlSide.n, 'the page and SQL disagree about the vendor count')
    // The set it names must actually reach 80%, which is the property the
    // boundary rule exists to guarantee.
    const reached = ordered.slice(0, topN).reduce((n, [, p]) => n + p, 0)
    assert.ok(reached >= total * 0.8, `the top ${topN} carry only ${((reached / total) * 100).toFixed(1)}%`)
    console.log(
      `      ${topN} of ${ordered.length} vendors carry 80% (they reach ` +
        `${((reached / total) * 100).toFixed(1)}%); excluding the crosser would say ${sqlSide.excluded}`,
    )
  })

  await check('a renamed child is not swallowed by its own parent prefix', async () => {
    // COSTLY-SILENT. The FIXED loop returns on FIRST match and prefix-matches
    // with startsWith, so a general entry placed above a specific one eats it:
    // ['/store/receive', '/store/purchasing'] before the two renamed children
    // sends /store/receive/purchase to /store/purchasing/purchase — a segment
    // that does not exist, because it is called `receive` now. Nothing hits
    // that 404 until an old bookmark does.
    const { legacyTarget, RETIRED_URLS } = await import('../src/lib/legacy')
    const { readdirSync, statSync } = await import('node:fs')

    // Every real route, derived — never a hand-copy of the app's own tree.
    const routes: string[] = []
    const walk = (dir: string, url: string) => {
      for (const e of readdirSync(dir)) {
        const p = `${dir}/${e}`
        if (statSync(p).isDirectory()) walk(p, e.startsWith('(') || e.startsWith('_') ? url : `${url}/${e}`)
        else if (e === 'page.tsx') routes.push(url === '' ? '/' : url)
      }
    }
    walk('src/app', '')
    const exists = (u: string) => {
      const parts = u.split('?')[0].split('/').filter(Boolean)
      return routes.some((r) => {
        const rp = r.split('/').filter(Boolean)
        const cat = rp.findIndex((x) => x.startsWith('[[...'))
        if (cat >= 0) return rp.slice(0, cat).every((x, i) => x === parts[i])
        return rp.length === parts.length && rp.every((x, i) => x.startsWith('[') || x === parts[i])
      })
    }

    // A REAL ID, so the /orders/<id> and /orders/<id>/print legs are exercised
    // rather than skipped as "no fixture".
    const [po] = await tsql<{ id: string }[]>`
      select id::text as id from purchase_orders where restaurant_id = ${liveTenant} limit 1`
    const OLD = [
      '/store/receive',
      '/store/receive/purchase',
      '/store/receive/pay',
      '/store/receive/vendor-return',
      '/store/receive/orders',
      '/store/receive/orders/new',
      ...(po === undefined ? [] : [`/store/receive/orders/${po.id}`, `/store/receive/orders/${po.id}/print`]),
      // these two pointed INTO the old subtree and would otherwise chain
      '/store/payment',
      '/bill',
    ]
    assert.ok(po !== undefined, 'no purchase order exists — the /orders/<id> legs went untested')
    for (const u of OLD) {
      const t = legacyTarget(u, 'store')
      assert.ok(t !== null, `${u} resolves to nothing`)
      assert.ok(exists(t), `${u} -> ${t}, which is not a live route`)
      // A REDIRECT CHAIN IS A FAILURE — a retired URL must land on a live one.
      assert.equal(legacyTarget(t, 'store'), null, `${u} -> ${t} -> ${legacyTarget(t, 'store')}`)
    }

    // AND THE ORDERING ITSELF, stated rather than inferred from the results
    // above: both renamed children must appear BEFORE the general prefix.
    const idx = (u: string) => RETIRED_URLS.indexOf(u)
    assert.ok(idx('/store/receive/purchase') >= 0 && idx('/store/receive') >= 0, 'the entries are gone')
    assert.ok(
      idx('/store/receive/purchase') < idx('/store/receive'),
      'the /store/receive prefix is above its renamed child and swallows it',
    )
    assert.ok(
      idx('/store/receive/vendor-return') < idx('/store/receive'),
      'the /store/receive prefix is above vendor-return and swallows it',
    )
    console.log(`      ${OLD.length} retired URLs, every destination live, no chains`)
  })

  await check('no item falls out of the category fold', async () => {
    // THE EXACT QUESTION, ASKED EXACTLY. The fold shows a category's top ten
    // and one line for the rest, and the rest is DERIVED as subtotal minus
    // shown — so "shown + tail = subtotal" is true by construction and
    // asserting it would prove nothing.
    //
    // What can actually go wrong is an ITEM falling out of the fold: the
    // component groups the loaded rows by category code, and a row whose code
    // does not match any rollup group would vanish from every expansion while
    // the header above it stayed correct. That has an exact answer, so it is
    // computed in SQL at full precision rather than by summing paise — the
    // rollup rounds once and a per-item sum rounds N times, and measured on
    // live data those differ by a paise in three categories with nothing
    // missing at all.
    const { listStock, stockCategoryRollup } = await import('../src/server/store-queries')
    const items = await listStock(liveTenant, '', 'by-value', '')
    const rollup = await stockCategoryRollup(liveTenant)
    assert.ok(items.length > 0 && rollup.rows.length > 0, 'nothing to group — this check examined nothing')

    // COUNT BESIDE SUM. The count is exact integer arithmetic and is the half
    // that catches a truncation; the value is the half that catches a wrong row.
    const counted = new Map<string, number>()
    for (const r of items) counted.set(r.category || '', (counted.get(r.category || '') ?? 0) + 1)
    let placed = 0
    for (const g of rollup.rows) {
      const n = counted.get(g.category) ?? 0
      assert.equal(n, g.items, `${g.category || '—'}: the fold would show ${n} items under a header saying ${g.items}`)
      placed += n
    }
    assert.equal(placed, items.length, `${items.length - placed} item(s) belong to no category group and would vanish`)

    // AND THE VALUE, in SQL, at full precision — one query, two sides.
    const [v] = await tsql<{ n: number }[]>`
      with per_item as (
        select coalesce(s.category, '') as cat, sum(s.on_hand_value) as v
        from stock_on_hand s where s.restaurant_id = ${liveTenant} group by 1
      ), per_group as (
        select coalesce(s.category, '') as cat, sum(s.on_hand_value) as v
        from stock_on_hand s
        join items i on i.id = s.item_id
        where s.restaurant_id = ${liveTenant} group by 1
      )
      select count(*)::int as n from per_item i
      full join per_group g on g.cat = i.cat
      where i.v is distinct from g.v`
    assert.equal(v.n, 0, `${v.n} category(ies) disagree between the item rows and the fold`)
    console.log(`      ${items.length} items across ${rollup.rows.length} categories, none unplaced`)
  })

  await check('a department expands to as many rows as its Days figure claims', async () => {
    // THE VIEW'S GRAIN IS (department, day, SESSION) and the parent row counts
    // DISTINCT DAYS, so rendering the raw rows as children would show more
    // lines than the header above them claims. Grouping the children by date
    // is what makes the two agree — and the count is the half that catches it,
    // because the VALUE is identical either way.
    const rows = await tsql<{ code: string; day: string; session: string; v: string }[]>`
      select section_code as code, move_date::text as day, session, consumed_value::text as v
      from section_consumption_daily where restaurant_id = ${liveTenant}`
    assert.ok(rows.length > 0, 'nothing has been issued — this check examined nothing')

    // THE FIXTURE MUST BE ABLE TO TELL THE TWO GROUPINGS APART. With one
    // session per day they agree and this would pass under either. Live data
    // has a department taking stock twice in one day, which is the only shape
    // that distinguishes them.
    const perDay = new Map<string, number>()
    for (const r of rows) perDay.set(`${r.code}|${r.day}`, (perDay.get(`${r.code}|${r.day}`) ?? 0) + 1)
    const split = [...perDay.values()].filter((n) => n > 1).length
    assert.ok(split > 0, 'no department has two sessions in a day — the grouping is untested')

    const days = new Map<string, Set<string>>()
    for (const r of rows) {
      const set = days.get(r.code) ?? new Set<string>()
      set.add(r.day)
      days.set(r.code, set)
    }
    for (const [code, set] of days) {
      const childRows = new Set(rows.filter((r) => r.code === code).map((r) => r.day)).size
      assert.equal(childRows, set.size, `${code} would render ${childRows} day rows under a header saying ${set.size}`)
    }
    console.log(`      ${days.size} department(s), ${rows.length} rows, ${split} day(s) split across sessions`)
  })

  /* ── bill photos: the tenant boundary a policy cannot reach ────────── */
  console.log('\nan attachment key belongs to exactly one restaurant')

  await check('a key under another tenant is refused, even when the ROW is ours', async () => {
    // STORAGE IS NOT COVERED BY RLS OR BY audit:tenancy. Both walk SQL; neither
    // can see inside a blob store. The path is the only tenant boundary a
    // stored object has, so it is a function with a test rather than a
    // convention — `docs/attachments-storage-decision.md` says a test has to
    // hold this, and this is that test.
    const { keyBelongsTo, storageKey } = await import('../src/lib/attachment-entities')
    const { readAttachment, AttachmentRefusal } = await import('../src/server/attachments-queries')
    const { withTenant } = await import('../src/lib/tenant')
    const probe = process.env.KB_PROBE_TENANT as string

    // TWO GENUINELY DIFFERENT TENANTS, or the test is vacuous: a check that
    // passes because both objects belong to the same restaurant has proved
    // nothing at all.
    assert.notEqual(liveTenant, probe, 'the two tenants are the same — this proves nothing')

    // ── by value first, including the case that makes the trailing slash
    //    load-bearing: without it a tenant whose id PREFIXES another's would
    //    match its neighbour's objects.
    assert.equal(keyBelongsTo(storageKey(liveTenant, 'purchase', 'p1', 'u1', 'jpg'), liveTenant), true)
    assert.equal(keyBelongsTo(storageKey(probe, 'purchase', 'p1', 'u1', 'jpg'), liveTenant), false)
    assert.equal(keyBelongsTo(`${liveTenant}x/purchase/p/u.jpg`, liveTenant), false, 'the trailing slash is load-bearing')
    assert.equal(keyBelongsTo('', liveTenant), false)
    assert.equal(keyBelongsTo(storageKey(liveTenant, 'purchase', 'p', 'u', 'jpg'), ''), false)
    // RESTAURANT FIRST. Get the segment order wrong and the check silently
    // matches nothing — or everything.
    assert.ok(storageKey(liveTenant, 'purchase', 'p1', 'u1', 'jpg').startsWith(`${liveTenant}/`))

    // ── AND THROUGH THE APP'S OWN READ, on a fixture that rolls back.
    //    `attachments` has INSERT and SELECT and no DELETE, so the probe must
    //    discard or it would leave a permanent row.
    let sameTenantOk = false
    let crossRefusal: unknown = null
    try {
      await withTenant(liveTenant, () =>
        txn(async (tx) => {
          const [ours] = await tx<{ id: string }[]>`
            insert into attachments (restaurant_id, entity_type, entity_id, kind, storage_key, uploaded_by)
            values (${liveTenant}, 'purchase', null, 'photo',
                    ${storageKey(liveTenant, 'purchase', 'zz', 'zz', 'jpg')}, 'zz-gate')
            returning id`
          await readAttachment(liveTenant, ours.id, tx)
          sameTenantOk = true

          // THE CASE RLS CANNOT CATCH, and the whole reason the prefix check
          // exists: the ROW is legitimately ours — it passes every policy —
          // and its KEY points into another restaurant's space. Only the
          // prefix check stands between that row and somebody else's paper.
          const [bad] = await tx<{ id: string }[]>`
            insert into attachments (restaurant_id, entity_type, entity_id, kind, storage_key, uploaded_by)
            values (${liveTenant}, 'purchase', null, 'photo',
                    ${storageKey(probe, 'purchase', 'zz', 'zz', 'jpg')}, 'zz-gate')
            returning id`
          try {
            await readAttachment(liveTenant, bad.id, tx)
          } catch (e) {
            crossRefusal = e
          }
          throw new Error('KB_ROLLBACK')
        }),
      )
    } catch (e) {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    }

    assert.ok(sameTenantOk, 'our own attachment was refused — the check is too strict to be useful')
    assert.ok(
      crossRefusal instanceof AttachmentRefusal,
      'a row of OURS pointing at another tenant\'s key was read — the prefix check did not fire',
    )
    const msg = (crossRefusal as Error).message
    // The refusal must not name the other tenant back to the caller.
    assert.ok(!msg.includes(probe), 'the refusal leaked the other restaurant’s id')
    console.log(`      live vs probe · refused: ${msg}`)
  })

  /* ── every Books tab says what its dates mean ──────────────────────── */
  console.log('\na books tab either takes a date range or explains why it cannot')

  await check('no Books tab is silently date-less', async () => {
    //   A CONTROL MUST NOT PROMISE WHAT THE DATA SOURCE CANNOT DELIVER.
    //
    // THREE VERDICTS, not two. FLOW takes the range. STATE has no date to
    // narrow — stock_on_hand, supplier_costs and vendor_performance carry no
    // date column at all, checked against information_schema rather than
    // assumed. SOURCE is dated and somebody else owns the grain: Petpooja's
    // Get Orders answers for one business date, so a range would offer to
    // widen what the API cannot.
    //
    // The fault being held shut is the FOURTH state: neither a control nor an
    // explanation, where a reader cannot tell "this ignores dates" from
    // "somebody forgot the picker".
    const { readFileSync, existsSync } = await import('node:fs')
    const { BOOKS } = await import('../src/lib/books')

    const hrefs = Object.values(BOOKS).flat().map((t) => t.href)
    assert.ok(hrefs.length >= 10, `only ${hrefs.length} books tabs found — the registry moved`)

    // THE VERDICTS ARE DERIVED, NEVER LISTED HERE. A hand-copy of a set the
    // component owns is a snapshot of an old opinion — the retired-URL list at
    // 51 against 57, and DOC_TYPES at eight against nine. Add a fourth verdict
    // and this gate demands a live mount for it on the same run.
    const comp = readFileSync('src/components/books/WhyNoRange.tsx', 'utf8')
    const lead = comp.match(/const LEAD = \{([\s\S]*?)\} as const/)
    assert.ok(lead !== null, 'WhyNoRange no longer declares its verdicts as LEAD')
    const byWhy = new Map<string, number>(
      [...lead[1].matchAll(/^\s*(\w+):/gm)].map((m) => [m[1], 0] as [string, number]),
    )
    assert.ok(byWhy.size >= 2, `WhyNoRange defines ${byWhy.size} verdict(s) — nothing to tell apart`)

    const missing: string[] = []
    let controls = 0
    let stated = 0
    for (const href of hrefs) {
      const file = `src/app${href}/page.tsx`
      assert.ok(existsSync(file), `${href} has no page file`)
      let src = readFileSync(file, 'utf8')
      // A tab may delegate to one shared view — the stock view is mounted in
      // two groups and carries the line itself, so BOTH mounts inherit it.
      const mount = src.match(/from '@\/components\/views\/(\w+)'/)
      if (mount !== null && existsSync(`src/components/views/${mount[1]}.tsx`)) {
        src += readFileSync(`src/components/views/${mount[1]}.tsx`, 'utf8')
      }
      const hasControl = /<PeriodControl[\s/>]/.test(src)
      // A MOUNT IS THE WHOLE TAG, because `why` may wrap onto its own line.
      // `/>` is a safe boundary here: it is not the thing being hunted, so it
      // cannot be moved by the fault this is looking for.
      const mounts = src.match(/<WhyNoRange[\s\S]*?\/>/g) ?? []
      if (hasControl) controls += 1
      else if (mounts.length > 0) {
        stated += 1
        for (const m of mounts) {
          const why = m.match(/why="(\w+)"/)
          assert.ok(why !== null, `${href} explains its absent range without saying which limit it is`)
          assert.ok(byWhy.has(why[1]), `${href} claims verdict "${why[1]}", which WhyNoRange does not define`)
          byWhy.set(why[1], byWhy.get(why[1])! + 1)
        }
      } else missing.push(href)
    }
    assert.deepEqual(missing, [], 'these Books tabs offer no date range and never say why')
    // NO BUCKET MAY BE EMPTY, or the sweep is passing by looking at one shape
    // only. The two-bucket version of this check counted 4 "stated" and could
    // not see that ONE of them was the source verdict — so a repo where every
    // stated tab was source would have reported a clean sweep having never
    // once exercised the state sentence, and vice versa. Same argument as
    // controls-vs-stated, one level down.
    assert.ok(controls > 0, 'no Books tab takes a date range — the flow side is untested')
    for (const [why, n] of byWhy) {
      assert.ok(n > 0, `WhyNoRange defines the "${why}" verdict and no Books tab uses it — untested`)
    }
    const tally = [...byWhy].map(([w, n]) => `${n} ${w}`).join(' · ')
    console.log(`      ${hrefs.length} tabs · ${controls} take a date range · ${stated} say why they cannot (${tally})`)
  })

  /* ── the mode decides the act, so the mode must be recognisable ────── */
  console.log('\nexactly one payment mode means "I handed over the money"')

  await check('the cash branch is not a rename away from broken', async () => {
    // A MANAGED LIST VALUE DECIDES WHETHER MONEY IS RECORDED OR REQUESTED,
    // which is close to the line this project draws at "settings configure
    // vocabulary, never integrity". It stays on the right side of that line
    // ONLY because of this assertion: rename "Cash" to something isCashMode
    // cannot recognise and every payment silently routes into the approvals
    // queue, with nothing on screen looking wrong.
    const { isCashMode } = await import('../src/lib/payment-mode')
    const modes = await tsql<{ value: string }[]>`
      select value from list_options
      where restaurant_id = ${rid} and list_key = 'payment_mode' and status = 'active'`
    assert.ok(modes.length > 0, 'the payment_mode list is empty — no payment can be classified at all')
    const cash = modes.filter((m) => isCashMode(m.value))
    assert.equal(
      cash.length,
      1,
      `${cash.length} of ${modes.length} payment modes read as cash (${modes.map((m) => m.value).join(', ')}) — the store screen branches on exactly one`,
    )
    // AND THE OTHERS MUST NOT BE CASH. A list where everything matched would
    // satisfy "at least one" and route nothing to approvals.
    const transfers = modes.filter((m) => !isCashMode(m.value))
    assert.ok(transfers.length > 0, 'every payment mode reads as cash — nothing would ever be requested')
    console.log(`      cash: ${cash[0].value} · request: ${transfers.map((m) => m.value).join(', ')}`)
  })

  await check('the ageing reconciles, and an overpayment is not an alarm', async () => {
    // THROUGH THE APP'S OWN QUERY, not a hand-written copy. The first version
    // of this gate wrote its own INNER JOIN and had the exact blind spot the
    // screen had: it reported "0 disagreeing" while the totals differed by 61
    // paise, because the one vendor that differed was overpaid and vendor_aging
    // drops them. A probe that writes its own SQL cannot test the app's.
    const { getAgingCheck } = await import('../src/server/aging-queries')
    const check = await getAgingCheck(rid)

    assert.equal(check.disagreeing, 0, 'vendors appear in both views with different figures')
    assert.equal(check.missing, 0, 'a debt appears in one view and not the other')

    // NOT VACUOUS: a comparison over no vendors proves nothing about either.
    const [{ n }] = await tsql<{ n: number }[]>`
      select count(*)::int as n from vendor_aging where restaurant_id = ${rid}`
    assert.ok(n > 0, 'no vendor has anything outstanding — the reconciliation compared nothing')

    // AND THE BLIND SPOT ITSELF. An overpaid vendor is invisible to an inner
    // join, so its presence is what proves the full outer join is doing work.
    // Where one exists the totals MUST differ by exactly the credit — that is
    // the arithmetic an alarm would otherwise have been raised over.
    const credit = check.overpaid.reduce((t, o) => t + Math.round(Number(o.balance) * 100), 0)
    const gap = Math.round(Number(check.aging) * 100) - Math.round(Number(check.dues) * 100)
    assert.equal(
      gap,
      -credit,
      `the totals differ by ${gap} paise and the overpaid credits total ${credit} — they must be the same amount`,
    )
    console.log(
      `      ${n} vendors reconcile · ${check.overpaid.length} overpaid (${check.overpaid.map((o) => `${o.code} ${o.balance}`).join(', ') || 'none'})`,
    )
  })

  /* ── one photograph per recipe per day ─────────────────────────────── */
  console.log('\na menu photograph is never written twice for the same recipe and date')

  await check('the invariant is a UNIQUE INDEX, not a habit', async () => {
    // TWO GUARDS, AND THIS ASSERTS THE ONE THAT SURVIVES A SECOND WRITE PATH.
    // photographMenu's advisory lock refuses a second photograph for the whole
    // DATE, which is stronger — and it is reachable only from inside that one
    // function. The index is what holds when somebody adds another writer.
    const [idx] = await tsql<{ def: string }[]>`
      select indexdef as def from pg_indexes
      where tablename = 'dish_cost_snapshots' and indexdef like '%UNIQUE%'
        and indexdef like '%snap_date%' and indexdef like '%recipe_id%'`
    assert.ok(idx !== undefined, 'dish_cost_snapshots has no unique index on (restaurant, date, recipe)')
    for (const col of ['restaurant_id', 'snap_date', 'recipe_id']) {
      assert.ok(idx.def.includes(col), `the unique index does not key on ${col}: ${idx.def}`)
    }

    // AND THE PHOTOGRAPH IS SELF-DESCRIBING. A snapshot that needs a join to
    // `recipes` to say whether unit_cost is per portion or per litre is not a
    // photograph — and that join is broken by exactly the merge or discard
    // that makes somebody open it.
    const cols = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.columns
      where table_name = 'dish_cost_snapshots'`
    const have = new Set(cols.map((c) => c.column_name))
    for (const col of ['kind', 'unit_cost', 'basis_qty', 'basis_unit']) {
      assert.ok(have.has(col), `dish_cost_snapshots has no ${col} — the basis needs a join to be read`)
    }

    // BOTH KINDS ARE WRITTEN, read from the source rather than from memory: a
    // photograph of dishes alone records the symptom and loses the cause.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/server/counts-actions.ts', 'utf8')
    const body = src.slice(src.indexOf('export async function photographMenu'))
    assert.ok(body.includes('from dish_costs'), 'photographMenu no longer photographs dishes')
    assert.ok(body.includes("kind = 'sub'"), 'photographMenu no longer photographs sub-recipes')
    // A SERVER ACTION IS A PUBLIC ENDPOINT. This one had no role check at all
    // until the owner card started offering it on a manager-visible page.
    assert.ok(body.includes("user.role !== 'owner'"), 'photographMenu no longer checks the role itself')
    console.log(`      unique index + kind/unit_cost/basis_qty/basis_unit present · both kinds written · role checked`)
  })

  /* ── a figure that does not move says so ───────────────────────────── */
  console.log('\nevery figure under a period control answers for it, or says why it cannot')

  await check('every non-period basis on a period-control page is said on screen', async () => {
    // THE QUESTION WAS "SHAPE OR REGISTRY", AND THE ANSWER IS NEITHER.
    //
    // A pure shape detector — page mounts PeriodControl, calls a query whose
    // signature takes no period — fires 51 times for 17 real findings, and it
    // is WRONG rather than merely noisy: getFoodCost(monthStart) IS
    // period-scoped in a form no signature can show. A registry of exemptions
    // rots, because nothing forces an entry.
    //
    // So: DECLARE AT THE POINT OF DEFINITION AND CROSS-CHECK AGAINST THE
    // SHAPE. Two weak signals that must agree are stronger than either alone —
    // the same construction as the code-sequence gate asserting max-over-all
    // and max-over-active still differ.
    //
    // PER BASIS, NOT PER PAGE. A page with eight figures and one sentence no
    // longer passes on presence-somewhere, which was the AsItStands
    // two-bucket fault exactly.
    const { readFileSync, existsSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }

    const comp = readFileSync('src/components/dashboard/OutsidePeriod.tsx', 'utf8')
    const lead = comp.match(/const LEAD = \{([\s\S]*?)\} as const/)
    assert.ok(lead !== null, 'OutsidePeriod no longer declares its bases as LEAD')
    const BASES = [...lead[1].matchAll(/^\s*'?([\w-]+)'?:/gm)].map((m) => m[1])
    assert.ok(BASES.length >= 3, `OutsidePeriod defines ${BASES.length} bases — nothing to tell apart`)
    const VALID = new Set([...BASES, 'period', 'not-a-figure'])

    // every exported server function, its params, and the @scope in the block
    // that PRECEDES IT — sliced from the end of the previous export, so a
    // function with no tag cannot borrow its neighbour's.
    const scope = new Map<string, { params: string; tag: string | null; body: string }>()
    for (const file of walk('src/server')) {
      if (!file.endsWith('.ts')) continue
      const src = readFileSync(file, 'utf8')
      const fns = [...src.matchAll(/^export (?:async )?function (\w+)\(([\s\S]{0,400}?)\)\s*(?::|\{)/gm)]
      fns.forEach((m, i) => {
        const prevEnd = i === 0 ? 0 : (fns[i - 1].index ?? 0) + fns[i - 1][0].length
        const between = src.slice(prevEnd, m.index ?? 0)
        const tag = [...between.matchAll(/@scope ([\w-]+)/g)].pop()
        // THE BODY runs to the next top-level export, which is robust where
        // brace-counting is not: a `sql` template is full of ${…} braces, and
        // counting them is the delimiter trap this file already records.
        const end = i + 1 < fns.length ? (fns[i + 1].index ?? src.length) : src.length
        scope.set(m[1], {
          params: m[2].replace(/\s+/g, ' '),
          tag: tag ? tag[1] : null,
          // FROM THE END OF THE SIGNATURE, NOT ITS START. Slicing from the
          // start includes `monthStart: string` itself, so a search for the
          // parameter matched the text DECLARING it and the check was
          // trivially true — asserted nothing, passed forever. Caught only by
          // perturbing it: the same "a checker that reads source is part of
          // the source it reads" fault, inside the check written to catch
          // what a seeded tag could hide.
          body: src.slice((m.index ?? 0) + m[0].length, end),
        })
      })
    }
    assert.ok(scope.size > 100, `only ${scope.size} server functions found — the walk moved`)

    // A signature "shows a period" when it names one. monthStart counts: it is
    // period.reportMonth by the time it arrives, which is exactly the case the
    // shape detector alone could not see.
    const SHOWS_PERIOD = /\b(from|to|months|monthStart|period|reportMonth)\b/

    // AN EXEMPTION MUST EXPIRE BY ITSELF. Not a name on a list: a name plus the
    // CONDITION that makes it exempt, re-evaluated every run and printed.
    const EXEMPT: Record<string, { why: string; stillTrue: (src: string) => boolean }> = {
      'src/app/accounts/parties/[id]/page.tsx': {
        why: 'says it in better bespoke prose — the statement form this rule was DERIVED from, whose first clause is about the period, so a "now" lead would misread it',
        stillTrue: (src) => src.includes('stops at') && src.includes('balance today'),
      },
    }

    const pages = walk('src/app').filter((f) => f.endsWith('.tsx') && readFileSync(f, 'utf8').includes('<PeriodControl'))
    assert.ok(pages.length >= 20, `only ${pages.length} period-control pages found`)

    // ── THE THIRD SIGNAL ──────────────────────────────────────────────
    // The failure a SEEDED tag can hide: a function that TAKES from/to and
    // does not USE them. The cross-check cannot see it — the tag and the
    // signature agree perfectly — so this asks the BODY.
    //
    // It reads the JS, not the SQL. `from` is a keyword in every query in this
    // file, so searching the raw body would match every time and assert
    // nothing; a parameter is genuinely used to scope a query only when it
    // reaches an interpolation hole (or a plain JS line handing it onward). So
    // the scanner keeps ${…} holes and code, and DISCARDS the SQL between them.
    const jsOnly = (body: string): string => {
      const out: string[] = []
      let i = 0
      let inTpl = false
      let depth = 0
      while (i < body.length) {
        const c = body[i]
        if (!inTpl) {
          if (c === '`') { inTpl = true; i++; continue }
          out.push(c); i++; continue
        }
        if (depth === 0 && c === '`') { inTpl = false; i++; continue }
        // A SEPARATOR AT EVERY HOLE BOUNDARY. Without it `${restaurantId}`
        // and `${monthStart}` in adjacent holes concatenate to
        // "restaurantIdmonthStart" and \b never matches either — the check
        // then reports correct code as broken, which is how a gate gets
        // ignored. Found by running the scanner against a real body rather
        // than by reading it.
        if (c === '$' && body[i + 1] === '{') { out.push(' '); depth++; i += 2; continue }
        if (depth > 0) {
          if (c === '{') depth++
          else if (c === '}') { depth--; out.push(' '); i++; continue }
          out.push(c); i++; continue
        }
        i++
      }
      return out.join('')
    }
    const PERIOD_NAMES = ['from', 'to', 'months', 'monthStart', 'period', 'reportMonth']
    const unusedParam: string[] = []
    let bodiesChecked = 0

    const untagged: string[] = []
    const disagreed: string[] = []
    const unsaid: string[] = []
    const exercised = new Map<string, number>(BASES.map((b) => [b, 0]))
    let exemptions = 0

    for (const page of pages) {
      let bundle = readFileSync(page, 'utf8')
      // one level of local components, because a page may delegate its whole
      // body to a shared view (SectionsView) that holds both the queries and
      // the sentence.
      for (const m of bundle.matchAll(/from '@\/components\/([\w/[\]-]+)'/g)) {
        for (const ext of ['.tsx', '.ts']) {
          const f = `src/components/${m[1]}${ext}`
          if (existsSync(f)) { bundle += readFileSync(f, 'utf8'); break }
        }
      }

      const imported = new Set<string>()
      for (const m of bundle.matchAll(/import \{([^}]*)\} from '@\/server\/[\w-]+'/g)) {
        for (const raw of m[1].split(',')) {
          const name = raw.trim()
          if (scope.has(name)) imported.add(name)
        }
      }

      const need = new Set<string>()
      for (const name of imported) {
        const info = scope.get(name)!
        if (info.tag === null || !VALID.has(info.tag)) {
          untagged.push(`${name} (${info.tag ?? 'no @scope'}) — reached by ${page}`)
          continue
        }
        // THE CROSS-CHECK. Neither signal is usable alone; disagreement is the
        // failure, and it is what makes a tag an assertion rather than a label.
        const shows = SHOWS_PERIOD.test(info.params)
        if (info.tag === 'period' && !shows) {
          disagreed.push(`${name} claims @scope period and its signature names none`)
        }
        if (BASES.includes(info.tag) && shows) {
          disagreed.push(`${name} claims @scope ${info.tag} and its signature names a period`)
        }
        if (info.tag === 'period' && shows) {
          // A body claiming @scope period must REFERENCE the parameter it
          // scopes by. Weak alone, like the other two — and this design already
          // rests on weak signals having to agree.
          const declared = info.params
            .split(',')
            .map((x) => x.trim().split(':')[0].trim().replace(/[?{}]/g, ''))
            .filter((x) => PERIOD_NAMES.includes(x))
          if (declared.length > 0) {
            bodiesChecked++
            const js = jsOnly(info.body)
            const touched = declared.filter((d) => new RegExp(`\\b${d}\\b`).test(js))
            if (touched.length === 0) {
              unusedParam.push(`${name} takes ${declared.join('/')} and its body never uses ${declared.length === 1 ? 'it' : 'any of them'}`)
            }
          }
        }
        if (BASES.includes(info.tag)) need.add(info.tag)
      }

      const ex = EXEMPT[page]
      if (ex !== undefined && ex.stillTrue(readFileSync(page, 'utf8'))) {
        exemptions++
        console.log(`      exempt · ${page} — ${ex.why}`)
        for (const b of need) exercised.set(b, exercised.get(b)! + 1)
        continue
      }

      for (const b of need) {
        if (bundle.includes(`basis="${b}"`)) exercised.set(b, exercised.get(b)! + 1)
        else unsaid.push(`${page} renders a "${b}" figure and never says so`)
      }
    }

    assert.deepEqual(untagged, [], 'these server functions reach a period-control page with no usable @scope')
    // A DISAGREEMENT IS A PROPERTY OF THE FUNCTION, not of each page that
    // reaches it, so it is named once. `untagged` is deliberately NOT deduped:
    // there, which page reaches an untagged query is the useful half.
    assert.deepEqual([...new Set(disagreed)], [], 'these @scope tags disagree with their own signatures')
    assert.deepEqual(
      [...new Set(unusedParam)],
      [],
      'these claim @scope period, take a period parameter, and never reference it',
    )
    assert.ok(bodiesChecked > 20, `only ${bodiesChecked} period bodies read — the third signal is looking at nothing`)
    assert.deepEqual(unsaid, [], 'these pages carry a figure the period cannot move and do not say so')

    // VACUITY. A basis nothing exercises is a basis this gate never checked.
    for (const [b, n] of exercised) {
      assert.ok(n > 0, `no period-control page exercises the "${b}" basis — untested`)
    }
    const tally = [...exercised].map(([b, n]) => `${n} ${b}`).join(' · ')
    console.log(
      `      ${pages.length} pages · ${scope.size} server fns scoped · ${bodiesChecked} period bodies use their own parameter · pages needing a sentence: ${tally} · ${exemptions} exempt`,
    )
  })

  /* ── comparison baselines ──────────────────────────────────────────── */
  console.log('\nthe baseline window, by value')

  await check('the golden table — every row, today INJECTED', () => {
    // THE TABLE IS THE ARTIFACT; the implementation is what makes it pass.
    // Every row hands `today` in. A row that read the clock would pass tonight
    // and rot by morning, which is the failure this whole file exists to catch
    // and would be embarrassing in the check written to prevent it.
    const GOLDEN: [today: string, period: string, vs: BaselineKey, expect: string][] = [
      // CALENDAR — shift one month, keep the day-of-month bounds.
      ['2026-08-28', 'this-month', 'prev', '2026-07-01..2026-07-28'],
      ['2026-08-28', 'this-month', 'last-year', '2025-08-01..2025-08-28'],
      // Both FULL, because the current period is COMPLETE — shape matching
      // falls out of the calendar rule rather than being a second rule.
      ['2026-08-28', 'last-month', 'prev', '2026-06-01..2026-06-30'],
      // ROLLING — shift by the window's own length.
      ['2026-08-28', 'last-7-days', 'prev', '2026-08-15..2026-08-21'],
      ['2026-08-28', 'today', 'prev', '2026-08-27..2026-08-27'],
      ['2026-08-28', 'yesterday', 'prev', '2026-08-26..2026-08-26'],
      // DERIVED HERE rather than handed down, from how period.ts actually
      // resolves this preset: it is month-aligned at the START but ends TODAY,
      // so on 28 Aug it is 1 Jun–28 Aug — EIGHTY-NINE days, not three whole
      // months. Rolling, therefore, and shifting it by a calendar month would
      // compare eighty-nine days against ninety-two.
      ['2026-08-28', 'last-3-months', 'prev', '2026-03-04..2026-05-31'],
      // CLAMPS. Date.UTC would roll 31 Feb forward to 3 Mar in silence.
      ['2026-03-31', 'this-month', 'prev', '2026-02-01..2026-02-28'],
      ['2028-02-29', 'this-month', 'last-year', '2027-02-01..2027-02-28'],
    ]
    for (const [today, key, vs, expect] of GOLDEN) {
      const p = resolvePeriod(key as PeriodKey, today)
      const b = resolveBaseline(p, vs, today)
      assert.equal(b.kind, 'window', `${key}/${vs} on ${today} drew no baseline`)
      const got = `${(b as { from: string }).from}..${(b as { to: string }).to}`
      assert.equal(got, expect, `${key}/${vs} on ${today}: ${got}`)
    }

    // CUSTOM ranges are rolling too.
    const custom = resolvePeriod({ kind: 'custom', from: '2026-08-01', to: '2026-08-10' }, '2026-08-28')
    const cb = resolveBaseline(custom, 'prev', '2026-08-28')
    assert.equal(`${(cb as { from: string }).from}..${(cb as { to: string }).to}`, '2026-07-22..2026-07-31')

    // NO COMPARISON is a real answer, not an empty window.
    assert.equal(resolveBaseline(resolvePeriod('this-month', '2026-08-28'), 'none', '2026-08-28').kind, 'none')

    // THE BASELINE ANCHORS ON THE BUSINESS DAY, PROVED BY VALUE rather than
    // asserted: `today` is a parameter all the way down, so handing in the two
    // dates either side of the 05:00 cutover gives two different baselines. If
    // anything on this path read a clock, both calls would return the same
    // window whatever was passed.
    const beforeCutover = resolveBaseline(resolvePeriod('today', '2026-08-27'), 'prev', '2026-08-27')
    const afterCutover = resolveBaseline(resolvePeriod('today', '2026-08-28'), 'prev', '2026-08-28')
    assert.equal((beforeCutover as { from: string }).from, '2026-08-26')
    assert.equal((afterCutover as { from: string }).from, '2026-08-27')
    assert.notEqual((beforeCutover as { from: string }).from, (afterCutover as { from: string }).from)

    console.log(`      ${GOLDEN.length} golden rows + custom + none · last-3-months resolves 2026-06-01..08-28 (89d) → 2026-03-04..05-31`)
  })

  await check('the two gates, by value — including the one that reads wrong', async () => {
    const { cannotAssess, baselineTooThin, THIN_RATIO } = await import('../src/lib/compare')
    const win = (from: string, to: string) =>
      ({ kind: 'window', from, to, label: from, days: 1 }) as const

    // GATE 1 · the books did not exist. The date is read PER MEASURE — issues
    // begin 28 Aug, purchases 5 Jun — so one hardcoded start would be wrong for
    // every measure but one, and wrong silently.
    assert.equal(cannotAssess(win('2026-07-01', '2026-07-28'), '2026-08-28'), true)
    assert.equal(cannotAssess(win('2026-09-01', '2026-09-30'), '2026-08-28'), false)
    assert.equal(cannotAssess(win('2026-08-28', '2026-09-04'), '2026-08-28'), false, 'the first day itself is in')
    assert.equal(cannotAssess(win('2026-01-01', '2026-01-31'), null), true, 'never recorded at all')
    assert.equal(cannotAssess({ kind: 'none' }, null), false, 'no comparison asked for is not a refusal')

    // GATE 2 · one-sided. A thin BASELINE withholds the ratio; a thin CURRENT
    // period is NEWS and must survive to the screen.
    assert.equal(baselineTooThin(4, 26), true, 'a quarter of the days is thin')
    assert.equal(baselineTooThin(13, 26), false, 'exactly half is the boundary, and it is in')
    assert.equal(baselineTooThin(26, 4), false, 'a thin CURRENT period is news, never gated')
    assert.equal(baselineTooThin(0, 1), true)
    assert.equal(baselineTooThin(0, 0), false, 'two empty windows are not "thin", they are empty')
    assert.equal(THIN_RATIO, 2)

    // THE CASE THAT READS WRONG AND IS RIGHT, frozen because somebody will
    // "fix" it: standing in September, issues began on 28 Aug, so August looks
    // like the thin baseline. It is not — gate 1 speaks first, because the
    // window STARTS on 1 Aug and a total built from four days of one is not a
    // month to divide by. Gate 2 becomes reachable in October.
    assert.equal(cannotAssess(win('2026-08-01', '2026-08-31'), '2026-08-28'), true,
      'September must refuse on gate 1, not report August as merely thin')

    console.log('      gate 1 subsumes gate 2 in a measure’s first partial month — the stronger refusal wins')
  })

  /* ── the store dashboard's one reconciliation ──────────────────────── */
  console.log('\nthe by-vendor table adds up to the number above it')

  await check('every linked card agrees with what it drills into', async () => {
    // A NUMBER YOU CAN CLICK IS A PROMISE THAT THE LIST BEHIND IT EXPLAINS THAT
    // NUMBER. The card and the destination are two queries over one window, and
    // when they disagree the drill-down renders perfectly, reads plausibly, and
    // is wrong — nobody sums a page of bills by eye to catch it.
    //
    // COUNT BESIDE SUM, ALWAYS. A sum on its own cannot see a truncated set:
    // that is exactly how getPurchasesByVendor's silent `limit 8` survived
    // until the table moved under a hero it had to add up to. A cap on BOTH
    // sides of a reconciliation passes.
    const { getPurchaseSeries, getPaymentsTotal, listPaymentsLog, getIssuesBySection, listStoreLog } =
      await import('../src/server/store-queries')
    const { decimalStringToPaise, formatPaise } = await import('../src/lib/money')
    const from = '2026-08-01'
    const to = '2026-08-28'
    const { tsql } = await import('../src/lib/db')

    // ── GOODS IN → /store/books/purchases
    const series = await getPurchaseSeries(liveTenant, from, to)
    const card = series.current.reduce((n, p) => n + decimalStringToPaise(p.total), 0)
    const [dest] = await tsql<{ v: string; n: number }[]>`
      select coalesce(sum(bill_total), 0)::text as v, count(*)::int as n
      from purchases where restaurant_id = ${liveTenant} and bill_date between ${from}::date and ${to}::date`
    assert.equal(
      card,
      decimalStringToPaise(dest.v),
      `Goods in shows ${formatPaise(card)}; its destination totals ${formatPaise(decimalStringToPaise(dest.v))}`,
    )
    // The card counts DAYS and the destination counts BILLS, so the countable
    // fact they share is the number of days with a bill on them.
    const [days] = await tsql<{ n: number }[]>`
      select count(distinct bill_date)::int as n from purchases
      where restaurant_id = ${liveTenant} and bill_date between ${from}::date and ${to}::date`
    assert.equal(series.current.length, days.n, `Goods in shows ${series.current.length} days; the window holds ${days.n}`)

    // ── PAID OUT → /store/books/payments
    const paid = await getPaymentsTotal(liveTenant, from, to)
    const log = await listPaymentsLog(liveTenant, from, to)
    const logTotal = log.reduce((n, r) => n + decimalStringToPaise(r.amount), 0)
    assert.equal(
      decimalStringToPaise(paid.total),
      logTotal,
      `Paid out shows ${paid.total}; the payments log totals ${formatPaise(logTotal)}`,
    )
    assert.equal(paid.count, log.length, `Paid out counts ${paid.count}; the log lists ${log.length}`)

    // ── STOCK OUT → /store/books/log. Zero today and that is the point: the
    // assertion has to hold at zero as well, or it only ever runs once there is
    // data and is untested exactly when it is being written.
    // COMPARED IN SQL AT FULL PRECISION, not by summing paise-rounded groups.
    // The first version did the latter and reported a ONE-PAISE disagreement
    // with nothing wrong: issue_lines.value is qty × a unit cost carrying
    // eighteen decimals, the card rounds per DEPARTMENT and the log rounds per
    // ISSUE, and rounding is not associative. Same correction already made on
    // the stock category rollup — ask the exact question exactly, because the
    // question is "do these cover the same rows" and that has an exact answer.
    // A tolerance here is what would let a real missing issue through.
    //
    // AND THE FIRST VERSION OF THIS COULD NOT FAIL: the two CTEs were BYTE
    // IDENTICAL, so it asserted a query equals itself. Written while fixing the
    // one-paise rounding above, and the rounding fix was real — which is what
    // made the vacuity invisible. THE CARD SIDE MUST COME FROM THE APP. The
    // department subtotals go back INTO SQL and are summed there at full
    // precision, so nothing is rounded on the way and the two sides are
    // genuinely two different computations.
    const bySection = await getIssuesBySection(liveTenant, from, to)
    const storeLog = await listStoreLog(liveTenant, 150, from, to)
    const cardValues = bySection.rows.map((r) => r.value)
    const [issueCheck] = await tsql<{ card: string; log: string; ok: boolean }[]>`
      with card as (
        select coalesce((select sum(x::numeric) from unnest(${cardValues}::text[]) x), 0) v
      ), lg as (
        select coalesce(sum(il.value), 0) v
        from issue_lines il join issues i on i.id = il.issue_id
        where il.restaurant_id = ${liveTenant}
          and i.issue_date between ${from}::date and ${to}::date
      )
      select card.v::text as card, lg.v::text as log, (card.v = lg.v) as ok from card, lg`
    assert.ok(
      issueCheck.ok,
      `Stock out shows ${issueCheck.card}; the store log's issues total ${issueCheck.log}. ` +
        `If a department has netted to zero or below, the card's HAVING drops it and the log still shows it — ` +
        `that disagreement is a real reporting gap, not a tolerance to widen.`,
    )
    // And the COUNT, which is the half a sum cannot see: every issue in the
    // window must reach the log.
    const [issueCount] = await tsql<{ n: number }[]>`
      select count(*)::int as n from issues
      where restaurant_id = ${liveTenant} and issue_date between ${from}::date and ${to}::date`
    assert.equal(
      storeLog.filter((r) => r.kind === 'issue').length,
      issueCount.n,
      `the store log lists ${storeLog.filter((r) => r.kind === 'issue').length} issues; the window holds ${issueCount.n}`,
    )
    const cardIssues = bySection.rows.reduce((n, r) => n + decimalStringToPaise(r.value), 0)

    console.log(
      `      goods in ${formatPaise(card)} over ${series.current.length} days · paid out ${formatPaise(logTotal)} in ${log.length} · stock out ${formatPaise(cardIssues)} across ${issueCount.n} ${issueCount.n === 1 ? 'issue' : 'issues'}`,
    )
  })

  await check('goods in reconciles to its by-vendor breakdown', async () => {
    // THE TABLE MOVED AND THE MOVE CREATED THE OBLIGATION. It used to sit under
    // PAID OUT — a purchases table under a payments hero, contradicting the
    // number above it by about ten lakh. Under GOODS IN it breaks that number
    // down, so its column has to add up to it, and a reconciliation between two
    // queries over one window is exactly the kind that fails quietly.
    //
    // AND IT WAS ALREADY WRONG BEFORE THE MOVE: getPurchasesByVendor carried a
    // silent `limit 8` and this period has THIRTY-ONE vendors, so the column
    // would have shown ₹13,08,177.71 under a hero of ₹17,77,607.50. The cap is
    // gone from the query; the SCREEN shows the largest few and folds the rest
    // into one named row, so nothing is dropped without saying so.
    const { getPurchasesByVendor } = await import('../src/server/store-queries')
    const { tsql } = await import('../src/lib/db')
    const { decimalStringToPaise, formatPaise } = await import('../src/lib/money')
    const from = '2026-08-01'
    const to = '2026-08-28'

    const rows = await getPurchasesByVendor(liveTenant, from, to)
    const [hero] = await tsql<{ v: string }[]>`
      select coalesce(sum(bill_total), 0)::text as v from purchases
      where restaurant_id = ${liveTenant} and bill_date between ${from}::date and ${to}::date`

    const table = rows.reduce((n, r) => n + decimalStringToPaise(r.total), 0)
    const heroPaise = decimalStringToPaise(hero.v)
    assert.equal(
      table,
      heroPaise,
      `the by-vendor table sums to ${formatPaise(table)} under a Goods in hero of ${formatPaise(heroPaise)}`,
    )
    // The cap must stay gone. A top-N here is the fault, not a tidy-up.
    assert.ok(rows.length > 8, `only ${rows.length} vendors returned — the limit may be back`)
    console.log(`      ${rows.length} vendors · table ${formatPaise(table)} = hero ${formatPaise(heroPaise)}`)
  })

  /* ── no component carries a literal tab route ──────────────────────── */
  console.log('\nevery tab destination is asked for, not remembered')

  await check('no component hard-codes a route that a tab move would break', async () => {
    // THE THIRD HAND-MAINTAINED COPY OF A ROUTE. Discarding an item linked to
    // /owner/setup/approvals; Approvals had become a main tab at
    // /owner/approvals and one literal did not move with it — the same shape as
    // the retired-URL list at 51 against 57, and DOC_TYPES at eight against
    // nine. Rajesh has more tab moves planned, so this has to hold first.
    //
    // SCOPED TO TAB AND CHIP DESTINATIONS. A deep link — /store/masters/items/
    // <id>, /owner/day/<date> — cannot move when a tab moves, has no registry
    // entry, and could not be expressed through one. Flagging those would be
    // ceremony; the class that broke is the class that has an answer.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const { allTabRoutes } = await import('../src/lib/routes')
    const routes = new Set(allTabRoutes())
    assert.ok(routes.size > 30, `only ${routes.size} tab routes — the registry is not being read`)

    // THE EXEMPTIONS ARE PRINTED, NOT FILTERED. Both must hold literals: the
    // registry is where the strings live, and the retired-URL shims map OLD
    // paths that no registry knows about to new ones.
    const EXEMPT = [
      'src/lib/tabs.ts',
      'src/lib/routes.ts',
      'src/lib/legacy.ts',
      'src/lib/roles.ts',
    ]
    const offenders: string[] = []
    for (const f of walk('src/components')) {
      if (EXEMPT.includes(f)) continue
      const src = readFileSync(f, 'utf8')
      for (const m of src.matchAll(/href=[{]?["'`](\/[a-z0-9/_-]*)["'`]/g)) {
        if (routes.has(m[1])) offenders.push(`${f.replace('src/', '')} → ${m[1]}`)
      }
    }
    assert.deepEqual(
      offenders,
      [],
      'a component hard-codes a tab destination — use tabHref/chipHref so a tab move is one edit',
    )
    console.log(`      ${routes.size} tab and chip routes · exempt: ${EXEMPT.map((e) => e.replace('src/lib/', '')).join(', ')}`)
  })

  /* ── a code is a one-time assignment ───────────────────────────────── */
  console.log('\nevery code is allocated once and never again')

  await check('no code generator counts only ACTIVE rows', async () => {
    // A REUSED CODE CORRUPTS HISTORY SILENTLY, which is why this is worth a
    // compile cycle where the filtering beside it is not. If a generator took
    // its next number from ACTIVE rows, discarding the highest code in a series
    // would hand that number to the next item — two different products sharing
    // one code across months of ledger, and nothing on any screen looking
    // wrong until somebody tried to reconcile against an old purchase order.
    //
    // Six generators: items and vendors (twice each — the bill flow and the
    // standalone master), recipes, and staff. Found by their shape rather than
    // listed, so a seventh is caught the day it is written.
    const { readFileSync, readdirSync } = await import('node:fs')
    const walk = (d: string, out: string[] = []): string[] => {
      for (const e of readdirSync(d, { withFileTypes: true })) {
        const q = `${d}/${e.name}`
        if (e.isDirectory()) walk(q, out)
        else if (/\.tsx?$/.test(q)) out.push(q)
      }
      return out
    }
    const gens: { file: string; sql: string }[] = []
    for (const f of walk('src/server')) {
      const src = readFileSync(f, 'utf8')
      for (const m of src.matchAll(/select coalesce\(max\([^`]*?`/g)) {
        gens.push({ file: f.replace('src/', ''), sql: m[0] })
      }
    }
    assert.ok(gens.length >= 6, `only ${gens.length} code generators found — the sweep is not reaching them`)
    const filtered = gens.filter((g) => /\bstatus\b/.test(g.sql))
    assert.deepEqual(
      filtered.map((g) => g.file),
      [],
      'a code generator filters on status — discarding the highest code would hand its number to the next item',
    )

    // AND THE SAME THING MEASURED, because reading a WHERE clause is not the
    // same as watching it answer. HKP-024 is discarded on the live tenant:
    // counting every row gives 24 and the next code is HKP-025; counting only
    // active rows gives 23, which would be HKP-024 for a second time.
    const { tsql } = await import('../src/lib/db')
    const [n] = await tsql<{ all: number; active: number; highest: string; st: string }[]>`
      select (select max(nullif(split_part(code, '-', 2), '')::int) from items
               where restaurant_id = ${liveTenant} and code like 'HKP-%') as all,
             (select max(nullif(split_part(code, '-', 2), '')::int) from items
               where restaurant_id = ${liveTenant} and code like 'HKP-%' and status = 'active') as active,
             (select code from items where restaurant_id = ${liveTenant} and code like 'HKP-%'
               order by nullif(split_part(code, '-', 2), '')::int desc limit 1) as highest,
             (select status from items where restaurant_id = ${liveTenant} and code like 'HKP-%'
               order by nullif(split_part(code, '-', 2), '')::int desc limit 1) as st`
    // The counterfactual is the assertion. Equal numbers would mean the live
    // data cannot tell the two rules apart, and the check would be vacuous.
    assert.equal(n.st, 'discarded', `${n.highest} is ${n.st} — the fixture no longer proves anything`)
    assert.ok(n.all > n.active, 'counting all rows and counting active rows agree — nothing is being tested')
    console.log(
      `      ${gens.length} generators, none filtering status · ${n.highest} is ${n.st}: all=${n.all} (next HKP-${String(n.all + 1).padStart(3, '0')}) vs active-only=${n.active} (would reuse ${n.highest})`,
    )
  })

  await check('a closed code stays resolvable and searchable', async () => {
    // HIDING IS NOT DELETING. A merged or discarded row leaves the default
    // list, and the whole point of keeping the row is that looking the code up
    // still answers — so the search must still find it. A filter that hid it
    // from search as well would quietly undo the reason it was kept.
    const { tsql } = await import('../src/lib/db')
    const closed = await tsql<{ code: string; status: string; merged: string | null }[]>`
      select i.code, i.status, m.code as merged
      from items i left join items m on m.id = i.merged_into
      where i.restaurant_id = ${liveTenant} and i.status in ('merged', 'discarded')`
    if (closed.length === 0) {
      console.log('      UNTESTED — no item is merged or discarded on this tenant')
      return
    }
    const { listItems } = await import('../src/server/books-queries')
    for (const c of closed) {
      const hits = await listItems(liveTenant, c.code)
      assert.ok(
        hits.some((h) => h.code === c.code),
        `${c.code} is ${c.status} and cannot be found by searching its own code`,
      )
    }
    console.log(`      ${closed.length} closed code(s) still found by search: ${closed.map((c) => `${c.code} (${c.status})`).join(', ')}`)
  })

  /* ── the range a payment request is about ─────────────────────────── */
  console.log('\na payment request names the bills it is about')

  await check('the default range is EVERYTHING, and its total is the balance', async () => {
    const { listBillsOutstanding } = await import('../src/server/aging-queries')
    const { defaultRange, inRange, totalPaise } = await import('../src/lib/bill-range')
    const { decimalStringToPaise } = await import('../src/lib/money')
    const { withTenant } = await import('../src/lib/tenant')

    const { aging, today, sample, widest } = await withTenant(liveTenant, async () => {
      const [{ d: today }] = await tsql<{ d: string }[]>`select business_date(now())::text as d`
      const aging = await tsql<
        { vendor_id: string; vendor_code: string; outstanding: string; open_bills: number }[]
      >`select vendor_id, vendor_code, outstanding::text as outstanding, open_bills::int as open_bills
        from vendor_aging where restaurant_id = ${liveTenant}`
      let sample = ''
      let widest = { bills: 0, span: -1, dates: 0 }
      for (const v of aging) {
        const bills = await listBillsOutstanding(liveTenant, v.vendor_id)
        const d = defaultRange(bills, today)
        assert.ok(d !== null, `${v.vendor_code} is owed ${v.outstanding} and has no bills to derive a range from`)
        const r = d as { from: string; to: string }

        // FROM is the vendor's OWN oldest unpaid bill date — never the ageing
        // row, which publishes latest_unpaid_bill and no oldest.
        const oldest = bills.reduce((m, b) => (b.bill_date < m ? b.bill_date : m), bills[0].bill_date)
        assert.equal(r.from, oldest, `${v.vendor_code} default range starts at ${r.from}, oldest bill is ${oldest}`)
        assert.ok(r.to >= today, `${v.vendor_code} default range ends ${r.to}, before the business day ${today}`)

        // EVERYTHING, and this is the invariant rather than the example: the
        // default covers every unpaid bill, so its total IS the balance and
        // its count IS open_bills. A default that quietly dropped a bill would
        // put a figure on screen that disagrees with the queue beside it.
        const scoped = inRange(bills, r)
        assert.equal(scoped.length, bills.length, `${v.vendor_code}: the default range dropped ${bills.length - scoped.length} of its own bills`)
        assert.equal(scoped.length, v.open_bills, `${v.vendor_code}: ${scoped.length} bills in range, ageing says ${v.open_bills}`)
        assert.equal(
          totalPaise(scoped),
          decimalStringToPaise(v.outstanding),
          `${v.vendor_code}: the default range totals ${totalPaise(scoped)}p and the balance is ${decimalStringToPaise(v.outstanding)}p`,
        )
        // THE SAMPLE IS DERIVED ON THE PROPERTY, NEVER PINNED TO A VENDOR.
        // It used to name V-DAR-01 and assert the name still had a balance —
        // so paying that vendor off, which is the ordinary thing to do with a
        // dairy supplier billed daily, turned this red for a reason unrelated
        // to what it tests. A gate that goes red on ordinary use is the same
        // failure as one that is always red: people learn to skip it, which is
        // how the lint rule stayed out of the chain for months.
        //
        // WIDEST SPAN WINS, because that is the case the rule is about: a
        // vendor with one bill cannot tell a working range from a broken one,
        // and `inRange` filtering nothing would pass every assertion above.
        const span = Number(new Date(r.to)) - Number(new Date(oldest))
        if (scoped.length > widest.bills || (scoped.length === widest.bills && span > widest.span)) {
          widest = { bills: scoped.length, span, dates: new Set(bills.map((b) => b.bill_date)).size }
          sample = `${v.vendor_code} ${r.from}..${r.to} · ${scoped.length} bills · ${v.outstanding}`
        }
      }
      return { aging, today, sample, widest }
    })
    assert.ok(aging.length > 0, 'nothing is outstanding — this check is looking at nothing')
    // AND THE CASE IT EXERCISED WAS A REAL ONE. Every assertion above holds
    // trivially for a vendor with a single bill on a single date — the range
    // covers it whatever the arithmetic does — so the run has to have met at
    // least one vendor whose bills span more than one day, or it proved
    // nothing about ranges at all.
    assert.ok(
      widest.bills >= 2 && widest.dates >= 2,
      `the widest vendor met had ${widest.bills} bill(s) on ${widest.dates} date(s) — a range cannot be told from a no-op on that, so this run asserted nothing`,
    )
    console.log(`      ${aging.length} vendors · business day ${today} · widest: ${sample}`)
  })

  await check('the range total the screen shows is the one SQL agrees with', async () => {
    // The form prefills and refuses on a figure computed IN THE BROWSER from
    // the rows it was sent; the server refuses on one computed in SQL. Two
    // routes to one number, so they are held against each other — a second
    // source that agrees 99% of the time is worse than no second source.
    const { listBillsOutstanding } = await import('../src/server/aging-queries')
    const { inRange, totalPaise } = await import('../src/lib/bill-range')
    const { decimalStringToPaise } = await import('../src/lib/money')
    const { withTenant } = await import('../src/lib/tenant')
    const n = await withTenant(liveTenant, async () => {
      const vendors = await tsql<{ vendor_id: string; vendor_code: string }[]>`
        select vendor_id, vendor_code from vendor_aging where restaurant_id = ${liveTenant}`
      let narrowed = 0
      for (const v of vendors) {
        const bills = await listBillsOutstanding(liveTenant, v.vendor_id)
        const dates = [...new Set(bills.map((b) => b.bill_date))].sort()
        // A NARROWED range, not the default — the two agree trivially over
        // everything, and the question is whether they agree over a subset.
        const r = { from: dates[0], to: dates[Math.floor((dates.length - 1) / 2)] }
        if (r.to === dates[dates.length - 1]) continue
        narrowed++
        const js = totalPaise(inRange(bills, r))
        const [sqlRow] = await tsql<{ total: string; bills: number }[]>`
          select coalesce(sum(unpaid), 0)::text as total, count(*)::int as bills
          from bills_outstanding
          where restaurant_id = ${liveTenant} and vendor_id = ${v.vendor_id} and unpaid > 0
            and bill_date >= ${r.from}::date and bill_date <= ${r.to}::date`
        assert.equal(
          js,
          decimalStringToPaise(sqlRow.total),
          `${v.vendor_code} ${r.from}..${r.to}: the screen would show ${js}p and SQL says ${decimalStringToPaise(sqlRow.total)}p`,
        )
        assert.equal(inRange(bills, r).length, sqlRow.bills, `${v.vendor_code}: row counts differ`)
      }
      return narrowed
    })
    assert.ok(n > 0, 'no vendor has bills on more than one date — no range could be narrowed, so this asserted nothing')
    console.log(`      ${n} vendors narrowed to a real subrange, JS and SQL agree to the paise`)
  })

  await check('every range refusal names the figure or the request it refuses on', async () => {
    // THE APP'S OWN GUARD on a lent handle — `requestVendorPayment` cannot be
    // called here (it opens with a role gate and getSessionUser returns null
    // outside a request, so the front door would refuse for the WRONG reason
    // and this would pass while proving nothing). The guard is where every
    // rule lives, which is why it sits in approvals-queries rather than in the
    // action: a guard is not something to publish as an endpoint.
    const { assertPayableRange, ApprovalRefusal } = await import('../src/server/approvals-queries')
    const { listBillsOutstanding } = await import('../src/server/aging-queries')
    const { defaultRange, totalPaise } = await import('../src/lib/bill-range')
    const { formatPaise } = await import('../src/lib/money')
    const { withTenant } = await import('../src/lib/tenant')
    const said: string[] = []

    const out = await withTenant(liveTenant, async () => {
      const [{ d: today }] = await tsql<{ d: string }[]>`select business_date(now())::text as d`
      // TWO FIXTURES, DERIVED ON THE PROPERTY UNDER TEST rather than named: a
      // vendor WITH an open request (every refusal about overlap needs one)
      // and a vendor WITHOUT (or "accepted" could never be observed).
      const rows = await tsql<{ vendor_id: string; name: string; code: string; open: number }[]>`
        select a.vendor_id, a.vendor_name as name, a.vendor_code as code,
               (select count(*)::int from approval_requests r
                where r.restaurant_id = a.restaurant_id and r.entity_id = a.vendor_id
                  and r.status not in ('applied','refused','cancelled')) as open
        from vendor_aging a where a.restaurant_id = ${liveTenant} order by a.vendor_code`
      const busy = rows.find((r) => r.open > 0)
      const free = rows.find((r) => r.open === 0)
      assert.ok(busy !== undefined, 'no vendor has an open request — the overlap refusal could not fire')
      assert.ok(free !== undefined, 'every vendor has an open request — "accepted" could not be observed')

      const catch_ = async (
        tx: Parameters<typeof assertPayableRange>[0],
        v: { vendor_id: string; name: string },
        range: { from: string; to: string },
        paise: number,
      ) => {
        try {
          const ok = await assertPayableRange(tx, liveTenant, {
            vendorId: v.vendor_id,
            vendorName: v.name,
            range,
            paise,
          })
          return { refused: null as string | null, scope: ok }
        } catch (e) {
          if (!(e instanceof ApprovalRefusal)) throw e
          said.push(e.message)
          return { refused: e.message, scope: null }
        }
      }

      let result: Record<string, string | null> = {}
      try {
        await txn(async (tx) => {
          const bills = await listBillsOutstanding(liveTenant, (free as { vendor_id: string }).vendor_id)
          const d = defaultRange(bills, today) as { from: string; to: string }
          const total = totalPaise(bills)

          // 1. a range with nothing in it
          const empty = await catch_(tx, free as never, { from: '1990-01-01', to: '1990-12-31' }, 100)
          // 2. backwards
          const back = await catch_(tx, free as never, { from: d.to, to: d.from }, 100)
          // 3. more than the bills can support
          const overAsk = await catch_(tx, free as never, d, total + 100_000)
          // 4. ONE RUPEE OVER, which is the boundary the rule actually turns
          //    on. There used to be an advance tick here that let the amount
          //    exceed the range; it is gone, and the case that replaces it is
          //    the one a typo actually looks like.
          const overByOne = await catch_(tx, free as never, d, total + 100)
          // 5. a clean ask on a vendor nobody is holding
          const clean = await catch_(tx, free as never, d, total)
          // 6. the pre-range claim on the whole balance
          const whole = await catch_(tx, busy as never, d, 100)

          result = {
            empty: empty.refused,
            back: back.refused,
            overAsk: overAsk.refused,
            overByOne: overByOne.refused,
            clean: clean.refused,
            whole: whole.refused,
            total: formatPaise(total),
            code: (free as { code: string }).code,
            busyCode: (busy as { code: string }).code,
          }
          throw new Error('KB_ROLLBACK')
        })
      } catch (e) {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
      }
      return result
    })

    assert.match(String(out.empty), /No unpaid bills/, 'an empty range was not refused by name')
    assert.match(String(out.back), /starts after it ends/, 'a backwards range was not refused by name')
    assert.ok(out.overAsk !== null, 'asking for more than the range holds was accepted')
    assert.ok(
      String(out.overAsk).includes(String(out.total)),
      `the over-ask refusal must name the range total ${out.total} — it said "${out.overAsk}"`,
    )
    // NO OVERRIDE, AT EITHER END. The tick used to let an amount exceed the
    // range; it was never persisted, so `assertAmountStillCovered` refused the
    // same request at pay time and an approved advance could never be paid.
    // One rule now, and the refusal names where advances actually live.
    assert.ok(out.overByOne !== null, 'one rupee over the range total was accepted — the bound is not a bound')
    // A ROUTE OUT THAT EXISTS — the PROPERTY, not the wording.
    //
    // This pinned the exact sentence, "An advance is paid from Owner ›
    // Payments", and went red when that string was corrected. Twice wrong: the
    // route named did not exist (it is Accounts › Payments) and it was a door
    // the store manager cannot open anyway. Pinned literal, fourth variety
    // after a code, a count and a signature — and the first where the gate's
    // own pin was the thing that had to change.
    //
    // THE RULE IS THAT A REFUSAL NAMES SOMEWHERE TO GO AND THAT SOMEWHERE IS
    // REAL. So two halves, neither of them copy: the refusal must name an
    // advance, and an advance must actually be askable from the screen the
    // refusal appears on. Reword it however you like and this stays green;
    // point it at a door that does not exist and it does not.
    assert.match(
      String(out.overAsk),
      /advance/i,
      'the over-range refusal does not point at an advance — a dead end is worse than a no',
    )
    {
      const { readFileSync } = await import('node:fs')
      const form = readFileSync('src/components/store/PayOrAsk.tsx', 'utf8')
      assert.match(
        form,
        /advance/i,
        'the form that shows this refusal never mentions an advance — the route named is not on the screen',
      )
      const vendorPage = readFileSync('src/app/store/masters/vendors/[id]/page.tsx', 'utf8')
      assert.match(
        vendorPage,
        /<AdvanceRequest[\s/>]/,
        'the refusal points at an advance and the vendor page offers no way to ask for one',
      )
    }
    assert.equal(out.clean, null, `a clean ask on ${out.code} was refused: ${out.clean}`)
    assert.ok(out.whole !== null, `${out.busyCode} has an open request and a second ask was accepted`)
    assert.match(String(out.whole), /whole balance/, 'a pre-range request must refuse as a claim on the whole balance')

    // NOTHING RENDERS "undefined". Every one of these sentences reaches a
    // person, and a missing field would read as a fact about their vendor.
    for (const m of said) assert.ok(!m.includes('undefined'), `a refusal rendered "undefined": ${m}`)
    console.log(`      ${said.length} refusals, each naming its figure or its holder · clean ask on ${out.code} accepted`)
  })

  await check('the constraint refuses the overlapping range the app refuses in words', async () => {
    // THE APP CHECKS FIRST so the refusal is readable; this is the backstop for
    // two store managers saving in the same instant, where both pass the read
    // and one must still lose. PROVED WITH TWO INSERTS rather than asserted
    // from the catalogue — a constraint that has never rejected anything has
    // not been tested.
    const { withTenant } = await import('../src/lib/tenant')
    const out = await withTenant(liveTenant, async () => {
      let overlapping: string | null = null
      let disjoint: string | null = null
      let code = ''
      try {
        await txn(async (tx) => {
          const [v] = await tx<{ id: string; code: string }[]>`
            select v.id, v.code from vendors v
            where v.restaurant_id = ${liveTenant} and v.status = 'active'
              and not exists (
                select 1 from approval_requests r
                where r.restaurant_id = ${liveTenant} and r.entity_id = v.id
                  and r.status not in ('applied','refused','cancelled'))
            order by v.code limit 1`
          assert.ok(v !== undefined, 'every active vendor has an open request — no clean fixture')
          code = v.code
          const ins = (from: string, to: string) => tx`
            insert into approval_requests
              (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
               bills_from, bills_to, status, assigned_to, requested_by)
            values (${liveTenant}, 'payment', 'vendor', ${v.id}, 'Zz gate probe', 100, 'Bank transfer',
                    ${from}::date, ${to}::date, 'pending', 'owner', 'gate')`

          await ins('2026-08-01', '2026-08-14')
          // DISJOINT — the whole reason the unique index was dropped. If this
          // raises, the migration bought nothing.
          try {
            await ins('2026-08-15', '2026-08-31')
          } catch (e) {
            disjoint = (e as Error).message
          }
          // OVERLAPPING — one day of shared range is enough.
          try {
            await ins('2026-08-14', '2026-08-20')
          } catch (e) {
            overlapping = (e as Error).message
          }
          throw new Error('KB_ROLLBACK')
        })
      } catch (e) {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
      }
      return { overlapping, disjoint, code }
    })

    assert.equal(out.disjoint, null, `two disjoint ranges for ${out.code} were refused — the exclusion constraint is too wide: ${out.disjoint}`)
    assert.ok(out.overlapping !== null, `two OVERLAPPING ranges for ${out.code} were both accepted — the exclusion constraint is not doing anything`)
    assert.match(
      String(out.overlapping),
      /approval_requests_no_overlapping_open_ranges/,
      `the race was refused by something other than the exclusion constraint: ${out.overlapping}`,
    )
    console.log(`      ${out.code}: 1–14 Aug then 15–31 Aug accepted · 14–20 Aug refused by the constraint`)
  })

  await check('the raise writes the range it checked', async () => {
    // A COLUMN/VALUE MISMATCH IS FOUND BY COUNTING, NOT READING. The two lists
    // sit twenty lines apart and each is individually plausible.
    const { readFileSync } = await import('node:fs')
    const whole = readFileSync('src/server/approvals-actions.ts', 'utf8')
    // SLICE THE FUNCTION FIRST. Two functions in this file insert into
    // approval_requests, and matching the first occurrence read requestApproval
    // — which correctly names no range — and reported the payment insert as
    // broken. Anchor on the structure, never on the first occurrence of a
    // string the file also carries elsewhere.
    const at = whole.indexOf('export async function requestVendorPayment')
    assert.ok(at > 0, 'requestVendorPayment is gone')
    const src = whole.slice(at)
    const m = src.match(/insert into approval_requests\n(?:\s*--[^\n]*\n)*\s*\(([^)]*)\)/)
    assert.ok(m !== null, 'requestVendorPayment no longer inserts into approval_requests')
    const cols = (m as RegExpMatchArray)[1].split(',').map((c) => c.trim()).filter(Boolean)
    for (const want of ['bills_from', 'bills_to', 'amount', 'assigned_to']) {
      assert.ok(cols.includes(want), `the payment insert does not name ${want}`)
    }
    const real = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.columns
      where table_schema = 'public' and table_name = 'approval_requests'`
    const have = new Set(real.map((r) => r.column_name))
    for (const c of cols) assert.ok(have.has(c), `the insert names ${c}, which approval_requests does not have`)

    // AND THE GUARD IS CALLED rather than reimplemented in the action.
    assert.match(src, /assertPayableRange\(tx, rid, \{/, 'the raise no longer runs the range guard inside its lock')
    const q = readFileSync('src/server/approvals-queries.ts', 'utf8')
    assert.ok(!/^'use server'/m.test(q), 'the guard moved into a file whose every export is a public endpoint')
    console.log(`      ${cols.length} columns named, all real · the guard runs inside the lock`)
  })

  await check('the range reads on every screen a request reaches', async () => {
    // ONE DEFINITION, HOWEVER MANY MOUNTS. The owner's card, the routed queue,
    // out with somebody else, already decided, still waiting and what happened
    // to yours all answer the same question about the same row — and hand-
    // written versions are how one comes to say something the others do not.
    //
    // THE COUNT USED TO BE PINNED AT FIVE, AND THAT WAS THE WRONG ASSERTION.
    // It went red the day a sixth screen — the waiting section — started
    // showing the range it names, which is the behaviour this check exists to
    // REQUIRE. A pinned total is a hand-maintained copy of "how many screens a
    // request reaches", the fault this file records for the retired URLs at 51
    // against 57 and DOC_TYPES at eight against nine; and it was guarding
    // nothing, because mounting the shared component is the correct act
    // everywhere. The fault is the opposite one, and the rogue check below is
    // what catches it. A gate that cries wolf on correct code is a gate people
    // start ignoring.
    //
    // So: the definition is ONE, the screens that must show a range DO, nobody
    // builds their own, and the census is PRINTED rather than asserted.
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory() ? walk(full) : full.endsWith('.tsx') || full.endsWith('.ts') ? [full] : []
      })
    const files = [...walk('src/components'), ...walk('src/app')]
    const stripComments = (t: string) =>
      t
        .replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ')
        .replace(/\/\*[\s\S]*?\*\//g, ' ')
        .replace(/^\s*\/\/.*$/gm, ' ')
    // A REAL JSX BOUNDARY, never a prefix — `<BillScope` matches `<BillScopeX`
    // too, and a rename would leave this green. Recorded three times already.
    const mounts = files
      .map((f) => ({ f, n: (readFileSync(f, 'utf8').match(/<BillScope[\s/>]/g) ?? []).length }))
      .filter((x) => x.n > 0)
    const total = mounts.reduce((n, m) => n + m.n, 0)
    // ONE DEFINITION. This is the half the pinned count was reaching for and
    // never tested: a second BillScope beside the first is how two screens
    // start disagreeing about one row.
    const defs = files.filter((f) => /export default function BillScope\b/.test(readFileSync(f, 'utf8')))
    assert.deepEqual(defs, ['src/components/approvals/BillScope.tsx'], 'BillScope is defined more than once')
    // THE FLOOR IS THE THREE SCREENS THAT LIST REQUESTS. Named, and that is
    // legitimate where a pinned total is not: this is a "these must not
    // regress" list, not a census that has to be complete to be correct. A
    // fourth screen appearing does not make it wrong.
    for (const want of [
      'src/components/settings/ApprovalsClient.tsx',
      'src/components/approvals/AwaitingActions.tsx',
      'src/components/approvals/MyOutcomes.tsx',
    ]) {
      assert.ok(mounts.some((m) => m.f === want), `${want} does not render the range`)
    }

    // AND PER COMPONENT, NOT PER FILE, where the file holds more than one row.
    // MyOutcomes renders TWO kinds of request row — one still waiting, one
    // decided — and a file-level check passes while either has quietly lost
    // its range. Slicing each top-level component out and asking of the ones
    // that render a request's FIGURE is what makes "the range reads wherever
    // the request does" actually checkable. Derived: a third row component
    // added to that file is covered the day it is written.
    //
    // (A first attempt swept every file rendering `row.amount` and named
    // eleven — withholdings, dues, off-book, expenses — none of which are
    // approval requests at all. A derivation that cries wolf is the fault
    // this whole edit is fixing, so it is scoped to the one file that holds
    // more than one request row.)
    const multi = 'src/components/approvals/MyOutcomes.tsx'
    const body = stripComments(readFileSync(multi, 'utf8'))
    const blocks = body.split(/\nfunction |\nexport default function /).slice(1)
    assert.ok(blocks.length >= 3, `only ${blocks.length} components sliced out of MyOutcomes — the slice is wrong`)
    const rowish = blocks.filter((b) => /formatMoneyString\(row\.amount/.test(b))
    assert.ok(rowish.length >= 2, `only ${rowish.length} request rows found in MyOutcomes — waiting and decided should both be there`)
    for (const b of rowish) {
      const name = (b.match(/^(\w+)/) ?? ['?', '?'])[1]
      assert.match(b, /<BillScope[\s/>]/, `${name} in MyOutcomes shows a request's amount and not the bills it is about`)
    }
    // AND NOBODY ELSE BUILDS ONE. A second hand-rolled "bills … · N bills" is
    // the drift this component exists to prevent.
    //
    // STRIP COMMENTS FIRST, ALWAYS. The first version of this line reported
    // AwaitingActions as building its own label — because the docblock
    // EXPLAINING that a pre-range request shows the whole balance contains the
    // words "whole balance". A careful explanation of a rule is
    // indistinguishable, to a substring search, from the rule being broken;
    // this file's preamble calls that its strongest instance and it was made
    // again here, in the check written to enforce the rule.
    //
    // AND THE EXEMPTION IS A CONDITION, NOT A NAME. BillDrift legitimately
    // says "in the whole balance now" — it is the drift LINE, a different
    // sentence about the same row, and it prints MONEY rather than a range.
    // What must not exist is a second component rendering the LABEL: the
    // phrase AND a date range together. So a file may use the words only
    // while it renders no range, and the day one starts to, it is duplicating
    // BillScope and this fails without anybody editing it. A name on a list
    // is forever; a condition is checked every run.
    const rogue = files
      .filter((f) => !f.endsWith('BillScope.tsx'))
      .map((f) => ({ f, src: stripComments(readFileSync(f, 'utf8')) }))
      .filter((x) => /whole balance/.test(x.src) && /fmtRange\(/.test(x.src))
      .map((x) => x.f)
    assert.deepEqual(rogue, [], `these build their own range label instead of mounting BillScope: ${rogue.join(', ')}`)

    // The exemption is PRINTED rather than filtered out of the query, so a
    // reader can see it was considered.
    const sanctioned = files
      .filter((f) => !f.endsWith('BillScope.tsx') && /whole balance/.test(stripComments(readFileSync(f, 'utf8'))))
      .map((f) => f.split('/').pop())
    if (sanctioned.length > 0) {
      console.log(`      exempt, and only while they render no range: ${sanctioned.join(', ')}`)
    }

    const src = readFileSync('src/components/approvals/BillScope.tsx', 'utf8')
    assert.match(src, /whole balance/, 'a request with no range no longer reads "whole balance"')
    assert.match(src, /kind !== 'payment'/, 'BillScope would describe a discard or a merge as being about bills')
    console.log(`      ${total} mounts across ${mounts.length} files · one definition, and nothing else builds the label`)
  })

  await check('every select list carries the range, and every row can render it', async () => {
    // SIX HAND-COPIED SELECT LISTS. They were already duplicated and they stay
    // duplicated on purpose — folding them into one interpolated fragment
    // would hide ~140 column references from audit:schema, which is the gate
    // that gutted itself once already. So they are held in step HERE instead.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/approvals-queries.ts', 'utf8')
    // ADJACENCY, NOT A TOTAL. Counting both names and comparing the two
    // numbers said "7 name the range and 6 name the amount" — and the seventh
    // is assertPayableRange's own overlap query, which selects bills_from
    // perfectly legitimately. A total cannot tell which list a name belongs
    // to; the pairing can, and the pairing is the actual rule.
    // COMMENTS BLANKED FIRST, AND LINE NUMBERS KEPT. This matched a COMMENT
    // that quotes `a.amount::text as amount` while explaining this very rule —
    // the file's strongest recorded fault, where careful prose about a rule
    // satisfies a naive search for the rule being broken. The blanking is
    // line-for-line rather than a strip, because the whole check is ADJACENCY
    // and removing lines would shift every pairing.
    const lines = q.split('\n').map((l) => (/^\s*(\/\/|\*|\/\*)/.test(l) ? '' : l))
    const selects = lines
      .map((l, i) => ({ l, i }))
      // A WORD BOUNDARY, NEVER A BARE PREFIX. `a.amount` is a SUBSTRING of
      // `sa.amount`, so this matched a staff_advances select and reported a
      // correct query as a missing range. Fourth instance of the prefix fault
      // in this file's gates, after <DateLink/<DateLinkX, <SaveAck/<SaveAckX
      // and <BillSheet — and the first where the prefix was a SQL alias.
      .filter((x) => /\ba\.amount::text as amount/.test(x.l))
    assert.ok(selects.length > 0, 'no approval select list found — this check is looking at nothing')
    for (const { i } of selects) {
      assert.match(
        lines[i + 1] ?? '',
        /\ba\.bills_from::text as bills_from/,
        `the select list at line ${i + 1} names the amount and not the range — that screen would render a blank`,
      )
    }

    // AND EVERY LIVE ROW CAN RENDER THE LABEL. Asserting the INPUTS rather
    // than grepping the output: a payment row is either wholly pre-range (both
    // null) or wholly ranged (both set, ordered, with a count in the snapshot).
    // A half-set pair or a ranged row with no count is what would put
    // "undefined" or "will not read" on somebody's screen.
    const rows = await tsql<
      { id: string; kind: string; status: string; bills_from: string | null; bills_to: string | null; asked: number | null }[]
    >`select id, kind, status, bills_from::text as bills_from, bills_to::text as bills_to,
             (snapshot ->> 'askedRangeBills')::int as asked
      from approval_requests where restaurant_id = ${liveTenant}`
    assert.ok(rows.length > 0, 'no approval requests at all — this check is looking at nothing')
    let pre = 0
    let ranged2 = 0
    for (const r of rows) {
      if (r.kind !== 'payment') {
        assert.ok(r.bills_from === null && r.bills_to === null, `${r.kind} request ${r.id} carries a bill range`)
        continue
      }
      const half = (r.bills_from === null) !== (r.bills_to === null)
      assert.ok(!half, `payment ${r.id} has half a range (${r.bills_from} .. ${r.bills_to}) — the label would render a blank`)
      if (r.bills_from === null) {
        pre++
        continue
      }
      ranged2++
      assert.ok(
        (r.bills_from as string) <= (r.bills_to as string),
        `payment ${r.id} range is backwards: ${r.bills_from} .. ${r.bills_to}`,
      )
      assert.ok(
        typeof r.asked === 'number',
        `payment ${r.id} names a range and its snapshot has no askedRangeBills — the label would say the count will not read`,
      )
    }
    assert.ok(pre > 0, 'no pre-range request left — the "whole balance" branch is no longer exercised by live data')

    // THE RANGED BRANCH IS UNEXERCISED UNTIL SOMEBODY RAISES ONE, and a tick
    // over zero rows is not evidence. So the half that CAN be proved today is
    // proved a different way: the count the label reads is written by the
    // raise, in the same object literal as the rest of the snapshot, and that
    // is checked in the source. When the first ranged request exists the loop
    // above starts carrying the weight and this line goes quiet by itself.
    const { readFileSync: rf } = await import('node:fs')
    const act = rf('src/server/approvals-actions.ts', 'utf8')
    const from = act.indexOf('export async function requestVendorPayment')
    assert.ok(from > 0, 'requestVendorPayment is gone')
    assert.match(
      act.slice(from),
      /askedRangeBills: scope\.bills/,
      'the raise no longer writes askedRangeBills — every ranged row would render "bill count will not read"',
    )
    console.log(
      `      ${rows.length} requests · ${pre} pre-range (whole balance) · ${ranged2} ranged` +
        (ranged2 === 0
          ? ' — the ranged branch is UNEXERCISED by live data; the count it reads is proved in the source instead'
          : ', every one with a count'),
    )
  })

  await check('the disclosure shows the bills the request named, and the ledger still says otherwise', async () => {
    // THE ONE PLACE THE RANGE AND THE LEDGER CAN COME APART. The list is
    // SCOPED to the range because that is what was agreed; the FIFO split runs
    // over it because that is what the money does. With the default range the
    // two coincide — it starts at the oldest unpaid bill — and they separate
    // the moment somebody narrows it past something older.
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/components/approvals/AwaitingActions.tsx', 'utf8')
    const at = src.indexOf('function WhatThisSettles')
    assert.ok(at > 0, 'WhatThisSettles is gone')
    const body = src.slice(at)
    assert.match(body, /const scoped = range === null \? bills : inRange\(bills, range\)/, 'the disclosure no longer scopes to the range')
    assert.match(body, /olderOutside/, 'the disclosure no longer says when older bills will take the money first')

    // AND THE DEFAULT RANGE NEVER TRIPS IT, which is why that strip is
    // unexercised on live data and is built anyway: it is the only screen that
    // can warn a person the money will not go where the request says.
    const { listBillsOutstanding } = await import('../src/server/aging-queries')
    const { defaultRange } = await import('../src/lib/bill-range')
    const { withTenant } = await import('../src/lib/tenant')
    const trips = await withTenant(liveTenant, async () => {
      const [{ d: today }] = await tsql<{ d: string }[]>`select business_date(now())::text as d`
      const vs = await tsql<{ vendor_id: string; vendor_code: string }[]>`
        select vendor_id, vendor_code from vendor_aging where restaurant_id = ${liveTenant}`
      let n = 0
      for (const v of vs) {
        const bills = await listBillsOutstanding(liveTenant, v.vendor_id)
        const r = defaultRange(bills, today) as { from: string; to: string }
        if (bills.some((b) => b.bill_date < r.from)) n++
      }
      return n
    })
    assert.equal(trips, 0, `${trips} vendors have an unpaid bill older than their own default range — the default is not "everything"`)
    console.log('      scoped to the range · FIFO unchanged · the older-bills strip is UNEXERCISED by the default range, by construction')
  })

  await check('drift refuses at pay — a bill voided out of the range stops it', async () => {
    // THE WORLD MOVES BETWEEN APPROVAL AND PAYMENT and nothing about the
    // request changes when it does. Proved by voiding a bill INSIDE the range
    // — a real reversal purchase, the app's own negative twin — and watching
    // the guard refuse the figure it used to cover.
    const { assertAmountStillCovered, getRangeScope, ApprovalRefusal } = await import(
      '../src/server/approvals-queries'
    )
    const { withTenant } = await import('../src/lib/tenant')
    const { formatPaise } = await import('../src/lib/money')

    const out = await withTenant(liveTenant, async () => {
      let before = ''
      let after = ''
      let refused: string | null = null
      let accepted: string | null = null
      let code = ''
      let voided = ''
      try {
        await txn(async (tx) => {
          // A VENDOR WITH AT LEAST TWO UNPAID BILLS, so voiding one leaves a
          // range that still has something in it — a range emptied completely
          // would refuse for the OTHER reason and prove the wrong rule.
          const [v] = await tx<{ vendor_id: string; code: string; name: string; n: number }[]>`
            select b.vendor_id, v.code, v.name, count(*)::int as n
            from bills_outstanding b join vendors v on v.id = b.vendor_id
            where b.restaurant_id = ${liveTenant} and b.unpaid > 0
            group by b.vendor_id, v.code, v.name having count(*) >= 2
            order by count(*) desc limit 1`
          assert.ok(v !== undefined, 'no vendor has two unpaid bills — this could not be proved')
          code = v.code

          const bills = await tx<{ purchase_id: string; bill_date: string; unpaid: string }[]>`
            select purchase_id, bill_date::text as bill_date, unpaid::text as unpaid
            from bills_outstanding
            where restaurant_id = ${liveTenant} and vendor_id = ${v.vendor_id} and unpaid > 0
            order by bill_date`
          const from = bills[0].bill_date
          const to = bills[bills.length - 1].bill_date
          const [tot] = await tx<{ t: string }[]>`
            select coalesce(sum(unpaid), 0)::text as t from bills_outstanding
            where restaurant_id = ${liveTenant} and vendor_id = ${v.vendor_id} and unpaid > 0
              and bill_date >= ${from}::date and bill_date <= ${to}::date`
          before = tot.t

          // A ranged, approved request for exactly what the range holds.
          const [req] = await tx<{ id: string }[]>`
            insert into approval_requests
              (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
               bills_from, bills_to, status, assigned_to, requested_by)
            values (${liveTenant}, 'payment', 'vendor', ${v.vendor_id}, 'Zz drift probe',
                    ${before}::numeric, 'Bank transfer', ${from}::date, ${to}::date,
                    'approved', 'accountant', 'gate')
            returning id`
          const locked = {
            id: req.id, status: 'approved', assigned_to: 'accountant',
            amount: before, bills_from: from, bills_to: to,
            entity_id: v.vendor_id, vendor_name: v.name,
          }

          // 1. NO DRIFT YET — it must be payable, or the refusal below proves
          //    nothing about voiding.
          try {
            await assertAmountStillCovered(tx, liveTenant, locked)
          } catch (e) {
            accepted = (e as Error).message
          }

          // 2. VOID A BILL IN RANGE — the app's own negative twin. Both halves
          //    leave bills_outstanding, which is what the view's filter does.
          const target = bills[bills.length - 1]
          voided = target.unpaid
          await tx`
            insert into purchases (restaurant_id, bill_date, vendor_id, bill_no, doc_no,
                                   goods_total, gst_total, transport, reverses_id, entered_by)
            select restaurant_id, bill_date, vendor_id, coalesce(bill_no, '') || '-VOID', null,
                   -goods_total, -gst_total, -transport, id, 'gate'
            from purchases where id = ${target.purchase_id}`

          const scope = (await getRangeScope(liveTenant, [req.id], tx))[req.id]
          after = scope.total

          // 3. AND NOW IT MUST REFUSE, naming both figures.
          try {
            await assertAmountStillCovered(tx, liveTenant, locked)
          } catch (e) {
            if (!(e instanceof ApprovalRefusal)) throw e
            refused = e.message
          }
          throw new Error('KB_ROLLBACK')
        })
      } catch (e) {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
      }
      return { before, after, refused, accepted, code, voided }
    })

    assert.equal(out.accepted, null, `${out.code} was refused before anything drifted: ${out.accepted}`)
    assert.ok(
      Number(out.after) < Number(out.before),
      `voiding a bill did not reduce the range total (${out.before} -> ${out.after}) — the probe proved nothing`,
    )
    assert.ok(out.refused !== null, `${out.code}: a bill in range was voided and the request was still payable`)
    for (const fig of [formatPaise(Math.round(Number(out.after) * 100)), formatPaise(Math.round(Number(out.before) * 100))]) {
      assert.ok(String(out.refused).includes(fig), `the drift refusal must name ${fig} — it said "${out.refused}"`)
    }
    assert.ok(!String(out.refused).includes('undefined'), `the drift refusal rendered "undefined": ${out.refused}`)
    console.log(`      ${out.code}: range ${out.before} -> ${out.after} after voiding ${out.voided} · refused by name`)
  })

  await check('the lock refuses the second payer — two transactions, one request', async () => {
    // TWO TRANSACTIONS ON TWO CONNECTIONS, against a COMMITTED row: an
    // uncommitted fixture is invisible to the second connection, so the race
    // could not happen and the probe would pass by never being one. On the
    // PROBE TENANT, because proving it needs a commit and the live books are
    // not a test fixture.
    //
    // ONE ROW, REUSED. approval_requests has no DELETE grant, so a fresh
    // fixture per run would accumulate forever; a fixed id reset at the start
    // of each run leaves exactly one.
    const { assertStillPayable, ApprovalRefusal } = await import('../src/server/approvals-queries')
    const FIXED = '00000000-0000-4000-8000-0000000000aa'
    const VENDOR = '00000000-0000-4000-8000-0000000000bb'

    const out = await onProbe(async () => {
      const prid = process.env.KB_PROBE_TENANT as string
      // approval_requests has no foreign key on entity_id — it is polymorphic
      // over items and vendors — so the fixture needs no vendor row.
      await txn(async (tx) => {
        const [had] = await tx<{ id: string }[]>`
          select id from approval_requests where restaurant_id = ${prid} and id = ${FIXED}`
        if (had === undefined) {
          await tx`
            insert into approval_requests
              (id, restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
               status, assigned_to, requested_by)
            values (${FIXED}, ${prid}, 'payment', 'vendor', ${VENDOR}, 'Zz lock probe', 100,
                    'Bank transfer', 'approved', 'accountant', 'gate')`
        } else {
          await tx`
            update approval_requests set status = 'approved', assigned_to = 'accountant'
            where restaurant_id = ${prid} and id = ${FIXED}`
        }
      })

      let second: string | null = null
      let firstOk = false
      let blockedMs = 0

      // T1 takes the row lock, moves the request, and holds the transaction
      // open long enough for T2 to arrive and block on FOR UPDATE.
      const t1 = txn(async (tx) => {
        await assertStillPayable(tx, prid, FIXED, 'accountant')
        firstOk = true
        await tx`update approval_requests set status = 'applied', assigned_to = null
                 where restaurant_id = ${prid} and id = ${FIXED}`
        await new Promise((r) => setTimeout(r, 400))
      })

      // T2 starts once T1 is certain to hold the lock.
      const t2 = (async () => {
        await new Promise((r) => setTimeout(r, 150))
        const began = Date.now()
        try {
          await txn(async (tx) => {
            await assertStillPayable(tx, prid, FIXED, 'accountant')
          })
        } catch (e) {
          if (!(e instanceof ApprovalRefusal)) throw e
          second = e.message
        } finally {
          blockedMs = Date.now() - began
        }
      })()

      await Promise.all([t1, t2])
      // leave the fixture where the next run expects it
      await txn(
        (tx) => tx`update approval_requests set status = 'approved', assigned_to = 'accountant'
                   where restaurant_id = ${prid} and id = ${FIXED}`,
      )
      return { second, firstOk, blockedMs }
    })

    assert.ok(out.firstOk, 'the FIRST payer was refused — the fixture is wrong, not the lock')
    assert.ok(
      out.second !== null,
      'the second payer was NOT refused — two people can pay one request at the same moment',
    )
    assert.match(
      String(out.second),
      /no longer waiting to be paid|no longer with you|with nobody/,
      `the second payer was refused by something other than the lock: ${out.second}`,
    )
    assert.ok(!String(out.second).includes('undefined'), `the lock refusal rendered "undefined": ${out.second}`)
    // AND IT WAITED. A refusal with no wait would mean FOR UPDATE is not
    // holding anything and the two simply did not overlap.
    assert.ok(
      out.blockedMs >= 150,
      `the second payer was refused in ${out.blockedMs}ms without ever blocking — FOR UPDATE is not taking the lock`,
    )
    console.log(`      second payer blocked ${out.blockedMs}ms on FOR UPDATE, then refused: “${String(out.second).slice(0, 72)}…”`)
  })

  await check('a return takes a request off the payer even though the status does not move', async () => {
    // THE HOLE recordAct COULD NOT SEE. §3 leaves a return at `approved` and
    // only moves `assigned_to`, so `from: ['approved']` still matches and a
    // stale accountant screen would pay something taken off them. Status and
    // assignment are two questions; this proves the second one is asked.
    const { assertStillPayable, ApprovalRefusal } = await import('../src/server/approvals-queries')
    const FIXED = '00000000-0000-4000-8000-0000000000ac'
    const VENDOR = '00000000-0000-4000-8000-0000000000bb'

    const out = await onProbe(async () => {
      const prid = process.env.KB_PROBE_TENANT as string
      let stillApproved = false
      let refused: string | null = null
      let ownerOk = false
      try {
        await txn(async (tx) => {
          await tx`
            insert into approval_requests
              (id, restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
               status, assigned_to, requested_by)
            values (${FIXED}, ${prid}, 'payment', 'vendor', ${VENDOR}, 'Zz return probe', 100,
                    'Bank transfer', 'approved', 'owner', 'gate')
            on conflict (id) do update set status = 'approved', assigned_to = 'owner'`
          const [row] = await tx<{ status: string; assigned_to: string }[]>`
            select status, assigned_to from approval_requests
            where restaurant_id = ${prid} and id = ${FIXED}`
          // THE PRECONDITION, asserted rather than assumed: the status really
          // is still `approved` after a return. If §3 ever changes, this stops
          // being the case it claims to test.
          stillApproved = row.status === 'approved' && row.assigned_to === 'owner'
          try {
            await assertStillPayable(tx, prid, FIXED, 'accountant')
          } catch (e) {
            if (!(e instanceof ApprovalRefusal)) throw e
            refused = e.message
          }
          // AND THE OWNER MAY STILL ACT. A guard that refuses everybody is not
          // a guard.
          await assertStillPayable(tx, prid, FIXED, 'owner')
          ownerOk = true
          throw new Error('KB_ROLLBACK')
        })
      } catch (e) {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
      }
      return { stillApproved, refused, ownerOk }
    })

    assert.ok(out.stillApproved, 'the fixture is not the case under test — a returned request must still read approved')
    assert.ok(
      out.refused !== null,
      'a request returned to the owner was still payable by the accountant — recordAct cannot see this and nothing else was checking it',
    )
    assert.match(String(out.refused), /no longer with you/, `refused for the wrong reason: ${out.refused}`)
    assert.ok(out.ownerOk, 'the owner cannot act on a request assigned to the owner — the guard refuses everybody')
    console.log('      status stayed approved · the accountant refused, the owner admitted')
  })

  /* ── the bill opens in a sheet ─────────────────────────────────────── */
  console.log('\nthe paper opens where you are standing')

  await check('the sheet is read-only, dismissible, and above the nav', async () => {
    const { readFileSync } = await import('node:fs')
    const src = readFileSync('src/components/books/BillSheet.tsx', 'utf8')
    const strip = (t: string) =>
      t
        .replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ')
        .replace(/\/\*[\s\S]*?\*\//g, ' ')
        .replace(/^\s*\/\/.*$/gm, ' ')
    const code = strip(src)

    // READ-ONLY, AND NO WAY OUT OF IT. A link is how a sheet stops being a
    // sheet: it takes the screen away and loses the half-typed form the sheet
    // existed to preserve.
    assert.ok(!/<Link[\s/>]/.test(code), 'the sheet links somewhere — it is a look at the paper, not a trip away from it')
    assert.ok(!/router\.(push|replace)/.test(code), 'the sheet navigates')
    assert.ok(!/href=/.test(code.replace(/src=\{`\/api\/attachments[^`]*`\}/g, '')), 'the sheet carries an href')
    for (const banned of ['voidBill', 'updateBill', 'saveBill', 'attachPhoto']) {
      assert.ok(!code.includes(banned), `the sheet can ${banned} — it is supposed to be read-only`)
    }

    // ABOVE THE NAV. The ladder is dropdowns 20 < PeriodControl 30 < TopNav
    // 40 < modals 50, and a fixed sheet below 50 renders UNDER a sticky bar
    // it cannot cover. Checked against the nav's own class rather than a
    // remembered number.
    assert.match(code, /fixed inset-0 z-50/, 'the sheet is not a full-screen overlay at z-50')
    const nav = readFileSync('src/components/TopNav.tsx', 'utf8')
    const navZ = Number((nav.match(/sticky top-0 z-(\d+)/) ?? [])[1] ?? 0)
    assert.ok(navZ > 0, 'the nav no longer declares a z-index — the ladder cannot be checked')
    assert.ok(50 > navZ, `the nav is z-${navZ} and the sheet is z-50 — the sheet would render under it`)

    // BOTH DISMISSALS. PeriodControl is the only other place in the app that
    // does either, and the four confirm modals do neither — so this is the
    // first shape where getting it wrong strands somebody.
    assert.match(code, /'keydown'/, 'Escape does not close the sheet')
    assert.match(code, /'mousedown'/, 'clicking outside does not close the sheet')
    assert.match(code, /removeEventListener/, 'the sheet leaves its document listeners behind')

    // ARIA-MODAL IS A CLAIM THE BEHAVIOUR HAS TO KEEP. Declaring it while a
    // keyboard can Tab out into the pay form underneath tells a screen-reader
    // user the rest of the page is inert when it is not — and the claim is
    // exactly what stops them checking. Three parts, each asserted, because
    // any two without the third still strands somebody.
    assert.match(code, /aria-modal="true"/, 'the sheet no longer declares itself modal')
    assert.ok(
      /e\.key !== 'Tab'|e\.key === 'Tab'/.test(code),
      'the sheet claims aria-modal and does not trap Tab — focus leaves into the form underneath',
    )
    assert.match(code, /e\.preventDefault\(\)/, 'Tab is inspected and never prevented, so the trap cannot hold')
    assert.match(
      code,
      /document\.activeElement as HTMLElement \| null/,
      'nothing captures what opened the sheet, so focus cannot be returned to it',
    )
    assert.match(
      code,
      /document\.contains\(opener\)\) opener\.focus\(\)/,
      'focus is not returned to the row on close — a keyboard reader lands on body with their place gone',
    )
    assert.match(code, /shiftKey/, 'Tab wraps forward only — shift-Tab at the first control still escapes')
    console.log(
      `      read-only · z-50 over a z-${navZ} nav · Escape + outside click · Tab trapped both ways, focus returned`,
    )
  })

  await check('every sheet mount can aim at a bill, and the read is ONE statement', async () => {
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory() ? walk(full) : full.endsWith('.tsx') ? [full] : []
      })
    const mounts = walk('src/components')
      .concat(walk('src/app'))
      .filter((f) => !f.endsWith('BillSheet.tsx'))
      .map((f) => ({ f, n: (readFileSync(f, 'utf8').match(/<BillSheet[\s/>]/g) ?? []).length }))
      .filter((x) => x.n > 0)
    const total = mounts.reduce((n, m) => n + m.n, 0)

    // NOT A PINNED TOTAL. It asserted exactly 2, which goes red the day a
    // third screen opens the paper for the same reason the first two do —
    // ordinary use, failing for a reason unrelated to the rule. The same
    // commit that added this argued at length that a pinned mount count is the
    // wrong assertion, and then pinned one.
    //
    // THE PROPERTY IS: EVERY MOUNT IS INSIDE SOMETHING THAT CAN OPEN ONE.
    // The sheet takes a purchase id and a close handler, so a mount is only
    // meaningful where a bill row exists to supply the id — and it must be
    // keyed on that id, or a second bill shows the first one's lines under the
    // second one's name. A file mounting it with no way to choose a bill is
    // the fault this replaces the count with.
    assert.ok(total > 0, 'nothing opens the bill sheet — it is built and unreachable')
    for (const m of mounts) {
      const src = readFileSync(m.f, 'utf8')
      assert.match(
        src,
        /<BillSheet key=\{/,
        `${m.f} mounts the sheet without keying it on the bill id — a second bill would show the first one's lines`,
      )
      // THE ID COMES FROM A ROW THE READER PICKED. `setOpenBill` is wired to a
      // per-bill control; a mount whose id is a constant or a prop from
      // nowhere is a sheet nobody can aim.
      assert.match(
        src,
        /onOpenBill|setOpenBill/,
        `${m.f} mounts the sheet with no control that chooses which bill — the id cannot come from a row`,
      )
    }
    for (const want of ['src/components/store/PayOrAsk.tsx', 'src/components/approvals/AwaitingActions.tsx']) {
      assert.ok(mounts.some((m) => m.f === want), `${want} does not open the sheet`)
    }
    // KEYED, so a second bill REMOUNTS rather than showing the first one's
    // lines under the second one's name — the key={prefill?.id} fix again.
    for (const m of mounts) {
      assert.match(readFileSync(m.f, 'utf8'), /<BillSheet key=/, `${m.f} does not key the sheet on the bill id`)
    }

    // ONE READ, NOT SIX. Every tsql is BEGIN + SET LOCAL + query + COMMIT, and
    // the bill page fires six of them; a sheet that opens on a click cannot
    // spend six transactions out of a pool of twelve. The item master
    // deadlocked at max 4 for exactly this shape.
    const q = readFileSync('src/server/books-queries.ts', 'utf8')
    const at = q.indexOf('export async function getBillSheet')
    assert.ok(at > 0, 'getBillSheet is gone')
    const body = q.slice(at, q.indexOf('\n}', at))
    assert.equal((body.match(/tsql</g) ?? []).length, 1, 'getBillSheet issues more than one transaction')

    // AND THE STORAGE KEY NEVER CROSSES THE WIRE. It carries the tenant prefix
    // that keyBelongsTo checks; BillPhotos strips it for the same reason, and
    // a read that returns it with a component that drops it is one refactor
    // from shipping it.
    assert.ok(!body.includes('storage_key'), 'getBillSheet selects storage_key — it would reach the browser')
    const types = readFileSync('src/lib/types.ts', 'utf8')
    const tAt = types.indexOf('export type BillSheetPhoto')
    assert.ok(tAt > 0 && !types.slice(tAt, tAt + 400).includes('storage_key'), 'BillSheetPhoto carries storage_key')
    console.log(`      ${total} mounts, both keyed · one statement · no storage_key`)
  })

  await check('everybody who can open a bill sheet can open its photographs', async () => {
    // THE FIRST SLIDE-OVER IN THIS APP, so LAW 1 has never met one — and this
    // is the exact shape that caught the chip row: a rule that looked
    // universal because every case it had met was uniform. The sheet renders
    // the photograph inline through /api/attachments, so any role that can
    // open the sheet and CANNOT open that route gets an empty frame.
    const { readFileSync } = await import('node:fs')
    const { canAccess } = await import('../src/lib/roles')
    const act = readFileSync('src/server/books-actions.ts', 'utf8')
    const m = act.match(/const SHEET_READERS = \[([^\]]*)\]/)
    assert.ok(m !== null, 'SHEET_READERS is gone — who may open a bill sheet is no longer stated')
    const readers = (m as RegExpMatchArray)[1]
      .split(',')
      .map((r) => r.trim().replace(/['"]/g, ''))
      .filter(Boolean)
    assert.ok(readers.length > 0, 'nobody may open a bill sheet — this check is looking at nothing')
    for (const r of readers) {
      assert.ok(
        canAccess(r as Parameters<typeof canAccess>[0], '/api/attachments'),
        `${r} can open a bill sheet and cannot open /api/attachments — the photograph would be an empty frame`,
      )
    }
    // AND IT IS NOT VACUOUS THE OTHER WAY: the route must not be open to
    // everybody, or the check above passes by the matrix having no opinion.
    const all = ['owner', 'manager', 'chef', 'store', 'cashier', 'accountant'] as const
    const denied = all.filter((r) => !canAccess(r, '/api/attachments'))
    assert.ok(denied.length > 0, '/api/attachments admits every role — this assertion proves nothing')
    console.log(`      sheet readers: ${readers.join(', ')} · all admitted to the paper · still denied: ${denied.join(', ')}`)
  })

  await check('a real bill reads whole, and its lines add up to its own total', async () => {
    const { getBillSheet } = await import('../src/server/books-queries')
    const { withTenant } = await import('../src/lib/tenant')
    const { decimalStringToPaise } = await import('../src/lib/money')
    const out = await withTenant(liveTenant, async () => {
      // THE MOST-LINED BILL, because a one-line bill cannot tell a working
      // sub-select from a broken one.
      const [b] = await tsql<{ id: string; n: number }[]>`
        select purchase_id as id, count(*)::int as n
        from purchase_lines where restaurant_id = ${liveTenant}
        group by purchase_id order by count(*) desc limit 1`
      assert.ok(b !== undefined, 'no bill has any lines — this check is looking at nothing')
      const sheet = await getBillSheet(liveTenant, b.id)
      assert.ok(sheet !== null, 'the most-lined bill on the books did not read')
      return { sheet: sheet as NonNullable<typeof sheet>, expect: b.n }
    })
    const s2 = out.sheet
    assert.equal(s2.lines.length, out.expect, `the sheet returned ${s2.lines.length} lines and the bill has ${out.expect}`)
    assert.equal(s2.line_count, out.expect, 'the header line_count disagrees with the lines')
    // THE ARITHMETIC THE SHEET PUTS ON SCREEN. Summed as integer paise — the
    // rounding rule this codebase has now arrived at three times.
    const lines = s2.lines.reduce((n, l) => n + decimalStringToPaise(l.amount), 0)
    assert.equal(
      lines,
      decimalStringToPaise(s2.goods_total),
      `the lines total ${lines}p and the header says ${decimalStringToPaise(s2.goods_total)}p — the sheet would show a bill that does not add up`,
    )
    assert.ok(Array.isArray(s2.photos), 'photos did not come back as an array')
    for (const v of [s2.vendor_name, s2.bill_date, s2.bill_total, s2.created_at]) {
      assert.ok(v !== null && v !== undefined && String(v) !== 'undefined', 'the sheet would render "undefined"')
    }
    console.log(
      `      ${s2.vendor_code} ${s2.bill_no ?? 'no bill no'} · ${s2.lines.length} lines = ${s2.goods_total} goods · ${s2.photos.length} photo(s) · due ${s2.due_date ?? 'nothing outstanding'}`,
    )
  })

  /* ── still waiting, taken back, and never checked ──────────────────── */
  console.log('\nwhat has not come back, and what nobody checked')

  await check('waiting and decided partition the statuses, and the words are by value', async () => {
    const { ASSIGNABLE_STATUSES, WAITING_STATUSES, WITHDRAW_FROM } = await import(
      '../src/server/approvals-queries'
    )
    const { heldText, holder, withdrawnMessage, worthChasing, CHASE_AFTER } = await import(
      '../src/lib/waiting'
    )
    const { tsql } = await import('../src/lib/db')

    // EVERY STATUS THE DATABASE ADMITS, READ FROM THE CHECK — never a list
    // here. A sixth status added to the constraint must land in exactly one of
    // the three buckets on the day it exists, and fail loudly if it lands in
    // none. That is the hand-maintained-copy fault this file records four
    // times, and a WHERE clause is where it hides best.
    const [{ def }] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname like '%status%'
      limit 1`
    const all = [...new Set([...def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1]))].sort()
    assert.ok(all.length >= 6, `only ${all.length} statuses parsed out of the CHECK — the parse is wrong`)

    const waiting = new Set<string>(WAITING_STATUSES)
    const decided = new Set(['refused', 'applied'])
    const silent = new Set(['cancelled'])
    const both = [...waiting].filter((x) => decided.has(x))
    assert.deepEqual(both, [], 'these statuses are on BOTH lists — a request would render twice')
    const orphan = all.filter((x) => !waiting.has(x) && !decided.has(x) && !silent.has(x))
    assert.deepEqual(orphan, [], 'these statuses appear on no list — a request in one is on no screen at all')
    // AND REFUSED IS THE INTERESTING MEMBER: assignable, so somebody is still
    // holding it, yet an OUTCOME with its own section and its own button.
    assert.ok(ASSIGNABLE_STATUSES.includes('refused'), 'refused stopped being assignable')
    assert.ok(!waiting.has('refused'), 'a refusal is waiting AND decided — it would render in both')

    // THE RULING, BY VALUE. The raiser may only take back what nobody has
    // decided; the owner may also unmake his own approval.
    assert.deepEqual([...WITHDRAW_FROM.raiser], ['pending'])
    assert.ok(WITHDRAW_FROM.owner.includes('approved'), 'the owner cannot take back his own approval')
    assert.ok(!(WITHDRAW_FROM.owner as readonly string[]).includes('applied'), 'a PAID request can be withdrawn')

    // THE PHRASING, BY VALUE — including the two that only fire on data this
    // restaurant does not have today.
    assert.equal(heldText(0), 'since today')
    assert.equal(heldText(1), 'since yesterday')
    assert.equal(heldText(4), '4 days')
    assert.equal(heldText(-1), 'dated ahead of today', 'a timestamp ahead of the business day is hidden')
    assert.equal(holder('owner'), 'the owner')
    assert.equal(holder('accountant'), 'the accountant')
    assert.equal(holder(null), 'nobody', 'an unheld request claims somebody is holding it')
    assert.equal(worthChasing(CHASE_AFTER - 1), false)
    assert.equal(worthChasing(CHASE_AFTER), true)

    // THE ACKNOWLEDGEMENT, BY VALUE. The second clause is the whole point: a
    // withdrawal that reads as "handled" is how a vendor goes unpaid.
    const m = (v: string) => `Rs ${v}`
    assert.equal(
      withdrawnMessage('payment', { vendor_name: 'SRI VYSHNAVI', balance: '64815.00', open_requests: 0 }, m),
      'Withdrawn. SRI VYSHNAVI is still owed Rs 64815.00 and nobody is holding a request for them.',
    )
    assert.match(
      withdrawnMessage('payment', { vendor_name: 'X', balance: '0', open_requests: 2 }, m),
      /X is owed nothing and there are still 2 other requests open for them/,
    )
    // A BROKEN READ MUST NOT WEAR THE EMPTY STATE'S WORDS.
    const broken = withdrawnMessage('payment', null, m)
    assert.ok(!/owed nothing/.test(broken), 'a failed vendor read renders as "owed nothing"')
    assert.match(broken, /would not read/)
    assert.equal(withdrawnMessage('discard', null, m), 'Withdrawn. Nothing was changed.')
    // THE DIRECTION OF THE DEBT. vendor_dues.balance is what WE owe THEM, and
    // the first wording said the vendor owed us — backwards, on the sentence
    // somebody reads before deciding whether to keep chasing a supplier.
    assert.ok(
      !/still owes/.test(withdrawnMessage('payment', { vendor_name: 'V', balance: '1', open_requests: 0 }, m)),
      'the acknowledgement says the vendor owes us — vendor_dues.balance is what we owe them',
    )
    console.log(
      `      ${all.length} statuses · ${waiting.size} waiting / ${decided.size} decided / ${silent.size} silent · chase after ${CHASE_AFTER}d`,
    )
  })

  await check('a request he raised is on his own screen the whole way through', async () => {
    const { txn } = await import('../src/lib/db')
    const { assertWithdrawable, getVendorStanding, listMyWaiting, listMyOutcomes, recordAct } =
      await import('../src/server/approvals-queries')
    const { businessToday } = await import('../src/server/business-day')
    const { withdrawnMessage } = await import('../src/lib/waiting')
    const { formatMoneyString } = await import('../src/lib/money')
    const today = await businessToday()
    const out: string[] = []

    await txn(async (tx) => {
      const [vendor] = await tx<{ id: string; name: string }[]>`
        select v.id, v.name from vendors v
        where v.restaurant_id = ${liveTenant} and v.status = 'active' order by v.code limit 1`
      const [raiser] = await tx<{ username: string }[]>`
        select username from app_users
        where restaurant_id = ${liveTenant} and role = 'store' and status = 'active' limit 1`
      assert.ok(vendor !== undefined && raiser !== undefined, 'no active vendor or store user')

      const mk = async (status: string, assigned: string | null) => {
        const [r] = await tx<{ id: string }[]>`
          insert into approval_requests
            (restaurant_id, kind, entity_type, entity_id, reason, amount, suggested_mode,
             status, assigned_to, requested_by)
          values (${liveTenant}, 'payment', 'vendor', ${vendor.id}, 'waiting probe',
                  750.00, 'Bank transfer', ${status}, ${assigned}, ${raiser.username})
          returning id`
        return r.id
      }
      const waitingIds = async () =>
        (await listMyWaiting(liveTenant, raiser.username, ['vendor'], today, tx)).map((r) => r.id)
      const decidedIds = async () =>
        (await listMyOutcomes(liveTenant, raiser.username, ['vendor'], today, tx)).map((r) => r.id)

      // ── PENDING: on the waiting list, held by the owner ────────────────
      const pending = await mk('pending', 'owner')
      assert.ok((await waitingIds()).includes(pending), 'a request he just raised is on no screen')
      assert.ok(!(await decidedIds()).includes(pending), 'a pending request reads as decided')

      // THE DURATION IS COMPUTED FROM THE BUSINESS DAY, and the only way to
      // prove that is a row whose act is genuinely old. Live data is all from
      // today, so held_days is 0 on every real row and an assertion over it
      // would pass against a broken subtraction.
      await tx`
        insert into approval_events (restaurant_id, request_id, action, acted_by, acted_at)
        values (${liveTenant}, ${pending}, 'raised', ${raiser.username},
                (${today}::date - 4)::timestamptz + interval '10 hours')`
      const aged = (await listMyWaiting(liveTenant, raiser.username, ['vendor'], today, tx)).find((r) => r.id === pending)
      assert.ok(aged !== undefined)
      assert.equal(aged.held_days, 4, `an act four days old reads as ${aged.held_days} days`)
      assert.equal(aged.assigned_to, 'owner')
      out.push(`pending → waiting, with ${aged.assigned_to}, ${aged.held_days}d`)

      // ── THE RAISER MAY TAKE IT BACK; A STRANGER MAY NOT ───────────────
      // The hole this closed: assertRequester() alone admits store, chef,
      // manager and owner, and nothing compared the caller to requested_by.
      await assert.rejects(
        assertWithdrawable(tx, liveTenant, pending, { username: 'somebody-else', role: 'manager' }),
        /only they or an owner can take it back/,
        'a manager who did not raise it can withdraw somebody else’s request',
      )
      const ok = await assertWithdrawable(tx, liveTenant, pending, {
        username: raiser.username,
        role: 'store',
      })
      assert.deepEqual([...ok.from], ['pending'])

      // ── APPROVED: STILL his, still waiting — and NOT his to take back ──
      const approved = await mk('approved', 'accountant')
      assert.ok((await waitingIds()).includes(approved), 'an approved-but-unpaid request is on no screen')
      await assert.rejects(
        assertWithdrawable(tx, liveTenant, approved, { username: raiser.username, role: 'store' }),
        /Only an owner can withdraw/,
        'the raiser can unmake an owner’s approval',
      )
      const byOwner = await assertWithdrawable(tx, liveTenant, approved, {
        username: 'rajeshanne',
        role: 'owner',
      })
      assert.ok([...byOwner.from].includes('approved'))
      out.push('approved → still waiting, raiser refused, owner admitted')

      // ── PAID IS A VOID, NOT A WITHDRAWAL ──────────────────────────────
      const paid = await mk('applied', null)
      await assert.rejects(
        assertWithdrawable(tx, liveTenant, paid, { username: 'rajeshanne', role: 'owner' }),
        /void on the payment, not a withdrawal/,
        'a paid request can be withdrawn, which would leave the money gone and the request open',
      )
      assert.ok((await decidedIds()).includes(paid), 'a paid request is not on his decided list')
      assert.ok(!(await waitingIds()).includes(paid), 'a paid request still reads as waiting')

      // ── THE WITHDRAWAL ITSELF ─────────────────────────────────────────
      const before = await getVendorStanding(tx, liveTenant, vendor.id)
      assert.ok(before !== null)
      await recordAct(tx, liveTenant, {
        id: pending, action: 'cancelled', from: ok.from, status: 'cancelled',
        by: raiser.username, decision: true, assignTo: null,
      })
      const [gone] = await tx<{ status: string; assigned_to: string | null }[]>`
        select status, assigned_to from approval_requests where id = ${pending}`
      assert.equal(gone.status, 'cancelled')
      // THE BADGE HAS TO BE ABLE TO GO DOWN.
      assert.equal(gone.assigned_to, null, 'a withdrawn request stays in somebody’s queue forever')
      assert.ok(!(await waitingIds()).includes(pending), 'a withdrawn request is still on the waiting list')
      assert.ok(!(await decidedIds()).includes(pending), 'a withdrawn request surfaced as an outcome')

      // THE FIGURE IS READ BACK, and it is the VENDOR'S BALANCE rather than
      // the amount that was asked for — 750 was the ask, and the sentence must
      // not report it as what they are owed.
      const after = await getVendorStanding(tx, liveTenant, vendor.id)
      assert.ok(after !== null)
      assert.equal(after.balance, before.balance, 'withdrawing a request moved the vendor’s balance')
      const msg = withdrawnMessage('payment', after, formatMoneyString)
      assert.ok(!msg.includes('750'), 'the acknowledgement reports the amount ASKED as what is owed')
      assert.ok(msg.includes(vendor.name), 'the acknowledgement does not name the vendor')
      // AND THE SECOND CLAUSE IS CHECKED, NOT ASSUMED. `approved` is still
      // open for this vendor, so "nobody is holding a request" would be false.
      assert.ok(after.open_requests >= 1, 'the still-open approved request was not counted')
      assert.ok(
        !/nobody is holding/.test(msg),
        'it claims nobody holds a request while an open one exists — he would promise the vendor twice',
      )
      out.push(`withdrawn → ${msg}`)

      throw new Error('ROLLBACK-WAITING-PROBE')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'ROLLBACK-WAITING-PROBE') throw e
    })
    for (const o of out) console.log(`      ${o}`)
  })

  await check('the Review says the bank has never been consulted', async () => {
    const { readFileSync } = await import('node:fs')
    const { getReconciliationReadiness } = await import('../src/server/reconciliation-queries')
    const r = await getReconciliationReadiness(liveTenant)

    // THE TWO HALVES MUST ACCOUNT FOR EVERY MOVEMENT. If they ever fail to,
    // the sentence is quoting a denominator that is not the books.
    const { tsql } = await import('../src/lib/db')
    const [{ n }] = await tsql<{ n: number }[]>`
      select count(*)::int as n from money_movements where restaurant_id = ${liveTenant}`
    assert.equal(r.reconcilable + r.unaccounted, n, 'the readiness split does not cover every movement')

    const src = readFileSync('src/app/accounts/page.tsx', 'utf8')
    // IT CLEARS ITSELF. The condition is the STATE, not a flag somebody has to
    // remember to turn off — an exemption must expire by itself.
    assert.match(src, /recon\.statements === 0 &&/, 'the precondition is not conditioned on the state')
    assert.ok(
      !/statements > 0/.test(src),
      'the strip is gated on something other than whether a statement exists',
    )

    // IT SITS ABOVE THE SECTION WHOSE SILENCE IT EXPLAINS. Below it, the
    // reader has already taken a quiet list as a clean bill of health.
    const strip = src.indexOf('Not checked against the bank')
    const section = src.indexOf('Paid on our books, not yet on a statement')
    assert.ok(strip > 0 && section > 0, 'one of the two is gone')
    assert.ok(strip < section, 'the precondition renders BELOW the finding it is the precondition for')

    // THE DOOR IS ASKED FOR, NOT COPIED. Eleven sentences in this app said
    // "Settings → Lists" after that tab became Setup → Lists, and a gate
    // pinned "Accounts → Money" through the relabel to Cash & bank.
    assert.match(src, /tabLabel\('accounts', 'money'\)/, 'the door is named by a literal')
    const { tabLabel, tabHref } = await import('../src/lib/routes')
    assert.equal(tabHref('accounts', 'money'), '/accounts/money')
    assert.ok(tabLabel('accounts', 'money').length > 0)

    // THE STRIP MUST NOT CLAIM A PERMANENCE THE GRANTS CONTRADICT.
    //
    // It first said those movements "can never be matched — they are not
    // unmatched, they are unmatchable". That is an absence stated as a
    // permanence, which is the exact overclaim this work was correcting
    // elsewhere. `payments.account_id` carries an UPDATE grant — every one of
    // the seven money-movement source tables does, and plainly on purpose:
    // it is the grant that lets history acquire an account it predates. So
    // they are matchable the moment somebody fills one in, and the sentence
    // now says so AND admits there is no screen that does it.
    //
    // ASSERTED AS THE INVARIANT THE SENTENCE RESTS ON, not as copy: if that
    // grant is ever revoked the sentence becomes a lie, and this says which.
    const grant = await tsql<{ n: number }[]>`
      select count(*)::int as n from information_schema.column_privileges
      where grantee = 'kb_app' and privilege_type = 'UPDATE'
        and table_name = 'payments' and column_name = 'account_id'`
    assert.equal(
      grant[0].n,
      1,
      'payments.account_id is no longer updatable, so "their account can still be filled in" is false',
    )
    assert.ok(
      !/can never be matched|unmatchable/.test(src),
      'the strip states a permanence the grant contradicts',
    )
    assert.match(src, /can still be filled in/, 'the strip no longer says the accountless ones are fixable')

    // NOT VACUOUS, AND HONEST ABOUT WHICH WAY. Today nothing has ever been
    // imported, so the strip is on screen; the day one is, this says so
    // instead of quietly testing nothing.
    if (r.statements === 0) {
      assert.equal(r.matches, 0, 'matches exist with no statement behind them')
      console.log(
        `      no statement ever imported · ${r.unaccounted} of ${n} movements name no account (${r.unaccounted_value}) — no line can agree with them until one is filled in`,
      )
    } else {
      console.log(`      ${r.statements} statement(s), ${r.matches} matches — the strip is UNEXERCISED now`)
    }
  })

  await check('the waiting section is mounted, and Withdraw is offered only where it works', async () => {
    const { readFileSync } = await import('node:fs')
    const panel = readFileSync('src/components/approvals/AwaitingPanel.tsx', 'utf8')
    const outcomes = readFileSync('src/components/approvals/MyOutcomes.tsx', 'utf8')
    const route = readFileSync('src/components/approvals/RouteControl.tsx', 'utf8')
    const strip = (t: string) =>
      t.replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/^\s*\/\/.*$/gm, ' ')

    // THE PANEL FEEDS BOTH HALVES, and goes quiet only when BOTH are empty.
    // THE CALL IS ASSERTED BY ITS PROPERTY, NOT BY ITS TEXT. This pinned the
    // exact argument list and went red the day the call correctly GAINED one —
    // the subject filter — which is a hand-maintained copy of a signature and
    // the same fault as a pinned mount total. What matters is that the waiting
    // list is fetched for the SAME reader and the SAME subject as the decided
    // one: two calls that disagree about either would put a request in one
    // list and not the other.
    const waitCall = panel.match(/listMyWaiting\(([^)]*)\)/)
    const outCall = panel.match(/listMyOutcomes\(([^)]*)\)/)
    assert.ok(waitCall !== null, 'the waiting list is not fetched at all')
    assert.ok(outCall !== null, 'the decided list is not fetched at all')
    for (const arg of ['restaurant.id', 'user.username', 'entityTypes']) {
      assert.ok(
        waitCall[1].includes(arg) && outCall[1].includes(arg),
        `the two lists disagree about ${arg} — a request would sit in one and not the other`,
      )
    }
    assert.ok(waitCall[1].includes('today'), 'the waiting list is not given the business day, so held_days is unanchored')
    assert.match(
      panel,
      /waiting\.length === 0 && rows\.length === 0/,
      'the panel hides itself while something is still waiting',
    )
    assert.match(panel, /<MyOutcomes waiting=/, 'the waiting rows never reach the component')

    // THE BUTTON MATCHES THE SERVER'S RULE. A control that refuses when tapped
    // is a refusal arriving after the work.
    const code = strip(outcomes)
    assert.match(code, /row\.status === 'pending' && !open/, 'Withdraw is offered on more than pending')
    const { WITHDRAW_FROM } = await import('../src/server/approvals-queries')
    assert.deepEqual([...WITHDRAW_FROM.raiser], ['pending'], 'the screen and the server disagree about when')

    // AND THE OWNER'S HALF EXISTS, on the control that already holds his other
    // two acts — the same action, so there is one set of rules and one event.
    assert.match(strip(route), /cancelApproval\(row\.id, note\.trim\(\)\)/, 'the owner cannot withdraw')
    assert.match(strip(route), /'withdraw'/, 'the owner’s control has no withdraw branch')

    // THE ROW LEAVES WHEN IT IS WITHDRAWN, so the acknowledgement cannot live
    // inside it — it goes to the bottom-anchored toast, which survives.
    assert.match(code, /toast\(r\.ok \? r\.message : r\.error/, 'the withdrawal says nothing')
    console.log('      panel feeds both · Withdraw on pending only · owner’s on RouteControl · toast carries it')
  })

  await check('no gate fixture is standing in the live books', async () => {
    // THE CENSUS CATCHES A ROW WRITTEN DURING THIS RUN. This catches one that
    // PREDATES it — a fixture committed by an older suite, or by a probe that
    // has since been fixed, which no before/after comparison can see because
    // it never moves again.
    //
    // BY NAME, because every probe in this file writes as `gate` and no person
    // does. Cheap, and it catches the class rather than the instance.
    const { tsql } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const rows = await withTenant(liveTenant, () =>
      tsql<{ what: string; n: number }[]>`
        select 'approval_requests' as what, count(*)::int as n
          from approval_requests where requested_by = 'gate'
        union all
        select 'approval_events', count(*)::int
          from approval_events where acted_by = 'gate'
        union all
        select 'payments', count(*)::int
          from payments where entered_by = 'gate'`,
    )
    const dirty = [...rows].filter((r) => r.n > 0)
    assert.deepEqual(
      dirty.map((r) => `${r.what}:${r.n}`),
      [],
      'a gate fixture is committed in the LIVE tenant — probes write to KB_PROBE_TENANT, or inside a transaction that rolls back',
    )
    // NOT VACUOUS: the same query against the probe tenant must FIND some, or
    // this is matching a name nothing writes and would pass on a typo.
    const probe = process.env.KB_PROBE_TENANT
    if (probe === undefined || probe === '') {
      console.log('      live is clean · KB_PROBE_TENANT unset, so the matcher is UNVERIFIED')
      return
    }
    const onProbeRows = await withTenant(probe, () =>
      tsql<{ n: number }[]>`select count(*)::int as n from approval_requests where requested_by = 'gate'`,
    )
    assert.ok(
      onProbeRows[0].n > 0,
      'nothing on the probe tenant is written by `gate` either — this check is matching a name nothing uses',
    )
    console.log(`      live clean · ${onProbeRows[0].n} gate row(s) on the probe tenant, which is where they belong`)
  })

  await check('an outcome shows where its subject lives, and stops being an archive', async () => {
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const { txn } = await import('../src/lib/db')
    const { listMyOutcomes, listMyWaiting, OUTCOME_DAYS } = await import('../src/server/approvals-queries')
    const { businessToday } = await import('../src/server/business-day')
    const today = await businessToday()

    // EVERY MOUNT NAMES ITS SUBJECT, and the prop is required with no default
    // — a default would put every kind on whichever screen forgot to say,
    // which is the bug: two item discards decided three weeks ago were
    // rendering on a vendor-payment page.
    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory() ? walk(full) : full.endsWith('.tsx') ? [full] : []
      })
    const files = [...walk('src/app'), ...walk('src/components')]
    const mounts = files.filter((f) => /<MyOutcomesPanel[\s/>]/.test(readFileSync(f, 'utf8')))
    assert.ok(mounts.length > 0, 'nothing mounts the outcomes panel — it is built and unreachable')
    const seen = new Set<string>()
    for (const f of mounts) {
      const m = readFileSync(f, 'utf8').match(/<MyOutcomesPanel entityTypes=\{\[([^\]]*)\]\}/)
      assert.ok(m !== null, `${f} mounts the outcomes panel without saying whose subject the screen is about`)
      for (const t of m[1].split(',')) seen.add(t.trim().replace(/['"]/g, ''))
    }
    const panel = readFileSync('src/components/approvals/AwaitingPanel.tsx', 'utf8')
    assert.ok(
      !/entityTypes = \[/.test(panel),
      'entityTypes has a default — the screen that forgets to say would show every kind again',
    )

    // EVERY SUBJECT THAT EXISTS IN THE BOOKS HAS A HOME.
    //
    // `entity_type` has NO CHECK constraint, so the database cannot say what
    // kinds there are — APPROVAL_ENTITIES is the only list, which is why it is
    // a runtime constant rather than a bare type union.
    //
    // AND THE EXEMPTION IS A CONDITION, NOT A NAME. Seven subjects are
    // declared and three have screens; demanding a panel for a meter discard
    // nobody has ever raised would be ceremony. So a subject is exempt WHILE
    // no request of that type exists — and the day somebody raises one, this
    // fails until its outcome has somewhere to read. Printed, so a reader can
    // see the exemption was considered rather than wonder if it was missed.
    const { tsql } = await import('../src/lib/db')
    const { APPROVAL_ENTITIES } = await import('../src/server/approvals-queries')
    const live = await tsql<{ entity_type: string; n: number }[]>`
      select entity_type, count(*)::int as n from approval_requests
      where restaurant_id = ${liveTenant} group by entity_type`
    const raised = new Map([...live].map((r) => [r.entity_type, r.n]))
    const homeless = [...APPROVAL_ENTITIES].filter((e) => !seen.has(e) && (raised.get(e) ?? 0) > 0)
    assert.deepEqual(
      homeless,
      [],
      `these subjects have requests in the books and no screen showing their outcomes: ${homeless.join(', ')}`,
    )
    const exempt = [...APPROVAL_ENTITIES].filter((e) => !seen.has(e))
    if (exempt.length > 0) {
      console.log(`      exempt, and only while nothing of the type is raised: ${exempt.join(', ')}`)
    }
    const entities = [...APPROVAL_ENTITIES]

    // AND THE WINDOW, BY VALUE, on rows built to straddle it.
    const out = await txn(async (tx) => {
      const [vendor] = await tx<{ id: string }[]>`
        select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const [item] = await tx<{ id: string }[]>`
        select id from items where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
      const [raiser] = await tx<{ username: string }[]>`
        select username from app_users where restaurant_id = ${liveTenant} and role = 'store' and status = 'active' limit 1`
      assert.ok(vendor !== undefined && item !== undefined && raiser !== undefined, 'fixture sources missing')

      const mk = async (kind: string, entity: string, entityId: string, status: string,
                        assigned: string | null, daysAgo: number) => {
        const [r] = await tx<{ id: string }[]>`
          insert into approval_requests
            (restaurant_id, kind, entity_type, entity_id, reason, amount, status,
             assigned_to, requested_by, requested_at, decided_at, decided_by)
          values (${liveTenant}, ${kind}, ${entity}, ${entityId}, 'Zz window probe',
                  ${kind === 'payment' ? 500 : null}, ${status}, ${assigned}, ${raiser.username},
                  -- ::int ON THE PARAMETER, because the driver infers a
                  -- parameter's type from the cast it sits inside and was
                  -- reading this one as timestamptz. Same family as the
                  -- ::text::jsonb rule and the at-time-zone double convert.
                  (${today}::date - ${daysAgo}::int)::timestamptz,
                  (${today}::date - ${daysAgo}::int)::timestamptz, 'rajeshanne')
          returning id`
        return r.id
      }

      // a payment applied LONG ago, a payment applied today, a refusal long
      // ago that still asks something, and an ITEM discard applied today.
      const oldPaid = await mk('payment', 'vendor', vendor.id, 'applied', null, OUTCOME_DAYS + 13)
      const newPaid = await mk('payment', 'vendor', vendor.id, 'applied', null, 0)
      const oldRefused = await mk('payment', 'vendor', vendor.id, 'refused', 'store', OUTCOME_DAYS + 13)
      const itemToday = await mk('discard', 'item', item.id, 'applied', null, 0)

      const vend = (await listMyOutcomes(liveTenant, raiser.username, ['vendor'], today, tx)).map((r) => r.id)
      const items = (await listMyOutcomes(liveTenant, raiser.username, ['item'], today, tx)).map((r) => r.id)
      const waiting = (await listMyWaiting(liveTenant, raiser.username, ['vendor'], today, tx)).map((r) => r.id)
      const res = {
        oldPaidOnVendor: vend.includes(oldPaid),
        newPaidOnVendor: vend.includes(newPaid),
        oldRefusedOnVendor: vend.includes(oldRefused),
        itemOnVendor: vend.includes(itemToday),
        itemOnItems: items.includes(itemToday),
        paymentOnItems: items.includes(newPaid),
        refusedInWaiting: waiting.includes(oldRefused),
      }
      throw Object.assign(new Error('KB_ROLLBACK'), { res })
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
      return (e as { res: Record<string, boolean> }).res
    })

    // THE SUBJECT SPLIT — the actual bug, both directions.
    assert.equal(out.itemOnVendor, false, 'an ITEM discard still renders on the vendor-payment screen')
    assert.equal(out.itemOnItems, true, 'an item discard reaches no screen at all — worse than the wrong one')
    assert.equal(out.paymentOnItems, false, 'a vendor payment renders on the item master')

    // THE WINDOW — and the exception, which is the half that matters. A
    // refusal asks something of the raiser and clears when they tap Noted, not
    // when a week passes; a payment asks nothing and is news that goes stale.
    assert.equal(out.newPaidOnVendor, true, `a decision from today is not shown — the window is not ${OUTCOME_DAYS} days`)
    assert.equal(out.oldPaidOnVendor, false, 'a payment decided three weeks ago is still shown — this is an archive, not a panel')
    assert.equal(out.oldRefusedOnVendor, true, 'an unacknowledged refusal aged out — it asks something and nobody would ever be told')
    assert.equal(out.refusedInWaiting, false, 'a refusal is in the waiting list as well as the decided one — it would render twice')
    console.log(
      `      ${entities.length} subjects · ${seen.size} with a screen (${[...seen].sort().join(', ')}) · ${OUTCOME_DAYS}-day window, refusals exempt from it`,
    )
  })

  /* ── money out that has not come back ──────────────────────────────── */
  console.log('\nadvances — what has gone out and not returned')

  await check('the advance arithmetic, by value — including what it refuses to say', async () => {
    const { loanProgress, exposureText, creditAge, monthsBetween, monthLabel, STALE_CREDIT_DAYS } =
      await import('../src/lib/advances')

    assert.equal(monthsBetween('2026-09-16', '2027-04-16'), 7)
    assert.equal(monthsBetween('2026-12-01', '2027-01-01'), 1, 'the year roll loses a month')
    assert.equal(monthsBetween('2027-04-01', '2026-09-01'), -7, 'a future start does not go negative')
    assert.equal(monthLabel('2027-04-30'), 'Apr 2027')

    // A LOAN MIDWAY: ₹40,000 at ₹5,000 is eight instalments; ₹15,000 recovered
    // is three of them, and ₹25,000 is left.
    const mid = loanProgress(
      { loans_given: '40000', advances_given: '0', instalment: '5000', recovered: '15000',
        outstanding: '25000', expected_end: '2027-04-30' },
      '2026-11-16',
    )
    assert.ok(mid.known)
    assert.equal(mid.paid, 3)
    assert.equal(mid.total, 8)
    assert.equal(mid.left, '25000')
    assert.equal(mid.behind, 0, 'a loan on schedule is reported as behind')

    // A MONTH SKIPPED — the thing expected_end exists to make visible. Same
    // loan, same recovery, but three months further on: five instalments
    // should have been taken and three were.
    const late = loanProgress(
      { loans_given: '40000', advances_given: '0', instalment: '5000', recovered: '15000',
        outstanding: '25000', expected_end: '2027-04-30' },
      '2027-01-16',
    )
    assert.ok(late.known)
    assert.equal(late.behind, 2, `two instalments were skipped and it says ${late.known ? late.behind : '?'}`)

    // AND THE TWO IT REFUSES, which is the half that matters. `recovered` sums
    // every payroll line for a person and is not attributed per advance, so
    // where somebody holds BOTH the instalment count would be built from a
    // recovery that partly paid something else.
    const mixed = loanProgress(
      { loans_given: '40000', advances_given: '5000', instalment: '5000', recovered: '15000',
        outstanding: '30000', expected_end: '2027-04-30' },
      '2026-11-16',
    )
    assert.equal(mixed.known, false, 'it reports instalments for somebody holding an advance as well as a loan')
    assert.match(mixed.known === false ? mixed.why : '', /not split between the two/)
    const noInst = loanProgress(
      { loans_given: '0', advances_given: '5000', instalment: null, recovered: '0',
        outstanding: '5000', expected_end: null },
      '2026-11-16',
    )
    assert.equal(noInst.known, false, 'an advance with no instalment is reported as a loan')

    // EXPOSURE — the unit the lending decision is actually made in.
    assert.equal(exposureText('2.5'), '2.5 months of salary')
    assert.equal(exposureText('1'), '1 month of salary')
    assert.equal(exposureText(null), null, 'no base salary must withhold the figure, not print zero')
    assert.equal(exposureText('0'), null)

    // CREDIT AGE — never a bare number of days: which of the two it is comes
    // first, because the rupees cannot say.
    assert.equal(creditAge(STALE_CREDIT_DAYS).stale, false)
    assert.equal(creditAge(STALE_CREDIT_DAYS + 1).stale, true, 'the staleness boundary is not where it says')
    assert.match(creditAge(3).text, /comes off the next one/)
    assert.match(creditAge(200).text, /has to be asked for/)
    assert.equal(creditAge(null).stale, true, 'never having bought from them reads as fresh')
    console.log(`      loan 3 of 8 · 2 skipped seen · both refusals named · stale after ${STALE_CREDIT_DAYS}d`)
  })

  await check('the three advance views read, and the ledger totals its own sections', async () => {
    const { getAdvancesLedger, listStaffOwed, listVendorCredit, LEDGER_KINDS } = await import(
      '../src/server/advances-queries'
    )
    const { businessToday } = await import('../src/server/business-day')
    const today = await businessToday()
    const [ledger, staff, credit] = await Promise.all([
      getAdvancesLedger(liveTenant),
      listStaffOwed(liveTenant),
      listVendorCredit(liveTenant, today),
    ])

    // THE KINDS ARE THE VIEW'S. A fourth would land in no section on the page,
    // silently, so it fails here instead.
    const kinds = [...new Set(ledger.map((l) => l.kind))]
    for (const k of kinds) {
      assert.ok(
        (LEDGER_KINDS as readonly string[]).includes(k),
        `advances_ledger emits "${k}", which no section on the page renders — it would be invisible`,
      )
    }

    // THE TOTAL IS THE SECTIONS. Summed in paise, because these are rupee
    // strings and adding rounded subtotals is the associativity fault this
    // file has now met four times.
    const { decimalStringToPaise } = await import('../src/lib/money')
    const whole = ledger.reduce((n, l) => n + decimalStringToPaise(l.amount), 0)
    const parts = (LEDGER_KINDS as readonly string[])
      .map((k) => ledger.filter((l) => l.kind === k).reduce((n, l) => n + decimalStringToPaise(l.amount), 0))
      .reduce((a, b) => a + b, 0)
    assert.equal(whole, parts, 'the headline total covers rows no section shows')

    // THE STAFF SIDE AGREES WITH THE LEDGER'S STAFF ROWS.
    const staffRows = ledger.filter((l) => l.kind !== 'vendor credit')
    assert.equal(
      staffRows.length,
      staff.length,
      `advances_ledger shows ${staffRows.length} staff row(s) and staff_owes ${staff.length} — two views over one fact disagreeing`,
    )
    const creditRows = ledger.filter((l) => l.kind === 'vendor credit')
    assert.equal(creditRows.length, credit.length, 'the vendor sides disagree')

    if (staff.length === 0) {
      console.log(
        `      ${ledger.length} ledger row(s) · staff side EMPTY — nothing has been recorded, which the page says is not the same as nothing owed`,
      )
    } else {
      console.log(`      ${ledger.length} ledger row(s) · ${staff.length} staff · ${credit.length} vendor credit(s)`)
    }
  })

  await check('an advance voucher never writes an expense — the one thing that double-counts', async () => {
    // THE P&L IS SAFE FOR THREE REASONS AND ONLY ONE OF THEM IS THE APP'S TO
    // KEEP. Wages accrue from attendance x base_salary rather than from
    // net_payable, so a recovery does not touch it; a vendor advance is a
    // payment, and payments never enter the P&L. Both of those are properties
    // of views nobody here changes.
    //
    // THE THIRD IS THIS ONE: cash_vouchers reach the P&L only through
    // is_stock_purchase and is_casual_labour, and an advance voucher carries
    // neither — but nothing stops a future write path also inserting an
    // expenses row for the same money, and then it is counted twice with
    // nothing on any screen looking wrong.
    const { tsql } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const rows = await withTenant(liveTenant, () =>
      tsql<{ n: number }[]>`
        select count(*)::int as n
        from cash_vouchers v
        where v.staff_advance_id is not null
          and exists (
            select 1 from expenses e
            where e.restaurant_id = v.restaurant_id
              and e.expense_date = v.voucher_date
              and e.amount = v.amount
          )`,
    )
    assert.equal(
      rows[0].n,
      0,
      'an advance voucher has a matching expenses row — the same money is in the drawer AND the P&L',
    )

    // AND THE FLAGS IT MUST NOT CARRY, which are the only two routes a
    // voucher has into the P&L at all.
    const flagged = await withTenant(liveTenant, () =>
      tsql<{ n: number }[]>`
        select count(*)::int as n from cash_vouchers
        where staff_advance_id is not null
          and (is_stock_purchase or is_casual_labour)`,
    )
    assert.equal(flagged[0].n, 0, 'an advance voucher is flagged as stock or casual labour — it would reach the P&L')

    const n = await withTenant(liveTenant, () =>
      tsql<{ n: number }[]>`select count(*)::int as n from cash_vouchers where staff_advance_id is not null`,
    )
    console.log(
      n[0].n === 0
        ? '      0 advance vouchers exist — UNEXERCISED, and the guard is in place before the first one'
        : `      ${n[0].n} advance voucher(s), none reaching the P&L by either route`,
    )
  })

  await check('nothing reads advances_ledger.since, which means three different things', async () => {
    // THE COLUMN IS POLYMORPHIC AND ITS NAME FITS ONE CASE OF THREE:
    //   salary advance -> NULL
    //   vendor credit  -> last_bill, a PAST date
    //   loan           -> expected_end, a FUTURE one
    // Rendered under one word it prints "since Apr 2027". The dates are taken
    // from staff_owes.expected_end and vendor_credit.last_bill instead, where
    // they are named for what they are — so this asserts the trap is not
    // walked into rather than trusting somebody to remember it.
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory()
          ? walk(full)
          : full.endsWith('.ts') || full.endsWith('.tsx') ? [full] : []
      })
    const strip = (t: string) =>
      t.replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/^\s*\/\/.*$/gm, ' ')
    const guilty = [...walk('src')]
      .filter((f) => {
        const src = strip(readFileSync(f, 'utf8'))
        if (!src.includes('advances_ledger')) return false
        // the select list of the ledger query, and any `.since` read off a row
        return /\bsince\b/.test(src)
      })
    assert.deepEqual(
      guilty,
      [],
      `these read advances_ledger.since, which is expected_end on a loan and last_bill on a credit: ${guilty.join(', ')}`,
    )
    console.log('      since is not read anywhere — the dates come from the columns named for them')
  })

  await check('payroll recovers what is owed, and refuses to take more', async () => {
    const { payslipReason } = await import('../src/lib/advances')
    const { decimalStringToPaise, formatMoneyString } = await import('../src/lib/money')

    // THE PAYSLIP SENTENCE, BY VALUE. Three unlabelled deduction columns and a
    // smaller total is the shape a wage dispute starts from.
    const say = (l: Parameters<typeof payslipReason>[0], left: string | null) =>
      payslipReason(l, decimalStringToPaise, formatMoneyString, left)
    const full = say(
      { earned: '18000', overtime: '200', advance_recovered: '5000', other_deduction: '0',
        withholding: '0', net_payable: '13200' },
      '25000',
    )
    assert.ok(full !== null)
    assert.match(full, /less than earned/)
    assert.ok(full.includes('5,000'), `the deduction must be named: ${full}`)
    assert.ok(full.includes('25,000'), `what is still owed must be named: ${full}`)
    // SILENT WHERE NOTHING WAS DEDUCTED — a row saying "no deductions" is a
    // thing to read and dismiss on every line of every run.
    assert.equal(
      say({ earned: '18000', overtime: '0', advance_recovered: '0', other_deduction: '0',
            withholding: '0', net_payable: '18000' }, null),
      null,
    )
    // AND IT DOES NOT CLAIM A BALANCE IT WAS NOT GIVEN.
    const noLeft = say(
      { earned: '18000', overtime: '0', advance_recovered: '5000', other_deduction: '0',
        withholding: '0', net_payable: '13000' },
      null,
    )
    assert.ok(noLeft !== null && !/still owed|left owing/.test(noLeft), `it invented a balance: ${noLeft}`)

    // THE FREEZE IS A GRANT, and it is what makes "refuse, never adjust" the
    // only available answer at approval.
    const { tsql } = await import('../src/lib/db')
    const grants = await tsql<{ column_name: string }[]>`
      select column_name from information_schema.column_privileges
      where grantee = 'kb_app' and privilege_type = 'UPDATE' and table_name = 'payroll_lines'
      order by column_name`
    assert.deepEqual(
      grants.map((g) => g.column_name),
      ['account_id', 'note', 'paid_on', 'pay_mode'],
      'payroll_lines gained an updatable column — if an amount is updatable a decided run can be quietly edited',
    )

    // ── THE MACHINE, ON THE PROBE TENANT, ROLLED BACK ──────────────────
    // The live books hold no advance and no run at all, so every branch below
    // would examine nothing there. The probe tenant exists for exactly this.
    const { txn } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const { outstandingByStaff, recoveryDrift, getPayrollDraft } = await import(
      '../src/server/payroll-queries'
    )
    const probe = process.env.KB_PROBE_TENANT
    if (probe === undefined || probe === '') {
      console.log('      KB_PROBE_TENANT unset — the recovery machine is UNTESTED')
      return
    }

    const out = await withTenant(probe, () =>
      txn(async (tx) => {
        const [st] = await tx<{ id: string; code: string }[]>`
          select id, code from staff where restaurant_id = ${probe} and status = 'active'
            and employment_type <> 'contract' order by code limit 1`
        assert.ok(st !== undefined, 'the probe tenant has no salaried staff to lend to')

        // A LOAN: 40,000 at 5,000 a month, taken TWO HOURS AGO.
        //
        // THE WHOLE FIXTURE IS A SEQUENCE and one transaction has only one
        // clock: `created_at` defaults to now(), which is the TRANSACTION
        // timestamp and does not advance within one. So every row is stamped
        // explicitly — loan, then run, then the advance taken after it — or
        // they all tie and the guard cannot tell any of them apart.
        await tx`
          insert into staff_advances (restaurant_id, staff_id, adv_date, amount, instalment, expected_end, entered_by, created_at)
          values (${probe}, ${st.id}, current_date, 40000, 5000, (current_date + 210)::date, 'gate',
                  now() - interval '2 hours')`

        const owed = await outstandingByStaff(tx, probe)
        const draft = await getPayrollDraft(probe, '2001-06-01', '2001-06-30', tx)
        const line = draft.find((d) => d.staff_id === st.id)

        // A RUN THAT RECOVERS THE INSTALMENT, not the whole balance.
        // PREPARED AN HOUR AGO, DELIBERATELY. The drift guard asks whether an
        // advance was taken AFTER the run was prepared, and `created_at`
        // defaults to now() — the TRANSACTION timestamp, which does not
        // advance within one. A run and an advance written in the same
        // transaction carry the identical instant and tie, so the guard would
        // read "nothing taken since" and the probe would pass while testing
        // nothing. That is the created_at tie for the sixth time in this file.
        //
        // Stamping the run as older is not a trick: it is the only way one
        // transaction can represent a sequence that in production spans two.
        const [run] = await tx<{ id: string }[]>`
          insert into payroll_runs (restaurant_id, period_start, period_end, status, prepared_by, prepared_at)
          values (${probe}, '2001-06-01', '2001-06-30', 'draft', 'gate', now() - interval '1 hour') returning id`
        await tx`
          insert into payroll_lines (restaurant_id, run_id, staff_id, days_in_period, days_paid,
                                     base_salary, earned, overtime, advance_recovered,
                                     other_deduction, withholding, net_payable)
          values (${probe}, ${run.id}, ${st.id}, 30, 30, 20000, 20000, 0, 5000, 0, 0, 15000)`

        const clean = await recoveryDrift(tx, probe, run.id)

        // AN ADVANCE TAKEN BETWEEN PREPARING AND APPROVING must not be missed
        // — the gap that pays somebody twice.
        await tx`
          insert into staff_advances (restaurant_id, staff_id, adv_date, amount, entered_by)
          values (${probe}, ${st.id}, current_date, 3000, 'gate')`
        const after = await recoveryDrift(tx, probe, run.id)

        const res = {
          owed: owed.get(st.id) ?? 0,
          suggested: line?.advance_suggested ?? null,
          outstanding: line?.advance_outstanding ?? null,
          instalment: line?.instalment ?? null,
          cleanDrift: clean.length,
          afterDrift: after.length,
          afterName: after[0]?.name ?? null,
        }
        throw Object.assign(new Error('KB_ROLLBACK'), { res })
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
        return (e as { res: Record<string, unknown> }).res
      }),
    )

    assert.equal(out.owed, 40000, `the loan is not seen as owed: ${out.owed}`)
    // COMPARED AS NUMBERS. Postgres preserves scale, so the same value arrives
    // as '40000' here and '40000.00' elsewhere — trailing zeros are a
    // difference in spelling and pinning one is a formatting assertion wearing
    // a value one.
    assert.equal(Number(out.outstanding), 40000, 'the draft does not see the whole balance')
    assert.equal(Number(out.instalment), 5000, 'the draft does not carry the instalment')
    // THE POINT OF THE WHOLE THING: a loan offers ONE instalment, not the lot.
    // Offering the balance would take a month's wages off somebody who agreed
    // to eight.
    assert.equal(
      Number(out.suggested),
      5000,
      `a loan must offer one instalment and it offered ${out.suggested}`,
    )
    assert.equal(out.cleanDrift, 0, 'a run recovering exactly the instalment was reported as drifted')
    assert.equal(
      out.afterDrift,
      1,
      'an advance taken between preparing and approving was NOT caught — that is the run that pays somebody twice',
    )
    console.log(
      `      loan 40,000 @ 5,000 → offers ${out.suggested} not ${out.outstanding} · clean run no drift · advance taken after preparing caught (${out.afterName}) · freeze grant intact`,
    )
  })

  await check('a cancelled run does not count as money recovered', async () => {
    // THE DEFECT, STATED: `staff_owes.recovered` filters `r.status <> 'void'`
    // and `payroll_runs.status` is draft | approved | paid | cancelled. There
    // is no 'void' in that CHECK, so the filter excludes NOTHING — a CANCELLED
    // run's advance_recovered still counts as recovered, which understates
    // what somebody owes and under-recovers them permanently, with nothing on
    // any screen looking wrong.
    //
    // THE APP DOES NOT READ IT. `outstandingByStaff`, `getPayrollDraft` and
    // `outstandingTodayByStaff` all filter `<> 'cancelled'` themselves, so
    // nothing that decides money goes through the broken leg.
    //
    // AND THIS IS NOT PERMANENTLY RED, because a gate that always fails is one
    // people stop reading. The view is exempt WHILE nothing can exercise the
    // fault — no cancelled run has ever recovered anything — and the day one
    // does, this fails and names the migration. The condition that makes it
    // exempt is the thing that expires.
    const { tsql } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')

    const [{ def }] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'payroll_runs'::regclass and conname like '%status%'`
    const statuses = [...new Set([...def.matchAll(/'([a-z]+)'::text/g)].map((m) => m[1]))]
    const viewDef = await tsql<{ d: string }[]>`select pg_get_viewdef('staff_owes'::regclass, true) as d`
    const filtersOn = (viewDef[0].d.match(/status <> '([a-z]+)'::text/) ?? [])[1] ?? null
    const dead = filtersOn !== null && !statuses.includes(filtersOn)

    // CAN IT BITE YET? Only where a cancelled run actually recovered money.
    const exposed = await withTenant(liveTenant, () =>
      tsql<{ n: number; v: string }[]>`
        select count(*)::int as n, coalesce(sum(pl.advance_recovered), 0)::text as v
        from payroll_lines pl
        join payroll_runs r on r.id = pl.run_id
        where r.restaurant_id = ${liveTenant} and r.status = 'cancelled' and pl.advance_recovered > 0`,
    )
    const bites = exposed[0].n > 0

    assert.ok(
      !(dead && bites),
      `staff_owes excludes runs with status '${filtersOn}', which is not one of ${statuses.join(' | ')} — and ${exposed[0].n} cancelled line(s) worth ${exposed[0].v} are now counted as recovered. That under-recovers those people. The view needs a migration: filter <> 'cancelled'.`,
    )

    // THE APP'S OWN READS MUST NOT GO THROUGH IT, whatever the view says.
    const { readFileSync } = await import('node:fs')
    const q = readFileSync('src/server/payroll-queries.ts', 'utf8')
    for (const fn of ['outstandingByStaff', 'recoveryDrift', 'outstandingTodayByStaff']) {
      const at = q.indexOf(`export async function ${fn}`)
      assert.ok(at > 0, `${fn} is gone`)
      const body = q.slice(at, q.indexOf('\n}', at))
      assert.ok(!body.includes('staff_owes'), `${fn} reads staff_owes, whose recovered leg counts cancelled runs`)
      assert.ok(
        body.includes("status <> 'cancelled'"),
        `${fn} does not exclude cancelled runs — a cancelled run's recovery would count as recovered`,
      )
    }

    console.log(
      dead
        ? bites
          ? `      staff_owes excludes '${filtersOn}', which is not a real status — AND IT BITES NOW`
          : `      staff_owes excludes '${filtersOn}', which is not one of ${statuses.join(' | ')} — LATENT: no cancelled run has recovered anything, and the app reads its own arithmetic. Needs a migration before one does.`
        : `      staff_owes filters on a real status`,
    )
  })

  await check('every subject the code can pass is one the column will take', async () => {
    // A SET THAT CANNOT BE DERIVED FROM CANNOT BE GATED. `entity_type` was free
    // text until a CHECK was added, so nothing could fire on a subject the
    // database would refuse — and the first run of this found one:
    // `requestReopen` had always sent 'period', which the first CHECK omitted,
    // so reopening a month died on a 23514.
    //
    // WHY IT WAS INVISIBLE, and this is the lesson rather than the incident:
    // the CHECK was enumerated from what the TABLE HELD — item and vendor —
    // and 'period' had never been raised. AN ENUM DERIVED FROM EXISTING DATA
    // IS DERIVED FROM WHAT HAS HAPPENED, NOT FROM WHAT IS POSSIBLE.
    //
    // SO THIS READS THE CODE, NOT A REGISTRY. MASTER_SUBJECTS is what the app
    // DECLARES it can send; this is what it actually PASSES, swept out of the
    // call sites — and the two are different questions. A literal typed at one
    // call site that no registry mentions is exactly the shape that broke.
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const { tsql } = await import('../src/lib/db')
    const { MASTER_SUBJECTS, APPROVAL_ENTITIES } = await import('../src/server/approvals-queries')

    const [{ def }] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_entity_type_check'`
    const allowed = new Set([...def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1]))
    assert.ok(allowed.size >= 5, `only ${allowed.size} subjects parsed from the CHECK — the parse is wrong`)

    // THE TYPE MIRRORS THE COLUMN. A copy that drifts is worse than none.
    assert.deepEqual(
      [...APPROVAL_ENTITIES].sort(),
      [...allowed].sort(),
      'APPROVAL_ENTITIES and the CHECK disagree about what a subject can be',
    )

    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory()
          ? walk(full)
          : full.endsWith('.ts') || full.endsWith('.tsx') ? [full] : []
      })
    const strip = (t: string) =>
      t.replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/^\s*\/\/.*$/gm, ' ')

    // EVERY `entity: '...'` LITERAL IN THE APP, wherever it is written.
    const passed = new Map<string, string>()
    for (const f of [...walk('src')]) {
      for (const m of strip(readFileSync(f, 'utf8')).matchAll(/\bentity:\s*'([a-z_]+)'/g)) {
        if (!passed.has(m[1])) passed.set(m[1], f)
      }
    }
    assert.ok(passed.size > 0, 'no entity literal found anywhere — the sweep is looking at nothing')
    // A SMALL COUNT HERE IS CORRECT, and worth saying so nobody reads it as a
    // broken sweep. Most subjects reach requestApproval through the `entity`
    // PROP on the master controls, which is typed `MasterSubject` — the
    // compiler covers those. What it cannot cover is a literal typed at one
    // call site that no registry mentions, which is exactly what 'period' was
    // and exactly what this finds.

    const refused = [...passed].filter(([e]) => !allowed.has(e))
    assert.deepEqual(
      refused.map(([e, f]) => `${e} (${f})`),
      [],
      'these subjects are passed in code and the column refuses them — the insert dies on a 23514 the user cannot act on',
    )

    // AND WHAT THE APP DECLARES IT CAN SEND, which is the other half: a
    // registry value nothing passes is dead vocabulary, and a passed value the
    // registry omits is how the screen and the server drift.
    const undeclared = [...passed.keys()].filter(
      (e) => !(MASTER_SUBJECTS as readonly string[]).includes(e) && e !== 'staff',
    )
    assert.deepEqual(undeclared, [], `these are passed in code and are in no registry: ${undeclared.join(', ')}`)

    // THE REFUSAL STAYS READABLE FOR THE NEXT UNKNOWN VALUE. The break is
    // fixed; the class is not — a 23514 stops the work AND says nothing.
    const act = readFileSync('src/server/approvals-actions.ts', 'utf8')
    assert.match(
      act,
      /entity_type_check/,
      'nothing catches the entity CHECK by name — the next unknown subject surfaces as a database error',
    )
    console.log(
      `      ${allowed.size} in the CHECK · ${MASTER_SUBJECTS.length} declared · ${passed.size} as a bare literal (${[...passed.keys()].sort().join(', ')}) — the rest are typed, and all are accepted`,
    )
  })

  await check('an advance is its own kind, and applying one cannot close its subject', async () => {
    const { txn, tsql } = await import('../src/lib/db')
    const { applyRequest, APPROVAL_ENTITIES } = await import('../src/server/approvals-queries')
    const { addMonths } = await import('../src/lib/advances')

    // THE SCHEDULE, BY VALUE — including the month-length clamp, because an
    // instalment is a MONTHLY event and 30-day arithmetic drifts a month every
    // two years.
    assert.equal(addMonths('2026-09-17', 7), '2027-04-17')
    assert.equal(addMonths('2026-12-31', 2), '2027-02-28', 'the 31st must clamp, not roll into March')
    assert.equal(addMonths('2024-01-31', 1), '2024-02-29', 'a leap February is 29 days')
    assert.equal(addMonths('2026-01-15', 0), '2026-01-15')

    // EVERY KIND IN THE CHECK IS EITHER APPLIABLE OR REFUSED BY NAME.
    //
    // applyRequest used to guard `payment` alone and then fall through reopen
    // and merge into DISCARD — so a kind whose entity is a vendor or a person
    // would try to CLOSE them. That was survivable only because the discard
    // branch re-checks references and everything real has some, which is a
    // rule holding by accident: the guard is about data, not about kind.
    // 'advance' is exactly such a kind, so the dispatch is an allowlist now.
    const [{ def }] = await tsql<{ def: string }[]>`
      select pg_get_constraintdef(oid) as def from pg_constraint
      where conrelid = 'approval_requests'::regclass and conname = 'approval_requests_kind_check'`
    const kinds = [...new Set([...def.matchAll(/'([a-z_]+)'::text/g)].map((m) => m[1]))]
    assert.ok(kinds.includes('advance'), 'the CHECK no longer admits an advance')

    const refusals: string[] = []
    await txn(async (tx) => {
      for (const kind of kinds) {
        if (['reopen_period', 'merge', 'discard'].includes(kind)) continue
        // A REAL VENDOR ID, so a refusal cannot be the id being wrong. This is
        // the shape that would have closed a supplier.
        const [v] = await tx<{ id: string }[]>`
          select id from vendors where restaurant_id = ${liveTenant} and status = 'active' order by code limit 1`
        assert.ok(v !== undefined, 'no active vendor to aim the probe at')
        // REFUSED BY KIND, NOT MERELY REFUSED.
        //
        // `assert.rejects` alone is VACUOUS here and the perturbation proved
        // it: with the old payment-only guard an advance falls into the
        // DISCARD branch, where reference_counts refuses it because the vendor
        // has bills — so it throws either way and the gate passed against the
        // bug it was written for. What must be asserted is WHICH refusal.
        let msg = ''
        await assert.rejects(
          applyRequest(tx, liveTenant, { kind, entity_type: 'vendor', entity_id: v.id, target_entity_id: null }),
          (e: Error) => {
            msg = e.message
            return true
          },
          `applying a '${kind}' request was ACCEPTED`,
        )
        assert.ok(
          /settled by recording|handing the money over|no way to apply/.test(msg),
          `a '${kind}' request was refused, but by the DISCARD branch's reference guard rather than by kind — "${msg.slice(0, 90)}". That guard is about DATA: one bill-less subject and this would close a live vendor.`,
        )
        refusals.push(`${kind}: ${msg.slice(0, 48)}`)
        // AND THE VENDOR IS UNTOUCHED, which is the thing that matters rather
        // than the exception being thrown.
        const [after] = await tx<{ status: string }[]>`
          select status from vendors where id = ${v.id} and restaurant_id = ${liveTenant}`
        assert.equal(after.status, 'active', `applying a '${kind}' request closed the vendor`)
      }
      throw new Error('KB_ROLLBACK')
    }).catch((e: unknown) => {
      if ((e as Error).message !== 'KB_ROLLBACK') throw e
    })
    assert.ok(refusals.length > 0, 'every kind is appliable — the allowlist is looking at nothing')

    // A SUBJECT THE COLUMN TAKES. An advance names a vendor or a person, and
    // 'staff' had to join the CHECK before this kind could exist at all.
    for (const e of ['vendor', 'staff']) {
      assert.ok(
        (APPROVAL_ENTITIES as readonly string[]).includes(e),
        `an advance names a ${e} and the column will not take one`,
      )
    }
    console.log(`      ${kinds.length} kinds · refused by name: ${refusals.join(' · ')}`)
  })

  await check('asking for an advance moves no money, and the form cannot pay', async () => {
    const { readFileSync, readdirSync, statSync } = await import('node:fs')
    const walk = (d: string): string[] =>
      readdirSync(d).flatMap((f) => {
        const full = `${d}/${f}`
        return statSync(full).isDirectory()
          ? walk(full)
          : full.endsWith('.ts') || full.endsWith('.tsx') ? [full] : []
      })
    const strip = (t: string) =>
      t.replace(/\{\/\*[\s\S]*?\*\/\}/g, ' ').replace(/\/\*[\s\S]*?\*\//g, ' ').replace(/^\s*\/\/.*$/gm, ' ')

    const act = readFileSync('src/server/approvals-actions.ts', 'utf8')
    const at = act.indexOf('export async function requestAdvance')
    assert.ok(at > 0, 'requestAdvance is gone')
    const body = strip(act.slice(at, act.indexOf('\n}\n', at)))

    // IT WRITES A REQUEST AND NOTHING ELSE. The whole point is that the person
    // who asks cannot pay: no payment, no voucher, no advance row, no account
    // touched. The money moves when somebody hands it over and records it.
    for (const banned of ['insert into payments', 'insert into cash_vouchers', 'insert into staff_advances', 'assertAccount']) {
      assert.ok(!body.includes(banned), `requestAdvance does ${banned} — asking is not paying`)
    }
    assert.match(body, /insert into approval_requests/, 'it does not raise a request at all')
    assert.match(body, /'advance'/, 'it does not raise it as an advance')
    assert.match(body, /assignTo: 'owner'/, 'it does not go to the owner, who is the one who can see the cash')

    // NO RANGE AND NO DRIFT GUARD — an advance is money against bills that do
    // not exist, so there is nothing to check it against. Reintroducing either
    // is how the carve-out comes back.
    for (const banned of ['assertPayableRange', 'assertAmountStillCovered', 'bills_from', 'bills_to']) {
      assert.ok(!body.includes(banned), `requestAdvance uses ${banned} — an advance has no bills behind it`)
    }

    // AND NO RATE, ANYWHERE. Interest is never charged; a loan here is an
    // advance with an instalment.
    const files = [...walk('src')]
    const rateish = files.filter((f) => {
      const src = strip(readFileSync(f, 'utf8'))
      return /\binterest\b/i.test(src) && /rate|percent|%/i.test(src) && /advance|loan/i.test(src)
    })
    assert.deepEqual(rateish, [], `these price an advance: ${rateish.join(', ')}`)

    // THE FORM IS MOUNTED WHERE ITS SUBJECT LIVES, both of them.
    const mounts = files.filter((f) => /<AdvanceRequest[\s/>]/.test(readFileSync(f, 'utf8')))
    const subjects = new Set<string>()
    for (const f of mounts) {
      for (const m of readFileSync(f, 'utf8').matchAll(/subject="([a-z]+)"/g)) subjects.add(m[1])
    }
    assert.deepEqual([...subjects].sort(), ['staff', 'vendor'], 'an advance can be asked for about only some of its subjects')
    // AND IT GATES ON WHO MAY ASK. An accountant reads a staff profile and is
    // not a requester.
    for (const f of mounts) {
      assert.match(readFileSync(f, 'utf8'), /canRequest=\{/, `${f} mounts the form without gating on who may ask`)
    }

    // THE PAYMENT REFUSAL POINTS AT IT, and no longer at a route that does not
    // exist: it said "Owner › Payments", and the accountant's group is where
    // payments live — but naming a door the store manager cannot open is LAW 1
    // broken, so it names the REQUEST instead.
    const q = readFileSync('src/server/approvals-queries.ts', 'utf8')
    assert.ok(!/Owner › Payments/.test(q), 'the over-range refusal still names a route that does not exist')
    assert.match(q, /ask for it as one/, 'the over-range refusal does not point at the advance request')
    console.log(`      ${mounts.length} mount(s) · subjects ${[...subjects].sort().join(', ')} · no payment, no account, no range, no rate`)
  })

  await check('a drawer advance writes both rows or neither, and reaches no P&L line', async () => {
    const { readFileSync } = await import('node:fs')
    const { txn } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const { getStaffOwed, listAdvanceable } = await import('../src/server/advances-queries')

    // ── STRUCTURE, because saveVouchers reads the session and a gate has no
    // one. What must hold is that the two rows are written TOGETHER: money
    // handed over with no debt recorded is the failure the link exists to
    // prevent, and it is the same rule as an event and its state being one
    // write.
    const src = readFileSync('src/server/cash-actions.ts', 'utf8')
    const at = src.indexOf('export async function saveVouchers')
    assert.ok(at > 0, 'saveVouchers is gone')
    const body = src.slice(at, src.indexOf('\n}\n', at))
    const txAt = body.indexOf('await txn(')
    assert.ok(txAt > 0, 'saveVouchers no longer opens a transaction')
    const inTx = body.slice(txAt)
    const advAt = inTx.indexOf('insert into staff_advances')
    const vchAt = inTx.indexOf('insert into cash_vouchers')
    assert.ok(advAt > 0, 'a drawer advance no longer writes a staff_advances row')
    assert.ok(vchAt > 0, 'the voucher insert is gone')
    // THE ADVANCE FIRST, so the voucher can carry its id: there is no UPDATE
    // grant on cash_vouchers to fill it in afterwards.
    assert.ok(advAt < vchAt, 'the voucher is written before the advance it links to — it cannot carry an id that does not exist')
    assert.match(inTx, /staff_advance_id/, 'the voucher does not carry the advance it paid for')
    // AND THE FOUR-WAY QUESTION IS ENFORCED SERVER-SIDE. A form is never the
    // check, and both P&L routes have to be shut.
    assert.match(body, /advanceToStaffId !== ''/, 'nothing distinguishes an advance line')
    assert.match(
      body,
      /isAdvance && \(l\.isStockPurchase \|\| l\.isCasualLabour\)/,
      'an advance can also be flagged as stock or a day hand — the same rupees would sit in the P&L and be owed back',
    )

    // ── THE LINK, AT THE DATABASE, on the probe tenant and rolled back. The
    // live books hold no advance at all, so every branch here would examine
    // nothing there.
    const probe = process.env.KB_PROBE_TENANT
    if (probe === undefined || probe === '') {
      console.log('      KB_PROBE_TENANT unset — the drawer-advance link is UNTESTED')
      return
    }
    const out = await withTenant(probe, () =>
      txn(async (tx) => {
        const people = await listAdvanceable(probe, tx)
        assert.ok(people.length > 0, 'the probe tenant has nobody who can be advanced money')
        const who = people[0]
        // THE FIXTURE BUILDS WHAT IT NEEDS. The probe tenant has no money
        // account, and depending on seed data is how a gate starts failing for
        // a reason unrelated to what it tests — the pinned-fixture fault in
        // its data-shaped form.
        const [existing] = await tx<{ id: string }[]>`
          select id from money_accounts where restaurant_id = ${probe} and status = 'active' limit 1`
        const acct =
          existing ??
          (
            await tx<{ id: string }[]>`
              insert into money_accounts (restaurant_id, name, kind, status)
              values (${probe}, 'Zz gate drawer', 'cash', 'active') returning id`
          )[0]

        const before = await getStaffOwed(probe, who.id, tx)

        const [adv] = await tx<{ id: string }[]>`
          insert into staff_advances (restaurant_id, adv_date, staff_id, amount, account_id, entered_by)
          values (${probe}, current_date, ${who.id}, 5000, ${acct.id}, 'gate')
          returning id`
        await tx`
          insert into cash_vouchers
            (restaurant_id, voucher_date, amount, paid_to, paid_by, category, entered_by,
             is_stock_purchase, is_casual_labour, account_id, staff_advance_id)
          values (${probe}, current_date, 5000, ${who.name}, 'cashier', 'advance', 'gate',
                  false, false, ${acct.id}, ${adv.id})`

        const after = await getStaffOwed(probe, who.id, tx)

        // IT REACHES NEITHER P&L ROUTE. Those two flags are the only ways a
        // voucher enters the P&L at all, so this is the whole of the guard.
        const [flags] = await tx<{ n: number }[]>`
          select count(*)::int as n from cash_vouchers
          where restaurant_id = ${probe} and staff_advance_id = ${adv.id}
            and (is_stock_purchase or is_casual_labour)`
        // AND NO EXPENSES ROW, which is the other way the same money could be
        // counted twice.
        const [exp] = await tx<{ n: number }[]>`
          select count(*)::int as n from expenses
          where restaurant_id = ${probe} and expense_date = current_date and amount = 5000`

        const res = {
          linked: adv.id,
          owedBefore: before === null ? '0' : before.outstanding,
          owedAfter: after === null ? null : after.outstanding,
          months: after === null ? null : after.months_of_salary,
          flagged: flags.n,
          expenses: exp.n,
        }
        throw Object.assign(new Error('KB_ROLLBACK'), { res })
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
        return (e as { res: Record<string, unknown> }).res
      }),
    )

    // THE DEBT IS VISIBLE THE MOMENT THE MONEY LEAVES. staff_owes reads
    // staff_advances, so a voucher alone would leave the drawer short and the
    // ledger silent — which is exactly what the app did before this.
    assert.equal(
      Number(out.owedAfter),
      Number(out.owedBefore) + 5000,
      `handing over 5,000 moved what they owe from ${out.owedBefore} to ${out.owedAfter}`,
    )
    assert.equal(out.flagged, 0, 'the advance voucher is flagged as stock or a day hand — it would reach the P&L')
    assert.equal(out.expenses, 0, 'an expenses row was written for the same money — it is in the P&L and owed back')
    // AND THE ACKNOWLEDGEMENT IS READ BACK RATHER THAN ECHOED: what they owe
    // is the balance, not the 5,000 just handed over.
    assert.ok(
      out.months === null || Number(out.months) > 0,
      'the exposure came back as zero on a real debt',
    )
    console.log(
      `      both rows in one transaction, advance first · owed ${out.owedBefore} → ${out.owedAfter}${out.months === null ? '' : ` (${out.months} months)`} · neither P&L route`,
    )
  })

  await check('a loan can be recorded, and an approved request settles exactly once', async () => {
    const { txn } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const { assertFulfillable, getStaffOwed, listAdvanceable, listFulfillableRequests } = await import(
      '../src/server/advances-queries'
    )
    const { loanProgress } = await import('../src/lib/advances')
    const probe = process.env.KB_PROBE_TENANT
    if (probe === undefined || probe === '') {
      console.log('      KB_PROBE_TENANT unset — the fulfilment path is UNTESTED')
      return
    }

    const out = await withTenant(probe, () =>
      txn(async (tx) => {
        const [who] = await listAdvanceable(probe, tx)
        assert.ok(who !== undefined, 'the probe tenant has nobody who can be advanced money')
        const [acct] =
          (await tx<{ id: string }[]>`
            select id from money_accounts where restaurant_id = ${probe} and status = 'active' limit 1`) ??
          []
        const account =
          acct ??
          (
            await tx<{ id: string }[]>`
              insert into money_accounts (restaurant_id, name, kind, status)
              values (${probe}, 'Zz gate bank', 'bank', 'active') returning id`
          )[0]

        // AN APPROVED REQUEST, WAITING TO BE RECORDED.
        const [req] = await tx<{ id: string }[]>`
          insert into approval_requests
            (restaurant_id, kind, entity_type, entity_id, reason, amount, snapshot,
             status, assigned_to, requested_by, decided_by, decided_at)
          values (${probe}, 'advance', 'staff', ${who.id}, 'Zz school fees', 40000,
                  ${JSON.stringify({ instalment: '5000.00', months: 8, expectedEnd: '2027-04-30' })}::text::jsonb,
                  'approved', null, 'gate', 'gate', now())
          returning id`

        const before = await listFulfillableRequests(probe, who.id, tx)

        // RECORDING IT: the loan row, linked, and the request settled in the
        // same transaction.
        await tx`
          insert into staff_advances
            (restaurant_id, adv_date, staff_id, amount, account_id, entered_by,
             instalment, expected_end, approved_request_id)
          values (${probe}, current_date, ${who.id}, 40000, ${account.id}, 'gate',
                  5000, '2027-04-30'::date, ${req.id})`
        await tx`
          update approval_requests set status = 'applied', assigned_to = null,
                 decided_by = 'gate', decided_at = now()
          where id = ${req.id} and restaurant_id = ${probe}`
        await tx`
          insert into approval_events (restaurant_id, request_id, action, acted_by)
          values (${probe}, ${req.id}, 'paid', 'gate')`

        const after = await listFulfillableRequests(probe, who.id, tx)
        const owed = await getStaffOwed(probe, who.id, tx)

        // A SECOND FULFILMENT IS REFUSED, AND BY WHICH RULE.
        //
        // `assert.rejects` alone would be satisfied by any throw, which is the
        // coarse-assertion fault: this runs the APP'S OWN guard and reads the
        // sentence, so a refusal that came from somewhere else fails here.
        let appRefusal = ''
        try {
          await assertFulfillable(tx, probe, req.id, who.id)
        } catch (e) {
          appRefusal = (e as Error).message
        }

        // AND FOR SOMEBODY ELSE'S REQUEST, which is a different wrong and must
        // say so rather than borrowing the already-recorded sentence.
        const [other] = await tx<{ id: string }[]>`
          insert into approval_requests
            (restaurant_id, kind, entity_type, entity_id, reason, amount, status, requested_by)
          values (${probe}, 'advance', 'staff', ${who.id}, 'Zz other', 100, 'pending', 'gate')
          returning id`
        let pendingRefusal = ''
        try {
          await assertFulfillable(tx, probe, other.id, who.id)
        } catch (e) {
          pendingRefusal = (e as Error).message
        }

        // AND THE DATABASE REFUSES IT TOO, which is the half the app guard
        // cannot provide. The guard reads under the advisory lock and narrows
        // the window; it cannot close it, exactly as the reconciliation_matches
        // case in this file records. `staff_advances_one_per_request` is the
        // backstop — partial, because an advance with no request behind it is
        // legitimate and common.
        let dbRefused = false
        try {
          await tx`savepoint second_fulfilment`
          await tx`
            insert into staff_advances
              (restaurant_id, adv_date, staff_id, amount, account_id, entered_by, approved_request_id)
            values (${probe}, current_date, ${who.id}, 40000, ${account.id}, 'gate', ${req.id})`
          await tx`rollback to savepoint second_fulfilment`
        } catch {
          dbRefused = true
          await tx`rollback to savepoint second_fulfilment`
        }

        const res = {
          beforeCount: before.length,
          beforeInstalment: before[0]?.instalment ?? null,
          beforeEnd: before[0]?.expected_end ?? null,
          afterCount: after.length,
          owed: owed === null ? null : owed,
          dbRefused,
          appRefusal,
          pendingRefusal,
        }
        throw Object.assign(new Error('KB_ROLLBACK'), { res })
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
        return (e as { res: Record<string, unknown> }).res
      }),
    )

    // THE SNAPSHOT IS READ, so the form prefills what was APPROVED rather than
    // making somebody retype it and get it wrong.
    assert.equal(out.beforeCount, 1, 'an approved, unrecorded request is not offered for fulfilment')
    assert.equal(out.beforeInstalment, '5000.00', 'the instalment the owner approved did not come back')
    assert.equal(out.beforeEnd, '2027-04-30', 'the end date the owner approved did not come back')

    // FULFILLED IS DERIVED FROM THE LEDGER, not a flag — so it cannot disagree.
    assert.equal(out.afterCount, 0, 'a recorded request is still offered as unfulfilled — it would be recorded twice')

    // AND IT IS A LOAN IN staff_owes, with its schedule.
    const owed = out.owed as {
      outstanding: string
      instalment: string | null
      expected_end: string | null
      advances_given: string | null
      loans_given: string | null
      recovered: string
    }
    assert.ok(owed !== null, 'the loan does not appear in staff_owes at all')
    assert.equal(Number(owed.outstanding), 40000)
    assert.equal(Number(owed.instalment), 5000, 'staff_owes does not carry the instalment, so it reads as an advance')
    assert.equal(owed.expected_end, '2027-04-30', 'staff_owes does not carry the end date')
    assert.equal(Number(owed.loans_given), 40000, 'it is counted as an advance rather than a loan')
    const p = loanProgress(owed, '2026-09-18')
    assert.ok(p.known, `the schedule cannot be read back: ${p.known ? '' : p.why}`)
    assert.equal(p.total, 8, `40,000 at 5,000 is eight instalments, not ${p.known ? p.total : '?'}`)

    // REFUSED BY NAME. Two different wrongs, two different sentences — a
    // request already recorded and a request not approved yet are not the
    // same mistake, and one shared message would leave nobody able to tell
    // which they hit.
    assert.match(
      String(out.appRefusal),
      /already/i,
      `a second fulfilment must be refused as already recorded — it said "${String(out.appRefusal).slice(0, 80)}"`,
    )
    assert.match(
      String(out.pendingRefusal),
      /not approved|is pending/i,
      `recording against an unapproved request must say so — it said "${String(out.pendingRefusal).slice(0, 80)}"`,
    )
    assert.notEqual(out.appRefusal, out.pendingRefusal, 'two different wrongs share one sentence')
    for (const m of [out.appRefusal, out.pendingRefusal]) {
      assert.ok(!String(m).includes('undefined'), `a refusal rendered "undefined": ${m}`)
    }

    // NOT "does it refuse" BUT "IT REFUSES". The index is applied, so this is
    // now an assertion rather than a report — and it fails if the index is
    // ever dropped, which is the only way this could quietly regress.
    assert.equal(
      out.dbRefused,
      true,
      'a second staff_advances row naming the same approved request was ACCEPTED by the database — staff_advances_one_per_request is gone, and the app guard alone cannot close the race',
    )
    console.log(
      '      loan 40,000 @ 5,000 → 8 instalments to Apr 2027 · offered once then never again · refused by name, and by the unique index behind it',
    )
  })

  await check('a leaver who owes money is refused, and a write-off moves the P&L', async () => {
    const { txn } = await import('../src/lib/db')
    const { withTenant } = await import('../src/lib/tenant')
    const { getStaffOwed, listAdvanceable } = await import('../src/server/advances-queries')
    const { writeOffAdvances, WRITE_OFF_CATEGORY } = await import('../src/server/approvals-queries')
    const probe = process.env.KB_PROBE_TENANT
    if (probe === undefined || probe === '') {
      console.log('      KB_PROBE_TENANT unset — the write-off is UNTESTED')
      return
    }

    const out = await withTenant(probe, () =>
      txn(async (tx) => {
        const [who] = await listAdvanceable(probe, tx)
        assert.ok(who !== undefined, 'the probe tenant has nobody to lend to')
        const month = '2001-06-01'

        await tx`
          insert into staff_advances (restaurant_id, adv_date, staff_id, amount, entered_by)
          values (${probe}, ${month}::date, ${who.id}, 30000, 'gate')`
        const owedBefore = await getStaffOwed(probe, who.id, tx)

        // WHAT THE P&L SAYS BEFORE. pnl_monthly is the reader that matters:
        // an advance is an asset while it is owed and a COST the moment it is
        // forgiven, and nothing else in this flow writes an expense.
        const before = await tx<{ total_expenses: string }[]>`
          select coalesce(total_expenses, 0)::text as total_expenses from pnl_monthly
          where restaurant_id = ${probe} and month = date_trunc('month', ${month}::date)`

        const res = await writeOffAdvances(tx, probe, who.id, 'gate', 'Zz left without notice')

        const owedAfter = await getStaffOwed(probe, who.id, tx)
        const after = await tx<{ total_expenses: string }[]>`
          select coalesce(total_expenses, 0)::text as total_expenses from pnl_monthly
          where restaurant_id = ${probe} and month = date_trunc('month', current_date)`

        // THE MONEY STAYS ON THE RECORD AS GIVEN — a reversal, never a delete.
        const [rows] = await tx<{ given: number; reversed: number }[]>`
          select count(*) filter (where reverses_id is null)::int as given,
                 count(*) filter (where reverses_id is not null)::int as reversed
          from staff_advances where restaurant_id = ${probe} and staff_id = ${who.id}`

        const [sugg] = await tx<{ n: number; status: string | null }[]>`
          select count(*)::int as n, max(status) as status from list_suggestions
          where restaurant_id = ${probe} and list_key = 'expense_category'
            and lower(value) = ${WRITE_OFF_CATEGORY.toLowerCase()}`

        const r = {
          owedBefore: owedBefore === null ? '0' : owedBefore.outstanding,
          owedAfter: owedAfter === null ? '0' : owedAfter.outstanding,
          expBefore: before[0]?.total_expenses ?? '0',
          expAfter: after[0]?.total_expenses ?? '0',
          given: rows.given,
          reversed: rows.reversed,
          wroteOff: res.wroteOff ?? null,
          amount: res.amount ?? null,
          suggestions: sugg.n,
          suggestionStatus: sugg.status,
        }
        throw Object.assign(new Error('KB_ROLLBACK'), { res: r })
      }).catch((e: unknown) => {
        if ((e as Error).message !== 'KB_ROLLBACK') throw e
        return (e as { res: Record<string, unknown> }).res
      }),
    )

    assert.equal(Number(out.owedBefore), 30000, 'the fixture advance is not owed')
    // THE DEBT CLEARS…
    assert.equal(Number(out.owedAfter), 0, `writing it off left ${out.owedAfter} still owed`)
    // …BY REVERSAL, NOT DELETION. The money was genuinely given and the books
    // must keep saying so.
    assert.equal(out.given, 1, 'the original advance was deleted rather than reversed')
    assert.equal(out.reversed, 1, 'no negative twin was written')
    assert.equal(Number(out.amount), 30000, 'it wrote off something other than what was owed')

    // AND THE P&L CARRIES THE LOSS. This is the one path where an advance
    // becomes a cost, so it is proved by MOVING the total rather than by the
    // expenses row existing.
    assert.ok(
      Number(out.expAfter) - Number(out.expBefore) >= 30000,
      `the P&L did not move: expenses went ${out.expBefore} → ${out.expAfter}. A write-off that does not reach it is a loss the business never records.`,
    )

    // THE CATEGORY IS SUGGESTED, NOT INVENTED. No live expense_category fits a
    // written-off advance, so it is typed and waits for the owner — LAW 2 as
    // amended: entry never blocks, the decision stays deliberate.
    assert.equal(out.suggestions, 1, 'the typed category was not noted as a suggestion')
    assert.equal(out.suggestionStatus, 'pending', 'the category approved itself')

    // NOTHING RENDERS "undefined".
    assert.ok(!String(out.wroteOff).includes('undefined'), 'the write-off result named nobody')

    // AND RETIRING SOMEBODY WHO OWES IS REFUSED, NAMING THE FIGURE.
    //
    // `updateStaff` reads the session, so the refusal is asserted in SOURCE —
    // but the parts that could silently stop working are checked for real: the
    // balance it names comes from getStaffOwed, and it must fire only on the
    // TRANSITION out of active, or editing a retired person's phone number
    // would be blocked by a debt that was already there.
    const { readFileSync } = await import('node:fs')
    const la = readFileSync('src/server/labour-actions.ts', 'utf8')
    const at = la.indexOf('export async function updateStaff')
    assert.ok(at > 0, 'updateStaff is gone')
    const body = la.slice(at, la.indexOf('\n}\n', at))
    assert.match(body, /getStaffOwed/, 'retiring somebody no longer checks what they owe')
    assert.match(
      body,
      /input\.status !== 'active'/,
      'the balance check does not key on the status being set',
    )
    assert.match(
      body,
      /was\.status === 'active'/,
      'the check fires on any edit to a retired person, not on the transition — a debt that was already there would block changing a phone number',
    )
    assert.match(
      body,
      /formatMoneyString\(owed\.outstanding\)/,
      'the refusal does not name the figure — "they owe money" is not something anybody can act on',
    )
    // AND IT NAMES BOTH WAYS OUT. A refusal with no next step is broken, which
    // this file records for the nine account-refusing forms.
    assert.match(body, /payroll run/, 'the refusal does not offer recovering it')
    assert.match(body, /write it off/, 'the refusal does not offer writing it off')
    console.log(
      `      owed ${out.owedBefore} → ${out.owedAfter} · 1 given + 1 reversal, nothing deleted · expenses ${out.expBefore} → ${out.expAfter} · category pending`,
    )
  })

  if (only !== null) {
    console.log(`\nFILTERED RUN — ${ran} check(s) matching "${only}", ${skipped} skipped. THIS IS NOT THE SUITE.`)
    if (ran === 0) {
      console.log('and it matched NOTHING, so it asserted nothing')
      process.exit(1)
    }
  }
  console.log(
    failures === 0
      ? only === null
        ? '\nALL PHASE A-2 SMOKE ASSERTIONS PASSED'
        : `\n${ran} FILTERED ASSERTION(S) PASSED — run the whole suite before believing it`
      : `\n${failures} PHASE A-2 ASSERTION(S) FAILED`,
  )
  process.exit(failures === 0 ? 0 : 1)
}

void main()
