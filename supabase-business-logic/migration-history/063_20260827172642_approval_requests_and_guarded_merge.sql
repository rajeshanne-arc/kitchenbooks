-- 0061: asking the owner, and merging without losing history.
--
-- THE LINE: an action that leaves a trace needs no permission; an action
-- that leaves NONE needs approval. A void writes a negative twin, a
-- retirement leaves the row, a corrected attendance mark keeps both — all
-- traceable by construction, so none of them come here. Discarding and
-- merging leave nothing behind unless something is written on purpose.
--
-- COMPETITOR NOTE, so the design is not softened later: Restaurant365
-- refuses to merge items AT ALL — their advice is to rename one "DO NOT
-- USE" — because items are tied to transactions and recipes. MarketMan
-- makes you delete the item from every recipe BY HAND first, and built a
-- "split" to undo merges people regretted. The refusal is reasonable for
-- a vendor who cannot inspect your data. We can, so we guard instead of
-- refusing — and the recipe guard is the one R365 was actually afraid of.

alter table items    add column merged_into uuid;
alter table vendors  add column merged_into uuid;
alter table items    add constraint items_merged_into_fk
  foreign key (restaurant_id, merged_into) references items (restaurant_id, id);
alter table vendors  add constraint vendors_merged_into_fk
  foreign key (restaurant_id, merged_into) references vendors (restaurant_id, id);

alter table items   drop constraint if exists items_status_check;
alter table items   add constraint items_status_check
  check (status in ('active','inactive','merged','discarded'));
alter table vendors drop constraint if exists vendors_status_check;
alter table vendors add constraint vendors_status_check
  check (status in ('active','inactive','merged','discarded'));

create table approval_requests (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references restaurants(id),
  kind text not null check (kind in ('discard','merge','reopen_period','other')),
  entity_type text not null,
  entity_id uuid not null,
  target_entity_id uuid,
  -- NOT NULL on purpose: a request with no why is a request nobody can
  -- judge, and the owner is being asked to approve something invisible.
  reason text not null,
  snapshot jsonb,
  status text not null default 'pending'
    check (status in ('pending','approved','refused','applied','failed','cancelled')),
  requested_by text, requested_at timestamptz not null default now(),
  decided_by text, decided_at timestamptz, decision_note text,
  applied_at timestamptz, applied_result jsonb
);
alter table approval_requests enable row level security;
alter table approval_requests force row level security;
create policy tenant_isolation on approval_requests using
  (restaurant_id = current_setting('app.restaurant_id', true)::uuid)
  with check (restaurant_id = current_setting('app.restaurant_id', true)::uuid);

-- WHAT POINTS AT THIS ROW — derived from pg_constraint, never a list.
-- items are referenced by THIRTEEN tables through four differently-named
-- columns (item_id, component_item_id twice, item_id again). A
-- hand-written guard would have missed one, and a delete guarded by an
-- incomplete count is the hand-maintained-copy fault in the one place it
-- destroys rather than misleads.
create function reference_counts(p_table text, p_id uuid)
returns table (referencing_table text, referencing_column text, n bigint)
language plpgsql
stable
set search_path = public
as $$
declare rec record; cnt bigint;
begin
  for rec in
    select cl.relname as tbl,
           (select attname from pg_attribute
             where attrelid = cl.oid
               and attnum = c.conkey[array_length(c.conkey,1)]) as col
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype = 'f' and ns.nspname = 'public' and pl.relname = p_table
  loop
    execute format('select count(*) from public.%I where %I = $1', rec.tbl, rec.col)
      into cnt using p_id;
    if cnt > 0 then
      referencing_table := rec.tbl; referencing_column := rec.col; n := cnt;
      return next;
    end if;
  end loop;
end $$;

grant execute on function reference_counts(text, uuid) to kb_app;
grant select, insert on approval_requests to kb_app;
grant update (status, decided_by, decided_at, decision_note,
              applied_at, applied_result) on approval_requests to kb_app;
grant update (merged_into, status) on items to kb_app;
grant update (merged_into, status) on vendors to kb_app;
