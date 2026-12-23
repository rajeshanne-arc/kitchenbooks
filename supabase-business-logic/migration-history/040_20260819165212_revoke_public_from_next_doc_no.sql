-- 0037: next_doc_no is SECURITY DEFINER and still carried PUBLIC from
-- its own creation. It allocates gapless document numbers for any
-- restaurant id passed to it — so PUBLIC could burn another tenant's
-- sequence, leaving gaps in a numbering scheme whose whole value is
-- that it has none.
-- business_date and standard_hours_per_day keep PUBLIC deliberately:
-- both are SECURITY INVOKER and read RLS'd tables, so they can only ever
-- see the caller's own tenant.
revoke execute on function next_doc_no(uuid, text, text) from public;
