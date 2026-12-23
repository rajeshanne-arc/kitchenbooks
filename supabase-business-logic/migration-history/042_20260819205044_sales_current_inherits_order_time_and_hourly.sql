-- 0040: sales_current never saw order_time, and the hourly view it feeds.
--
-- THE RULE IS BROADER THAN WE RECORDED IT. AGENTS.md says "a view built
-- on explicit columns never inherits" — true, but sales_current was
-- written `select o.*` and STILL did not inherit, because Postgres
-- expands the star at creation and stores the resolved column list.
-- So: NO VIEW EVER INHERITS A NEW COLUMN. Not with named columns, not
-- with a star. Adding a column to a table means every view over it that
-- should carry it must be replaced. And the failure is silent in the
-- worst way — the column exists, every query against the TABLE sees it,
-- and only queries against the VIEW come up short.
-- Second instance: attendance_current, four migrations ago.

create or replace view sales_current as
select o.id, o.fetch_id, o.restaurant_id, o.business_date, o.pos_order_id,
       o.channel, o.order_type, o.payment_mode, o.covers, o.status_raw,
       o.status_class, o.subtotal, o.discount, o.tax, o.service_charge,
       o.container, o.round_off, o.order_total, o.order_time
from pos_orders o
join latest_fetches lf on lf.id = o.fetch_id;

-- Hours are LOCAL, read from the tenant's own timezone, because "the 8pm
-- rush" is a wall-clock fact and order_time is a timestamptz.
create view sales_by_hour as
select sc.restaurant_id, sc.business_date,
       extract(hour from sc.order_time at time zone coalesce(
         (select value from settings where key = 'timezone'), 'UTC'))::int as hour,
       count(*)            as orders,
       sum(sc.covers)      as covers,
       sum(sc.order_total) as revenue,
       sum(sc.order_total) / nullif(sum(sc.covers), 0) as per_cover
from sales_current sc
where sc.status_class = 'revenue' and sc.order_time is not null
group by 1, 2, 3;

grant select on sales_by_hour to kb_app;
