-- 0060: three of the four additions. Push stays unbuilt, deliberately.
--
-- EXPIRY — AND THE LIMIT MUST BE SAID OUT LOUD. KitchenBooks has no LOT
-- tracking: stock is a running quantity, so "23.5 kg of chicken" does
-- not know which 2 kg arrived Monday. An expiry date therefore belongs
-- to a DELIVERY LINE, not to a shelf, and the alert can only say "a
-- batch bought on the 5th expires tomorrow and you still hold 4 litres
-- — go and look". It cannot say that batch is the one still there.
-- That is a prompt, not a fact, and the screen must say so. Full lot
-- tracking is what pharma needs; a restaurant turning fresh produce in
-- days does not.
--
-- tracks_expiry is per ITEM because most items do not have one. Onions
-- carry no printed date; milk, sauces and packaged goods do. Asking for
-- a date on every line would train people to type anything.
--
-- PRICE VARIANCE is the cheapest of the four and needs no new habit:
-- it appears while somebody is already entering a bill.
-- vendor_supplied_items already holds THAT VENDOR's last rate, which is
-- the only honest comparison — RR Chicken bills boneless at Rs 330 and
-- Sneha at Rs 300, so an item-wide average would flag a normal price as
-- a rise.
--
-- SHARED COUNTING is small now only because storage locations exist. The
-- count sheet already walks by location, so two people counting two
-- rooms is a filter and an attribution, not a new screen.

alter table items add column tracks_expiry boolean not null default false;
alter table purchase_lines add column expiry_date date;
alter table stock_count_lines add column counted_by text;

grant update (tracks_expiry) on items to kb_app;
grant insert (expiry_date) on purchase_lines to kb_app;
grant insert (counted_by) on stock_count_lines to kb_app;

insert into settings (restaurant_id, key, value)
select id, 'price_variance_threshold_pct', '10' from restaurants
on conflict do nothing;

-- Publishes the date and the stock; the APP compares against its own
-- business day. Deliberately no "today" in here — business_date() reads
-- settings without a tenant and would make this view correct only
-- because RLS happens to be filtering it.
create view expiring_stock as
select pl.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       i.purchase_unit, s.on_hand_qty, s.issue_cost,
       p.bill_date, pl.expiry_date, pl.qty as qty_received,
       v.name as vendor_name, p.bill_no
from purchase_lines pl
join purchases p on p.id = pl.purchase_id
join items i     on i.id = pl.item_id
join vendors v   on v.id = p.vendor_id
left join stock_on_hand s on s.item_id = i.id
where pl.expiry_date is not null
  and p.reverses_id is null
  and not exists (select 1 from purchases x where x.reverses_id = p.id)
  and coalesce(s.on_hand_qty, 0) > 0;

-- what a vendor charged last time, and what changed. Partitioned by
-- VENDOR and item, because a rate is a fact about a relationship.
create view price_movements as
select p.restaurant_id, p.vendor_id, v.name as vendor_name,
       pl.item_id, i.code as item_code, i.name as item_name,
       i.purchase_unit, p.bill_date, p.bill_no, pl.qty, pl.rate,
       lag(pl.rate)      over w as previous_rate,
       lag(p.bill_date)  over w as previous_date,
       pl.rate - lag(pl.rate) over w as change_value,
       round(100 * (pl.rate - lag(pl.rate) over w)
             / nullif(lag(pl.rate) over w, 0), 1) as change_pct,
       (pl.qty * (pl.rate - lag(pl.rate) over w)) as cost_of_change
from purchase_lines pl
join purchases p on p.id = pl.purchase_id
join vendors v   on v.id = p.vendor_id
join items i     on i.id = pl.item_id
where p.reverses_id is null
  and not exists (select 1 from purchases x where x.reverses_id = p.id)
window w as (partition by p.vendor_id, pl.item_id
             order by p.bill_date, p.created_at);

alter view expiring_stock  set (security_invoker = on);
alter view price_movements set (security_invoker = on);
grant select on expiring_stock, price_movements to kb_app;
