-- 0081: 'period' belongs in the set, and its absence broke a live path.
--
-- 0080 enumerated entity_type from what the TABLE HELD — item and
-- vendor — and requestReopen writes 'period', which had never been
-- exercised. So an accountant asking to reopen a closed month got a raw
-- 23514 the moment the constraint landed.
--
-- AN ENUM DERIVED FROM EXISTING DATA IS DERIVED FROM WHAT HAS HAPPENED,
-- NOT FROM WHAT IS POSSIBLE. The right source was every value the code
-- passes, and I read the table instead. Same family as a fixture drawn
-- from live data stressing only what live data happens to contain.
--
-- The check was still worth adding: it found this on its first run,
-- which is what a derivable set buys and free text never could.

alter table approval_requests drop constraint approval_requests_entity_type_check;
alter table approval_requests add constraint approval_requests_entity_type_check
  check (entity_type in ('item','vendor','recipe','staff','period',
                         'account','meter','location','list_value'));
