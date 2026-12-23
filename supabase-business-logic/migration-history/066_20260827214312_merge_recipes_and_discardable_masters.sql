-- 0064: recipes merge, and five more masters become discardable.
--
-- A REFINEMENT OF MY OWN RULE, and Claude Code found it. For ITEMS,
-- "derive the repoint set from pg_constraint, never a list" is right,
-- because every one of the thirteen references means the same thing:
-- this row is ABOUT that item.
-- For RECIPES it is wrong, and wrong quietly. Nine columns point here
-- and two must never move:
--   recipe_lines.recipe_id OWNS a line. Repointing it drags the closed
--     card's ingredients into a survivor that already has a complete
--     one — every ingredient twice, and a batch cost silently doubled.
--   dish_cost_snapshots.recipe_id is a PHOTOGRAPH. Live costs do not
--     rewrite photographs; that is the whole point of taking one.
-- So the seven repoint targets are a literal list, and the rule gains
-- its real form: DERIVE WHEN EVERY REFERENCE MEANS THE SAME THING;
-- ENUMERATE WHEN THEY DO NOT. The tell is ownership — a column that
-- says "belongs to" must not be repointed by a loop that assumes
-- "refers to".

alter table recipes add column merged_into uuid;
alter table recipes add constraint recipes_merged_into_fk
  foreign key (restaurant_id, merged_into) references recipes (restaurant_id, id);

do $$
declare t text;
begin
  for t in select unnest(array['recipes','money_accounts','meters',
                               'storage_locations','list_options'])
  loop
    execute format('alter table public.%I drop constraint if exists %I', t, t||'_status_check');
    execute format($f$alter table public.%I add constraint %I
      check (status in ('active','inactive','merged','discarded'))$f$, t, t||'_status_check');
  end loop;
end $$;

grant update (merged_into, status) on recipes to kb_app;
grant update (status) on money_accounts, meters, storage_locations, list_options to kb_app;

create function merge_recipes(p_from uuid, p_to uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
  -- THE SEVEN. recipe_lines.recipe_id and dish_cost_snapshots.recipe_id
  -- are absent on purpose; see the migration comment.
  targets text[][] := array[
    ['pos_item_map','recipe_id'], ['productions','recipe_id'],
    ['kitchen_wastage','recipe_id'], ['non_revenue','recipe_id'],
    ['off_book_lines','recipe_id'], ['kitchen_closing_lines','component_recipe_id'],
    ['recipe_lines','component_recipe_id']];
  i int;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'a recipe cannot be merged into itself'; end if;

  select * into f from recipes where id = p_from and restaurant_id = tenant for update;
  select * into t from recipes where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the recipe being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving recipe does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving recipe % is not active', t.code; end if;

  -- KIND is this table's units rule: a dish freezes cost_per_portion, a
  -- sub freezes cost_per_output_unit. Merging across would cost every
  -- future line on the wrong basis.
  if f.kind <> t.kind then
    raise exception 'kinds differ: % is a %, but % is a %',
      f.code, f.kind, t.code, t.kind; end if;

  -- SECTION IS DELIBERATELY NOT A GUARD. Two duplicate dishes coded
  -- under different departments is precisely the case worth merging.

  -- THE CYCLE, which has no item analogue. The app refuses a component
  -- that closes a loop, but a merge can create one no single insert
  -- could: if the survivor already contains the closing recipe at any
  -- depth, merging makes it contain itself.
  if exists (
    with recursive down as (
      select rl.component_recipe_id as id from recipe_lines rl
       where rl.recipe_id = p_to and rl.component_recipe_id is not null
      union
      select rl.component_recipe_id from down d
        join recipe_lines rl on rl.recipe_id = d.id
       where rl.component_recipe_id is not null)
    select 1 from down where id = p_from)
  then raise exception '% is used inside % — merging would make it contain itself',
    f.code, t.code; end if;

  -- a recipe holding both, the same failure the item merge refuses over
  if exists (select 1 from recipe_lines a join recipe_lines b on b.recipe_id = a.recipe_id
             where a.component_recipe_id = p_from and b.component_recipe_id = p_to) then
    raise exception 'a recipe uses both % and % — remove one line first', f.code, t.code; end if;

  if exists (select 1 from pos_item_map a join pos_item_map b on b.pos_item_id = a.pos_item_id
             where a.recipe_id = p_from and b.recipe_id = p_to) then
    raise exception 'a POS item maps to both % and %', f.code, t.code; end if;

  for i in 1 .. array_length(targets, 1) loop
    execute format('update public.%I set %I = $1 where %I = $2',
                   targets[i][1], targets[i][2], targets[i][2])
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then
      moved := moved || jsonb_build_object(targets[i][1]||'.'||targets[i][2], cnt);
    end if;
  end loop;

  update recipes set status = 'merged', merged_into = p_to where id = p_from;
  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved,
    'kept', jsonb_build_array('recipe_lines.recipe_id — the closed card''s own ingredients',
                              'dish_cost_snapshots.recipe_id — a photograph'));
end $$;

revoke all on function merge_recipes(uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function merge_recipes(uuid, uuid) to kb_app;
