-- 0082: an approved advance request is fulfilled once.
--
-- The app guard refuses a second fulfilment; this is the backstop for
-- the race it cannot see. Without it, two people recording the same
-- approved advance would create two debts from one decision — and the
-- person would owe twice what anyone agreed to lend them.
--
-- Partial, because a row with no request is legitimate: the owner
-- lending from his own account needs no approval from himself.

create unique index staff_advances_one_per_request
  on staff_advances (restaurant_id, approved_request_id)
  where approved_request_id is not null;
