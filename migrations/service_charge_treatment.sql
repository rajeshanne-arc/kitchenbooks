-- service_charge_treatment
--
-- One owner setting, settings.key = 'service_charge_treatment':
--   'staff'   the service charge is passed on to staff. It is NOT sales: it
--             comes out of food_beverage and net_sales, and stays in the staff
--             fund as money owed to staff.
--   'income'  the restaurant keeps it. It stays inside sales, and the staff
--             fund stops counting it as owed to staff.
--   unset     NOBODY HAS DECIDED. Every figure stays exactly what it was
--             before this migration: inside sales AND counted by the staff
--             fund. The screens say it has not been set. Any other value is
--             read as unset, never as one of the two answers.
--
-- WHAT THIS DOES NOT TOUCH, on purpose:
--   sales_by_day and day_close_ladder. The drawer holds whatever guests paid,
--   service charge included, so expected cash must not move with this setting.
--   No table gains or loses a column. No policy is changed.
--
-- The setting is joined by restaurant_id and settings is row-level secured,
-- so one restaurant's answer cannot reach another's figures.
--
-- New columns go LAST on both views (create or replace allows nothing else),
-- and create or replace DROPS security_invoker, so both are set again below.

create or replace view public.staff_fund_balance as
 SELECT r.id AS restaurant_id,
    (CASE WHEN (sct.value = 'income'::text) THEN (0)::numeric ELSE COALESCE(pos.collected, (0)::numeric) END + COALESCE(mv.collected, (0)::numeric)) AS collected,
    COALESCE(mv.distributed, (0)::numeric) AS distributed,
    ((CASE WHEN (sct.value = 'income'::text) THEN (0)::numeric ELSE COALESCE(pos.collected, (0)::numeric) END + COALESCE(mv.collected, (0)::numeric)) - COALESCE(mv.distributed, (0)::numeric)) AS owed_to_staff,
    COALESCE(pos.collected, (0)::numeric) AS pos_service_charge,
    CASE WHEN (sct.value = ANY (ARRAY['staff'::text, 'income'::text])) THEN sct.value ELSE NULL::text END AS service_charge_treatment
   FROM (((restaurants r
     LEFT JOIN ( SELECT sales_current.restaurant_id,
            sum(sales_current.service_charge) AS collected
           FROM sales_current
          WHERE (sales_current.status_class = 'revenue'::text)
          GROUP BY sales_current.restaurant_id) pos ON ((pos.restaurant_id = r.id)))
     LEFT JOIN ( SELECT staff_fund_movements.restaurant_id,
            sum(staff_fund_movements.amount) FILTER (WHERE (staff_fund_movements.direction = 'collected'::text)) AS collected,
            sum(staff_fund_movements.amount) FILTER (WHERE (staff_fund_movements.direction = 'distributed'::text)) AS distributed
           FROM staff_fund_movements
          GROUP BY staff_fund_movements.restaurant_id) mv ON ((mv.restaurant_id = r.id)))
     LEFT JOIN ( SELECT settings.restaurant_id,
            settings.value
           FROM settings
          WHERE (settings.key = 'service_charge_treatment'::text)) sct ON ((sct.restaurant_id = r.id)));

alter view public.staff_fund_balance set (security_invoker = on);

create or replace view public.pnl_monthly as
 WITH mth AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m
           FROM sales_by_day
        UNION
         SELECT purchases_by_month.restaurant_id,
            purchases_by_month.month
           FROM purchases_by_month
        UNION
         SELECT expenses.restaurant_id,
            (date_trunc('month'::text, (expenses.expense_date)::timestamp with time zone))::date AS date_trunc
           FROM expenses
        UNION
         SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month
           FROM labour_cost_by_section
        ), rev AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m,
            sum(sales_by_day.revenue) AS v,
            sum(sales_by_day.orders) AS o,
            sum(sales_by_day.covers) AS cv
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
         SELECT x.restaurant_id,
            x.m,
            sum(x.v) AS v
           FROM ( SELECT purchases_by_month.restaurant_id,
                    purchases_by_month.month AS m,
                    purchases_by_month.purchases AS v
                   FROM purchases_by_month
                UNION ALL
                 SELECT cash_vouchers.restaurant_id,
                    (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                    cash_vouchers.amount AS v
                   FROM cash_vouchers
                  WHERE cash_vouchers.is_stock_purchase) x
          GROUP BY x.restaurant_id, x.m
        ), ss AS (
         SELECT store_stock_by_month.restaurant_id,
            store_stock_by_month.month AS m,
            store_stock_by_month.closing_value AS v
           FROM store_stock_by_month
        ), ks AS (
         SELECT kitchen_stock_by_month.restaurant_id,
            kitchen_stock_by_month.month AS m,
            kitchen_stock_by_month.closing_value AS v
           FROM kitchen_stock_by_month
        ), wag AS (
         SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month AS m,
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
         SELECT x.restaurant_id,
            x.m,
            sum(x.v) AS v
           FROM ( SELECT casual_labour.restaurant_id,
                    (date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date AS m,
                    casual_labour.amount AS v
                   FROM casual_labour
                UNION ALL
                 SELECT cash_vouchers.restaurant_id,
                    (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                    cash_vouchers.amount AS v
                   FROM cash_vouchers
                  WHERE cash_vouchers.is_casual_labour) x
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
         SELECT section_food_cost.restaurant_id,
            section_food_cost.month AS m,
            sum(section_food_cost.consumed_total) AS v
           FROM section_food_cost
          WHERE (section_food_cost.section_code = 'SF'::text)
          GROUP BY section_food_cost.restaurant_id, section_food_cost.month
        ), svc AS (
         SELECT sales_current.restaurant_id,
            (date_trunc('month'::text, (sales_current.business_date)::timestamp with time zone))::date AS m,
            sum(sales_current.service_charge) AS v
           FROM sales_current
          WHERE (sales_current.status_class = 'revenue'::text)
          GROUP BY sales_current.restaurant_id, ((date_trunc('month'::text, (sales_current.business_date)::timestamp with time zone))::date)
        ), sct AS (
         SELECT settings.restaurant_id,
            settings.value
           FROM settings
          WHERE (settings.key = 'service_charge_treatment'::text)
        )
 SELECT mth.restaurant_id,
    mth.m AS month,
    (COALESCE(rev.v, (0)::numeric) - CASE WHEN (sct.value = 'staff'::text) THEN COALESCE(svc.v, (0)::numeric) ELSE (0)::numeric END) AS food_beverage,
    COALESCE(ob.v, (0)::numeric) AS off_book,
    ((COALESCE(rev.v, (0)::numeric) - CASE WHEN (sct.value = 'staff'::text) THEN COALESCE(svc.v, (0)::numeric) ELSE (0)::numeric END) + COALESCE(ob.v, (0)::numeric)) AS net_sales,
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
    COALESCE(rev.cv, (0)::numeric) AS covers,
    COALESCE(svc.v, (0)::numeric) AS service_charge,
    CASE WHEN (sct.value = ANY (ARRAY['staff'::text, 'income'::text])) THEN sct.value ELSE NULL::text END AS service_charge_treatment
   FROM (((((((((((((mth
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
     LEFT JOIN sf ON (((sf.restaurant_id = mth.restaurant_id) AND (sf.m = mth.m))))
     LEFT JOIN svc ON (((svc.restaurant_id = mth.restaurant_id) AND (svc.m = mth.m))))
     LEFT JOIN sct ON ((sct.restaurant_id = mth.restaurant_id)));

alter view public.pnl_monthly set (security_invoker = on);
