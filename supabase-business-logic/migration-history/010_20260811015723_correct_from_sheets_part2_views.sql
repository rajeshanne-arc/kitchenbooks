-- 0009b: views corrected — dues include opening balance, stock and
-- consumption account for returns, catering summary added.
-- New columns are APPENDED so CREATE OR REPLACE accepts them.

create or replace view vendor_dues as
select v.restaurant_id, v.id as vendor_id, v.code, v.name,
       coalesce(p.purchased, 0) as purchased,
       coalesce(pay.paid, 0)    as paid,
       v.opening_balance + coalesce(p.purchased,0) - coalesce(pay.paid,0) as balance,
       v.opening_balance
from vendors v
left join (select vendor_id, sum(bill_total) purchased
           from purchases group by vendor_id) p   on p.vendor_id  = v.id
left join (select vendor_id, sum(amount) paid
           from payments  group by vendor_id) pay on pay.vendor_id = v.id;

create or replace view stock_on_hand as
select i.restaurant_id, i.id as item_id, i.code, i.name, i.category,
       i.purchase_unit,
       coalesce(p.qty,0)   as purchased_qty,
       coalesce(iss.qty,0) as issued_qty,
       coalesce(w.qty,0)   as wasted_qty,
       coalesce(p.qty,0) - coalesce(iss.qty,0) + coalesce(ret.qty,0)
         - coalesce(w.qty,0) as on_hand_qty,
       ic.issue_cost,
       (coalesce(p.qty,0) - coalesce(iss.qty,0) + coalesce(ret.qty,0)
         - coalesce(w.qty,0)) * coalesce(ic.issue_cost,0) as on_hand_value,
       coalesce(ret.qty,0) as returned_qty
from items i
left join (select item_id, sum(qty) qty from purchase_lines group by item_id) p on p.item_id=i.id
left join (select item_id, sum(qty) qty from issue_lines   group by item_id) iss on iss.item_id=i.id
left join (select item_id, sum(qty) qty from return_lines  group by item_id) ret on ret.item_id=i.id
left join (select item_id, sum(qty) qty from wastage       group by item_id) w  on w.item_id=i.id
left join item_costs ic on ic.item_id=i.id;

-- consumption net of returns; same column names and order as before
create or replace view section_consumption as
select s.restaurant_id, s.code as section_code, s.name as section_name,
       m.month,
       coalesce(iss.v,0) - coalesce(ret.v,0) as consumed_value
from sections s
cross join (select distinct date_trunc('month', issue_date)::date as month from issues
            union
            select distinct date_trunc('month', return_date)::date from returns) m
left join (select i.section_id, date_trunc('month',i.issue_date)::date mth, sum(l.value) v
           from issue_lines l join issues i on i.id=l.issue_id group by 1,2) iss
  on iss.section_id=s.id and iss.mth=m.month
left join (select r.section_id, date_trunc('month',r.return_date)::date mth, sum(l.value) v
           from return_lines l join returns r on r.id=l.return_id group by 1,2) ret
  on ret.section_id=s.id and ret.mth=m.month
where coalesce(iss.v,0) <> 0 or coalesce(ret.v,0) <> 0;

create view catering_summary as
select c.restaurant_id, c.id as catering_id, c.event_date, c.name, c.customer,
       c.covers, c.revenue_collected,
       coalesce(iss.v,0) as food_cost,
       coalesce(ex.v,0)  as other_expenses,
       coalesce(iss.v,0) + coalesce(ex.v,0) as total_cost,
       c.revenue_collected - coalesce(iss.v,0) - coalesce(ex.v,0) as margin
from catering_events c
left join (select i.catering_id, sum(l.value) v from issue_lines l
           join issues i on i.id=l.issue_id where i.catering_id is not null
           group by 1) iss on iss.catering_id=c.id
left join (select catering_id, sum(amount) v from catering_expenses group by 1) ex
  on ex.catering_id=c.id
where c.reverses_id is null;

-- issue anomaly detector: a smooth day is 1-2 issues per section
create view issue_frequency as
select i.restaurant_id, i.issue_date, s.code as section_code, s.name as section_name,
       count(*) as issue_count,
       string_agg(i.session, ', ' order by i.created_at) as sessions,
       count(*) filter (where i.session = 'Extra') as extra_count
from issues i join sections s on s.id = i.section_id
where i.reverses_id is null
group by 1,2,3,4;

grant select on catering_summary, issue_frequency to kb_app;
