-- 0014: the accounting spine.
-- PRINCIPLE: capture the shape, configure the rules. Nothing here encodes
-- one country's tax law — accounts are user-named and type-tagged,
-- withholding records what was withheld rather than computing a rate, and
-- the staff fund handles service charge / tips as a liability whatever the
-- local regime calls it.
-- PRINCIPLE 2: whoever touches the money records it; the accountant
-- reviews everything and owns the books. Entry follows the hands,
-- ownership follows the responsibility.

-- ---------- the accountant exists ----------
alter table app_users drop constraint if exists app_users_role_check;
alter table app_users add constraint app_users_role_check
  check (role in ('owner','manager','chef','store','cashier','accountant'));

-- ---------- money accounts: where money physically sits ----------
create table money_accounts (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  name text not null,
  kind text not null check (kind in
    ('cash','bank','wallet','card_settlement','owner','other')),
  identifier text,                       -- last 4, UPI handle, whatever
  opening_balance numeric not null default 0,
  opening_date date,
  sort_order int not null default 99,
  status text not null default 'active' check (status in ('active','inactive')),
  created_at timestamptz not null default now(),
  unique (restaurant_id, name)
);

-- account_id is NULLABLE everywhere by design: a NOT NULL DEFAULT on a
-- column a human must decide is the trap this project hit twice
-- (issues.session, recipes.output_qty). The app refuses a blank instead.
alter table payments            add column account_id uuid references money_accounts(id);
alter table expenses            add column account_id uuid references money_accounts(id);
alter table cash_vouchers       add column account_id uuid references money_accounts(id);
alter table other_income        add column account_id uuid references money_accounts(id);
alter table off_book_orders     add column account_id uuid references money_accounts(id);
alter table contract_bills      add column account_id uuid references money_accounts(id);
alter table casual_labour       add column account_id uuid references money_accounts(id);
alter table partner_settlements add column account_id uuid references money_accounts(id);
alter table day_closes          add column bank_account_id uuid references money_accounts(id);

-- ---------- document numbers: an accountant cannot cite a UUID ----------
create table doc_sequences (
  restaurant_id uuid not null references restaurants(id),
  doc_type text not null,
  fy_label text not null,
  last_number int not null default 0,
  unique (restaurant_id, doc_type, fy_label)
);

