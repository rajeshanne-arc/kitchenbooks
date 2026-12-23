-- 0006: the remaining spine in one migration — POS sales mirror, cash &
-- day close, stock counting, dish-cost snapshots.
-- LAWS: append-only everywhere. External POS data refreshes by LATEST
-- FETCH PER BUSINESS DATE — a re-fetch is a new fetch row that wins,
-- never an edit. Counts and snapshots FREEZE their numbers at write time
-- (photograph rule). Day closes store their own opening (photograph);
-- the app prefills it from the PREVIOUS DAY'S COUNTED cash, never the
-- expected figure — a shortage must belong to the day it happened.

-- ---------- POS mirror ----------
create table pos_fetches (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  business_date date not null,
  fetched_at timestamptz not null default now(),
  order_count int,
  note text
);

create table pos_orders (
  id uuid primary key default gen_random_uuid(),
  fetch_id uuid not null references pos_fetches(id),
  restaurant_id uuid not null references restaurants(id),
  business_date date not null,
  pos_order_id text not null,     -- Petpooja ids restart daily: the key is (date, id)
  channel text, order_type text, payment_mode text,
  covers int,
  status_raw text not null,
  status_class text not null check (status_class in
    ('revenue','cancelled','complimentary','unknown')),
  subtotal numeric, discount numeric, tax numeric,
  service_charge numeric, container numeric, round_off numeric,
  order_total numeric
);

create table pos_lines (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references pos_orders(id),
  pos_item_id text, item_name text,
  qty numeric, amount numeric, tax numeric, discount numeric
);

create table pos_item_map (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  pos_item_id text not null,
  item_name text,
  recipe_id uuid references recipes(id),
  unique (restaurant_id, pos_item_id)
);

create view latest_fetches as
select distinct on (restaurant_id, business_date)
       id, restaurant_id, business_date, fetched_at
from pos_fetches
order by restaurant_id, business_date, fetched_at desc;

create view sales_current as
select o.* from pos_orders o
join latest_fetches lf on lf.id = o.fetch_id;

-- V22 ruling encoded: comps are OUT of money, IN operational load —
-- a comped KOT keeps its order and its covers; unknown statuses are
-- surfaced, never banked.
create view sales_by_day as
select restaurant_id, business_date,
  count(*)      filter (where status_class in ('revenue','complimentary')) as orders,
  sum(covers)   filter (where status_class in ('revenue','complimentary')) as covers,
  sum(order_total) filter (where status_class = 'revenue')                 as revenue,
  sum(order_total) filter (where status_class = 'revenue'
                             and payment_mode ilike '%cash%')              as cash_revenue,
  count(*)      filter (where status_class = 'complimentary')              as comps,
  sum(order_total) filter (where status_class = 'complimentary')           as comp_value,
  count(*)      filter (where status_class = 'cancelled')                  as cancelled,
  count(*)      filter (where status_class = 'unknown')                    as unknown_status
from sales_current
group by 1, 2;

create view sales_by_section as
select sc.restaurant_id,
       coalesce(s.code, '—')       as section_code,
       coalesce(s.name, 'Unmapped') as section_name,
       date_trunc('month', sc.business_date)::date as month,
       sum(pl.amount) as sales_value
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
left join recipes  r on r.id = m.recipe_id
left join sections s on s.id = r.section_id
where sc.status_class = 'revenue'
group by 1, 2, 3, 4;

create view unmapped_pos_items as
select sc.restaurant_id, pl.pos_item_id,
       max(pl.item_name) as item_name,
       sum(pl.qty) as qty, sum(pl.amount) as revenue
from sales_current sc
join pos_lines pl on pl.order_id = sc.id
left join pos_item_map m on m.restaurant_id = sc.restaurant_id
                        and m.pos_item_id   = pl.pos_item_id
where sc.status_class = 'revenue' and m.recipe_id is null
group by 1, 2;

-- the join, complete: earns, eats, pays — one line per section per month
create or replace view section_costs as
with c as (select * from section_consumption),
     l as (select * from labour_cost_by_section),
     s as (select * from sales_by_section)
select coalesce(c.restaurant_id, l.restaurant_id, s.restaurant_id) as restaurant_id,
       coalesce(c.section_code,  l.section_code,  s.section_code)  as section_code,
       coalesce(c.section_name,  l.section_name,  s.section_name)  as section_name,
       coalesce(c.month, l.month, s.month)                         as month,
       coalesce(c.consumed_value, 0)                               as consumption,
       coalesce(l.labour_cost, 0)                                  as labour,
       coalesce(c.consumed_value, 0) + coalesce(l.labour_cost, 0)  as total_cost,
       coalesce(s.sales_value, 0)                                  as sales,
       coalesce(s.sales_value, 0)
         - (coalesce(c.consumed_value, 0) + coalesce(l.labour_cost, 0)) as margin
from c
full join l on l.restaurant_id = c.restaurant_id
           and l.section_code  = c.section_code
           and l.month         = c.month
full join s on s.restaurant_id = coalesce(c.restaurant_id, l.restaurant_id)
           and s.section_code  = coalesce(c.section_code,  l.section_code)
           and s.month         = coalesce(c.month, l.month);

