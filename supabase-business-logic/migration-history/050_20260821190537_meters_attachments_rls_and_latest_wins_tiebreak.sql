-- 0048: RLS on the three tables I created without it, and a structural
-- fix for the latest-wins tie.
--
-- MY ERROR, TWICE IN ONE MIGRATION. I created meters, meter_readings and
-- attachments with no RLS at all, then "fixed" the two views by setting
-- security_invoker — which bought nothing. A view running faithfully as
-- its caller, over base tables with NO POLICIES, still hands back every
-- tenant's rows. Only tier 3 caught it.
-- Nothing leaked because the tables are empty and every read names its
-- tenant — but that is the app's discipline standing in for the
-- database's backstop, which is exactly the state the RLS phase existed
-- to end.

do $$
declare t text;
begin
  for t in select unnest(array['meters','meter_readings','attachments'])
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('alter table public.%I force row level security', t);
    execute format(
      'create policy tenant_isolation on public.%I using '
      '(restaurant_id = current_setting(''app.restaurant_id'', true)::uuid) '
      'with check (restaurant_id = current_setting(''app.restaurant_id'', true)::uuid)', t);
  end loop;
end $$;

-- ---------- the tie, made impossible rather than merely untested ----------
-- created_at defaults to now(), which is the TRANSACTION timestamp and
-- does not advance within one. So every latest-wins view resolving by
-- created_at is correct only because the app happens to write one row
-- per key per transaction — an unwritten property, never tested until a
-- probe filed a correction that did not win.
-- A monotonic sequence breaks the tie in insertion order, so the rule
-- holds regardless of what the app does. created_at still leads, because
-- it is the truth across transactions; seq only decides ties inside one.

alter table attendance        add column seq bigserial;
alter table day_closes        add column seq bigserial;
alter table kitchen_closings  add column seq bigserial;
alter table meter_readings    add column seq bigserial;

create or replace view attendance_current as
select distinct on (staff_id, att_date)
       restaurant_id, staff_id, att_date, status, note, entered_by,
       created_at, extra_hours, seq
from attendance
order by staff_id, att_date, created_at desc, seq desc;

create or replace view day_close_current as
select distinct on (restaurant_id, close_date) *
from day_closes
order by restaurant_id, close_date, created_at desc, seq desc;

create or replace view kitchen_closing_current as
select distinct on (restaurant_id, section_id, close_date) *
from kitchen_closings
order by restaurant_id, section_id, close_date, created_at desc, seq desc;

create or replace view meter_reading_current as
select distinct on (meter_id, read_date) *
from meter_readings
order by meter_id, read_date, created_at desc, seq desc;

-- CREATE OR REPLACE VIEW DROPS reloptions — the rule I wrote this
-- morning and broke by lunchtime. Setting it again, in the same
-- migration, as the rule requires.
alter view attendance_current       set (security_invoker = on);
alter view day_close_current        set (security_invoker = on);
alter view kitchen_closing_current  set (security_invoker = on);
alter view meter_reading_current    set (security_invoker = on);
