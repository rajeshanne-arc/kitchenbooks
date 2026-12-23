-- 0072: the raiser learns what happened.
--
-- A store manager who raises a payment request has no way to find out
-- the outcome. He told a vendor something on the strength of it — that
-- is usually WHY he raised it — so a refusal changes what he has to say
-- next. Today he would find out by the vendor asking again.
--
-- WHY AN ACT AND NOT A PASSIVE LIST: he may have to DO something as a
-- result, so a deliberate acknowledgement is right, and the event
-- records that he knew and when. "The store manager was told on the
-- 3rd" is a fact worth having later.
--
-- ROUTING BACK TO HIM WAS THE OTHER READING AND IT IS WRONG, for the
-- reason Claude Code gave: a request exists only because the money has
-- not moved and the person who raised it could not move it. Routing one
-- back routes it to somebody who already said they cannot.

alter table approval_events drop constraint approval_events_action_check;
alter table approval_events add constraint approval_events_action_check
  check (action in ('raised','approved','routed','forwarded','returned',
                    'challenged','refused','paid','cancelled','reopened',
                    'acknowledged'));
