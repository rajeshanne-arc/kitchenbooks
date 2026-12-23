-- 0008: role groups spine — indents, production records, itemized closings,
-- component wastage, managed option lists, the four remaining cashier
-- modules, expenses, and the P&L.
-- Rulings: indent(asked) and issue(given) stay separate documents — the gap
-- is information. Production RECORDS, it does not move inventory. Closing
-- lines freeze unit costs; the header total is what food cost reads.
-- Till-cash payments are VOUCHERS (ladder); expenses are non-drawer only.
-- Staff Food consumption sits OUTSIDE cogs in the P&L.

-- ---------- kitchen: indents ----------
create table indents (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  indent_date date not null,
  section_id uuid not null references sections(id),
  status text not null default 'open'
    check (status in ('open','issued','cancelled')),
  note text, entered_by text,
  created_at timestamptz not null default now()
);
create table indent_lines (
  id uuid primary key default gen_random_uuid(),
  indent_id uuid not null references indents(id),
  item_id uuid not null references items(id),
  qty_requested numeric not null check (qty_requested > 0)
);
alter table issues add column indent_id uuid references indents(id);
create view open_indents as
select i.id, i.restaurant_id, i.indent_date, s.code as section_code,
       s.name as section_name, i.note, i.created_at,
       (select count(*) from indent_lines l where l.indent_id = i.id) as line_count
from indents i join sections s on s.id = i.section_id
where i.status = 'open';

-- ---------- kitchen: production (record, frozen value) ----------
create table productions (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  section_id uuid not null references sections(id),
  prod_date date not null,
  recipe_id uuid not null references recipes(id),   -- app enforces kind='sub'
  output_qty numeric not null,
  unit_cost numeric not null default 0,             -- frozen at save
  value numeric generated always as (output_qty * unit_cost) stored,
  note text,
  reverses_id uuid references productions(id),
  entered_by text,
  created_at timestamptz not null default now()
);

-- ---------- kitchen: itemized closing lines ----------
create table kitchen_closing_lines (
  id uuid primary key default gen_random_uuid(),
  closing_id uuid not null references kitchen_closings(id),
  component_item_id uuid references items(id),
  component_recipe_id uuid references recipes(id),  -- sub OR dish
  qty numeric not null check (qty > 0),
  unit_cost numeric not null default 0,             -- frozen at save
  value numeric generated always as (qty * unit_cost) stored,
  check ( (component_item_id is not null)::int
        + (component_recipe_id is not null)::int = 1 )
);
-- header closing_value = frozen SUM of lines, written by the app.

alter table kitchen_wastage
  add column recipe_id uuid references recipes(id);
alter table kitchen_wastage
  add constraint kitchen_wastage_one_component
  check (item_id is null or recipe_id is null);

-- ---------- managed option lists (the Lists tab, productized) ----------
create table list_options (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  list_key text not null,
  value text not null,
  sort_order int not null default 99,
  status text not null default 'active' check (status in ('active','inactive')),
  unique (restaurant_id, list_key, value)
);
insert into list_options (restaurant_id, list_key, value, sort_order)
select r.id, v.k, v.v, v.o from restaurants r,
 (values
  ('waste_reason','Spoilage',1),('waste_reason','Overproduction',2),
  ('waste_reason','Prep error',3),('waste_reason','Expired',4),
  ('waste_reason','Customer return',5),('waste_reason','Other',9),
  ('voucher_category','General',1),('voucher_category','Stock purchase',2),
  ('voucher_category','Owner reimbursement',3),('voucher_category','Transport',4),
  ('payment_mode','Cash',1),('payment_mode','UPI',2),
  ('payment_mode','Bank transfer',3),('payment_mode','Card',4),
  ('other_income_item','Used cooking oil',1),
  ('other_income_item','Plastic cans & curd containers',2),
  ('other_income_item','Cardboard boxes',3),('other_income_item','Tins',4),
  ('other_income_item','Other',9),
  ('partner','Swiggy',1),('partner','Zomato',2),
  ('non_revenue_reason','Staff meal',1),('non_revenue_reason','Owner meal',2),
  ('non_revenue_reason','Influencer / PR',3),('non_revenue_reason','Tasting',4),
  ('non_revenue_reason','Complaint recovery',5),('non_revenue_reason','Other',9),
  ('expense_category','Rent',1),('expense_category','Electricity',2),
  ('expense_category','Water',3),('expense_category','Internet & phone',4),
  ('expense_category','Repairs & maintenance',5),('expense_category','Marketing',6),
  ('expense_category','Licenses & fees',7),('expense_category','Transport',8),
  ('expense_category','Miscellaneous',9)
 ) as v(k, v, o)
