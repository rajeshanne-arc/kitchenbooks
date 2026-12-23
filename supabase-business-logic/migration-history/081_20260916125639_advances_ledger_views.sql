-- 0079: the three kinds, readable in one place.
--
-- NO "today" IN ANY OF THESE — they publish dates and the app compares
-- against its own business day. business_date() reads settings without
-- a tenant, and a view correct only while RLS filters it has no
-- correctness of its own.

-- what one person owes, and what that is worth against their pay.
-- THE EXPOSURE IS THE POINT: the thing that goes wrong with staff
-- lending is lending more than can be recovered before somebody leaves,
-- and a rupee figure alone does not say that. Months of salary does.
create view staff_owes as
select a.restaurant_id, a.staff_id, st.code, st.name, st.status as staff_status,
       st.base_salary,
       sum(a.amount) filter (where a.instalment is null
         and a.reverses_id is null
         and not exists (select 1 from staff_advances x where x.reverses_id = a.id)) as advances_given,
       sum(a.amount) filter (where a.instalment is not null
         and a.reverses_id is null
         and not exists (select 1 from staff_advances x where x.reverses_id = a.id)) as loans_given,
       max(a.instalment) as instalment,
       max(a.expected_end) as expected_end,
       coalesce((select sum(pl.advance_recovered) from payroll_lines pl
                  join payroll_runs r on r.id = pl.run_id
                 where pl.staff_id = a.staff_id and r.status <> 'void'), 0) as recovered,
       greatest(0,
         coalesce(sum(a.amount) filter (where a.reverses_id is null
           and not exists (select 1 from staff_advances x where x.reverses_id = a.id)), 0)
         - coalesce((select sum(pl.advance_recovered) from payroll_lines pl
                      join payroll_runs r on r.id = pl.run_id
                     where pl.staff_id = a.staff_id and r.status <> 'void'), 0)) as outstanding,
       case when st.base_salary is null or st.base_salary = 0 then null
            else round(greatest(0,
              coalesce(sum(a.amount) filter (where a.reverses_id is null
                and not exists (select 1 from staff_advances x where x.reverses_id = a.id)), 0)
              - coalesce((select sum(pl.advance_recovered) from payroll_lines pl
                           join payroll_runs r on r.id = pl.run_id
                          where pl.staff_id = a.staff_id and r.status <> 'void'), 0))
              / st.base_salary, 2) end as months_of_salary
from staff_advances a
join staff st on st.id = a.staff_id
group by a.restaurant_id, a.staff_id, st.code, st.name, st.status, st.base_salary;

-- a vendor holding our money. THE RISK IS NOT THE CREDIT, IT IS A
-- CREDIT NOBODY IS BUYING AGAINST: money with a supplier you have
-- stopped using never comes back as goods, so it has to be chased as
-- cash. days_since_last_bill is the whole signal.
create view vendor_credit as
select d.restaurant_id, d.vendor_id, v.code, v.name,
       -d.balance as credit,
       (select max(p.bill_date) from purchases p
         where p.vendor_id = v.id and p.reverses_id is null
           and not exists (select 1 from purchases x where x.reverses_id = p.id)) as last_bill,
       v.payment_terms
from vendor_dues d
join vendors v on v.id = d.vendor_id
where d.balance < 0;

-- one question: what has gone out and not come back.
create view advances_ledger as
select restaurant_id, 'salary advance' as kind, code as subject_code, name as subject,
       outstanding as amount, null::date as since, months_of_salary as exposure
from staff_owes where outstanding > 0 and instalment is null
union all
select restaurant_id, 'loan', code, name, outstanding, expected_end, months_of_salary
from staff_owes where outstanding > 0 and instalment is not null
union all
select restaurant_id, 'vendor credit', code, name, credit, last_bill, null
from vendor_credit;

alter view staff_owes       set (security_invoker = on);
alter view vendor_credit    set (security_invoker = on);
alter view advances_ledger  set (security_invoker = on);
grant select on staff_owes, vendor_credit, advances_ledger to kb_app;
