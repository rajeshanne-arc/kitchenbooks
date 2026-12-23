alter table sections add column codes_dishes boolean not null default false;
update sections set codes_dishes = true
 where code in ('SI','NI','CH','CT','TD','BK','BR');

alter table sections add column dept_kind text not null default 'operational'
  check (dept_kind in ('kitchen','operational'));
update sections set dept_kind = 'kitchen'
 where code in ('SI','NI','CH','CT','TD','BK','BR','SF','KS');

alter table recipes
  add column pos_code text,
  add column course text,
  add column diet text check (diet in ('Veg','Non-veg','Egg')),
  add column portions numeric,
  add column portion_size numeric,
  add column portion_unit text,
  add column overhead_pct numeric not null default 0,
  add column photo_url text,
  add column video_url text;

alter table recipe_lines add column note text;

create table course_targets (
  restaurant_id uuid not null references restaurants(id),
  course text not null,
  target_pct numeric not null,
  sort_order int not null default 99,
  unique (restaurant_id, course)
);
insert into course_targets (restaurant_id, course, target_pct, sort_order)
select r.id, v.c, v.t, v.o from restaurants r,
 (values ('Soup',25,1),('Starter',30,2),('Main',35,3),
         ('Rice & Breads',25,4),('Sides',25,5),('Dessert',25,6),
         ('Beverage',20,7),('DEFAULT',32,99)) as v(c,t,o)
where r.name='Thrayam';

create or replace view item_costs as
select i.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       agg.total_qty, agg.total_landed,
       case when coalesce(agg.total_qty,0) <> 0
            then agg.total_landed / agg.total_qty end as wtd_avg_cost,
       coalesce(
         case when coalesce(agg.total_qty,0) <> 0
              then agg.total_landed / agg.total_qty end,
         i.opening_rate) as issue_cost,
       i.yield_pct,
       coalesce(
         case when coalesce(agg.total_qty,0) <> 0
              then agg.total_landed / agg.total_qty end,
         i.opening_rate) / nullif(i.yield_pct,0) * 100 as usable_cost
from items i
left join (
  select pl.item_id, sum(pl.qty) total_qty, sum(pl.landed) total_landed
  from purchase_lines pl group by pl.item_id
) agg on agg.item_id = i.id;

create or replace view recipe_costs as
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
       coalesce(sum(e.qty * coalesce(ic.usable_cost, 0)), 0) as total_cost,
       coalesce(sum(e.qty * coalesce(ic.usable_cost, 0)), 0) / r.output_qty
         as cost_per_output_unit,
       count(*) filter (where e.component_item_id is not null
                          and ic.usable_cost is null) as uncosted_lines
from recipes r
left join expanded e
       on e.root_id = r.id and e.component_item_id is not null
left join item_costs ic on ic.item_id = e.component_item_id
group by r.restaurant_id, r.id, r.code, r.name, r.kind,
         r.output_qty, r.output_unit;

create view dish_costs as
select rc.restaurant_id, rc.recipe_id, rc.code, rc.name,
       s.code as section_code, s.name as section_name,
       r.pos_code, r.course, r.diet,
       rc.total_cost as dish_cost,
       r.portions, r.portion_size, r.portion_unit, r.overhead_pct,
       rc.total_cost / nullif(r.portions,0)              as cost_per_portion,
       rc.total_cost / nullif(r.portions,0)
         * (1 + r.overhead_pct/100)                      as loaded_per_portion,
       r.selling_price,
       case when r.selling_price > 0 and r.portions > 0
            then round(100 * (rc.total_cost / r.portions)
                 / r.selling_price, 1) end               as food_cost_pct,
       r.selling_price - rc.total_cost / nullif(r.portions,0)
         * (1 + r.overhead_pct/100)                      as margin_per_portion,
       coalesce(ct.target_pct, dt.target_pct)            as target_pct,
       case
         when rc.total_cost = 0 then 'CHECK'
         when r.selling_price is null or r.portions is null then 'CHECK'
         when 100 * (rc.total_cost / r.portions) / r.selling_price
              > coalesce(ct.target_pct, dt.target_pct) then 'HIGH'
         else 'OK' end                                   as flag,
       rc.uncosted_lines, r.status
from recipe_costs rc
join recipes  r on r.id = rc.recipe_id
join sections s on s.id = r.section_id
left join course_targets ct
  on ct.restaurant_id = rc.restaurant_id and ct.course = r.course
left join course_targets dt
  on dt.restaurant_id = rc.restaurant_id and dt.course = 'DEFAULT'
where rc.kind = 'dish';

create view supplier_costs as
with recursive expanded as (
  select rl.recipe_id as root_id, rl.component_item_id,
         rl.component_recipe_id, rl.qty::numeric as qty, 1 as depth
  from recipe_lines rl
  union all
  select e.root_id, rl.component_item_id, rl.component_recipe_id,
         e.qty * rl.qty / sub.output_qty, e.depth + 1
  from expanded e
  join recipes sub     on sub.id = e.component_recipe_id
  join recipe_lines rl on rl.recipe_id = sub.id
  where e.depth < 12
)
select r.restaurant_id,
       coalesce(v.name, '(no supplier set)') as supplier,
       count(distinct i.id)                  as items,
       count(distinct r.id)                  as dishes,
       sum(e.qty * coalesce(ic.usable_cost,0)) as batch_cost
from expanded e
join recipes r  on r.id = e.root_id and r.kind = 'dish'
join items i    on i.id = e.component_item_id
left join item_costs ic on ic.item_id = i.id
left join vendors v     on v.id = i.default_vendor_id
group by 1, 2;

grant select on course_targets, supplier_costs to kb_app;
grant insert on course_targets to kb_app;
grant update (target_pct) on course_targets to kb_app;
grant update (pos_code, course, diet, portions, portion_size, portion_unit,
              overhead_pct, photo_url, video_url) on recipes to kb_app;
grant update (note) on recipe_lines to kb_app;
grant update (yield_pct) on items to kb_app;
grant update (codes_dishes, dept_kind) on sections to kb_app;
