'use client'

// You only see what you can open — the links come from the same role
// matrix the proxy enforces. The name on the key is always visible, with
// the way out beside it.

import Link from 'next/link'
import { usePathname, useRouter } from 'next/navigation'
import { navFor, type Role } from '@/lib/roles'
import { LangToggle } from '@/components/useLang'
import { logout } from '@/server/auth-actions'

export type NavUser = { username: string; displayName: string; role: Role }

export default function TopNav({ user }: { user: NavUser | null }) {
  const pathname = usePathname()
  const router = useRouter()

  async function onLogout() {
    try {
      await logout()
    } finally {
      router.push('/login')
      router.refresh()
    }
  }

  const links = user === null ? [] : navFor(user.role)
  // ON A PHONE THE LINKS GET A ROW OF THEIR OWN once there are more than two.
  // Sharing one 375px row with the logo, the language toggle and the sign-out
  // left an owner 168px for six links: half of them were scrolled out of sight
  // with nothing to say they existed. A role with one group keeps one row.
  const wraps = links.length > 2

  return (
    <header className="sticky top-0 z-40 border-b border-rule bg-cell/95 backdrop-blur">
      <div
        className={`mx-auto flex max-w-4xl items-center justify-between gap-x-2 px-4 sm:h-12 sm:flex-nowrap sm:px-6 ${
          wraps ? 'min-h-12 flex-wrap' : 'h-12'
        }`}
      >
        <Link
          href="/"
          className="shrink-0 font-display text-[15px] font-bold tracking-[-0.02em] text-emerald-800"
        >
          KB
        </Link>
        {user !== null && (
          <>
            <nav
              aria-label="Sections"
              className={`flex min-w-0 gap-0.5 overflow-x-auto whitespace-nowrap sm:order-none sm:w-auto sm:flex-1 sm:justify-start sm:gap-1 sm:pb-0 ${
                wraps ? 'order-last w-full justify-between pb-1' : 'flex-1'
              }`}
            >
              {links.map((l) => {
                const active = l.activePrefixes.some((p) => pathname === p || pathname.startsWith(`${p}/`))
                return (
                  <Link
                    key={l.href}
                    href={l.href}
                    className={`inline-flex min-h-[40px] items-center rounded-lg px-1.5 text-[13px] font-medium transition-colors sm:px-2.5 sm:text-sm ${
                      active ? 'bg-emerald-700 text-white' : 'text-stone-600 hover:bg-stone-100'
                    }`}
                  >
                    {l.label}
                  </Link>
                )
              })}
            </nav>
            {wraps && <span className="flex-1 sm:hidden" />}
            <LangToggle />
            <button
              type="button"
              onClick={() => void onLogout()}
              title={`Signed in as ${user.displayName} (${user.role}) — sign out`}
              className="shrink-0 rounded-lg border border-stone-200 px-2 py-1 text-[11px] font-medium text-stone-500 hover:border-stone-300 hover:text-stone-800"
            >
              {user.username} ⏻
            </button>
          </>
        )}
      </div>
    </header>
  )
}
