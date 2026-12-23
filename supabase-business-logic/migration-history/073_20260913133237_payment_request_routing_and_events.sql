-- 0071: a payment request that can be routed, forwarded and returned.
--
-- WHY AN EVENT TRAIL AND NOT MORE COLUMNS. A request can go raised ->
-- approved -> forwarded -> returned -> re-approved -> paid. That is six
-- acts by three people. approval_requests has ONE decided_by and ONE
-- applied_by; single fields cannot hold a loop, and overwriting them
-- would erase the return that explains why the route changed.
--
-- A RETURN CANCELS THE ROUTING, NOT THE APPROVAL. "Their account is
-- closed, pay by UPI" is not a challenge to whether the vendor should
-- be paid — it is a problem with HOW. Sending it back to 'pending'
-- would make the owner re-decide something already decided. It returns
-- to approved-needing-routing. A genuine objection to the payment
-- itself is a CHALLENGE, a separate action, because it needs a
-- different answer.
--
-- THE MODE THE STORE MANAGER PICKS IS A SUGGESTION. He knows the vendor
-- wants paying; he does not know which account is liquid.

alter table approval_requests
  add constraint approval_requests_tenant_uq unique (restaurant_id, id);

alter table approval_requests
  add column suggested_mode text,
  add column routed_mode text,
  add column routed_account_id uuid,
  add column assigned_to text
    check (assigned_to is null
           or assigned_to in ('owner','manager','chef','store','cashier','accountant')),
  add constraint approval_requests_routed_account_fk
    foreign key (restaurant_id, routed_account_id)
    references money_accounts (restaurant_id, id);

alter table approval_requests drop constraint approval_requests_status_check;
alter table approval_requests add constraint approval_requests_status_check
  check (status in ('pending','approved','returned','challenged',
                    'refused','applied','failed','cancelled'));

create table approval_events (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  request_id uuid not null,
  action text not null check (action in
    ('raised','approved','routed','forwarded','returned','challenged',
     'refused','paid','cancelled','reopened')),
  -- REQUIRED by the app on return, challenge and refuse: those acts ask
  -- somebody else to do something differently, and an instruction
  -- without a reason is not one.
  note text,
  mode text,
  account_id uuid,
  acted_by text not null,
  acted_at timestamptz not null default now(),
  seq bigserial,
  foreign key (restaurant_id, request_id)
    references approval_requests (restaurant_id, id) on delete cascade,
  foreign key (restaurant_id, account_id)
    references money_accounts (restaurant_id, id)
);
create index approval_events_request_idx
  on approval_events (restaurant_id, request_id, seq);

alter table approval_events enable row level security;
alter table approval_events force row level security;
create policy tenant_isolation on approval_events using
  (restaurant_id = current_setting('app.restaurant_id', true)::uuid)
  with check (restaurant_id = current_setting('app.restaurant_id', true)::uuid);

grant select, insert on approval_events to kb_app;
grant usage on sequence approval_events_seq_seq to kb_app;
grant insert (suggested_mode, routed_mode, routed_account_id, assigned_to)
  on approval_requests to kb_app;
grant update (suggested_mode, routed_mode, routed_account_id, assigned_to)
  on approval_requests to kb_app;

-- what is waiting on whom. ONE view, so every badge counts the same way
-- — a badge computed twice is two badges that will eventually differ.
create view awaiting_me as
select r.restaurant_id, r.assigned_to as role, r.kind, r.status,
       count(*) as n,
       min(r.requested_at) as oldest,
       sum(r.amount) as total_amount
from approval_requests r
where r.status in ('pending','approved','returned','challenged')
  and r.assigned_to is not null
group by 1, 2, 3, 4;

alter view awaiting_me set (security_invoker = on);
grant select on awaiting_me to kb_app;
