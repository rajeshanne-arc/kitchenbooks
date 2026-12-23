-- 0031: extra hours on the day, and the labour-hour views they feed.
--
-- NO SHIFT MODEL. P / Half / Off / Leave / Absent is understood by every
-- restaurant; two shifts is one restaurant's arrangement. Shifts would
-- cost a master, a per-person assignment and twice the rows, for
-- precision nobody reads — for pay, half is half, and which half changes
-- no number. Hours are the part with a reader: sales per labour hour,
-- which the Owner sheet computed and this app could not.
--
-- WORKED DAYS AND PAID DAYS ARE DIFFERENT NUMBERS. The pay law counts an
-- off day as paid, because it is. Nobody WORKS an off day, so hours are
-- built from worked_days and paid_days is published beside it rather
-- than one silently standing in for the other.
--
-- NOTE: attendance_current selects explicit columns, not *, so adding a
-- column to attendance does NOT reach the view. It has to be replaced.
-- Worth remembering — a view built on named columns never inherits.

alter table attendance add column extra_hours numeric
  check (extra_hours is null or extra_hours > 0);
grant insert (extra_hours) on attendance to kb_app;

create or replace view attendance_current as
select distinct on (staff_id, att_date)
       restaurant_id, staff_id, att_date, status, note, entered_by,
       created_at, extra_hours
from attendance
order by staff_id, att_date, created_at desc;

insert into settings (restaurant_id, key, value)
select id, 'standard_hours_per_day', '8' from restaurants
on conflict do nothing;

-- no restaurant argument: settings is RLS'd, so this can only read the
-- tenant announced on the current transaction. A malformed value falls
-- back rather than raising — hours are not security-critical and an
-- outage on every read would be worse than a wrong denominator. The app
-- validates on write.
create function standard_hours_per_day()
returns numeric language sql stable as $$
  select coalesce(
    (select case when value ~ '^[0-9]+(\.[0-9]+)?$' then value::numeric end
     from settings where key = 'standard_hours_per_day'),
    8)
$$;
grant execute on function standard_hours_per_day() to kb_app;

create view labour_hours_by_section as
select st.restaurant_id,
       coalesce(s.code, '—')          as section_code,
       coalesce(s.name, 'Unassigned') as section_name,
       date_trunc('month', a.att_date)::date as month,
       sum(case a.status when 'present' then 1 when 'half' then 0.5
                         else 0 end)                   as worked_days,
       sum(case a.status when 'present' then 1 when 'half' then 0.5
                         when 'off' then 1 else 0 end) as paid_days,
       sum(coalesce(a.extra_hours, 0))                 as extra_hours,
       sum(case a.status when 'present' then 1 when 'half' then 0.5
                         else 0 end) * standard_hours_per_day()
         + sum(coalesce(a.extra_hours, 0))             as labour_hours
from attendance_current a
join staff st        on st.id = a.staff_id
left join sections s on s.id = st.section_id
where st.employment_type <> 'contract'
group by 1, 2, 3, 4;

-- sales_by_section has NO ROW for a department that sold nothing, so
-- sales_value is NULL there and the ratio is NULL. A confident Rs 0.00
-- per labour hour would be an accusation built from an absence.
create view sales_per_labour_hour as
select h.restaurant_id, h.section_code, h.section_name, h.month,
       h.labour_hours, h.worked_days, h.extra_hours,
       sb.sales_value,
       case when h.labour_hours > 0 and sb.sales_value is not null
            then round(sb.sales_value / h.labour_hours, 2) end
         as sales_per_hour
from labour_hours_by_section h
left join sales_by_section sb
  on sb.restaurant_id = h.restaurant_id
 and sb.section_code  = h.section_code
 and sb.month         = h.month;

grant select on labour_hours_by_section, sales_per_labour_hour to kb_app;
