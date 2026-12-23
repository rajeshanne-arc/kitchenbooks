-- 0013: yield moves from the ITEM to the RECIPE LINE.
-- Rajesh's ruling, reversing the Recipes sheet's own design. Trade-off on
-- record: the sheet locked yield to the item so one kilo of mutton could
-- not cost two different things in two dishes. Per-line yield allows that,
-- but only the lines actually used need a figure — not all 319 items —
-- and the chef knows it while writing the card. Same shape as Supy's
-- per-ingredient prep-wastage %.
--
-- NOTE: item_costs.yield_pct and .usable_cost are left in place because a
-- view's columns cannot be dropped without cascading through nine
-- dependents. They are now VESTIGIAL: the UPDATE grant on items.yield_pct
-- is revoked, every item stays at 100, so usable_cost always equals
-- issue_cost. Nothing reads them. Remove them the next time these views
-- are rebuilt for another reason.

alter table recipe_lines
  add column yield_pct numeric not null default 100 check (yield_pct > 0);

-- cost per usable unit is now applied PER LINE
create or replace view recipe_costs as
with recursive expanded as (
  select rl.recipe_id as root_id, rl.component_item_id,
         rl.component_recipe_id, rl.qty::numeric as qty,
         rl.yield_pct, 1 as depth
  from recipe_lines rl
  union all
  select e.root_id, rl.component_item_id, rl.component_recipe_id,
         e.qty * rl.qty / sub.output_qty, rl.yield_pct, e.depth + 1
  from expanded e
  join recipes sub      on sub.id = e.component_recipe_id
  join recipe_lines rl  on rl.recipe_id = sub.id
  where e.depth < 12
)
select r.restaurant_id, r.id as recipe_id, r.code, r.name, r.kind,
       r.output_qty, r.output_unit,
       coalesce(sum(e.qty * coalesce(ic.issue_cost,0)
                    / nullif(e.yield_pct,0) * 100), 0) as total_cost,
       coalesce(sum(e.qty * coalesce(ic.issue_cost,0)
                    / nullif(e.yield_pct,0) * 100), 0) / r.output_qty
         as cost_per_output_unit,
       count(*) filter (where e.component_item_id is not null
                          and ic.issue_cost is null) as uncosted_lines
from recipes r
left join expanded e
       on e.root_id = r.id and e.component_item_id is not null
left join item_costs ic on ic.item_id = e.component_item_id
group by r.restaurant_id, r.id, r.code, r.name, r.kind,
         r.output_qty, r.output_unit;

create or replace view supplier_costs as
with recursive expanded as (
  select rl.recipe_id as root_id, rl.component_item_id,
         rl.component_recipe_id, rl.qty::numeric as qty,
         rl.yield_pct, 1 as depth
  from recipe_lines rl
  union all
  select e.root_id, rl.component_item_id, rl.component_recipe_id,
         e.qty * rl.qty / sub.output_qty, rl.yield_pct, e.depth + 1
  from expanded e
  join recipes sub     on sub.id = e.component_recipe_id
  join recipe_lines rl on rl.recipe_id = sub.id
  where e.depth < 12
)
select r.restaurant_id,
       coalesce(v.name, '(no supplier set)') as supplier,
       count(distinct i.id)                  as items,
       count(distinct r.id)                  as dishes,
       sum(e.qty * coalesce(ic.issue_cost,0)
           / nullif(e.yield_pct,0) * 100)    as batch_cost
from expanded e
join recipes r  on r.id = e.root_id and r.kind = 'dish'
join items i    on i.id = e.component_item_id
left join item_costs ic on ic.item_id = i.id
left join vendors v     on v.id = i.default_vendor_id
group by 1, 2;

revoke update (yield_pct) on items from kb_app;
grant update (yield_pct) on recipe_lines to kb_app;
