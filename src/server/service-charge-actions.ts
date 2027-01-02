'use server'

// The one setting that decides whether the service charge is SALES.
//
// Owner only, and checked here: a server action is a public endpoint, and this
// one changes what the sales figure means on every month already recorded -
// pnl_monthly and staff_fund_balance read the setting live, so history moves
// with it. That is what keeps months comparable, and it is said on the screen
// before the save.

import { txn } from '@/lib/db'
import { getRestaurant } from '@/server/queries'
import { getSessionUser } from '@/server/current-user'
import { SERVICE_CHARGE_KEY, SERVICE_CHARGE_LABEL, readServiceChargeTreatment } from '@/lib/service-charge'

// NOT exported: a 'use server' file may only export async functions.
class ServiceChargeError extends Error {}

function fail(e: unknown): { ok: false; error: string } {
  if (e instanceof ServiceChargeError) return { ok: false, error: e.message }
  console.error('service charge setting failed', e)
  return { ok: false, error: 'Failed — nothing was changed.' }
}

/** @scope not-a-figure */
export async function saveServiceChargeTreatment(
  raw: string,
): Promise<{ ok: true; treatment: 'staff' | 'income'; label: string } | { ok: false; error: string }> {
  try {
    const user = await getSessionUser()
    if (!user) throw new ServiceChargeError('Sign in again — the session has expired')
    if (user.role !== 'owner') {
      throw new ServiceChargeError('Only an owner can say what happens to the service charge — ask them')
    }
    // Two words or a refusal. There is no way to save "undecided": undecided
    // is the ABSENCE of an answer, and it cannot be chosen back into.
    const treatment = readServiceChargeTreatment(raw)
    if (treatment === null) {
      throw new ServiceChargeError('Choose one: passed on to staff, or kept by the restaurant')
    }
    const restaurant = await getRestaurant()
    const rid = restaurant.id
    await txn(async (tx) => {
      await tx`select pg_advisory_xact_lock(hashtextextended('kitchenbooks:save:' || ${rid}, 0))`
      await tx`
        insert into settings (restaurant_id, key, value)
        values (${rid}, ${SERVICE_CHARGE_KEY}, ${treatment})
        on conflict (restaurant_id, key) do update set value = excluded.value`
    })
    return { ok: true, treatment, label: SERVICE_CHARGE_LABEL[treatment] }
  } catch (e) {
    return fail(e)
  }
}
