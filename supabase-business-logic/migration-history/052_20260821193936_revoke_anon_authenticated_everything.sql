-- 0050: take the public API roles off the schema entirely.
--
-- MEASURED, not assumed: anon, authenticated and service_role each held
-- DELETE, INSERT, REFERENCES, SELECT, TRIGGER, TRUNCATE and UPDATE on
-- every table in public. Supabase's default.
--
-- anon is the role behind the PUBLISHABLE key — the one designed to be
-- embedded in client bundles. So the correct reading of the hours when
-- meters, meter_readings and attachments had no RLS is not "the app
-- queried them carefully". It is that they were reachable through a key
-- meant to be public, and what protected them was that they were empty.
-- RLS is the wall, and a table without it has no wall.
--
-- TRUNCATE is the sharp one: RLS does not filter it. PostgREST only
-- issues DML so it is not reachable that way today, but a privilege
-- that exists is a privilege that can be reached by something we have
-- not thought of.
--
-- SAFE BECAUSE THIS APP USES NO SUPABASE CLIENT FEATURE: no PostgREST,
-- no Auth, no Realtime, and attachments are going to Vercel Blob. The
-- app connects as kb_app over DATABASE_URL and nothing else.
--
-- service_role is NOT revoked here. It carries rolbypassrls, so it is a
-- master key and revoking its table grants would neuter a leaked
-- sb_secret_ key — but Supabase's own dashboard may use it, and I
-- cannot test that from here. Rajesh's call, separately.

revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke all on all functions in schema public from anon, authenticated;
revoke usage on schema public from anon, authenticated;

-- and stop it coming back on the next table anyone creates
alter default privileges for role postgres in schema public
  revoke all on tables from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on sequences from anon, authenticated;
alter default privileges for role postgres in schema public
  revoke all on functions from anon, authenticated;
