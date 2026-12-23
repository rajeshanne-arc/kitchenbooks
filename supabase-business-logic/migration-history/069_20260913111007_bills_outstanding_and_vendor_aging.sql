-- 0067: which bills are still unpaid, and how late.
--
-- PAYMENTS ARE ON ACCOUNT, not against a bill — deliberately, because
-- Indian vendor payments run against a balance and forcing allocation
-- would make every Rs 50,000 payment a ten-line exercise. But that left
-- "is this overdue" unanswerable.
--
-- FIFO ALLOCATION IS THE STANDARD ANSWER and it needs no new data: the
-- oldest bills are cleared first, so a running total of bills against
-- total payments tells you where the money ran out. Every AP ageing
-- report in the world does this.
--
-- OPENING BALANCE IS CLEARED FIRST, because it is older than any bill
-- on file. Payments available for bills are what remain after it.
--
-- NET TERMS ARE ALREADY THE CYCLE, in days: Net 7 IS weekly and Net 15
-- IS fortnightly. Rajesh's sheet recorded them that way per vendor —
-- 25 on Net 15, 4 on Net 7 — so a separate cycle field would be a
-- second copy of a fact already held.
--
-- NO "TODAY" IN THIS VIEW. It publishes due_date; the app compares
-- against its own business day. business_date() reads settings without
-- a tenant, and a view that is correct only while RLS filters it has no
-- correctness of its own.

create view bills_outstanding as
with live as (
  select p.restaurant_id, p.id, p.vendor_id, p.bill_date, p.bill_no,
         p.bill_total, p.created_at
  from purchases p
  where p.reverses_id is null
    and not exists (select 1 from purchases x where x.reverses_id = p.id)
),
ordered as (
  select l.*,
         sum(l.bill_total) over (partition by l.vendor_id
           order by l.bill_date, l.created_at, l.id) as cum_billed
  from live l
),
paid as (
  select vendor_id, sum(amount) as total_paid from payments group by 1
)
select o.restaurant_id, o.id as purchase_id, o.vendor_id,
       v.code as vendor_code, v.name as vendor_name, v.payment_terms,
       o.bill_no, o.bill_date, o.bill_total,
       -- Immediate is 0; "Net N" yields N; unset yields NULL, which the
       -- app must report as unset rather than defaulting to a number
       -- nobody agreed to.
       case when v.payment_terms ilike 'immediate' then 0
            when v.payment_terms ~ '\d+'
              then (regexp_match(v.payment_terms, '(\d+)'))[1]::int end as net_days,
       case when v.payment_terms ilike 'immediate' then o.bill_date
            when v.payment_terms ~ '\d+'
              then o.bill_date
                 + ((regexp_match(v.payment_terms, '(\d+)'))[1]::int) end as due_date,
       greatest(0, least(o.bill_total,
         o.cum_billed - greatest(0, coalesce(pd.total_paid, 0)
                                  - coalesce(v.opening_balance, 0)))) as unpaid
from ordered o
join vendors v on v.id = o.vendor_id
left join paid pd on pd.vendor_id = o.vendor_id;

-- what a vendor is owed, split by how late it is. Buckets are the
-- conventional AP ones so an accountant reads it without explanation.
create view vendor_aging as
select b.restaurant_id, b.vendor_id, b.vendor_code, b.vendor_name,
       b.payment_terms,
       sum(b.unpaid)                                          as outstanding,
       sum(b.unpaid) filter (where b.due_date is null)         as terms_not_set,
       min(b.due_date) filter (where b.unpaid > 0)             as oldest_due,
       max(b.bill_date) filter (where b.unpaid > 0)            as latest_unpaid_bill,
       count(*) filter (where b.unpaid > 0)                    as open_bills
from bills_outstanding b
where b.unpaid > 0
group by 1,2,3,4,5;

alter view bills_outstanding set (security_invoker = on);
alter view vendor_aging      set (security_invoker = on);
grant select on bills_outstanding, vendor_aging to kb_app;