-- ---------- cash ----------
create table cash_vouchers (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  voucher_date date not null,
  amount numeric not null,
  paid_to text not null,
  paid_by text not null default 'cashier'
    check (paid_by in ('cashier','owner')),
  owner_name text,                -- who funded it, when paid_by = 'owner'
  category text not null default 'general',
  note text,
  reverses_id uuid references cash_vouchers(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create table other_income (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  income_date date not null,
  item text not null,
  qty numeric, unit text references units(code),
  amount numeric not null,
  buyer text, received_by text,
  reverses_id uuid references other_income(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create table day_closes (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  close_date date not null,
  opening_cash numeric not null,          -- photographed at save
  extra_cash_in numeric not null default 0,
  handed_over numeric not null default 0,
  handed_to text,
  cash_counted numeric not null,
  bank_settled numeric,
  note text, entered_by text,
  created_at timestamptz not null default now()
);

create view day_close_current as
select distinct on (restaurant_id, close_date) *
from day_closes
order by restaurant_id, close_date, created_at desc;

create view day_close_ladder as
select d.restaurant_id, d.close_date,
       d.opening_cash,
       coalesce(s.cash_revenue, 0)  as pos_cash,
       coalesce(oi.amt, 0)          as other_income,
       d.extra_cash_in,
       coalesce(v.amt, 0)           as cashier_vouchers,
       d.handed_over, d.handed_to,
       d.opening_cash + coalesce(s.cash_revenue,0) + coalesce(oi.amt,0)
         + d.extra_cash_in - coalesce(v.amt,0) - d.handed_over as expected_cash,
       d.cash_counted,
       d.cash_counted
         - ( d.opening_cash + coalesce(s.cash_revenue,0) + coalesce(oi.amt,0)
             + d.extra_cash_in - coalesce(v.amt,0) - d.handed_over ) as difference,
       d.bank_settled, d.entered_by, d.created_at
from day_close_current d
left join sales_by_day s
  on s.restaurant_id = d.restaurant_id and s.business_date = d.close_date
left join (select restaurant_id, income_date, sum(amount) amt
             from other_income group by 1,2) oi
  on oi.restaurant_id = d.restaurant_id and oi.income_date = d.close_date
left join (select restaurant_id, voucher_date, sum(amount) amt
             from cash_vouchers where paid_by = 'cashier' group by 1,2) v
  on v.restaurant_id = d.restaurant_id and v.voucher_date = d.close_date;

-- owner-funded vouchers create a debt; reimbursement is itself a
-- cashier voucher with category 'owner_reimbursement' — one log, netted
create view owners_owed as
select restaurant_id,
       lower(trim(coalesce(owner_name, paid_to)))    as person_key,
       max(coalesce(owner_name, paid_to))            as person,
       sum(amount) filter (where paid_by = 'owner')  as paid_from_pocket,
       coalesce(sum(amount) filter (where paid_by = 'cashier'
                 and category = 'owner_reimbursement'), 0) as reimbursed,
       coalesce(sum(amount) filter (where paid_by = 'owner'), 0)
         - coalesce(sum(amount) filter (where paid_by = 'cashier'
                 and category = 'owner_reimbursement'), 0) as balance
from cash_vouchers
where paid_by = 'owner' or category = 'owner_reimbursement'
group by 1, 2;

-- ---------- counting (numbers frozen at count time) ----------
create table stock_counts (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  count_date date not null,
  note text, entered_by text,
  created_at timestamptz not null default now()
);

create table stock_count_lines (
  id uuid primary key default gen_random_uuid(),
  count_id uuid not null references stock_counts(id),
  item_id uuid not null references items(id),
  counted_qty numeric not null,
  book_qty numeric not null,               -- frozen from stock_on_hand at save
  unit_cost numeric not null default 0,    -- frozen from item_costs at save
  variance_qty  numeric generated always as (counted_qty - book_qty) stored,
  variance_value numeric generated always as
    ((counted_qty - book_qty) * unit_cost) stored
);

create view count_variances as
select c.restaurant_id, c.count_date, c.id as count_id,
       i.code, i.name, i.purchase_unit,
       l.counted_qty, l.book_qty, l.unit_cost,
       l.variance_qty, l.variance_value
from stock_count_lines l
join stock_counts c on c.id = l.count_id
join items i        on i.id = l.item_id;

-- ---------- monthly dish-cost photographs ----------
create table dish_cost_snapshots (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  snap_date date not null,
  recipe_id uuid references recipes(id),
  code text, name text, section_code text,
  dish_cost numeric, selling_price numeric, food_cost_pct numeric,
  created_at timestamptz not null default now()
);

-- ---------- settings (first-day opening seed, future keys) ----------
create table settings (
  restaurant_id uuid not null references restaurants(id),
  key text not null,
  value text,
  unique (restaurant_id, key)
);

-- ---------- grants ----------
grant select on pos_fetches, pos_orders, pos_lines, pos_item_map,
                latest_fetches, sales_current, sales_by_day,
                sales_by_section, unmapped_pos_items,
                cash_vouchers, other_income, day_closes,
                day_close_current, day_close_ladder, owners_owed,
                stock_counts, stock_count_lines, count_variances,
                dish_cost_snapshots, settings to kb_app;
grant insert on pos_fetches, pos_orders, pos_lines, pos_item_map,
                cash_vouchers, other_income, day_closes,
                stock_counts, stock_count_lines,
                dish_cost_snapshots, settings to kb_app;
grant update (recipe_id, item_name) on pos_item_map to kb_app;
grant update (value) on settings to kb_app;
