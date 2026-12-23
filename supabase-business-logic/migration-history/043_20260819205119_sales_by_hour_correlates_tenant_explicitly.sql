-- 0041: correctness must not depend on RLS.
--
-- sales_by_hour read the timezone as an uncorrelated subquery over
-- settings. Under kb_app with RLS that returns exactly one row, so it
-- worked. As postgres — which bypasses RLS — it returned two rows the
-- moment a second tenant existed, and the view raised 21000.
--
-- The bug is not the error; the error is the lucky part. A view that is
-- correct ONLY because a security policy happens to be filtering it has
-- no correctness of its own, and the day anything reads it outside a
-- tenant-announcing transaction it is wrong rather than loud. RLS is
-- defence in depth, never the arithmetic.
--
-- restaurant_id is in scope here, so correlate on it. business_date()
-- and standard_hours_per_day() keep the uncorrelated form deliberately:
-- taking no restaurant argument IS their security property, and they are
-- only ever called inside an announced transaction.

create or replace view sales_by_hour as
select sc.restaurant_id, sc.business_date,
       extract(hour from sc.order_time at time zone coalesce(
         (select s.value from settings s
           where s.key = 'timezone'
             and s.restaurant_id = sc.restaurant_id),
         'UTC'))::int as hour,
       count(*)            as orders,
       sum(sc.covers)      as covers,
       sum(sc.order_total) as revenue,
       sum(sc.order_total) / nullif(sum(sc.covers), 0) as per_cover
from sales_current sc
where sc.status_class = 'revenue' and sc.order_time is not null
group by 1, 2, 3;
