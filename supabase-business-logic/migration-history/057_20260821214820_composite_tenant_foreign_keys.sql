-- 0055: a foreign key is not a tenant check — so make it one.
--
-- FOUND WHILE BUILDING storage locations: an FK check runs as the table
-- OWNER, so it is not filtered by the row-level policy. A uuid from
-- another tenant satisfies the constraint, and one restaurant's item
-- lands on another restaurant's shelf. The row itself passes RLS —
-- its restaurant_id is correct — while pointing somewhere it must not.
--
-- THE EXPOSURE IS NOT ONE COLUMN: 99 foreign keys across 51 tables
-- point at tenant-scoped parents. Fixing them in application code means
-- 99 places to remember, and the whole RLS argument applies again —
-- discipline is not a backstop.
--
-- THE FIX: reference (restaurant_id, id) instead of (id). A foreign
-- uuid then cannot satisfy the constraint, because the pair does not
-- exist in the parent. Structural, not remembered.
--
-- MATCH SIMPLE (the default) means a NULL child column skips the check
-- entirely, which is exactly right for optional references like
-- storage_location_id and reverses_id. restaurant_id is NOT NULL
-- everywhere, so the pair can never be half-null.
--
-- ON DELETE behaviour is read from the existing constraint and
-- reproduced — pos_lines -> pos_orders is CASCADE and must stay so.

do $$
declare rec record; n int := 0; del text;
begin
  -- every parent needs (restaurant_id, id) unique to be referenced
  for rec in
    select distinct pl.relname as parent
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype = 'f' and ns.nspname = 'public'
      and pl.relname <> 'restaurants'
      and exists (select 1 from information_schema.columns x
                  where x.table_name = cl.relname and x.column_name = 'restaurant_id')
      and exists (select 1 from information_schema.columns y
                  where y.table_name = pl.relname and y.column_name = 'restaurant_id')
  loop
    begin
      execute format('alter table public.%I add constraint %I unique (restaurant_id, id)',
                     rec.parent, rec.parent || '_tenant_uq');
    exception when duplicate_table or duplicate_object then null;
    end;
  end loop;

  -- rebuild each FK as a composite on (restaurant_id, <col>)
  for rec in
    select c.conname, cl.relname as child, pl.relname as parent,
           (select attname from pg_attribute
             where attrelid = cl.oid and attnum = c.conkey[1]) as child_col,
           c.confdeltype
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype = 'f' and ns.nspname = 'public'
      and pl.relname <> 'restaurants'
      and array_length(c.conkey, 1) = 1
      and exists (select 1 from information_schema.columns x
                  where x.table_name = cl.relname and x.column_name = 'restaurant_id')
      and exists (select 1 from information_schema.columns y
                  where y.table_name = pl.relname and y.column_name = 'restaurant_id')
  loop
    del := case rec.confdeltype
             when 'c' then ' on delete cascade'
             when 'n' then ' on delete set null'
             when 'r' then ' on delete restrict'
             else '' end;
    execute format('alter table public.%I drop constraint %I', rec.child, rec.conname);
    execute format(
      'alter table public.%I add constraint %I foreign key (restaurant_id, %I) '
      'references public.%I (restaurant_id, id)%s',
      rec.child, rec.conname, rec.child_col, rec.parent, del);
    n := n + 1;
  end loop;
  raise notice 'rebuilt % foreign keys as composite tenant keys', n;
end $$;
