-- 0021: the count can correct the book, shorts are recorded, and goods
-- can go back to a vendor.
--
-- SAFE BECAUSE: store_stock_by_month reads counted_qty x unit_cost
-- directly from the count and never reads stock_on_hand, so adjusting
-- the book leaves COGS untouched. item_costs reads purchase_lines only.
-- section_consumption is issues minus returns by section, and a
-- store-level adjustment carries no section. Verified before writing.
--
-- ACCEPTING A VARIANCE IS A JUDGEMENT, NOT A CONSEQUENCE. A variance can
-- be a counting error as easily as a stock error, so the count records
-- it and a separate act accepts it into the book. Auto-correcting on a
-- bad count would corrupt the very number the count exists to protect.

alter table stock_counts
  add column accepted_at timestamptz,
  add column accepted_by text;

create table stock_adjustments (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  adj_date date not null,
  item_id uuid not null references items(id),
  qty numeric not null,                  -- signed: + found, - missing
  unit_cost numeric not null default 0,  -- frozen at save
  value numeric generated always as (qty * unit_cost) stored,
  reason text not null,
  count_id uuid references stock_counts(id),
  note text,
  reverses_id uuid references stock_adjustments(id),
  entered_by text,
  created_at timestamptz not null default now()
);

-- what the vendor billed but did not deliver. qty on the line stays
-- "what arrived", so every downstream view is unchanged and the short is
-- an explicit fact rather than a subtraction nobody can see.
create table purchase_line_shorts (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  purchase_line_id uuid not null references purchase_lines(id),
  qty_short numeric not null check (qty_short > 0),
  kind text not null check (kind in ('short','damaged','rejected')),
  settlement text not null default 'open'
    check (settlement in ('open','credit_note','replaced','absorbed')),
  credit_note_ref text,
  note text, entered_by text,
  created_at timestamptz not null default now()
);

-- goods going BACK to a vendor, with the credit that follows. Its own
-- event rather than a negative purchase, so purchase_register stays
-- honest about what was actually bought.
create table vendor_returns (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  return_date date not null,
  vendor_id uuid not null references vendors(id),
  reason text not null,
  credit_note_ref text,
  settled_against_purchase_id uuid references purchases(id),
  note text,
  reverses_id uuid references vendor_returns(id),
  entered_by text,
  created_at timestamptz not null default now()
);
create table vendor_return_lines (
  id uuid primary key default gen_random_uuid(),
  vendor_return_id uuid not null references vendor_returns(id),
  item_id uuid not null references items(id),
  qty numeric not null check (qty > 0),
  rate numeric not null,
  amount numeric generated always as (qty * rate) stored
);

-- book stock now accounts for adjustments and goods returned to vendors
create or replace view stock_on_hand as
select i.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       i.purchase_unit,
       coalesce(p.qty,0)   as purchased_qty,
       coalesce(iss.qty,0) as issued_qty,
       coalesce(w.qty,0)   as wasted_qty,
       coalesce(p.qty,0) - coalesce(iss.qty,0) + coalesce(ret.qty,0)
         - coalesce(w.qty,0) + coalesce(adj.qty,0) - coalesce(vr.qty,0)
         as on_hand_qty,
       ic.issue_cost,
       (coalesce(p.qty,0) - coalesce(iss.qty,0) + coalesce(ret.qty,0)
         - coalesce(w.qty,0) + coalesce(adj.qty,0) - coalesce(vr.qty,0))
         * coalesce(ic.issue_cost,0) as on_hand_value,
       coalesce(ret.qty,0) as returned_qty,
       coalesce(adj.qty,0) as adjusted_qty,
       coalesce(vr.qty,0)  as vendor_returned_qty
from items i
left join (select item_id, sum(qty) qty from purchase_lines group by item_id) p on p.item_id=i.id
left join (select item_id, sum(qty) qty from issue_lines   group by item_id) iss on iss.item_id=i.id
left join (select item_id, sum(qty) qty from return_lines  group by item_id) ret on ret.item_id=i.id
left join (select item_id, sum(qty) qty from wastage       group by item_id) w  on w.item_id=i.id
left join (select item_id, sum(qty) qty from stock_adjustments group by item_id) adj on adj.item_id=i.id
left join (select item_id, sum(qty) qty from vendor_return_lines group by item_id) vr on vr.item_id=i.id
left join item_costs ic on ic.item_id=i.id;

-- a credit reduces what we owe
create or replace view vendor_dues as
select v.restaurant_id, v.id as vendor_id, v.code, v.name,
       coalesce(p.purchased, 0) as purchased,
       coalesce(pay.paid, 0)    as paid,
       v.opening_balance + coalesce(p.purchased,0)
         - coalesce(cr.credits,0) - coalesce(pay.paid,0) as balance,
       v.opening_balance,
       coalesce(cr.credits, 0)  as credits
from vendors v
left join (select vendor_id, sum(bill_total) purchased
           from purchases group by vendor_id) p   on p.vendor_id  = v.id
left join (select vendor_id, sum(amount) paid
           from payments  group by vendor_id) pay on pay.vendor_id = v.id
left join (select r.vendor_id, sum(l.amount) credits
           from vendor_return_lines l join vendor_returns r on r.id = l.vendor_return_id
           group by 1) cr on cr.vendor_id = v.id;

-- the signal a short record exists to give
create view vendor_performance as
select v.restaurant_id, v.id as vendor_id, v.code, v.name,
       count(distinct p.id)                              as bills,
       count(distinct s.id)                              as short_events,
       coalesce(sum(s.qty_short * pl.rate), 0)           as short_value,
       count(distinct s.id) filter (where s.settlement = 'open') as unsettled,
       coalesce(vr.returned_value, 0)                    as returned_value
from vendors v
left join purchases p            on p.vendor_id = v.id
left join purchase_lines pl      on pl.purchase_id = p.id
left join purchase_line_shorts s on s.purchase_line_id = pl.id
left join (select r.vendor_id, sum(l.amount) returned_value
           from vendor_return_lines l join vendor_returns r on r.id = l.vendor_return_id
           group by 1) vr on vr.vendor_id = v.id
group by v.restaurant_id, v.id, v.code, v.name, vr.returned_value;

insert into list_options (restaurant_id, list_key, value, sort_order)
select r.id, v.k, v.v, v.o from restaurants r,
 (values
  ('adjustment_reason','Count correction',1),
  ('adjustment_reason','Opening stock',2),
  ('adjustment_reason','Spoilage found',3),
  ('adjustment_reason','Unit or entry error',4),
  ('adjustment_reason','Other',9),
  ('vendor_return_reason','Quality',1),
  ('vendor_return_reason','Wrong item',2),
  ('vendor_return_reason','Excess delivered',3),
  ('vendor_return_reason','Expired or near expiry',4),
  ('vendor_return_reason','Other',9)
 ) as v(k,v,o) where r.name='Thrayam'
on conflict do nothing;

grant select on stock_adjustments, purchase_line_shorts, vendor_returns,
                vendor_return_lines, vendor_performance to kb_app;
grant insert on stock_adjustments, purchase_line_shorts, vendor_returns,
                vendor_return_lines to kb_app;
grant update (settlement, credit_note_ref, note) on purchase_line_shorts to kb_app;
grant update (credit_note_ref, settled_against_purchase_id, note) on vendor_returns to kb_app;
grant update (accepted_at, accepted_by) on stock_counts to kb_app;
