-- 0059: po_fulfilment counted voided deliveries.
--
-- MINE, and the fourth instance of this exact fault. I filtered
-- pu.reverses_id is null, which skips the REVERSAL row but not the bill
-- it reversed — so a voided delivery still counted as delivered.
-- bills.is_voided and vendor_supplied_items both do both halves; this
-- did one.
--
-- THE DIRECTION IS THE WORST ONE YET. Earlier instances overstated a
-- cost or a credit. This HIDES A SHORT: a delivery that was voided
-- still reads as arrived, the gap closes, and nobody chases goods the
-- books say turned up.
--
-- The rule, now on its fourth outing: A REVERSED PAIR IS TWO ROWS, AND
-- FILTERING ONE OF THEM IS FILTERING NEITHER.

create or replace view po_fulfilment as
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
           where pu.purchase_order_id is not null
             and pu.reverses_id is null
             and not exists (select 1 from purchases x
                             where x.reverses_id = pu.id)
           group by 1,2) d
  on d.purchase_order_id = p.id and d.item_id = l.item_id
where p.status <> 'cancelled';

-- create or replace drops reloptions. Setting it again in the same
-- migration, as the rule requires.
alter view po_fulfilment set (security_invoker = on);
