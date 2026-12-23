-- 0015: the registers. Every one is a projection — nothing is recorded
-- twice. This is the accountant's view of events the operators already
-- entered, re-cut by money instead of by operation.

create view money_movements as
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
from staff_fund_movements f;

create view account_balances as
select a.restaurant_id, a.id as account_id, a.name, a.kind, a.identifier,
       a.opening_balance,
       coalesce(m.moved, 0) as movements,
       a.opening_balance + coalesce(m.moved, 0) as balance,
       m.last_move
from money_accounts a
left join (select account_id, sum(amount) moved, max(move_date) last_move
           from money_movements group by 1) m on m.account_id = a.id
where a.status = 'active';

create view purchase_register as
select p.restaurant_id, p.doc_no, p.bill_date, p.bill_no,
       v.code as vendor_code, v.name as vendor, v.gstin,
       p.goods_total as taxable_value, p.gst_total, p.transport,
       p.bill_total, (p.reverses_id is not null) as is_reversal,
       p.entered_by, p.id as purchase_id
from purchases p join vendors v on v.id = p.vendor_id;

create view sales_register as
select restaurant_id, business_date, channel,
       sum(subtotal)       filter (where status_class='revenue') as taxable_value,
       sum(tax)            filter (where status_class='revenue') as tax_collected,
       sum(service_charge) filter (where status_class='revenue') as service_charge,
       sum(container)      filter (where status_class='revenue') as container,
       sum(round_off)      filter (where status_class='revenue') as round_off,
       sum(order_total)    filter (where status_class='revenue') as gross
from sales_current group by 1, 2, 3;

create view vendor_statement as
select v.restaurant_id, v.id as vendor_id, v.code, v.name, v.gstin,
       v.opening_balance, m.move_date, m.kind, m.doc_no, m.narration,
       m.debit, m.credit
from vendors v
join lateral (
  select p.bill_date as move_date, 'Bill' as kind, p.doc_no,
         coalesce(p.bill_no,'') as narration,
         p.bill_total as debit, 0::numeric as credit
  from purchases p where p.vendor_id = v.id
  union all
  select pay.paid_date, 'Payment', pay.doc_no, coalesce(pay.note,''),
         0, pay.amount
  from payments pay where pay.vendor_id = v.id
) m on true;

-- what the aggregators owe right now. Matched on channel name — the app
-- must surface any channel with no matching partner rather than dropping it.
create view aggregator_receivable as
select pt.restaurant_id, pt.name as partner, pt.agreed_commission_pct,
       coalesce(s.gross, 0)                            as gross_billed,
       coalesce(st.received, 0)                        as received,
       coalesce(s.gross, 0) - coalesce(st.received, 0) as outstanding,
       st.last_settled
from partners pt
left join (select restaurant_id, channel, sum(order_total) gross
           from sales_current where status_class='revenue'
           group by 1,2) s
  on s.restaurant_id = pt.restaurant_id and s.channel ilike pt.name
left join (select restaurant_id, partner, sum(amount_received) received,
                  max(received_date) last_settled
           from partner_settlements group by 1,2) st
  on st.restaurant_id = pt.restaurant_id and st.partner = pt.name
where pt.status = 'active';

create view staff_fund_balance as
select r.id as restaurant_id,
       coalesce(pos.collected, 0) + coalesce(mv.collected, 0) as collected,
       coalesce(mv.distributed, 0)                            as distributed,
       coalesce(pos.collected, 0) + coalesce(mv.collected, 0)
         - coalesce(mv.distributed, 0)                        as owed_to_staff
from restaurants r
left join (select restaurant_id, sum(service_charge) collected
           from sales_current where status_class='revenue' group by 1) pos
  on pos.restaurant_id = r.id
left join (select restaurant_id,
             sum(amount) filter (where direction='collected')   collected,
             sum(amount) filter (where direction='distributed') distributed
           from staff_fund_movements group by 1) mv
  on mv.restaurant_id = r.id;

create view open_queries as
select q.restaurant_id, q.assigned_role, q.status, q.entity_type,
       q.entity_id, q.entity_date, q.question, q.answer,
       q.raised_by, q.raised_at, q.answered_by, q.answered_at, q.id
from queries q where q.status <> 'resolved';

create view closed_periods as
select restaurant_id, period_start, period_end, closed_at, closed_by
from period_closes where reopened_at is null;

-- the CA's real question: is this complete?
create view books_completeness as
select r.id as restaurant_id, d.severity, d.what, d.n
from restaurants r
cross join lateral (values
  ('STOPS THE SUM',
   'Days with sales but no cash close',
   (select count(*) from missing_closes m where m.restaurant_id = r.id)),
  ('STOPS THE SUM',
   'Money movements with no account named',
   (select count(*) from money_movements mm
     where mm.restaurant_id = r.id and mm.account_id is null)),
  ('MAKES IT DOUBTFUL',
   'Open queries awaiting an answer',
   (select count(*) from open_queries q where q.restaurant_id = r.id)),
  ('MAKES IT DOUBTFUL',
   'Purchases with no bill number',
   (select count(*) from purchases p
     where p.restaurant_id = r.id and coalesce(p.bill_no,'') = '')),
  ('NOTED',
   'Active vendors with no tax registration recorded',
   (select count(*) from vendors v
     where v.restaurant_id = r.id and v.status='active'
       and coalesce(v.gstin,'') = ''))
) as d(severity, what, n)
where d.n > 0;

grant select on money_movements, account_balances, purchase_register,
                sales_register, vendor_statement, aggregator_receivable,
                staff_fund_balance, open_queries, closed_periods,
                books_completeness to kb_app;
