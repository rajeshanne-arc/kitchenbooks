# Supabase business logic — snapshot of the production database structure

Extracted read-only from Supabase project `xvnreydzveicnzmhkire` (PostgreSQL 17.6)
on 2026-12-23. This folder is a copy of what the database **is**, so the tables,
views, functions, security policies and grants can be rebuilt without starting
from scratch.

## What this is, and what it is not

| | |
|---|---|
| **Is** | The complete structure and logic of the `public` schema: 77 tables, 88 views, 8 functions, 74 row-level-security policies, 142 indexes, 399 constraints, 6 sequences and every grant. |
| **Is not** | A backup. It contains **no data**: no bills, payments, stock, staff, users or sales. It also holds no passwords, no Supabase Auth state, no Storage objects and no platform settings. |

If the schema is damaged, this restores the structure. If the **data** is lost,
nothing here brings it back. A separate data backup is still needed.

## Files

| Path | What it is |
|---|---|
| `schema.sql` | The source of truth. A `pg_dump` (schema only) of `public`. Rebuilding from this was verified to match production. |
| `migration-history/` | The 84 migrations recorded in `supabase_migrations.schema_migrations`, in order. A record of **why** things changed. Not sufficient on its own (see Known gaps). |
| `restore/blank-postgres-prelude.sql` | Roles and schemas a plain PostgreSQL needs before `schema.sql` will load. Not needed when restoring into a Supabase project. |
| `restore/reorder_due.view.sql` | The one view no migration creates, on its own for convenience. It is also inside `schema.sql`. |
| `verify/fingerprint.sql` | Catalogue-only queries (no table data) that describe a database as sorted text lines. |
| `verify/production-fingerprint.txt` | The output of those queries on production at extraction time (4,540 lines). |
| `verify/roles-and-platform.txt` | Roles, memberships, role settings, event triggers and schemas at extraction time. No password hashes. |

## Rebuilding into a plain PostgreSQL 17 (for testing)

```sh
createdb kb
psql -d kb -v ON_ERROR_STOP=1 -f restore/blank-postgres-prelude.sql
grep -v supabase_vault schema.sql | psql -d kb
```

Ten errors about schema `vault` are expected: they are grants on the Supabase
Vault extension, which a stock PostgreSQL does not have.

## Checking a rebuild against production

```sh
psql -d kb -X -q -f verify/fingerprint.sql | sort > rebuilt.txt
sort verify/production-fingerprint.txt | diff - rebuilt.txt
```

Expected differences on a plain PostgreSQL (17 lines), all platform-related:

- `supabase_vault` is absent.
- Schema `public` is owned by `postgres` instead of `pg_database_owner`, which
  changes the grantor shown on the schema grants.
- Views `section_consumption_daily` and `vendor_statement` show one column alias
  differently after a dump and restore. Their output columns are identical.

Anything else is a real difference.

## Known gaps in the migration history

Replaying `migration-history/` alone does not reproduce production:

1. Migrations 011 and 013 `create view` `pnl_monthly` and `dish_costs`, which
   earlier migrations already created. They were dropped in production outside
   the recorded history. Replay needs `drop view pnl_monthly` before 011 and
   `drop view dish_costs` before 013.
2. View `reorder_due` is created by no migration.
3. Roles `kb_app` and `kitchenbooks_local` are created by no migration, and 18
   early `kb_app` grants (on `items`, `vendors`, `purchases`, `purchase_lines`,
   `payments`, `vendor_dues` and others), schema usage and one default privilege
   were applied outside it.

With items 1 to 3 supplied, the replay matches production. Use `schema.sql` for
any restore; use the history to understand intent.

## Other facts recorded at extraction

- `kitchenbooks_local` is a login role that is a member of `kb_app` and inherits
  its privileges. It owns nothing and has no grants of its own.
- Four tables have no primary key: `course_targets`, `doc_sequences`,
  `expense_category_kinds`, `settings`. Each has a unique constraint over
  NOT NULL columns.
- 24 migrations contain data statements (seed lists, settings, sections, the
  probe tenant, partner commission rates). They were scanned for password
  hashes, keys, emails and phone numbers; none were found.

## Keeping it current

This is a photograph taken on the date above. It goes stale with the next
migration. Re-extract after schema changes, or the copy here will describe a
database that no longer exists.
