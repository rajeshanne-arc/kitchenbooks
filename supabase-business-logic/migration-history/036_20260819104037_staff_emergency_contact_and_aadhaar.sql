-- 0033: the two identity fields I specified in prompts and never created.
-- Emergency contact matters most: 65 staff, and the day it is needed
-- nobody has time to find a number. Aadhaar completes the statutory set
-- alongside PAN, UAN, PF and ESIC.
-- Both are owner-and-accountant reads, gated on the query not the render
-- — a manager must never receive them over the wire.

alter table staff
  add column emergency_name text,
  add column emergency_phone text,
  add column emergency_relation text,
  add column address text,
  add column aadhaar text;

grant update (emergency_name, emergency_phone, emergency_relation,
              address, aadhaar) on staff to kb_app;
