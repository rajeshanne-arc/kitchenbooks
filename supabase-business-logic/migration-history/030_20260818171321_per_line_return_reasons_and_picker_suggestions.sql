-- 0027: reasons belong to the line on both return forms, and pickers get
-- something to suggest from.
--
-- WHY PER LINE: a crate of tomatoes going back because it is rotten and
-- a wrong item delivered on the same trip are two reasons, and the reason
-- is what vendor_performance reads. Same conclusion already reached for
-- kitchen loss and store loss. The header reason becomes nullable rather
-- than being dropped — a return list can say "Quality" or "Mixed" by
-- reading the lines, and a cached predominant reason would be a second
-- copy of a derivable fact.

alter table vendor_returns alter column reason drop not null;
alter table vendor_return_lines add column reason text;
alter table return_lines add column reason text;

-- where a returned item came from: gives the credit rate a provenance
-- instead of asking the store manager to remember the bill
alter table vendor_return_lines
  add column source_purchase_line_id uuid references purchase_lines(id);

grant insert (reason) on vendor_return_lines, return_lines to kb_app;
grant insert (source_purchase_line_id) on vendor_return_lines to kb_app;

-- WHAT A SECTION USUALLY TAKES. The Issues SHEET did this — it filled
-- the last ten days' items, most frequent first — and the app lost it.
-- Suggestion only: never a filter, or a first-time item becomes
-- unfindable.
create view section_frequent_items as
select i.restaurant_id, i.section_id, s.code as section_code,
       l.item_id, it.code as item_code, it.name as item_name,
       it.purchase_unit,
       count(*)              as times_issued,
       max(i.issue_date)     as last_issued,
       sum(l.qty)            as total_qty,
       avg(l.qty)            as typical_qty
from issue_lines l
join issues i   on i.id = l.issue_id
join sections s on s.id = i.section_id
join items it   on it.id = l.item_id
where i.reverses_id is null
  and i.issue_date >= current_date - interval '30 days'
group by 1, 2, 3, 4, 5, 6, 7;

-- WHAT A VENDOR HAS SUPPLIED, with the rate it last arrived at. Scopes
-- the vendor-return picker and gives the credit rate its default.
create view vendor_supplied_items as
select p.restaurant_id, p.vendor_id, l.item_id,
       it.code as item_code, it.name as item_name, it.purchase_unit,
       count(*)          as times_bought,
       max(p.bill_date)  as last_bought,
       (array_agg(l.rate order by p.bill_date desc, p.created_at desc))[1]
         as last_rate,
       (array_agg(l.id   order by p.bill_date desc, p.created_at desc))[1]
         as last_purchase_line_id
from purchase_lines l
join purchases p on p.id = l.purchase_id
join items it    on it.id = l.item_id
where p.reverses_id is null
group by 1, 2, 3, 4, 5, 6;

grant select on section_frequent_items, vendor_supplied_items to kb_app;
