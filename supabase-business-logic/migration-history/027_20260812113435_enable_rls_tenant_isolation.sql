-- 0024: row-level security on every tenant table.
--
-- The policy reads a session variable the app sets per transaction:
--   set local app.restaurant_id = '<uuid>'
-- LOCAL is load-bearing — Supavisor runs transaction mode, so a plain
-- SET rides the connection back into the pool and reaches whoever draws
-- it next. The app filters AND the database enforces; neither is
-- trusted alone, and a query that forgets its WHERE now returns nothing
-- instead of everything.
--
-- EXCLUDED, deliberately: categories, units, starter_library are global
-- reference data shared by every tenant and carry no restaurant_id.
-- restaurants itself is filtered on id, not restaurant_id.
--
-- Views are NOT policy-bearing in Postgres — they run with the
-- privileges of their owner and inherit the base tables' RLS only when
-- security_invoker is set. Set it, or every view would be a hole
-- straight through this.

do $$
declare t text;
begin
  for t in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    join information_schema.columns col
      on col.table_schema = 'public' and col.table_name = c.relname
     and col.column_name = 'restaurant_id'
    where n.nspname = 'public' and c.relkind = 'r'
    group by c.relname
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format(
      'create policy tenant_isolation on public.%I using '
      '(restaurant_id = current_setting(''app.restaurant_id'', true)::uuid) '
      'with check (restaurant_id = current_setting(''app.restaurant_id'', true)::uuid)', t);
  end loop;
end $$;

-- restaurants keys on id, not restaurant_id
alter table restaurants enable row level security;
alter table restaurants force row level security;
create policy tenant_isolation on restaurants using
  (id = current_setting('app.restaurant_id', true)::uuid);

-- doc_sequences and expense_category_kinds carry the tenant but the loop
-- above only catches tables with the column; confirm they were included
-- by the verification query that follows this migration.

-- every view must inherit the base tables' RLS rather than run as owner
do $$
declare v text;
begin
  for v in select table_name from information_schema.views
           where table_schema = 'public'
  loop
    execute format('alter view public.%I set (security_invoker = on)', v);
  end loop;
end $$;

alter role kb_app nobypassrls;
