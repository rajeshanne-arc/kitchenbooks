-- 0034: a second tenant whose only purpose is being written to by gates.
--
-- WHY: write probes must go through the app's own front door, so they
-- cannot roll back, and attendance is INSERT-only with no DELETE grant —
-- correctly. Sentinel rows were accumulating in Thrayam's books. A probe
-- tenant moves them somewhere harmless AND makes every gate run exercise
-- tenant isolation, which is the acceptance test made permanent rather
-- than a workaround.
--
-- Seeded the way PROVISIONING will have to be. This is the first real
-- instance of creating a tenant, so treat it as the specification:
-- sections, list vocabulary, course targets, expense kinds and settings
-- are per-tenant; categories, units and starter_library are global.

with newr as (
  insert into restaurants (name) values ('ZZ Probe Tenant') returning id
),
src as (select id from restaurants where name = 'Thrayam'),
sec as (
  insert into sections (restaurant_id, code, name, sort_order,
                        dept_group, dept_kind, codes_dishes, receives_stock)
  select n.id, s.code, s.name, s.sort_order,
         s.dept_group, s.dept_kind, s.codes_dishes, s.receives_stock
  from newr n, src, sections s
  where s.restaurant_id = src.id
  returning id, restaurant_id, code
),
lists as (
  insert into list_options (restaurant_id, list_key, value, sort_order)
  select n.id, l.list_key, l.value, l.sort_order
  from newr n, src, list_options l
  where l.restaurant_id = src.id
  returning 1
),
targets as (
  insert into course_targets (restaurant_id, course, target_pct, sort_order)
  select n.id, c.course, c.target_pct, c.sort_order
  from newr n, src, course_targets c
  where c.restaurant_id = src.id
  returning 1
),
kinds as (
  insert into expense_category_kinds (restaurant_id, category, kind)
  select n.id, k.category, k.kind
  from newr n, src, expense_category_kinds k
  where k.restaurant_id = src.id
  returning 1
),
sets as (
  insert into settings (restaurant_id, key, value)
  select n.id, v.k, v.v from newr n,
   (values ('timezone','Asia/Kolkata'),
           ('business_day_start','05:00'),
           ('standard_hours_per_day','8'),
           ('fy_start_month','4'),
           ('input_tax_creditable','false')) as v(k, v)
  returning 1
)
insert into staff (restaurant_id, code, name, designation, section_id,
                   grade, employment_type, base_salary, pay_mode, status)
select sec.restaurant_id, p.code, p.name, p.designation, sec.id,
       p.grade, 'full_time', p.salary, 'account', 'active'
from sec,
 (values ('E001','Probe Cook','Commi 1','CH','L5',24000::numeric),
         ('E002','Probe Server','Steward','SV','L5',16000::numeric)
 ) as p(code, name, designation, sec_code, grade, salary)
where sec.code = p.sec_code;