where r.name = 'Thrayam';

-- ---------- cashier: the four remaining sheet modules ----------
create table partner_settlements (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  partner text not null,
  period_start date not null, period_end date not null,
  gross_sales numeric, commission numeric, other_deductions numeric,
  amount_received numeric, received_date date,
  note text, reverses_id uuid references partner_settlements(id),
  entered_by text, created_at timestamptz not null default now()
);
create table off_book_orders (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  order_date date not null,
  description text,
  amount numeric not null,
  payment_mode text not null default 'Cash',
  note text, reverses_id uuid references off_book_orders(id),
  entered_by text, created_at timestamptz not null default now()
);
create table non_revenue (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  nr_date date not null,
  reason text not null,
  recipe_id uuid references recipes(id),
  description text,
  qty numeric,
  menu_value numeric,
  cost_value numeric not null default 0,   -- FROZEN at save: giveaways cost something
  given_to text, note text,
  reverses_id uuid references non_revenue(id),
  entered_by text, created_at timestamptz not null default now()
);
create table due_payments (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  due_date date not null,
  party text not null,
  amount numeric not null,     -- positive = credit given, negative = received back
  against_what text, ref text, note text,
  reverses_id uuid references due_payments(id),
  entered_by text, created_at timestamptz not null default now()
);
create view dues_outstanding as
select restaurant_id, lower(trim(party)) as party_key, max(party) as party,
       sum(amount) as balance
from due_payments group by 1, 2 having sum(amount) <> 0;

-- off-book CASH belongs in the drawer: ladder replaced, columns appended only
create or replace view day_close_ladder as
select d.restaurant_id, d.close_date,
       d.opening_cash,
       coalesce(s.cash_revenue, 0)  as pos_cash,
       coalesce(oi.amt, 0)          as other_income,
       d.extra_cash_in,
       coalesce(v.amt, 0)           as cashier_vouchers,
       d.handed_over, d.handed_to,
       d.opening_cash + coalesce(s.cash_revenue,0) + coalesce(oi.amt,0)
         + d.extra_cash_in + coalesce(ob.amt,0)
         - coalesce(v.amt,0) - d.handed_over as expected_cash,
       d.cash_counted,
       d.cash_counted
         - ( d.opening_cash + coalesce(s.cash_revenue,0) + coalesce(oi.amt,0)
             + d.extra_cash_in + coalesce(ob.amt,0)
             - coalesce(v.amt,0) - d.handed_over ) as difference,
       d.bank_settled, d.entered_by, d.created_at,
       coalesce(ob.amt, 0)          as off_book_cash
from day_close_current d
left join sales_by_day s
  on s.restaurant_id = d.restaurant_id and s.business_date = d.close_date
left join (select restaurant_id, income_date, sum(amount) amt
             from other_income group by 1,2) oi
  on oi.restaurant_id = d.restaurant_id and oi.income_date = d.close_date
left join (select restaurant_id, voucher_date, sum(amount) amt
             from cash_vouchers where paid_by = 'cashier' group by 1,2) v
  on v.restaurant_id = d.restaurant_id and v.voucher_date = d.close_date
left join (select restaurant_id, order_date, sum(amount) amt
             from off_book_orders where payment_mode = 'Cash' group by 1,2) ob
  on ob.restaurant_id = d.restaurant_id and ob.order_date = d.close_date;

