-- 0003: the consumption spine — sections, issues, wastage, and the views
-- that make stock-on-hand and department consumption exist.
-- Same laws: events are INSERT-only, corrections are reversal rows,
-- sections are customizable per restaurant but retired, never deleted.
-- Issue/wastage lines SNAPSHOT unit_cost at save time (photograph what
-- cannot be rebuilt): history must not rewrite when rates move later.

create table sections (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  code text not null,
  name text not null,
  sort_order int not null default 99,
  status text not null default 'active' check (status in ('active','inactive')),
  unique (restaurant_id, code)
);

create table issues (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  issue_date date not null,
  section_id uuid not null references sections(id),
  note text,
  reverses_id uuid references issues(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create table issue_lines (
  id uuid primary key default gen_random_uuid(),
  issue_id uuid not null references issues(id),
  item_id uuid not null references items(id),
  qty numeric not null,
  unit_cost numeric not null default 0,
  value numeric generated always as (qty * unit_cost) stored
);

create table wastage (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  waste_date date not null,
  item_id uuid not null references items(id),
  qty numeric not null,
  unit_cost numeric not null default 0,
  value numeric generated always as (qty * unit_cost) stored,
  reason text not null,
  note text,
  reverses_id uuid references wastage(id),
  entered_by text,
  created_at timestamptz not null default now()
);

-- weighted-average landed cost per item; the costing basis for issues
create view item_costs as
select i.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       agg.total_qty, agg.total_landed,
       case when coalesce(agg.total_qty,0) <> 0
            then agg.total_landed / agg.total_qty end as wtd_avg_cost,
       coalesce(
         case when coalesce(agg.total_qty,0) <> 0
              then agg.total_landed / agg.total_qty end,
         i.opening_rate) as issue_cost
from items i
left join (
  select pl.item_id, sum(pl.qty) total_qty, sum(pl.landed) total_landed
  from purchase_lines pl
  group by pl.item_id
) agg on agg.item_id = i.id;

create view stock_on_hand as
select i.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       i.purchase_unit,
       coalesce(p.qty,0)  as purchased_qty,
       coalesce(iss.qty,0) as issued_qty,
       coalesce(w.qty,0)  as wasted_qty,
       coalesce(p.qty,0) - coalesce(iss.qty,0) - coalesce(w.qty,0) as on_hand_qty,
       ic.issue_cost,
       (coalesce(p.qty,0) - coalesce(iss.qty,0) - coalesce(w.qty,0))
         * coalesce(ic.issue_cost,0) as on_hand_value
from items i
left join (select item_id, sum(qty) qty from purchase_lines group by item_id) p on p.item_id = i.id
left join (select item_id, sum(qty) qty from issue_lines   group by item_id) iss on iss.item_id = i.id
left join (select item_id, sum(qty) qty from wastage       group by item_id) w  on w.item_id = i.id
left join item_costs ic on ic.item_id = i.id;

create view section_consumption as
select s.restaurant_id, s.code as section_code, s.name as section_name,
       date_trunc('month', i.issue_date)::date as month,
       sum(il.value) as consumed_value
from issue_lines il
join issues i   on i.id = il.issue_id
join sections s on s.id = i.section_id
group by 1, 2, 3, 4;

grant select on sections, issues, issue_lines, wastage,
                item_costs, stock_on_hand, section_consumption to kb_app;
grant insert on sections, issues, issue_lines, wastage to kb_app;
grant update (name, sort_order, status) on sections to kb_app;

-- seed Thrayam's sections: the same seven codes as dish codes and labour,
-- plus Staff Food as a consumption destination (decided earlier: raw
-- materials issued daily to staff meals must be visible as a cost)
insert into sections (restaurant_id, code, name, sort_order)
select r.id, s.code, s.name, s.ord
from restaurants r,
     (values ('SI','South Indian',1),('NI','North Indian',2),
             ('CH','Chinese',3),('CT','Continental',4),
             ('TD','Tandoori',5),('BK','Bakery',6),
             ('BR','Bar',7),('SF','Staff Food',8)) as s(code,name,ord)
where r.name = 'Thrayam';
