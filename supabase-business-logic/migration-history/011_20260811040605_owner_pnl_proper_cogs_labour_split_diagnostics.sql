-- 0010: the Owner P&L as the sheet actually computes it.
-- COGS = opening stock (store + kitchen) + purchases - closing stock.
-- Labour splits three ways: wages, contract vendors, casual labour.
-- Expenses split controllable vs occupancy. Bottom line is EBITDA.
-- Diagnostics grade problems: STOPS THE SUM / MAKES IT DOUBTFUL / NOTED.

create table contract_bills (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  bill_date date not null,
  vendor_name text not null,
  service text,
  headcount int,
  period_start date, period_end date,
  amount numeric not null,
  paid_via text, note text,
  reverses_id uuid references contract_bills(id),
  entered_by text, created_at timestamptz not null default now()
);

create table casual_labour (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  work_date date not null,
  section_id uuid references sections(id),
  persons int not null default 1,
  description text,
  amount numeric not null,
  paid_via text, note text,
  reverses_id uuid references casual_labour(id),
  entered_by text, created_at timestamptz not null default now()
);

create table expense_category_kinds (
  restaurant_id uuid not null references restaurants(id),
  category text not null,
  kind text not null check (kind in ('controllable','occupancy')),
  unique (restaurant_id, category)
);
insert into expense_category_kinds (restaurant_id, category, kind)
select r.id, v.c, v.k from restaurants r,
 (values ('Rent','occupancy'),('Electricity','occupancy'),('Water','occupancy'),
         ('Internet & phone','occupancy'),('Licenses & fees','occupancy'),
         ('Repairs & maintenance','controllable'),('Marketing','controllable'),
         ('Transport','controllable'),('Miscellaneous','controllable')
 ) as v(c,k) where r.name='Thrayam';

create view store_stock_by_month as
select c.restaurant_id, date_trunc('month', c.count_date)::date as month,
       sum(l.counted_qty * l.unit_cost) as closing_value
from stock_counts c join stock_count_lines l on l.count_id = c.id
where c.count_date = (select max(c2.count_date) from stock_counts c2
                      where c2.restaurant_id = c.restaurant_id
                        and date_trunc('month', c2.count_date) = date_trunc('month', c.count_date))
group by 1, 2;

create view kitchen_stock_by_month as
select restaurant_id, date_trunc('month', close_date)::date as month,
       sum(closing_value) as closing_value
from kitchen_closing_current group by 1, 2;

create view purchases_by_month as
select restaurant_id, date_trunc('month', bill_date)::date as month,
       sum(bill_total) as purchases
from purchases group by 1, 2;

create view pnl_monthly as
with mth as (
  select restaurant_id, date_trunc('month', business_date)::date m from sales_by_day
  union select restaurant_id, month from purchases_by_month
  union select restaurant_id, date_trunc('month', expense_date)::date from expenses
  union select restaurant_id, month from labour_cost_by_section
),
rev as (select restaurant_id, date_trunc('month',business_date)::date m,
          sum(revenue) v, sum(orders) o, sum(covers) cv from sales_by_day group by 1,2),
ob  as (select restaurant_id, date_trunc('month',order_date)::date m, sum(amount) v
          from off_book_orders group by 1,2),
oi  as (select restaurant_id, date_trunc('month',income_date)::date m, sum(amount) v
          from other_income group by 1,2),
pur as (select restaurant_id, month m, purchases v from purchases_by_month),
ss  as (select restaurant_id, month m, closing_value v from store_stock_by_month),
ks  as (select restaurant_id, month m, closing_value v from kitchen_stock_by_month),
wag as (select restaurant_id, month m, sum(labour_cost) v from labour_cost_by_section group by 1,2),
con as (select restaurant_id, date_trunc('month',bill_date)::date m, sum(amount) v
          from contract_bills group by 1,2),
cas as (select restaurant_id, date_trunc('month',work_date)::date m, sum(amount) v
          from casual_labour group by 1,2),
exc as (select e.restaurant_id, date_trunc('month',e.expense_date)::date m,
          sum(e.amount) filter (where coalesce(k.kind,'controllable')='controllable') ctrl,
          sum(e.amount) filter (where k.kind='occupancy') occ
        from expenses e
        left join expense_category_kinds k
          on k.restaurant_id=e.restaurant_id and k.category=e.category
        group by 1,2),
