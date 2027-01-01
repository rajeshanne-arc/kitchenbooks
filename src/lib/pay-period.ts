// PAYROLL RUNS ARE WHOLE CALENDAR MONTHS. Thrayam's ruling (1 Jan 2027): salary
// is generated once a month; advances and loans are recovered on that monthly
// sheet; daily workers are casual labour, not payroll; a weekly off is paid.
//
// A run for any other span was possible and was the only way to get payroll
// wrong by picking dates: two overlapping half-months, a month paid in two
// pieces, a period drawn round three days. Somebody leaving mid-month needs no
// special period - they are paid for the days marked, out of that month's days.
//
// Pure, so it can be asserted by value and used on both sides of the wire.

const YM = /^(\d{4})-(\d{2})$/
const YMD = /^(\d{4})-(\d{2})-(\d{2})$/

/** First and last day of a month given as YYYY-MM, or null when it is not one. */
export function monthBounds(ym: string): { from: string; to: string } | null {
  const m = YM.exec(ym)
  if (!m) return null
  const y = Number(m[1])
  const mo = Number(m[2])
  if (mo < 1 || mo > 12 || y < 2000 || y > 2100) return null
  // day 0 of the NEXT month is the last day of this one; UTC so no timezone
  // can move the answer across midnight
  const last = new Date(Date.UTC(y, mo, 0)).getUTCDate()
  return { from: `${m[1]}-${m[2]}-01`, to: `${m[1]}-${m[2]}-${String(last).padStart(2, '0')}` }
}

/** True only when from..to is exactly the 1st to the last day of ONE month. */
export function isWholeMonth(from: string, to: string): boolean {
  if (!YMD.test(from) || !YMD.test(to)) return false
  const b = monthBounds(from.slice(0, 7))
  return b !== null && b.from === from && b.to === to
}
