import BooksNav from '@/components/BooksNav'
import { BOOKS } from '@/lib/books'
import { canAccess } from '@/lib/roles'
import { getSessionUser } from '@/server/current-user'

// LAW 1 applies to this strip like every other: a role never sees a book it
// cannot open. One screen under here can admit a role the rest do not (the
// chef on the POS mapping queue), so the list is filtered per reader.
export default async function StoreBooksLayout({ children }: { children: React.ReactNode }) {
  const user = await getSessionUser()
  const views = user ? BOOKS.store.filter((v) => canAccess(user.role, v.href)) : []
  return (
    <>
      <BooksNav views={views} />
      {children}
    </>
  )
}
