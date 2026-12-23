-- 0002: Books phase — browse views, master-detail edit, payments entry
-- Masters may correct DETAILS; identity stays frozen. Editable columns are
-- granted one by one; code, category and purchase_unit are deliberately NOT
-- editable (the code derives from category, and historical qty derives its
-- meaning from purchase_unit). Events stay sealed: no UPDATE grant exists on
-- purchases or purchase_lines — corrections remain reversal rows.

grant update (name, gstin, phone, payment_terms, supplies, status)
  on vendors to kb_app;

grant update (name, brand, gst_rate, yield_pct, par_level,
              conversion_factor, stock_unit, opening_rate, status)
  on items to kb_app;

grant insert on payments to kb_app;

create view bills as
select p.id, p.restaurant_id, p.bill_date, p.bill_no,
       v.id  as vendor_id, v.code as vendor_code, v.name as vendor_name,
       p.goods_total, p.gst_total, p.transport, p.bill_total,
       (select count(*) from purchase_lines pl where pl.purchase_id = p.id) as line_count,
       (p.reverses_id is not null) as is_reversal,
       exists (select 1 from purchases r where r.reverses_id = p.id) as is_voided,
       p.entered_by, p.created_at
from purchases p
join vendors v on v.id = p.vendor_id;

create view item_purchase_history as
select pl.item_id, p.restaurant_id, p.bill_date, p.bill_no,
       v.name as vendor_name, pl.qty, pl.rate, pl.amount, pl.landed,
       p.id as purchase_id
from purchase_lines pl
join purchases p on p.id = pl.purchase_id
join vendors  v on v.id = p.vendor_id;

grant select on bills, item_purchase_history to kb_app;
