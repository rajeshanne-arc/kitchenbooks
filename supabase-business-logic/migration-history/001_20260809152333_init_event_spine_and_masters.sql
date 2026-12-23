-- =============================================================
-- KitchenBooks 0001_init — the event spine and masters
-- Rules carried from the seven-sheet system, each learned from a real bug:
--   * Masters are never deleted: status = 'inactive' retires them
--   * Events are never edited: a correction is a REVERSAL ROW
--     (negative qty/amount pointing at the original via reverses_id),
--     so plain SUM() is always already correct
--   * Codes are text and permanent; identity never encodes location
--   * One unit vocabulary, one spelling (the 14-spellings lesson)
--   * restaurant_id on every table NOW — multi-tenancy is cheap while
--     empty, a migration once live (the po_id-nullable lesson)
-- =============================================================

create table restaurants (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  created_at timestamptz not null default now()
);

create table categories (
  code text primary key,
  name text not null,
  kind text not null check (kind in ('ingredient','operational')),
  sort_order int not null,
  status text not null default 'active' check (status in ('active','inactive'))
);

create table units (
  code text primary key,
  name text not null
);

create table vendors (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  code text not null,
  name text not null,
  primary_category text not null references categories(code),
  supplies text[] not null default '{}',
  gstin text, phone text, payment_terms text,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, code)
);

create table items (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  code text not null,
  name text not null,
  category text not null references categories(code),
  purchase_unit text not null references units(code),
  stock_unit text references units(code),
  conversion_factor numeric not null default 1 check (conversion_factor > 0),
  opening_rate numeric,
  gst_rate numeric,
  yield_pct numeric not null default 100,
  par_level numeric,
  brand text,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, code)
);

create table purchases (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  bill_date date not null,
  vendor_id uuid not null references vendors(id),
  bill_no text,
  goods_total numeric not null,
  gst_total numeric not null default 0,
  transport numeric not null default 0,
  bill_total numeric generated always as (goods_total + gst_total + transport) stored,
  reverses_id uuid references purchases(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create table purchase_lines (
  id uuid primary key default gen_random_uuid(),
  purchase_id uuid not null references purchases(id),
  item_id uuid not null references items(id),
  qty numeric not null,
  rate numeric not null,
  amount numeric generated always as (qty * rate) stored,
  gst_amount numeric not null default 0,
  transport_alloc numeric not null default 0,
  landed numeric generated always as (qty * rate + gst_amount + transport_alloc) stored
);

create table payments (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  paid_date date not null,
  vendor_id uuid not null references vendors(id),
  amount numeric not null,
  mode text,
  note text,
  reverses_id uuid references payments(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create table starter_library (
  id serial primary key,
  name text not null,
  category text not null references categories(code),
  purchase_unit text not null references units(code)
);

create view vendor_dues as
select v.restaurant_id, v.id as vendor_id, v.code, v.name,
       coalesce(p.purchased, 0)               as purchased,
       coalesce(pay.paid, 0)                  as paid,
       coalesce(p.purchased,0) - coalesce(pay.paid,0) as balance
from vendors v
left join (select vendor_id, sum(bill_total) purchased
           from purchases group by vendor_id) p   on p.vendor_id  = v.id
left join (select vendor_id, sum(amount) paid
           from payments  group by vendor_id) pay on pay.vendor_id = v.id;

create view item_rates as
select i.restaurant_id, i.id as item_id, i.code, i.name,
       lr.rate  as last_rate,
       lr.bill_date as last_rate_date,
       coalesce(lr.rate, i.opening_rate) as prefill_rate
from items i
left join lateral (
  select pl.rate, p.bill_date
  from purchase_lines pl join purchases p on p.id = pl.purchase_id
  where pl.item_id = i.id and p.reverses_id is null
  order by p.bill_date desc, p.created_at desc limit 1
) lr on true;

create view purchases_by_category as
select p.restaurant_id, i.category,
       date_trunc('month', p.bill_date)::date as month,
       sum(pl.landed) as landed_value
from purchase_lines pl
join purchases p on p.id = pl.purchase_id
join items i     on i.id = pl.item_id
group by 1, 2, 3;

insert into categories (code, name, kind, sort_order) values
  ('PLT','Poultry','ingredient',1),
  ('MET','Meat','ingredient',2),
  ('SFD','Seafood','ingredient',3),
  ('DAR','Dairy','ingredient',4),
  ('BAK','Bakery','ingredient',5),
  ('DRY','Dry Goods','ingredient',6),
  ('VEG','Vegetables','ingredient',7),
  ('FRT','Fruits','ingredient',8),
  ('SAU','Sauces & Condiments','ingredient',9),
  ('BEV','Beverages','ingredient',10),
  ('GAS','Fuel','operational',11),
  ('PKG','Packaging','operational',12),
  ('HKP','Housekeeping & Cleaning','operational',13),
  ('MNT','Maintenance','operational',14),
  ('OFF','Office & Administration','operational',15),
  ('SRV','Services','operational',16);

insert into units (code, name) values
  ('kg','Kilogram'),
  ('litre','Litre'),
  ('pcs','Pieces'),
  ('pkt','Packet'),
  ('tin','Tin'),
  ('bottle','Bottle'),
  ('box','Box'),
  ('bunch','Bunch'),
  ('roll','Roll'),
  ('can','Can'),
  ('bag','Bag');
