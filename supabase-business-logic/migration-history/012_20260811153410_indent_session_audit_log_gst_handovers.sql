-- 0011: indent session, the audit trail owner can read, and the four
-- reports found missing in the final sheet sweep.

alter table indents add column session text not null default 'Morning';

-- open indents now carry session so the store can match request to shift
create or replace view open_indents as
select i.id, i.restaurant_id, i.indent_date, s.code as section_code,
       s.name as section_name, i.note, i.created_at,
       (select count(*) from indent_lines l where l.indent_id = i.id) as line_count,
       i.session
from indents i join sections s on s.id = i.section_id
where i.status = 'open';

-- asked vs given, per indent line — the gap is the point
create view indent_fulfilment as
select i.id as indent_id, i.restaurant_id, i.indent_date, i.session,
       s.code as section_code, s.name as section_name, i.status,
       it.code as item_code, it.name as item_name, it.purchase_unit,
       l.qty_requested,
       coalesce(g.qty_given, 0) as qty_given,
       coalesce(g.qty_given, 0) - l.qty_requested as gap
from indents i
join sections s     on s.id = i.section_id
join indent_lines l on l.indent_id = i.id
join items it       on it.id = l.item_id
left join (select iss.indent_id, il.item_id, sum(il.qty) qty_given
           from issue_lines il join issues iss on iss.id = il.issue_id
           where iss.indent_id is not null group by 1,2) g
  on g.indent_id = i.id and g.item_id = l.item_id;

-- ONE audit trail across every event table. Nothing new is recorded —
-- entered_by and created_at already exist everywhere; this only reads.
create view activity_log as
select restaurant_id, 'Bill'          as what, id, created_at, entered_by,
       bill_date::text as on_date, bill_total as amount,
       (reverses_id is not null) as is_reversal from purchases
union all select restaurant_id,'Payment',id,created_at,entered_by,paid_date::text,amount,(reverses_id is not null) from payments
union all select restaurant_id,'Issue',id,created_at,entered_by,issue_date::text,null,(reverses_id is not null) from issues
union all select restaurant_id,'Return',id,created_at,entered_by,return_date::text,null,(reverses_id is not null) from returns
union all select restaurant_id,'Store loss',id,created_at,entered_by,waste_date::text,value,(reverses_id is not null) from wastage
union all select restaurant_id,'Kitchen loss',id,created_at,entered_by,waste_date::text,value,(reverses_id is not null) from kitchen_wastage
union all select restaurant_id,'Indent',id,created_at,entered_by,indent_date::text,null,false from indents
union all select restaurant_id,'Production',id,created_at,entered_by,prod_date::text,value,(reverses_id is not null) from productions
union all select restaurant_id,'Closing',id,created_at,entered_by,close_date::text,closing_value,false from kitchen_closings
union all select restaurant_id,'Day close',id,created_at,entered_by,close_date::text,cash_counted,false from day_closes
union all select restaurant_id,'Voucher',id,created_at,entered_by,voucher_date::text,amount,(reverses_id is not null) from cash_vouchers
union all select restaurant_id,'Other income',id,created_at,entered_by,income_date::text,amount,(reverses_id is not null) from other_income
union all select restaurant_id,'Off-book',id,created_at,entered_by,order_date::text,amount,(reverses_id is not null) from off_book_orders
union all select restaurant_id,'Non-revenue',id,created_at,entered_by,nr_date::text,cost_value,(reverses_id is not null) from non_revenue
union all select restaurant_id,'Due',id,created_at,entered_by,due_date::text,amount,(reverses_id is not null) from due_payments
union all select restaurant_id,'Settlement',id,created_at,entered_by,received_date::text,amount_received,(reverses_id is not null) from partner_settlements
union all select restaurant_id,'Expense',id,created_at,entered_by,expense_date::text,amount,(reverses_id is not null) from expenses
union all select restaurant_id,'Contract bill',id,created_at,entered_by,bill_date::text,amount,(reverses_id is not null) from contract_bills
union all select restaurant_id,'Casual labour',id,created_at,entered_by,work_date::text,amount,(reverses_id is not null) from casual_labour
union all select restaurant_id,'Attendance',id,created_at,entered_by,att_date::text,null,false from attendance
union all select restaurant_id,'Stock count',id,created_at,entered_by,count_date::text,null,false from stock_counts;

-- GST and service charge: collected for others, never revenue
create view gst_service_by_day as
select restaurant_id, business_date,
       sum(subtotal)        filter (where status_class='revenue') as food_bev,
       sum(tax)             filter (where status_class='revenue') as gst_collected,
       sum(service_charge)  filter (where status_class='revenue') as service_charge,
       sum(container)       filter (where status_class='revenue') as container,
       case when sum(subtotal) filter (where status_class='revenue') > 0
            then round(100 * sum(tax) filter (where status_class='revenue')
                 / sum(subtotal) filter (where status_class='revenue'), 2) end
         as effective_gst_pct
from sales_current group by 1, 2;

create view cash_handovers as
select restaurant_id, close_date, handed_to as person, handed_over as amount
from day_close_current
where handed_over > 0 and handed_to is not null;

create view slow_moving_stock as
select s.restaurant_id, s.item_id, s.code, s.name, s.category,
       s.on_hand_qty, s.purchase_unit, s.on_hand_value,
       lb.last_bought,
       (current_date - lb.last_bought) as days_since_bought
from stock_on_hand s
left join (select pl.item_id, max(p.bill_date) last_bought
           from purchase_lines pl join purchases p on p.id = pl.purchase_id
           group by 1) lb on lb.item_id = s.item_id
where s.on_hand_qty > 0
  and (lb.last_bought is null or lb.last_bought < current_date - interval '30 days');

create view daily_purchases as
select p.restaurant_id, p.bill_date, v.name as vendor_name, v.code as vendor_code,
       count(*) as bills, sum(p.bill_total) as spend
from purchases p join vendors v on v.id = p.vendor_id
group by 1, 2, 3, 4;

grant select on indent_fulfilment, activity_log, gst_service_by_day,
                cash_handovers, slow_moving_stock, daily_purchases to kb_app;
