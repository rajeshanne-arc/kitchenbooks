-- 0044: the day sheet. Everything about one business day, one row.
--
-- ISSUED IS NOT CONSUMED, and the page must never conflate them. A
-- kitchen draws 10 kg on Monday and cooks it over three days. True
-- consumption needs opening + issued - closing, and a closing exists
-- only if the chef filed one that night. So this view publishes ISSUED
-- as issued, and consumed_true only where a closing was actually filed.
-- A daily food cost built on issues alone is noise wearing a percentage.

create view labour_cost_daily as
select a.restaurant_id, a.att_date,
       coalesce(s.code, '—')          as section_code,
       coalesce(s.name, 'Unassigned') as section_name,
       sum(coalesce(st.base_salary, 0)
           * case a.status when 'present' then 1 when 'half' then 0.5
                           when 'off' then 1 else 0 end
           / extract(day from (date_trunc('month', a.att_date)
                               + interval '1 month - 1 day'))::numeric
          ) as labour_cost,
       count(*) filter (where a.status in ('present','half'))  as worked_heads,
       count(*) filter (where a.status = 'absent')             as absent_heads,
       sum(coalesce(a.extra_hours, 0))                         as extra_hours
from attendance_current a
join staff st        on st.id = a.staff_id
left join sections s on s.id = st.section_id
where st.employment_type <> 'contract'
group by 1, 2, 3, 4;

create view day_summary as
with days as (
  select restaurant_id, business_date as d from sales_by_day
  union select restaurant_id, bill_date   from purchases
  union select restaurant_id, issue_date  from issues
  union select restaurant_id, close_date  from day_close_current
  union select restaurant_id, att_date    from attendance_current
)
select y.restaurant_id, y.d as business_date,
       s.revenue, s.orders, s.covers, s.cash_revenue,
       s.comps, s.comp_value, s.cancelled, s.unknown_status,
       s.revenue / nullif(s.covers, 0)          as per_cover,
       coalesce(ob.v, 0)                        as off_book,
       coalesce(oi.v, 0)                        as other_income,
       coalesce(p.v, 0)                         as purchases,
       coalesce(p.n, 0)                         as bills,
       coalesce(iss.v, 0)                       as issued,
       coalesce(ret.v, 0)                       as returned,
       coalesce(iss.v, 0) - coalesce(ret.v, 0)  as issued_net,
       coalesce(sw.v, 0)                        as store_wastage,
       coalesce(kw.v, 0)                        as kitchen_wastage,
       coalesce(lab.v, 0)                       as labour,
       coalesce(nr.v, 0)                        as giveaway_cost,
       g.gst_collected, g.service_charge, g.effective_gst_pct,
       d.expected_cash, d.cash_counted, d.difference,
       (d.close_date is not null)               as day_closed,
       coalesce(cl.sections_closed, 0)          as sections_closed
from days y
left join sales_by_day s on s.restaurant_id=y.restaurant_id and s.business_date=y.d
left join gst_service_by_day g on g.restaurant_id=y.restaurant_id and g.business_date=y.d
left join day_close_ladder d on d.restaurant_id=y.restaurant_id and d.close_date=y.d
left join (select restaurant_id, order_date dt, sum(amount) v
           from off_book_orders group by 1,2) ob
  on ob.restaurant_id=y.restaurant_id and ob.dt=y.d
left join (select restaurant_id, income_date dt, sum(amount) v
           from other_income group by 1,2) oi
  on oi.restaurant_id=y.restaurant_id and oi.dt=y.d
left join (select restaurant_id, bill_date dt, sum(bill_total) v, count(*) n
           from purchases group by 1,2) p
  on p.restaurant_id=y.restaurant_id and p.dt=y.d
left join (select i.restaurant_id, i.issue_date dt, sum(l.value) v
           from issue_lines l join issues i on i.id=l.issue_id
           where i.reverses_id is null group by 1,2) iss
  on iss.restaurant_id=y.restaurant_id and iss.dt=y.d
left join (select r.restaurant_id, r.return_date dt, sum(l.value) v
           from return_lines l join returns r on r.id=l.return_id
           where r.reverses_id is null
             and not exists (select 1 from returns x where x.reverses_id=r.id)
           group by 1,2) ret
  on ret.restaurant_id=y.restaurant_id and ret.dt=y.d
left join (select restaurant_id, waste_date dt, sum(value) v
           from wastage group by 1,2) sw
  on sw.restaurant_id=y.restaurant_id and sw.dt=y.d
left join (select restaurant_id, waste_date dt, sum(value) v
           from kitchen_wastage where reverses_id is null group by 1,2) kw
  on kw.restaurant_id=y.restaurant_id and kw.dt=y.d
left join (select restaurant_id, att_date dt, sum(labour_cost) v
           from labour_cost_daily group by 1,2) lab
  on lab.restaurant_id=y.restaurant_id and lab.dt=y.d
left join (select restaurant_id, nr_date dt, sum(cost_value) v
           from non_revenue where reverses_id is null group by 1,2) nr
  on nr.restaurant_id=y.restaurant_id and nr.dt=y.d
left join (select restaurant_id, close_date dt, count(*) sections_closed
           from kitchen_closing_current group by 1,2) cl
  on cl.restaurant_id=y.restaurant_id and cl.dt=y.d;

grant select on labour_cost_daily, day_summary to kb_app;
