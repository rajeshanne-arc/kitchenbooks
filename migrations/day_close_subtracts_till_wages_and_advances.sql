-- day_close_subtracts_till_wages_and_advances
--
-- Wages and staff advances paid in cash out of the till left the drawer short
-- at close with nothing on the ladder to explain it - the same hole the vendor
-- payment had (day_close_subtracts_till_payments). Paying a run or handing an
-- advance from the till account moved that account in money_movements, and
-- day_close_ladder read neither table.
--
-- Ruling (29 Dec 2026): the day close subtracts both automatically. One
-- payment, one record, read twice. The cashier is not asked for a second
-- voucher for money the accountant already recorded - a voucher as well would
-- count the same cash twice.
--
-- What counts, mirroring money_movements exactly:
--   wages    - payroll_lines with a paid_on date whose account is THE TILL
--              (money_accounts.is_till), net_payable, on paid_on. An unpaid
--              line has no paid_on and moves nothing.
--   advances - staff_advances whose account is the till, on adv_date. A
--              reversal row is negative and copies its original's account, so
--              a voided advance nets to nothing here by itself.
--
-- NOT included, on purpose: staff_fund_movements. Whether service charge
-- collected for the staff is already inside POS cash is not established, and
-- adding it here could count the same cash twice.
--
-- create or replace: existing columns keep their names, types and order; the
-- two new columns are added at the END, the only place a replace may add one.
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
    d.opening_cash + coalesce(s.cash_revenue, 0::numeric) + coalesce(oi.amt, 0::numeric) + d.extra_cash_in + coalesce(ob.amt, 0::numeric) - coalesce(v.amt, 0::numeric) - coalesce(vp.amt, 0::numeric) - coalesce(wg.amt, 0::numeric) - coalesce(ad.amt, 0::numeric) - d.handed_over as expected_cash,
    d.cash_counted,
    d.cash_counted - (d.opening_cash + coalesce(s.cash_revenue, 0::numeric) + coalesce(oi.amt, 0::numeric) + d.extra_cash_in + coalesce(ob.amt, 0::numeric) - coalesce(v.amt, 0::numeric) - coalesce(vp.amt, 0::numeric) - coalesce(wg.amt, 0::numeric) - coalesce(ad.amt, 0::numeric) - d.handed_over) as difference,
    d.bank_settled,
    d.entered_by,
    d.created_at,
    coalesce(ob.amt, 0::numeric) as off_book_cash,
    coalesce(vp.amt, 0::numeric) as vendor_cash_paid,
    coalesce(wg.amt, 0::numeric) as wages_cash_paid,
    coalesce(ad.amt, 0::numeric) as advances_cash_paid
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
          group by p.restaurant_id, p.paid_date) vp on vp.restaurant_id = d.restaurant_id and vp.paid_date = d.close_date
     left join ( select l.restaurant_id,
            l.paid_on,
            sum(l.net_payable) as amt
           from payroll_lines l
             join money_accounts a on a.restaurant_id = l.restaurant_id and a.id = l.account_id
          where a.is_till and l.paid_on is not null
          group by l.restaurant_id, l.paid_on) wg on wg.restaurant_id = d.restaurant_id and wg.paid_on = d.close_date
     left join ( select sa.restaurant_id,
            sa.adv_date,
            sum(sa.amount) as amt
           from staff_advances sa
             join money_accounts a on a.restaurant_id = sa.restaurant_id and a.id = sa.account_id
          where a.is_till
          group by sa.restaurant_id, sa.adv_date) ad on ad.restaurant_id = d.restaurant_id and ad.adv_date = d.close_date;

alter view public.day_close_ladder set (security_invoker = on);