sf  as (select restaurant_id, month m, sum(consumed_total) v
          from section_food_cost where section_code='SF' group by 1,2)
select mth.restaurant_id, mth.m as month,
  coalesce(rev.v,0)                    as food_beverage,
  coalesce(ob.v,0)                     as off_book,
  coalesce(rev.v,0) + coalesce(ob.v,0) as net_sales,
  lag(coalesce(ss.v,0)) over (partition by mth.restaurant_id order by mth.m) as opening_store,
  lag(coalesce(ks.v,0)) over (partition by mth.restaurant_id order by mth.m) as opening_kitchen,
  coalesce(pur.v,0)                    as purchases,
  coalesce(ss.v,0)                     as closing_store,
  coalesce(ks.v,0)                     as closing_kitchen,
  coalesce(lag(coalesce(ss.v,0)) over (partition by mth.restaurant_id order by mth.m),0)
    + coalesce(lag(coalesce(ks.v,0)) over (partition by mth.restaurant_id order by mth.m),0)
    + coalesce(pur.v,0) - coalesce(ss.v,0) - coalesce(ks.v,0)  as cogs,
  coalesce(sf.v,0)                     as staff_food,
  coalesce(wag.v,0)                    as wages,
  coalesce(con.v,0)                    as contract_vendors,
  coalesce(cas.v,0)                    as casual_labour,
  coalesce(wag.v,0)+coalesce(con.v,0)+coalesce(cas.v,0) as total_labour,
  coalesce(exc.ctrl,0)                 as controllable,
  coalesce(exc.occ,0)                  as occupancy,
  coalesce(exc.ctrl,0)+coalesce(exc.occ,0) as total_expenses,
  coalesce(oi.v,0)                     as other_income,
  coalesce(rev.o,0)                    as orders,
  coalesce(rev.cv,0)                   as covers
from mth
left join rev on rev.restaurant_id=mth.restaurant_id and rev.m=mth.m
left join ob  on ob.restaurant_id =mth.restaurant_id and ob.m =mth.m
left join oi  on oi.restaurant_id =mth.restaurant_id and oi.m =mth.m
left join pur on pur.restaurant_id=mth.restaurant_id and pur.m=mth.m
left join ss  on ss.restaurant_id =mth.restaurant_id and ss.m =mth.m
left join ks  on ks.restaurant_id =mth.restaurant_id and ks.m =mth.m
left join wag on wag.restaurant_id=mth.restaurant_id and wag.m=mth.m
left join con on con.restaurant_id=mth.restaurant_id and con.m=mth.m
left join cas on cas.restaurant_id=mth.restaurant_id and cas.m=mth.m
left join exc on exc.restaurant_id=mth.restaurant_id and exc.m=mth.m
left join sf  on sf.restaurant_id =mth.restaurant_id and sf.m =mth.m;

create view pnl_diagnostics as
select p.restaurant_id, p.month, d.severity, d.what
from pnl_monthly p
cross join lateral (values
  ('STOPS THE SUM',  'No closing stock counted — cost of goods cannot be trusted',
     (p.closing_store = 0 and p.closing_kitchen = 0)),
  ('STOPS THE SUM',  'No purchases recorded this month', (p.purchases = 0)),
  ('MAKES IT DOUBTFUL','No wages recorded — labour is understated', (p.wages = 0)),
  ('MAKES IT DOUBTFUL','No opening stock — first month, or a count was missed',
     (coalesce(p.opening_store,0) = 0 and coalesce(p.opening_kitchen,0) = 0)),
  ('NOTED',          'Off-book revenue present — outside the POS', (p.off_book <> 0))
) as d(severity, what, fires)
where d.fires;

grant select on contract_bills, casual_labour, expense_category_kinds,
                store_stock_by_month, kitchen_stock_by_month,
                purchases_by_month, pnl_monthly, pnl_diagnostics to kb_app;
grant insert on contract_bills, casual_labour, expense_category_kinds to kb_app;
grant update (kind) on expense_category_kinds to kb_app;
