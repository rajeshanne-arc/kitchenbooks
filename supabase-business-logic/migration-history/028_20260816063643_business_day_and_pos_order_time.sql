-- 0025: the business day.
--
-- A restaurant serving past midnight has a day that does not end at
-- midnight. PetPooja already knows this — it sends business_date, so an
-- order at 00:30 lands on the previous night. Everything KitchenBooks
-- records itself defaults to the CALENDAR date, so a cashier closing at
-- 00:30 files against 12 Aug while the sales sit on 11 Aug, and
-- day_close_ladder joins the drawer to the wrong day's POS cash.
-- Thrayam's own data has orders at 00:04, 00:21 and 01:35.
--
-- Two settings, because both vary by restaurant and neither should be
-- hardcoded: the timezone, and the hour the business day begins.
-- 00:00 makes the function a no-op, which is correct for anywhere that
-- closes before midnight.

create function business_date(p_at timestamptz default now())
returns date
language sql
stable
as $$
  select (
    (p_at at time zone coalesce(
        (select value from settings where key = 'timezone'), 'UTC'))
    - coalesce(
        (select value from settings where key = 'business_day_start'),
        '00:00')::interval
  )::date
$$;
-- No restaurant parameter by design: settings is RLS'd, so the function
-- can only ever read the tenant announced on the current transaction.
-- Passing an id would allow asking for someone else's day.

grant execute on function business_date(timestamptz) to kb_app;

-- captured so hourly analysis is possible at all, and so our business
-- day can be checked against PetPooja's rather than assumed to agree
alter table pos_orders add column order_time timestamptz;

-- where PetPooja's business_date and ours disagree. Empty until
-- order_time is populated by the fetch; that emptiness is honest, not
-- a pass.
create view business_day_disagreements as
select o.restaurant_id, o.business_date as pos_says,
       business_date(o.order_time) as we_say,
       count(*) as orders,
       min(o.order_time) as earliest,
       max(o.order_time) as latest
from pos_orders o
where o.order_time is not null
  and o.business_date <> business_date(o.order_time)
group by 1, 2, 3;

grant select on business_day_disagreements to kb_app;

-- Thrayam: Asia/Kolkata, day starts 05:00. 05:00 is a guess sitting
-- between the latest observed order (01:35) and the earliest plausible
-- delivery. IT MUST BE SET TO WHATEVER PETPOOJA IS CONFIGURED TO —
-- if the two disagree, orders in the gap land on different days in the
-- two systems and the drawer will not reconcile.
insert into settings (restaurant_id, key, value)
select id, 'timezone', 'Asia/Kolkata' from restaurants
on conflict do nothing;

insert into settings (restaurant_id, key, value)
select id, 'business_day_start', '05:00' from restaurants
on conflict do nothing;
