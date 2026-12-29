-- due_received_names_its_account
--
-- A customer repaying credit was recorded with no account at all: due_payments
-- had no account_id, so the cash never reached money_movements, any account
-- balance, or the day close. Rs 200 handed across the counter against an old
-- tab left the drawer Rs 200 OVER at close with nothing to explain it.
--
-- Ruling (29 Dec 2026, Yeswant): a repayment asks "cash drawer or bank".
--
-- 1. due_payments.account_id - nullable ON PURPOSE. Credit GIVEN moves no
--    money (the food went out, nothing came in), so those rows name no
--    account and never will; history predates the column. The app requires it
--    on a repayment and refuses a blank. Composite foreign key, like every
--    other tenant reference: a single-column key would accept another
--    restaurant's account.
-- 2. money_movements gains the kind 'Due received' for rows that name an
--    account. amount is stored negative for a repayment, so the movement is
--    minus the amount: money IN. A void twin is positive and copies the
--    account, so it nets its original out by itself.
-- 3. day_close_ladder adds what was repaid INTO THE TILL to expected cash, as
--    dues_cash_received (added at the END, the only place a replace may add).
--
-- create or replace on both views keeps every existing column's name, type and
-- order. Replacing a view DROPS its reloptions, so security_invoker is set
-- again on both, below, in this same migration.

alter table public.due_payments add column account_id uuid;
alter table public.due_payments
  add constraint due_payments_account_id_fkey
  foreign key (restaurant_id, account_id) references public.money_accounts (restaurant_id, id);

create or replace view public.money_movements as
 SELECT p.restaurant_id,
    'Payment'::text AS kind,
    p.doc_no,
    p.paid_date AS move_date,
    p.account_id,
    - p.amount AS amount,
    v.name AS party,
    COALESCE(p.note, ''::text) AS narration,
    p.entered_by,
    p.created_at,
    'payment'::text AS entity_type,
    p.id AS entity_id
   FROM payments p
     JOIN vendors v ON v.id = p.vendor_id
UNION ALL
 SELECT e.restaurant_id,
    'Expense'::text AS kind,
    e.doc_no,
    e.expense_date AS move_date,
    e.account_id,
    - e.amount AS amount,
    COALESCE(e.payee, e.category) AS party,
    COALESCE(e.note, ''::text) AS narration,
    e.entered_by,
    e.created_at,
    'expense'::text AS entity_type,
    e.id AS entity_id
   FROM expenses e
UNION ALL
 SELECT c.restaurant_id,
    'Voucher'::text AS kind,
    c.doc_no,
    c.voucher_date AS move_date,
    c.account_id,
    - c.amount AS amount,
    c.paid_to AS party,
    COALESCE(c.note, c.category) AS narration,
    c.entered_by,
    c.created_at,
    'cash_voucher'::text AS entity_type,
    c.id AS entity_id
   FROM cash_vouchers c
UNION ALL
 SELECT o.restaurant_id,
    'Other income'::text AS kind,
    NULL::text AS doc_no,
    o.income_date AS move_date,
    o.account_id,
    o.amount,
    COALESCE(o.buyer, o.item) AS party,
    o.item AS narration,
    o.entered_by,
    o.created_at,
    'other_income'::text AS entity_type,
    o.id AS entity_id
   FROM other_income o
UNION ALL
 SELECT b.restaurant_id,
    'Contract bill'::text AS kind,
    b.doc_no,
    b.bill_date AS move_date,
    b.account_id,
    - b.amount AS amount,
    b.vendor_name AS party,
    COALESCE(b.note, b.service, ''::text) AS narration,
    b.entered_by,
    b.created_at,
    'contract_bill'::text AS entity_type,
    b.id AS entity_id
   FROM contract_bills b
UNION ALL
 SELECT l.restaurant_id,
    'Casual labour'::text AS kind,
    l.doc_no,
    l.work_date AS move_date,
    l.account_id,
    - l.amount AS amount,
    COALESCE(l.description, 'Casual labour'::text) AS party,
    COALESCE(l.note, ''::text) AS narration,
    l.entered_by,
    l.created_at,
    'casual_labour'::text AS entity_type,
    l.id AS entity_id
   FROM casual_labour l
