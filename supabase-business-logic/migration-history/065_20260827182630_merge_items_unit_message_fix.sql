-- 0063: my format string. plpgsql raise uses % alone as the placeholder,
-- so the 's' I wrote after the second % was literal — "pcs/pcss".
-- Cosmetic, but this message is only ever seen when the world moved
-- between preview and apply, which is exactly the moment somebody is
-- reading it carefully.

create or replace function merge_items(p_from uuid, p_to uuid)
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

  if f.purchase_unit <> t.purchase_unit or f.stock_unit <> t.stock_unit then
    raise exception 'units differ: % is % / %, but % is % / %',
      f.code, f.purchase_unit, f.stock_unit,
      t.code, t.purchase_unit, t.stock_unit; end if;

  if exists (select 1 from recipe_lines a join recipe_lines b on b.recipe_id = a.recipe_id
             where a.component_item_id = p_from and b.component_item_id = p_to) then
    raise exception 'a recipe uses both % and % — remove one line first', f.code, t.code; end if;

  if exists (select 1 from pos_item_map a join pos_item_map b on b.pos_item_id = a.pos_item_id
             where a.item_id = p_from and b.item_id = p_to) then
    raise exception 'a POS item maps to both % and %', f.code, t.code; end if;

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

revoke all on function merge_items(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function merge_items(uuid, uuid) to kb_app;
