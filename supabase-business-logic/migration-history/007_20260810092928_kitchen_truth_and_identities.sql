-- 0007: kitchen closings (VALUE per section — onions become gravy; value
-- survives transformation, quantity does not), kitchen wastage, true food
-- cost, and app users for role-based access.
-- Closings: latest row per (section, date) wins — corrections are re-files.
-- Food cost only exists once a month HAS an ending closing; before that it
-- reads pending, never a confident wrong number.

create table kitchen_closings (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  section_id uuid not null references sections(id),
  close_date date not null,
  closing_value numeric not null check (closing_value >= 0),
  note text, entered_by text,
  created_at timestamptz not null default now()
);

create view kitchen_closing_current as
select distinct on (restaurant_id, section_id, close_date) *
from kitchen_closings
order by restaurant_id, section_id, close_date, created_at desc;

create table kitchen_wastage (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  section_id uuid not null references sections(id),
  waste_date date not null,
  item_id uuid references items(id),     -- optional detail
  qty numeric,
  value numeric not null,
  reason text not null,
  note text,
  reverses_id uuid references kitchen_wastage(id),
  entered_by text,
  created_at timestamptz not null default now()
);

create view section_food_cost as
select m.restaurant_id, m.section_code, m.section_name, m.month,
       coalesce(op.closing_value, 0)             as opening_value,
       m.consumed_value                          as issued_value,
       en.closing_value                          as ending_value,
       coalesce(kw.val, 0)                       as kitchen_wastage,
       case when en.closing_value is not null
            then coalesce(op.closing_value, 0) + m.consumed_value
                   - en.closing_value end        as consumed_total,
       s.sales_value,
       case when en.closing_value is not null and s.sales_value > 0
            then round(100 * (coalesce(op.closing_value, 0)
                   + m.consumed_value - en.closing_value)
                   / s.sales_value, 1) end       as food_cost_pct
from section_consumption m
join sections sec
  on sec.restaurant_id = m.restaurant_id and sec.code = m.section_code
left join lateral (
  select closing_value from kitchen_closing_current c
  where c.section_id = sec.id and c.close_date < m.month
  order by close_date desc limit 1) op on true
left join lateral (
  select closing_value from kitchen_closing_current c
  where c.section_id = sec.id
    and c.close_date >= m.month
    and c.close_date <  (m.month + interval '1 month')
  order by close_date desc limit 1) en on true
left join (select restaurant_id, section_id,
                  date_trunc('month', waste_date)::date as mth, sum(value) as val
           from kitchen_wastage group by 1, 2, 3) kw
  on kw.section_id = sec.id and kw.mth = m.month
left join sales_by_section s
  on s.restaurant_id = m.restaurant_id
 and s.section_code  = m.section_code and s.month = m.month;

create view missing_closes as
select s.restaurant_id, s.business_date
from sales_by_day s
left join day_close_current d
  on d.restaurant_id = s.restaurant_id and d.close_date = s.business_date
where d.id is null;

-- identities: app-level users. All data access stays server-side, so role
-- gates live in the app; entered_by becomes a real person at last.
create table app_users (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  username text not null,
  display_name text not null,
  role text not null check (role in ('owner','manager','chef','store','cashier')),
  staff_id uuid references staff(id),
  password_hash text not null,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now()
);
create unique index app_users_username_uq
  on app_users (restaurant_id, lower(username));

grant select on kitchen_closings, kitchen_closing_current, kitchen_wastage,
                section_food_cost, missing_closes, app_users to kb_app;
grant insert on kitchen_closings, kitchen_wastage, app_users to kb_app;
grant update (display_name, role, staff_id, password_hash, status)
  on app_users to kb_app;
