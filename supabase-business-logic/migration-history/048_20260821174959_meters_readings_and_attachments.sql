-- 0046: utility meters, and the app's first attachment mechanism.
--
-- GAS IS A CHOICE, NOT AN ADDITION. Thrayam buys 19.2 kg cylinders —
-- 4 cans, Rs 12,100 — so gas is ALREADY stock. Enabling a gas meter
-- beside cylinder issues would count the same gas twice. The setting
-- says HOW gas is measured here: 'cylinders' (issue the cylinder on the
-- day it is connected, which is what consumption means for a cylinder)
-- or 'meter' (piped, read daily). The app must refuse meter readings
-- for a kind the restaurant has not enabled.
--
-- A MISSED READING BREAKS TWO DAYS, NOT ONE. Read Monday and Wednesday
-- and Wednesday holds two days' consumption. days_spanned says so and
-- the app must NEVER divide it silently — halving invents a number.
--
-- THE RATE IS AN ESTIMATE. Electricity is slabbed, so the true unit cost
-- depends on the month's total. assumed_rate prices the day; the actual
-- bill reconciles at month end. Say "estimated" wherever it is shown.

create table meters (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  name text not null,
  kind text not null check (kind in ('electricity','gas','water','other')),
  unit text not null,
  assumed_rate numeric,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, name)
);

create table meter_readings (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  meter_id uuid not null references meters(id),
  read_date date not null,
  reading numeric not null check (reading >= 0),
  note text,
  entered_by text,
  created_at timestamptz not null default now()
);
-- latest reading per meter per day wins; a correction is a new row, as
-- everywhere else
create view meter_reading_current as
select distinct on (meter_id, read_date) *
from meter_readings
order by meter_id, read_date, created_at desc;

create view meter_consumption as
select r.restaurant_id, m.id as meter_id, m.name, m.kind, m.unit,
       m.assumed_rate, r.read_date, r.reading,
       lag(r.reading)   over w as previous_reading,
       lag(r.read_date) over w as previous_date,
       r.reading - lag(r.reading) over w                as units,
       (r.read_date - lag(r.read_date) over w)          as days_spanned,
       (r.reading - lag(r.reading) over w) * m.assumed_rate as estimated_cost
from meter_reading_current r
join meters m on m.id = r.meter_id
window w as (partition by r.meter_id order by r.read_date);

-- ---------- attachments: the app's first file capability ----------
-- Deliberately GENERAL, not meter-specific. A meter photo, a bill photo,
-- a complaint photo and a bank statement are the same problem, and
-- "show me the bill" is the single most common thing an accountant asks.
-- entity_type/entity_id are polymorphic like queries — a file can hang
-- off anything. storage_key is backend-agnostic: whatever store is
-- chosen, this holds the key and never the bytes.
create table attachments (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  entity_type text not null,
  entity_id uuid,
  kind text not null default 'photo'
    check (kind in ('photo','document','statement','other')),
  storage_key text not null,
  filename text,
  mime_type text,
  byte_size bigint,
  caption text,
  uploaded_by text,
  created_at timestamptz not null default now()
);
create index attachments_entity_idx on attachments (restaurant_id, entity_type, entity_id);

grant select on meters, meter_readings, meter_reading_current,
                meter_consumption, attachments to kb_app;
grant insert on meters, meter_readings, attachments to kb_app;
grant update (name, unit, assumed_rate, status) on meters to kb_app;
grant update (caption) on attachments to kb_app;

-- how gas is measured. 'cylinders' is the default because that is what
-- Thrayam does and what most Indian independents do.
insert into settings (restaurant_id, key, value)
select id, 'gas_measurement', 'cylinders' from restaurants
on conflict do nothing;
insert into settings (restaurant_id, key, value)
select id, 'electricity_metering', 'off' from restaurants
on conflict do nothing;
