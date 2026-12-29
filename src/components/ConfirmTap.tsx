'use client'

// A SECOND TAP BEFORE A VOID. A void is traceable - it writes a reversal and
// both rows stay - but it cannot be taken back: the only way to undo one is to
// enter the thing again. Eight lists voided on a single tap, on a phone, in a
// row where the button sits under a thumb. The bill, the issue, the store loss
// and the vendor return already asked first; these now do too, in place, so
// the question appears where the finger already is.
//
// It asks in the row rather than in a dialog because the row is the subject:
// the amount and the name being voided are right beside the question.

import { useState } from 'react'

export default function ConfirmTap({
  onConfirm,
  disabled = false,
  busy = false,
  className,
  label = 'Void',
  ask = 'Void this entry?',
  yes = 'Yes, void',
}: {
  onConfirm: () => void | Promise<void>
  disabled?: boolean
  busy?: boolean
  className?: string
  label?: string
  ask?: string
  yes?: string
}) {
  const [armed, setArmed] = useState(false)
  if (!armed) {
    return (
      <button type="button" onClick={() => setArmed(true)} disabled={disabled} className={className}>
        {busy ? '…' : label}
      </button>
    )
  }
  return (
    <span role="group" aria-label={ask} className="inline-flex flex-wrap items-center justify-end gap-1.5 text-xs">
      <span className="text-stone-700">{ask}</span>
      <button
        type="button"
        disabled={disabled}
        onClick={() => {
          setArmed(false)
          void onConfirm()
        }}
        className="min-h-8 rounded-lg bg-red-700 px-2.5 py-1 font-semibold text-white hover:bg-red-800 disabled:opacity-50"
      >
        {yes}
      </button>
      <button
        type="button"
        onClick={() => setArmed(false)}
        className="min-h-8 rounded-lg border border-stone-200 px-2.5 py-1 font-medium text-stone-600 hover:border-stone-300"
      >
        No
      </button>
    </span>
  )
}
