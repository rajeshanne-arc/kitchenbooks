-- 0016: bank reconciliation, and closing two holes in money_movements.
--
-- HOLE 1 (mine): payroll_lines never reached the register. For 65 staff
-- that is the largest monthly outflow in the business, invisible to the
-- bank book — a reconciliation would be permanently off by it. Sixth
-- instance of "recorded, but not carried to the number that depends on
-- it" (is_stock_purchase, is_casual_labour, catering_id, issues.session,
-- recipes.output_qty).
-- HOLE 2: a deposited withholding is money leaving an account too.
--
-- A CASH ACCOUNT'S BALANCE IS A PHYSICAL FACT, NOT A DERIVATION. The
-- till is counted every night by the day close ladder, which is already
-- debugged and trusted. Summing movements to a second cash figure would
-- create two sources of truth for one number. So account_balances reads
-- the COUNT for the till and computes only for bank-like accounts —
-- the same reasoning that made drawer-paid stock safe in COGS, where
-- closing stock is counted rather than derived.

alter table money_accounts add column is_till boolean not null default false;

-- ---------- payroll and withholding reach the register ----------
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
-- HOLE 1 CLOSED. net_payable is the cash that actually left: advances
-- were already a movement when given, and withholding leaves separately
-- when deposited. Only lines actually paid appear.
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
-- HOLE 2 CLOSED: a deposited withholding is money out.
select w.restaurant_id, 'Tax deposited', w.challan_ref, w.deposited_on,
       null::uuid, -w.amount, w.party,
       coalesce(w.regime_code, 'Withholding'),
       w.entered_by, w.created_at, 'withholding', w.id
from withholdings w where w.deposited_on is not null;

create or replace view account_balances as
select a.restaurant_id, a.id as account_id, a.name, a.kind, a.identifier,
       a.opening_balance,
       coalesce(m.moved, 0) as movements,
       case when a.is_till and dc.cash_counted is not null
            then dc.cash_counted
            else a.opening_balance + coalesce(m.moved, 0) end as balance,
       m.last_move,
       case when a.is_till and dc.cash_counted is not null
            then 'counted' else 'computed' end as basis,
       dc.close_date as counted_on,
       a.is_till
from money_accounts a
left join (select account_id, sum(amount) moved, max(move_date) last_move
           from money_movements group by 1) m on m.account_id = a.id
left join lateral (
  select d.cash_counted, d.close_date from day_close_current d
  where d.restaurant_id = a.restaurant_id
  order by d.close_date desc limit 1) dc on a.is_till
where a.status = 'active';

-- ---------- reconciliation ----------
create table statements (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  account_id uuid not null references money_accounts(id),
  period_start date not null,
  period_end date not null,
  opening_balance numeric,
  closing_balance numeric,
  note text, imported_by text,
  imported_at timestamptz not null default now(),
  unique (account_id, period_start, period_end)
);

create table statement_lines (
  id uuid primary key default gen_random_uuid(),
  statement_id uuid not null references statements(id),
  stmt_date date not null,
  description text,
  reference text,
  amount numeric not null            -- signed: positive in, negative out
);

-- a match is an assertion by a person, not a guess by the system
create table reconciliation_matches (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  statement_line_id uuid not null references statement_lines(id),
  entity_type text not null,
  entity_id uuid not null,
  matched_by text,
  matched_at timestamptz not null default now(),
  note text,
  unique (statement_line_id)
);

create view unmatched_statement_lines as
select s.restaurant_id, s.account_id, s.id as statement_id,
       l.id as statement_line_id, l.stmt_date, l.description,
       l.reference, l.amount
from statement_lines l
join statements s on s.id = l.statement_id
left join reconciliation_matches m on m.statement_line_id = l.id
where m.id is null;

create view unmatched_movements as
select mm.restaurant_id, mm.account_id, mm.kind, mm.doc_no, mm.move_date,
       mm.amount, mm.party, mm.narration, mm.entity_type, mm.entity_id
from money_movements mm
left join reconciliation_matches m
  on m.entity_type = mm.entity_type and m.entity_id = mm.entity_id
where m.id is null and mm.account_id is not null;

create view reconciliation_status as
select s.restaurant_id, s.id as statement_id, s.account_id,
       a.name as account_name, s.period_start, s.period_end,
       s.opening_balance, s.closing_balance,
       coalesce(l.n, 0)        as statement_lines,
       coalesce(l.total, 0)    as statement_total,
       coalesce(mt.n, 0)       as matched_lines,
       coalesce(l.n, 0) - coalesce(mt.n, 0) as unmatched_lines,
       s.opening_balance + coalesce(l.total, 0) - s.closing_balance
         as statement_self_check
from statements s
join money_accounts a on a.id = s.account_id
left join (select statement_id, count(*) n, sum(amount) total
           from statement_lines group by 1) l on l.statement_id = s.id
left join (select sl.statement_id, count(*) n
           from reconciliation_matches m
           join statement_lines sl on sl.id = m.statement_line_id
           group by 1) mt on mt.statement_id = s.id;

grant select on statements, statement_lines, reconciliation_matches,
                unmatched_statement_lines, unmatched_movements,
                reconciliation_status to kb_app;
grant insert on statements, statement_lines, reconciliation_matches to kb_app;
grant delete on reconciliation_matches to kb_app;   -- unmatch is not an event
grant update (opening_balance, closing_balance, note) on statements to kb_app;
grant update (is_till, name, identifier, opening_balance, opening_date,
              sort_order, status) on money_accounts to kb_app;

-- Thrayam is 5% without input tax credit, so purchase tax is a cost.
-- This is a SETTING, not a hardcoded rule — elsewhere it may be creditable.
insert into settings (restaurant_id, key, value)
select id, 'input_tax_creditable', 'false' from restaurants where name = 'Thrayam'
on conflict do nothing;
