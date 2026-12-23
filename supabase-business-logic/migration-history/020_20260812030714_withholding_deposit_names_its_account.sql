-- 0017: a deposited withholding leaves a real bank account. Migration
-- 0016 hardcoded null::uuid for it, which made every challan permanently
-- unreconcilable and a standing entry in the unaccounted-movements count.
-- Same fault as everywhere else: recorded, but not carried to the number
-- that depends on it.

alter table withholdings add column account_id uuid references money_accounts(id);
grant update (deposited_on, challan_ref, note, account_id) on withholdings to kb_app;

create or replace view money_movements as
select p.restaurant_id, 'Payment' as kind, p.doc_no, p.paid_date as move_date,
       p.account_id, -p.amount as amount, v.name as party,
       coalesce(p.note,'') as narration, p.entered_by, p.created_at,
       'payment' as entity_type, p.id as entity_id
from payments p join vendors v on v.id = p.vendor_id
union all
select e.restaurant_id, 'Expense', e.doc_no, e.expense_date, e.account_id,
       -e.amount, coalesce(e.payee, e.category), coalesce(e.note,''),
       e.entered_by, e.created_at, 'expense', e.id
from expenses e
union all
select c.restaurant_id, 'Voucher', c.doc_no, c.voucher_date, c.account_id,
       -c.amount, c.paid_to, coalesce(c.note, c.category),
       c.entered_by, c.created_at, 'cash_voucher', c.id
from cash_vouchers c
union all
select o.restaurant_id, 'Other income', null, o.income_date, o.account_id,
       o.amount, coalesce(o.buyer, o.item), o.item,
       o.entered_by, o.created_at, 'other_income', o.id
from other_income o
union all
select b.restaurant_id, 'Contract bill', b.doc_no, b.bill_date, b.account_id,
       -b.amount, b.vendor_name, coalesce(b.note, b.service, ''),
       b.entered_by, b.created_at, 'contract_bill', b.id
from contract_bills b
union all
select l.restaurant_id, 'Casual labour', l.doc_no, l.work_date, l.account_id,
       -l.amount, coalesce(l.description,'Casual labour'), coalesce(l.note,''),
       l.entered_by, l.created_at, 'casual_labour', l.id
from casual_labour l
union all
select a.restaurant_id, 'Staff advance', a.doc_no, a.adv_date, a.account_id,
       -a.amount, s.name, coalesce(a.note,''),
       a.entered_by, a.created_at, 'staff_advance', a.id
from staff_advances a join staff s on s.id = a.staff_id
union all
select t.restaurant_id, 'Settlement', null, t.received_date, t.account_id,
       t.amount_received, t.partner, coalesce(t.note, t.reference, ''),
       t.entered_by, t.created_at, 'settlement', t.id
from partner_settlements t
union all
select f.restaurant_id, 'Staff fund', null, f.move_date, f.account_id,
       case f.direction when 'collected' then f.amount else -f.amount end,
       coalesce(f.source,'Staff fund'), coalesce(f.note,''),
       f.entered_by, f.created_at, 'staff_fund', f.id
from staff_fund_movements f
union all
select r.restaurant_id, 'Payroll', r.doc_no, l.paid_on, l.account_id,
       -l.net_payable, s.name,
       'Salary ' || to_char(r.period_start, 'Mon YYYY'),
       coalesce(r.approved_by, r.prepared_by), r.prepared_at,
       'payroll_line', l.id
from payroll_lines l
join payroll_runs r on r.id = l.run_id
join staff s        on s.id = l.staff_id
where l.paid_on is not null
union all
select w.restaurant_id, 'Tax deposited', w.challan_ref, w.deposited_on,
       w.account_id, -w.amount, w.party,
       coalesce(w.regime_code, 'Withholding'),
       w.entered_by, w.created_at, 'withholding', w.id
from withholdings w where w.deposited_on is not null;
