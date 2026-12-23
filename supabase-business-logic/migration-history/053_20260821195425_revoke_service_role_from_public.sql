-- 0051: take the master key off the schema.
--
-- service_role held every privilege on all 147 relations AND carries
-- rolbypassrls. So a leaked sb_secret_ key was total access to every
-- restaurant's books — and, because it held DELETE on 147 of 147, the
-- append-only property this whole ledger rests on did not apply to it.
-- kb_app holds DELETE on five tables, each costing a written argument.
-- A leak was not only reading every restaurant's books; it was erasing
-- them with no reversal row.
--
-- WHAT USES IT: enumerated, not assumed — no edge functions, no
-- database webhooks, no HTTP-calling triggers, pg_net/http/pg_cron not
-- installed, zero non-internal triggers in public, and this app has no
-- Supabase SDK. The only remaining candidate is Supabase's own
-- Dashboard.
--
-- THE ASYMMETRY DECIDES IT WITHOUT NEEDING TO KNOW: a broken Dashboard
-- is loud, lands on Rajesh's own screen, and is one grant from being
-- undone. A leaked master key is silent and permanent.
--
-- rolbypassrls IS LEFT ALONE deliberately. Bypassing RLS on a table you
-- have no privilege to touch grants nothing, so the riskier
-- role-attribute change buys nothing.
--
-- TO UNDO, if the Dashboard's Table Editor stops working:
--   grant all on all tables in schema public to service_role;

revoke all on all tables    in schema public from service_role;
revoke all on all sequences in schema public from service_role;
revoke all on all functions in schema public from service_role;

alter default privileges for role postgres in schema public
  revoke all on tables from service_role;
alter default privileges for role postgres in schema public
  revoke all on sequences from service_role;
alter default privileges for role postgres in schema public
  revoke all on functions from service_role;
