-- 0073: what is waiting is decided by WHO HOLDS IT, not by a list of
-- statuses.
--
-- The status list was wrong in both directions within two commits:
-- 'returned' was on it and nothing ever wrote that status, and
-- 'refused' was absent and must be there now that a refusal waits on
-- the raiser to read it. A list of statuses is a COPY of the rule
-- deciding what waiting means, and it drifted exactly as copies do.
--
-- assigned_to IS NOT NULL is not a copy. It is the rule: somebody holds
-- this, or nobody does. The status says what happened; the assignment
-- says who must act. A refused request is refused whether or not the
-- raiser has been told.
--
-- THE DIVISION THIS CREATES, and it is deliberate: the view asks who
-- holds it; the APP decides when nobody does. So every terminal act —
-- paid, cancelled, acknowledged — must clear assigned_to, and a request
-- left assigned after its last act will sit in somebody's badge
-- forever. That is a property to assert, not to hope for.
--
-- AND IT ADMITS ONE THING THAT WAS PREVIOUSLY INVISIBLE: a 'failed'
-- request carries assigned_to = 'owner' and now counts. That is right —
-- an approval that did nothing is waiting on the owner — but it was
-- silent before and will not be.

create or replace view awaiting_me as
select r.restaurant_id, r.assigned_to as role, r.kind, r.status,
       count(*)              as n,
       min(r.requested_at)   as oldest,
       sum(r.amount)         as total_amount
from approval_requests r
where r.assigned_to is not null
group by 1, 2, 3, 4;

alter view awaiting_me set (security_invoker = on);