UNION ALL
 SELECT a.restaurant_id,
    'Staff advance'::text AS kind,
    a.doc_no,
    a.adv_date AS move_date,
    a.account_id,
    - a.amount AS amount,
    s.name AS party,
    COALESCE(a.note, ''::text) AS narration,
    a.entered_by,
    a.created_at,
    'staff_advance'::text AS entity_type,
    a.id AS entity_id
   FROM staff_advances a
     JOIN staff s ON s.id = a.staff_id
UNION ALL
 SELECT t.restaurant_id,
    'Settlement'::text AS kind,
    NULL::text AS doc_no,
    t.received_date AS move_date,
    t.account_id,
    t.amount_received AS amount,
    t.partner AS party,
    COALESCE(t.note, t.reference, ''::text) AS narration,
    t.entered_by,
    t.created_at,
    'settlement'::text AS entity_type,
    t.id AS entity_id
   FROM partner_settlements t
UNION ALL
 SELECT f.restaurant_id,
    'Staff fund'::text AS kind,
    NULL::text AS doc_no,
    f.move_date,
    f.account_id,
        CASE f.direction
            WHEN 'collected'::text THEN f.amount
            ELSE - f.amount
        END AS amount,
    COALESCE(f.source, 'Staff fund'::text) AS party,
    COALESCE(f.note, ''::text) AS narration,
    f.entered_by,
    f.created_at,
    'staff_fund'::text AS entity_type,
    f.id AS entity_id
   FROM staff_fund_movements f
UNION ALL
 SELECT r.restaurant_id,
    'Payroll'::text AS kind,
    r.doc_no,
    l.paid_on AS move_date,
    l.account_id,
    - l.net_payable AS amount,
    s.name AS party,
    'Salary '::text || to_char(r.period_start::timestamp with time zone, 'Mon YYYY'::text) AS narration,
    COALESCE(r.approved_by, r.prepared_by) AS entered_by,
    r.prepared_at AS created_at,
    'payroll_line'::text AS entity_type,
    l.id AS entity_id
   FROM payroll_lines l
     JOIN payroll_runs r ON r.id = l.run_id
     JOIN staff s ON s.id = l.staff_id
  WHERE l.paid_on IS NOT NULL
UNION ALL
 SELECT w.restaurant_id,
    'Tax deposited'::text AS kind,
    w.challan_ref AS doc_no,
    w.deposited_on AS move_date,
    w.account_id,
    - w.amount AS amount,
    w.party,
    COALESCE(w.regime_code, 'Withholding'::text) AS narration,
    w.entered_by,
    w.created_at,
    'withholding'::text AS entity_type,
    w.id AS entity_id
   FROM withholdings w
  WHERE w.deposited_on IS NOT NULL
UNION ALL
 SELECT d.restaurant_id,
    'Due received'::text AS kind,
    NULL::text AS doc_no,
    d.due_date AS move_date,
    d.account_id,
    - d.amount AS amount,
    d.party,
    COALESCE(d.note, d.against_what, ''::text) AS narration,
    d.entered_by,
    d.created_at,
    'due_payment'::text AS entity_type,
    d.id AS entity_id
   FROM due_payments d
  WHERE d.account_id IS NOT NULL;

alter view public.money_movements set (security_invoker = on);

