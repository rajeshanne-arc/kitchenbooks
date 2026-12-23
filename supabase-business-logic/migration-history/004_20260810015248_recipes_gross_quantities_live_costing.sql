-- 0004: recipes — gross quantities, nested sub-recipes, LIVE costing.
--
-- DISH CODES CARRY THE SECTION (CH-001, TD-014): the same seven codes as
-- issues and labour. This is the spine — it is what lets a dish's sales,
-- its section's consumption, and its section's labour meet in one report.
-- A generic DSH- prefix would silently discard that join. Subs are SUB-###.
--
-- Recipes are MASTERS, not events: their lines are editable master detail
-- (first and only DELETE grant in the system — removing an ingredient from
-- a card is normal chef editing, and nothing historical is destroyed
-- because costs are never stored, only computed live from item_costs).
-- Monthly dish-cost SNAPSHOTS — the photograph rule — are a later phase.
--
-- Quantities are GROSS: what is taken from the store, trim included.
-- Batch yield is simply a sub-recipe's output_qty. No yield field exists.

insert into units (code, name) values ('portion','Portion')
on conflict (code) do nothing;

create table recipes (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  code text not null,
  name text not null,
  kind text not null check (kind in ('dish','sub')),
  section_id uuid references sections(id),
  output_qty numeric not null default 1 check (output_qty > 0),
  output_unit text not null default 'portion' references units(code),
  selling_price numeric,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, code),
  check ( (kind = 'dish' and section_id is not null) or (kind = 'sub') ),
  check ( kind = 'dish' or selling_price is null )   -- subs are not sold
);

create table recipe_lines (
  id uuid primary key default gen_random_uuid(),
  recipe_id uuid not null references recipes(id),
  component_item_id uuid references items(id),
  component_recipe_id uuid references recipes(id),
  qty numeric not null check (qty > 0),
  check ( (component_item_id is not null)::int
        + (component_recipe_id is not null)::int = 1 ),
  check ( component_recipe_id is null or component_recipe_id <> recipe_id )
);

-- live cost of every recipe, flattened to items with multiplied quantities.
-- Depth cap 12 is cycle blast-radius control; the APP must refuse creating
-- a cycle in the first place. uncosted_lines is the honesty column: a cost
-- built on items with no purchase history says so instead of understating.
create view recipe_costs as
with recursive expanded as (
  select rl.recipe_id as root_id, rl.component_item_id,
         rl.component_recipe_id, rl.qty::numeric as qty, 1 as depth
  from recipe_lines rl
  union all
  select e.root_id, rl.component_item_id, rl.component_recipe_id,
         e.qty * rl.qty / sub.output_qty, e.depth + 1
  from expanded e
  join recipes sub      on sub.id = e.component_recipe_id
  join recipe_lines rl  on rl.recipe_id = sub.id
  where e.depth < 12
)
select r.restaurant_id, r.id as recipe_id, r.code, r.name, r.kind,
       r.output_qty, r.output_unit,
       coalesce(sum(e.qty * coalesce(ic.issue_cost, 0)), 0) as total_cost,
       coalesce(sum(e.qty * coalesce(ic.issue_cost, 0)), 0) / r.output_qty
         as cost_per_output_unit,
       count(*) filter (where e.component_item_id is not null
                          and ic.issue_cost is null) as uncosted_lines
from recipes r
left join expanded e
       on e.root_id = r.id and e.component_item_id is not null
left join item_costs ic on ic.item_id = e.component_item_id
group by r.restaurant_id, r.id, r.code, r.name, r.kind,
         r.output_qty, r.output_unit;

create view dish_costs as
select rc.restaurant_id, rc.recipe_id, rc.code, rc.name,
       s.code as section_code, s.name as section_name,
       rc.total_cost as dish_cost,
       r.selling_price,
       case when r.selling_price > 0
            then round(100 * rc.total_cost / r.selling_price, 1)
       end as food_cost_pct,
       rc.uncosted_lines,
       r.status
from recipe_costs rc
join recipes  r on r.id = rc.recipe_id
join sections s on s.id = r.section_id
where rc.kind = 'dish';

grant select on recipes, recipe_lines, recipe_costs, dish_costs to kb_app;
grant insert on recipes, recipe_lines to kb_app;
grant update (name, selling_price, output_qty, output_unit, status)
  on recipes to kb_app;
grant update (qty) on recipe_lines to kb_app;
grant delete on recipe_lines to kb_app;  -- master detail; see header comment;
