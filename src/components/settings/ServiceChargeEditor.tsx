'use client'

// What happens to the service charge - asked ONCE, by the owner.
//
// NOTHING IS PRESELECTED while it is undecided. A picked radio is an answer,
// and until somebody gives one the figures stay exactly as they were and the
// screens say the question is open.
//
// THE WARNING IS BEFORE THE SAVE: the sales figure is worked out live, so the
// answer applies to every month already recorded, not only to the ones to
// come. That keeps months comparable - and it means a profit and loss already
// shown to somebody reads differently afterwards.

import { useState } from 'react'
import { useRouter } from 'next/navigation'
import { saveServiceChargeTreatment } from '@/server/service-charge-actions'
import { toast } from '@/components/Toasts'
import Honesty from '@/components/Honesty'
import SaveAck from '@/components/SaveAck'
import { btnCls, cardCls, sectionHeadCls } from '@/components/ui'
import { formatMoneyString } from '@/lib/money'
import {
  SERVICE_CHARGE_LABEL,
  SERVICE_CHARGE_MEANS,
  SERVICE_CHARGE_TREATMENTS,
  type ServiceChargeTreatment,
} from '@/lib/service-charge'

export default function ServiceChargeEditor({
  current,
  collected,
  isOwner,
}: {
  current: ServiceChargeTreatment | null
  /** every rupee of service charge on recorded bills, from staff_fund_balance */
  collected: string
  isOwner: boolean
}) {
  const router = useRouter()
  const [pick, setPick] = useState<ServiceChargeTreatment | null>(current)
  const [confirming, setConfirming] = useState(false)
  const [busy, setBusy] = useState(false)
  const [error, setError] = useState<string | null>(null)
  const [ack, setAck] = useState<{ headline: string; sub: string } | null>(null)

  const changed = pick !== null && pick !== current
  const amount = formatMoneyString(collected)

  async function save() {
    if (pick === null) return
    setBusy(true)
    setError(null)
    try {
      const res = await saveServiceChargeTreatment(pick)
      if (res.ok) {
        setAck({
          headline: `Service charge: ${res.label.toLowerCase()}`,
          sub:
            res.treatment === 'staff'
              ? `${amount} of service charge is now left out of sales on every month, and stays in the staff fund as owed to staff.`
              : `${amount} of service charge now stays inside sales on every month, and the staff fund no longer counts it as owed to staff.`,
        })
        toast(`Saved — service charge is ${res.label.toLowerCase()}`)
        setConfirming(false)
        router.refresh()
      } else setError(res.error)
    } catch {
      setError('Could not reach the server — nothing was changed.')
    } finally {
      setBusy(false)
    }
  }

  return (
    <section className={cardCls}>
      {ack !== null && (
        <div className="mb-3">
          <SaveAck headline={ack.headline} sub={ack.sub} onDismiss={() => setAck(null)} />
        </div>
      )}
      <div className="flex items-baseline justify-between gap-3">
        <h2 className={sectionHeadCls}>Service charge</h2>
        <span className="font-mono text-[11px] text-stone-400">settings</span>
      </div>
      <p className="mt-1 text-sm text-stone-600">
        Where the service charge on a bill goes decides whether it is sales. It is asked once, so that
        every month is counted the same way.
      </p>

      {current === null && (
        <div className="mt-3">
          <Honesty verdict="not set yet">
            Nobody has said what happens to the service charge, so nothing has been changed: {amount} of it
            is still inside the sales figure, and the staff fund still counts it as owed to staff. Both
            cannot be right — choose one.
          </Honesty>
        </div>
      )}

      <fieldset className="mt-3 space-y-2" disabled={!isOwner || busy}>
        <legend className="sr-only">What happens to the service charge</legend>
        {SERVICE_CHARGE_TREATMENTS.map((t) => (
          <label
            key={t}
            className={`flex cursor-pointer gap-3 rounded-xl border px-3 py-2.5 ${pick === t ? 'border-emerald-700 bg-field' : 'border-rule bg-paper'}`}
          >
            <input
              type="radio"
              name="service-charge-treatment"
              value={t}
              checked={pick === t}
              onChange={() => {
                setPick(t)
                setConfirming(false)
              }}
              className="mt-1"
            />
            <span>
              <span className="block text-sm font-semibold text-stone-900">
                {SERVICE_CHARGE_LABEL[t]}
                {current === t && <span className="ml-2 text-xs font-normal text-stone-500">current</span>}
              </span>
              <span className="mt-0.5 block text-sm text-stone-600">{SERVICE_CHARGE_MEANS[t]}</span>
            </span>
          </label>
        ))}
      </fieldset>

      {!isOwner && (
        <p className="mt-2 text-xs text-stone-500">Only an owner can set this — it changes what the sales figure means.</p>
      )}

      {isOwner && changed && !confirming && (
        <div className="mt-3">
          <button type="button" className={btnCls} onClick={() => setConfirming(true)}>
            Review the change
          </button>
        </div>
      )}

      {isOwner && changed && confirming && pick !== null && (
        <div className="mt-3 space-y-3">
          <Honesty level="alarm" verdict="applies to every month">
            This is worked out live, so it applies to every month already recorded, not only to the ones to
            come. A profit and loss somebody has already seen will read differently afterwards. The nightly
            cash count does not change — the drawer holds what guests paid either way.
          </Honesty>
          <div className="flex flex-wrap items-center gap-3">
            <button type="button" className={btnCls} disabled={busy} onClick={save}>
              {busy ? 'Saving…' : `Yes — ${SERVICE_CHARGE_LABEL[pick].toLowerCase()}`}
            </button>
            <button
              type="button"
              className="text-sm text-stone-600 underline"
              disabled={busy}
              onClick={() => {
                setConfirming(false)
                setPick(current)
              }}
            >
              No, leave it
            </button>
          </div>
        </div>
      )}

      {error !== null && <p className="mt-2 text-sm text-red-700">{error}</p>}
    </section>
  )
}
