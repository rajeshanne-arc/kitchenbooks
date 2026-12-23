-- 0022: a voided return must stop moving stock.
-- Found on vendor_returns; return_lines has the SAME fault, untried.
-- Both carry CHECK (qty > 0), so a reversal cannot be the negative twin
-- every other void uses — the negation lands on rate, reversing the money
-- and not the goods. The views summed every line regardless of
-- reverses_id, so a void took the stock off twice: 18.5 -> 8.5 -> -1.5.
-- Fix is the clause bills.is_voided already uses: count only rows that
-- are neither a reversal nor themselves reversed.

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
left join (select item_id, sum(qty) qty from purchase_lines group by item_id) p
  on p.item_id = i.id
left join (select item_id, sum(qty) qty from issue_lines group by item_id) iss
  on iss.item_id = i.id
left join (select l.item_id, sum(l.qty) qty
           from return_lines l join returns r on r.id = l.return_id
           where r.reverses_id is null
             and not exists (select 1 from returns x where x.reverses_id = r.id)
           group by 1) ret on ret.item_id = i.id
left join (select item_id, sum(qty) qty from wastage group by item_id) w
  on w.item_id = i.id
left join (select item_id, sum(qty) qty from stock_adjustments group by item_id) adj
  on adj.item_id = i.id
left join (select l.item_id, sum(l.qty) qty
           from vendor_return_lines l join vendor_returns v on v.id = l.vendor_return_id
           where v.reverses_id is null
             and not exists (select 1 from vendor_returns x where x.reverses_id = v.id)
           group by 1) vr on vr.item_id = i.id
left join item_costs ic on ic.item_id = i.id;

create or replace view section_consumption as
select s.restaurant_id, s.code as section_code, s.name as section_name,
       m.month,
       coalesce(iss.v,0) - coalesce(ret.v,0) as consumed_value
from sections s
cross join (select distinct date_trunc('month', issue_date)::date as month from issues
            union
            select distinct date_trunc('month', return_date)::date from returns) m
left join (select i.section_id, date_trunc('month',i.issue_date)::date mth, sum(l.value) v
           from issue_lines l join issues i on i.id = l.issue_id group by 1,2) iss
  on iss.section_id = s.id and iss.mth = m.month
left join (select r.section_id, date_trunc('month',r.return_date)::date mth, sum(l.value) v
           from return_lines l join returns r on r.id = l.return_id
           where r.reverses_id is null
             and not exists (select 1 from returns x where x.reverses_id = r.id)
           group by 1,2) ret
  on ret.section_id = s.id and ret.mth = m.month
where coalesce(iss.v,0) <> 0 or coalesce(ret.v,0) <> 0;

create or replace view section_consumption_daily as
select s.restaurant_id, s.code as section_code, s.name as section_name,
       d.move_date, d.session,
       sum(d.value) as consumed_value,
       count(distinct d.doc) as movements
from sections s
join lateral (
  select i.issue_date as move_date, i.session, l.value, i.id as doc
  from issue_lines l join issues i on i.id = l.issue_id
  where i.section_id = s.id
  union all
  select r.return_date, null, -l.value, r.id
  from return_lines l join returns r on r.id = l.return_id
  where r.section_id = s.id
    and r.reverses_id is null
    and not exists (select 1 from returns x where x.reverses_id = r.id)
) d on true
group by 1, 2, 3, 4, 5;
