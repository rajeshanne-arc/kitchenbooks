-- A vendor return is a credit against what we owe that vendor. vendor_dues
-- has always subtracted it; bills_outstanding (and vendor_aging, which reads
-- it) did not, so after any return the two disagreed by the credit and the
-- payment screen refused with DOES NOT RECONCILE.
--
-- The credit is applied exactly as an on-account payment is: oldest bill
-- first, after the opening balance. A reversed return and its reversal are
-- both excluded, the same filter vendor_dues uses.
--
-- Columns are unchanged, so vendor_aging needs no edit.
-- create or replace view drops security_invoker, so it is set again below.

create or replace view public.bills_outstanding as
 WITH live AS (
         SELECT p.restaurant_id,
            p.id,
            p.vendor_id,
            p.bill_date,
            p.bill_no,
            p.bill_total,
            p.created_at
           FROM purchases p
          WHERE p.reverses_id IS NULL AND NOT (EXISTS ( SELECT 1
                   FROM purchases x
                  WHERE x.reverses_id = p.id))
        ), ordered AS (
         SELECT l.restaurant_id,
            l.id,
            l.vendor_id,
            l.bill_date,
            l.bill_no,
            l.bill_total,
            l.created_at,
            sum(l.bill_total) OVER (PARTITION BY l.vendor_id ORDER BY l.bill_date, l.created_at, l.id) AS cum_billed
           FROM live l
        ), paid AS (
         SELECT payments.vendor_id,
            sum(payments.amount) AS total_paid
           FROM payments
          GROUP BY payments.vendor_id
        ), credited AS (
         SELECT r.vendor_id,
            sum(rl.amount) AS total_credit
           FROM vendor_return_lines rl
             JOIN vendor_returns r ON r.id = rl.vendor_return_id
          WHERE r.reverses_id IS NULL AND NOT (EXISTS ( SELECT 1
                   FROM vendor_returns x
                  WHERE x.reverses_id = r.id))
          GROUP BY r.vendor_id
        )
 SELECT o.restaurant_id,
    o.id AS purchase_id,
    o.vendor_id,
    v.code AS vendor_code,
    v.name AS vendor_name,
    v.payment_terms,
    o.bill_no,
    o.bill_date,
    o.bill_total,
        CASE
            WHEN v.payment_terms ~~* 'immediate'::text THEN 0
            WHEN v.payment_terms ~ '\d+'::text THEN (regexp_match(v.payment_terms, '(\d+)'::text))[1]::integer
            ELSE NULL::integer
        END AS net_days,
        CASE
            WHEN v.payment_terms ~~* 'immediate'::text THEN o.bill_date
            WHEN v.payment_terms ~ '\d+'::text THEN o.bill_date + (regexp_match(v.payment_terms, '(\d+)'::text))[1]::integer
            ELSE NULL::date
        END AS due_date,
    GREATEST(0::numeric, LEAST(o.bill_total, o.cum_billed - GREATEST(0::numeric, COALESCE(pd.total_paid, 0::numeric) + COALESCE(cr.total_credit, 0::numeric) - COALESCE(v.opening_balance, 0::numeric)))) AS unpaid
   FROM ordered o
     JOIN vendors v ON v.id = o.vendor_id
     LEFT JOIN paid pd ON pd.vendor_id = o.vendor_id
     LEFT JOIN credited cr ON cr.vendor_id = o.vendor_id;

alter view public.bills_outstanding set (security_invoker = on);
