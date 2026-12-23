-- 0030: what the Staff dashboard needs. Three views existed —
-- attendance_current, labour_cost_by_section, staff_fund_balance — and
-- none of them answers how the money on people is being spent.

-- the three-way split with sales beside it. Labour as a percentage of
-- sales is THE restaurant labour metric; without a denominator it says
-- "cannot be assessed" rather than a confident zero.
create view labour_summary as
select m.restaurant_id, m.month,
       coalesce(w.wages, 0)                as wages,
       coalesce(c.contract, 0)             as contract,
       coalesce(k.casual, 0)               as casual,
       coalesce(w.wages,0) + coalesce(c.contract,0) + coalesce(k.casual,0)
                                           as total_labour,
       s.revenue,
       case when s.revenue > 0
            then round(100 * (coalesce(w.wages,0) + coalesce(c.contract,0)
                 + coalesce(k.casual,0)) / s.revenue, 1) end
                                           as labour_pct_of_sales,
       coalesce(h.heads, 0)                as active_heads,
       case when coalesce(h.heads,0) > 0
            then round((coalesce(w.wages,0) + coalesce(c.contract,0)
                 + coalesce(k.casual,0)) / h.heads) end as cost_per_head
from (select restaurant_id, month from labour_cost_by_section
      union select restaurant_id, date_trunc('month',bill_date)::date from contract_bills
      union select restaurant_id, date_trunc('month',work_date)::date from casual_labour
     ) m
left join (select restaurant_id, month, sum(labour_cost) wages
           from labour_cost_by_section group by 1,2) w
  on w.restaurant_id=m.restaurant_id and w.month=m.month
left join (select restaurant_id, date_trunc('month',bill_date)::date mth,
                  sum(amount) contract from contract_bills group by 1,2) c
  on c.restaurant_id=m.restaurant_id and c.mth=m.month
left join (select restaurant_id, date_trunc('month',work_date)::date mth,
                  sum(amount) casual from casual_labour group by 1,2) k
  on k.restaurant_id=m.restaurant_id and k.mth=m.month
left join (select restaurant_id, date_trunc('month',business_date)::date mth,
                  sum(revenue) revenue from sales_by_day group by 1,2) s
  on s.restaurant_id=m.restaurant_id and s.mth=m.month
left join (select restaurant_id, count(*) heads from staff
           where status='active' and employment_type <> 'contract'
           group by 1) h on h.restaurant_id=m.restaurant_id;

-- days present, absent, on leave, per person per month. Nothing
-- computed this, so "who is absent most" could not be asked.
create view attendance_summary as
select a.restaurant_id, s.id as staff_id, s.code, s.name,
       sec.code as section_code, sec.name as section_name,
       date_trunc('month', a.att_date)::date as month,
       count(*)                                          as days_marked,
       count(*) filter (where a.status='present')         as present,
       count(*) filter (where a.status='half')            as half,
       count(*) filter (where a.status='off')             as off_days,
       count(*) filter (where a.status='leave')           as leave_days,
       count(*) filter (where a.status='absent')          as absent,
       round(100.0 * count(*) filter (where a.status='absent')
             / nullif(count(*),0), 1)                     as absent_pct
from attendance_current a
join staff s        on s.id = a.staff_id
left join sections sec on sec.id = s.section_id
group by 1,2,3,4,5,6,7;

-- money lent and not yet recovered, per person
create view advances_outstanding as
select s.restaurant_id, s.id as staff_id, s.code, s.name,
       coalesce(a.given, 0)                     as given,
       coalesce(r.recovered, 0)                 as recovered,
       coalesce(a.given,0) - coalesce(r.recovered,0) as outstanding,
       a.last_advance
from staff s
left join (select staff_id, sum(amount) given, max(adv_date) last_advance
           from staff_advances where reverses_id is null group by 1) a
  on a.staff_id = s.id
left join (select l.staff_id, sum(l.advance_recovered) recovered
           from payroll_lines l join payroll_runs p on p.id = l.run_id
           where p.status in ('approved','paid') group by 1) r
  on r.staff_id = s.id
where coalesce(a.given,0) - coalesce(r.recovered,0) <> 0;

-- headcount and payroll weight by department and grade
create view headcount_by_section as
select s.restaurant_id,
       coalesce(sec.code, '—')          as section_code,
       coalesce(sec.name, 'Unassigned') as section_name,
       coalesce(sec.dept_group, '—')    as dept_group,
       s.employment_type,
       count(*)                                            as heads,
       count(*) filter (where s.base_salary is null)        as no_salary_set,
       sum(coalesce(s.base_salary, 0))                      as monthly_salary_bill
from staff s
left join sections sec on sec.id = s.section_id
where s.status = 'active'
group by 1,2,3,4,5;

grant select on labour_summary, attendance_summary,
                advances_outstanding, headcount_by_section to kb_app;
