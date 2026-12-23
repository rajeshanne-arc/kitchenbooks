-- 0069: who may pay from an account.
--
-- The branch that decides whether a payment is RECORDED or REQUESTED
-- currently asks "is this mode cash". The question that matters is "can
-- this person perform this payment", and the two coincide only because
-- cash is the one thing a store manager can hand over. This is the
-- column that lets the app ask the real question.
--
-- ONE ROLE, NOT A LIST — and the argument is a control one rather than
-- a convenience one. If two roles can pay from the till, "who paid
-- this" stops being answerable from the account. If that case ever
-- arrives it deserves its own argument rather than being pre-permitted
-- by the data structure.
--
-- NULL MEANS OWNER AND ACCOUNTANT, which is where every account starts
-- and where the four existing ones stay. It is deliberately the default
-- so that adding an account never accidentally widens who can spend
-- from it.
--
-- KEYED ON THE ROLE, NOT THE KIND, because a kind rule breaks the day
-- the store manager gets a UPI wallet he controls — kind='wallet' would
-- hand it to the owner and the code would need editing again. This is
-- one field on the master screen instead.

alter table money_accounts add column operated_by text
  check (operated_by is null
         or operated_by in ('owner','manager','chef','store','cashier','accountant'));

comment on column money_accounts.operated_by is
  'the one role that may pay from this account. NULL = owner and accountant.';

grant update (operated_by) on money_accounts to kb_app;
