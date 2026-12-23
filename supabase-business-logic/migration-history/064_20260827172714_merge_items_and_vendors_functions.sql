-- 0062: the merge itself.
--
-- SECURITY DEFINER, and here is why it must be. Repointing history means
-- updating purchase_lines.item_id, issue_lines.item_id and eleven more —
-- columns kb_app deliberately cannot update, because a general grant
-- there would let any code rewrite what a bill was for. A narrow definer
-- function is the same trade as tenant_for_username: one guarded
-- operation instead of a standing privilege.
--
-- THE GUARDS RUN INSIDE THIS FUNCTION, not in the app. A check that
-- passed when the request was made has not passed when it is approved —
-- a bill can land against the closing item in between. Same lesson as
-- the purchase-order freeze re-reading its status under a lock.
--
-- Both rows are locked FOR UPDATE before anything is counted.

create function merge_items(p_from uuid, p_to uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'an item cannot be merged into itself'; end if;

  select * into f from items where id = p_from and restaurant_id = tenant for update;
  select * into t from items where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the item being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving item does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving item % is not active', t.code; end if;

  -- UNITS: merging kg into pcs would silently corrupt every quantity in
  -- thirteen tables at once. Refused, never warned.
  if f.purchase_unit <> t.purchase_unit or f.stock_unit <> t.stock_unit then
    raise exception 'units differ: % is %/%s, % is %/%s',
      f.code, f.purchase_unit, f.stock_unit, t.code, t.purchase_unit, t.stock_unit; end if;

  -- RECIPES: the case R365 refuses over. A recipe holding both would end
  -- up with two lines of one ingredient.
  if exists (select 1 from recipe_lines a join recipe_lines b on b.recipe_id = a.recipe_id
             where a.component_item_id = p_from and b.component_item_id = p_to) then
    raise exception 'a recipe uses both % and % — remove one line first', f.code, t.code; end if;

  -- POS: the same failure one layer up.
  if exists (select 1 from pos_item_map a join pos_item_map b on b.pos_item_id = a.pos_item_id
             where a.item_id = p_from and b.item_id = p_to) then
    raise exception 'a POS item maps to both % and %', f.code, t.code; end if;

  -- repoint every reference, discovered from the schema
  for rec in
    select cl.relname as tbl,
           (select attname from pg_attribute
             where attrelid = cl.oid and attnum = c.conkey[array_length(c.conkey,1)]) as col
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype='f' and ns.nspname='public' and pl.relname='items'
      and cl.relname <> 'items'
  loop
    execute format('update public.%I set %I = $1 where %I = $2', rec.tbl, rec.col, rec.col)
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then moved := moved || jsonb_build_object(rec.tbl, cnt); end if;
  end loop;

  update items set status = 'merged', merged_into = p_to where id = p_from;

  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved);
end $$;

create function merge_vendors(p_from uuid, p_to uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'a vendor cannot be merged into itself'; end if;

  select * into f from vendors where id = p_from and restaurant_id = tenant for update;
  select * into t from vendors where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the vendor being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving vendor does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving vendor % is not active', t.code; end if;

  -- A vendor has no units and no composition, only transactions — which
  -- is exactly why Restaurant365 merges vendors while refusing items.
  for rec in
    select cl.relname as tbl,
           (select attname from pg_attribute
             where attrelid = cl.oid and attnum = c.conkey[array_length(c.conkey,1)]) as col
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype='f' and ns.nspname='public' and pl.relname='vendors'
      and cl.relname <> 'vendors'
  loop
    execute format('update public.%I set %I = $1 where %I = $2', rec.tbl, rec.col, rec.col)
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then moved := moved || jsonb_build_object(rec.tbl, cnt); end if;
  end loop;

  -- opening balances are a fact about a party, so they add
  update vendors set opening_balance = coalesce(t.opening_balance,0) + coalesce(f.opening_balance,0)
   where id = p_to;
  update vendors set status = 'merged', merged_into = p_to, opening_balance = 0
   where id = p_from;

  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved);
end $$;

revoke all on function merge_items(uuid, uuid) from public, anon, authenticated, service_role;
revoke all on function merge_vendors(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function merge_items(uuid, uuid) to kb_app;
grant execute on function merge_vendors(uuid, uuid) to kb_app;
