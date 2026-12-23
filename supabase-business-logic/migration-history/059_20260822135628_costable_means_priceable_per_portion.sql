-- 0057: two views of mine that were wrong about what "costable" means.
--
-- FINDING A, and it defeated the coverage guard. theoretical_food_cost
-- joined dish_costs ON dish_cost > 0. But cost_per_portion divides by
-- NULLIF(portions, 0), so a dish with a real BATCH cost and no portion
-- count satisfies that join: its revenue counts as costable while
-- qty x NULL adds nothing to the cost. Coverage reads 100% with a third
-- of revenue priced at zero, and the variance reads as overspending
-- that is really a blank field.
-- Live proof: SI-001 Chicken 65 costs Rs 316.67 with portions = NULL —
-- one mapping away from understating South Indian.
--
-- The correct test is not "does this dish cost something" but "can this
-- dish be priced PER PORTION", which is exactly cost_per_portion being
-- non-null. dish_cost > 0 was measuring the wrong property.
--
-- The app's separate guard naming portion-less dishes stays and is
-- worth more now: this makes coverage honest, and that tells the reader
-- WHY it is low.
--
-- FINDING B is handled in the app, correctly: an item mapped with no
-- department lands its revenue and cost in the Unmapped bucket, because
-- items carry no section and the view has nothing to infer from. So the
-- queue must require item AND department, and it now refuses a bare
-- item by name. No view change — the view is right to put an
-- unattributable row in Unmapped rather than guess.

create or replace view theoretical_food_cost as
select sc.restaurant_id,
       coalesce(s.code, '—')        as section_code,
       coalesce(s.name, 'Unmapped') as section_name,
       date_trunc('month', sc.business_date)::date as month,
       sum(pl.amount)                                        as revenue,
       sum(pl.amount) filter (where dc.recipe_id is not null
                                 or ic.item_id is not null)  as costable_revenue,
       sum(pl.qty * dc.cost_per_portion)
         filter (where dc.recipe_id is not null)             as dish_cost,
       sum(pl.qty * ic.issue_cost)
         filter (where ic.item_id is not null)               as item_cost,
       coalesce(sum(pl.qty * dc.cost_per_portion)
                filter (where dc.recipe_id is not null), 0)
       + coalesce(sum(pl.qty * ic.issue_cost)
                  filter (where ic.item_id is not null), 0)  as theoretical_cost
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
-- THE FIX: priceable per portion, not merely non-zero in total
left join dish_costs dc on dc.recipe_id = m.recipe_id
                       and dc.cost_per_portion is not null
left join item_costs ic on ic.item_id = m.item_id
                       and ic.issue_cost is not null
left join recipes  r on r.id = m.recipe_id
left join sections s on s.id = coalesce(r.section_id, m.section_id)
where sc.status_class = 'revenue'
group by 1, 2, 3, 4;

-- items_costed filtered recipe_id is not null and predates the item
-- target, so a mapped-and-priced bottled water counted as uncosted.
-- "Costed" means priceable by either route.
create or replace view mapping_coverage as
select sc.restaurant_id,
       count(distinct pl.pos_item_id)                                as items_seen,
       count(distinct pl.pos_item_id) filter (where m.id is not null) as items_mapped,
       count(distinct pl.pos_item_id) filter (
         where m.recipe_id is not null or m.item_id is not null)      as items_costed,
       sum(pl.amount)                                                as revenue_seen,
       sum(pl.amount) filter (where m.id is not null)                as revenue_mapped,
       round(100.0 * coalesce(sum(pl.amount) filter (where m.id is not null), 0)
             / nullif(sum(pl.amount), 0), 1)                         as pct_attributed
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
where sc.status_class = 'revenue'
group by 1;

alter view theoretical_food_cost set (security_invoker = on);
alter view mapping_coverage      set (security_invoker = on);
