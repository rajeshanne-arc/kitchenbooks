-- 0077: the extension lives in the extensions schema, not public.
--
-- 0076 revoked EXECUTE on btree_gist's 188 functions from anon,
-- authenticated and service_role. IT SUCCEEDED AND CHANGED NOTHING:
-- the grantor on every one is supabase_admin, Postgres lets only the
-- grantor or a superuser revoke, and the migration role is neither.
-- The DO block ran 188 REVOKEs, each issued a WARNING that no
-- privileges could be revoked, and the block reported success.
-- Fifth instance of that lesson, by the hand that recorded it.
--
-- So the fix is not to revoke; it is to not have the extension in
-- public at all. Supabase provides an extensions schema for exactly
-- this and it is already on the search_path. The invariant — kb_app
-- is the only role with privileges in PUBLIC — holds again by
-- construction rather than by a revoke that cannot run.
--
-- The exclusion constraint depends on the extension, so it is dropped
-- and recreated. The operator classes are found through search_path
-- and bound by OID at CREATE, so the constraint does not care which
-- schema they came from once it exists.

alter table approval_requests
  drop constraint approval_requests_no_overlapping_open_ranges;

drop extension btree_gist;
create extension btree_gist schema extensions;

alter table approval_requests
  add constraint approval_requests_no_overlapping_open_ranges
  exclude using gist (
    restaurant_id with =,
    entity_id     with =,
    daterange(bills_from, bills_to, '[]') with &&
  )
  where (kind = 'payment' and bills_from is not null
         and status not in ('applied', 'refused', 'cancelled'));
