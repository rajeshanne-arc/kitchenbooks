-- 0019: a movement can be matched once, and only the database can say so.
-- UNIQUE(statement_line_id) already stopped one line holding two matches.
-- Nothing stopped two lines matching the SAME movement, which would
-- reconcile one payment twice. Checking unmatched_movements first narrows
-- the window and cannot close it under READ COMMITTED — two concurrent
-- matchers both read "unmatched" before either writes.

create unique index reconciliation_matches_entity_uq
  on reconciliation_matches (entity_type, entity_id);
