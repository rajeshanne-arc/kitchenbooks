-- 0066: a photograph must be readable without its subject.
--
-- dish_cost_snapshots already denormalises code, name and section_code,
-- so it was designed as a photograph. It was missing the one fact that
-- makes a cost figure interpretable: WHAT THE COST IS PER. A dish
-- freezes cost_per_portion, a sub freezes cost_per_output_unit, and
-- without kind a reader cannot tell Rs 90 per portion from Rs 90 per
-- litre except by joining recipes.
--
-- AND THAT JOIN BREAKS EXACTLY WHEN IT MATTERS. A merged recipe's row
-- is still there but points elsewhere; a discarded one is hidden from
-- browsing. The moment you most want a photograph — the recipe has
-- changed or gone — is the moment the join is least trustworthy.
--
-- So the snapshot carries its own basis: kind, the per-unit cost, the
-- quantity that divided it, and what that quantity is measured in.
-- "SUB-001 · sub · batch Rs 450 · 5 litre · Rs 90.00/litre" reads
-- without touching another table.

alter table dish_cost_snapshots
  add column kind text check (kind in ('dish','sub')),
  add column unit_cost numeric,
  add column basis_qty numeric,
  add column basis_unit text;

comment on column dish_cost_snapshots.unit_cost is
  'cost_per_portion for a dish, cost_per_output_unit for a sub';
comment on column dish_cost_snapshots.basis_qty is
  'portions for a dish, output_qty for a sub — what divided dish_cost';
comment on column dish_cost_snapshots.basis_unit is
  '"portion" for a dish, the recipe output unit for a sub';

-- FORMALISES rather than tightens: photographMenu already holds an
-- advisory lock and refuses a second photograph for the same DATE,
-- which is stronger than per-recipe. This is the backstop for the day
-- somebody writes a second path — and it is the whole reason the lock
-- exists in app code rather than in the database.
create unique index dish_cost_snapshots_one_per_recipe_per_day
  on dish_cost_snapshots (restaurant_id, snap_date, recipe_id);

grant insert (kind, unit_cost, basis_qty, basis_unit)
  on dish_cost_snapshots to kb_app;
