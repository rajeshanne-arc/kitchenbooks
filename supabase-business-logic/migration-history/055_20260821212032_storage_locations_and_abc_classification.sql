-- 0053: storage locations, and ABC classification.
--
-- THREE JOBS, THREE ORDERINGS OF ONE TABLE — that is the whole design:
--   On hand -> grouped by CATEGORY, value desc. The owner's monthly
--              question: what is it worth. Matches how inventory is
--              presented in every accounting standard.
--   Reorder -> grouped by VENDOR, urgency desc. The store's weekly
--              question: an order goes to a vendor, so value is
--              irrelevant here.
--   Count   -> grouped by STORAGE LOCATION, in walking order. A sheet
--              ordered by category makes you walk the store four times.
--
-- A locations MASTER, not a list_options key, because a location is an
-- entity items point at — a rename must follow, and a list value cannot
-- be pointed at. Same reasoning as sections and partners.
--
-- ABC (PARETO) is the international standard and it needs no columns:
-- it is computed from value share. Its worth is not the letter, it is
-- the COUNT SCHEDULE it licenses — A weekly, B fortnightly, C monthly.
-- At 319 items that is the difference between counting happening and
-- counting being theatre.

create table storage_locations (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  name text not null,
  kind text not null default 'ambient'
    check (kind in ('ambient','chilled','frozen','bar','other')),
  sort_order int not null default 99,   -- WALKING order, not alphabetical
  note text,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, name)
);
alter table storage_locations enable row level security;
alter table storage_locations force row level security;
create policy tenant_isolation on storage_locations using
  (restaurant_id = current_setting('app.restaurant_id', true)::uuid)
  with check (restaurant_id = current_setting('app.restaurant_id', true)::uuid);

alter table items add column storage_location_id uuid references storage_locations(id);

insert into storage_locations (restaurant_id, name, kind, sort_order)
select r.id, v.n, v.k, v.o from restaurants r,
 (values ('Dry store','ambient',1),
         ('Refrigerator','chilled',2),
         ('Freezer','frozen',3)) as v(n,k,o);

-- ABC by value share. Ties broken on code so the boundary is stable
-- between runs — an item must not drift between B and C because two
-- values happened to sort differently.
create view stock_abc as
with v as (
  select restaurant_id, item_id, code, name, category, purchase_unit,
         on_hand_qty, on_hand_value, issue_cost,
         sum(on_hand_value) over (partition by restaurant_id) as total,
         sum(on_hand_value) over (partition by restaurant_id
                                  order by on_hand_value desc, code) as running
  from stock_on_hand
  where on_hand_value > 0
)
select v.restaurant_id, v.item_id, v.code, v.name, v.category,
       v.purchase_unit, v.on_hand_qty, v.on_hand_value, v.issue_cost,
       round(100 * v.on_hand_value / nullif(v.total,0), 1) as pct_of_value,
       round(100 * v.running       / nullif(v.total,0), 1) as cumulative_pct,
       case when 100 * v.running / nullif(v.total,0) <= 80 then 'A'
            when 100 * v.running / nullif(v.total,0) <= 95 then 'B'
            else 'C' end                                   as abc,
       l.name as location_name, l.sort_order as location_order, l.kind as location_kind
from v
join items i on i.id = v.item_id
left join storage_locations l on l.id = i.storage_location_id;

-- days on hand: the number that says whether 23.5 kg is sensible, which
-- no absolute quantity can. NULL until there is usage — a division by
-- nothing is not "infinite stock", it is an unanswerable question.
create view stock_days_on_hand as
select s.restaurant_id, s.item_id, s.code, s.name, s.on_hand_qty,
       u.issued_qty, u.days_of_history,
       u.issued_qty / nullif(u.days_of_history, 0)                 as daily_usage,
       s.on_hand_qty / nullif(u.issued_qty / nullif(u.days_of_history,0), 0)
                                                                   as days_on_hand
from stock_on_hand s
left join (
  select l.item_id,
         sum(l.qty) as issued_qty,
         (max(i.issue_date) - min(i.issue_date) + 1) as days_of_history
  from issue_lines l join issues i on i.id = l.issue_id
  where i.reverses_id is null
    and i.issue_date >= business_date(now()) - interval '60 days'
  group by 1
) u on u.item_id = s.item_id;

alter view stock_abc            set (security_invoker = on);
alter view stock_days_on_hand   set (security_invoker = on);

grant select on storage_locations, stock_abc, stock_days_on_hand to kb_app;
grant insert on storage_locations to kb_app;
grant update (name, kind, sort_order, note, status) on storage_locations to kb_app;
grant update (storage_location_id) on items to kb_app;
