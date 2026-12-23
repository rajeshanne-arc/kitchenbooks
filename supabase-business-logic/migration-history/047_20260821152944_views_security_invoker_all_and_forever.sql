-- 0045: every view runs as its caller. My bug, and a serious one.
--
-- WHAT HAPPENED. Migration 0024 set security_invoker on every view then
-- in existence. Two things undid it:
--   1. Views CREATED after 0024 never got it — I set it once and never
--      made it a standing rule.
--   2. Worse, and the part I did not know: CREATE OR REPLACE VIEW
--      SILENTLY DROPS reloptions. vendor_dues, sales_current and
--      attendance_current all HAD the option and lost it the moment I
--      replaced them for an unrelated reason. Nothing warned.
--
-- WHY IT MATTERS. A view without security_invoker runs as its OWNER.
-- The owner is postgres, which has BYPASSRLS. So every policy on every
-- base table is skipped and the view hands back EVERY TENANT'S ROWS.
-- Measured as kb_app announcing the probe tenant: vendor balances,
-- attendance, staff advances, salaries and a whole day's trading, all
-- visible across the boundary. 13 of the 22 demonstrably leaked; the
-- other 9 were saved only by an inner view that happened to be scoped,
-- which is luck rather than safety.
--
-- The app did not leak because every read in src/server names its tenant
-- in a WHERE and audit:tenancy asserts it. But that is discipline doing
-- the job RLS exists to do as a BACKSTOP — one forgotten
-- "and restaurant_id = ..." and it is live.
--
-- THE RULE, and it must be a gate, not a habit: EVERY VIEW CARRIES
-- security_invoker = on, AND CREATE OR REPLACE VIEW DROPS IT — so every
-- migration that replaces a view must set it again in the same
-- migration. A gate that counts views without the option is the only
-- thing that makes this stick.

do $$
declare v text; n int := 0;
begin
  for v in
    select c.relname from pg_class c join pg_namespace ns on ns.oid = c.relnamespace
    where ns.nspname = 'public' and c.relkind = 'v'
      and (c.reloptions is null or c.reloptions::text not ilike '%security_invoker%')
  loop
    execute format('alter view public.%I set (security_invoker = on)', v);
    n := n + 1;
  end loop;
  raise notice 'security_invoker set on % views', n;
end $$;

-- and clear the two sentinel rows that surfaced this. They are probe
-- residue on a date 74 years out, left before write probes moved to the
-- probe tenant. Not ledger, and removing them changes nothing the app
-- can do — the append-only rule is about what kb_app may do, and kb_app
-- still has no DELETE on attendance.
delete from attendance
where att_date = date '2099-07-15'
  and restaurant_id = (select id from restaurants where name = 'Thrayam');
