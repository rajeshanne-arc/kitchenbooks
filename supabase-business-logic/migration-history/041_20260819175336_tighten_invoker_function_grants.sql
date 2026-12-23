-- 0038: consistency, not a fix.
-- business_date and standard_hours_per_day are SECURITY INVOKER and read
-- RLS'd tables, so PUBLIC on them leaks nothing — they can only ever see
-- the caller's own tenant. But leaving two functions open and two closed
-- means the next person reading routine_privileges has to work out which
-- is which, and "why is this one different" is a question worth not
-- having. Everything the app calls is kb_app-only now.
revoke execute on function business_date(timestamptz) from public, anon, authenticated, service_role;
revoke execute on function standard_hours_per_day() from public, anon, authenticated, service_role;
