-- 0065: an order asks for an item once.
--
-- po_fulfilment's delivered leg aggregates — sum(pl.qty) GROUP BY
-- (purchase_order_id, item_id) — and then joins that one summed figure
-- to each ORDER line. With one order row per item that is right. With
-- two, the same delivery attaches to both and reports as an
-- over-delivery on each: 16 kg ordered twice as 8 + 8, 16 delivered,
-- and the view says 16 against 8 twice.
--
-- THE ASYMMETRY IS THE POINT, and it is why the bill side needs no such
-- constraint: a BILL legitimately carries one item twice, because goods
-- can arrive at two rates on one delivery. An ORDER is a request, so
-- the same item twice is always a mistake — you order 16 kg, not 10 and
-- 6. Aggregating fixes the bill side; only uniqueness fixes the order
-- side.
--
-- Zero rows would violate it today. Latent, and worth closing before a
-- purchase order is ever raised in anger.

create unique index purchase_order_lines_item_uq
  on purchase_order_lines (purchase_order_id, item_id);
