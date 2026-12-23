-- 0028: the money side of a voided vendor return.
--
-- MY BUG. Migration 0022 taught stock_on_hand and section_consumption to
-- count only returns that are neither a reversal nor themselves
-- reversed. vendor_dues.credits and vendor_performance.returned_value
-- never learned it, so voiding a return credited it twice — the stock
-- half was fixed and the fault moved to the money half, which is worse:
-- nobody notices an overstated credit against a supplier.
--
-- The rule from 0022, restated because it now applies to four views:
-- CHECK (qty > 0) on a line table means that table can never use the
-- negative-twin void, so the reversal is marked on the PARENT and EVERY
-- view reading it must filter on the parent's reversal state. Grep for
-- the parent, not for the line.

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
           from vendor_return_lines l
           join vendor_returns r on r.id = l.vendor_return_id
           where r.reverses_id is null
             and not exists (select 1 from vendor_returns x
                             where x.reverses_id = r.id)
           group by 1) cr on cr.vendor_id = v.id;

create or replace view vendor_performance as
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
           from vendor_return_lines l
           join vendor_returns r on r.id = l.vendor_return_id
           where r.reverses_id is null
             and not exists (select 1 from vendor_returns x
                             where x.reverses_id = r.id)
           group by 1) vr on vr.vendor_id = v.id
group by v.restaurant_id, v.id, v.code, v.name, vr.returned_value;

-- a voided bill's rate must not prefill a credit claim
create or replace view vendor_supplied_items as
select p.restaurant_id, p.vendor_id, l.item_id,
       it.code as item_code, it.name as item_name, it.purchase_unit,
       count(*)          as times_bought,
       max(p.bill_date)  as last_bought,
       (array_agg(l.rate order by p.bill_date desc, p.created_at desc))[1]
         as last_rate,
       (array_agg(l.id   order by p.bill_date desc, p.created_at desc))[1]
         as last_purchase_line_id
from purchase_lines l
join purchases p on p.id = l.purchase_id
join items it    on it.id = l.item_id
where p.reverses_id is null
  and not exists (select 1 from purchases x where x.reverses_id = p.id)
group by 1, 2, 3, 4, 5, 6;

-- THE PER-LINE REASON GETS A READER. You were right that nothing read
-- it — vendor_performance carries only returned_value. "Four quality
-- returns to this vendor" is a sharper fact than a rupee total, and it
-- is the one that decides whether to keep buying from them.
create view vendor_return_reasons as
select r.restaurant_id, r.vendor_id, v.name as vendor_name,
       coalesce(l.reason, r.reason, 'Not stated') as reason,
       count(*)        as lines,
       sum(l.amount)   as value,
       max(r.return_date) as last_returned
from vendor_return_lines l
join vendor_returns r on r.id = l.vendor_return_id
join vendors v        on v.id = r.vendor_id
where r.reverses_id is null
  and not exists (select 1 from vendor_returns x where x.reverses_id = r.id)
group by 1, 2, 3, 4;

grant select on vendor_return_reasons to kb_app;
