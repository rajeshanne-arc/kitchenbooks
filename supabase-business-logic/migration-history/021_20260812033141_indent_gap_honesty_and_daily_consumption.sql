-- 0018: a cancelled indent has no gap, and the store gets a daily figure.
--
-- BUG (mine): indent_fulfilment computed gap on every indent regardless of
-- status, so four cancelled test indents each read as a shortage of the
-- full quantity. A cancelled request was never meant to be filled — its
-- "gap" is noise that would bury the one real shortage. Gap is now NULL
-- unless the indent was actually acted on.

create or replace view indent_fulfilment as
select i.id as indent_id, i.restaurant_id, i.indent_date, i.session,
       s.code as section_code, s.name as section_name, i.status,
       it.code as item_code, it.name as item_name, it.purchase_unit,
       l.qty_requested,
       case when i.status = 'cancelled' then null
            else coalesce(g.qty_given, 0) end as qty_given,
       case when i.status = 'cancelled' then null
            else coalesce(g.qty_given, 0) - l.qty_requested end as gap
from indents i
join sections s     on s.id = i.section_id
join indent_lines l on l.indent_id = i.id
join items it       on it.id = l.item_id
left join (select iss.indent_id, il.item_id, sum(il.qty) qty_given
           from issue_lines il join issues iss on iss.id = il.issue_id
           where iss.indent_id is not null group by 1,2) g
  on g.indent_id = i.id and g.item_id = l.item_id;

-- the store's daily figure: what left the store today, per department,
-- per session, net of anything sent back
create view section_consumption_daily as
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
) d on true
group by 1, 2, 3, 4, 5;

grant select on section_consumption_daily to kb_app;