create or replace view public.day_close_ladder as
 SELECT d.restaurant_id,
    d.close_date,
    d.opening_cash,
    COALESCE(s.cash_revenue, 0::numeric) AS pos_cash,
    COALESCE(oi.amt, 0::numeric) AS other_income,
    d.extra_cash_in,
    COALESCE(v.amt, 0::numeric) AS cashier_vouchers,
    d.handed_over,
    d.handed_to,
    d.opening_cash + COALESCE(s.cash_revenue, 0::numeric) + COALESCE(oi.amt, 0::numeric) + d.extra_cash_in + COALESCE(ob.amt, 0::numeric) - COALESCE(v.amt, 0::numeric) - COALESCE(vp.amt, 0::numeric) - COALESCE(wg.amt, 0::numeric) - COALESCE(ad.amt, 0::numeric) + COALESCE(dr.amt, 0::numeric) - d.handed_over AS expected_cash,
    d.cash_counted,
    d.cash_counted - (d.opening_cash + COALESCE(s.cash_revenue, 0::numeric) + COALESCE(oi.amt, 0::numeric) + d.extra_cash_in + COALESCE(ob.amt, 0::numeric) - COALESCE(v.amt, 0::numeric) - COALESCE(vp.amt, 0::numeric) - COALESCE(wg.amt, 0::numeric) - COALESCE(ad.amt, 0::numeric) + COALESCE(dr.amt, 0::numeric) - d.handed_over) AS difference,
    d.bank_settled,
    d.entered_by,
    d.created_at,
    COALESCE(ob.amt, 0::numeric) AS off_book_cash,
    COALESCE(vp.amt, 0::numeric) AS vendor_cash_paid,
    COALESCE(wg.amt, 0::numeric) AS wages_cash_paid,
    COALESCE(ad.amt, 0::numeric) AS advances_cash_paid,
    COALESCE(dr.amt, 0::numeric) AS dues_cash_received
   FROM day_close_current d
     LEFT JOIN sales_by_day s ON s.restaurant_id = d.restaurant_id AND s.business_date = d.close_date
     LEFT JOIN ( SELECT other_income.restaurant_id,
            other_income.income_date,
            sum(other_income.amount) AS amt
           FROM other_income
          GROUP BY other_income.restaurant_id, other_income.income_date) oi ON oi.restaurant_id = d.restaurant_id AND oi.income_date = d.close_date
     LEFT JOIN ( SELECT cash_vouchers.restaurant_id,
            cash_vouchers.voucher_date,
            sum(cash_vouchers.amount) AS amt
           FROM cash_vouchers
          WHERE cash_vouchers.paid_by = 'cashier'::text
          GROUP BY cash_vouchers.restaurant_id, cash_vouchers.voucher_date) v ON v.restaurant_id = d.restaurant_id AND v.voucher_date = d.close_date
     LEFT JOIN ( SELECT off_book_orders.restaurant_id,
            off_book_orders.order_date,
            sum(off_book_orders.amount) AS amt
           FROM off_book_orders
          WHERE off_book_orders.payment_mode = 'Cash'::text
          GROUP BY off_book_orders.restaurant_id, off_book_orders.order_date) ob ON ob.restaurant_id = d.restaurant_id AND ob.order_date = d.close_date
     LEFT JOIN ( SELECT p.restaurant_id,
            p.paid_date,
            sum(p.amount) AS amt
           FROM payments p
             JOIN money_accounts a ON a.restaurant_id = p.restaurant_id AND a.id = p.account_id
          WHERE a.is_till
          GROUP BY p.restaurant_id, p.paid_date) vp ON vp.restaurant_id = d.restaurant_id AND vp.paid_date = d.close_date
     LEFT JOIN ( SELECT l.restaurant_id,
            l.paid_on,
            sum(l.net_payable) AS amt
           FROM payroll_lines l
             JOIN money_accounts a ON a.restaurant_id = l.restaurant_id AND a.id = l.account_id
          WHERE a.is_till AND l.paid_on IS NOT NULL
          GROUP BY l.restaurant_id, l.paid_on) wg ON wg.restaurant_id = d.restaurant_id AND wg.paid_on = d.close_date
     LEFT JOIN ( SELECT sa.restaurant_id,
            sa.adv_date,
            sum(sa.amount) AS amt
           FROM staff_advances sa
             JOIN money_accounts a ON a.restaurant_id = sa.restaurant_id AND a.id = sa.account_id
          WHERE a.is_till
          GROUP BY sa.restaurant_id, sa.adv_date) ad ON ad.restaurant_id = d.restaurant_id AND ad.adv_date = d.close_date
     LEFT JOIN ( SELECT dp.restaurant_id,
            dp.due_date,
            sum(- dp.amount) AS amt
           FROM due_payments dp
             JOIN money_accounts a ON a.restaurant_id = dp.restaurant_id AND a.id = dp.account_id
          WHERE a.is_till
          GROUP BY dp.restaurant_id, dp.due_date) dr ON dr.restaurant_id = d.restaurant_id AND dr.due_date = d.close_date;

alter view public.day_close_ladder set (security_invoker = on);
