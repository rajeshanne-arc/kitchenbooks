-- 0042: a POS item can be attributed to a department even when it has no
-- recipe.
--
-- pos_item_map pointed only at a recipe, so anything BOUGHT AND SOLD —
-- bottled water (88 units, Rs 4,180 in three days), packaged drinks,
-- cigarettes — could never be mapped and its revenue sat outside every
-- department permanently. A dish gives you the section AND a cost; a
-- section alone gives you the section, which is most of the value and
-- the honest answer for a resold item.
--
-- recipe_id wins when both are set: the recipe's own section is the
-- truth, and a direct section that disagreed would be a second answer to
-- one question.

alter table pos_item_map
  add column section_id uuid references sections(id),
  add constraint pos_item_map_has_a_target
    check (recipe_id is not null or section_id is not null);

grant insert (section_id) on pos_item_map to kb_app;
grant update (section_id) on pos_item_map to kb_app;

create or replace view sales_by_section as
select sc.restaurant_id,
       coalesce(s.code, '—')        as section_code,
       coalesce(s.name, 'Unmapped') as section_name,
       date_trunc('month', sc.business_date)::date as month,
       sum(pl.amount) as sales_value
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
left join recipes  r on r.id = m.recipe_id
left join sections s on s.id = coalesce(r.section_id, m.section_id)
where sc.status_class = 'revenue'
group by 1, 2, 3, 4;

-- an item mapped to a section only is MAPPED — it just has no dish cost
create or replace view unmapped_pos_items as
select sc.restaurant_id, pl.pos_item_id,
       max(pl.item_name) as item_name,
       sum(pl.qty)       as qty,
       sum(pl.amount)    as revenue
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
where sc.status_class = 'revenue'
  and m.id is null
group by 1, 2;

-- coverage: the number that turns 218 items into visible progress
create view mapping_coverage as
select sc.restaurant_id,
       count(distinct pl.pos_item_id)                                as items_seen,
       count(distinct pl.pos_item_id) filter (where m.id is not null) as items_mapped,
       count(distinct pl.pos_item_id) filter (where m.recipe_id is not null)
                                                                     as items_costed,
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

grant select on mapping_coverage to kb_app;
