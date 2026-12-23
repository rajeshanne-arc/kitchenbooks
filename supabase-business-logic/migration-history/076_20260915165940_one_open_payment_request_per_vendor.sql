-- 0074: one open payment request per vendor.
--
-- Nothing prevented a second. Store raises Rs 64,815 for a vendor,
-- forgets, raises it again; both show the same "owed now" because
-- neither has been paid; both are approved; both are paid. The FIFO
-- ageing would show the vendor massively overpaid — afterwards.
--
-- REFUSE AT RAISE, not at pay: the store manager is the person who can
-- act on the refusal, and catching it three screens later means the
-- owner and accountant both spent time on a request that should not
-- have existed. The app refuses by name; this index is what holds it
-- when two raises race.
--
-- Partial on the open statuses so a vendor can be requested again the
-- moment the last one closes. applied, refused and cancelled are
-- terminal; everything else is open.

create unique index approval_requests_one_open_payment_per_vendor
  on approval_requests (restaurant_id, entity_id)
  where kind = 'payment' and status not in ('applied', 'refused', 'cancelled');
