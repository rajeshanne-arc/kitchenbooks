-- 0043: superseded POS fetch bodies can be pruned.
--
-- WHY DELETE IS LEGITIMATE HERE, and it is the only place besides
-- recipe_lines and reconciliation_matches: pos_orders and pos_lines are
-- a CACHED COPY of Petpooja's system, refetchable at will. They are not
-- a ledger only we hold. Deleting a superseded generation loses nothing
-- that cannot be asked for again. Attendance, by contrast, exists
-- nowhere else — which is why it has no DELETE grant and never will.
--
-- Fifty refreshes in a service means 3,550 order rows and 16,700 line
-- rows for 71 orders of truth. Correctness is unaffected —
-- latest_fetches picks one generation — but every read scans the rest.
--
-- KEEP EVERY pos_fetches ROW. That is the audit trail and it carries
-- the note. Only the bodies of superseded fetches go.
--
-- THE TRADE, recorded so it can be reopened: the diff between two
-- generations of one date is a bill-modification signal, which is what
-- Petpooja's Leakage panel reports directly. Pruning discards it.
-- Acceptable ONLY IF the payload census finds Petpooja reports
-- modifications itself. If the census comes back with no modification
-- fields, the diff is the only copy of that signal and this decision
-- must be revisited.

-- pos_lines had NO ACTION on delete, so a prune would have to delete
-- lines first and a forgotten order means a foreign-key error at prune
-- time. Cascade removes the ordering as a thing anyone can get wrong.
-- Safe under RLS: only your own orders are deletable, so the cascade
-- can only ever reach your own lines.
alter table pos_lines drop constraint pos_lines_order_id_fkey;
alter table pos_lines add constraint pos_lines_order_id_fkey
  foreign key (order_id) references pos_orders(id) on delete cascade;

grant delete on pos_orders to kb_app;
grant delete on pos_lines  to kb_app;
