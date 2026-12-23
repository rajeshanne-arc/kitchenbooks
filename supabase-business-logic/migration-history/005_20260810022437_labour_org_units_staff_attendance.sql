-- 0005: labour — org units unify into sections (ONE vocabulary table),
-- staff master, append-only attendance, and the join paying off:
-- section_costs = consumption + labour, per section, per month.
--
-- Sections IS the shared vocabulary made physical: the same row is a dish
-- code, an issue destination, and a staff posting. dept_group bands the
-- roster (Management, Support, Kitchen, Service, Bar).
--
-- Staff: code E### is flat and permanent — no department inside it, a move
-- is one column. section_id NULL means UNASSIGNED and must render loudly.
-- Deliberately ABSENT until real auth: aadhaar, pan, bank details.
--
-- Attendance: append-only, latest row per (staff, date) wins — corrections
-- are new rows, history preserved, and one effective row per day makes the
-- 34-paid-days-in-a-30-day-month overpay structurally impossible.
-- Weekly off is PAID (present=1, half=0.5, off=1, leave/absent=0) — a
-- stated assumption Rajesh can change, not a hidden one.
-- Contract staff are billed by their vendor: excluded from labour cost.

alter table sections add column dept_group text not null default 'Kitchen'
  check (dept_group in ('Management','Support','Kitchen','Service','Bar'));

update sections set dept_group = 'Bar' where code = 'BR';
-- SI NI CH CT TD BK SF remain 'Kitchen'

insert into sections (restaurant_id, code, name, sort_order, dept_group)
select r.id, v.code, v.name, v.ord, v.grp
from restaurants r,
     (values ('KS','KST',9,'Kitchen'),
             ('SV','Service',10,'Service'),
             ('HK','Housekeeping',11,'Support'),
             ('ST','Store',12,'Support'),
             ('AC','Accounts',13,'Support'),
             ('MG','Management',14,'Management'),
             ('VL','Valet',15,'Support'),
             ('SC','Security',16,'Support')) as v(code,name,ord,grp)
where r.name = 'Thrayam';

create table staff (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  code text not null,
  name text not null,
  designation text,
  section_id uuid references sections(id),
  grade text check (grade in ('L1','L2','L3','L4','L5','L6','L7')),
  employment_type text not null default 'full_time'
    check (employment_type in ('full_time','trainee','contract')),
  base_salary numeric,
  pay_mode text check (pay_mode in ('account','cash')),
  joined date,
  left_date date,
  reports_to uuid references staff(id),
  phone text,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, code)
);

create table attendance (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  att_date date not null,
  staff_id uuid not null references staff(id),
  status text not null
    check (status in ('present','half','off','leave','absent')),
  note text,
  entered_by text,
  created_at timestamptz not null default now()
);

create view attendance_current as
select distinct on (staff_id, att_date)
       restaurant_id, staff_id, att_date, status, note, entered_by, created_at
from attendance
order by staff_id, att_date, created_at desc;

create view labour_cost_by_section as
select st.restaurant_id,
       coalesce(s.code, '—')          as section_code,
       coalesce(s.name, 'Unassigned') as section_name,
       date_trunc('month', a.att_date)::date as month,
       sum( coalesce(st.base_salary, 0)
            * case a.status when 'present' then 1
                            when 'half'    then 0.5
                            when 'off'     then 1
                            else 0 end
            / extract(day from (date_trunc('month', a.att_date)
                                + interval '1 month - 1 day'))::numeric
          ) as labour_cost,
       count(*) filter (where st.section_id is null)   as unassigned_marks,
       count(*) filter (where st.base_salary is null
                          and a.status in ('present','half','off'))
                                                       as unsalaried_marks
from attendance_current a
join staff st      on st.id = a.staff_id
left join sections s on s.id = st.section_id
where st.employment_type <> 'contract'
group by 1, 2, 3, 4;

create view section_costs as
select coalesce(c.restaurant_id, l.restaurant_id) as restaurant_id,
       coalesce(c.section_code, l.section_code)   as section_code,
       coalesce(c.section_name, l.section_name)   as section_name,
       coalesce(c.month, l.month)                 as month,
       coalesce(c.consumed_value, 0)              as consumption,
       coalesce(l.labour_cost, 0)                 as labour,
       coalesce(c.consumed_value, 0)
         + coalesce(l.labour_cost, 0)             as total_cost
from section_consumption c
full join labour_cost_by_section l
  on  l.restaurant_id = c.restaurant_id
  and l.section_code  = c.section_code
  and l.month         = c.month;

grant select on staff, attendance, attendance_current,
                labour_cost_by_section, section_costs to kb_app;
grant insert on staff, attendance to kb_app;
grant update (name, designation, section_id, grade, employment_type,
              base_salary, pay_mode, joined, left_date, reports_to,
              phone, status)
  on staff to kb_app;
