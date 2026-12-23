-- 0054: stock_days_on_hand called business_date(), which reads settings
-- WITHOUT a tenant and depends on RLS to return one row. Correct as
-- kb_app, raising 21000 for any admin — the exact fault I diagnosed in
-- sales_by_hour and then repeated three days later.
--
-- The fix removes the need for "today" rather than correlating it:
-- days_of_history already spans the actual issue range, so the 60-day
-- window was doing nothing the min/max was not.
--
-- AND A GUARD THE FIRST VERSION LACKED: one issue ever gives max = min,
-- so days_of_history = 1 and daily usage reads as the whole quantity in
-- a day. Below a week of history there is no honest average, so it
-- returns NULL rather than a confident number built on a single draw.
--
-- Dropped rather than replaced: a new column cannot be inserted in the
-- middle by CREATE OR REPLACE, and issue_events belongs beside its
-- siblings rather than appended at the end for the tooling's sake.

drop view stock_days_on_hand;

create view stock_days_on_hand as
select s.restaurant_id, s.item_id, s.code, s.name, s.on_hand_qty,
       u.issued_qty, u.issue_events, u.days_of_history,
       case when u.days_of_history >= 7
            then u.issued_qty / u.days_of_history end          as daily_usage,
       case when u.days_of_history >= 7 and u.issued_qty > 0
            then s.on_hand_qty / (u.issued_qty / u.days_of_history) end
                                                               as days_on_hand
from stock_on_hand s
left join (
  select l.item_id,
         sum(l.qty)                                   as issued_qty,
         count(distinct i.issue_date)                 as issue_events,
         (max(i.issue_date) - min(i.issue_date) + 1)  as days_of_history
  from issue_lines l
  join issues i on i.id = l.issue_id
  where i.reverses_id is null
  group by 1
) u on u.item_id = s.item_id;

alter view stock_days_on_hand set (security_invoker = on);