-- ---------- expenses (non-drawer only) + P&L ----------
create table expenses (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  expense_date date not null,
  category text not null,
  payee text,
  amount numeric not null,
  paid_via text not null,      -- never till cash: that is a voucher
  note text, reverses_id uuid references expenses(id),
  entered_by text, created_at timestamptz not null default now()
);
create view expenses_by_category as
select restaurant_id, category,
       date_trunc('month', expense_date)::date as month, sum(amount) as amount
from expenses group by 1, 2, 3;

create view pnl_monthly as
with mth as (
  select restaurant_id, date_trunc('month', business_date)::date m from sales_by_day
  union select restaurant_id, date_trunc('month', expense_date)::date from expenses
  union select restaurant_id, month from section_food_cost
  union select restaurant_id, date_trunc('month', income_date)::date from other_income
  union select restaurant_id, date_trunc('month', order_date)::date from off_book_orders
  union select restaurant_id, month from labour_cost_by_section
),
rev as (select restaurant_id, date_trunc('month',business_date)::date m,
               sum(revenue) v from sales_by_day group by 1,2),
oi  as (select restaurant_id, date_trunc('month',income_date)::date m,
               sum(amount) v from other_income group by 1,2),
ob  as (select restaurant_id, date_trunc('month',order_date)::date m,
               sum(amount) v from off_book_orders group by 1,2),
fc  as (select restaurant_id, month as m,
               sum(consumed_total) filter (where section_code <> 'SF') as cogs,
               sum(consumed_total) filter (where section_code =  'SF') as staff_food,
               count(*) filter (where consumed_total is null
                                  and issued_value <> 0) as pending_sections
        from section_food_cost group by 1,2),
lab as (select restaurant_id, month as m, sum(labour_cost) v
        from labour_cost_by_section group by 1,2),
ex  as (select restaurant_id, date_trunc('month',expense_date)::date m,
               sum(amount) v from expenses group by 1,2),
nr  as (select restaurant_id, date_trunc('month',nr_date)::date m,
               sum(cost_value) v from non_revenue group by 1,2)
select mth.restaurant_id, mth.m as month,
       coalesce(rev.v,0)            as revenue,
       coalesce(ob.v,0)             as off_book_revenue,
       coalesce(oi.v,0)             as other_income,
       fc.cogs                      as cogs,
       fc.staff_food                as staff_food,
       coalesce(fc.pending_sections,0) as sections_pending_closing,
       coalesce(nr.v,0)             as giveaway_cost,
       coalesce(lab.v,0)            as labour,
       coalesce(ex.v,0)             as expenses,
       coalesce(rev.v,0) + coalesce(ob.v,0) - coalesce(fc.cogs,0) as gross_margin,
       coalesce(rev.v,0) + coalesce(ob.v,0) + coalesce(oi.v,0)
         - coalesce(fc.cogs,0) - coalesce(fc.staff_food,0)
         - coalesce(lab.v,0) - coalesce(ex.v,0)   as net_before_purch_overheads
from mth
left join rev on rev.restaurant_id=mth.restaurant_id and rev.m=mth.m
left join oi  on oi.restaurant_id =mth.restaurant_id and oi.m =mth.m
left join ob  on ob.restaurant_id =mth.restaurant_id and ob.m =mth.m
left join fc  on fc.restaurant_id =mth.restaurant_id and fc.m =mth.m
left join lab on lab.restaurant_id=mth.restaurant_id and lab.m=mth.m
left join ex  on ex.restaurant_id =mth.restaurant_id and ex.m =mth.m
left join nr  on nr.restaurant_id =mth.restaurant_id and nr.m =mth.m;

-- ---------- grants ----------
grant select on indents, indent_lines, open_indents, productions,
                kitchen_closing_lines, list_options, partner_settlements,
                off_book_orders, non_revenue, due_payments, dues_outstanding,
                expenses, expenses_by_category, pnl_monthly to kb_app;
grant insert on indents, indent_lines, productions, kitchen_closing_lines,
                list_options, partner_settlements, off_book_orders,
                non_revenue, due_payments, expenses to kb_app;
grant update (status, note) on indents to kb_app;
grant update (value, sort_order, status) on list_options to kb_app;
