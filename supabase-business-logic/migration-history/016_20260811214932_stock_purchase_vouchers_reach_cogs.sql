-- Market purchases paid from the drawer reach COGS.
--
-- is_stock_purchase recorded the intent and nothing carried it into the
-- sum, so the vegetable money sat outside cost of goods entirely. Same
-- unfinished shape as the casual-labour flag, one commit earlier.
--
-- WHY UNIONING INTO `purchases` IS CORRECT AND NOT A FUDGE:
-- COGS = opening + purchases - closing, and the CLOSING side is a PHYSICAL
-- COUNT (store_stock_by_month reads stock_counts x stock_count_lines), not
-- a figure derived from stock_on_hand. So:
--   vegetables consumed  -> not on the shelf -> closing unchanged -> COGS
--                           correctly carries the cost
--   vegetables still there -> the counter counts them -> closing rises too
--                           -> COGS nets back out
-- Either way the arithmetic lands right. It would NOT if closing came from
-- stock_on_hand, where these goods never appear.
--
-- WHAT THIS DOES NOT DO, stated on screen as well as here: the goods never
-- reach stock_on_hand or item_costs. Reorder will not count them,
-- slow-moving will not see them, negative-stock alarms will not know, and a
-- count values the item at its last BILLED rate. Money reaches COGS; stock
-- does not reach inventory.
comment on column cash_vouchers.is_stock_purchase is
  'Drawer-paid goods for the kitchen. pnl_monthly.purchases UNIONs these with the purchases table — see the pur CTE — so they reach COGS. They do NOT reach stock_on_hand or item_costs: no vendor, no item, no lines.';

