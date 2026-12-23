-- 0032: what a person has actually been paid, run by run.
-- attendance_summary and advances_outstanding already answer their
-- halves; this is the missing one — payroll_lines carries the figures
-- but only payroll_runs knows the period and whether it was approved.

create view staff_payroll_history as
select r.restaurant_id, l.staff_id, s.code, s.name,
       r.id as run_id, r.doc_no, r.period_start, r.period_end, r.status,
       l.days_in_period, l.days_paid,
       l.base_salary, l.earned, l.overtime,
       l.advance_recovered, l.other_deduction, l.withholding,
       l.net_payable, l.paid_on, l.pay_mode,
       r.approved_by, r.approved_at
from payroll_lines l
join payroll_runs r on r.id = l.run_id
join staff s        on s.id = l.staff_id
where r.status <> 'cancelled';

grant select on staff_payroll_history to kb_app;
