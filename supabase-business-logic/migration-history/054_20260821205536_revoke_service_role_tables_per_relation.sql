-- 0052: the half of 0051 that silently did nothing.
--
-- REVOKE ALL ON ALL TABLES IN SCHEMA public FROM service_role reported
-- success and changed no relacl, while the sequence and function
-- revokes in the SAME migration took effect. A targeted
-- "revoke all on table vendors from service_role" worked immediately,
-- so the privilege was revocable and the bulk form was the problem.
-- Cause not established; the lesson is the one this project keeps
-- relearning — a statement that succeeds is not a statement that did
-- something, and the only proof is reading the state afterwards.
--
-- Doing it per relation, which is provably effective, and covering
-- every relkind rather than trusting ALL TABLES to mean what it says:
-- r ordinary, p partitioned, v view, m materialized view, f foreign.
-- There are no materialized views today; ALL TABLES would not have
-- covered one if there were.

do $$
declare rec record; n int := 0;
begin
  for rec in
    select c.oid::regclass as rel
    from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
    where ns.nspname = 'public'
      and c.relkind in ('r','p','v','m','f')
      and c.relacl::text like '%service_role=%'
  loop
    execute format('revoke all on %s from service_role', rec.rel);
    n := n + 1;
  end loop;
  raise notice 'service_role revoked from % relations', n;
end $$;