-- gapless, per type, per financial year. A void keeps its number; the
-- reversal takes its own. Never reuse, never renumber.
create function next_doc_no(p_restaurant uuid, p_type text, p_fy text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare n int;
begin
  insert into doc_sequences (restaurant_id, doc_type, fy_label, last_number)
  values (p_restaurant, p_type, p_fy, 1)
  on conflict (restaurant_id, doc_type, fy_label)
  do update set last_number = doc_sequences.last_number + 1
  returning last_number into n;
  return p_type || '-' || p_fy || '-' || lpad(n::text, 4, '0');
end $$;

alter table purchases       add column doc_no text;
alter table payments        add column doc_no text;
alter table expenses        add column doc_no text;
alter table cash_vouchers   add column doc_no text;
alter table contract_bills  add column doc_no text;
alter table casual_labour   add column doc_no text;

-- ---------- the period lock ----------
create table period_closes (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  period_start date not null,
  period_end date not null,
  closed_at timestamptz not null default now(),
  closed_by text,
  note text,
  reopened_at timestamptz,
  reopened_by text,
  reopen_reason text,
  unique (restaurant_id, period_start)
);

-- ---------- the query loop: the accountant asks, the enterer answers ----------
-- entity_id is polymorphic on purpose — a query can hang off any event.
create table queries (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  entity_type text not null,
  entity_id uuid,
  entity_date date,
  question text not null,
  assigned_role text not null check (assigned_role in
    ('store','cashier','chef','manager','owner')),
  status text not null default 'open'
    check (status in ('open','answered','resolved')),
  answer text,
  raised_by text, raised_at timestamptz not null default now(),
  answered_by text, answered_at timestamptz,
  resolved_by text, resolved_at timestamptz
);

-- ---------- withholding: what was withheld, never what should be ----------
create table withholdings (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  wh_date date not null,
  entity_type text, entity_id uuid,
  party text not null,
  regime_code text,                      -- '194C' in India, local elsewhere
  base_amount numeric, rate_pct numeric,
  amount numeric not null,
  deposited_on date, challan_ref text,
  note text, entered_by text,
  created_at timestamptz not null default now()
);

-- ---------- staff fund: service charge / tips are a liability ----------
create table staff_fund_movements (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  move_date date not null,
  direction text not null check (direction in ('collected','distributed')),
  amount numeric not null,
  source text,
  staff_id uuid references staff(id),
  account_id uuid references money_accounts(id),
  note text, reverses_id uuid references staff_fund_movements(id),
  entered_by text, created_at timestamptz not null default now()
);

-- ---------- staff: identifiers, now that real auth exists ----------
alter table staff
  add column bank_name text,
  add column account_no text,
  add column ifsc text,
  add column upi_id text,
  add column pan text,
  add column uan text,
  add column pf_number text,
  add column esic_number text,
  add column dob date,
  add column gender text;

-- ---------- advances ----------
create table staff_advances (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  adv_date date not null,
  staff_id uuid not null references staff(id),
  amount numeric not null,
  account_id uuid references money_accounts(id),
  doc_no text, note text,
  reverses_id uuid references staff_advances(id),
  entered_by text, created_at timestamptz not null default now()
);

-- ---------- payroll ----------
create table payroll_runs (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  period_start date not null,
  period_end date not null,
  doc_no text,
  status text not null default 'draft'
    check (status in ('draft','approved','paid','cancelled')),
  prepared_by text, prepared_at timestamptz not null default now(),
  approved_by text, approved_at timestamptz,
  note text,
  unique (restaurant_id, period_start, period_end)
);

-- days_paid <= days_in_period is a CHECK, not a hope. The old sheet paid
-- 34 days in a 30-day month because it summed days worked PLUS weekly
-- offs with no cap. Attendance here is one row per person per day, so it
-- cannot recur — and the constraint says so out loud.
create table payroll_lines (
  id uuid primary key default gen_random_uuid(),
  run_id uuid not null references payroll_runs(id),
  staff_id uuid not null references staff(id),
  days_in_period numeric not null check (days_in_period > 0),
  days_paid numeric not null check (days_paid >= 0),
  base_salary numeric not null,
  earned numeric not null,
  overtime numeric not null default 0,
  advance_recovered numeric not null default 0,
  other_deduction numeric not null default 0,
  withholding numeric not null default 0,
  net_payable numeric not null,
  pay_mode text, account_id uuid references money_accounts(id),
  paid_on date,
  note text,
  check (days_paid <= days_in_period)
);

-- ---------- grants ----------
grant select on money_accounts, doc_sequences, period_closes, queries,
                withholdings, staff_fund_movements, staff_advances,
                payroll_runs, payroll_lines to kb_app;
grant insert on money_accounts, period_closes, queries, withholdings,
                staff_fund_movements, staff_advances,
                payroll_runs, payroll_lines to kb_app;
grant execute on function next_doc_no(uuid, text, text) to kb_app;

grant update (name, identifier, opening_balance, opening_date,
              sort_order, status) on money_accounts to kb_app;
grant update (reopened_at, reopened_by, reopen_reason) on period_closes to kb_app;
grant update (status, answer, answered_by, answered_at,
              resolved_by, resolved_at) on queries to kb_app;
grant update (deposited_on, challan_ref, note) on withholdings to kb_app;
grant update (status, approved_by, approved_at, note) on payroll_runs to kb_app;
grant update (paid_on, account_id, pay_mode, note) on payroll_lines to kb_app;
grant update (bank_name, account_no, ifsc, upi_id, pan, uan,
              pf_number, esic_number, dob, gender) on staff to kb_app;
grant update (account_id) on payments, expenses, cash_vouchers,
              other_income, off_book_orders, contract_bills,
              casual_labour, partner_settlements to kb_app;
grant update (bank_account_id) on day_closes to kb_app;

-- financial year start month: 4 = April (India), 1 = January, 7 = Australia
insert into settings (restaurant_id, key, value)
select id, 'fy_start_month', '4' from restaurants where name = 'Thrayam'
on conflict do nothing;
