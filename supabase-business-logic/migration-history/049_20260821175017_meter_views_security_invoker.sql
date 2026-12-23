-- 0047: the two views I just created without security_invoker.
-- Written down as a rule this morning, broken by lunchtime. A rule an
-- author has to remember is not a rule — the gate is the rule, and this
-- is why tier 4 exists.
alter view meter_reading_current set (security_invoker = on);
alter view meter_consumption     set (security_invoker = on);
