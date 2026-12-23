-- 0068: a payment request is an approval request.
--
-- The store manager cannot make a bank transfer, so he asks. That is
-- the same shape as asking to discard or merge — somebody requests,
-- the owner decides, and the reason is on the record — so it reuses
-- approval_requests rather than growing a second queue.
--
-- WHY THIS ONE DIFFERS FROM THE OTHERS: discard and merge are approved
-- and then APPLIED by the app. A payment request is approved and then
-- PERFORMED IN THE WORLD, by the owner, at his bank. The app cannot
-- move money. So 'applied' here means the owner recorded the payment he
-- made, not that the app did something — and the request must carry no
-- money account, because the account is a fact about a payment that
-- does not exist yet.

alter table approval_requests drop constraint approval_requests_kind_check;
alter table approval_requests add constraint approval_requests_kind_check
  check (kind in ('discard','merge','reopen_period','payment','other'));

-- the amount asked for. NULL for every other kind, and required by the
-- app for a payment — a request to pay an unstated amount is not a
-- request anybody can act on.
alter table approval_requests add column amount numeric
  check (amount is null or amount > 0);
grant insert (amount) on approval_requests to kb_app;
