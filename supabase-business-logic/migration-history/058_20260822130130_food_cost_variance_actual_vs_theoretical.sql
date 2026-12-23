-- 0056: actual versus theoretical food cost.
--
-- The category's defining report — Supy, MarketMan and Restaurant365 all
-- lead with it — and the thing every operational habit in this app
-- exists to produce. A chef filing a closing currently gets a food cost
-- percentage; with this he gets "you used Rs 7,150 more than the recipes
-- say", which is where over-portioning, unrecorded waste and theft show
-- up.
--
-- BOTH HALVES ALREADY EXISTED AND NOTHING JOINED THEM: dish_costs gives
-- cost per portion, item_costs gives weighted-average raw cost,
-- section_food_cost gives actual consumption. No view read dish_costs at
-- all. This adds the multiplication and the subtraction.
--
-- ONE NEW COLUMN: pos_item_map.item_id. A bottled water is bought,
-- stocked, issued and sold — a real cost with no recipe. Without an item
-- target it sits in ACTUAL and is absent from THEORETICAL, and every Bar
-- variance would be wrong by the price of the drinks.
--
-- ending_value is the CLOSING. section_food_cost has no pending flag —
-- a section that never closed simply has no ending_value, so
-- closing_filed is derived here rather than assumed to exist.

alter table pos_item_map
  add column item_id uuid,
  add constraint pos_item_map_item_fk
    foreign key (restaurant_id, item_id) references items (restaurant_id, id);

alter table pos_item_map drop constraint pos_item_map_has_a_target;
alter table pos_item_map add constraint pos_item_map_has_a_target
  check (recipe_id is not null or item_id is not null or section_id is not null);

grant insert (item_id) on pos_item_map to kb_app;
grant update (item_id) on pos_item_map to kb_app;

create view theoretical_food_cost as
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
left join dish_costs dc on dc.recipe_id = m.recipe_id and dc.dish_cost > 0
left join item_costs ic on ic.item_id   = m.item_id
left join recipes  r on r.id = m.recipe_id
left join sections s on s.id = coalesce(r.section_id, m.section_id)
where sc.status_class = 'revenue'
group by 1, 2, 3, 4;

-- THE REPORT. Coverage is not decoration: if half a section's revenue
-- cannot be costed, the theoretical is half-built and the variance
-- measures the MAPPING rather than the kitchen. A number that reads as
-- theft when it is a data gap is worse than no number — so coverage sits
-- beside every figure and the screen refuses below the threshold.
create view food_cost_variance as
select t.restaurant_id, t.section_code, t.section_name, t.month,
       t.revenue, t.costable_revenue,
       round(100 * t.costable_revenue / nullif(t.revenue, 0), 1) as coverage_pct,
       t.theoretical_cost,
       round(100 * t.theoretical_cost / nullif(t.revenue, 0), 1) as theoretical_pct,
       f.consumed_total                                          as actual_cost,
       f.food_cost_pct                                           as actual_pct,
       f.consumed_total - t.theoretical_cost                     as variance_value,
       round(100 * (f.consumed_total - t.theoretical_cost)
             / nullif(t.revenue, 0), 1)                          as variance_pct,
       (f.ending_value is not null)                              as closing_filed,
       (f.consumed_total is null)                                as no_consumption,
       (coalesce(t.costable_revenue, 0) = 0)                     as nothing_costable
from theoretical_food_cost t
left join section_food_cost f
  on f.restaurant_id = t.restaurant_id
 and f.section_code  = t.section_code
 and f.month         = t.month;

alter view theoretical_food_cost set (security_invoker = on);
alter view food_cost_variance    set (security_invoker = on);
grant select on theoretical_food_cost, food_cost_variance to kb_app;
