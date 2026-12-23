-- 0058: purchase orders, and the letterhead a document needs.
--
-- KitchenBooks had NO store-to-vendor document. The indent is
-- kitchen-to-store; nothing pointed outward. Petpooja can send a PO over
-- WhatsApp, but only from Petpooja's inventory — which Thrayam does not
-- maintain, since stock, reorder levels and vendor history all live
-- here. So the PO belongs where the stock is.
--
-- A DRAFT PO IS EDITABLE; A SENT ONE IS FROZEN. Same argument as the
-- open indent: a draft asserts an intention nothing depends on yet. The
-- moment it is sent, the ordered quantity becomes what a short is
-- measured against, and editing it afterwards would falsify the claim.
--
-- LETTERHEAD LIVES ON THE RESTAURANT, not in settings: it is identity,
-- not preference. The document STYLE is a setting, because it is taste.

alter table restaurants
  add column legal_name text,
  add column address_line1 text,
  add column address_line2 text,
  add column city text,
  add column state text,
  add column pincode text,
  add column phone text,
  add column email text,
  add column gstin text,
  add column fssai_number text,
  add column logo_url text;

grant update (legal_name, address_line1, address_line2, city, state,
              pincode, phone, email, gstin, fssai_number, logo_url)
  on restaurants to kb_app;

create table purchase_orders (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  doc_no text,
  vendor_id uuid not null,
  po_date date not null,
  expected_date date,
  status text not null default 'draft'
    check (status in ('draft','sent','received','closed','cancelled')),
  note text,
  sent_at timestamptz,
  sent_by text,
  sent_via text check (sent_via in ('whatsapp','print','email','other')),
  entered_by text,
  created_at timestamptz not null default now(),
  unique (restaurant_id, id),
  foreign key (restaurant_id, vendor_id) references vendors (restaurant_id, id)
);

create table purchase_order_lines (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  purchase_order_id uuid not null,
  item_id uuid not null,
  qty numeric not null check (qty > 0),
  rate numeric not null default 0,
  amount numeric generated always as (qty * rate) stored,
  note text,
  foreign key (restaurant_id, purchase_order_id)
    references purchase_orders (restaurant_id, id) on delete cascade,
  foreign key (restaurant_id, item_id) references items (restaurant_id, id)
);

-- a bill can cite the order it fulfils, which is what lets shorts
-- compare ordered against delivered
alter table purchases add column purchase_order_id uuid;
alter table purchases add constraint purchases_po_fk
  foreign key (restaurant_id, purchase_order_id)
  references purchase_orders (restaurant_id, id);
grant insert (purchase_order_id) on purchases to kb_app;

do $$
declare t text;
begin
  for t in select unnest(array['purchase_orders','purchase_order_lines'])
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format(
      'create policy tenant_isolation on public.%I using '
      '(restaurant_id = current_setting(''app.restaurant_id'', true)::uuid) '
      'with check (restaurant_id = current_setting(''app.restaurant_id'', true)::uuid)', t);
  end loop;
end $$;

-- ordered against delivered, the same shape as indent_fulfilment. The
-- gap is the point and it is never hidden.
create view po_fulfilment as
select p.restaurant_id, p.id as po_id, p.doc_no, p.po_date, p.expected_date,
       p.status, v.code as vendor_code, v.name as vendor_name,
       it.code as item_code, it.name as item_name, it.purchase_unit,
       l.qty as qty_ordered, l.rate,
       coalesce(d.qty_delivered, 0)                    as qty_delivered,
       coalesce(d.qty_delivered, 0) - l.qty            as gap
from purchase_orders p
join purchase_order_lines l on l.purchase_order_id = p.id
join vendors v on v.id = p.vendor_id
join items it  on it.id = l.item_id
left join (select pu.purchase_order_id, pl.item_id, sum(pl.qty) qty_delivered
           from purchase_lines pl
           join purchases pu on pu.id = pl.purchase_id
           where pu.purchase_order_id is not null and pu.reverses_id is null
           group by 1,2) d
  on d.purchase_order_id = p.id and d.item_id = l.item_id
where p.status <> 'cancelled';

alter view po_fulfilment set (security_invoker = on);

grant select on purchase_orders, purchase_order_lines, po_fulfilment to kb_app;
grant insert on purchase_orders, purchase_order_lines to kb_app;
grant update (qty, rate, note) on purchase_order_lines to kb_app;
grant delete on purchase_order_lines to kb_app;
grant update (expected_date, status, note, sent_at, sent_by, sent_via)
  on purchase_orders to kb_app;

insert into settings (restaurant_id, key, value)
select id, 'document_style', 'classic' from restaurants
on conflict do nothing;
