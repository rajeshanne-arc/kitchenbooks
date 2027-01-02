// WHAT HAPPENS TO THE SERVICE CHARGE - one owner setting, three states.
//
//   'staff'   passed on to staff. Not sales: it comes out of the sales figure
//             and stays in the staff fund as money owed to them.
//   'income'  kept by the restaurant. It stays inside sales and the staff fund
//             stops counting it.
//   null      NOBODY HAS DECIDED. Every figure stays what it was before the
//             setting existed, and the screens say it has not been set.
//
// There is deliberately NO DEFAULT. A default here would be an answer nobody
// gave - the issues.session = 'Morning' fault - on a number that decides what
// "sales" means. Anything that is not exactly one of the two words reads as
// undecided, never as one of them.
//
// IT IS A SETTING BECAUSE IT IS A FACT, NOT A PREFERENCE: a restaurant either
// hands the charge to its staff or it does not, and the two are different
// businesses. It is asked once, not per report, because a month counted one
// way beside a month counted the other cannot be compared.
//
// The arithmetic lives in the views (pnl_monthly, staff_fund_balance). This
// file only narrows the stored word and carries the sentences.

export const SERVICE_CHARGE_KEY = 'service_charge_treatment'

export const SERVICE_CHARGE_TREATMENTS = ['staff', 'income'] as const
export type ServiceChargeTreatment = (typeof SERVICE_CHARGE_TREATMENTS)[number]

export function readServiceChargeTreatment(raw: string | null | undefined): ServiceChargeTreatment | null {
  return raw === 'staff' || raw === 'income' ? raw : null
}

export const SERVICE_CHARGE_LABEL: Record<ServiceChargeTreatment, string> = {
  staff: 'Passed on to staff',
  income: 'Kept by the restaurant',
}

export const SERVICE_CHARGE_MEANS: Record<ServiceChargeTreatment, string> = {
  staff:
    'It is not the restaurant’s money, so it is left out of sales and held in the staff fund as owed to staff until it is handed over.',
  income:
    'It is the restaurant’s income, so it stays inside sales and the staff fund no longer counts it as owed to staff.',
}
