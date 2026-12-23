-- 0029: the last two CURRENT_DATE windows become business days.
--
-- CURRENT_DATE on this server is UTC, so between 00:00 and 05:30 IST it
-- names yesterday, and the 30-day windows in these two views slid by a
-- day for five and a half hours every night. Small, but it is the same
-- fault the whole business-day sweep existed to remove, and these were
-- the two survivors.
--
-- CONSEQUENCE, deliberate: both views now read settings, so they can
-- only be queried inside a tenant-announcing transaction. Every app
-- reader already goes through tsql/txn. A script on the bare pool will
-- start raising — which is correct, because a script that does not know
-- whose books it is reading should not be reading them.

create or replace view slow_moving_stock as
select s.restaurant_id, s.item_id, s.code, s.name, s.category,
       s.on_hand_qty, s.purchase_unit, s.on_hand_value,
       lb.last_bought,
       (business_date(now()) - lb.last_bought) as days_since_bought
from stock_on_hand s
left join (select pl.item_id, max(p.bill_date) last_bought
           from purchase_lines pl join purchases p on p.id = pl.purchase_id
           group by 1) lb on lb.item_id = s.item_id
where s.on_hand_qty > 0
  and (lb.last_bought is null
       or lb.last_bought < business_date(now()) - interval '30 days');

create or replace view section_frequent_items as
select i.restaurant_id, i.section_id, s.code as section_code,
       l.item_id, it.code as item_code, it.name as item_name,
       it.purchase_unit,
       count(*)          as times_issued,
       max(i.issue_date) as last_issued,
       sum(l.qty)        as total_qty,
       avg(l.qty)        as typical_qty
from issue_lines l
join issues i   on i.id = l.issue_id
join sections s on s.id = i.section_id
join items it   on it.id = l.item_id
where i.reverses_id is null
  and i.issue_date >= business_date(now()) - interval '30 days'
group by 1, 2, 3, 4, 5, 6, 7;
