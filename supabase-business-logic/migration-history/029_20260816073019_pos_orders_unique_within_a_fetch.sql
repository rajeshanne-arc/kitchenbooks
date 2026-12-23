-- 0026: the dedupe key that migration 0006 described in a comment and
-- never created.
--
-- 0006 said "Petpooja ids restart daily: the key is (date, id)" as prose
-- and left it at that, so dedupe has been app-side only — a skip that
-- can be lost in a refactor with nothing underneath it.
--
-- But (business_date, pos_order_id) is the WRONG key: re-fetching a day
-- is a first-class operation and latest_fetches picks the newest, so the
-- same order id is SUPPOSED to appear once per fetch. Uniqueness belongs
-- inside a fetch, not across them.

create unique index pos_orders_fetch_order_uq
  on pos_orders (fetch_id, pos_order_id);
