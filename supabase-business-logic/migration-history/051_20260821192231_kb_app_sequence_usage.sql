-- 0049: the grant my bigserial columns needed and did not get.
--
-- MY ERROR, AND IT BROKE PRODUCTION. bigserial is not a type — it is a
-- bigint whose DEFAULT calls nextval() on a sequence created as a side
-- effect, and a role needs USAGE on that sequence to insert the row.
-- kb_app had none, so attendance marking, the nightly day close,
-- kitchen closings and meter readings all failed AT THE MOMENT OF
-- SAVING, after the sheet had been keyed. The restaurant's whole
-- evening.
--
-- THE FAMILY THIS BELONGS TO: table_privileges says kb_app may INSERT
-- into attendance, which is true and useless — the privilege that
-- actually decides it lives on the SEQUENCE, and the column-to-sequence
-- link exists only in pg_dependogether. Same shape as column_privileges
-- never listing DELETE, and as revoking from PUBLIC not revoking the
-- Supabase role grants. A privilege check that looks in the obvious
-- place is not a privilege check.
--
-- PREFER GENERATED ALWAYS AS IDENTITY NEXT TIME. An identity column's
-- sequence is reached through the table's own INSERT privilege, so it
-- needs no separate grant and this class cannot recur.

grant usage on sequence attendance_seq_seq        to kb_app;
grant usage on sequence day_closes_seq_seq        to kb_app;
grant usage on sequence kitchen_closings_seq_seq  to kb_app;
grant usage on sequence meter_readings_seq_seq    to kb_app;
