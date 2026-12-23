-- 0075: a payment request names a range of bills, not an amount.
--
-- REPLACES 0074, applied earlier today, which forbade a second open
-- request per vendor. That was the right guard for the wrong model. A
-- request that names bills by date can legitimately coexist with
-- another for the same vendor — "pay 1-14 Aug" and "pay 15-28 Aug" —
-- and the duplicate rule becomes exact: two open requests must not
-- OVERLAP.
--
-- WHY A RANGE RATHER THAN AN AMOUNT: it dissolves the drift problem. An
-- amount frozen at raise goes stale the moment a bill lands or cash is
-- paid at the door. A range does not — a bill on the 20th is outside
-- "1-14 Aug", a voided bill inside it visibly reduces it, and the check
-- at pay time compares against the bills in range rather than the
-- whole balance. It also matches how Rajesh pays: weekly and
-- fortnightly, by period.
--
-- THE ACCOUNTING DOES NOT CHANGE. Payments remain on-account and FIFO.
-- The range is what the people are talking about; the ledger sees
-- money against a balance, and two ranged requests paid in either order
-- converge on the same end state.

create extension if not exists btree_gist;

drop index if exists approval_requests_one_open_payment_per_vendor;

alter table approval_requests
  add column bills_from date,
  add column bills_to   date,
  add constraint approval_requests_bill_range_ordered
    check (bills_from is null or bills_to is null or bills_from <= bills_to);

-- Two open payment requests for one vendor must not cover the same
-- day. Partial on the open statuses so a range can be requested again
-- the moment the last request for it closes.
alter table approval_requests
  add constraint approval_requests_no_overlapping_open_ranges
  exclude using gist (
    restaurant_id with =,
    entity_id     with =,
    daterange(bills_from, bills_to, '[]') with &&
  )
  where (kind = 'payment' and bills_from is not null
         and status not in ('applied', 'refused', 'cancelled'));

grant insert (bills_from, bills_to) on approval_requests to kb_app;
grant update (bills_from, bills_to) on approval_requests to kb_app;