create or replace view pnl_monthly as
 WITH mth AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m
           FROM sales_by_day
        UNION
         SELECT purchases_by_month.restaurant_id, purchases_by_month.month
           FROM purchases_by_month
        UNION
         SELECT expenses.restaurant_id,
            (date_trunc('month'::text, (expenses.expense_date)::timestamp with time zone))::date AS date_trunc
           FROM expenses
        UNION
         SELECT labour_cost_by_section.restaurant_id, labour_cost_by_section.month
           FROM labour_cost_by_section
        ), rev AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m,
            sum(sales_by_day.revenue) AS v, sum(sales_by_day.orders) AS o, sum(sales_by_day.covers) AS cv
           FROM sales_by_day
          GROUP BY sales_by_day.restaurant_id, ((date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date)
        ), ob AS (
         SELECT off_book_orders.restaurant_id,
            (date_trunc('month'::text, (off_book_orders.order_date)::timestamp with time zone))::date AS m,
            sum(off_book_orders.amount) AS v
           FROM off_book_orders
          GROUP BY off_book_orders.restaurant_id, ((date_trunc('month'::text, (off_book_orders.order_date)::timestamp with time zone))::date)
        ), oi AS (
         SELECT other_income.restaurant_id,
            (date_trunc('month'::text, (other_income.income_date)::timestamp with time zone))::date AS m,
            sum(other_income.amount) AS v
           FROM other_income
          GROUP BY other_income.restaurant_id, ((date_trunc('month'::text, (other_income.income_date)::timestamp with time zone))::date)
        ), pur AS (
         -- TWO SOURCES. The other half is cash_vouchers.is_stock_purchase.
         -- A total fed from two places can silently halve when either side
         -- changes; smoke:a2 asserts a flagged voucher moves COGS by its
         -- amount and an unflagged one does not move it at all.
         SELECT x.restaurant_id, x.m, sum(x.v) AS v
           FROM (
             SELECT purchases_by_month.restaurant_id, purchases_by_month.month AS m,
                    purchases_by_month.purchases AS v
               FROM purchases_by_month
             UNION ALL
             SELECT cash_vouchers.restaurant_id,
                    (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                    cash_vouchers.amount AS v
               FROM cash_vouchers
              WHERE cash_vouchers.is_stock_purchase
           ) x
          GROUP BY x.restaurant_id, x.m
        ), ss AS (
         SELECT store_stock_by_month.restaurant_id, store_stock_by_month.month AS m, store_stock_by_month.closing_value AS v
           FROM store_stock_by_month
        ), ks AS (
         SELECT kitchen_stock_by_month.restaurant_id, kitchen_stock_by_month.month AS m, kitchen_stock_by_month.closing_value AS v
           FROM kitchen_stock_by_month
        ), wag AS (
         SELECT labour_cost_by_section.restaurant_id, labour_cost_by_section.month AS m,
            sum(labour_cost_by_section.labour_cost) AS v
           FROM labour_cost_by_section
          GROUP BY labour_cost_by_section.restaurant_id, labour_cost_by_section.month
        ), con AS (
         SELECT contract_bills.restaurant_id,
            (date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date AS m,
            sum(contract_bills.amount) AS v
           FROM contract_bills
          GROUP BY contract_bills.restaurant_id, ((date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date)
        ), cas AS (
         -- TWO SOURCES; the other half is cash_vouchers.is_casual_labour.
         SELECT x.restaurant_id, x.m, sum(x.v) AS v
           FROM (
             SELECT casual_labour.restaurant_id,
                (date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date AS m,
                casual_labour.amount AS v
               FROM casual_labour
             UNION ALL
             SELECT cash_vouchers.restaurant_id,
                (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                cash_vouchers.amount AS v
               FROM cash_vouchers
              WHERE cash_vouchers.is_casual_labour
           ) x
          GROUP BY x.restaurant_id, x.m
        ), exc AS (
         SELECT e.restaurant_id,
            (date_trunc('month'::text, (e.expense_date)::timestamp with time zone))::date AS m,
            sum(e.amount) FILTER (WHERE (COALESCE(k.kind, 'controllable'::text) = 'controllable'::text)) AS ctrl,
            sum(e.amount) FILTER (WHERE (k.kind = 'occupancy'::text)) AS occ
           FROM (expenses e
             LEFT JOIN expense_category_kinds k ON (((k.restaurant_id = e.restaurant_id) AND (k.category = e.category))))
          GROUP BY e.restaurant_id, ((date_trunc('month'::text, (e.expense_date)::timestamp with time zone))::date)
        ), sf AS (
         SELECT section_food_cost.restaurant_id, section_food_cost.month AS m,
            sum(section_food_cost.consumed_total) AS v
           FROM section_food_cost
          WHERE (section_food_cost.section_code = 'SF'::text)
          GROUP BY section_food_cost.restaurant_id, section_food_cost.month
        )
 SELECT mth.restaurant_id,
    mth.m AS month,
    COALESCE(rev.v, (0)::numeric) AS food_beverage,
    COALESCE(ob.v, (0)::numeric) AS off_book,
    (COALESCE(rev.v, (0)::numeric) + COALESCE(ob.v, (0)::numeric)) AS net_sales,
    lag(COALESCE(ss.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m) AS opening_store,
    lag(COALESCE(ks.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m) AS opening_kitchen,
    COALESCE(pur.v, (0)::numeric) AS purchases,
    COALESCE(ss.v, (0)::numeric) AS closing_store,
    COALESCE(ks.v, (0)::numeric) AS closing_kitchen,
    ((((COALESCE(lag(COALESCE(ss.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m), (0)::numeric) + COALESCE(lag(COALESCE(ks.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m), (0)::numeric)) + COALESCE(pur.v, (0)::numeric)) - COALESCE(ss.v, (0)::numeric)) - COALESCE(ks.v, (0)::numeric)) AS cogs,
    COALESCE(sf.v, (0)::numeric) AS staff_food,
    COALESCE(wag.v, (0)::numeric) AS wages,
    COALESCE(con.v, (0)::numeric) AS contract_vendors,
    COALESCE(cas.v, (0)::numeric) AS casual_labour,
    ((COALESCE(wag.v, (0)::numeric) + COALESCE(con.v, (0)::numeric)) + COALESCE(cas.v, (0)::numeric)) AS total_labour,
    COALESCE(exc.ctrl, (0)::numeric) AS controllable,
    COALESCE(exc.occ, (0)::numeric) AS occupancy,
    (COALESCE(exc.ctrl, (0)::numeric) + COALESCE(exc.occ, (0)::numeric)) AS total_expenses,
    COALESCE(oi.v, (0)::numeric) AS other_income,
    COALESCE(rev.o, (0)::numeric) AS orders,
    COALESCE(rev.cv, (0)::numeric) AS covers
   FROM (((((((((((mth
     LEFT JOIN rev ON (((rev.restaurant_id = mth.restaurant_id) AND (rev.m = mth.m))))
     LEFT JOIN ob ON (((ob.restaurant_id = mth.restaurant_id) AND (ob.m = mth.m))))
     LEFT JOIN oi ON (((oi.restaurant_id = mth.restaurant_id) AND (oi.m = mth.m))))
     LEFT JOIN pur ON (((pur.restaurant_id = mth.restaurant_id) AND (pur.m = mth.m))))
     LEFT JOIN ss ON (((ss.restaurant_id = mth.restaurant_id) AND (ss.m = mth.m))))
     LEFT JOIN ks ON (((ks.restaurant_id = mth.restaurant_id) AND (ks.m = mth.m))))
     LEFT JOIN wag ON (((wag.restaurant_id = mth.restaurant_id) AND (wag.m = mth.m))))
     LEFT JOIN con ON (((con.restaurant_id = mth.restaurant_id) AND (con.m = mth.m))))
     LEFT JOIN cas ON (((cas.restaurant_id = mth.restaurant_id) AND (cas.m = mth.m))))
     LEFT JOIN exc ON (((exc.restaurant_id = mth.restaurant_id) AND (exc.m = mth.m))))
     LEFT JOIN sf ON (((sf.restaurant_id = mth.restaurant_id) AND (sf.m = mth.m))));
