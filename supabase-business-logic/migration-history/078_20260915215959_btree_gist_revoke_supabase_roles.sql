-- 0076: an extension installs with the grants the hardening removed.
--
-- 0050–0052 stripped anon, authenticated and service_role of every
-- privilege in public. btree_gist, installed by 0075 for the
-- overlapping-range constraint, created 188 functions with EXECUTE
-- granted to all three — the Supabase default for extension objects,
-- which the earlier revokes could not have anticipated.
--
-- Two of the roles hold nothing else in this schema, so the exposure
-- is 188 type-support functions and nothing reachable through them.
-- But the invariant was "kb_app is the only role with privileges in
-- public", and an invariant with one exception is a list of exceptions
-- waiting to grow.
--
-- THE LESSON, for the next extension: CREATE EXTENSION is a grant, and
-- it must be followed by the same revoke as any other object. The gate
-- that went red is the one that should have — it reads relacl and
-- proacl, not intent.

do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as fn
    from pg_proc p
    join pg_depend d on d.objid = p.oid and d.deptype = 'e'
    join pg_extension e on e.oid = d.refobjid
    where e.extname = 'btree_gist'
  loop
    execute format('revoke all on function %s from public, anon, authenticated, service_role', r.fn);
  end loop;
end $$;
