-- day_close_subtracts_till_payments
--
-- A vendor paid in cash out of the till left the drawer short at close with
-- nothing on the ladder to explain it: the Pay screen moved the till account,
-- and day_close_ladder never read payments at all. Paying Rs 150 produced an
-- unexplained -Rs 150 on a day where every entry was correct.
--
-- Ruling (27 Dec 2026): the day close subtracts it automatically. One payment,
-- one record, read twice -- the same shape as off_book_cash and the flagged
-- vouchers. The cashier is not asked to enter a second voucher for money the
-- store manager already recorded.
--
-- What counts: every payments row whose account is THE TILL (money_accounts.
-- is_till), on its paid_date. Reversal rows are negative and copy the account
-- of the row they reverse, so a voided payment nets to nothing here by itself.
--
-- create or replace: the existing columns keep their names, types and order;
-- vendor_cash_paid is added at the END, which is the only place a replace may
-- add one. expected_cash and difference keep their names and change their
-- arithmetic.
--
-- Replacing a view DROPS its reloptions, so security_invoker is set again
-- below, in this same migration.

create or replace view public.day_close_ladder as
 select d.restaurant_id,
    d.close_date,
    d.opening_cash,
    coalesce(s.cash_revenue, 0::numeric) as pos_cash,
    coalesce(oi.amt, 0::numeric) as other_income,
    d.extra_cash_in,
    coalesce(v.amt, 0::numeric) as cashier_vouchers,
    d.handed_over,
    d.handed_to,
    d.opening_cash + coalesce(s.cash_revenue, 0::numeric) + coalesce(oi.amt, 0::numeric) + d.extra_cash_in + coalesce(ob.amt, 0::numeric) - coalesce(v.amt, 0::numeric) - coalesce(vp.amt, 0::numeric) - d.handed_over as expected_cash,
    d.cash_counted,
    d.cash_counted - (d.opening_cash + coalesce(s.cash_revenue, 0::numeric) + coalesce(oi.amt, 0::numeric) + d.extra_cash_in + coalesce(ob.amt, 0::numeric) - coalesce(v.amt, 0::numeric) - coalesce(vp.amt, 0::numeric) - d.handed_over) as difference,
    d.bank_settled,
    d.entered_by,
    d.created_at,
    coalesce(ob.amt, 0::numeric) as off_book_cash,
    coalesce(vp.amt, 0::numeric) as vendor_cash_paid
   from day_close_current d
     left join sales_by_day s on s.restaurant_id = d.restaurant_id and s.business_date = d.close_date
     left join ( select other_income.restaurant_id,
            other_income.income_date,
            sum(other_income.amount) as amt
           from other_income
          group by other_income.restaurant_id, other_income.income_date) oi on oi.restaurant_id = d.restaurant_id and oi.income_date = d.close_date
     left join ( select cash_vouchers.restaurant_id,
            cash_vouchers.voucher_date,
            sum(cash_vouchers.amount) as amt
           from cash_vouchers
          where cash_vouchers.paid_by = 'cashier'::text
          group by cash_vouchers.restaurant_id, cash_vouchers.voucher_date) v on v.restaurant_id = d.restaurant_id and v.voucher_date = d.close_date
     left join ( select off_book_orders.restaurant_id,
            off_book_orders.order_date,
            sum(off_book_orders.amount) as amt
           from off_book_orders
          where off_book_orders.payment_mode = 'Cash'::text
          group by off_book_orders.restaurant_id, off_book_orders.order_date) ob on ob.restaurant_id = d.restaurant_id and ob.order_date = d.close_date
     left join ( select p.restaurant_id,
            p.paid_date,
            sum(p.amount) as amt
           from payments p
             join money_accounts a on a.restaurant_id = p.restaurant_id and a.id = p.account_id
          where a.is_till
          group by p.restaurant_id, p.paid_date) vp on vp.restaurant_id = d.restaurant_id and vp.paid_date = d.close_date;

alter view public.day_close_ladder set (security_invoker = on);
