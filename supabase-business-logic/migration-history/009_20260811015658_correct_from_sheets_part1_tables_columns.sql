-- 0009a: CORRECTION — tables and columns ported from the real sheet forms.
-- Written after a field-by-field audit found 19 gaps against Rajesh's
-- seven files. Every value below is read from his live sheets.

alter table vendors
  add column nature_of_supply text,
  add column contact_person text,
  add column alt_phone text,
  add column email text,
  add column address text,
  add column opening_balance numeric not null default 0,
  add column bank_name text,
  add column account_no text,
  add column ifsc text,
  add column upi_id text,
  add column notes text;

alter table items
  add column reorder_level numeric,
  add column default_vendor_id uuid references vendors(id),
  add column item_type text,
  add column notes text;

alter table issues add column session text not null default 'Morning';
alter table issue_lines add column note text;

create table returns (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  return_date date not null,
  section_id uuid not null references sections(id),
  reason text not null,
  note text,
  reverses_id uuid references returns(id),
  entered_by text,
  created_at timestamptz not null default now()
);
create table return_lines (
  id uuid primary key default gen_random_uuid(),
  return_id uuid not null references returns(id),
  item_id uuid not null references items(id),
  qty numeric not null check (qty > 0),
  unit_cost numeric not null default 0,
  value numeric generated always as (qty * unit_cost) stored,
  note text
);

alter table cash_vouchers add column is_stock_purchase boolean not null default false;

alter table off_book_orders
  add column customer text,
  add column received_into text;
create table off_book_lines (
  id uuid primary key default gen_random_uuid(),
  off_book_id uuid not null references off_book_orders(id),
  recipe_id uuid references recipes(id),
  description text,
  qty numeric not null,
  menu_price numeric,
  agreed_price numeric not null,
  cost_value numeric not null default 0,
  at_menu numeric generated always as (qty * coalesce(menu_price,0)) stored,
  agreed_value numeric generated always as (qty * agreed_price) stored
);

create table partners (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  name text not null,
  kind text not null check (kind in ('Delivery','Booking')),
  agreed_commission_pct numeric,
  status text not null default 'active' check (status in ('active','inactive')),
  unique (restaurant_id, name)
);
insert into partners (restaurant_id, name, kind, agreed_commission_pct)
select r.id, v.n, v.k, v.p from restaurants r,
 (values ('Swiggy','Delivery',24),('Zomato','Delivery',28),
         ('Eazy Diner','Booking',5),('Zomato District','Booking',5),
         ('Swiggy DineOut','Booking',3)) as v(n,k,p)
where r.name='Thrayam';

alter table partner_settlements
  add column reference text,
  add column billed_by_us numeric,
  add column claimed_by_them numeric,
  add column gap numeric generated always as
    (coalesce(billed_by_us,0) - coalesce(claimed_by_them,0)) stored;
create table settlement_deductions (
  id uuid primary key default gen_random_uuid(),
  settlement_id uuid not null references partner_settlements(id),
  deduction_type text not null,
  amount numeric not null,
  note text
);

create table catering_events (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  event_date date not null,
  name text not null,
  customer text, contact text,
  covers int,
  revenue_collected numeric not null default 0,
  payment_mode text,
  note text,
  reverses_id uuid references catering_events(id),
  entered_by text,
  created_at timestamptz not null default now()
);
alter table issues  add column catering_id uuid references catering_events(id);
alter table indents add column catering_id uuid references catering_events(id);
create table catering_expenses (
  id uuid primary key default gen_random_uuid(),
  catering_id uuid not null references catering_events(id),
  description text not null,
  amount numeric not null,
  paid_via text
);

create table list_suggestions (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  list_key text not null,
  value text not null,
  suggested_by text,
  seen_count int not null default 1,
  status text not null default 'pending'
    check (status in ('pending','accepted','rejected')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, list_key, value)
);

delete from list_options;
insert into list_options (restaurant_id, list_key, value, sort_order)
select r.id, v.k, v.v, v.o from restaurants r,
 (values
  ('session','Morning',1),('session','Evening',2),
  ('session','Extra',3),('session','Catering',4),
  ('bank','SBI',1),('bank','ICICI',2),
  ('card_machine','Card 1',1),('card_machine','Card 2',2),
  ('upi_machine','UPI 1',1),('upi_machine','UPI 2',2),
  ('order_type','Dine In',1),('order_type','Take Away',2),('order_type','Delivery',3),
  ('cash_handler','Asheel',1),('cash_handler','Rajesh',2),('cash_handler','Harish',3),
  ('off_book_payment_mode','Cash',1),('off_book_payment_mode','UPI',2),
  ('off_book_payment_mode','Bank transfer',3),('off_book_payment_mode','Card',4),
  ('off_book_payment_mode','Cheque',5),('off_book_payment_mode','Other',9),
  ('settlement_deduction','Commission',1),('settlement_deduction','TDS',2),
  ('settlement_deduction','TCS',3),('settlement_deduction','Penalty',4),
  ('settlement_deduction','Promotion / ad spend',5),
  ('settlement_deduction','Refund to customer',6),('settlement_deduction','Other',9),
  ('non_revenue_reason','Complimentary — guest',1),
  ('non_revenue_reason','Complimentary — complaint',2),
  ('non_revenue_reason','Staff meal',3),('non_revenue_reason','Tasting',4),
  ('non_revenue_reason','Owner',5),('non_revenue_reason','Marketing / influencer',6),
  ('non_revenue_reason','Other',9),
  ('voucher_category','Vegetables / market',1),('voucher_category','Auto and transport',2),
  ('voucher_category','Repairs',3),('voucher_category','Staff tea and snacks',4),
  ('voucher_category','Stationery',5),('voucher_category','Gas',6),
  ('voucher_category','Owner reimbursement',7),('voucher_category','Other',9),
  ('other_income_item','Used cooking oil',1),
  ('other_income_item','Plastic cans & curd containers',2),
  ('other_income_item','Cardboard boxes',3),('other_income_item','Tins',4),
  ('other_income_item','Other',9),
  ('other_income_unit','Litres',1),('other_income_unit','Kg',2),
  ('other_income_unit','Pieces',3),('other_income_unit','Cans',4),
  ('other_income_unit','Boxes',5),
  ('waste_reason','Spoilage',1),('waste_reason','Overproduction',2),
  ('waste_reason','Prep error',3),('waste_reason','Expired',4),
  ('waste_reason','Customer return',5),('waste_reason','Other',9),
  ('return_reason','Not needed',1),('return_reason','Excess issued',2),
  ('return_reason','Wrong item',3),('return_reason','Quality',4),('return_reason','Other',9)
 ) as v(k,v,o) where r.name='Thrayam';

grant select on returns, return_lines, off_book_lines, partners,
                settlement_deductions, catering_events, catering_expenses,
                list_suggestions to kb_app;
grant insert on returns, return_lines, off_book_lines, partners,
                settlement_deductions, catering_events, catering_expenses,
                list_suggestions to kb_app;
grant update (name, kind, agreed_commission_pct, status) on partners to kb_app;
grant update (status, seen_count) on list_suggestions to kb_app;
grant update (revenue_collected, payment_mode, note, covers, customer, contact)
  on catering_events to kb_app;
grant update (nature_of_supply, contact_person, alt_phone, email, address,
              opening_balance, bank_name, account_no, ifsc, upi_id, notes)
  on vendors to kb_app;
grant update (reorder_level, default_vendor_id, item_type, notes) on items to kb_app;
