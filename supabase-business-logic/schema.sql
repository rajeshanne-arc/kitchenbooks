--
-- PostgreSQL database dump
--

\restrict 2dAC1lm4SZdZTAY3Pk69zsfaMtXrkbSRR2LR5ANMhSl5GtvYCSFUecQd3IZfCnE

-- Dumped from database version 17.6
-- Dumped by pg_dump version 17.12 (Homebrew)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: btree_gist; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA extensions;


--
-- Name: EXTENSION btree_gist; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION btree_gist IS 'support for indexing common datatypes in GiST';


--
-- Name: pg_stat_statements; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pg_stat_statements WITH SCHEMA extensions;


--
-- Name: EXTENSION pg_stat_statements; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION pg_stat_statements IS 'track planning and execution statistics of all SQL statements executed';


--
-- Name: pgcrypto; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;


--
-- Name: EXTENSION pgcrypto; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION pgcrypto IS 'cryptographic functions';


--
-- Name: supabase_vault; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS supabase_vault WITH SCHEMA vault;


--
-- Name: EXTENSION supabase_vault; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION supabase_vault IS 'Supabase Vault Extension';


--
-- Name: uuid-ossp; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA extensions;


--
-- Name: EXTENSION "uuid-ossp"; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION "uuid-ossp" IS 'generate universally unique identifiers (UUIDs)';


--
-- Name: business_date(timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.business_date(p_at timestamp with time zone DEFAULT now()) RETURNS date
    LANGUAGE sql STABLE
    AS $$
  select (
    (p_at at time zone coalesce(
        (select value from settings where key = 'timezone'), 'UTC'))
    - coalesce(
        (select value from settings where key = 'business_day_start'),
        '00:00')::interval
  )::date
$$;


--
-- Name: merge_items(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.merge_items(p_from uuid, p_to uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'an item cannot be merged into itself'; end if;

  select * into f from items where id = p_from and restaurant_id = tenant for update;
  select * into t from items where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the item being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving item does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving item % is not active', t.code; end if;

  if f.purchase_unit <> t.purchase_unit or f.stock_unit <> t.stock_unit then
    raise exception 'units differ: % is % / %, but % is % / %',
      f.code, f.purchase_unit, f.stock_unit,
      t.code, t.purchase_unit, t.stock_unit; end if;

  if exists (select 1 from recipe_lines a join recipe_lines b on b.recipe_id = a.recipe_id
             where a.component_item_id = p_from and b.component_item_id = p_to) then
    raise exception 'a recipe uses both % and % — remove one line first', f.code, t.code; end if;

  if exists (select 1 from pos_item_map a join pos_item_map b on b.pos_item_id = a.pos_item_id
             where a.item_id = p_from and b.item_id = p_to) then
    raise exception 'a POS item maps to both % and %', f.code, t.code; end if;

  for rec in
    select cl.relname as tbl,
           (select attname from pg_attribute
             where attrelid = cl.oid and attnum = c.conkey[array_length(c.conkey,1)]) as col
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype='f' and ns.nspname='public' and pl.relname='items'
      and cl.relname <> 'items'
  loop
    execute format('update public.%I set %I = $1 where %I = $2', rec.tbl, rec.col, rec.col)
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then moved := moved || jsonb_build_object(rec.tbl, cnt); end if;
  end loop;

  update items set status = 'merged', merged_into = p_to where id = p_from;
  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved);
end $_$;


--
-- Name: merge_recipes(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.merge_recipes(p_from uuid, p_to uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
  -- THE SEVEN. recipe_lines.recipe_id and dish_cost_snapshots.recipe_id
  -- are absent on purpose; see the migration comment.
  targets text[][] := array[
    ['pos_item_map','recipe_id'], ['productions','recipe_id'],
    ['kitchen_wastage','recipe_id'], ['non_revenue','recipe_id'],
    ['off_book_lines','recipe_id'], ['kitchen_closing_lines','component_recipe_id'],
    ['recipe_lines','component_recipe_id']];
  i int;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'a recipe cannot be merged into itself'; end if;

  select * into f from recipes where id = p_from and restaurant_id = tenant for update;
  select * into t from recipes where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the recipe being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving recipe does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving recipe % is not active', t.code; end if;

  -- KIND is this table's units rule: a dish freezes cost_per_portion, a
  -- sub freezes cost_per_output_unit. Merging across would cost every
  -- future line on the wrong basis.
  if f.kind <> t.kind then
    raise exception 'kinds differ: % is a %, but % is a %',
      f.code, f.kind, t.code, t.kind; end if;

  -- SECTION IS DELIBERATELY NOT A GUARD. Two duplicate dishes coded
  -- under different departments is precisely the case worth merging.

  -- THE CYCLE, which has no item analogue. The app refuses a component
  -- that closes a loop, but a merge can create one no single insert
  -- could: if the survivor already contains the closing recipe at any
  -- depth, merging makes it contain itself.
  if exists (
    with recursive down as (
      select rl.component_recipe_id as id from recipe_lines rl
       where rl.recipe_id = p_to and rl.component_recipe_id is not null
      union
      select rl.component_recipe_id from down d
        join recipe_lines rl on rl.recipe_id = d.id
       where rl.component_recipe_id is not null)
    select 1 from down where id = p_from)
  then raise exception '% is used inside % — merging would make it contain itself',
    f.code, t.code; end if;

  -- a recipe holding both, the same failure the item merge refuses over
  if exists (select 1 from recipe_lines a join recipe_lines b on b.recipe_id = a.recipe_id
             where a.component_recipe_id = p_from and b.component_recipe_id = p_to) then
    raise exception 'a recipe uses both % and % — remove one line first', f.code, t.code; end if;

  if exists (select 1 from pos_item_map a join pos_item_map b on b.pos_item_id = a.pos_item_id
             where a.recipe_id = p_from and b.recipe_id = p_to) then
    raise exception 'a POS item maps to both % and %', f.code, t.code; end if;

  for i in 1 .. array_length(targets, 1) loop
    execute format('update public.%I set %I = $1 where %I = $2',
                   targets[i][1], targets[i][2], targets[i][2])
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then
      moved := moved || jsonb_build_object(targets[i][1]||'.'||targets[i][2], cnt);
    end if;
  end loop;

  update recipes set status = 'merged', merged_into = p_to where id = p_from;
  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved,
    'kept', jsonb_build_array('recipe_lines.recipe_id — the closed card''s own ingredients',
                              'dish_cost_snapshots.recipe_id — a photograph'));
end $_$;


--
-- Name: merge_vendors(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.merge_vendors(p_from uuid, p_to uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $_$
declare
  tenant uuid := current_setting('app.restaurant_id', true)::uuid;
  f record; t record; rec record; moved jsonb := '{}'::jsonb; cnt bigint;
begin
  if tenant is null then raise exception 'no tenant announced'; end if;
  if p_from = p_to then raise exception 'a vendor cannot be merged into itself'; end if;

  select * into f from vendors where id = p_from and restaurant_id = tenant for update;
  select * into t from vendors where id = p_to   and restaurant_id = tenant for update;
  if f.id is null then raise exception 'the vendor being closed does not exist here'; end if;
  if t.id is null then raise exception 'the surviving vendor does not exist here'; end if;
  if t.status <> 'active' then
    raise exception 'the surviving vendor % is not active', t.code; end if;

  -- A vendor has no units and no composition, only transactions — which
  -- is exactly why Restaurant365 merges vendors while refusing items.
  for rec in
    select cl.relname as tbl,
           (select attname from pg_attribute
             where attrelid = cl.oid and attnum = c.conkey[array_length(c.conkey,1)]) as col
    from pg_constraint c
    join pg_class cl on cl.oid = c.conrelid
    join pg_class pl on pl.oid = c.confrelid
    join pg_namespace ns on ns.oid = cl.relnamespace
    where c.contype='f' and ns.nspname='public' and pl.relname='vendors'
      and cl.relname <> 'vendors'
  loop
    execute format('update public.%I set %I = $1 where %I = $2', rec.tbl, rec.col, rec.col)
      using p_to, p_from;
    get diagnostics cnt = row_count;
    if cnt > 0 then moved := moved || jsonb_build_object(rec.tbl, cnt); end if;
  end loop;

  -- opening balances are a fact about a party, so they add
  update vendors set opening_balance = coalesce(t.opening_balance,0) + coalesce(f.opening_balance,0)
   where id = p_to;
  update vendors set status = 'merged', merged_into = p_to, opening_balance = 0
   where id = p_from;

  return jsonb_build_object('from', f.code, 'to', t.code, 'moved', moved);
end $_$;


--
-- Name: next_doc_no(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.next_doc_no(p_restaurant uuid, p_type text, p_fy text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare n int;
begin
  insert into doc_sequences (restaurant_id, doc_type, fy_label, last_number)
  values (p_restaurant, p_type, p_fy, 1)
  on conflict (restaurant_id, doc_type, fy_label)
  do update set last_number = doc_sequences.last_number + 1
  returning last_number into n;
  return p_type || '-' || p_fy || '-' || lpad(n::text, 4, '0');
end $$;


--
-- Name: reference_counts(text, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reference_counts(p_table text, p_id uuid) RETURNS TABLE(referencing_table text, referencing_column text, n bigint)
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public'
    AS $_$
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
end $_$;


--
-- Name: standard_hours_per_day(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.standard_hours_per_day() RETURNS numeric
    LANGUAGE sql STABLE
    AS $_$
  select coalesce(
    (select case when value ~ '^[0-9]+(\.[0-9]+)?$' then value::numeric end
     from settings where key = 'standard_hours_per_day'),
    8)
$_$;


--
-- Name: tenant_for_username(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.tenant_for_username(p_username text) RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select restaurant_id
  from app_users
  where lower(username) = lower(trim(p_username))
    and status = 'active'
  limit 1
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: cash_vouchers; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.cash_vouchers (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    voucher_date date NOT NULL,
    amount numeric NOT NULL,
    paid_to text NOT NULL,
    paid_by text DEFAULT 'cashier'::text NOT NULL,
    owner_name text,
    category text DEFAULT 'general'::text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    is_stock_purchase boolean DEFAULT false NOT NULL,
    is_casual_labour boolean DEFAULT false NOT NULL,
    account_id uuid,
    doc_no text,
    staff_advance_id uuid,
    CONSTRAINT cash_vouchers_paid_by_check CHECK ((paid_by = ANY (ARRAY['cashier'::text, 'owner'::text])))
);

ALTER TABLE ONLY public.cash_vouchers FORCE ROW LEVEL SECURITY;


--
-- Name: COLUMN cash_vouchers.is_stock_purchase; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.cash_vouchers.is_stock_purchase IS 'Drawer-paid goods for the kitchen. pnl_monthly.purchases UNIONs these with the purchases table — see the pur CTE — so they reach COGS. They do NOT reach stock_on_hand or item_costs: no vendor, no item, no lines.';


--
-- Name: COLUMN cash_vouchers.is_casual_labour; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.cash_vouchers.is_casual_labour IS 'Drawer-paid casual labour. pnl_monthly.casual_labour UNIONs these with the casual_labour table — see the cas CTE. Changing either side changes the labour line.';


--
-- Name: COLUMN cash_vouchers.staff_advance_id; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.cash_vouchers.staff_advance_id IS 'a voucher that handed over an advance. The voucher is the money leaving the drawer; the advance is what it created. Such a voucher must NOT also write an expenses row — it is a receivable, not a cost.';


--
-- Name: casual_labour; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.casual_labour (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    work_date date NOT NULL,
    section_id uuid,
    persons integer DEFAULT 1 NOT NULL,
    description text,
    amount numeric NOT NULL,
    paid_via text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid,
    doc_no text
);

ALTER TABLE ONLY public.casual_labour FORCE ROW LEVEL SECURITY;


--
-- Name: contract_bills; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.contract_bills (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    bill_date date NOT NULL,
    vendor_name text NOT NULL,
    service text,
    headcount integer,
    period_start date,
    period_end date,
    amount numeric NOT NULL,
    paid_via text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid,
    doc_no text
);

ALTER TABLE ONLY public.contract_bills FORCE ROW LEVEL SECURITY;


--
-- Name: day_closes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.day_closes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    close_date date NOT NULL,
    opening_cash numeric NOT NULL,
    extra_cash_in numeric DEFAULT 0 NOT NULL,
    handed_over numeric DEFAULT 0 NOT NULL,
    handed_to text,
    cash_counted numeric NOT NULL,
    bank_settled numeric,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    bank_account_id uuid,
    seq bigint NOT NULL
);

ALTER TABLE ONLY public.day_closes FORCE ROW LEVEL SECURITY;


--
-- Name: day_close_current; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.day_close_current WITH (security_invoker='on') AS
 SELECT DISTINCT ON (restaurant_id, close_date) id,
    restaurant_id,
    close_date,
    opening_cash,
    extra_cash_in,
    handed_over,
    handed_to,
    cash_counted,
    bank_settled,
    note,
    entered_by,
    created_at,
    bank_account_id,
    seq
   FROM public.day_closes
  ORDER BY restaurant_id, close_date, created_at DESC, seq DESC;


--
-- Name: expenses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expenses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    expense_date date NOT NULL,
    category text NOT NULL,
    payee text,
    amount numeric NOT NULL,
    paid_via text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid,
    doc_no text
);

ALTER TABLE ONLY public.expenses FORCE ROW LEVEL SECURITY;


--
-- Name: money_accounts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.money_accounts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    identifier text,
    opening_balance numeric DEFAULT 0 NOT NULL,
    opening_date date,
    sort_order integer DEFAULT 99 NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    is_till boolean DEFAULT false NOT NULL,
    CONSTRAINT money_accounts_kind_check CHECK ((kind = ANY (ARRAY['cash'::text, 'bank'::text, 'wallet'::text, 'card_settlement'::text, 'owner'::text, 'other'::text]))),
    CONSTRAINT money_accounts_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.money_accounts FORCE ROW LEVEL SECURITY;


--
-- Name: other_income; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.other_income (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    income_date date NOT NULL,
    item text NOT NULL,
    qty numeric,
    unit text,
    amount numeric NOT NULL,
    buyer text,
    received_by text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid
);

ALTER TABLE ONLY public.other_income FORCE ROW LEVEL SECURITY;


--
-- Name: partner_settlements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.partner_settlements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    partner text NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    gross_sales numeric,
    commission numeric,
    other_deductions numeric,
    amount_received numeric,
    received_date date,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    reference text,
    billed_by_us numeric,
    claimed_by_them numeric,
    gap numeric GENERATED ALWAYS AS ((COALESCE(billed_by_us, (0)::numeric) - COALESCE(claimed_by_them, (0)::numeric))) STORED,
    account_id uuid
);

ALTER TABLE ONLY public.partner_settlements FORCE ROW LEVEL SECURITY;


--
-- Name: payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    paid_date date NOT NULL,
    vendor_id uuid NOT NULL,
    amount numeric NOT NULL,
    mode text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid,
    doc_no text
);

ALTER TABLE ONLY public.payments FORCE ROW LEVEL SECURITY;


--
-- Name: payroll_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    run_id uuid NOT NULL,
    staff_id uuid NOT NULL,
    days_in_period numeric NOT NULL,
    days_paid numeric NOT NULL,
    base_salary numeric NOT NULL,
    earned numeric NOT NULL,
    overtime numeric DEFAULT 0 NOT NULL,
    advance_recovered numeric DEFAULT 0 NOT NULL,
    other_deduction numeric DEFAULT 0 NOT NULL,
    withholding numeric DEFAULT 0 NOT NULL,
    net_payable numeric NOT NULL,
    pay_mode text,
    account_id uuid,
    paid_on date,
    note text,
    restaurant_id uuid NOT NULL,
    CONSTRAINT payroll_lines_check CHECK ((days_paid <= days_in_period)),
    CONSTRAINT payroll_lines_days_in_period_check CHECK ((days_in_period > (0)::numeric)),
    CONSTRAINT payroll_lines_days_paid_check CHECK ((days_paid >= (0)::numeric))
);

ALTER TABLE ONLY public.payroll_lines FORCE ROW LEVEL SECURITY;


--
-- Name: payroll_runs; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.payroll_runs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    doc_no text,
    status text DEFAULT 'draft'::text NOT NULL,
    prepared_by text,
    prepared_at timestamp with time zone DEFAULT now() NOT NULL,
    approved_by text,
    approved_at timestamp with time zone,
    note text,
    CONSTRAINT payroll_runs_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'approved'::text, 'paid'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY public.payroll_runs FORCE ROW LEVEL SECURITY;


--
-- Name: staff; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.staff (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    designation text,
    section_id uuid,
    grade text,
    employment_type text DEFAULT 'full_time'::text NOT NULL,
    base_salary numeric,
    pay_mode text,
    joined date,
    left_date date,
    reports_to uuid,
    phone text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    bank_name text,
    account_no text,
    ifsc text,
    upi_id text,
    pan text,
    uan text,
    pf_number text,
    esic_number text,
    dob date,
    gender text,
    emergency_name text,
    emergency_phone text,
    emergency_relation text,
    address text,
    aadhaar text,
    CONSTRAINT staff_employment_type_check CHECK ((employment_type = ANY (ARRAY['full_time'::text, 'trainee'::text, 'contract'::text]))),
    CONSTRAINT staff_grade_check CHECK ((grade = ANY (ARRAY['L1'::text, 'L2'::text, 'L3'::text, 'L4'::text, 'L5'::text, 'L6'::text, 'L7'::text]))),
    CONSTRAINT staff_pay_mode_check CHECK ((pay_mode = ANY (ARRAY['account'::text, 'cash'::text]))),
    CONSTRAINT staff_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY public.staff FORCE ROW LEVEL SECURITY;


--
-- Name: staff_advances; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.staff_advances (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    adv_date date NOT NULL,
    staff_id uuid NOT NULL,
    amount numeric NOT NULL,
    account_id uuid,
    doc_no text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    instalment numeric,
    expected_end date,
    approved_request_id uuid,
    CONSTRAINT staff_advances_instalment_check CHECK (((instalment IS NULL) OR (instalment > (0)::numeric)))
);

ALTER TABLE ONLY public.staff_advances FORCE ROW LEVEL SECURITY;


--
-- Name: COLUMN staff_advances.instalment; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.staff_advances.instalment IS 'set = a loan, recovered this much per payroll. null = an advance, recovered in full next payroll.';


--
-- Name: COLUMN staff_advances.expected_end; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.staff_advances.expected_end IS 'when the last instalment is due, so a missed month is visible as a gap rather than a silence.';


--
-- Name: staff_fund_movements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.staff_fund_movements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    move_date date NOT NULL,
    direction text NOT NULL,
    amount numeric NOT NULL,
    source text,
    staff_id uuid,
    account_id uuid,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT staff_fund_movements_direction_check CHECK ((direction = ANY (ARRAY['collected'::text, 'distributed'::text])))
);

ALTER TABLE ONLY public.staff_fund_movements FORCE ROW LEVEL SECURITY;


--
-- Name: vendors; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vendors (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    primary_category text NOT NULL,
    supplies text[] DEFAULT '{}'::text[] NOT NULL,
    gstin text,
    phone text,
    payment_terms text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    nature_of_supply text,
    contact_person text,
    alt_phone text,
    email text,
    address text,
    opening_balance numeric DEFAULT 0 NOT NULL,
    bank_name text,
    account_no text,
    ifsc text,
    upi_id text,
    notes text,
    merged_into uuid,
    CONSTRAINT vendors_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.vendors FORCE ROW LEVEL SECURITY;


--
-- Name: withholdings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.withholdings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    wh_date date NOT NULL,
    entity_type text,
    entity_id uuid,
    party text NOT NULL,
    regime_code text,
    base_amount numeric,
    rate_pct numeric,
    amount numeric NOT NULL,
    deposited_on date,
    challan_ref text,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    account_id uuid
);

ALTER TABLE ONLY public.withholdings FORCE ROW LEVEL SECURITY;


--
-- Name: money_movements; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.money_movements WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    'Payment'::text AS kind,
    p.doc_no,
    p.paid_date AS move_date,
    p.account_id,
    (- p.amount) AS amount,
    v.name AS party,
    COALESCE(p.note, ''::text) AS narration,
    p.entered_by,
    p.created_at,
    'payment'::text AS entity_type,
    p.id AS entity_id
   FROM (public.payments p
     JOIN public.vendors v ON ((v.id = p.vendor_id)))
UNION ALL
 SELECT e.restaurant_id,
    'Expense'::text AS kind,
    e.doc_no,
    e.expense_date AS move_date,
    e.account_id,
    (- e.amount) AS amount,
    COALESCE(e.payee, e.category) AS party,
    COALESCE(e.note, ''::text) AS narration,
    e.entered_by,
    e.created_at,
    'expense'::text AS entity_type,
    e.id AS entity_id
   FROM public.expenses e
UNION ALL
 SELECT c.restaurant_id,
    'Voucher'::text AS kind,
    c.doc_no,
    c.voucher_date AS move_date,
    c.account_id,
    (- c.amount) AS amount,
    c.paid_to AS party,
    COALESCE(c.note, c.category) AS narration,
    c.entered_by,
    c.created_at,
    'cash_voucher'::text AS entity_type,
    c.id AS entity_id
   FROM public.cash_vouchers c
UNION ALL
 SELECT o.restaurant_id,
    'Other income'::text AS kind,
    NULL::text AS doc_no,
    o.income_date AS move_date,
    o.account_id,
    o.amount,
    COALESCE(o.buyer, o.item) AS party,
    o.item AS narration,
    o.entered_by,
    o.created_at,
    'other_income'::text AS entity_type,
    o.id AS entity_id
   FROM public.other_income o
UNION ALL
 SELECT b.restaurant_id,
    'Contract bill'::text AS kind,
    b.doc_no,
    b.bill_date AS move_date,
    b.account_id,
    (- b.amount) AS amount,
    b.vendor_name AS party,
    COALESCE(b.note, b.service, ''::text) AS narration,
    b.entered_by,
    b.created_at,
    'contract_bill'::text AS entity_type,
    b.id AS entity_id
   FROM public.contract_bills b
UNION ALL
 SELECT l.restaurant_id,
    'Casual labour'::text AS kind,
    l.doc_no,
    l.work_date AS move_date,
    l.account_id,
    (- l.amount) AS amount,
    COALESCE(l.description, 'Casual labour'::text) AS party,
    COALESCE(l.note, ''::text) AS narration,
    l.entered_by,
    l.created_at,
    'casual_labour'::text AS entity_type,
    l.id AS entity_id
   FROM public.casual_labour l
UNION ALL
 SELECT a.restaurant_id,
    'Staff advance'::text AS kind,
    a.doc_no,
    a.adv_date AS move_date,
    a.account_id,
    (- a.amount) AS amount,
    s.name AS party,
    COALESCE(a.note, ''::text) AS narration,
    a.entered_by,
    a.created_at,
    'staff_advance'::text AS entity_type,
    a.id AS entity_id
   FROM (public.staff_advances a
     JOIN public.staff s ON ((s.id = a.staff_id)))
UNION ALL
 SELECT t.restaurant_id,
    'Settlement'::text AS kind,
    NULL::text AS doc_no,
    t.received_date AS move_date,
    t.account_id,
    t.amount_received AS amount,
    t.partner AS party,
    COALESCE(t.note, t.reference, ''::text) AS narration,
    t.entered_by,
    t.created_at,
    'settlement'::text AS entity_type,
    t.id AS entity_id
   FROM public.partner_settlements t
UNION ALL
 SELECT f.restaurant_id,
    'Staff fund'::text AS kind,
    NULL::text AS doc_no,
    f.move_date,
    f.account_id,
        CASE f.direction
            WHEN 'collected'::text THEN f.amount
            ELSE (- f.amount)
        END AS amount,
    COALESCE(f.source, 'Staff fund'::text) AS party,
    COALESCE(f.note, ''::text) AS narration,
    f.entered_by,
    f.created_at,
    'staff_fund'::text AS entity_type,
    f.id AS entity_id
   FROM public.staff_fund_movements f
UNION ALL
 SELECT r.restaurant_id,
    'Payroll'::text AS kind,
    r.doc_no,
    l.paid_on AS move_date,
    l.account_id,
    (- l.net_payable) AS amount,
    s.name AS party,
    ('Salary '::text || to_char((r.period_start)::timestamp with time zone, 'Mon YYYY'::text)) AS narration,
    COALESCE(r.approved_by, r.prepared_by) AS entered_by,
    r.prepared_at AS created_at,
    'payroll_line'::text AS entity_type,
    l.id AS entity_id
   FROM ((public.payroll_lines l
     JOIN public.payroll_runs r ON ((r.id = l.run_id)))
     JOIN public.staff s ON ((s.id = l.staff_id)))
  WHERE (l.paid_on IS NOT NULL)
UNION ALL
 SELECT w.restaurant_id,
    'Tax deposited'::text AS kind,
    w.challan_ref AS doc_no,
    w.deposited_on AS move_date,
    w.account_id,
    (- w.amount) AS amount,
    w.party,
    COALESCE(w.regime_code, 'Withholding'::text) AS narration,
    w.entered_by,
    w.created_at,
    'withholding'::text AS entity_type,
    w.id AS entity_id
   FROM public.withholdings w
  WHERE (w.deposited_on IS NOT NULL);


--
-- Name: account_balances; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.account_balances WITH (security_invoker='on') AS
 SELECT a.restaurant_id,
    a.id AS account_id,
    a.name,
    a.kind,
    a.identifier,
    a.opening_balance,
    COALESCE(m.moved, (0)::numeric) AS movements,
        CASE
            WHEN (a.is_till AND (dc.cash_counted IS NOT NULL)) THEN dc.cash_counted
            ELSE (a.opening_balance + COALESCE(m.moved, (0)::numeric))
        END AS balance,
    m.last_move,
        CASE
            WHEN (a.is_till AND (dc.cash_counted IS NOT NULL)) THEN 'counted'::text
            ELSE 'computed'::text
        END AS basis,
    dc.close_date AS counted_on,
    a.is_till
   FROM ((public.money_accounts a
     LEFT JOIN ( SELECT money_movements.account_id,
            sum(money_movements.amount) AS moved,
            max(money_movements.move_date) AS last_move
           FROM public.money_movements
          GROUP BY money_movements.account_id) m ON ((m.account_id = a.id)))
     LEFT JOIN LATERAL ( SELECT d.cash_counted,
            d.close_date
           FROM public.day_close_current d
          WHERE (d.restaurant_id = a.restaurant_id)
          ORDER BY d.close_date DESC
         LIMIT 1) dc ON (a.is_till))
  WHERE (a.status = 'active'::text);


--
-- Name: attendance; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attendance (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    att_date date NOT NULL,
    staff_id uuid NOT NULL,
    status text NOT NULL,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    extra_hours numeric,
    seq bigint NOT NULL,
    CONSTRAINT attendance_extra_hours_check CHECK (((extra_hours IS NULL) OR (extra_hours > (0)::numeric))),
    CONSTRAINT attendance_status_check CHECK ((status = ANY (ARRAY['present'::text, 'half'::text, 'off'::text, 'leave'::text, 'absent'::text])))
);

ALTER TABLE ONLY public.attendance FORCE ROW LEVEL SECURITY;


--
-- Name: due_payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.due_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    due_date date NOT NULL,
    party text NOT NULL,
    amount numeric NOT NULL,
    against_what text,
    ref text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.due_payments FORCE ROW LEVEL SECURITY;


--
-- Name: indents; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.indents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    indent_date date NOT NULL,
    section_id uuid NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    catering_id uuid,
    session text DEFAULT 'Morning'::text NOT NULL,
    CONSTRAINT indents_status_check CHECK ((status = ANY (ARRAY['open'::text, 'issued'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY public.indents FORCE ROW LEVEL SECURITY;


--
-- Name: issues; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.issues (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    issue_date date NOT NULL,
    section_id uuid NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    indent_id uuid,
    session text DEFAULT 'Morning'::text NOT NULL,
    catering_id uuid
);

ALTER TABLE ONLY public.issues FORCE ROW LEVEL SECURITY;


--
-- Name: kitchen_closings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.kitchen_closings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    section_id uuid NOT NULL,
    close_date date NOT NULL,
    closing_value numeric NOT NULL,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint NOT NULL,
    CONSTRAINT kitchen_closings_closing_value_check CHECK ((closing_value >= (0)::numeric))
);

ALTER TABLE ONLY public.kitchen_closings FORCE ROW LEVEL SECURITY;


--
-- Name: kitchen_wastage; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.kitchen_wastage (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    section_id uuid NOT NULL,
    waste_date date NOT NULL,
    item_id uuid,
    qty numeric,
    value numeric NOT NULL,
    reason text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    recipe_id uuid,
    CONSTRAINT kitchen_wastage_one_component CHECK (((item_id IS NULL) OR (recipe_id IS NULL)))
);

ALTER TABLE ONLY public.kitchen_wastage FORCE ROW LEVEL SECURITY;


--
-- Name: non_revenue; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.non_revenue (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    nr_date date NOT NULL,
    reason text NOT NULL,
    recipe_id uuid,
    description text,
    qty numeric,
    menu_value numeric,
    cost_value numeric DEFAULT 0 NOT NULL,
    given_to text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.non_revenue FORCE ROW LEVEL SECURITY;


--
-- Name: off_book_orders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.off_book_orders (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    order_date date NOT NULL,
    description text,
    amount numeric NOT NULL,
    payment_mode text DEFAULT 'Cash'::text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    customer text,
    received_into text,
    account_id uuid
);

ALTER TABLE ONLY public.off_book_orders FORCE ROW LEVEL SECURITY;


--
-- Name: productions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.productions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    section_id uuid NOT NULL,
    prod_date date NOT NULL,
    recipe_id uuid NOT NULL,
    output_qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((output_qty * unit_cost)) STORED,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.productions FORCE ROW LEVEL SECURITY;


--
-- Name: purchases; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchases (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    bill_date date NOT NULL,
    vendor_id uuid NOT NULL,
    bill_no text,
    goods_total numeric NOT NULL,
    gst_total numeric DEFAULT 0 NOT NULL,
    transport numeric DEFAULT 0 NOT NULL,
    bill_total numeric GENERATED ALWAYS AS (((goods_total + gst_total) + transport)) STORED,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    doc_no text,
    purchase_order_id uuid
);

ALTER TABLE ONLY public.purchases FORCE ROW LEVEL SECURITY;


--
-- Name: returns; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.returns (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    return_date date NOT NULL,
    section_id uuid NOT NULL,
    reason text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.returns FORCE ROW LEVEL SECURITY;


--
-- Name: stock_counts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_counts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    count_date date NOT NULL,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    accepted_at timestamp with time zone,
    accepted_by text
);

ALTER TABLE ONLY public.stock_counts FORCE ROW LEVEL SECURITY;


--
-- Name: wastage; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.wastage (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    waste_date date NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((qty * unit_cost)) STORED,
    reason text NOT NULL,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.wastage FORCE ROW LEVEL SECURITY;


--
-- Name: activity_log; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.activity_log WITH (security_invoker='on') AS
 SELECT purchases.restaurant_id,
    'Bill'::text AS what,
    purchases.id,
    purchases.created_at,
    purchases.entered_by,
    (purchases.bill_date)::text AS on_date,
    purchases.bill_total AS amount,
    (purchases.reverses_id IS NOT NULL) AS is_reversal
   FROM public.purchases
UNION ALL
 SELECT payments.restaurant_id,
    'Payment'::text AS what,
    payments.id,
    payments.created_at,
    payments.entered_by,
    (payments.paid_date)::text AS on_date,
    payments.amount,
    (payments.reverses_id IS NOT NULL) AS is_reversal
   FROM public.payments
UNION ALL
 SELECT issues.restaurant_id,
    'Issue'::text AS what,
    issues.id,
    issues.created_at,
    issues.entered_by,
    (issues.issue_date)::text AS on_date,
    NULL::numeric AS amount,
    (issues.reverses_id IS NOT NULL) AS is_reversal
   FROM public.issues
UNION ALL
 SELECT returns.restaurant_id,
    'Return'::text AS what,
    returns.id,
    returns.created_at,
    returns.entered_by,
    (returns.return_date)::text AS on_date,
    NULL::numeric AS amount,
    (returns.reverses_id IS NOT NULL) AS is_reversal
   FROM public.returns
UNION ALL
 SELECT wastage.restaurant_id,
    'Store loss'::text AS what,
    wastage.id,
    wastage.created_at,
    wastage.entered_by,
    (wastage.waste_date)::text AS on_date,
    wastage.value AS amount,
    (wastage.reverses_id IS NOT NULL) AS is_reversal
   FROM public.wastage
UNION ALL
 SELECT kitchen_wastage.restaurant_id,
    'Kitchen loss'::text AS what,
    kitchen_wastage.id,
    kitchen_wastage.created_at,
    kitchen_wastage.entered_by,
    (kitchen_wastage.waste_date)::text AS on_date,
    kitchen_wastage.value AS amount,
    (kitchen_wastage.reverses_id IS NOT NULL) AS is_reversal
   FROM public.kitchen_wastage
UNION ALL
 SELECT indents.restaurant_id,
    'Indent'::text AS what,
    indents.id,
    indents.created_at,
    indents.entered_by,
    (indents.indent_date)::text AS on_date,
    NULL::numeric AS amount,
    false AS is_reversal
   FROM public.indents
UNION ALL
 SELECT productions.restaurant_id,
    'Production'::text AS what,
    productions.id,
    productions.created_at,
    productions.entered_by,
    (productions.prod_date)::text AS on_date,
    productions.value AS amount,
    (productions.reverses_id IS NOT NULL) AS is_reversal
   FROM public.productions
UNION ALL
 SELECT kitchen_closings.restaurant_id,
    'Closing'::text AS what,
    kitchen_closings.id,
    kitchen_closings.created_at,
    kitchen_closings.entered_by,
    (kitchen_closings.close_date)::text AS on_date,
    kitchen_closings.closing_value AS amount,
    false AS is_reversal
   FROM public.kitchen_closings
UNION ALL
 SELECT day_closes.restaurant_id,
    'Day close'::text AS what,
    day_closes.id,
    day_closes.created_at,
    day_closes.entered_by,
    (day_closes.close_date)::text AS on_date,
    day_closes.cash_counted AS amount,
    false AS is_reversal
   FROM public.day_closes
UNION ALL
 SELECT cash_vouchers.restaurant_id,
    'Voucher'::text AS what,
    cash_vouchers.id,
    cash_vouchers.created_at,
    cash_vouchers.entered_by,
    (cash_vouchers.voucher_date)::text AS on_date,
    cash_vouchers.amount,
    (cash_vouchers.reverses_id IS NOT NULL) AS is_reversal
   FROM public.cash_vouchers
UNION ALL
 SELECT other_income.restaurant_id,
    'Other income'::text AS what,
    other_income.id,
    other_income.created_at,
    other_income.entered_by,
    (other_income.income_date)::text AS on_date,
    other_income.amount,
    (other_income.reverses_id IS NOT NULL) AS is_reversal
   FROM public.other_income
UNION ALL
 SELECT off_book_orders.restaurant_id,
    'Off-book'::text AS what,
    off_book_orders.id,
    off_book_orders.created_at,
    off_book_orders.entered_by,
    (off_book_orders.order_date)::text AS on_date,
    off_book_orders.amount,
    (off_book_orders.reverses_id IS NOT NULL) AS is_reversal
   FROM public.off_book_orders
UNION ALL
 SELECT non_revenue.restaurant_id,
    'Non-revenue'::text AS what,
    non_revenue.id,
    non_revenue.created_at,
    non_revenue.entered_by,
    (non_revenue.nr_date)::text AS on_date,
    non_revenue.cost_value AS amount,
    (non_revenue.reverses_id IS NOT NULL) AS is_reversal
   FROM public.non_revenue
UNION ALL
 SELECT due_payments.restaurant_id,
    'Due'::text AS what,
    due_payments.id,
    due_payments.created_at,
    due_payments.entered_by,
    (due_payments.due_date)::text AS on_date,
    due_payments.amount,
    (due_payments.reverses_id IS NOT NULL) AS is_reversal
   FROM public.due_payments
UNION ALL
 SELECT partner_settlements.restaurant_id,
    'Settlement'::text AS what,
    partner_settlements.id,
    partner_settlements.created_at,
    partner_settlements.entered_by,
    (partner_settlements.received_date)::text AS on_date,
    partner_settlements.amount_received AS amount,
    (partner_settlements.reverses_id IS NOT NULL) AS is_reversal
   FROM public.partner_settlements
UNION ALL
 SELECT expenses.restaurant_id,
    'Expense'::text AS what,
    expenses.id,
    expenses.created_at,
    expenses.entered_by,
    (expenses.expense_date)::text AS on_date,
    expenses.amount,
    (expenses.reverses_id IS NOT NULL) AS is_reversal
   FROM public.expenses
UNION ALL
 SELECT contract_bills.restaurant_id,
    'Contract bill'::text AS what,
    contract_bills.id,
    contract_bills.created_at,
    contract_bills.entered_by,
    (contract_bills.bill_date)::text AS on_date,
    contract_bills.amount,
    (contract_bills.reverses_id IS NOT NULL) AS is_reversal
   FROM public.contract_bills
UNION ALL
 SELECT casual_labour.restaurant_id,
    'Casual labour'::text AS what,
    casual_labour.id,
    casual_labour.created_at,
    casual_labour.entered_by,
    (casual_labour.work_date)::text AS on_date,
    casual_labour.amount,
    (casual_labour.reverses_id IS NOT NULL) AS is_reversal
   FROM public.casual_labour
UNION ALL
 SELECT attendance.restaurant_id,
    'Attendance'::text AS what,
    attendance.id,
    attendance.created_at,
    attendance.entered_by,
    (attendance.att_date)::text AS on_date,
    NULL::numeric AS amount,
    false AS is_reversal
   FROM public.attendance
UNION ALL
 SELECT stock_counts.restaurant_id,
    'Stock count'::text AS what,
    stock_counts.id,
    stock_counts.created_at,
    stock_counts.entered_by,
    (stock_counts.count_date)::text AS on_date,
    NULL::numeric AS amount,
    false AS is_reversal
   FROM public.stock_counts;


--
-- Name: staff_owes; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.staff_owes WITH (security_invoker='on') AS
 SELECT a.restaurant_id,
    a.staff_id,
    st.code,
    st.name,
    st.status AS staff_status,
    st.base_salary,
    sum(a.amount) FILTER (WHERE ((a.instalment IS NULL) AND (a.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.staff_advances x
          WHERE (x.reverses_id = a.id)))))) AS advances_given,
    sum(a.amount) FILTER (WHERE ((a.instalment IS NOT NULL) AND (a.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.staff_advances x
          WHERE (x.reverses_id = a.id)))))) AS loans_given,
    max(a.instalment) AS instalment,
    max(a.expected_end) AS expected_end,
    COALESCE(( SELECT sum(pl.advance_recovered) AS sum
           FROM (public.payroll_lines pl
             JOIN public.payroll_runs r ON ((r.id = pl.run_id)))
          WHERE ((pl.staff_id = a.staff_id) AND (r.status <> 'void'::text))), (0)::numeric) AS recovered,
    GREATEST((0)::numeric, (COALESCE(sum(a.amount) FILTER (WHERE ((a.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.staff_advances x
          WHERE (x.reverses_id = a.id)))))), (0)::numeric) - COALESCE(( SELECT sum(pl.advance_recovered) AS sum
           FROM (public.payroll_lines pl
             JOIN public.payroll_runs r ON ((r.id = pl.run_id)))
          WHERE ((pl.staff_id = a.staff_id) AND (r.status <> 'void'::text))), (0)::numeric))) AS outstanding,
        CASE
            WHEN ((st.base_salary IS NULL) OR (st.base_salary = (0)::numeric)) THEN NULL::numeric
            ELSE round((GREATEST((0)::numeric, (COALESCE(sum(a.amount) FILTER (WHERE ((a.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
               FROM public.staff_advances x
              WHERE (x.reverses_id = a.id)))))), (0)::numeric) - COALESCE(( SELECT sum(pl.advance_recovered) AS sum
               FROM (public.payroll_lines pl
                 JOIN public.payroll_runs r ON ((r.id = pl.run_id)))
              WHERE ((pl.staff_id = a.staff_id) AND (r.status <> 'void'::text))), (0)::numeric))) / st.base_salary), 2)
        END AS months_of_salary
   FROM (public.staff_advances a
     JOIN public.staff st ON ((st.id = a.staff_id)))
  GROUP BY a.restaurant_id, a.staff_id, st.code, st.name, st.status, st.base_salary;


--
-- Name: vendor_return_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vendor_return_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    vendor_return_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    rate numeric NOT NULL,
    amount numeric GENERATED ALWAYS AS ((qty * rate)) STORED,
    restaurant_id uuid NOT NULL,
    reason text,
    source_purchase_line_id uuid,
    CONSTRAINT vendor_return_lines_qty_check CHECK ((qty > (0)::numeric))
);

ALTER TABLE ONLY public.vendor_return_lines FORCE ROW LEVEL SECURITY;


--
-- Name: vendor_returns; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vendor_returns (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    return_date date NOT NULL,
    vendor_id uuid NOT NULL,
    reason text,
    credit_note_ref text,
    settled_against_purchase_id uuid,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.vendor_returns FORCE ROW LEVEL SECURITY;


--
-- Name: vendor_dues; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_dues WITH (security_invoker='on') AS
 SELECT v.restaurant_id,
    v.id AS vendor_id,
    v.code,
    v.name,
    COALESCE(p.purchased, (0)::numeric) AS purchased,
    COALESCE(pay.paid, (0)::numeric) AS paid,
    (((v.opening_balance + COALESCE(p.purchased, (0)::numeric)) - COALESCE(cr.credits, (0)::numeric)) - COALESCE(pay.paid, (0)::numeric)) AS balance,
    v.opening_balance,
    COALESCE(cr.credits, (0)::numeric) AS credits
   FROM (((public.vendors v
     LEFT JOIN ( SELECT purchases.vendor_id,
            sum(purchases.bill_total) AS purchased
           FROM public.purchases
          GROUP BY purchases.vendor_id) p ON ((p.vendor_id = v.id)))
     LEFT JOIN ( SELECT payments.vendor_id,
            sum(payments.amount) AS paid
           FROM public.payments
          GROUP BY payments.vendor_id) pay ON ((pay.vendor_id = v.id)))
     LEFT JOIN ( SELECT r.vendor_id,
            sum(l.amount) AS credits
           FROM (public.vendor_return_lines l
             JOIN public.vendor_returns r ON ((r.id = l.vendor_return_id)))
          WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.vendor_returns x
                  WHERE (x.reverses_id = r.id)))))
          GROUP BY r.vendor_id) cr ON ((cr.vendor_id = v.id)));


--
-- Name: vendor_credit; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_credit WITH (security_invoker='on') AS
 SELECT d.restaurant_id,
    d.vendor_id,
    v.code,
    v.name,
    (- d.balance) AS credit,
    ( SELECT max(p.bill_date) AS max
           FROM public.purchases p
          WHERE ((p.vendor_id = v.id) AND (p.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.purchases x
                  WHERE (x.reverses_id = p.id)))))) AS last_bill,
    v.payment_terms
   FROM (public.vendor_dues d
     JOIN public.vendors v ON ((v.id = d.vendor_id)))
  WHERE (d.balance < (0)::numeric);


--
-- Name: advances_ledger; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.advances_ledger WITH (security_invoker='on') AS
 SELECT staff_owes.restaurant_id,
    'salary advance'::text AS kind,
    staff_owes.code AS subject_code,
    staff_owes.name AS subject,
    staff_owes.outstanding AS amount,
    NULL::date AS since,
    staff_owes.months_of_salary AS exposure
   FROM public.staff_owes
  WHERE ((staff_owes.outstanding > (0)::numeric) AND (staff_owes.instalment IS NULL))
UNION ALL
 SELECT staff_owes.restaurant_id,
    'loan'::text AS kind,
    staff_owes.code AS subject_code,
    staff_owes.name AS subject,
    staff_owes.outstanding AS amount,
    staff_owes.expected_end AS since,
    staff_owes.months_of_salary AS exposure
   FROM public.staff_owes
  WHERE ((staff_owes.outstanding > (0)::numeric) AND (staff_owes.instalment IS NOT NULL))
UNION ALL
 SELECT vendor_credit.restaurant_id,
    'vendor credit'::text AS kind,
    vendor_credit.code AS subject_code,
    vendor_credit.name AS subject,
    vendor_credit.credit AS amount,
    vendor_credit.last_bill AS since,
    NULL::numeric AS exposure
   FROM public.vendor_credit;


--
-- Name: advances_outstanding; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.advances_outstanding WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.id AS staff_id,
    s.code,
    s.name,
    COALESCE(a.given, (0)::numeric) AS given,
    COALESCE(r.recovered, (0)::numeric) AS recovered,
    (COALESCE(a.given, (0)::numeric) - COALESCE(r.recovered, (0)::numeric)) AS outstanding,
    a.last_advance
   FROM ((public.staff s
     LEFT JOIN ( SELECT staff_advances.staff_id,
            sum(staff_advances.amount) AS given,
            max(staff_advances.adv_date) AS last_advance
           FROM public.staff_advances
          WHERE (staff_advances.reverses_id IS NULL)
          GROUP BY staff_advances.staff_id) a ON ((a.staff_id = s.id)))
     LEFT JOIN ( SELECT l.staff_id,
            sum(l.advance_recovered) AS recovered
           FROM (public.payroll_lines l
             JOIN public.payroll_runs p ON ((p.id = l.run_id)))
          WHERE (p.status = ANY (ARRAY['approved'::text, 'paid'::text]))
          GROUP BY l.staff_id) r ON ((r.staff_id = s.id)))
  WHERE ((COALESCE(a.given, (0)::numeric) - COALESCE(r.recovered, (0)::numeric)) <> (0)::numeric);


--
-- Name: pos_fetches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pos_fetches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    business_date date NOT NULL,
    fetched_at timestamp with time zone DEFAULT now() NOT NULL,
    order_count integer,
    note text
);

ALTER TABLE ONLY public.pos_fetches FORCE ROW LEVEL SECURITY;


--
-- Name: latest_fetches; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.latest_fetches WITH (security_invoker='on') AS
 SELECT DISTINCT ON (restaurant_id, business_date) id,
    restaurant_id,
    business_date,
    fetched_at
   FROM public.pos_fetches
  ORDER BY restaurant_id, business_date, fetched_at DESC;


--
-- Name: partners; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.partners (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    agreed_commission_pct numeric,
    status text DEFAULT 'active'::text NOT NULL,
    CONSTRAINT partners_kind_check CHECK ((kind = ANY (ARRAY['Delivery'::text, 'Booking'::text]))),
    CONSTRAINT partners_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY public.partners FORCE ROW LEVEL SECURITY;


--
-- Name: pos_orders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pos_orders (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    fetch_id uuid NOT NULL,
    restaurant_id uuid NOT NULL,
    business_date date NOT NULL,
    pos_order_id text NOT NULL,
    channel text,
    order_type text,
    payment_mode text,
    covers integer,
    status_raw text NOT NULL,
    status_class text NOT NULL,
    subtotal numeric,
    discount numeric,
    tax numeric,
    service_charge numeric,
    container numeric,
    round_off numeric,
    order_total numeric,
    order_time timestamp with time zone,
    CONSTRAINT pos_orders_status_class_check CHECK ((status_class = ANY (ARRAY['revenue'::text, 'cancelled'::text, 'complimentary'::text, 'unknown'::text])))
);

ALTER TABLE ONLY public.pos_orders FORCE ROW LEVEL SECURITY;


--
-- Name: sales_current; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_current WITH (security_invoker='on') AS
 SELECT o.id,
    o.fetch_id,
    o.restaurant_id,
    o.business_date,
    o.pos_order_id,
    o.channel,
    o.order_type,
    o.payment_mode,
    o.covers,
    o.status_raw,
    o.status_class,
    o.subtotal,
    o.discount,
    o.tax,
    o.service_charge,
    o.container,
    o.round_off,
    o.order_total,
    o.order_time
   FROM (public.pos_orders o
     JOIN public.latest_fetches lf ON ((lf.id = o.fetch_id)));


--
-- Name: aggregator_receivable; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.aggregator_receivable WITH (security_invoker='on') AS
 SELECT pt.restaurant_id,
    pt.name AS partner,
    pt.agreed_commission_pct,
    COALESCE(s.gross, (0)::numeric) AS gross_billed,
    COALESCE(st.received, (0)::numeric) AS received,
    (COALESCE(s.gross, (0)::numeric) - COALESCE(st.received, (0)::numeric)) AS outstanding,
    st.last_settled
   FROM ((public.partners pt
     LEFT JOIN ( SELECT sales_current.restaurant_id,
            sales_current.channel,
            sum(sales_current.order_total) AS gross
           FROM public.sales_current
          WHERE (sales_current.status_class = 'revenue'::text)
          GROUP BY sales_current.restaurant_id, sales_current.channel) s ON (((s.restaurant_id = pt.restaurant_id) AND (s.channel ~~* pt.name))))
     LEFT JOIN ( SELECT partner_settlements.restaurant_id,
            partner_settlements.partner,
            sum(partner_settlements.amount_received) AS received,
            max(partner_settlements.received_date) AS last_settled
           FROM public.partner_settlements
          GROUP BY partner_settlements.restaurant_id, partner_settlements.partner) st ON (((st.restaurant_id = pt.restaurant_id) AND (st.partner = pt.name))))
  WHERE (pt.status = 'active'::text);


--
-- Name: app_users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_users (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    username text NOT NULL,
    display_name text NOT NULL,
    role text NOT NULL,
    staff_id uuid,
    password_hash text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT app_users_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'manager'::text, 'chef'::text, 'store'::text, 'cashier'::text, 'accountant'::text]))),
    CONSTRAINT app_users_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY public.app_users FORCE ROW LEVEL SECURITY;


--
-- Name: approval_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.approval_events (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    request_id uuid NOT NULL,
    action text NOT NULL,
    note text,
    mode text,
    account_id uuid,
    acted_by text NOT NULL,
    acted_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint NOT NULL,
    CONSTRAINT approval_events_action_check CHECK ((action = ANY (ARRAY['raised'::text, 'approved'::text, 'routed'::text, 'forwarded'::text, 'returned'::text, 'challenged'::text, 'refused'::text, 'paid'::text, 'cancelled'::text, 'reopened'::text, 'acknowledged'::text])))
);

ALTER TABLE ONLY public.approval_events FORCE ROW LEVEL SECURITY;


--
-- Name: approval_events_seq_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.approval_events_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: approval_events_seq_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.approval_events_seq_seq OWNED BY public.approval_events.seq;


--
-- Name: approval_requests; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.approval_requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    kind text NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    target_entity_id uuid,
    reason text NOT NULL,
    snapshot jsonb,
    status text DEFAULT 'pending'::text NOT NULL,
    requested_by text,
    requested_at timestamp with time zone DEFAULT now() NOT NULL,
    decided_by text,
    decided_at timestamp with time zone,
    decision_note text,
    applied_at timestamp with time zone,
    applied_result jsonb,
    amount numeric,
    suggested_mode text,
    routed_mode text,
    routed_account_id uuid,
    assigned_to text,
    bills_from date,
    bills_to date,
    CONSTRAINT approval_requests_amount_check CHECK (((amount IS NULL) OR (amount > (0)::numeric))),
    CONSTRAINT approval_requests_assigned_to_check CHECK (((assigned_to IS NULL) OR (assigned_to = ANY (ARRAY['owner'::text, 'manager'::text, 'chef'::text, 'store'::text, 'cashier'::text, 'accountant'::text])))),
    CONSTRAINT approval_requests_bill_range_ordered CHECK (((bills_from IS NULL) OR (bills_to IS NULL) OR (bills_from <= bills_to))),
    CONSTRAINT approval_requests_entity_type_check CHECK ((entity_type = ANY (ARRAY['item'::text, 'vendor'::text, 'recipe'::text, 'staff'::text, 'period'::text, 'account'::text, 'meter'::text, 'location'::text, 'list_value'::text]))),
    CONSTRAINT approval_requests_kind_check CHECK ((kind = ANY (ARRAY['discard'::text, 'merge'::text, 'reopen_period'::text, 'payment'::text, 'advance'::text, 'other'::text]))),
    CONSTRAINT approval_requests_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'approved'::text, 'returned'::text, 'challenged'::text, 'refused'::text, 'applied'::text, 'failed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY public.approval_requests FORCE ROW LEVEL SECURITY;


--
-- Name: attachments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.attachments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid,
    kind text DEFAULT 'photo'::text NOT NULL,
    storage_key text NOT NULL,
    filename text,
    mime_type text,
    byte_size bigint,
    caption text,
    uploaded_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT attachments_kind_check CHECK ((kind = ANY (ARRAY['photo'::text, 'document'::text, 'statement'::text, 'other'::text])))
);

ALTER TABLE ONLY public.attachments FORCE ROW LEVEL SECURITY;


--
-- Name: attendance_current; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.attendance_current WITH (security_invoker='on') AS
 SELECT DISTINCT ON (staff_id, att_date) restaurant_id,
    staff_id,
    att_date,
    status,
    note,
    entered_by,
    created_at,
    extra_hours,
    seq
   FROM public.attendance
  ORDER BY staff_id, att_date, created_at DESC, seq DESC;


--
-- Name: attendance_seq_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.attendance_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: attendance_seq_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.attendance_seq_seq OWNED BY public.attendance.seq;


--
-- Name: sections; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.sections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    sort_order integer DEFAULT 99 NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    dept_group text DEFAULT 'Kitchen'::text NOT NULL,
    codes_dishes boolean DEFAULT false NOT NULL,
    dept_kind text DEFAULT 'operational'::text NOT NULL,
    receives_stock boolean DEFAULT false NOT NULL,
    CONSTRAINT sections_dept_group_check CHECK ((dept_group = ANY (ARRAY['Management'::text, 'Support'::text, 'Kitchen'::text, 'Service'::text, 'Bar'::text]))),
    CONSTRAINT sections_dept_kind_check CHECK ((dept_kind = ANY (ARRAY['kitchen'::text, 'operational'::text]))),
    CONSTRAINT sections_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);

ALTER TABLE ONLY public.sections FORCE ROW LEVEL SECURITY;


--
-- Name: attendance_summary; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.attendance_summary WITH (security_invoker='on') AS
 SELECT a.restaurant_id,
    s.id AS staff_id,
    s.code,
    s.name,
    sec.code AS section_code,
    sec.name AS section_name,
    (date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date AS month,
    count(*) AS days_marked,
    count(*) FILTER (WHERE (a.status = 'present'::text)) AS present,
    count(*) FILTER (WHERE (a.status = 'half'::text)) AS half,
    count(*) FILTER (WHERE (a.status = 'off'::text)) AS off_days,
    count(*) FILTER (WHERE (a.status = 'leave'::text)) AS leave_days,
    count(*) FILTER (WHERE (a.status = 'absent'::text)) AS absent,
    round(((100.0 * (count(*) FILTER (WHERE (a.status = 'absent'::text)))::numeric) / (NULLIF(count(*), 0))::numeric), 1) AS absent_pct
   FROM ((public.attendance_current a
     JOIN public.staff s ON ((s.id = a.staff_id)))
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
  GROUP BY a.restaurant_id, s.id, s.code, s.name, sec.code, sec.name, ((date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date);


--
-- Name: awaiting_me; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.awaiting_me WITH (security_invoker='on') AS
 SELECT restaurant_id,
    assigned_to AS role,
    kind,
    status,
    count(*) AS n,
    min(requested_at) AS oldest,
    sum(amount) AS total_amount
   FROM public.approval_requests r
  WHERE (assigned_to IS NOT NULL)
  GROUP BY restaurant_id, assigned_to, kind, status;


--
-- Name: purchase_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    purchase_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    rate numeric NOT NULL,
    amount numeric GENERATED ALWAYS AS ((qty * rate)) STORED,
    gst_amount numeric DEFAULT 0 NOT NULL,
    transport_alloc numeric DEFAULT 0 NOT NULL,
    landed numeric GENERATED ALWAYS AS ((((qty * rate) + gst_amount) + transport_alloc)) STORED,
    restaurant_id uuid NOT NULL,
    expiry_date date
);

ALTER TABLE ONLY public.purchase_lines FORCE ROW LEVEL SECURITY;


--
-- Name: bills; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.bills WITH (security_invoker='on') AS
 SELECT p.id,
    p.restaurant_id,
    p.bill_date,
    p.bill_no,
    v.id AS vendor_id,
    v.code AS vendor_code,
    v.name AS vendor_name,
    p.goods_total,
    p.gst_total,
    p.transport,
    p.bill_total,
    ( SELECT count(*) AS count
           FROM public.purchase_lines pl
          WHERE (pl.purchase_id = p.id)) AS line_count,
    (p.reverses_id IS NOT NULL) AS is_reversal,
    (EXISTS ( SELECT 1
           FROM public.purchases r
          WHERE (r.reverses_id = p.id))) AS is_voided,
    p.entered_by,
    p.created_at
   FROM (public.purchases p
     JOIN public.vendors v ON ((v.id = p.vendor_id)));


--
-- Name: bills_outstanding; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.bills_outstanding WITH (security_invoker='on') AS
 WITH live AS (
         SELECT p.restaurant_id,
            p.id,
            p.vendor_id,
            p.bill_date,
            p.bill_no,
            p.bill_total,
            p.created_at
           FROM public.purchases p
          WHERE ((p.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.purchases x
                  WHERE (x.reverses_id = p.id)))))
        ), ordered AS (
         SELECT l.restaurant_id,
            l.id,
            l.vendor_id,
            l.bill_date,
            l.bill_no,
            l.bill_total,
            l.created_at,
            sum(l.bill_total) OVER (PARTITION BY l.vendor_id ORDER BY l.bill_date, l.created_at, l.id) AS cum_billed
           FROM live l
        ), paid AS (
         SELECT payments.vendor_id,
            sum(payments.amount) AS total_paid
           FROM public.payments
          GROUP BY payments.vendor_id
        )
 SELECT o.restaurant_id,
    o.id AS purchase_id,
    o.vendor_id,
    v.code AS vendor_code,
    v.name AS vendor_name,
    v.payment_terms,
    o.bill_no,
    o.bill_date,
    o.bill_total,
        CASE
            WHEN (v.payment_terms ~~* 'immediate'::text) THEN 0
            WHEN (v.payment_terms ~ '\d+'::text) THEN ((regexp_match(v.payment_terms, '(\d+)'::text))[1])::integer
            ELSE NULL::integer
        END AS net_days,
        CASE
            WHEN (v.payment_terms ~~* 'immediate'::text) THEN o.bill_date
            WHEN (v.payment_terms ~ '\d+'::text) THEN (o.bill_date + ((regexp_match(v.payment_terms, '(\d+)'::text))[1])::integer)
            ELSE NULL::date
        END AS due_date,
    GREATEST((0)::numeric, LEAST(o.bill_total, (o.cum_billed - GREATEST((0)::numeric, (COALESCE(pd.total_paid, (0)::numeric) - COALESCE(v.opening_balance, (0)::numeric)))))) AS unpaid
   FROM ((ordered o
     JOIN public.vendors v ON ((v.id = o.vendor_id)))
     LEFT JOIN paid pd ON ((pd.vendor_id = o.vendor_id)));


--
-- Name: sales_by_day; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_by_day WITH (security_invoker='on') AS
 SELECT restaurant_id,
    business_date,
    count(*) FILTER (WHERE (status_class = ANY (ARRAY['revenue'::text, 'complimentary'::text]))) AS orders,
    sum(covers) FILTER (WHERE (status_class = ANY (ARRAY['revenue'::text, 'complimentary'::text]))) AS covers,
    sum(order_total) FILTER (WHERE (status_class = 'revenue'::text)) AS revenue,
    sum(order_total) FILTER (WHERE ((status_class = 'revenue'::text) AND (payment_mode ~~* '%cash%'::text))) AS cash_revenue,
    count(*) FILTER (WHERE (status_class = 'complimentary'::text)) AS comps,
    sum(order_total) FILTER (WHERE (status_class = 'complimentary'::text)) AS comp_value,
    count(*) FILTER (WHERE (status_class = 'cancelled'::text)) AS cancelled,
    count(*) FILTER (WHERE (status_class = 'unknown'::text)) AS unknown_status
   FROM public.sales_current
  GROUP BY restaurant_id, business_date;


--
-- Name: missing_closes; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.missing_closes WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.business_date
   FROM (public.sales_by_day s
     LEFT JOIN public.day_close_current d ON (((d.restaurant_id = s.restaurant_id) AND (d.close_date = s.business_date))))
  WHERE (d.id IS NULL);


--
-- Name: queries; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.queries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid,
    entity_date date,
    question text NOT NULL,
    assigned_role text NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    answer text,
    raised_by text,
    raised_at timestamp with time zone DEFAULT now() NOT NULL,
    answered_by text,
    answered_at timestamp with time zone,
    resolved_by text,
    resolved_at timestamp with time zone,
    CONSTRAINT queries_assigned_role_check CHECK ((assigned_role = ANY (ARRAY['store'::text, 'cashier'::text, 'chef'::text, 'manager'::text, 'owner'::text]))),
    CONSTRAINT queries_status_check CHECK ((status = ANY (ARRAY['open'::text, 'answered'::text, 'resolved'::text])))
);

ALTER TABLE ONLY public.queries FORCE ROW LEVEL SECURITY;


--
-- Name: open_queries; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.open_queries WITH (security_invoker='on') AS
 SELECT restaurant_id,
    assigned_role,
    status,
    entity_type,
    entity_id,
    entity_date,
    question,
    answer,
    raised_by,
    raised_at,
    answered_by,
    answered_at,
    id
   FROM public.queries q
  WHERE (status <> 'resolved'::text);


--
-- Name: restaurants; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.restaurants (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    legal_name text,
    address_line1 text,
    address_line2 text,
    city text,
    state text,
    pincode text,
    phone text,
    email text,
    gstin text,
    fssai_number text,
    logo_url text
);

ALTER TABLE ONLY public.restaurants FORCE ROW LEVEL SECURITY;


--
-- Name: books_completeness; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.books_completeness WITH (security_invoker='on') AS
 SELECT r.id AS restaurant_id,
    d.severity,
    d.what,
    d.n
   FROM (public.restaurants r
     CROSS JOIN LATERAL ( VALUES ('STOPS THE SUM'::text,'Days with sales but no cash close'::text,( SELECT count(*) AS count
                   FROM public.missing_closes m
                  WHERE (m.restaurant_id = r.id))), ('STOPS THE SUM'::text,'Money movements with no account named'::text,( SELECT count(*) AS count
                   FROM public.money_movements mm
                  WHERE ((mm.restaurant_id = r.id) AND (mm.account_id IS NULL)))), ('MAKES IT DOUBTFUL'::text,'Open queries awaiting an answer'::text,( SELECT count(*) AS count
                   FROM public.open_queries q
                  WHERE (q.restaurant_id = r.id))), ('MAKES IT DOUBTFUL'::text,'Purchases with no bill number'::text,( SELECT count(*) AS count
                   FROM public.purchases p
                  WHERE ((p.restaurant_id = r.id) AND (COALESCE(p.bill_no, ''::text) = ''::text)))), ('NOTED'::text,'Active vendors with no tax registration recorded'::text,( SELECT count(*) AS count
                   FROM public.vendors v
                  WHERE ((v.restaurant_id = r.id) AND (v.status = 'active'::text) AND (COALESCE(v.gstin, ''::text) = ''::text))))) d(severity, what, n))
  WHERE (d.n > 0);


--
-- Name: business_day_disagreements; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.business_day_disagreements WITH (security_invoker='on') AS
 SELECT restaurant_id,
    business_date AS pos_says,
    public.business_date(order_time) AS we_say,
    count(*) AS orders,
    min(order_time) AS earliest,
    max(order_time) AS latest
   FROM public.pos_orders o
  WHERE ((order_time IS NOT NULL) AND (business_date <> public.business_date(order_time)))
  GROUP BY restaurant_id, business_date, (public.business_date(order_time));


--
-- Name: cash_handovers; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.cash_handovers WITH (security_invoker='on') AS
 SELECT restaurant_id,
    close_date,
    handed_to AS person,
    handed_over AS amount
   FROM public.day_close_current
  WHERE ((handed_over > (0)::numeric) AND (handed_to IS NOT NULL));


--
-- Name: categories; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.categories (
    code text NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    sort_order integer NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    CONSTRAINT categories_kind_check CHECK ((kind = ANY (ARRAY['ingredient'::text, 'operational'::text]))),
    CONSTRAINT categories_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text])))
);


--
-- Name: catering_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.catering_events (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    event_date date NOT NULL,
    name text NOT NULL,
    customer text,
    contact text,
    covers integer,
    revenue_collected numeric DEFAULT 0 NOT NULL,
    payment_mode text,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.catering_events FORCE ROW LEVEL SECURITY;


--
-- Name: catering_expenses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.catering_expenses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    catering_id uuid NOT NULL,
    description text NOT NULL,
    amount numeric NOT NULL,
    paid_via text,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.catering_expenses FORCE ROW LEVEL SECURITY;


--
-- Name: issue_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.issue_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    issue_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((qty * unit_cost)) STORED,
    note text,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.issue_lines FORCE ROW LEVEL SECURITY;


--
-- Name: catering_summary; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.catering_summary WITH (security_invoker='on') AS
 SELECT c.restaurant_id,
    c.id AS catering_id,
    c.event_date,
    c.name,
    c.customer,
    c.covers,
    c.revenue_collected,
    COALESCE(iss.v, (0)::numeric) AS food_cost,
    COALESCE(ex.v, (0)::numeric) AS other_expenses,
    (COALESCE(iss.v, (0)::numeric) + COALESCE(ex.v, (0)::numeric)) AS total_cost,
    ((c.revenue_collected - COALESCE(iss.v, (0)::numeric)) - COALESCE(ex.v, (0)::numeric)) AS margin
   FROM ((public.catering_events c
     LEFT JOIN ( SELECT i.catering_id,
            sum(l.value) AS v
           FROM (public.issue_lines l
             JOIN public.issues i ON ((i.id = l.issue_id)))
          WHERE (i.catering_id IS NOT NULL)
          GROUP BY i.catering_id) iss ON ((iss.catering_id = c.id)))
     LEFT JOIN ( SELECT catering_expenses.catering_id,
            sum(catering_expenses.amount) AS v
           FROM public.catering_expenses
          GROUP BY catering_expenses.catering_id) ex ON ((ex.catering_id = c.id)))
  WHERE (c.reverses_id IS NULL);


--
-- Name: period_closes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.period_closes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    closed_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_by text,
    note text,
    reopened_at timestamp with time zone,
    reopened_by text,
    reopen_reason text
);

ALTER TABLE ONLY public.period_closes FORCE ROW LEVEL SECURITY;


--
-- Name: closed_periods; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.closed_periods WITH (security_invoker='on') AS
 SELECT restaurant_id,
    period_start,
    period_end,
    closed_at,
    closed_by
   FROM public.period_closes
  WHERE (reopened_at IS NULL);


--
-- Name: items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.items (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    category text NOT NULL,
    purchase_unit text NOT NULL,
    stock_unit text,
    conversion_factor numeric DEFAULT 1 NOT NULL,
    opening_rate numeric,
    gst_rate numeric,
    yield_pct numeric DEFAULT 100 NOT NULL,
    par_level numeric,
    brand text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    reorder_level numeric,
    default_vendor_id uuid,
    item_type text,
    notes text,
    storage_location_id uuid,
    tracks_expiry boolean DEFAULT false NOT NULL,
    merged_into uuid,
    CONSTRAINT items_conversion_factor_check CHECK ((conversion_factor > (0)::numeric)),
    CONSTRAINT items_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.items FORCE ROW LEVEL SECURITY;


--
-- Name: stock_count_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_count_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    count_id uuid NOT NULL,
    item_id uuid NOT NULL,
    counted_qty numeric NOT NULL,
    book_qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    variance_qty numeric GENERATED ALWAYS AS ((counted_qty - book_qty)) STORED,
    variance_value numeric GENERATED ALWAYS AS (((counted_qty - book_qty) * unit_cost)) STORED,
    restaurant_id uuid NOT NULL,
    counted_by text
);

ALTER TABLE ONLY public.stock_count_lines FORCE ROW LEVEL SECURITY;


--
-- Name: count_variances; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.count_variances WITH (security_invoker='on') AS
 SELECT c.restaurant_id,
    c.count_date,
    c.id AS count_id,
    i.code,
    i.name,
    i.purchase_unit,
    l.counted_qty,
    l.book_qty,
    l.unit_cost,
    l.variance_qty,
    l.variance_value
   FROM ((public.stock_count_lines l
     JOIN public.stock_counts c ON ((c.id = l.count_id)))
     JOIN public.items i ON ((i.id = l.item_id)));


--
-- Name: course_targets; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.course_targets (
    restaurant_id uuid NOT NULL,
    course text NOT NULL,
    target_pct numeric NOT NULL,
    sort_order integer DEFAULT 99 NOT NULL
);

ALTER TABLE ONLY public.course_targets FORCE ROW LEVEL SECURITY;


--
-- Name: daily_purchases; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.daily_purchases WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.bill_date,
    v.name AS vendor_name,
    v.code AS vendor_code,
    count(*) AS bills,
    sum(p.bill_total) AS spend
   FROM (public.purchases p
     JOIN public.vendors v ON ((v.id = p.vendor_id)))
  GROUP BY p.restaurant_id, p.bill_date, v.name, v.code;


--
-- Name: day_close_ladder; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.day_close_ladder WITH (security_invoker='on') AS
 SELECT d.restaurant_id,
    d.close_date,
    d.opening_cash,
    COALESCE(s.cash_revenue, (0)::numeric) AS pos_cash,
    COALESCE(oi.amt, (0)::numeric) AS other_income,
    d.extra_cash_in,
    COALESCE(v.amt, (0)::numeric) AS cashier_vouchers,
    d.handed_over,
    d.handed_to,
    ((((((d.opening_cash + COALESCE(s.cash_revenue, (0)::numeric)) + COALESCE(oi.amt, (0)::numeric)) + d.extra_cash_in) + COALESCE(ob.amt, (0)::numeric)) - COALESCE(v.amt, (0)::numeric)) - d.handed_over) AS expected_cash,
    d.cash_counted,
    (d.cash_counted - ((((((d.opening_cash + COALESCE(s.cash_revenue, (0)::numeric)) + COALESCE(oi.amt, (0)::numeric)) + d.extra_cash_in) + COALESCE(ob.amt, (0)::numeric)) - COALESCE(v.amt, (0)::numeric)) - d.handed_over)) AS difference,
    d.bank_settled,
    d.entered_by,
    d.created_at,
    COALESCE(ob.amt, (0)::numeric) AS off_book_cash
   FROM ((((public.day_close_current d
     LEFT JOIN public.sales_by_day s ON (((s.restaurant_id = d.restaurant_id) AND (s.business_date = d.close_date))))
     LEFT JOIN ( SELECT other_income.restaurant_id,
            other_income.income_date,
            sum(other_income.amount) AS amt
           FROM public.other_income
          GROUP BY other_income.restaurant_id, other_income.income_date) oi ON (((oi.restaurant_id = d.restaurant_id) AND (oi.income_date = d.close_date))))
     LEFT JOIN ( SELECT cash_vouchers.restaurant_id,
            cash_vouchers.voucher_date,
            sum(cash_vouchers.amount) AS amt
           FROM public.cash_vouchers
          WHERE (cash_vouchers.paid_by = 'cashier'::text)
          GROUP BY cash_vouchers.restaurant_id, cash_vouchers.voucher_date) v ON (((v.restaurant_id = d.restaurant_id) AND (v.voucher_date = d.close_date))))
     LEFT JOIN ( SELECT off_book_orders.restaurant_id,
            off_book_orders.order_date,
            sum(off_book_orders.amount) AS amt
           FROM public.off_book_orders
          WHERE (off_book_orders.payment_mode = 'Cash'::text)
          GROUP BY off_book_orders.restaurant_id, off_book_orders.order_date) ob ON (((ob.restaurant_id = d.restaurant_id) AND (ob.order_date = d.close_date))));


--
-- Name: day_closes_seq_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.day_closes_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: day_closes_seq_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.day_closes_seq_seq OWNED BY public.day_closes.seq;


--
-- Name: gst_service_by_day; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.gst_service_by_day WITH (security_invoker='on') AS
 SELECT restaurant_id,
    business_date,
    sum(subtotal) FILTER (WHERE (status_class = 'revenue'::text)) AS food_bev,
    sum(tax) FILTER (WHERE (status_class = 'revenue'::text)) AS gst_collected,
    sum(service_charge) FILTER (WHERE (status_class = 'revenue'::text)) AS service_charge,
    sum(container) FILTER (WHERE (status_class = 'revenue'::text)) AS container,
        CASE
            WHEN (sum(subtotal) FILTER (WHERE (status_class = 'revenue'::text)) > (0)::numeric) THEN round((((100)::numeric * sum(tax) FILTER (WHERE (status_class = 'revenue'::text))) / sum(subtotal) FILTER (WHERE (status_class = 'revenue'::text))), 2)
            ELSE NULL::numeric
        END AS effective_gst_pct
   FROM public.sales_current
  GROUP BY restaurant_id, business_date;


--
-- Name: kitchen_closing_current; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.kitchen_closing_current WITH (security_invoker='on') AS
 SELECT DISTINCT ON (restaurant_id, section_id, close_date) id,
    restaurant_id,
    section_id,
    close_date,
    closing_value,
    note,
    entered_by,
    created_at,
    seq
   FROM public.kitchen_closings
  ORDER BY restaurant_id, section_id, close_date, created_at DESC, seq DESC;


--
-- Name: labour_cost_daily; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.labour_cost_daily WITH (security_invoker='on') AS
 SELECT a.restaurant_id,
    a.att_date,
    COALESCE(s.code, '—'::text) AS section_code,
    COALESCE(s.name, 'Unassigned'::text) AS section_name,
    sum(((COALESCE(st.base_salary, (0)::numeric) *
        CASE a.status
            WHEN 'present'::text THEN (1)::numeric
            WHEN 'half'::text THEN 0.5
            WHEN 'off'::text THEN (1)::numeric
            ELSE (0)::numeric
        END) / EXTRACT(day FROM (date_trunc('month'::text, (a.att_date)::timestamp with time zone) + '1 mon -1 days'::interval)))) AS labour_cost,
    count(*) FILTER (WHERE (a.status = ANY (ARRAY['present'::text, 'half'::text]))) AS worked_heads,
    count(*) FILTER (WHERE (a.status = 'absent'::text)) AS absent_heads,
    sum(COALESCE(a.extra_hours, (0)::numeric)) AS extra_hours
   FROM ((public.attendance_current a
     JOIN public.staff st ON ((st.id = a.staff_id)))
     LEFT JOIN public.sections s ON ((s.id = st.section_id)))
  WHERE (st.employment_type <> 'contract'::text)
  GROUP BY a.restaurant_id, a.att_date, COALESCE(s.code, '—'::text), COALESCE(s.name, 'Unassigned'::text);


--
-- Name: return_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.return_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    return_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((qty * unit_cost)) STORED,
    note text,
    restaurant_id uuid NOT NULL,
    reason text,
    CONSTRAINT return_lines_qty_check CHECK ((qty > (0)::numeric))
);

ALTER TABLE ONLY public.return_lines FORCE ROW LEVEL SECURITY;


--
-- Name: day_summary; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.day_summary WITH (security_invoker='on') AS
 WITH days AS (
         SELECT sales_by_day.restaurant_id,
            sales_by_day.business_date AS d
           FROM public.sales_by_day
        UNION
         SELECT purchases.restaurant_id,
            purchases.bill_date
           FROM public.purchases
        UNION
         SELECT issues.restaurant_id,
            issues.issue_date
           FROM public.issues
        UNION
         SELECT day_close_current.restaurant_id,
            day_close_current.close_date
           FROM public.day_close_current
        UNION
         SELECT attendance_current.restaurant_id,
            attendance_current.att_date
           FROM public.attendance_current
        )
 SELECT y.restaurant_id,
    y.d AS business_date,
    s.revenue,
    s.orders,
    s.covers,
    s.cash_revenue,
    s.comps,
    s.comp_value,
    s.cancelled,
    s.unknown_status,
    (s.revenue / (NULLIF(s.covers, 0))::numeric) AS per_cover,
    COALESCE(ob.v, (0)::numeric) AS off_book,
    COALESCE(oi.v, (0)::numeric) AS other_income,
    COALESCE(p.v, (0)::numeric) AS purchases,
    COALESCE(p.n, (0)::bigint) AS bills,
    COALESCE(iss.v, (0)::numeric) AS issued,
    COALESCE(ret.v, (0)::numeric) AS returned,
    (COALESCE(iss.v, (0)::numeric) - COALESCE(ret.v, (0)::numeric)) AS issued_net,
    COALESCE(sw.v, (0)::numeric) AS store_wastage,
    COALESCE(kw.v, (0)::numeric) AS kitchen_wastage,
    COALESCE(lab.v, (0)::numeric) AS labour,
    COALESCE(nr.v, (0)::numeric) AS giveaway_cost,
    g.gst_collected,
    g.service_charge,
    g.effective_gst_pct,
    d.expected_cash,
    d.cash_counted,
    d.difference,
    (d.close_date IS NOT NULL) AS day_closed,
    COALESCE(cl.sections_closed, (0)::bigint) AS sections_closed
   FROM (((((((((((((days y
     LEFT JOIN public.sales_by_day s ON (((s.restaurant_id = y.restaurant_id) AND (s.business_date = y.d))))
     LEFT JOIN public.gst_service_by_day g ON (((g.restaurant_id = y.restaurant_id) AND (g.business_date = y.d))))
     LEFT JOIN public.day_close_ladder d ON (((d.restaurant_id = y.restaurant_id) AND (d.close_date = y.d))))
     LEFT JOIN ( SELECT off_book_orders.restaurant_id,
            off_book_orders.order_date AS dt,
            sum(off_book_orders.amount) AS v
           FROM public.off_book_orders
          GROUP BY off_book_orders.restaurant_id, off_book_orders.order_date) ob ON (((ob.restaurant_id = y.restaurant_id) AND (ob.dt = y.d))))
     LEFT JOIN ( SELECT other_income.restaurant_id,
            other_income.income_date AS dt,
            sum(other_income.amount) AS v
           FROM public.other_income
          GROUP BY other_income.restaurant_id, other_income.income_date) oi ON (((oi.restaurant_id = y.restaurant_id) AND (oi.dt = y.d))))
     LEFT JOIN ( SELECT purchases.restaurant_id,
            purchases.bill_date AS dt,
            sum(purchases.bill_total) AS v,
            count(*) AS n
           FROM public.purchases
          GROUP BY purchases.restaurant_id, purchases.bill_date) p ON (((p.restaurant_id = y.restaurant_id) AND (p.dt = y.d))))
     LEFT JOIN ( SELECT i.restaurant_id,
            i.issue_date AS dt,
            sum(l.value) AS v
           FROM (public.issue_lines l
             JOIN public.issues i ON ((i.id = l.issue_id)))
          WHERE (i.reverses_id IS NULL)
          GROUP BY i.restaurant_id, i.issue_date) iss ON (((iss.restaurant_id = y.restaurant_id) AND (iss.dt = y.d))))
     LEFT JOIN ( SELECT r.restaurant_id,
            r.return_date AS dt,
            sum(l.value) AS v
           FROM (public.return_lines l
             JOIN public.returns r ON ((r.id = l.return_id)))
          WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.returns x
                  WHERE (x.reverses_id = r.id)))))
          GROUP BY r.restaurant_id, r.return_date) ret ON (((ret.restaurant_id = y.restaurant_id) AND (ret.dt = y.d))))
     LEFT JOIN ( SELECT wastage.restaurant_id,
            wastage.waste_date AS dt,
            sum(wastage.value) AS v
           FROM public.wastage
          GROUP BY wastage.restaurant_id, wastage.waste_date) sw ON (((sw.restaurant_id = y.restaurant_id) AND (sw.dt = y.d))))
     LEFT JOIN ( SELECT kitchen_wastage.restaurant_id,
            kitchen_wastage.waste_date AS dt,
            sum(kitchen_wastage.value) AS v
           FROM public.kitchen_wastage
          WHERE (kitchen_wastage.reverses_id IS NULL)
          GROUP BY kitchen_wastage.restaurant_id, kitchen_wastage.waste_date) kw ON (((kw.restaurant_id = y.restaurant_id) AND (kw.dt = y.d))))
     LEFT JOIN ( SELECT labour_cost_daily.restaurant_id,
            labour_cost_daily.att_date AS dt,
            sum(labour_cost_daily.labour_cost) AS v
           FROM public.labour_cost_daily
          GROUP BY labour_cost_daily.restaurant_id, labour_cost_daily.att_date) lab ON (((lab.restaurant_id = y.restaurant_id) AND (lab.dt = y.d))))
     LEFT JOIN ( SELECT non_revenue.restaurant_id,
            non_revenue.nr_date AS dt,
            sum(non_revenue.cost_value) AS v
           FROM public.non_revenue
          WHERE (non_revenue.reverses_id IS NULL)
          GROUP BY non_revenue.restaurant_id, non_revenue.nr_date) nr ON (((nr.restaurant_id = y.restaurant_id) AND (nr.dt = y.d))))
     LEFT JOIN ( SELECT kitchen_closing_current.restaurant_id,
            kitchen_closing_current.close_date AS dt,
            count(*) AS sections_closed
           FROM public.kitchen_closing_current
          GROUP BY kitchen_closing_current.restaurant_id, kitchen_closing_current.close_date) cl ON (((cl.restaurant_id = y.restaurant_id) AND (cl.dt = y.d))));


--
-- Name: dish_cost_snapshots; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.dish_cost_snapshots (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    snap_date date NOT NULL,
    recipe_id uuid,
    code text,
    name text,
    section_code text,
    dish_cost numeric,
    selling_price numeric,
    food_cost_pct numeric,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    kind text,
    unit_cost numeric,
    basis_qty numeric,
    basis_unit text,
    CONSTRAINT dish_cost_snapshots_kind_check CHECK ((kind = ANY (ARRAY['dish'::text, 'sub'::text])))
);

ALTER TABLE ONLY public.dish_cost_snapshots FORCE ROW LEVEL SECURITY;


--
-- Name: COLUMN dish_cost_snapshots.unit_cost; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.dish_cost_snapshots.unit_cost IS 'cost_per_portion for a dish, cost_per_output_unit for a sub';


--
-- Name: COLUMN dish_cost_snapshots.basis_qty; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.dish_cost_snapshots.basis_qty IS 'portions for a dish, output_qty for a sub — what divided dish_cost';


--
-- Name: COLUMN dish_cost_snapshots.basis_unit; Type: COMMENT; Schema: public; Owner: -
--

COMMENT ON COLUMN public.dish_cost_snapshots.basis_unit IS '"portion" for a dish, the recipe output unit for a sub';


--
-- Name: item_costs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.item_costs WITH (security_invoker='on') AS
 SELECT i.restaurant_id,
    i.id AS item_id,
    i.code,
    i.name,
    i.category,
    agg.total_qty,
    agg.total_landed,
        CASE
            WHEN (COALESCE(agg.total_qty, (0)::numeric) <> (0)::numeric) THEN (agg.total_landed / agg.total_qty)
            ELSE NULL::numeric
        END AS wtd_avg_cost,
    COALESCE(
        CASE
            WHEN (COALESCE(agg.total_qty, (0)::numeric) <> (0)::numeric) THEN (agg.total_landed / agg.total_qty)
            ELSE NULL::numeric
        END, i.opening_rate) AS issue_cost,
    i.yield_pct,
    ((COALESCE(
        CASE
            WHEN (COALESCE(agg.total_qty, (0)::numeric) <> (0)::numeric) THEN (agg.total_landed / agg.total_qty)
            ELSE NULL::numeric
        END, i.opening_rate) / NULLIF(i.yield_pct, (0)::numeric)) * (100)::numeric) AS usable_cost
   FROM (public.items i
     LEFT JOIN ( SELECT pl.item_id,
            sum(pl.qty) AS total_qty,
            sum(pl.landed) AS total_landed
           FROM public.purchase_lines pl
          GROUP BY pl.item_id) agg ON ((agg.item_id = i.id)));


--
-- Name: recipe_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipe_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    recipe_id uuid NOT NULL,
    component_item_id uuid,
    component_recipe_id uuid,
    qty numeric NOT NULL,
    note text,
    yield_pct numeric DEFAULT 100 NOT NULL,
    restaurant_id uuid NOT NULL,
    CONSTRAINT recipe_lines_check CHECK (((((component_item_id IS NOT NULL))::integer + ((component_recipe_id IS NOT NULL))::integer) = 1)),
    CONSTRAINT recipe_lines_check1 CHECK (((component_recipe_id IS NULL) OR (component_recipe_id <> recipe_id))),
    CONSTRAINT recipe_lines_qty_check CHECK ((qty > (0)::numeric)),
    CONSTRAINT recipe_lines_yield_pct_check CHECK ((yield_pct > (0)::numeric))
);

ALTER TABLE ONLY public.recipe_lines FORCE ROW LEVEL SECURITY;


--
-- Name: recipes; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.recipes (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    section_id uuid,
    output_qty numeric DEFAULT 1 NOT NULL,
    output_unit text DEFAULT 'portion'::text NOT NULL,
    selling_price numeric,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    pos_code text,
    course text,
    diet text,
    portions numeric,
    portion_size numeric,
    portion_unit text,
    overhead_pct numeric DEFAULT 0 NOT NULL,
    photo_url text,
    video_url text,
    merged_into uuid,
    CONSTRAINT recipes_check CHECK ((((kind = 'dish'::text) AND (section_id IS NOT NULL)) OR (kind = 'sub'::text))),
    CONSTRAINT recipes_check1 CHECK (((kind = 'dish'::text) OR (selling_price IS NULL))),
    CONSTRAINT recipes_diet_check CHECK ((diet = ANY (ARRAY['Veg'::text, 'Non-veg'::text, 'Egg'::text]))),
    CONSTRAINT recipes_kind_check CHECK ((kind = ANY (ARRAY['dish'::text, 'sub'::text]))),
    CONSTRAINT recipes_output_qty_check CHECK ((output_qty > (0)::numeric)),
    CONSTRAINT recipes_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.recipes FORCE ROW LEVEL SECURITY;


--
-- Name: recipe_costs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.recipe_costs WITH (security_invoker='on') AS
 WITH RECURSIVE expanded AS (
         SELECT rl.recipe_id AS root_id,
            rl.component_item_id,
            rl.component_recipe_id,
            rl.qty,
            rl.yield_pct,
            1 AS depth
           FROM public.recipe_lines rl
        UNION ALL
         SELECT e_1.root_id,
            rl.component_item_id,
            rl.component_recipe_id,
            ((e_1.qty * rl.qty) / sub.output_qty),
            rl.yield_pct,
            (e_1.depth + 1)
           FROM ((expanded e_1
             JOIN public.recipes sub ON ((sub.id = e_1.component_recipe_id)))
             JOIN public.recipe_lines rl ON ((rl.recipe_id = sub.id)))
          WHERE (e_1.depth < 12)
        )
 SELECT r.restaurant_id,
    r.id AS recipe_id,
    r.code,
    r.name,
    r.kind,
    r.output_qty,
    r.output_unit,
    COALESCE(sum((((e.qty * COALESCE(ic.issue_cost, (0)::numeric)) / NULLIF(e.yield_pct, (0)::numeric)) * (100)::numeric)), (0)::numeric) AS total_cost,
    (COALESCE(sum((((e.qty * COALESCE(ic.issue_cost, (0)::numeric)) / NULLIF(e.yield_pct, (0)::numeric)) * (100)::numeric)), (0)::numeric) / r.output_qty) AS cost_per_output_unit,
    count(*) FILTER (WHERE ((e.component_item_id IS NOT NULL) AND (ic.issue_cost IS NULL))) AS uncosted_lines
   FROM ((public.recipes r
     LEFT JOIN expanded e ON (((e.root_id = r.id) AND (e.component_item_id IS NOT NULL))))
     LEFT JOIN public.item_costs ic ON ((ic.item_id = e.component_item_id)))
  GROUP BY r.restaurant_id, r.id, r.code, r.name, r.kind, r.output_qty, r.output_unit;


--
-- Name: dish_costs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.dish_costs WITH (security_invoker='on') AS
 SELECT rc.restaurant_id,
    rc.recipe_id,
    rc.code,
    rc.name,
    s.code AS section_code,
    s.name AS section_name,
    r.pos_code,
    r.course,
    r.diet,
    rc.total_cost AS dish_cost,
    r.portions,
    r.portion_size,
    r.portion_unit,
    r.overhead_pct,
    (rc.total_cost / NULLIF(r.portions, (0)::numeric)) AS cost_per_portion,
    ((rc.total_cost / NULLIF(r.portions, (0)::numeric)) * ((1)::numeric + (r.overhead_pct / (100)::numeric))) AS loaded_per_portion,
    r.selling_price,
        CASE
            WHEN ((r.selling_price > (0)::numeric) AND (r.portions > (0)::numeric)) THEN round((((100)::numeric * (rc.total_cost / r.portions)) / r.selling_price), 1)
            ELSE NULL::numeric
        END AS food_cost_pct,
    (r.selling_price - ((rc.total_cost / NULLIF(r.portions, (0)::numeric)) * ((1)::numeric + (r.overhead_pct / (100)::numeric)))) AS margin_per_portion,
    COALESCE(ct.target_pct, dt.target_pct) AS target_pct,
        CASE
            WHEN (rc.total_cost = (0)::numeric) THEN 'CHECK'::text
            WHEN ((r.selling_price IS NULL) OR (r.portions IS NULL)) THEN 'CHECK'::text
            WHEN ((((100)::numeric * (rc.total_cost / r.portions)) / r.selling_price) > COALESCE(ct.target_pct, dt.target_pct)) THEN 'HIGH'::text
            ELSE 'OK'::text
        END AS flag,
    rc.uncosted_lines,
    r.status
   FROM ((((public.recipe_costs rc
     JOIN public.recipes r ON ((r.id = rc.recipe_id)))
     JOIN public.sections s ON ((s.id = r.section_id)))
     LEFT JOIN public.course_targets ct ON (((ct.restaurant_id = rc.restaurant_id) AND (ct.course = r.course))))
     LEFT JOIN public.course_targets dt ON (((dt.restaurant_id = rc.restaurant_id) AND (dt.course = 'DEFAULT'::text))))
  WHERE (rc.kind = 'dish'::text);


--
-- Name: doc_sequences; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.doc_sequences (
    restaurant_id uuid NOT NULL,
    doc_type text NOT NULL,
    fy_label text NOT NULL,
    last_number integer DEFAULT 0 NOT NULL
);

ALTER TABLE ONLY public.doc_sequences FORCE ROW LEVEL SECURITY;


--
-- Name: dues_outstanding; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.dues_outstanding WITH (security_invoker='on') AS
 SELECT restaurant_id,
    lower(TRIM(BOTH FROM party)) AS party_key,
    max(party) AS party,
    sum(amount) AS balance
   FROM public.due_payments
  GROUP BY restaurant_id, (lower(TRIM(BOTH FROM party)))
 HAVING (sum(amount) <> (0)::numeric);


--
-- Name: expense_category_kinds; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expense_category_kinds (
    restaurant_id uuid NOT NULL,
    category text NOT NULL,
    kind text NOT NULL,
    CONSTRAINT expense_category_kinds_kind_check CHECK ((kind = ANY (ARRAY['controllable'::text, 'occupancy'::text])))
);

ALTER TABLE ONLY public.expense_category_kinds FORCE ROW LEVEL SECURITY;


--
-- Name: expenses_by_category; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.expenses_by_category WITH (security_invoker='on') AS
 SELECT restaurant_id,
    category,
    (date_trunc('month'::text, (expense_date)::timestamp with time zone))::date AS month,
    sum(amount) AS amount
   FROM public.expenses
  GROUP BY restaurant_id, category, ((date_trunc('month'::text, (expense_date)::timestamp with time zone))::date);


--
-- Name: stock_adjustments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.stock_adjustments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    adj_date date NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((qty * unit_cost)) STORED,
    reason text NOT NULL,
    count_id uuid,
    note text,
    reverses_id uuid,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.stock_adjustments FORCE ROW LEVEL SECURITY;


--
-- Name: stock_on_hand; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.stock_on_hand WITH (security_invoker='on') AS
 SELECT i.restaurant_id,
    i.id AS item_id,
    i.code,
    i.name,
    i.category,
    i.purchase_unit,
    COALESCE(p.qty, (0)::numeric) AS purchased_qty,
    COALESCE(iss.qty, (0)::numeric) AS issued_qty,
    COALESCE(w.qty, (0)::numeric) AS wasted_qty,
    (((((COALESCE(p.qty, (0)::numeric) - COALESCE(iss.qty, (0)::numeric)) + COALESCE(ret.qty, (0)::numeric)) - COALESCE(w.qty, (0)::numeric)) + COALESCE(adj.qty, (0)::numeric)) - COALESCE(vr.qty, (0)::numeric)) AS on_hand_qty,
    ic.issue_cost,
    ((((((COALESCE(p.qty, (0)::numeric) - COALESCE(iss.qty, (0)::numeric)) + COALESCE(ret.qty, (0)::numeric)) - COALESCE(w.qty, (0)::numeric)) + COALESCE(adj.qty, (0)::numeric)) - COALESCE(vr.qty, (0)::numeric)) * COALESCE(ic.issue_cost, (0)::numeric)) AS on_hand_value,
    COALESCE(ret.qty, (0)::numeric) AS returned_qty,
    COALESCE(adj.qty, (0)::numeric) AS adjusted_qty,
    COALESCE(vr.qty, (0)::numeric) AS vendor_returned_qty
   FROM (((((((public.items i
     LEFT JOIN ( SELECT purchase_lines.item_id,
            sum(purchase_lines.qty) AS qty
           FROM public.purchase_lines
          GROUP BY purchase_lines.item_id) p ON ((p.item_id = i.id)))
     LEFT JOIN ( SELECT issue_lines.item_id,
            sum(issue_lines.qty) AS qty
           FROM public.issue_lines
          GROUP BY issue_lines.item_id) iss ON ((iss.item_id = i.id)))
     LEFT JOIN ( SELECT l.item_id,
            sum(l.qty) AS qty
           FROM (public.return_lines l
             JOIN public.returns r ON ((r.id = l.return_id)))
          WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.returns x
                  WHERE (x.reverses_id = r.id)))))
          GROUP BY l.item_id) ret ON ((ret.item_id = i.id)))
     LEFT JOIN ( SELECT wastage.item_id,
            sum(wastage.qty) AS qty
           FROM public.wastage
          GROUP BY wastage.item_id) w ON ((w.item_id = i.id)))
     LEFT JOIN ( SELECT stock_adjustments.item_id,
            sum(stock_adjustments.qty) AS qty
           FROM public.stock_adjustments
          GROUP BY stock_adjustments.item_id) adj ON ((adj.item_id = i.id)))
     LEFT JOIN ( SELECT l.item_id,
            sum(l.qty) AS qty
           FROM (public.vendor_return_lines l
             JOIN public.vendor_returns v ON ((v.id = l.vendor_return_id)))
          WHERE ((v.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.vendor_returns x
                  WHERE (x.reverses_id = v.id)))))
          GROUP BY l.item_id) vr ON ((vr.item_id = i.id)))
     LEFT JOIN public.item_costs ic ON ((ic.item_id = i.id)));


--
-- Name: expiring_stock; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.expiring_stock WITH (security_invoker='on') AS
 SELECT pl.restaurant_id,
    i.id AS item_id,
    i.code,
    i.name,
    i.category,
    i.purchase_unit,
    s.on_hand_qty,
    s.issue_cost,
    p.bill_date,
    pl.expiry_date,
    pl.qty AS qty_received,
    v.name AS vendor_name,
    p.bill_no
   FROM ((((public.purchase_lines pl
     JOIN public.purchases p ON ((p.id = pl.purchase_id)))
     JOIN public.items i ON ((i.id = pl.item_id)))
     JOIN public.vendors v ON ((v.id = p.vendor_id)))
     LEFT JOIN public.stock_on_hand s ON ((s.item_id = i.id)))
  WHERE ((pl.expiry_date IS NOT NULL) AND (p.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.purchases x
          WHERE (x.reverses_id = p.id)))) AND (COALESCE(s.on_hand_qty, (0)::numeric) > (0)::numeric));


--
-- Name: pos_item_map; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pos_item_map (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    pos_item_id text NOT NULL,
    item_name text,
    recipe_id uuid,
    section_id uuid,
    item_id uuid,
    CONSTRAINT pos_item_map_has_a_target CHECK (((recipe_id IS NOT NULL) OR (item_id IS NOT NULL) OR (section_id IS NOT NULL)))
);

ALTER TABLE ONLY public.pos_item_map FORCE ROW LEVEL SECURITY;


--
-- Name: pos_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.pos_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    order_id uuid NOT NULL,
    pos_item_id text,
    item_name text,
    qty numeric,
    amount numeric,
    tax numeric,
    discount numeric,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.pos_lines FORCE ROW LEVEL SECURITY;


--
-- Name: sales_by_section; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_by_section WITH (security_invoker='on') AS
 SELECT sc.restaurant_id,
    COALESCE(s.code, '—'::text) AS section_code,
    COALESCE(s.name, 'Unmapped'::text) AS section_name,
    (date_trunc('month'::text, (sc.business_date)::timestamp with time zone))::date AS month,
    sum(pl.amount) AS sales_value
   FROM ((((public.sales_current sc
     JOIN public.pos_lines pl ON ((pl.order_id = sc.id)))
     LEFT JOIN public.pos_item_map m ON (((m.restaurant_id = sc.restaurant_id) AND (m.pos_item_id = pl.pos_item_id))))
     LEFT JOIN public.recipes r ON ((r.id = m.recipe_id)))
     LEFT JOIN public.sections s ON ((s.id = COALESCE(r.section_id, m.section_id))))
  WHERE (sc.status_class = 'revenue'::text)
  GROUP BY sc.restaurant_id, COALESCE(s.code, '—'::text), COALESCE(s.name, 'Unmapped'::text), ((date_trunc('month'::text, (sc.business_date)::timestamp with time zone))::date);


--
-- Name: section_consumption; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.section_consumption WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.code AS section_code,
    s.name AS section_name,
    m.month,
    (COALESCE(iss.v, (0)::numeric) - COALESCE(ret.v, (0)::numeric)) AS consumed_value
   FROM (((public.sections s
     CROSS JOIN ( SELECT DISTINCT (date_trunc('month'::text, (issues.issue_date)::timestamp with time zone))::date AS month
           FROM public.issues
        UNION
         SELECT DISTINCT (date_trunc('month'::text, (returns.return_date)::timestamp with time zone))::date AS date_trunc
           FROM public.returns) m)
     LEFT JOIN ( SELECT i.section_id,
            (date_trunc('month'::text, (i.issue_date)::timestamp with time zone))::date AS mth,
            sum(l.value) AS v
           FROM (public.issue_lines l
             JOIN public.issues i ON ((i.id = l.issue_id)))
          GROUP BY i.section_id, ((date_trunc('month'::text, (i.issue_date)::timestamp with time zone))::date)) iss ON (((iss.section_id = s.id) AND (iss.mth = m.month))))
     LEFT JOIN ( SELECT r.section_id,
            (date_trunc('month'::text, (r.return_date)::timestamp with time zone))::date AS mth,
            sum(l.value) AS v
           FROM (public.return_lines l
             JOIN public.returns r ON ((r.id = l.return_id)))
          WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.returns x
                  WHERE (x.reverses_id = r.id)))))
          GROUP BY r.section_id, ((date_trunc('month'::text, (r.return_date)::timestamp with time zone))::date)) ret ON (((ret.section_id = s.id) AND (ret.mth = m.month))))
  WHERE ((COALESCE(iss.v, (0)::numeric) <> (0)::numeric) OR (COALESCE(ret.v, (0)::numeric) <> (0)::numeric));


--
-- Name: section_food_cost; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.section_food_cost WITH (security_invoker='on') AS
 SELECT m.restaurant_id,
    m.section_code,
    m.section_name,
    m.month,
    COALESCE(op.closing_value, (0)::numeric) AS opening_value,
    m.consumed_value AS issued_value,
    en.closing_value AS ending_value,
    COALESCE(kw.val, (0)::numeric) AS kitchen_wastage,
        CASE
            WHEN (en.closing_value IS NOT NULL) THEN ((COALESCE(op.closing_value, (0)::numeric) + m.consumed_value) - en.closing_value)
            ELSE NULL::numeric
        END AS consumed_total,
    s.sales_value,
        CASE
            WHEN ((en.closing_value IS NOT NULL) AND (s.sales_value > (0)::numeric)) THEN round((((100)::numeric * ((COALESCE(op.closing_value, (0)::numeric) + m.consumed_value) - en.closing_value)) / s.sales_value), 1)
            ELSE NULL::numeric
        END AS food_cost_pct
   FROM (((((public.section_consumption m
     JOIN public.sections sec ON (((sec.restaurant_id = m.restaurant_id) AND (sec.code = m.section_code))))
     LEFT JOIN LATERAL ( SELECT c.closing_value
           FROM public.kitchen_closing_current c
          WHERE ((c.section_id = sec.id) AND (c.close_date < m.month))
          ORDER BY c.close_date DESC
         LIMIT 1) op ON (true))
     LEFT JOIN LATERAL ( SELECT c.closing_value
           FROM public.kitchen_closing_current c
          WHERE ((c.section_id = sec.id) AND (c.close_date >= m.month) AND (c.close_date < (m.month + '1 mon'::interval)))
          ORDER BY c.close_date DESC
         LIMIT 1) en ON (true))
     LEFT JOIN ( SELECT kitchen_wastage.restaurant_id,
            kitchen_wastage.section_id,
            (date_trunc('month'::text, (kitchen_wastage.waste_date)::timestamp with time zone))::date AS mth,
            sum(kitchen_wastage.value) AS val
           FROM public.kitchen_wastage
          GROUP BY kitchen_wastage.restaurant_id, kitchen_wastage.section_id, ((date_trunc('month'::text, (kitchen_wastage.waste_date)::timestamp with time zone))::date)) kw ON (((kw.section_id = sec.id) AND (kw.mth = m.month))))
     LEFT JOIN public.sales_by_section s ON (((s.restaurant_id = m.restaurant_id) AND (s.section_code = m.section_code) AND (s.month = m.month))));


--
-- Name: theoretical_food_cost; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.theoretical_food_cost WITH (security_invoker='on') AS
 SELECT sc.restaurant_id,
    COALESCE(s.code, '—'::text) AS section_code,
    COALESCE(s.name, 'Unmapped'::text) AS section_name,
    (date_trunc('month'::text, (sc.business_date)::timestamp with time zone))::date AS month,
    sum(pl.amount) AS revenue,
    sum(pl.amount) FILTER (WHERE ((dc.recipe_id IS NOT NULL) OR (ic.item_id IS NOT NULL))) AS costable_revenue,
    sum((pl.qty * dc.cost_per_portion)) FILTER (WHERE (dc.recipe_id IS NOT NULL)) AS dish_cost,
    sum((pl.qty * ic.issue_cost)) FILTER (WHERE (ic.item_id IS NOT NULL)) AS item_cost,
    (COALESCE(sum((pl.qty * dc.cost_per_portion)) FILTER (WHERE (dc.recipe_id IS NOT NULL)), (0)::numeric) + COALESCE(sum((pl.qty * ic.issue_cost)) FILTER (WHERE (ic.item_id IS NOT NULL)), (0)::numeric)) AS theoretical_cost
   FROM ((((((public.sales_current sc
     JOIN public.pos_lines pl ON ((pl.order_id = sc.id)))
     LEFT JOIN public.pos_item_map m ON (((m.restaurant_id = sc.restaurant_id) AND (m.pos_item_id = pl.pos_item_id))))
     LEFT JOIN public.dish_costs dc ON (((dc.recipe_id = m.recipe_id) AND (dc.cost_per_portion IS NOT NULL))))
     LEFT JOIN public.item_costs ic ON (((ic.item_id = m.item_id) AND (ic.issue_cost IS NOT NULL))))
     LEFT JOIN public.recipes r ON ((r.id = m.recipe_id)))
     LEFT JOIN public.sections s ON ((s.id = COALESCE(r.section_id, m.section_id))))
  WHERE (sc.status_class = 'revenue'::text)
  GROUP BY sc.restaurant_id, COALESCE(s.code, '—'::text), COALESCE(s.name, 'Unmapped'::text), ((date_trunc('month'::text, (sc.business_date)::timestamp with time zone))::date);


--
-- Name: food_cost_variance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.food_cost_variance WITH (security_invoker='on') AS
 SELECT t.restaurant_id,
    t.section_code,
    t.section_name,
    t.month,
    t.revenue,
    t.costable_revenue,
    round((((100)::numeric * t.costable_revenue) / NULLIF(t.revenue, (0)::numeric)), 1) AS coverage_pct,
    t.theoretical_cost,
    round((((100)::numeric * t.theoretical_cost) / NULLIF(t.revenue, (0)::numeric)), 1) AS theoretical_pct,
    f.consumed_total AS actual_cost,
    f.food_cost_pct AS actual_pct,
    (f.consumed_total - t.theoretical_cost) AS variance_value,
    round((((100)::numeric * (f.consumed_total - t.theoretical_cost)) / NULLIF(t.revenue, (0)::numeric)), 1) AS variance_pct,
    (f.ending_value IS NOT NULL) AS closing_filed,
    (f.consumed_total IS NULL) AS no_consumption,
    (COALESCE(t.costable_revenue, (0)::numeric) = (0)::numeric) AS nothing_costable
   FROM (public.theoretical_food_cost t
     LEFT JOIN public.section_food_cost f ON (((f.restaurant_id = t.restaurant_id) AND (f.section_code = t.section_code) AND (f.month = t.month))));


--
-- Name: headcount_by_section; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.headcount_by_section WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    COALESCE(sec.code, '—'::text) AS section_code,
    COALESCE(sec.name, 'Unassigned'::text) AS section_name,
    COALESCE(sec.dept_group, '—'::text) AS dept_group,
    s.employment_type,
    count(*) AS heads,
    count(*) FILTER (WHERE (s.base_salary IS NULL)) AS no_salary_set,
    sum(COALESCE(s.base_salary, (0)::numeric)) AS monthly_salary_bill
   FROM (public.staff s
     LEFT JOIN public.sections sec ON ((sec.id = s.section_id)))
  WHERE (s.status = 'active'::text)
  GROUP BY s.restaurant_id, COALESCE(sec.code, '—'::text), COALESCE(sec.name, 'Unassigned'::text), COALESCE(sec.dept_group, '—'::text), s.employment_type;


--
-- Name: indent_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.indent_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    indent_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty_requested numeric NOT NULL,
    restaurant_id uuid NOT NULL,
    CONSTRAINT indent_lines_qty_requested_check CHECK ((qty_requested > (0)::numeric))
);

ALTER TABLE ONLY public.indent_lines FORCE ROW LEVEL SECURITY;


--
-- Name: indent_fulfilment; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.indent_fulfilment WITH (security_invoker='on') AS
 SELECT i.id AS indent_id,
    i.restaurant_id,
    i.indent_date,
    i.session,
    s.code AS section_code,
    s.name AS section_name,
    i.status,
    it.code AS item_code,
    it.name AS item_name,
    it.purchase_unit,
    l.qty_requested,
        CASE
            WHEN (i.status = 'cancelled'::text) THEN NULL::numeric
            ELSE COALESCE(g.qty_given, (0)::numeric)
        END AS qty_given,
        CASE
            WHEN (i.status = 'cancelled'::text) THEN NULL::numeric
            ELSE (COALESCE(g.qty_given, (0)::numeric) - l.qty_requested)
        END AS gap
   FROM ((((public.indents i
     JOIN public.sections s ON ((s.id = i.section_id)))
     JOIN public.indent_lines l ON ((l.indent_id = i.id)))
     JOIN public.items it ON ((it.id = l.item_id)))
     LEFT JOIN ( SELECT iss.indent_id,
            il.item_id,
            sum(il.qty) AS qty_given
           FROM (public.issue_lines il
             JOIN public.issues iss ON ((iss.id = il.issue_id)))
          WHERE (iss.indent_id IS NOT NULL)
          GROUP BY iss.indent_id, il.item_id) g ON (((g.indent_id = i.id) AND (g.item_id = l.item_id))));


--
-- Name: issue_frequency; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.issue_frequency WITH (security_invoker='on') AS
 SELECT i.restaurant_id,
    i.issue_date,
    s.code AS section_code,
    s.name AS section_name,
    count(*) AS issue_count,
    string_agg(i.session, ', '::text ORDER BY i.created_at) AS sessions,
    count(*) FILTER (WHERE (i.session = 'Extra'::text)) AS extra_count
   FROM (public.issues i
     JOIN public.sections s ON ((s.id = i.section_id)))
  WHERE (i.reverses_id IS NULL)
  GROUP BY i.restaurant_id, i.issue_date, s.code, s.name;


--
-- Name: item_purchase_history; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.item_purchase_history WITH (security_invoker='on') AS
 SELECT pl.item_id,
    p.restaurant_id,
    p.bill_date,
    p.bill_no,
    v.name AS vendor_name,
    pl.qty,
    pl.rate,
    pl.amount,
    pl.landed,
    p.id AS purchase_id
   FROM ((public.purchase_lines pl
     JOIN public.purchases p ON ((p.id = pl.purchase_id)))
     JOIN public.vendors v ON ((v.id = p.vendor_id)));


--
-- Name: item_rates; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.item_rates WITH (security_invoker='on') AS
 SELECT i.restaurant_id,
    i.id AS item_id,
    i.code,
    i.name,
    lr.rate AS last_rate,
    lr.bill_date AS last_rate_date,
    COALESCE(lr.rate, i.opening_rate) AS prefill_rate
   FROM (public.items i
     LEFT JOIN LATERAL ( SELECT pl.rate,
            p.bill_date
           FROM (public.purchase_lines pl
             JOIN public.purchases p ON ((p.id = pl.purchase_id)))
          WHERE ((pl.item_id = i.id) AND (p.reverses_id IS NULL))
          ORDER BY p.bill_date DESC, p.created_at DESC
         LIMIT 1) lr ON (true));


--
-- Name: kitchen_closing_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.kitchen_closing_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    closing_id uuid NOT NULL,
    component_item_id uuid,
    component_recipe_id uuid,
    qty numeric NOT NULL,
    unit_cost numeric DEFAULT 0 NOT NULL,
    value numeric GENERATED ALWAYS AS ((qty * unit_cost)) STORED,
    restaurant_id uuid NOT NULL,
    CONSTRAINT kitchen_closing_lines_check CHECK (((((component_item_id IS NOT NULL))::integer + ((component_recipe_id IS NOT NULL))::integer) = 1)),
    CONSTRAINT kitchen_closing_lines_qty_check CHECK ((qty > (0)::numeric))
);

ALTER TABLE ONLY public.kitchen_closing_lines FORCE ROW LEVEL SECURITY;


--
-- Name: kitchen_closings_seq_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.kitchen_closings_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: kitchen_closings_seq_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.kitchen_closings_seq_seq OWNED BY public.kitchen_closings.seq;


--
-- Name: kitchen_stock_by_month; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.kitchen_stock_by_month WITH (security_invoker='on') AS
 SELECT restaurant_id,
    (date_trunc('month'::text, (close_date)::timestamp with time zone))::date AS month,
    sum(closing_value) AS closing_value
   FROM public.kitchen_closing_current
  GROUP BY restaurant_id, ((date_trunc('month'::text, (close_date)::timestamp with time zone))::date);


--
-- Name: labour_cost_by_section; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.labour_cost_by_section WITH (security_invoker='on') AS
 SELECT st.restaurant_id,
    COALESCE(s.code, '—'::text) AS section_code,
    COALESCE(s.name, 'Unassigned'::text) AS section_name,
    (date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date AS month,
    sum(((COALESCE(st.base_salary, (0)::numeric) *
        CASE a.status
            WHEN 'present'::text THEN (1)::numeric
            WHEN 'half'::text THEN 0.5
            WHEN 'off'::text THEN (1)::numeric
            ELSE (0)::numeric
        END) / EXTRACT(day FROM (date_trunc('month'::text, (a.att_date)::timestamp with time zone) + '1 mon -1 days'::interval)))) AS labour_cost,
    count(*) FILTER (WHERE (st.section_id IS NULL)) AS unassigned_marks,
    count(*) FILTER (WHERE ((st.base_salary IS NULL) AND (a.status = ANY (ARRAY['present'::text, 'half'::text, 'off'::text])))) AS unsalaried_marks
   FROM ((public.attendance_current a
     JOIN public.staff st ON ((st.id = a.staff_id)))
     LEFT JOIN public.sections s ON ((s.id = st.section_id)))
  WHERE (st.employment_type <> 'contract'::text)
  GROUP BY st.restaurant_id, COALESCE(s.code, '—'::text), COALESCE(s.name, 'Unassigned'::text), ((date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date);


--
-- Name: labour_hours_by_section; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.labour_hours_by_section WITH (security_invoker='on') AS
 SELECT st.restaurant_id,
    COALESCE(s.code, '—'::text) AS section_code,
    COALESCE(s.name, 'Unassigned'::text) AS section_name,
    (date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date AS month,
    sum(
        CASE a.status
            WHEN 'present'::text THEN (1)::numeric
            WHEN 'half'::text THEN 0.5
            ELSE (0)::numeric
        END) AS worked_days,
    sum(
        CASE a.status
            WHEN 'present'::text THEN (1)::numeric
            WHEN 'half'::text THEN 0.5
            WHEN 'off'::text THEN (1)::numeric
            ELSE (0)::numeric
        END) AS paid_days,
    sum(COALESCE(a.extra_hours, (0)::numeric)) AS extra_hours,
    ((sum(
        CASE a.status
            WHEN 'present'::text THEN (1)::numeric
            WHEN 'half'::text THEN 0.5
            ELSE (0)::numeric
        END) * public.standard_hours_per_day()) + sum(COALESCE(a.extra_hours, (0)::numeric))) AS labour_hours
   FROM ((public.attendance_current a
     JOIN public.staff st ON ((st.id = a.staff_id)))
     LEFT JOIN public.sections s ON ((s.id = st.section_id)))
  WHERE (st.employment_type <> 'contract'::text)
  GROUP BY st.restaurant_id, COALESCE(s.code, '—'::text), COALESCE(s.name, 'Unassigned'::text), ((date_trunc('month'::text, (a.att_date)::timestamp with time zone))::date);


--
-- Name: labour_summary; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.labour_summary WITH (security_invoker='on') AS
 SELECT m.restaurant_id,
    m.month,
    COALESCE(w.wages, (0)::numeric) AS wages,
    COALESCE(c.contract, (0)::numeric) AS contract,
    COALESCE(k.casual, (0)::numeric) AS casual,
    ((COALESCE(w.wages, (0)::numeric) + COALESCE(c.contract, (0)::numeric)) + COALESCE(k.casual, (0)::numeric)) AS total_labour,
    s.revenue,
        CASE
            WHEN (s.revenue > (0)::numeric) THEN round((((100)::numeric * ((COALESCE(w.wages, (0)::numeric) + COALESCE(c.contract, (0)::numeric)) + COALESCE(k.casual, (0)::numeric))) / s.revenue), 1)
            ELSE NULL::numeric
        END AS labour_pct_of_sales,
    COALESCE(h.heads, (0)::bigint) AS active_heads,
        CASE
            WHEN (COALESCE(h.heads, (0)::bigint) > 0) THEN round((((COALESCE(w.wages, (0)::numeric) + COALESCE(c.contract, (0)::numeric)) + COALESCE(k.casual, (0)::numeric)) / (h.heads)::numeric))
            ELSE NULL::numeric
        END AS cost_per_head
   FROM (((((( SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month
           FROM public.labour_cost_by_section
        UNION
         SELECT contract_bills.restaurant_id,
            (date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date AS date_trunc
           FROM public.contract_bills
        UNION
         SELECT casual_labour.restaurant_id,
            (date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date AS date_trunc
           FROM public.casual_labour) m
     LEFT JOIN ( SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month,
            sum(labour_cost_by_section.labour_cost) AS wages
           FROM public.labour_cost_by_section
          GROUP BY labour_cost_by_section.restaurant_id, labour_cost_by_section.month) w ON (((w.restaurant_id = m.restaurant_id) AND (w.month = m.month))))
     LEFT JOIN ( SELECT contract_bills.restaurant_id,
            (date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date AS mth,
            sum(contract_bills.amount) AS contract
           FROM public.contract_bills
          GROUP BY contract_bills.restaurant_id, ((date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date)) c ON (((c.restaurant_id = m.restaurant_id) AND (c.mth = m.month))))
     LEFT JOIN ( SELECT casual_labour.restaurant_id,
            (date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date AS mth,
            sum(casual_labour.amount) AS casual
           FROM public.casual_labour
          GROUP BY casual_labour.restaurant_id, ((date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date)) k ON (((k.restaurant_id = m.restaurant_id) AND (k.mth = m.month))))
     LEFT JOIN ( SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS mth,
            sum(sales_by_day.revenue) AS revenue
           FROM public.sales_by_day
          GROUP BY sales_by_day.restaurant_id, ((date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date)) s ON (((s.restaurant_id = m.restaurant_id) AND (s.mth = m.month))))
     LEFT JOIN ( SELECT staff.restaurant_id,
            count(*) AS heads
           FROM public.staff
          WHERE ((staff.status = 'active'::text) AND (staff.employment_type <> 'contract'::text))
          GROUP BY staff.restaurant_id) h ON ((h.restaurant_id = m.restaurant_id)));


--
-- Name: list_options; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.list_options (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    list_key text NOT NULL,
    value text NOT NULL,
    sort_order integer DEFAULT 99 NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    CONSTRAINT list_options_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.list_options FORCE ROW LEVEL SECURITY;


--
-- Name: list_suggestions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.list_suggestions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    list_key text NOT NULL,
    value text NOT NULL,
    suggested_by text,
    seen_count integer DEFAULT 1 NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT list_suggestions_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'accepted'::text, 'rejected'::text])))
);

ALTER TABLE ONLY public.list_suggestions FORCE ROW LEVEL SECURITY;


--
-- Name: mapping_coverage; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.mapping_coverage WITH (security_invoker='on') AS
 SELECT sc.restaurant_id,
    count(DISTINCT pl.pos_item_id) AS items_seen,
    count(DISTINCT pl.pos_item_id) FILTER (WHERE (m.id IS NOT NULL)) AS items_mapped,
    count(DISTINCT pl.pos_item_id) FILTER (WHERE ((m.recipe_id IS NOT NULL) OR (m.item_id IS NOT NULL))) AS items_costed,
    sum(pl.amount) AS revenue_seen,
    sum(pl.amount) FILTER (WHERE (m.id IS NOT NULL)) AS revenue_mapped,
    round(((100.0 * COALESCE(sum(pl.amount) FILTER (WHERE (m.id IS NOT NULL)), (0)::numeric)) / NULLIF(sum(pl.amount), (0)::numeric)), 1) AS pct_attributed
   FROM ((public.sales_current sc
     JOIN public.pos_lines pl ON ((pl.order_id = sc.id)))
     LEFT JOIN public.pos_item_map m ON (((m.restaurant_id = sc.restaurant_id) AND (m.pos_item_id = pl.pos_item_id))))
  WHERE (sc.status_class = 'revenue'::text)
  GROUP BY sc.restaurant_id;


--
-- Name: meter_readings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.meter_readings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    meter_id uuid NOT NULL,
    read_date date NOT NULL,
    reading numeric NOT NULL,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    seq bigint NOT NULL,
    CONSTRAINT meter_readings_reading_check CHECK ((reading >= (0)::numeric))
);

ALTER TABLE ONLY public.meter_readings FORCE ROW LEVEL SECURITY;


--
-- Name: meter_reading_current; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.meter_reading_current WITH (security_invoker='on') AS
 SELECT DISTINCT ON (meter_id, read_date) id,
    restaurant_id,
    meter_id,
    read_date,
    reading,
    note,
    entered_by,
    created_at,
    seq
   FROM public.meter_readings
  ORDER BY meter_id, read_date, created_at DESC, seq DESC;


--
-- Name: meters; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.meters (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    kind text NOT NULL,
    unit text NOT NULL,
    assumed_rate numeric,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT meters_kind_check CHECK ((kind = ANY (ARRAY['electricity'::text, 'gas'::text, 'water'::text, 'other'::text]))),
    CONSTRAINT meters_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.meters FORCE ROW LEVEL SECURITY;


--
-- Name: meter_consumption; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.meter_consumption WITH (security_invoker='on') AS
 SELECT r.restaurant_id,
    m.id AS meter_id,
    m.name,
    m.kind,
    m.unit,
    m.assumed_rate,
    r.read_date,
    r.reading,
    lag(r.reading) OVER w AS previous_reading,
    lag(r.read_date) OVER w AS previous_date,
    (r.reading - lag(r.reading) OVER w) AS units,
    (r.read_date - lag(r.read_date) OVER w) AS days_spanned,
    ((r.reading - lag(r.reading) OVER w) * m.assumed_rate) AS estimated_cost
   FROM (public.meter_reading_current r
     JOIN public.meters m ON ((m.id = r.meter_id)))
  WINDOW w AS (PARTITION BY r.meter_id ORDER BY r.read_date);


--
-- Name: meter_readings_seq_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.meter_readings_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: meter_readings_seq_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.meter_readings_seq_seq OWNED BY public.meter_readings.seq;


--
-- Name: off_book_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.off_book_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    off_book_id uuid NOT NULL,
    recipe_id uuid,
    description text,
    qty numeric NOT NULL,
    menu_price numeric,
    agreed_price numeric NOT NULL,
    cost_value numeric DEFAULT 0 NOT NULL,
    at_menu numeric GENERATED ALWAYS AS ((qty * COALESCE(menu_price, (0)::numeric))) STORED,
    agreed_value numeric GENERATED ALWAYS AS ((qty * agreed_price)) STORED,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.off_book_lines FORCE ROW LEVEL SECURITY;


--
-- Name: open_indents; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.open_indents WITH (security_invoker='on') AS
 SELECT i.id,
    i.restaurant_id,
    i.indent_date,
    s.code AS section_code,
    s.name AS section_name,
    i.note,
    i.created_at,
    ( SELECT count(*) AS count
           FROM public.indent_lines l
          WHERE (l.indent_id = i.id)) AS line_count,
    i.session
   FROM (public.indents i
     JOIN public.sections s ON ((s.id = i.section_id)))
  WHERE (i.status = 'open'::text);


--
-- Name: owners_owed; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.owners_owed WITH (security_invoker='on') AS
 SELECT restaurant_id,
    lower(TRIM(BOTH FROM COALESCE(owner_name, paid_to))) AS person_key,
    max(COALESCE(owner_name, paid_to)) AS person,
    sum(amount) FILTER (WHERE (paid_by = 'owner'::text)) AS paid_from_pocket,
    COALESCE(sum(amount) FILTER (WHERE ((paid_by = 'cashier'::text) AND (category = 'owner_reimbursement'::text))), (0)::numeric) AS reimbursed,
    (COALESCE(sum(amount) FILTER (WHERE (paid_by = 'owner'::text)), (0)::numeric) - COALESCE(sum(amount) FILTER (WHERE ((paid_by = 'cashier'::text) AND (category = 'owner_reimbursement'::text))), (0)::numeric)) AS balance
   FROM public.cash_vouchers
  WHERE ((paid_by = 'owner'::text) OR (category = 'owner_reimbursement'::text))
  GROUP BY restaurant_id, (lower(TRIM(BOTH FROM COALESCE(owner_name, paid_to))));


--
-- Name: purchases_by_month; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.purchases_by_month WITH (security_invoker='on') AS
 SELECT restaurant_id,
    (date_trunc('month'::text, (bill_date)::timestamp with time zone))::date AS month,
    sum(bill_total) AS purchases
   FROM public.purchases
  GROUP BY restaurant_id, ((date_trunc('month'::text, (bill_date)::timestamp with time zone))::date);


--
-- Name: store_stock_by_month; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.store_stock_by_month WITH (security_invoker='on') AS
 SELECT c.restaurant_id,
    (date_trunc('month'::text, (c.count_date)::timestamp with time zone))::date AS month,
    sum((l.counted_qty * l.unit_cost)) AS closing_value
   FROM (public.stock_counts c
     JOIN public.stock_count_lines l ON ((l.count_id = c.id)))
  WHERE (c.count_date = ( SELECT max(c2.count_date) AS max
           FROM public.stock_counts c2
          WHERE ((c2.restaurant_id = c.restaurant_id) AND (date_trunc('month'::text, (c2.count_date)::timestamp with time zone) = date_trunc('month'::text, (c.count_date)::timestamp with time zone)))))
  GROUP BY c.restaurant_id, ((date_trunc('month'::text, (c.count_date)::timestamp with time zone))::date);


--
-- Name: pnl_monthly; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.pnl_monthly WITH (security_invoker='on') AS
 WITH mth AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m
           FROM public.sales_by_day
        UNION
         SELECT purchases_by_month.restaurant_id,
            purchases_by_month.month
           FROM public.purchases_by_month
        UNION
         SELECT expenses.restaurant_id,
            (date_trunc('month'::text, (expenses.expense_date)::timestamp with time zone))::date AS date_trunc
           FROM public.expenses
        UNION
         SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month
           FROM public.labour_cost_by_section
        ), rev AS (
         SELECT sales_by_day.restaurant_id,
            (date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date AS m,
            sum(sales_by_day.revenue) AS v,
            sum(sales_by_day.orders) AS o,
            sum(sales_by_day.covers) AS cv
           FROM public.sales_by_day
          GROUP BY sales_by_day.restaurant_id, ((date_trunc('month'::text, (sales_by_day.business_date)::timestamp with time zone))::date)
        ), ob AS (
         SELECT off_book_orders.restaurant_id,
            (date_trunc('month'::text, (off_book_orders.order_date)::timestamp with time zone))::date AS m,
            sum(off_book_orders.amount) AS v
           FROM public.off_book_orders
          GROUP BY off_book_orders.restaurant_id, ((date_trunc('month'::text, (off_book_orders.order_date)::timestamp with time zone))::date)
        ), oi AS (
         SELECT other_income.restaurant_id,
            (date_trunc('month'::text, (other_income.income_date)::timestamp with time zone))::date AS m,
            sum(other_income.amount) AS v
           FROM public.other_income
          GROUP BY other_income.restaurant_id, ((date_trunc('month'::text, (other_income.income_date)::timestamp with time zone))::date)
        ), pur AS (
         SELECT x.restaurant_id,
            x.m,
            sum(x.v) AS v
           FROM ( SELECT purchases_by_month.restaurant_id,
                    purchases_by_month.month AS m,
                    purchases_by_month.purchases AS v
                   FROM public.purchases_by_month
                UNION ALL
                 SELECT cash_vouchers.restaurant_id,
                    (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                    cash_vouchers.amount AS v
                   FROM public.cash_vouchers
                  WHERE cash_vouchers.is_stock_purchase) x
          GROUP BY x.restaurant_id, x.m
        ), ss AS (
         SELECT store_stock_by_month.restaurant_id,
            store_stock_by_month.month AS m,
            store_stock_by_month.closing_value AS v
           FROM public.store_stock_by_month
        ), ks AS (
         SELECT kitchen_stock_by_month.restaurant_id,
            kitchen_stock_by_month.month AS m,
            kitchen_stock_by_month.closing_value AS v
           FROM public.kitchen_stock_by_month
        ), wag AS (
         SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.month AS m,
            sum(labour_cost_by_section.labour_cost) AS v
           FROM public.labour_cost_by_section
          GROUP BY labour_cost_by_section.restaurant_id, labour_cost_by_section.month
        ), con AS (
         SELECT contract_bills.restaurant_id,
            (date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date AS m,
            sum(contract_bills.amount) AS v
           FROM public.contract_bills
          GROUP BY contract_bills.restaurant_id, ((date_trunc('month'::text, (contract_bills.bill_date)::timestamp with time zone))::date)
        ), cas AS (
         SELECT x.restaurant_id,
            x.m,
            sum(x.v) AS v
           FROM ( SELECT casual_labour.restaurant_id,
                    (date_trunc('month'::text, (casual_labour.work_date)::timestamp with time zone))::date AS m,
                    casual_labour.amount AS v
                   FROM public.casual_labour
                UNION ALL
                 SELECT cash_vouchers.restaurant_id,
                    (date_trunc('month'::text, (cash_vouchers.voucher_date)::timestamp with time zone))::date AS m,
                    cash_vouchers.amount AS v
                   FROM public.cash_vouchers
                  WHERE cash_vouchers.is_casual_labour) x
          GROUP BY x.restaurant_id, x.m
        ), exc AS (
         SELECT e.restaurant_id,
            (date_trunc('month'::text, (e.expense_date)::timestamp with time zone))::date AS m,
            sum(e.amount) FILTER (WHERE (COALESCE(k.kind, 'controllable'::text) = 'controllable'::text)) AS ctrl,
            sum(e.amount) FILTER (WHERE (k.kind = 'occupancy'::text)) AS occ
           FROM (public.expenses e
             LEFT JOIN public.expense_category_kinds k ON (((k.restaurant_id = e.restaurant_id) AND (k.category = e.category))))
          GROUP BY e.restaurant_id, ((date_trunc('month'::text, (e.expense_date)::timestamp with time zone))::date)
        ), sf AS (
         SELECT section_food_cost.restaurant_id,
            section_food_cost.month AS m,
            sum(section_food_cost.consumed_total) AS v
           FROM public.section_food_cost
          WHERE (section_food_cost.section_code = 'SF'::text)
          GROUP BY section_food_cost.restaurant_id, section_food_cost.month
        )
 SELECT mth.restaurant_id,
    mth.m AS month,
    COALESCE(rev.v, (0)::numeric) AS food_beverage,
    COALESCE(ob.v, (0)::numeric) AS off_book,
    (COALESCE(rev.v, (0)::numeric) + COALESCE(ob.v, (0)::numeric)) AS net_sales,
    lag(COALESCE(ss.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m) AS opening_store,
    lag(COALESCE(ks.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m) AS opening_kitchen,
    COALESCE(pur.v, (0)::numeric) AS purchases,
    COALESCE(ss.v, (0)::numeric) AS closing_store,
    COALESCE(ks.v, (0)::numeric) AS closing_kitchen,
    ((((COALESCE(lag(COALESCE(ss.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m), (0)::numeric) + COALESCE(lag(COALESCE(ks.v, (0)::numeric)) OVER (PARTITION BY mth.restaurant_id ORDER BY mth.m), (0)::numeric)) + COALESCE(pur.v, (0)::numeric)) - COALESCE(ss.v, (0)::numeric)) - COALESCE(ks.v, (0)::numeric)) AS cogs,
    COALESCE(sf.v, (0)::numeric) AS staff_food,
    COALESCE(wag.v, (0)::numeric) AS wages,
    COALESCE(con.v, (0)::numeric) AS contract_vendors,
    COALESCE(cas.v, (0)::numeric) AS casual_labour,
    ((COALESCE(wag.v, (0)::numeric) + COALESCE(con.v, (0)::numeric)) + COALESCE(cas.v, (0)::numeric)) AS total_labour,
    COALESCE(exc.ctrl, (0)::numeric) AS controllable,
    COALESCE(exc.occ, (0)::numeric) AS occupancy,
    (COALESCE(exc.ctrl, (0)::numeric) + COALESCE(exc.occ, (0)::numeric)) AS total_expenses,
    COALESCE(oi.v, (0)::numeric) AS other_income,
    COALESCE(rev.o, (0)::numeric) AS orders,
    COALESCE(rev.cv, (0)::numeric) AS covers
   FROM (((((((((((mth
     LEFT JOIN rev ON (((rev.restaurant_id = mth.restaurant_id) AND (rev.m = mth.m))))
     LEFT JOIN ob ON (((ob.restaurant_id = mth.restaurant_id) AND (ob.m = mth.m))))
     LEFT JOIN oi ON (((oi.restaurant_id = mth.restaurant_id) AND (oi.m = mth.m))))
     LEFT JOIN pur ON (((pur.restaurant_id = mth.restaurant_id) AND (pur.m = mth.m))))
     LEFT JOIN ss ON (((ss.restaurant_id = mth.restaurant_id) AND (ss.m = mth.m))))
     LEFT JOIN ks ON (((ks.restaurant_id = mth.restaurant_id) AND (ks.m = mth.m))))
     LEFT JOIN wag ON (((wag.restaurant_id = mth.restaurant_id) AND (wag.m = mth.m))))
     LEFT JOIN con ON (((con.restaurant_id = mth.restaurant_id) AND (con.m = mth.m))))
     LEFT JOIN cas ON (((cas.restaurant_id = mth.restaurant_id) AND (cas.m = mth.m))))
     LEFT JOIN exc ON (((exc.restaurant_id = mth.restaurant_id) AND (exc.m = mth.m))))
     LEFT JOIN sf ON (((sf.restaurant_id = mth.restaurant_id) AND (sf.m = mth.m))));


--
-- Name: pnl_diagnostics; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.pnl_diagnostics WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.month,
    d.severity,
    d.what
   FROM (public.pnl_monthly p
     CROSS JOIN LATERAL ( VALUES ('STOPS THE SUM'::text,'No closing stock counted — cost of goods cannot be trusted'::text,((p.closing_store = (0)::numeric) AND (p.closing_kitchen = (0)::numeric))), ('STOPS THE SUM'::text,'No purchases recorded this month'::text,(p.purchases = (0)::numeric)), ('MAKES IT DOUBTFUL'::text,'No wages recorded — labour is understated'::text,(p.wages = (0)::numeric)), ('MAKES IT DOUBTFUL'::text,'No opening stock — first month, or a count was missed'::text,((COALESCE(p.opening_store, (0)::numeric) = (0)::numeric) AND (COALESCE(p.opening_kitchen, (0)::numeric) = (0)::numeric))), ('NOTED'::text,'Off-book revenue present — outside the POS'::text,(p.off_book <> (0)::numeric))) d(severity, what, fires))
  WHERE d.fires;


--
-- Name: purchase_order_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_order_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    purchase_order_id uuid NOT NULL,
    item_id uuid NOT NULL,
    qty numeric NOT NULL,
    rate numeric DEFAULT 0 NOT NULL,
    amount numeric GENERATED ALWAYS AS ((qty * rate)) STORED,
    note text,
    CONSTRAINT purchase_order_lines_qty_check CHECK ((qty > (0)::numeric))
);

ALTER TABLE ONLY public.purchase_order_lines FORCE ROW LEVEL SECURITY;


--
-- Name: purchase_orders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_orders (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    doc_no text,
    vendor_id uuid NOT NULL,
    po_date date NOT NULL,
    expected_date date,
    status text DEFAULT 'draft'::text NOT NULL,
    note text,
    sent_at timestamp with time zone,
    sent_by text,
    sent_via text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_orders_sent_via_check CHECK ((sent_via = ANY (ARRAY['whatsapp'::text, 'print'::text, 'email'::text, 'other'::text]))),
    CONSTRAINT purchase_orders_status_check CHECK ((status = ANY (ARRAY['draft'::text, 'sent'::text, 'received'::text, 'closed'::text, 'cancelled'::text])))
);

ALTER TABLE ONLY public.purchase_orders FORCE ROW LEVEL SECURITY;


--
-- Name: po_fulfilment; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.po_fulfilment WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.id AS po_id,
    p.doc_no,
    p.po_date,
    p.expected_date,
    p.status,
    v.code AS vendor_code,
    v.name AS vendor_name,
    it.code AS item_code,
    it.name AS item_name,
    it.purchase_unit,
    l.qty AS qty_ordered,
    l.rate,
    COALESCE(d.qty_delivered, (0)::numeric) AS qty_delivered,
    (COALESCE(d.qty_delivered, (0)::numeric) - l.qty) AS gap
   FROM ((((public.purchase_orders p
     JOIN public.purchase_order_lines l ON ((l.purchase_order_id = p.id)))
     JOIN public.vendors v ON ((v.id = p.vendor_id)))
     JOIN public.items it ON ((it.id = l.item_id)))
     LEFT JOIN ( SELECT pu.purchase_order_id,
            pl.item_id,
            sum(pl.qty) AS qty_delivered
           FROM (public.purchase_lines pl
             JOIN public.purchases pu ON ((pu.id = pl.purchase_id)))
          WHERE ((pu.purchase_order_id IS NOT NULL) AND (pu.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.purchases x
                  WHERE (x.reverses_id = pu.id)))))
          GROUP BY pu.purchase_order_id, pl.item_id) d ON (((d.purchase_order_id = p.id) AND (d.item_id = l.item_id))))
  WHERE (p.status <> 'cancelled'::text);


--
-- Name: price_movements; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.price_movements WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.vendor_id,
    v.name AS vendor_name,
    pl.item_id,
    i.code AS item_code,
    i.name AS item_name,
    i.purchase_unit,
    p.bill_date,
    p.bill_no,
    pl.qty,
    pl.rate,
    lag(pl.rate) OVER w AS previous_rate,
    lag(p.bill_date) OVER w AS previous_date,
    (pl.rate - lag(pl.rate) OVER w) AS change_value,
    round((((100)::numeric * (pl.rate - lag(pl.rate) OVER w)) / NULLIF(lag(pl.rate) OVER w, (0)::numeric)), 1) AS change_pct,
    (pl.qty * (pl.rate - lag(pl.rate) OVER w)) AS cost_of_change
   FROM (((public.purchase_lines pl
     JOIN public.purchases p ON ((p.id = pl.purchase_id)))
     JOIN public.vendors v ON ((v.id = p.vendor_id)))
     JOIN public.items i ON ((i.id = pl.item_id)))
  WHERE ((p.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.purchases x
          WHERE (x.reverses_id = p.id)))))
  WINDOW w AS (PARTITION BY p.vendor_id, pl.item_id ORDER BY p.bill_date, p.created_at);


--
-- Name: purchase_line_shorts; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.purchase_line_shorts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    purchase_line_id uuid NOT NULL,
    qty_short numeric NOT NULL,
    kind text NOT NULL,
    settlement text DEFAULT 'open'::text NOT NULL,
    credit_note_ref text,
    note text,
    entered_by text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT purchase_line_shorts_kind_check CHECK ((kind = ANY (ARRAY['short'::text, 'damaged'::text, 'rejected'::text]))),
    CONSTRAINT purchase_line_shorts_qty_short_check CHECK ((qty_short > (0)::numeric)),
    CONSTRAINT purchase_line_shorts_settlement_check CHECK ((settlement = ANY (ARRAY['open'::text, 'credit_note'::text, 'replaced'::text, 'absorbed'::text])))
);

ALTER TABLE ONLY public.purchase_line_shorts FORCE ROW LEVEL SECURITY;


--
-- Name: purchase_register; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.purchase_register WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.doc_no,
    p.bill_date,
    p.bill_no,
    v.code AS vendor_code,
    v.name AS vendor,
    v.gstin,
    p.goods_total AS taxable_value,
    p.gst_total,
    p.transport,
    p.bill_total,
    (p.reverses_id IS NOT NULL) AS is_reversal,
    p.entered_by,
    p.id AS purchase_id
   FROM (public.purchases p
     JOIN public.vendors v ON ((v.id = p.vendor_id)));


--
-- Name: purchases_by_category; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.purchases_by_category WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    i.category,
    (date_trunc('month'::text, (p.bill_date)::timestamp with time zone))::date AS month,
    sum(pl.landed) AS landed_value
   FROM ((public.purchase_lines pl
     JOIN public.purchases p ON ((p.id = pl.purchase_id)))
     JOIN public.items i ON ((i.id = pl.item_id)))
  GROUP BY p.restaurant_id, i.category, ((date_trunc('month'::text, (p.bill_date)::timestamp with time zone))::date);


--
-- Name: reconciliation_matches; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reconciliation_matches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    statement_line_id uuid NOT NULL,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    matched_by text,
    matched_at timestamp with time zone DEFAULT now() NOT NULL,
    note text
);

ALTER TABLE ONLY public.reconciliation_matches FORCE ROW LEVEL SECURITY;


--
-- Name: statement_lines; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.statement_lines (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    statement_id uuid NOT NULL,
    stmt_date date NOT NULL,
    description text,
    reference text,
    amount numeric NOT NULL,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.statement_lines FORCE ROW LEVEL SECURITY;


--
-- Name: statements; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.statements (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    account_id uuid NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    opening_balance numeric,
    closing_balance numeric,
    note text,
    imported_by text,
    imported_at timestamp with time zone DEFAULT now() NOT NULL
);

ALTER TABLE ONLY public.statements FORCE ROW LEVEL SECURITY;


--
-- Name: reconciliation_status; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.reconciliation_status WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.id AS statement_id,
    s.account_id,
    a.name AS account_name,
    s.period_start,
    s.period_end,
    s.opening_balance,
    s.closing_balance,
    COALESCE(l.n, (0)::bigint) AS statement_lines,
    COALESCE(l.total, (0)::numeric) AS statement_total,
    COALESCE(mt.n, (0)::bigint) AS matched_lines,
    (COALESCE(l.n, (0)::bigint) - COALESCE(mt.n, (0)::bigint)) AS unmatched_lines,
    ((s.opening_balance + COALESCE(l.total, (0)::numeric)) - s.closing_balance) AS statement_self_check
   FROM (((public.statements s
     JOIN public.money_accounts a ON ((a.id = s.account_id)))
     LEFT JOIN ( SELECT statement_lines.statement_id,
            count(*) AS n,
            sum(statement_lines.amount) AS total
           FROM public.statement_lines
          GROUP BY statement_lines.statement_id) l ON ((l.statement_id = s.id)))
     LEFT JOIN ( SELECT sl.statement_id,
            count(*) AS n
           FROM (public.reconciliation_matches m
             JOIN public.statement_lines sl ON ((sl.id = m.statement_line_id)))
          GROUP BY sl.statement_id) mt ON ((mt.statement_id = s.id)));


--
-- Name: reorder_due; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.reorder_due WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.item_id,
    s.code,
    s.name,
    s.category,
    s.purchase_unit,
    s.on_hand_qty,
    i.reorder_level,
    i.par_level,
    (COALESCE(i.par_level, i.reorder_level) - s.on_hand_qty) AS suggested_qty,
    v.name AS usual_vendor,
    v.id AS vendor_id,
    s.issue_cost
   FROM ((public.stock_on_hand s
     JOIN public.items i ON ((i.id = s.item_id)))
     LEFT JOIN public.vendors v ON ((v.id = i.default_vendor_id)))
  WHERE ((i.status = 'active'::text) AND (i.reorder_level IS NOT NULL) AND (s.on_hand_qty <= i.reorder_level));


--
-- Name: settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.settings (
    restaurant_id uuid NOT NULL,
    key text NOT NULL,
    value text
);

ALTER TABLE ONLY public.settings FORCE ROW LEVEL SECURITY;


--
-- Name: sales_by_hour; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_by_hour WITH (security_invoker='on') AS
 SELECT restaurant_id,
    business_date,
    (EXTRACT(hour FROM (order_time AT TIME ZONE COALESCE(( SELECT s.value
           FROM public.settings s
          WHERE ((s.key = 'timezone'::text) AND (s.restaurant_id = sc.restaurant_id))), 'UTC'::text))))::integer AS hour,
    count(*) AS orders,
    sum(covers) AS covers,
    sum(order_total) AS revenue,
    (sum(order_total) / (NULLIF(sum(covers), 0))::numeric) AS per_cover
   FROM public.sales_current sc
  WHERE ((status_class = 'revenue'::text) AND (order_time IS NOT NULL))
  GROUP BY restaurant_id, business_date, ((EXTRACT(hour FROM (order_time AT TIME ZONE COALESCE(( SELECT s.value
           FROM public.settings s
          WHERE ((s.key = 'timezone'::text) AND (s.restaurant_id = sc.restaurant_id))), 'UTC'::text))))::integer);


--
-- Name: sales_per_labour_hour; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_per_labour_hour WITH (security_invoker='on') AS
 SELECT h.restaurant_id,
    h.section_code,
    h.section_name,
    h.month,
    h.labour_hours,
    h.worked_days,
    h.extra_hours,
    sb.sales_value,
        CASE
            WHEN ((h.labour_hours > (0)::numeric) AND (sb.sales_value IS NOT NULL)) THEN round((sb.sales_value / h.labour_hours), 2)
            ELSE NULL::numeric
        END AS sales_per_hour
   FROM (public.labour_hours_by_section h
     LEFT JOIN public.sales_by_section sb ON (((sb.restaurant_id = h.restaurant_id) AND (sb.section_code = h.section_code) AND (sb.month = h.month))));


--
-- Name: sales_register; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.sales_register WITH (security_invoker='on') AS
 SELECT restaurant_id,
    business_date,
    channel,
    sum(subtotal) FILTER (WHERE (status_class = 'revenue'::text)) AS taxable_value,
    sum(tax) FILTER (WHERE (status_class = 'revenue'::text)) AS tax_collected,
    sum(service_charge) FILTER (WHERE (status_class = 'revenue'::text)) AS service_charge,
    sum(container) FILTER (WHERE (status_class = 'revenue'::text)) AS container,
    sum(round_off) FILTER (WHERE (status_class = 'revenue'::text)) AS round_off,
    sum(order_total) FILTER (WHERE (status_class = 'revenue'::text)) AS gross
   FROM public.sales_current
  GROUP BY restaurant_id, business_date, channel;


--
-- Name: section_consumption_daily; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.section_consumption_daily WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.code AS section_code,
    s.name AS section_name,
    d.move_date,
    d.session,
    sum(d.value) AS consumed_value,
    count(DISTINCT d.doc) AS movements
   FROM (public.sections s
     JOIN LATERAL ( SELECT i.issue_date AS move_date,
            i.session,
            l.value,
            i.id AS doc
           FROM (public.issue_lines l
             JOIN public.issues i ON ((i.id = l.issue_id)))
          WHERE (i.section_id = s.id)
        UNION ALL
         SELECT r.return_date,
            NULL::text,
            (- l.value),
            r.id
           FROM (public.return_lines l
             JOIN public.returns r ON ((r.id = l.return_id)))
          WHERE ((r.section_id = s.id) AND (r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.returns x
                  WHERE (x.reverses_id = r.id)))))) d ON (true))
  GROUP BY s.restaurant_id, s.code, s.name, d.move_date, d.session;


--
-- Name: section_costs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.section_costs WITH (security_invoker='on') AS
 WITH c AS (
         SELECT section_consumption.restaurant_id,
            section_consumption.section_code,
            section_consumption.section_name,
            section_consumption.month,
            section_consumption.consumed_value
           FROM public.section_consumption
        ), l AS (
         SELECT labour_cost_by_section.restaurant_id,
            labour_cost_by_section.section_code,
            labour_cost_by_section.section_name,
            labour_cost_by_section.month,
            labour_cost_by_section.labour_cost,
            labour_cost_by_section.unassigned_marks,
            labour_cost_by_section.unsalaried_marks
           FROM public.labour_cost_by_section
        ), s AS (
         SELECT sales_by_section.restaurant_id,
            sales_by_section.section_code,
            sales_by_section.section_name,
            sales_by_section.month,
            sales_by_section.sales_value
           FROM public.sales_by_section
        )
 SELECT COALESCE(c.restaurant_id, l.restaurant_id, s.restaurant_id) AS restaurant_id,
    COALESCE(c.section_code, l.section_code, s.section_code) AS section_code,
    COALESCE(c.section_name, l.section_name, s.section_name) AS section_name,
    COALESCE(c.month, l.month, s.month) AS month,
    COALESCE(c.consumed_value, (0)::numeric) AS consumption,
    COALESCE(l.labour_cost, (0)::numeric) AS labour,
    (COALESCE(c.consumed_value, (0)::numeric) + COALESCE(l.labour_cost, (0)::numeric)) AS total_cost,
    COALESCE(s.sales_value, (0)::numeric) AS sales,
    (COALESCE(s.sales_value, (0)::numeric) - (COALESCE(c.consumed_value, (0)::numeric) + COALESCE(l.labour_cost, (0)::numeric))) AS margin
   FROM ((c
     FULL JOIN l ON (((l.restaurant_id = c.restaurant_id) AND (l.section_code = c.section_code) AND (l.month = c.month))))
     FULL JOIN s ON (((s.restaurant_id = COALESCE(c.restaurant_id, l.restaurant_id)) AND (s.section_code = COALESCE(c.section_code, l.section_code)) AND (s.month = COALESCE(c.month, l.month)))));


--
-- Name: section_frequent_items; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.section_frequent_items WITH (security_invoker='on') AS
 SELECT i.restaurant_id,
    i.section_id,
    s.code AS section_code,
    l.item_id,
    it.code AS item_code,
    it.name AS item_name,
    it.purchase_unit,
    count(*) AS times_issued,
    max(i.issue_date) AS last_issued,
    sum(l.qty) AS total_qty,
    avg(l.qty) AS typical_qty
   FROM (((public.issue_lines l
     JOIN public.issues i ON ((i.id = l.issue_id)))
     JOIN public.sections s ON ((s.id = i.section_id)))
     JOIN public.items it ON ((it.id = l.item_id)))
  WHERE ((i.reverses_id IS NULL) AND (i.issue_date >= (public.business_date(now()) - '30 days'::interval)))
  GROUP BY i.restaurant_id, i.section_id, s.code, l.item_id, it.code, it.name, it.purchase_unit;


--
-- Name: settlement_deductions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.settlement_deductions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    settlement_id uuid NOT NULL,
    deduction_type text NOT NULL,
    amount numeric NOT NULL,
    note text,
    restaurant_id uuid NOT NULL
);

ALTER TABLE ONLY public.settlement_deductions FORCE ROW LEVEL SECURITY;


--
-- Name: slow_moving_stock; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.slow_moving_stock WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.item_id,
    s.code,
    s.name,
    s.category,
    s.on_hand_qty,
    s.purchase_unit,
    s.on_hand_value,
    lb.last_bought,
    (public.business_date(now()) - lb.last_bought) AS days_since_bought
   FROM (public.stock_on_hand s
     LEFT JOIN ( SELECT pl.item_id,
            max(p.bill_date) AS last_bought
           FROM (public.purchase_lines pl
             JOIN public.purchases p ON ((p.id = pl.purchase_id)))
          GROUP BY pl.item_id) lb ON ((lb.item_id = s.item_id)))
  WHERE ((s.on_hand_qty > (0)::numeric) AND ((lb.last_bought IS NULL) OR (lb.last_bought < (public.business_date(now()) - '30 days'::interval))));


--
-- Name: staff_fund_balance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.staff_fund_balance WITH (security_invoker='on') AS
 SELECT r.id AS restaurant_id,
    (COALESCE(pos.collected, (0)::numeric) + COALESCE(mv.collected, (0)::numeric)) AS collected,
    COALESCE(mv.distributed, (0)::numeric) AS distributed,
    ((COALESCE(pos.collected, (0)::numeric) + COALESCE(mv.collected, (0)::numeric)) - COALESCE(mv.distributed, (0)::numeric)) AS owed_to_staff
   FROM ((public.restaurants r
     LEFT JOIN ( SELECT sales_current.restaurant_id,
            sum(sales_current.service_charge) AS collected
           FROM public.sales_current
          WHERE (sales_current.status_class = 'revenue'::text)
          GROUP BY sales_current.restaurant_id) pos ON ((pos.restaurant_id = r.id)))
     LEFT JOIN ( SELECT staff_fund_movements.restaurant_id,
            sum(staff_fund_movements.amount) FILTER (WHERE (staff_fund_movements.direction = 'collected'::text)) AS collected,
            sum(staff_fund_movements.amount) FILTER (WHERE (staff_fund_movements.direction = 'distributed'::text)) AS distributed
           FROM public.staff_fund_movements
          GROUP BY staff_fund_movements.restaurant_id) mv ON ((mv.restaurant_id = r.id)));


--
-- Name: staff_payroll_history; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.staff_payroll_history WITH (security_invoker='on') AS
 SELECT r.restaurant_id,
    l.staff_id,
    s.code,
    s.name,
    r.id AS run_id,
    r.doc_no,
    r.period_start,
    r.period_end,
    r.status,
    l.days_in_period,
    l.days_paid,
    l.base_salary,
    l.earned,
    l.overtime,
    l.advance_recovered,
    l.other_deduction,
    l.withholding,
    l.net_payable,
    l.paid_on,
    l.pay_mode,
    r.approved_by,
    r.approved_at
   FROM ((public.payroll_lines l
     JOIN public.payroll_runs r ON ((r.id = l.run_id)))
     JOIN public.staff s ON ((s.id = l.staff_id)))
  WHERE (r.status <> 'cancelled'::text);


--
-- Name: starter_library; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.starter_library (
    id integer NOT NULL,
    name text NOT NULL,
    category text NOT NULL,
    purchase_unit text NOT NULL
);


--
-- Name: starter_library_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.starter_library_id_seq
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: starter_library_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.starter_library_id_seq OWNED BY public.starter_library.id;


--
-- Name: storage_locations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.storage_locations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    restaurant_id uuid NOT NULL,
    name text NOT NULL,
    kind text DEFAULT 'ambient'::text NOT NULL,
    sort_order integer DEFAULT 99 NOT NULL,
    note text,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT storage_locations_kind_check CHECK ((kind = ANY (ARRAY['ambient'::text, 'chilled'::text, 'frozen'::text, 'bar'::text, 'other'::text]))),
    CONSTRAINT storage_locations_status_check CHECK ((status = ANY (ARRAY['active'::text, 'inactive'::text, 'merged'::text, 'discarded'::text])))
);

ALTER TABLE ONLY public.storage_locations FORCE ROW LEVEL SECURITY;


--
-- Name: stock_abc; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.stock_abc WITH (security_invoker='on') AS
 WITH v AS (
         SELECT stock_on_hand.restaurant_id,
            stock_on_hand.item_id,
            stock_on_hand.code,
            stock_on_hand.name,
            stock_on_hand.category,
            stock_on_hand.purchase_unit,
            stock_on_hand.on_hand_qty,
            stock_on_hand.on_hand_value,
            stock_on_hand.issue_cost,
            sum(stock_on_hand.on_hand_value) OVER (PARTITION BY stock_on_hand.restaurant_id) AS total,
            sum(stock_on_hand.on_hand_value) OVER (PARTITION BY stock_on_hand.restaurant_id ORDER BY stock_on_hand.on_hand_value DESC, stock_on_hand.code) AS running
           FROM public.stock_on_hand
          WHERE (stock_on_hand.on_hand_value > (0)::numeric)
        )
 SELECT v.restaurant_id,
    v.item_id,
    v.code,
    v.name,
    v.category,
    v.purchase_unit,
    v.on_hand_qty,
    v.on_hand_value,
    v.issue_cost,
    round((((100)::numeric * v.on_hand_value) / NULLIF(v.total, (0)::numeric)), 1) AS pct_of_value,
    round((((100)::numeric * v.running) / NULLIF(v.total, (0)::numeric)), 1) AS cumulative_pct,
        CASE
            WHEN ((((100)::numeric * v.running) / NULLIF(v.total, (0)::numeric)) <= (80)::numeric) THEN 'A'::text
            WHEN ((((100)::numeric * v.running) / NULLIF(v.total, (0)::numeric)) <= (95)::numeric) THEN 'B'::text
            ELSE 'C'::text
        END AS abc,
    l.name AS location_name,
    l.sort_order AS location_order,
    l.kind AS location_kind
   FROM ((v
     JOIN public.items i ON ((i.id = v.item_id)))
     LEFT JOIN public.storage_locations l ON ((l.id = i.storage_location_id)));


--
-- Name: stock_days_on_hand; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.stock_days_on_hand WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.item_id,
    s.code,
    s.name,
    s.on_hand_qty,
    u.issued_qty,
    u.issue_events,
    u.days_of_history,
        CASE
            WHEN (u.days_of_history >= 7) THEN (u.issued_qty / (u.days_of_history)::numeric)
            ELSE NULL::numeric
        END AS daily_usage,
        CASE
            WHEN ((u.days_of_history >= 7) AND (u.issued_qty > (0)::numeric)) THEN (s.on_hand_qty / (u.issued_qty / (u.days_of_history)::numeric))
            ELSE NULL::numeric
        END AS days_on_hand
   FROM (public.stock_on_hand s
     LEFT JOIN ( SELECT l.item_id,
            sum(l.qty) AS issued_qty,
            count(DISTINCT i.issue_date) AS issue_events,
            ((max(i.issue_date) - min(i.issue_date)) + 1) AS days_of_history
           FROM (public.issue_lines l
             JOIN public.issues i ON ((i.id = l.issue_id)))
          WHERE (i.reverses_id IS NULL)
          GROUP BY l.item_id) u ON ((u.item_id = s.item_id)));


--
-- Name: supplier_costs; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.supplier_costs WITH (security_invoker='on') AS
 WITH RECURSIVE expanded AS (
         SELECT rl.recipe_id AS root_id,
            rl.component_item_id,
            rl.component_recipe_id,
            rl.qty,
            rl.yield_pct,
            1 AS depth
           FROM public.recipe_lines rl
        UNION ALL
         SELECT e_1.root_id,
            rl.component_item_id,
            rl.component_recipe_id,
            ((e_1.qty * rl.qty) / sub.output_qty),
            rl.yield_pct,
            (e_1.depth + 1)
           FROM ((expanded e_1
             JOIN public.recipes sub ON ((sub.id = e_1.component_recipe_id)))
             JOIN public.recipe_lines rl ON ((rl.recipe_id = sub.id)))
          WHERE (e_1.depth < 12)
        )
 SELECT r.restaurant_id,
    COALESCE(v.name, '(no supplier set)'::text) AS supplier,
    count(DISTINCT i.id) AS items,
    count(DISTINCT r.id) AS dishes,
    sum((((e.qty * COALESCE(ic.issue_cost, (0)::numeric)) / NULLIF(e.yield_pct, (0)::numeric)) * (100)::numeric)) AS batch_cost
   FROM ((((expanded e
     JOIN public.recipes r ON (((r.id = e.root_id) AND (r.kind = 'dish'::text))))
     JOIN public.items i ON ((i.id = e.component_item_id)))
     LEFT JOIN public.item_costs ic ON ((ic.item_id = i.id)))
     LEFT JOIN public.vendors v ON ((v.id = i.default_vendor_id)))
  GROUP BY r.restaurant_id, COALESCE(v.name, '(no supplier set)'::text);


--
-- Name: units; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.units (
    code text NOT NULL,
    name text NOT NULL
);


--
-- Name: unmapped_pos_items; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.unmapped_pos_items WITH (security_invoker='on') AS
 SELECT sc.restaurant_id,
    pl.pos_item_id,
    max(pl.item_name) AS item_name,
    sum(pl.qty) AS qty,
    sum(pl.amount) AS revenue
   FROM ((public.sales_current sc
     JOIN public.pos_lines pl ON ((pl.order_id = sc.id)))
     LEFT JOIN public.pos_item_map m ON (((m.restaurant_id = sc.restaurant_id) AND (m.pos_item_id = pl.pos_item_id))))
  WHERE ((sc.status_class = 'revenue'::text) AND (m.id IS NULL))
  GROUP BY sc.restaurant_id, pl.pos_item_id;


--
-- Name: unmatched_movements; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.unmatched_movements WITH (security_invoker='on') AS
 SELECT mm.restaurant_id,
    mm.account_id,
    mm.kind,
    mm.doc_no,
    mm.move_date,
    mm.amount,
    mm.party,
    mm.narration,
    mm.entity_type,
    mm.entity_id
   FROM (public.money_movements mm
     LEFT JOIN public.reconciliation_matches m ON (((m.entity_type = mm.entity_type) AND (m.entity_id = mm.entity_id))))
  WHERE ((m.id IS NULL) AND (mm.account_id IS NOT NULL));


--
-- Name: unmatched_statement_lines; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.unmatched_statement_lines WITH (security_invoker='on') AS
 SELECT s.restaurant_id,
    s.account_id,
    s.id AS statement_id,
    l.id AS statement_line_id,
    l.stmt_date,
    l.description,
    l.reference,
    l.amount
   FROM ((public.statement_lines l
     JOIN public.statements s ON ((s.id = l.statement_id)))
     LEFT JOIN public.reconciliation_matches m ON ((m.statement_line_id = l.id)))
  WHERE (m.id IS NULL);


--
-- Name: vendor_aging; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_aging WITH (security_invoker='on') AS
 SELECT restaurant_id,
    vendor_id,
    vendor_code,
    vendor_name,
    payment_terms,
    sum(unpaid) AS outstanding,
    sum(unpaid) FILTER (WHERE (due_date IS NULL)) AS terms_not_set,
    min(due_date) FILTER (WHERE (unpaid > (0)::numeric)) AS oldest_due,
    max(bill_date) FILTER (WHERE (unpaid > (0)::numeric)) AS latest_unpaid_bill,
    count(*) FILTER (WHERE (unpaid > (0)::numeric)) AS open_bills
   FROM public.bills_outstanding b
  WHERE (unpaid > (0)::numeric)
  GROUP BY restaurant_id, vendor_id, vendor_code, vendor_name, payment_terms;


--
-- Name: vendor_performance; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_performance WITH (security_invoker='on') AS
 SELECT v.restaurant_id,
    v.id AS vendor_id,
    v.code,
    v.name,
    count(DISTINCT p.id) AS bills,
    count(DISTINCT s.id) AS short_events,
    COALESCE(sum((s.qty_short * pl.rate)), (0)::numeric) AS short_value,
    count(DISTINCT s.id) FILTER (WHERE (s.settlement = 'open'::text)) AS unsettled,
    COALESCE(vr.returned_value, (0)::numeric) AS returned_value
   FROM ((((public.vendors v
     LEFT JOIN public.purchases p ON ((p.vendor_id = v.id)))
     LEFT JOIN public.purchase_lines pl ON ((pl.purchase_id = p.id)))
     LEFT JOIN public.purchase_line_shorts s ON ((s.purchase_line_id = pl.id)))
     LEFT JOIN ( SELECT r.vendor_id,
            sum(l.amount) AS returned_value
           FROM (public.vendor_return_lines l
             JOIN public.vendor_returns r ON ((r.id = l.vendor_return_id)))
          WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
                   FROM public.vendor_returns x
                  WHERE (x.reverses_id = r.id)))))
          GROUP BY r.vendor_id) vr ON ((vr.vendor_id = v.id)))
  GROUP BY v.restaurant_id, v.id, v.code, v.name, vr.returned_value;


--
-- Name: vendor_return_reasons; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_return_reasons WITH (security_invoker='on') AS
 SELECT r.restaurant_id,
    r.vendor_id,
    v.name AS vendor_name,
    COALESCE(l.reason, r.reason, 'Not stated'::text) AS reason,
    count(*) AS lines,
    sum(l.amount) AS value,
    max(r.return_date) AS last_returned
   FROM ((public.vendor_return_lines l
     JOIN public.vendor_returns r ON ((r.id = l.vendor_return_id)))
     JOIN public.vendors v ON ((v.id = r.vendor_id)))
  WHERE ((r.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.vendor_returns x
          WHERE (x.reverses_id = r.id)))))
  GROUP BY r.restaurant_id, r.vendor_id, v.name, COALESCE(l.reason, r.reason, 'Not stated'::text);


--
-- Name: vendor_statement; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_statement WITH (security_invoker='on') AS
 SELECT v.restaurant_id,
    v.id AS vendor_id,
    v.code,
    v.name,
    v.gstin,
    v.opening_balance,
    m.move_date,
    m.kind,
    m.doc_no,
    m.narration,
    m.debit,
    m.credit
   FROM (public.vendors v
     JOIN LATERAL ( SELECT p.bill_date AS move_date,
            'Bill'::text AS kind,
            p.doc_no,
            COALESCE(p.bill_no, ''::text) AS narration,
            p.bill_total AS debit,
            (0)::numeric AS credit
           FROM public.purchases p
          WHERE (p.vendor_id = v.id)
        UNION ALL
         SELECT pay.paid_date,
            'Payment'::text,
            pay.doc_no,
            COALESCE(pay.note, ''::text) AS "coalesce",
            0,
            pay.amount
           FROM public.payments pay
          WHERE (pay.vendor_id = v.id)) m ON (true));


--
-- Name: vendor_supplied_items; Type: VIEW; Schema: public; Owner: -
--

CREATE VIEW public.vendor_supplied_items WITH (security_invoker='on') AS
 SELECT p.restaurant_id,
    p.vendor_id,
    l.item_id,
    it.code AS item_code,
    it.name AS item_name,
    it.purchase_unit,
    count(*) AS times_bought,
    max(p.bill_date) AS last_bought,
    (array_agg(l.rate ORDER BY p.bill_date DESC, p.created_at DESC))[1] AS last_rate,
    (array_agg(l.id ORDER BY p.bill_date DESC, p.created_at DESC))[1] AS last_purchase_line_id
   FROM ((public.purchase_lines l
     JOIN public.purchases p ON ((p.id = l.purchase_id)))
     JOIN public.items it ON ((it.id = l.item_id)))
  WHERE ((p.reverses_id IS NULL) AND (NOT (EXISTS ( SELECT 1
           FROM public.purchases x
          WHERE (x.reverses_id = p.id)))))
  GROUP BY p.restaurant_id, p.vendor_id, l.item_id, it.code, it.name, it.purchase_unit;


--
-- Name: approval_events seq; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_events ALTER COLUMN seq SET DEFAULT nextval('public.approval_events_seq_seq'::regclass);


--
-- Name: attendance seq; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance ALTER COLUMN seq SET DEFAULT nextval('public.attendance_seq_seq'::regclass);


--
-- Name: day_closes seq; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.day_closes ALTER COLUMN seq SET DEFAULT nextval('public.day_closes_seq_seq'::regclass);


--
-- Name: kitchen_closings seq; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closings ALTER COLUMN seq SET DEFAULT nextval('public.kitchen_closings_seq_seq'::regclass);


--
-- Name: meter_readings seq; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meter_readings ALTER COLUMN seq SET DEFAULT nextval('public.meter_readings_seq_seq'::regclass);


--
-- Name: starter_library id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.starter_library ALTER COLUMN id SET DEFAULT nextval('public.starter_library_id_seq'::regclass);


--
-- Name: app_users app_users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_users
    ADD CONSTRAINT app_users_pkey PRIMARY KEY (id);


--
-- Name: approval_events approval_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_events
    ADD CONSTRAINT approval_events_pkey PRIMARY KEY (id);


--
-- Name: approval_requests approval_requests_no_overlapping_open_ranges; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_requests
    ADD CONSTRAINT approval_requests_no_overlapping_open_ranges EXCLUDE USING gist (restaurant_id WITH =, entity_id WITH =, daterange(bills_from, bills_to, '[]'::text) WITH &&) WHERE (((kind = 'payment'::text) AND (bills_from IS NOT NULL) AND (status <> ALL (ARRAY['applied'::text, 'refused'::text, 'cancelled'::text]))));


--
-- Name: approval_requests approval_requests_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_requests
    ADD CONSTRAINT approval_requests_pkey PRIMARY KEY (id);


--
-- Name: approval_requests approval_requests_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_requests
    ADD CONSTRAINT approval_requests_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: attachments attachments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachments
    ADD CONSTRAINT attachments_pkey PRIMARY KEY (id);


--
-- Name: attendance attendance_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance
    ADD CONSTRAINT attendance_pkey PRIMARY KEY (id);


--
-- Name: cash_vouchers cash_vouchers_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_pkey PRIMARY KEY (id);


--
-- Name: cash_vouchers cash_vouchers_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: casual_labour casual_labour_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_pkey PRIMARY KEY (id);


--
-- Name: casual_labour casual_labour_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: categories categories_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.categories
    ADD CONSTRAINT categories_pkey PRIMARY KEY (code);


--
-- Name: catering_events catering_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_events
    ADD CONSTRAINT catering_events_pkey PRIMARY KEY (id);


--
-- Name: catering_events catering_events_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_events
    ADD CONSTRAINT catering_events_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: catering_expenses catering_expenses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_expenses
    ADD CONSTRAINT catering_expenses_pkey PRIMARY KEY (id);


--
-- Name: contract_bills contract_bills_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_bills
    ADD CONSTRAINT contract_bills_pkey PRIMARY KEY (id);


--
-- Name: contract_bills contract_bills_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_bills
    ADD CONSTRAINT contract_bills_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: course_targets course_targets_restaurant_id_course_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_targets
    ADD CONSTRAINT course_targets_restaurant_id_course_key UNIQUE (restaurant_id, course);


--
-- Name: day_closes day_closes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.day_closes
    ADD CONSTRAINT day_closes_pkey PRIMARY KEY (id);


--
-- Name: dish_cost_snapshots dish_cost_snapshots_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dish_cost_snapshots
    ADD CONSTRAINT dish_cost_snapshots_pkey PRIMARY KEY (id);


--
-- Name: doc_sequences doc_sequences_restaurant_id_doc_type_fy_label_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.doc_sequences
    ADD CONSTRAINT doc_sequences_restaurant_id_doc_type_fy_label_key UNIQUE (restaurant_id, doc_type, fy_label);


--
-- Name: due_payments due_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.due_payments
    ADD CONSTRAINT due_payments_pkey PRIMARY KEY (id);


--
-- Name: due_payments due_payments_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.due_payments
    ADD CONSTRAINT due_payments_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: expense_category_kinds expense_category_kinds_restaurant_id_category_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_category_kinds
    ADD CONSTRAINT expense_category_kinds_restaurant_id_category_key UNIQUE (restaurant_id, category);


--
-- Name: expenses expenses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_pkey PRIMARY KEY (id);


--
-- Name: expenses expenses_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: indent_lines indent_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indent_lines
    ADD CONSTRAINT indent_lines_pkey PRIMARY KEY (id);


--
-- Name: indents indents_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indents
    ADD CONSTRAINT indents_pkey PRIMARY KEY (id);


--
-- Name: indents indents_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indents
    ADD CONSTRAINT indents_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: issue_lines issue_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issue_lines
    ADD CONSTRAINT issue_lines_pkey PRIMARY KEY (id);


--
-- Name: issues issues_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_pkey PRIMARY KEY (id);


--
-- Name: issues issues_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: items items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_pkey PRIMARY KEY (id);


--
-- Name: items items_restaurant_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_restaurant_id_code_key UNIQUE (restaurant_id, code);


--
-- Name: items items_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: kitchen_closing_lines kitchen_closing_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closing_lines
    ADD CONSTRAINT kitchen_closing_lines_pkey PRIMARY KEY (id);


--
-- Name: kitchen_closings kitchen_closings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closings
    ADD CONSTRAINT kitchen_closings_pkey PRIMARY KEY (id);


--
-- Name: kitchen_closings kitchen_closings_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closings
    ADD CONSTRAINT kitchen_closings_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: kitchen_wastage kitchen_wastage_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_pkey PRIMARY KEY (id);


--
-- Name: kitchen_wastage kitchen_wastage_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: list_options list_options_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_options
    ADD CONSTRAINT list_options_pkey PRIMARY KEY (id);


--
-- Name: list_options list_options_restaurant_id_list_key_value_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_options
    ADD CONSTRAINT list_options_restaurant_id_list_key_value_key UNIQUE (restaurant_id, list_key, value);


--
-- Name: list_suggestions list_suggestions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_suggestions
    ADD CONSTRAINT list_suggestions_pkey PRIMARY KEY (id);


--
-- Name: list_suggestions list_suggestions_restaurant_id_list_key_value_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_suggestions
    ADD CONSTRAINT list_suggestions_restaurant_id_list_key_value_key UNIQUE (restaurant_id, list_key, value);


--
-- Name: meter_readings meter_readings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meter_readings
    ADD CONSTRAINT meter_readings_pkey PRIMARY KEY (id);


--
-- Name: meters meters_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meters
    ADD CONSTRAINT meters_pkey PRIMARY KEY (id);


--
-- Name: meters meters_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meters
    ADD CONSTRAINT meters_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: meters meters_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meters
    ADD CONSTRAINT meters_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: money_accounts money_accounts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.money_accounts
    ADD CONSTRAINT money_accounts_pkey PRIMARY KEY (id);


--
-- Name: money_accounts money_accounts_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.money_accounts
    ADD CONSTRAINT money_accounts_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: money_accounts money_accounts_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.money_accounts
    ADD CONSTRAINT money_accounts_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: non_revenue non_revenue_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.non_revenue
    ADD CONSTRAINT non_revenue_pkey PRIMARY KEY (id);


--
-- Name: non_revenue non_revenue_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.non_revenue
    ADD CONSTRAINT non_revenue_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: off_book_lines off_book_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_lines
    ADD CONSTRAINT off_book_lines_pkey PRIMARY KEY (id);


--
-- Name: off_book_orders off_book_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_orders
    ADD CONSTRAINT off_book_orders_pkey PRIMARY KEY (id);


--
-- Name: off_book_orders off_book_orders_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_orders
    ADD CONSTRAINT off_book_orders_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: other_income other_income_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_pkey PRIMARY KEY (id);


--
-- Name: other_income other_income_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: partner_settlements partner_settlements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partner_settlements
    ADD CONSTRAINT partner_settlements_pkey PRIMARY KEY (id);


--
-- Name: partner_settlements partner_settlements_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partner_settlements
    ADD CONSTRAINT partner_settlements_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: partners partners_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partners
    ADD CONSTRAINT partners_pkey PRIMARY KEY (id);


--
-- Name: partners partners_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partners
    ADD CONSTRAINT partners_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: payments payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_pkey PRIMARY KEY (id);


--
-- Name: payments payments_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: payroll_lines payroll_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lines
    ADD CONSTRAINT payroll_lines_pkey PRIMARY KEY (id);


--
-- Name: payroll_runs payroll_runs_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_runs
    ADD CONSTRAINT payroll_runs_pkey PRIMARY KEY (id);


--
-- Name: payroll_runs payroll_runs_restaurant_id_period_start_period_end_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_runs
    ADD CONSTRAINT payroll_runs_restaurant_id_period_start_period_end_key UNIQUE (restaurant_id, period_start, period_end);


--
-- Name: payroll_runs payroll_runs_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_runs
    ADD CONSTRAINT payroll_runs_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: period_closes period_closes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.period_closes
    ADD CONSTRAINT period_closes_pkey PRIMARY KEY (id);


--
-- Name: period_closes period_closes_restaurant_id_period_start_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.period_closes
    ADD CONSTRAINT period_closes_restaurant_id_period_start_key UNIQUE (restaurant_id, period_start);


--
-- Name: pos_fetches pos_fetches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_fetches
    ADD CONSTRAINT pos_fetches_pkey PRIMARY KEY (id);


--
-- Name: pos_fetches pos_fetches_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_fetches
    ADD CONSTRAINT pos_fetches_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: pos_item_map pos_item_map_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_pkey PRIMARY KEY (id);


--
-- Name: pos_item_map pos_item_map_restaurant_id_pos_item_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_restaurant_id_pos_item_id_key UNIQUE (restaurant_id, pos_item_id);


--
-- Name: pos_lines pos_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_lines
    ADD CONSTRAINT pos_lines_pkey PRIMARY KEY (id);


--
-- Name: pos_orders pos_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_orders
    ADD CONSTRAINT pos_orders_pkey PRIMARY KEY (id);


--
-- Name: pos_orders pos_orders_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_orders
    ADD CONSTRAINT pos_orders_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: productions productions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_pkey PRIMARY KEY (id);


--
-- Name: productions productions_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: purchase_line_shorts purchase_line_shorts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_line_shorts
    ADD CONSTRAINT purchase_line_shorts_pkey PRIMARY KEY (id);


--
-- Name: purchase_lines purchase_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_lines
    ADD CONSTRAINT purchase_lines_pkey PRIMARY KEY (id);


--
-- Name: purchase_lines purchase_lines_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_lines
    ADD CONSTRAINT purchase_lines_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: purchase_order_lines purchase_order_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_pkey PRIMARY KEY (id);


--
-- Name: purchase_orders purchase_orders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_pkey PRIMARY KEY (id);


--
-- Name: purchase_orders purchase_orders_restaurant_id_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_restaurant_id_id_key UNIQUE (restaurant_id, id);


--
-- Name: purchases purchases_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_pkey PRIMARY KEY (id);


--
-- Name: purchases purchases_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: queries queries_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.queries
    ADD CONSTRAINT queries_pkey PRIMARY KEY (id);


--
-- Name: recipe_lines recipe_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_lines
    ADD CONSTRAINT recipe_lines_pkey PRIMARY KEY (id);


--
-- Name: recipes recipes_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_pkey PRIMARY KEY (id);


--
-- Name: recipes recipes_restaurant_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_restaurant_id_code_key UNIQUE (restaurant_id, code);


--
-- Name: recipes recipes_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: reconciliation_matches reconciliation_matches_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reconciliation_matches
    ADD CONSTRAINT reconciliation_matches_pkey PRIMARY KEY (id);


--
-- Name: reconciliation_matches reconciliation_matches_statement_line_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reconciliation_matches
    ADD CONSTRAINT reconciliation_matches_statement_line_id_key UNIQUE (statement_line_id);


--
-- Name: restaurants restaurants_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.restaurants
    ADD CONSTRAINT restaurants_pkey PRIMARY KEY (id);


--
-- Name: return_lines return_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.return_lines
    ADD CONSTRAINT return_lines_pkey PRIMARY KEY (id);


--
-- Name: returns returns_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.returns
    ADD CONSTRAINT returns_pkey PRIMARY KEY (id);


--
-- Name: returns returns_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.returns
    ADD CONSTRAINT returns_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: sections sections_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_pkey PRIMARY KEY (id);


--
-- Name: sections sections_restaurant_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_restaurant_id_code_key UNIQUE (restaurant_id, code);


--
-- Name: sections sections_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: settings settings_restaurant_id_key_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settings
    ADD CONSTRAINT settings_restaurant_id_key_key UNIQUE (restaurant_id, key);


--
-- Name: settlement_deductions settlement_deductions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_deductions
    ADD CONSTRAINT settlement_deductions_pkey PRIMARY KEY (id);


--
-- Name: staff_advances staff_advances_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_pkey PRIMARY KEY (id);


--
-- Name: staff_advances staff_advances_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: staff_fund_movements staff_fund_movements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_pkey PRIMARY KEY (id);


--
-- Name: staff_fund_movements staff_fund_movements_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: staff staff_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_pkey PRIMARY KEY (id);


--
-- Name: staff staff_restaurant_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_restaurant_id_code_key UNIQUE (restaurant_id, code);


--
-- Name: staff staff_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: starter_library starter_library_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.starter_library
    ADD CONSTRAINT starter_library_pkey PRIMARY KEY (id);


--
-- Name: statement_lines statement_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statement_lines
    ADD CONSTRAINT statement_lines_pkey PRIMARY KEY (id);


--
-- Name: statement_lines statement_lines_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statement_lines
    ADD CONSTRAINT statement_lines_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: statements statements_account_id_period_start_period_end_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statements
    ADD CONSTRAINT statements_account_id_period_start_period_end_key UNIQUE (account_id, period_start, period_end);


--
-- Name: statements statements_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statements
    ADD CONSTRAINT statements_pkey PRIMARY KEY (id);


--
-- Name: statements statements_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statements
    ADD CONSTRAINT statements_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: stock_adjustments stock_adjustments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_pkey PRIMARY KEY (id);


--
-- Name: stock_adjustments stock_adjustments_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: stock_count_lines stock_count_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_count_lines
    ADD CONSTRAINT stock_count_lines_pkey PRIMARY KEY (id);


--
-- Name: stock_counts stock_counts_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_counts
    ADD CONSTRAINT stock_counts_pkey PRIMARY KEY (id);


--
-- Name: stock_counts stock_counts_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_counts
    ADD CONSTRAINT stock_counts_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: storage_locations storage_locations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_locations
    ADD CONSTRAINT storage_locations_pkey PRIMARY KEY (id);


--
-- Name: storage_locations storage_locations_restaurant_id_name_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_locations
    ADD CONSTRAINT storage_locations_restaurant_id_name_key UNIQUE (restaurant_id, name);


--
-- Name: storage_locations storage_locations_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_locations
    ADD CONSTRAINT storage_locations_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: units units_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.units
    ADD CONSTRAINT units_pkey PRIMARY KEY (code);


--
-- Name: vendor_return_lines vendor_return_lines_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_return_lines
    ADD CONSTRAINT vendor_return_lines_pkey PRIMARY KEY (id);


--
-- Name: vendor_returns vendor_returns_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_pkey PRIMARY KEY (id);


--
-- Name: vendor_returns vendor_returns_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: vendors vendors_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_pkey PRIMARY KEY (id);


--
-- Name: vendors vendors_restaurant_id_code_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_restaurant_id_code_key UNIQUE (restaurant_id, code);


--
-- Name: vendors vendors_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: wastage wastage_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wastage
    ADD CONSTRAINT wastage_pkey PRIMARY KEY (id);


--
-- Name: wastage wastage_tenant_uq; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wastage
    ADD CONSTRAINT wastage_tenant_uq UNIQUE (restaurant_id, id);


--
-- Name: withholdings withholdings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.withholdings
    ADD CONSTRAINT withholdings_pkey PRIMARY KEY (id);


--
-- Name: app_users_username_uq; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX app_users_username_uq ON public.app_users USING btree (lower(username));


--
-- Name: approval_events_request_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX approval_events_request_idx ON public.approval_events USING btree (restaurant_id, request_id, seq);


--
-- Name: attachments_entity_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX attachments_entity_idx ON public.attachments USING btree (restaurant_id, entity_type, entity_id);


--
-- Name: dish_cost_snapshots_one_per_recipe_per_day; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX dish_cost_snapshots_one_per_recipe_per_day ON public.dish_cost_snapshots USING btree (restaurant_id, snap_date, recipe_id);


--
-- Name: pos_orders_fetch_order_uq; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX pos_orders_fetch_order_uq ON public.pos_orders USING btree (fetch_id, pos_order_id);


--
-- Name: purchase_order_lines_item_uq; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX purchase_order_lines_item_uq ON public.purchase_order_lines USING btree (purchase_order_id, item_id);


--
-- Name: reconciliation_matches_entity_uq; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX reconciliation_matches_entity_uq ON public.reconciliation_matches USING btree (entity_type, entity_id);


--
-- Name: staff_advances_one_per_request; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX staff_advances_one_per_request ON public.staff_advances USING btree (restaurant_id, approved_request_id) WHERE (approved_request_id IS NOT NULL);


--
-- Name: app_users app_users_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_users
    ADD CONSTRAINT app_users_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: app_users app_users_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_users
    ADD CONSTRAINT app_users_staff_id_fkey FOREIGN KEY (restaurant_id, staff_id) REFERENCES public.staff(restaurant_id, id);


--
-- Name: approval_events approval_events_restaurant_id_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_events
    ADD CONSTRAINT approval_events_restaurant_id_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: approval_events approval_events_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_events
    ADD CONSTRAINT approval_events_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: approval_events approval_events_restaurant_id_request_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_events
    ADD CONSTRAINT approval_events_restaurant_id_request_id_fkey FOREIGN KEY (restaurant_id, request_id) REFERENCES public.approval_requests(restaurant_id, id) ON DELETE CASCADE;


--
-- Name: approval_requests approval_requests_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_requests
    ADD CONSTRAINT approval_requests_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: approval_requests approval_requests_routed_account_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.approval_requests
    ADD CONSTRAINT approval_requests_routed_account_fk FOREIGN KEY (restaurant_id, routed_account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: attachments attachments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attachments
    ADD CONSTRAINT attachments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: attendance attendance_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance
    ADD CONSTRAINT attendance_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: attendance attendance_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.attendance
    ADD CONSTRAINT attendance_staff_id_fkey FOREIGN KEY (restaurant_id, staff_id) REFERENCES public.staff(restaurant_id, id);


--
-- Name: cash_vouchers cash_vouchers_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: cash_vouchers cash_vouchers_advance_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_advance_fk FOREIGN KEY (restaurant_id, staff_advance_id) REFERENCES public.staff_advances(restaurant_id, id);


--
-- Name: cash_vouchers cash_vouchers_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: cash_vouchers cash_vouchers_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.cash_vouchers
    ADD CONSTRAINT cash_vouchers_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.cash_vouchers(restaurant_id, id);


--
-- Name: casual_labour casual_labour_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: casual_labour casual_labour_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: casual_labour casual_labour_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.casual_labour(restaurant_id, id);


--
-- Name: casual_labour casual_labour_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.casual_labour
    ADD CONSTRAINT casual_labour_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: catering_events catering_events_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_events
    ADD CONSTRAINT catering_events_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: catering_events catering_events_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_events
    ADD CONSTRAINT catering_events_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.catering_events(restaurant_id, id);


--
-- Name: catering_expenses catering_expenses_catering_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_expenses
    ADD CONSTRAINT catering_expenses_catering_id_fkey FOREIGN KEY (restaurant_id, catering_id) REFERENCES public.catering_events(restaurant_id, id);


--
-- Name: catering_expenses catering_expenses_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.catering_expenses
    ADD CONSTRAINT catering_expenses_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: contract_bills contract_bills_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_bills
    ADD CONSTRAINT contract_bills_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: contract_bills contract_bills_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_bills
    ADD CONSTRAINT contract_bills_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: contract_bills contract_bills_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.contract_bills
    ADD CONSTRAINT contract_bills_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.contract_bills(restaurant_id, id);


--
-- Name: course_targets course_targets_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.course_targets
    ADD CONSTRAINT course_targets_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: day_closes day_closes_bank_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.day_closes
    ADD CONSTRAINT day_closes_bank_account_id_fkey FOREIGN KEY (restaurant_id, bank_account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: day_closes day_closes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.day_closes
    ADD CONSTRAINT day_closes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: dish_cost_snapshots dish_cost_snapshots_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dish_cost_snapshots
    ADD CONSTRAINT dish_cost_snapshots_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: dish_cost_snapshots dish_cost_snapshots_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.dish_cost_snapshots
    ADD CONSTRAINT dish_cost_snapshots_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: doc_sequences doc_sequences_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.doc_sequences
    ADD CONSTRAINT doc_sequences_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: due_payments due_payments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.due_payments
    ADD CONSTRAINT due_payments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: due_payments due_payments_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.due_payments
    ADD CONSTRAINT due_payments_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.due_payments(restaurant_id, id);


--
-- Name: expense_category_kinds expense_category_kinds_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expense_category_kinds
    ADD CONSTRAINT expense_category_kinds_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: expenses expenses_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: expenses expenses_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: expenses expenses_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.expenses(restaurant_id, id);


--
-- Name: indent_lines indent_lines_indent_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indent_lines
    ADD CONSTRAINT indent_lines_indent_id_fkey FOREIGN KEY (restaurant_id, indent_id) REFERENCES public.indents(restaurant_id, id);


--
-- Name: indent_lines indent_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indent_lines
    ADD CONSTRAINT indent_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: indent_lines indent_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indent_lines
    ADD CONSTRAINT indent_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: indents indents_catering_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indents
    ADD CONSTRAINT indents_catering_id_fkey FOREIGN KEY (restaurant_id, catering_id) REFERENCES public.catering_events(restaurant_id, id);


--
-- Name: indents indents_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indents
    ADD CONSTRAINT indents_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: indents indents_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.indents
    ADD CONSTRAINT indents_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: issue_lines issue_lines_issue_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issue_lines
    ADD CONSTRAINT issue_lines_issue_id_fkey FOREIGN KEY (restaurant_id, issue_id) REFERENCES public.issues(restaurant_id, id);


--
-- Name: issue_lines issue_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issue_lines
    ADD CONSTRAINT issue_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: issue_lines issue_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issue_lines
    ADD CONSTRAINT issue_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: issues issues_catering_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_catering_id_fkey FOREIGN KEY (restaurant_id, catering_id) REFERENCES public.catering_events(restaurant_id, id);


--
-- Name: issues issues_indent_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_indent_id_fkey FOREIGN KEY (restaurant_id, indent_id) REFERENCES public.indents(restaurant_id, id);


--
-- Name: issues issues_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: issues issues_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.issues(restaurant_id, id);


--
-- Name: issues issues_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.issues
    ADD CONSTRAINT issues_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: items items_category_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_category_fkey FOREIGN KEY (category) REFERENCES public.categories(code);


--
-- Name: items items_default_vendor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_default_vendor_id_fkey FOREIGN KEY (restaurant_id, default_vendor_id) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: items items_merged_into_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_merged_into_fk FOREIGN KEY (restaurant_id, merged_into) REFERENCES public.items(restaurant_id, id);


--
-- Name: items items_purchase_unit_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_purchase_unit_fkey FOREIGN KEY (purchase_unit) REFERENCES public.units(code);


--
-- Name: items items_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: items items_stock_unit_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_stock_unit_fkey FOREIGN KEY (stock_unit) REFERENCES public.units(code);


--
-- Name: items items_storage_location_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.items
    ADD CONSTRAINT items_storage_location_id_fkey FOREIGN KEY (restaurant_id, storage_location_id) REFERENCES public.storage_locations(restaurant_id, id);


--
-- Name: kitchen_closing_lines kitchen_closing_lines_closing_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closing_lines
    ADD CONSTRAINT kitchen_closing_lines_closing_id_fkey FOREIGN KEY (restaurant_id, closing_id) REFERENCES public.kitchen_closings(restaurant_id, id);


--
-- Name: kitchen_closing_lines kitchen_closing_lines_component_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closing_lines
    ADD CONSTRAINT kitchen_closing_lines_component_item_id_fkey FOREIGN KEY (restaurant_id, component_item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: kitchen_closing_lines kitchen_closing_lines_component_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closing_lines
    ADD CONSTRAINT kitchen_closing_lines_component_recipe_id_fkey FOREIGN KEY (restaurant_id, component_recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: kitchen_closing_lines kitchen_closing_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closing_lines
    ADD CONSTRAINT kitchen_closing_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: kitchen_closings kitchen_closings_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closings
    ADD CONSTRAINT kitchen_closings_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: kitchen_closings kitchen_closings_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_closings
    ADD CONSTRAINT kitchen_closings_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: kitchen_wastage kitchen_wastage_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: kitchen_wastage kitchen_wastage_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: kitchen_wastage kitchen_wastage_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: kitchen_wastage kitchen_wastage_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.kitchen_wastage(restaurant_id, id);


--
-- Name: kitchen_wastage kitchen_wastage_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.kitchen_wastage
    ADD CONSTRAINT kitchen_wastage_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: list_options list_options_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_options
    ADD CONSTRAINT list_options_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: list_suggestions list_suggestions_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.list_suggestions
    ADD CONSTRAINT list_suggestions_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: meter_readings meter_readings_meter_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meter_readings
    ADD CONSTRAINT meter_readings_meter_id_fkey FOREIGN KEY (restaurant_id, meter_id) REFERENCES public.meters(restaurant_id, id);


--
-- Name: meter_readings meter_readings_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meter_readings
    ADD CONSTRAINT meter_readings_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: meters meters_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.meters
    ADD CONSTRAINT meters_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: money_accounts money_accounts_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.money_accounts
    ADD CONSTRAINT money_accounts_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: non_revenue non_revenue_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.non_revenue
    ADD CONSTRAINT non_revenue_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: non_revenue non_revenue_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.non_revenue
    ADD CONSTRAINT non_revenue_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: non_revenue non_revenue_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.non_revenue
    ADD CONSTRAINT non_revenue_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.non_revenue(restaurant_id, id);


--
-- Name: off_book_lines off_book_lines_off_book_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_lines
    ADD CONSTRAINT off_book_lines_off_book_id_fkey FOREIGN KEY (restaurant_id, off_book_id) REFERENCES public.off_book_orders(restaurant_id, id);


--
-- Name: off_book_lines off_book_lines_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_lines
    ADD CONSTRAINT off_book_lines_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: off_book_lines off_book_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_lines
    ADD CONSTRAINT off_book_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: off_book_orders off_book_orders_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_orders
    ADD CONSTRAINT off_book_orders_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: off_book_orders off_book_orders_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_orders
    ADD CONSTRAINT off_book_orders_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: off_book_orders off_book_orders_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.off_book_orders
    ADD CONSTRAINT off_book_orders_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.off_book_orders(restaurant_id, id);


--
-- Name: other_income other_income_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: other_income other_income_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: other_income other_income_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.other_income(restaurant_id, id);


--
-- Name: other_income other_income_unit_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.other_income
    ADD CONSTRAINT other_income_unit_fkey FOREIGN KEY (unit) REFERENCES public.units(code);


--
-- Name: partner_settlements partner_settlements_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partner_settlements
    ADD CONSTRAINT partner_settlements_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: partner_settlements partner_settlements_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partner_settlements
    ADD CONSTRAINT partner_settlements_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: partner_settlements partner_settlements_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partner_settlements
    ADD CONSTRAINT partner_settlements_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.partner_settlements(restaurant_id, id);


--
-- Name: partners partners_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.partners
    ADD CONSTRAINT partners_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: payments payments_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: payments payments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: payments payments_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.payments(restaurant_id, id);


--
-- Name: payments payments_vendor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payments
    ADD CONSTRAINT payments_vendor_id_fkey FOREIGN KEY (restaurant_id, vendor_id) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: payroll_lines payroll_lines_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lines
    ADD CONSTRAINT payroll_lines_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: payroll_lines payroll_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lines
    ADD CONSTRAINT payroll_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: payroll_lines payroll_lines_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lines
    ADD CONSTRAINT payroll_lines_run_id_fkey FOREIGN KEY (restaurant_id, run_id) REFERENCES public.payroll_runs(restaurant_id, id);


--
-- Name: payroll_lines payroll_lines_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_lines
    ADD CONSTRAINT payroll_lines_staff_id_fkey FOREIGN KEY (restaurant_id, staff_id) REFERENCES public.staff(restaurant_id, id);


--
-- Name: payroll_runs payroll_runs_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.payroll_runs
    ADD CONSTRAINT payroll_runs_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: period_closes period_closes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.period_closes
    ADD CONSTRAINT period_closes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: pos_fetches pos_fetches_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_fetches
    ADD CONSTRAINT pos_fetches_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: pos_item_map pos_item_map_item_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_item_fk FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: pos_item_map pos_item_map_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: pos_item_map pos_item_map_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: pos_item_map pos_item_map_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_item_map
    ADD CONSTRAINT pos_item_map_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: pos_lines pos_lines_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_lines
    ADD CONSTRAINT pos_lines_order_id_fkey FOREIGN KEY (restaurant_id, order_id) REFERENCES public.pos_orders(restaurant_id, id) ON DELETE CASCADE;


--
-- Name: pos_lines pos_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_lines
    ADD CONSTRAINT pos_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: pos_orders pos_orders_fetch_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_orders
    ADD CONSTRAINT pos_orders_fetch_id_fkey FOREIGN KEY (restaurant_id, fetch_id) REFERENCES public.pos_fetches(restaurant_id, id);


--
-- Name: pos_orders pos_orders_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.pos_orders
    ADD CONSTRAINT pos_orders_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: productions productions_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: productions productions_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: productions productions_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.productions(restaurant_id, id);


--
-- Name: productions productions_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.productions
    ADD CONSTRAINT productions_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: purchase_line_shorts purchase_line_shorts_purchase_line_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_line_shorts
    ADD CONSTRAINT purchase_line_shorts_purchase_line_id_fkey FOREIGN KEY (restaurant_id, purchase_line_id) REFERENCES public.purchase_lines(restaurant_id, id);


--
-- Name: purchase_line_shorts purchase_line_shorts_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_line_shorts
    ADD CONSTRAINT purchase_line_shorts_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: purchase_lines purchase_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_lines
    ADD CONSTRAINT purchase_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: purchase_lines purchase_lines_purchase_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_lines
    ADD CONSTRAINT purchase_lines_purchase_id_fkey FOREIGN KEY (restaurant_id, purchase_id) REFERENCES public.purchases(restaurant_id, id);


--
-- Name: purchase_lines purchase_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_lines
    ADD CONSTRAINT purchase_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: purchase_order_lines purchase_order_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: purchase_order_lines purchase_order_lines_restaurant_id_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_restaurant_id_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: purchase_order_lines purchase_order_lines_restaurant_id_purchase_order_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_order_lines
    ADD CONSTRAINT purchase_order_lines_restaurant_id_purchase_order_id_fkey FOREIGN KEY (restaurant_id, purchase_order_id) REFERENCES public.purchase_orders(restaurant_id, id) ON DELETE CASCADE;


--
-- Name: purchase_orders purchase_orders_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: purchase_orders purchase_orders_restaurant_id_vendor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchase_orders
    ADD CONSTRAINT purchase_orders_restaurant_id_vendor_id_fkey FOREIGN KEY (restaurant_id, vendor_id) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: purchases purchases_po_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_po_fk FOREIGN KEY (restaurant_id, purchase_order_id) REFERENCES public.purchase_orders(restaurant_id, id);


--
-- Name: purchases purchases_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: purchases purchases_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.purchases(restaurant_id, id);


--
-- Name: purchases purchases_vendor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.purchases
    ADD CONSTRAINT purchases_vendor_id_fkey FOREIGN KEY (restaurant_id, vendor_id) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: queries queries_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.queries
    ADD CONSTRAINT queries_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: recipe_lines recipe_lines_component_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_lines
    ADD CONSTRAINT recipe_lines_component_item_id_fkey FOREIGN KEY (restaurant_id, component_item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: recipe_lines recipe_lines_component_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_lines
    ADD CONSTRAINT recipe_lines_component_recipe_id_fkey FOREIGN KEY (restaurant_id, component_recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: recipe_lines recipe_lines_recipe_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_lines
    ADD CONSTRAINT recipe_lines_recipe_id_fkey FOREIGN KEY (restaurant_id, recipe_id) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: recipe_lines recipe_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipe_lines
    ADD CONSTRAINT recipe_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: recipes recipes_merged_into_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_merged_into_fk FOREIGN KEY (restaurant_id, merged_into) REFERENCES public.recipes(restaurant_id, id);


--
-- Name: recipes recipes_output_unit_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_output_unit_fkey FOREIGN KEY (output_unit) REFERENCES public.units(code);


--
-- Name: recipes recipes_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: recipes recipes_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.recipes
    ADD CONSTRAINT recipes_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: reconciliation_matches reconciliation_matches_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reconciliation_matches
    ADD CONSTRAINT reconciliation_matches_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: reconciliation_matches reconciliation_matches_statement_line_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reconciliation_matches
    ADD CONSTRAINT reconciliation_matches_statement_line_id_fkey FOREIGN KEY (restaurant_id, statement_line_id) REFERENCES public.statement_lines(restaurant_id, id);


--
-- Name: return_lines return_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.return_lines
    ADD CONSTRAINT return_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: return_lines return_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.return_lines
    ADD CONSTRAINT return_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: return_lines return_lines_return_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.return_lines
    ADD CONSTRAINT return_lines_return_id_fkey FOREIGN KEY (restaurant_id, return_id) REFERENCES public.returns(restaurant_id, id);


--
-- Name: returns returns_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.returns
    ADD CONSTRAINT returns_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: returns returns_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.returns
    ADD CONSTRAINT returns_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.returns(restaurant_id, id);


--
-- Name: returns returns_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.returns
    ADD CONSTRAINT returns_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: sections sections_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.sections
    ADD CONSTRAINT sections_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: settings settings_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settings
    ADD CONSTRAINT settings_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: settlement_deductions settlement_deductions_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_deductions
    ADD CONSTRAINT settlement_deductions_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: settlement_deductions settlement_deductions_settlement_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.settlement_deductions
    ADD CONSTRAINT settlement_deductions_settlement_id_fkey FOREIGN KEY (restaurant_id, settlement_id) REFERENCES public.partner_settlements(restaurant_id, id);


--
-- Name: staff_advances staff_advances_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: staff_advances staff_advances_request_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_request_fk FOREIGN KEY (restaurant_id, approved_request_id) REFERENCES public.approval_requests(restaurant_id, id);


--
-- Name: staff_advances staff_advances_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: staff_advances staff_advances_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.staff_advances(restaurant_id, id);


--
-- Name: staff_advances staff_advances_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_advances
    ADD CONSTRAINT staff_advances_staff_id_fkey FOREIGN KEY (restaurant_id, staff_id) REFERENCES public.staff(restaurant_id, id);


--
-- Name: staff_fund_movements staff_fund_movements_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: staff_fund_movements staff_fund_movements_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: staff_fund_movements staff_fund_movements_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.staff_fund_movements(restaurant_id, id);


--
-- Name: staff_fund_movements staff_fund_movements_staff_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff_fund_movements
    ADD CONSTRAINT staff_fund_movements_staff_id_fkey FOREIGN KEY (restaurant_id, staff_id) REFERENCES public.staff(restaurant_id, id);


--
-- Name: staff staff_reports_to_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_reports_to_fkey FOREIGN KEY (restaurant_id, reports_to) REFERENCES public.staff(restaurant_id, id);


--
-- Name: staff staff_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: staff staff_section_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.staff
    ADD CONSTRAINT staff_section_id_fkey FOREIGN KEY (restaurant_id, section_id) REFERENCES public.sections(restaurant_id, id);


--
-- Name: starter_library starter_library_category_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.starter_library
    ADD CONSTRAINT starter_library_category_fkey FOREIGN KEY (category) REFERENCES public.categories(code);


--
-- Name: starter_library starter_library_purchase_unit_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.starter_library
    ADD CONSTRAINT starter_library_purchase_unit_fkey FOREIGN KEY (purchase_unit) REFERENCES public.units(code);


--
-- Name: statement_lines statement_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statement_lines
    ADD CONSTRAINT statement_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: statement_lines statement_lines_statement_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statement_lines
    ADD CONSTRAINT statement_lines_statement_id_fkey FOREIGN KEY (restaurant_id, statement_id) REFERENCES public.statements(restaurant_id, id);


--
-- Name: statements statements_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statements
    ADD CONSTRAINT statements_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: statements statements_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.statements
    ADD CONSTRAINT statements_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: stock_adjustments stock_adjustments_count_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_count_id_fkey FOREIGN KEY (restaurant_id, count_id) REFERENCES public.stock_counts(restaurant_id, id);


--
-- Name: stock_adjustments stock_adjustments_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: stock_adjustments stock_adjustments_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: stock_adjustments stock_adjustments_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_adjustments
    ADD CONSTRAINT stock_adjustments_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.stock_adjustments(restaurant_id, id);


--
-- Name: stock_count_lines stock_count_lines_count_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_count_lines
    ADD CONSTRAINT stock_count_lines_count_id_fkey FOREIGN KEY (restaurant_id, count_id) REFERENCES public.stock_counts(restaurant_id, id);


--
-- Name: stock_count_lines stock_count_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_count_lines
    ADD CONSTRAINT stock_count_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: stock_count_lines stock_count_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_count_lines
    ADD CONSTRAINT stock_count_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: stock_counts stock_counts_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.stock_counts
    ADD CONSTRAINT stock_counts_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: storage_locations storage_locations_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.storage_locations
    ADD CONSTRAINT storage_locations_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: vendor_return_lines vendor_return_lines_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_return_lines
    ADD CONSTRAINT vendor_return_lines_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: vendor_return_lines vendor_return_lines_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_return_lines
    ADD CONSTRAINT vendor_return_lines_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: vendor_return_lines vendor_return_lines_source_purchase_line_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_return_lines
    ADD CONSTRAINT vendor_return_lines_source_purchase_line_id_fkey FOREIGN KEY (restaurant_id, source_purchase_line_id) REFERENCES public.purchase_lines(restaurant_id, id);


--
-- Name: vendor_return_lines vendor_return_lines_vendor_return_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_return_lines
    ADD CONSTRAINT vendor_return_lines_vendor_return_id_fkey FOREIGN KEY (restaurant_id, vendor_return_id) REFERENCES public.vendor_returns(restaurant_id, id);


--
-- Name: vendor_returns vendor_returns_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: vendor_returns vendor_returns_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.vendor_returns(restaurant_id, id);


--
-- Name: vendor_returns vendor_returns_settled_against_purchase_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_settled_against_purchase_id_fkey FOREIGN KEY (restaurant_id, settled_against_purchase_id) REFERENCES public.purchases(restaurant_id, id);


--
-- Name: vendor_returns vendor_returns_vendor_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendor_returns
    ADD CONSTRAINT vendor_returns_vendor_id_fkey FOREIGN KEY (restaurant_id, vendor_id) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: vendors vendors_merged_into_fk; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_merged_into_fk FOREIGN KEY (restaurant_id, merged_into) REFERENCES public.vendors(restaurant_id, id);


--
-- Name: vendors vendors_primary_category_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_primary_category_fkey FOREIGN KEY (primary_category) REFERENCES public.categories(code);


--
-- Name: vendors vendors_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vendors
    ADD CONSTRAINT vendors_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: wastage wastage_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wastage
    ADD CONSTRAINT wastage_item_id_fkey FOREIGN KEY (restaurant_id, item_id) REFERENCES public.items(restaurant_id, id);


--
-- Name: wastage wastage_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wastage
    ADD CONSTRAINT wastage_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: wastage wastage_reverses_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.wastage
    ADD CONSTRAINT wastage_reverses_id_fkey FOREIGN KEY (restaurant_id, reverses_id) REFERENCES public.wastage(restaurant_id, id);


--
-- Name: withholdings withholdings_account_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.withholdings
    ADD CONSTRAINT withholdings_account_id_fkey FOREIGN KEY (restaurant_id, account_id) REFERENCES public.money_accounts(restaurant_id, id);


--
-- Name: withholdings withholdings_restaurant_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.withholdings
    ADD CONSTRAINT withholdings_restaurant_id_fkey FOREIGN KEY (restaurant_id) REFERENCES public.restaurants(id);


--
-- Name: app_users; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_users ENABLE ROW LEVEL SECURITY;

--
-- Name: approval_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.approval_events ENABLE ROW LEVEL SECURITY;

--
-- Name: approval_requests; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.approval_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: attachments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.attachments ENABLE ROW LEVEL SECURITY;

--
-- Name: attendance; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.attendance ENABLE ROW LEVEL SECURITY;

--
-- Name: cash_vouchers; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.cash_vouchers ENABLE ROW LEVEL SECURITY;

--
-- Name: casual_labour; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.casual_labour ENABLE ROW LEVEL SECURITY;

--
-- Name: catering_events; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.catering_events ENABLE ROW LEVEL SECURITY;

--
-- Name: catering_expenses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.catering_expenses ENABLE ROW LEVEL SECURITY;

--
-- Name: contract_bills; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.contract_bills ENABLE ROW LEVEL SECURITY;

--
-- Name: course_targets; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.course_targets ENABLE ROW LEVEL SECURITY;

--
-- Name: day_closes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.day_closes ENABLE ROW LEVEL SECURITY;

--
-- Name: dish_cost_snapshots; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.dish_cost_snapshots ENABLE ROW LEVEL SECURITY;

--
-- Name: doc_sequences; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.doc_sequences ENABLE ROW LEVEL SECURITY;

--
-- Name: due_payments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.due_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: expense_category_kinds; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expense_category_kinds ENABLE ROW LEVEL SECURITY;

--
-- Name: expenses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

--
-- Name: indent_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.indent_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: indents; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.indents ENABLE ROW LEVEL SECURITY;

--
-- Name: issue_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.issue_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: issues; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.issues ENABLE ROW LEVEL SECURITY;

--
-- Name: items; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.items ENABLE ROW LEVEL SECURITY;

--
-- Name: kitchen_closing_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.kitchen_closing_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: kitchen_closings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.kitchen_closings ENABLE ROW LEVEL SECURITY;

--
-- Name: kitchen_wastage; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.kitchen_wastage ENABLE ROW LEVEL SECURITY;

--
-- Name: list_options; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.list_options ENABLE ROW LEVEL SECURITY;

--
-- Name: list_suggestions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.list_suggestions ENABLE ROW LEVEL SECURITY;

--
-- Name: meter_readings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.meter_readings ENABLE ROW LEVEL SECURITY;

--
-- Name: meters; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.meters ENABLE ROW LEVEL SECURITY;

--
-- Name: money_accounts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.money_accounts ENABLE ROW LEVEL SECURITY;

--
-- Name: non_revenue; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.non_revenue ENABLE ROW LEVEL SECURITY;

--
-- Name: off_book_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.off_book_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: off_book_orders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.off_book_orders ENABLE ROW LEVEL SECURITY;

--
-- Name: other_income; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.other_income ENABLE ROW LEVEL SECURITY;

--
-- Name: partner_settlements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.partner_settlements ENABLE ROW LEVEL SECURITY;

--
-- Name: partners; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.partners ENABLE ROW LEVEL SECURITY;

--
-- Name: payments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;

--
-- Name: payroll_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payroll_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: payroll_runs; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.payroll_runs ENABLE ROW LEVEL SECURITY;

--
-- Name: period_closes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.period_closes ENABLE ROW LEVEL SECURITY;

--
-- Name: pos_fetches; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pos_fetches ENABLE ROW LEVEL SECURITY;

--
-- Name: pos_item_map; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pos_item_map ENABLE ROW LEVEL SECURITY;

--
-- Name: pos_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pos_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: pos_orders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.pos_orders ENABLE ROW LEVEL SECURITY;

--
-- Name: productions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.productions ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_line_shorts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_line_shorts ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_order_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_order_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: purchase_orders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;

--
-- Name: purchases; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.purchases ENABLE ROW LEVEL SECURITY;

--
-- Name: queries; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.queries ENABLE ROW LEVEL SECURITY;

--
-- Name: recipe_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipe_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: recipes; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.recipes ENABLE ROW LEVEL SECURITY;

--
-- Name: reconciliation_matches; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reconciliation_matches ENABLE ROW LEVEL SECURITY;

--
-- Name: restaurants; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.restaurants ENABLE ROW LEVEL SECURITY;

--
-- Name: return_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.return_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: returns; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.returns ENABLE ROW LEVEL SECURITY;

--
-- Name: sections; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.sections ENABLE ROW LEVEL SECURITY;

--
-- Name: settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.settings ENABLE ROW LEVEL SECURITY;

--
-- Name: settlement_deductions; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.settlement_deductions ENABLE ROW LEVEL SECURITY;

--
-- Name: staff; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.staff ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_advances; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.staff_advances ENABLE ROW LEVEL SECURITY;

--
-- Name: staff_fund_movements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.staff_fund_movements ENABLE ROW LEVEL SECURITY;

--
-- Name: statement_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.statement_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: statements; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.statements ENABLE ROW LEVEL SECURITY;

--
-- Name: stock_adjustments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_adjustments ENABLE ROW LEVEL SECURITY;

--
-- Name: stock_count_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_count_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: stock_counts; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.stock_counts ENABLE ROW LEVEL SECURITY;

--
-- Name: storage_locations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.storage_locations ENABLE ROW LEVEL SECURITY;

--
-- Name: app_users tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.app_users USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: approval_events tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.approval_events USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: approval_requests tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.approval_requests USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: attachments tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.attachments USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: attendance tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.attendance USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: cash_vouchers tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.cash_vouchers USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: casual_labour tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.casual_labour USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: catering_events tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.catering_events USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: catering_expenses tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.catering_expenses USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: contract_bills tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.contract_bills USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: course_targets tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.course_targets USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: day_closes tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.day_closes USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: dish_cost_snapshots tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.dish_cost_snapshots USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: doc_sequences tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.doc_sequences USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: due_payments tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.due_payments USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: expense_category_kinds tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.expense_category_kinds USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: expenses tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.expenses USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: indent_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.indent_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: indents tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.indents USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: issue_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.issue_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: issues tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.issues USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: items tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.items USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: kitchen_closing_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.kitchen_closing_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: kitchen_closings tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.kitchen_closings USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: kitchen_wastage tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.kitchen_wastage USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: list_options tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.list_options USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: list_suggestions tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.list_suggestions USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: meter_readings tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.meter_readings USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: meters tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.meters USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: money_accounts tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.money_accounts USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: non_revenue tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.non_revenue USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: off_book_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.off_book_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: off_book_orders tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.off_book_orders USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: other_income tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.other_income USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: partner_settlements tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.partner_settlements USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: partners tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.partners USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: payments tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.payments USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: payroll_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.payroll_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: payroll_runs tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.payroll_runs USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: period_closes tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.period_closes USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: pos_fetches tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.pos_fetches USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: pos_item_map tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.pos_item_map USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: pos_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.pos_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: pos_orders tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.pos_orders USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: productions tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.productions USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: purchase_line_shorts tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.purchase_line_shorts USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: purchase_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.purchase_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: purchase_order_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.purchase_order_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: purchase_orders tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.purchase_orders USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: purchases tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.purchases USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: queries tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.queries USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: recipe_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.recipe_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: recipes tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.recipes USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: reconciliation_matches tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.reconciliation_matches USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: restaurants tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.restaurants USING ((id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: return_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.return_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: returns tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.returns USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: sections tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.sections USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: settings tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.settings USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: settlement_deductions tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.settlement_deductions USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: staff tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.staff USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: staff_advances tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.staff_advances USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: staff_fund_movements tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.staff_fund_movements USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: statement_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.statement_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: statements tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.statements USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: stock_adjustments tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.stock_adjustments USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: stock_count_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.stock_count_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: stock_counts tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.stock_counts USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: storage_locations tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.storage_locations USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: vendor_return_lines tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.vendor_return_lines USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: vendor_returns tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.vendor_returns USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: vendors tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.vendors USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: wastage tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.wastage USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: withholdings tenant_isolation; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY tenant_isolation ON public.withholdings USING ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid)) WITH CHECK ((restaurant_id = (current_setting('app.restaurant_id'::text, true))::uuid));


--
-- Name: vendor_return_lines; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vendor_return_lines ENABLE ROW LEVEL SECURITY;

--
-- Name: vendor_returns; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vendor_returns ENABLE ROW LEVEL SECURITY;

--
-- Name: vendors; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.vendors ENABLE ROW LEVEL SECURITY;

--
-- Name: wastage; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.wastage ENABLE ROW LEVEL SECURITY;

--
-- Name: withholdings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.withholdings ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO postgres;
GRANT USAGE ON SCHEMA public TO service_role;
GRANT USAGE ON SCHEMA public TO kb_app;


--
-- Name: FUNCTION gbtreekey16_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey16_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey16_out(extensions.gbtreekey16); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey16_out(extensions.gbtreekey16) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey2_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey2_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey2_out(extensions.gbtreekey2); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey2_out(extensions.gbtreekey2) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey32_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey32_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey32_out(extensions.gbtreekey32); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey32_out(extensions.gbtreekey32) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey4_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey4_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey4_out(extensions.gbtreekey4); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey4_out(extensions.gbtreekey4) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey8_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey8_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey8_out(extensions.gbtreekey8); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey8_out(extensions.gbtreekey8) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey_var_in(cstring); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey_var_in(cstring) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbtreekey_var_out(extensions.gbtreekey_var); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbtreekey_var_out(extensions.gbtreekey_var) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION armor(bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.armor(bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.armor(bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.armor(bytea) TO dashboard_user;


--
-- Name: FUNCTION armor(bytea, text[], text[]); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.armor(bytea, text[], text[]) FROM postgres;
GRANT ALL ON FUNCTION extensions.armor(bytea, text[], text[]) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.armor(bytea, text[], text[]) TO dashboard_user;


--
-- Name: FUNCTION cash_dist(money, money); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.cash_dist(money, money) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION crypt(text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.crypt(text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.crypt(text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.crypt(text, text) TO dashboard_user;


--
-- Name: FUNCTION date_dist(date, date); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.date_dist(date, date) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION dearmor(text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.dearmor(text) FROM postgres;
GRANT ALL ON FUNCTION extensions.dearmor(text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.dearmor(text) TO dashboard_user;


--
-- Name: FUNCTION decrypt(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.decrypt(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.decrypt(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.decrypt(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION decrypt_iv(bytea, bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.decrypt_iv(bytea, bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.decrypt_iv(bytea, bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.decrypt_iv(bytea, bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION digest(bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.digest(bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.digest(bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.digest(bytea, text) TO dashboard_user;


--
-- Name: FUNCTION digest(text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.digest(text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.digest(text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.digest(text, text) TO dashboard_user;


--
-- Name: FUNCTION encrypt(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.encrypt(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.encrypt(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.encrypt(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION encrypt_iv(bytea, bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.encrypt_iv(bytea, bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.encrypt_iv(bytea, bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.encrypt_iv(bytea, bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION float4_dist(real, real); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.float4_dist(real, real) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION float8_dist(double precision, double precision); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.float8_dist(double precision, double precision) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_consistent(internal, bit, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_consistent(internal, bit, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bit_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bit_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_consistent(internal, boolean, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_consistent(internal, boolean, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_same(extensions.gbtreekey2, extensions.gbtreekey2, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_same(extensions.gbtreekey2, extensions.gbtreekey2, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bool_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bool_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bpchar_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bpchar_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bpchar_consistent(internal, character, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bpchar_consistent(internal, character, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_consistent(internal, bytea, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_consistent(internal, bytea, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_bytea_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_bytea_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_consistent(internal, money, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_consistent(internal, money, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_distance(internal, money, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_distance(internal, money, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_cash_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_cash_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_consistent(internal, date, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_consistent(internal, date, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_distance(internal, date, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_distance(internal, date, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_same(extensions.gbtreekey8, extensions.gbtreekey8, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_same(extensions.gbtreekey8, extensions.gbtreekey8, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_date_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_date_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_decompress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_decompress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_consistent(internal, anyenum, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_consistent(internal, anyenum, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_same(extensions.gbtreekey8, extensions.gbtreekey8, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_same(extensions.gbtreekey8, extensions.gbtreekey8, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_enum_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_enum_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_consistent(internal, real, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_consistent(internal, real, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_distance(internal, real, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_distance(internal, real, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_same(extensions.gbtreekey8, extensions.gbtreekey8, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_same(extensions.gbtreekey8, extensions.gbtreekey8, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float4_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float4_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_consistent(internal, double precision, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_consistent(internal, double precision, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_distance(internal, double precision, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_distance(internal, double precision, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_float8_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_float8_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_consistent(internal, inet, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_consistent(internal, inet, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_inet_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_inet_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_consistent(internal, smallint, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_consistent(internal, smallint, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_distance(internal, smallint, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_distance(internal, smallint, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_same(extensions.gbtreekey4, extensions.gbtreekey4, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_same(extensions.gbtreekey4, extensions.gbtreekey4, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int2_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int2_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_consistent(internal, integer, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_consistent(internal, integer, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_distance(internal, integer, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_distance(internal, integer, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_same(extensions.gbtreekey8, extensions.gbtreekey8, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_same(extensions.gbtreekey8, extensions.gbtreekey8, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int4_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int4_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_consistent(internal, bigint, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_consistent(internal, bigint, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_distance(internal, bigint, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_distance(internal, bigint, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_int8_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_int8_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_consistent(internal, interval, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_consistent(internal, interval, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_decompress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_decompress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_distance(internal, interval, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_distance(internal, interval, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_same(extensions.gbtreekey32, extensions.gbtreekey32, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_same(extensions.gbtreekey32, extensions.gbtreekey32, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_intv_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_intv_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_consistent(internal, macaddr8, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_consistent(internal, macaddr8, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad8_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad8_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_consistent(internal, macaddr, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_consistent(internal, macaddr, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_macad_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_macad_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_consistent(internal, numeric, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_consistent(internal, numeric, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_numeric_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_numeric_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_consistent(internal, oid, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_consistent(internal, oid, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_distance(internal, oid, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_distance(internal, oid, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_same(extensions.gbtreekey8, extensions.gbtreekey8, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_same(extensions.gbtreekey8, extensions.gbtreekey8, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_oid_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_oid_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_consistent(internal, text, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_consistent(internal, text, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_same(extensions.gbtreekey_var, extensions.gbtreekey_var, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_text_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_text_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_consistent(internal, time without time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_consistent(internal, time without time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_distance(internal, time without time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_distance(internal, time without time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_time_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_time_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_timetz_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_timetz_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_timetz_consistent(internal, time with time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_timetz_consistent(internal, time with time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_consistent(internal, timestamp without time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_consistent(internal, timestamp without time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_distance(internal, timestamp without time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_distance(internal, timestamp without time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_same(extensions.gbtreekey16, extensions.gbtreekey16, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_same(extensions.gbtreekey16, extensions.gbtreekey16, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_ts_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_ts_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_tstz_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_tstz_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_tstz_consistent(internal, timestamp with time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_tstz_consistent(internal, timestamp with time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_tstz_distance(internal, timestamp with time zone, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_tstz_distance(internal, timestamp with time zone, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_compress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_compress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_consistent(internal, uuid, smallint, oid, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_consistent(internal, uuid, smallint, oid, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_penalty(internal, internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_penalty(internal, internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_picksplit(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_picksplit(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_same(extensions.gbtreekey32, extensions.gbtreekey32, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_same(extensions.gbtreekey32, extensions.gbtreekey32, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_uuid_union(internal, internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_uuid_union(internal, internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_var_decompress(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_var_decompress(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gbt_var_fetch(internal); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.gbt_var_fetch(internal) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION gen_random_bytes(integer); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.gen_random_bytes(integer) FROM postgres;
GRANT ALL ON FUNCTION extensions.gen_random_bytes(integer) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.gen_random_bytes(integer) TO dashboard_user;


--
-- Name: FUNCTION gen_random_uuid(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.gen_random_uuid() FROM postgres;
GRANT ALL ON FUNCTION extensions.gen_random_uuid() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.gen_random_uuid() TO dashboard_user;


--
-- Name: FUNCTION gen_salt(text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.gen_salt(text) FROM postgres;
GRANT ALL ON FUNCTION extensions.gen_salt(text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.gen_salt(text) TO dashboard_user;


--
-- Name: FUNCTION gen_salt(text, integer); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.gen_salt(text, integer) FROM postgres;
GRANT ALL ON FUNCTION extensions.gen_salt(text, integer) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.gen_salt(text, integer) TO dashboard_user;


--
-- Name: FUNCTION hmac(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.hmac(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.hmac(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.hmac(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION hmac(text, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.hmac(text, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.hmac(text, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.hmac(text, text, text) TO dashboard_user;


--
-- Name: FUNCTION int2_dist(smallint, smallint); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.int2_dist(smallint, smallint) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION int4_dist(integer, integer); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.int4_dist(integer, integer) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION int8_dist(bigint, bigint); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.int8_dist(bigint, bigint) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION interval_dist(interval, interval); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.interval_dist(interval, interval) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION oid_dist(oid, oid); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.oid_dist(oid, oid) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION pg_stat_statements(showtext boolean, OUT userid oid, OUT dbid oid, OUT toplevel boolean, OUT queryid bigint, OUT query text, OUT plans bigint, OUT total_plan_time double precision, OUT min_plan_time double precision, OUT max_plan_time double precision, OUT mean_plan_time double precision, OUT stddev_plan_time double precision, OUT calls bigint, OUT total_exec_time double precision, OUT min_exec_time double precision, OUT max_exec_time double precision, OUT mean_exec_time double precision, OUT stddev_exec_time double precision, OUT rows bigint, OUT shared_blks_hit bigint, OUT shared_blks_read bigint, OUT shared_blks_dirtied bigint, OUT shared_blks_written bigint, OUT local_blks_hit bigint, OUT local_blks_read bigint, OUT local_blks_dirtied bigint, OUT local_blks_written bigint, OUT temp_blks_read bigint, OUT temp_blks_written bigint, OUT shared_blk_read_time double precision, OUT shared_blk_write_time double precision, OUT local_blk_read_time double precision, OUT local_blk_write_time double precision, OUT temp_blk_read_time double precision, OUT temp_blk_write_time double precision, OUT wal_records bigint, OUT wal_fpi bigint, OUT wal_bytes numeric, OUT jit_functions bigint, OUT jit_generation_time double precision, OUT jit_inlining_count bigint, OUT jit_inlining_time double precision, OUT jit_optimization_count bigint, OUT jit_optimization_time double precision, OUT jit_emission_count bigint, OUT jit_emission_time double precision, OUT jit_deform_count bigint, OUT jit_deform_time double precision, OUT stats_since timestamp with time zone, OUT minmax_stats_since timestamp with time zone); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pg_stat_statements(showtext boolean, OUT userid oid, OUT dbid oid, OUT toplevel boolean, OUT queryid bigint, OUT query text, OUT plans bigint, OUT total_plan_time double precision, OUT min_plan_time double precision, OUT max_plan_time double precision, OUT mean_plan_time double precision, OUT stddev_plan_time double precision, OUT calls bigint, OUT total_exec_time double precision, OUT min_exec_time double precision, OUT max_exec_time double precision, OUT mean_exec_time double precision, OUT stddev_exec_time double precision, OUT rows bigint, OUT shared_blks_hit bigint, OUT shared_blks_read bigint, OUT shared_blks_dirtied bigint, OUT shared_blks_written bigint, OUT local_blks_hit bigint, OUT local_blks_read bigint, OUT local_blks_dirtied bigint, OUT local_blks_written bigint, OUT temp_blks_read bigint, OUT temp_blks_written bigint, OUT shared_blk_read_time double precision, OUT shared_blk_write_time double precision, OUT local_blk_read_time double precision, OUT local_blk_write_time double precision, OUT temp_blk_read_time double precision, OUT temp_blk_write_time double precision, OUT wal_records bigint, OUT wal_fpi bigint, OUT wal_bytes numeric, OUT jit_functions bigint, OUT jit_generation_time double precision, OUT jit_inlining_count bigint, OUT jit_inlining_time double precision, OUT jit_optimization_count bigint, OUT jit_optimization_time double precision, OUT jit_emission_count bigint, OUT jit_emission_time double precision, OUT jit_deform_count bigint, OUT jit_deform_time double precision, OUT stats_since timestamp with time zone, OUT minmax_stats_since timestamp with time zone) FROM postgres;
GRANT ALL ON FUNCTION extensions.pg_stat_statements(showtext boolean, OUT userid oid, OUT dbid oid, OUT toplevel boolean, OUT queryid bigint, OUT query text, OUT plans bigint, OUT total_plan_time double precision, OUT min_plan_time double precision, OUT max_plan_time double precision, OUT mean_plan_time double precision, OUT stddev_plan_time double precision, OUT calls bigint, OUT total_exec_time double precision, OUT min_exec_time double precision, OUT max_exec_time double precision, OUT mean_exec_time double precision, OUT stddev_exec_time double precision, OUT rows bigint, OUT shared_blks_hit bigint, OUT shared_blks_read bigint, OUT shared_blks_dirtied bigint, OUT shared_blks_written bigint, OUT local_blks_hit bigint, OUT local_blks_read bigint, OUT local_blks_dirtied bigint, OUT local_blks_written bigint, OUT temp_blks_read bigint, OUT temp_blks_written bigint, OUT shared_blk_read_time double precision, OUT shared_blk_write_time double precision, OUT local_blk_read_time double precision, OUT local_blk_write_time double precision, OUT temp_blk_read_time double precision, OUT temp_blk_write_time double precision, OUT wal_records bigint, OUT wal_fpi bigint, OUT wal_bytes numeric, OUT jit_functions bigint, OUT jit_generation_time double precision, OUT jit_inlining_count bigint, OUT jit_inlining_time double precision, OUT jit_optimization_count bigint, OUT jit_optimization_time double precision, OUT jit_emission_count bigint, OUT jit_emission_time double precision, OUT jit_deform_count bigint, OUT jit_deform_time double precision, OUT stats_since timestamp with time zone, OUT minmax_stats_since timestamp with time zone) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pg_stat_statements(showtext boolean, OUT userid oid, OUT dbid oid, OUT toplevel boolean, OUT queryid bigint, OUT query text, OUT plans bigint, OUT total_plan_time double precision, OUT min_plan_time double precision, OUT max_plan_time double precision, OUT mean_plan_time double precision, OUT stddev_plan_time double precision, OUT calls bigint, OUT total_exec_time double precision, OUT min_exec_time double precision, OUT max_exec_time double precision, OUT mean_exec_time double precision, OUT stddev_exec_time double precision, OUT rows bigint, OUT shared_blks_hit bigint, OUT shared_blks_read bigint, OUT shared_blks_dirtied bigint, OUT shared_blks_written bigint, OUT local_blks_hit bigint, OUT local_blks_read bigint, OUT local_blks_dirtied bigint, OUT local_blks_written bigint, OUT temp_blks_read bigint, OUT temp_blks_written bigint, OUT shared_blk_read_time double precision, OUT shared_blk_write_time double precision, OUT local_blk_read_time double precision, OUT local_blk_write_time double precision, OUT temp_blk_read_time double precision, OUT temp_blk_write_time double precision, OUT wal_records bigint, OUT wal_fpi bigint, OUT wal_bytes numeric, OUT jit_functions bigint, OUT jit_generation_time double precision, OUT jit_inlining_count bigint, OUT jit_inlining_time double precision, OUT jit_optimization_count bigint, OUT jit_optimization_time double precision, OUT jit_emission_count bigint, OUT jit_emission_time double precision, OUT jit_deform_count bigint, OUT jit_deform_time double precision, OUT stats_since timestamp with time zone, OUT minmax_stats_since timestamp with time zone) TO dashboard_user;


--
-- Name: FUNCTION pg_stat_statements_info(OUT dealloc bigint, OUT stats_reset timestamp with time zone); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pg_stat_statements_info(OUT dealloc bigint, OUT stats_reset timestamp with time zone) FROM postgres;
GRANT ALL ON FUNCTION extensions.pg_stat_statements_info(OUT dealloc bigint, OUT stats_reset timestamp with time zone) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pg_stat_statements_info(OUT dealloc bigint, OUT stats_reset timestamp with time zone) TO dashboard_user;


--
-- Name: FUNCTION pg_stat_statements_reset(userid oid, dbid oid, queryid bigint, minmax_only boolean); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pg_stat_statements_reset(userid oid, dbid oid, queryid bigint, minmax_only boolean) FROM postgres;
GRANT ALL ON FUNCTION extensions.pg_stat_statements_reset(userid oid, dbid oid, queryid bigint, minmax_only boolean) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pg_stat_statements_reset(userid oid, dbid oid, queryid bigint, minmax_only boolean) TO dashboard_user;


--
-- Name: FUNCTION pgp_armor_headers(text, OUT key text, OUT value text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_armor_headers(text, OUT key text, OUT value text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_armor_headers(text, OUT key text, OUT value text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_armor_headers(text, OUT key text, OUT value text) TO dashboard_user;


--
-- Name: FUNCTION pgp_key_id(bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_key_id(bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_key_id(bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_key_id(bytea) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt(bytea, bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt(bytea, bytea, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt(bytea, bytea, text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt_bytea(bytea, bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt_bytea(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_decrypt_bytea(bytea, bytea, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_decrypt_bytea(bytea, bytea, text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_encrypt(text, bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_encrypt(text, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt(text, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_encrypt_bytea(bytea, bytea); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea) TO dashboard_user;


--
-- Name: FUNCTION pgp_pub_encrypt_bytea(bytea, bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_pub_encrypt_bytea(bytea, bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_decrypt(bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_decrypt(bytea, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt(bytea, text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_decrypt_bytea(bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_decrypt_bytea(bytea, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_decrypt_bytea(bytea, text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_encrypt(text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_encrypt(text, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt(text, text, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_encrypt_bytea(bytea, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text) TO dashboard_user;


--
-- Name: FUNCTION pgp_sym_encrypt_bytea(bytea, text, text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text, text) FROM postgres;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text, text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.pgp_sym_encrypt_bytea(bytea, text, text) TO dashboard_user;


--
-- Name: FUNCTION time_dist(time without time zone, time without time zone); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.time_dist(time without time zone, time without time zone) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION ts_dist(timestamp without time zone, timestamp without time zone); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.ts_dist(timestamp without time zone, timestamp without time zone) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION tstz_dist(timestamp with time zone, timestamp with time zone); Type: ACL; Schema: extensions; Owner: -
--

GRANT ALL ON FUNCTION extensions.tstz_dist(timestamp with time zone, timestamp with time zone) TO postgres WITH GRANT OPTION;


--
-- Name: FUNCTION uuid_generate_v1(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_generate_v1() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_generate_v1() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_generate_v1() TO dashboard_user;


--
-- Name: FUNCTION uuid_generate_v1mc(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_generate_v1mc() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_generate_v1mc() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_generate_v1mc() TO dashboard_user;


--
-- Name: FUNCTION uuid_generate_v3(namespace uuid, name text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_generate_v3(namespace uuid, name text) FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_generate_v3(namespace uuid, name text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_generate_v3(namespace uuid, name text) TO dashboard_user;


--
-- Name: FUNCTION uuid_generate_v4(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_generate_v4() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_generate_v4() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_generate_v4() TO dashboard_user;


--
-- Name: FUNCTION uuid_generate_v5(namespace uuid, name text); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_generate_v5(namespace uuid, name text) FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_generate_v5(namespace uuid, name text) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_generate_v5(namespace uuid, name text) TO dashboard_user;


--
-- Name: FUNCTION uuid_nil(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_nil() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_nil() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_nil() TO dashboard_user;


--
-- Name: FUNCTION uuid_ns_dns(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_ns_dns() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_ns_dns() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_ns_dns() TO dashboard_user;


--
-- Name: FUNCTION uuid_ns_oid(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_ns_oid() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_ns_oid() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_ns_oid() TO dashboard_user;


--
-- Name: FUNCTION uuid_ns_url(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_ns_url() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_ns_url() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_ns_url() TO dashboard_user;


--
-- Name: FUNCTION uuid_ns_x500(); Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON FUNCTION extensions.uuid_ns_x500() FROM postgres;
GRANT ALL ON FUNCTION extensions.uuid_ns_x500() TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION extensions.uuid_ns_x500() TO dashboard_user;


--
-- Name: FUNCTION business_date(p_at timestamp with time zone); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.business_date(p_at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION public.business_date(p_at timestamp with time zone) TO kb_app;


--
-- Name: FUNCTION merge_items(p_from uuid, p_to uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.merge_items(p_from uuid, p_to uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.merge_items(p_from uuid, p_to uuid) TO kb_app;


--
-- Name: FUNCTION merge_recipes(p_from uuid, p_to uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.merge_recipes(p_from uuid, p_to uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.merge_recipes(p_from uuid, p_to uuid) TO kb_app;


--
-- Name: FUNCTION merge_vendors(p_from uuid, p_to uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.merge_vendors(p_from uuid, p_to uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.merge_vendors(p_from uuid, p_to uuid) TO kb_app;


--
-- Name: FUNCTION next_doc_no(p_restaurant uuid, p_type text, p_fy text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.next_doc_no(p_restaurant uuid, p_type text, p_fy text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.next_doc_no(p_restaurant uuid, p_type text, p_fy text) TO kb_app;


--
-- Name: FUNCTION reference_counts(p_table text, p_id uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.reference_counts(p_table text, p_id uuid) TO kb_app;


--
-- Name: FUNCTION standard_hours_per_day(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.standard_hours_per_day() FROM PUBLIC;
GRANT ALL ON FUNCTION public.standard_hours_per_day() TO kb_app;


--
-- Name: FUNCTION tenant_for_username(p_username text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.tenant_for_username(p_username text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.tenant_for_username(p_username text) TO kb_app;


--
-- Name: FUNCTION _crypto_aead_det_decrypt(message bytea, additional bytea, key_id bigint, context bytea, nonce bytea); Type: ACL; Schema: vault; Owner: -
--

GRANT ALL ON FUNCTION vault._crypto_aead_det_decrypt(message bytea, additional bytea, key_id bigint, context bytea, nonce bytea) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION vault._crypto_aead_det_decrypt(message bytea, additional bytea, key_id bigint, context bytea, nonce bytea) TO service_role;


--
-- Name: FUNCTION create_secret(new_secret text, new_name text, new_description text, new_key_id uuid); Type: ACL; Schema: vault; Owner: -
--

GRANT ALL ON FUNCTION vault.create_secret(new_secret text, new_name text, new_description text, new_key_id uuid) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION vault.create_secret(new_secret text, new_name text, new_description text, new_key_id uuid) TO service_role;


--
-- Name: FUNCTION update_secret(secret_id uuid, new_secret text, new_name text, new_description text, new_key_id uuid); Type: ACL; Schema: vault; Owner: -
--

GRANT ALL ON FUNCTION vault.update_secret(secret_id uuid, new_secret text, new_name text, new_description text, new_key_id uuid) TO postgres WITH GRANT OPTION;
GRANT ALL ON FUNCTION vault.update_secret(secret_id uuid, new_secret text, new_name text, new_description text, new_key_id uuid) TO service_role;


--
-- Name: TABLE pg_stat_statements; Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON TABLE extensions.pg_stat_statements FROM postgres;
GRANT ALL ON TABLE extensions.pg_stat_statements TO postgres WITH GRANT OPTION;
GRANT ALL ON TABLE extensions.pg_stat_statements TO dashboard_user;


--
-- Name: TABLE pg_stat_statements_info; Type: ACL; Schema: extensions; Owner: -
--

REVOKE ALL ON TABLE extensions.pg_stat_statements_info FROM postgres;
GRANT ALL ON TABLE extensions.pg_stat_statements_info TO postgres WITH GRANT OPTION;
GRANT ALL ON TABLE extensions.pg_stat_statements_info TO dashboard_user;


--
-- Name: TABLE cash_vouchers; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.cash_vouchers TO kb_app;


--
-- Name: COLUMN cash_vouchers.is_casual_labour; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT(is_casual_labour),INSERT(is_casual_labour) ON TABLE public.cash_vouchers TO kb_app;


--
-- Name: COLUMN cash_vouchers.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.cash_vouchers TO kb_app;


--
-- Name: COLUMN cash_vouchers.staff_advance_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(staff_advance_id) ON TABLE public.cash_vouchers TO kb_app;


--
-- Name: TABLE casual_labour; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.casual_labour TO kb_app;


--
-- Name: COLUMN casual_labour.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.casual_labour TO kb_app;


--
-- Name: TABLE contract_bills; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.contract_bills TO kb_app;


--
-- Name: COLUMN contract_bills.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.contract_bills TO kb_app;


--
-- Name: TABLE day_closes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.day_closes TO kb_app;


--
-- Name: COLUMN day_closes.bank_account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(bank_account_id) ON TABLE public.day_closes TO kb_app;


--
-- Name: TABLE day_close_current; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.day_close_current TO kb_app;


--
-- Name: TABLE expenses; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.expenses TO kb_app;


--
-- Name: COLUMN expenses.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.expenses TO kb_app;


--
-- Name: TABLE money_accounts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.identifier; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(identifier) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.opening_balance; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(opening_balance) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.opening_date; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(opening_date) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.sort_order; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sort_order) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.money_accounts TO kb_app;


--
-- Name: COLUMN money_accounts.is_till; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(is_till) ON TABLE public.money_accounts TO kb_app;


--
-- Name: TABLE other_income; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.other_income TO kb_app;


--
-- Name: COLUMN other_income.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.other_income TO kb_app;


--
-- Name: TABLE partner_settlements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.partner_settlements TO kb_app;


--
-- Name: COLUMN partner_settlements.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.partner_settlements TO kb_app;


--
-- Name: TABLE payments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.payments TO kb_app;


--
-- Name: COLUMN payments.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.payments TO kb_app;


--
-- Name: TABLE payroll_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.payroll_lines TO kb_app;


--
-- Name: COLUMN payroll_lines.pay_mode; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pay_mode) ON TABLE public.payroll_lines TO kb_app;


--
-- Name: COLUMN payroll_lines.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.payroll_lines TO kb_app;


--
-- Name: COLUMN payroll_lines.paid_on; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(paid_on) ON TABLE public.payroll_lines TO kb_app;


--
-- Name: COLUMN payroll_lines.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.payroll_lines TO kb_app;


--
-- Name: COLUMN payroll_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.payroll_lines TO kb_app;


--
-- Name: TABLE payroll_runs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.payroll_runs TO kb_app;


--
-- Name: COLUMN payroll_runs.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.payroll_runs TO kb_app;


--
-- Name: COLUMN payroll_runs.approved_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(approved_by) ON TABLE public.payroll_runs TO kb_app;


--
-- Name: COLUMN payroll_runs.approved_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(approved_at) ON TABLE public.payroll_runs TO kb_app;


--
-- Name: COLUMN payroll_runs.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.payroll_runs TO kb_app;


--
-- Name: TABLE staff; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.designation; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(designation) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.section_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(section_id) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.grade; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(grade) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.employment_type; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(employment_type) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.base_salary; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(base_salary) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.pay_mode; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pay_mode) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.joined; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(joined) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.left_date; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(left_date) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.reports_to; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(reports_to) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.bank_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(bank_name) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.account_no; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_no) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.ifsc; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(ifsc) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.upi_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(upi_id) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.pan; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pan) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.uan; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(uan) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.pf_number; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pf_number) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.esic_number; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(esic_number) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.dob; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(dob) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.gender; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(gender) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.emergency_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(emergency_name) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.emergency_phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(emergency_phone) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.emergency_relation; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(emergency_relation) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.address; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address) ON TABLE public.staff TO kb_app;


--
-- Name: COLUMN staff.aadhaar; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(aadhaar) ON TABLE public.staff TO kb_app;


--
-- Name: TABLE staff_advances; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.staff_advances TO kb_app;


--
-- Name: COLUMN staff_advances.instalment; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(instalment),UPDATE(instalment) ON TABLE public.staff_advances TO kb_app;


--
-- Name: COLUMN staff_advances.expected_end; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(expected_end),UPDATE(expected_end) ON TABLE public.staff_advances TO kb_app;


--
-- Name: COLUMN staff_advances.approved_request_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(approved_request_id) ON TABLE public.staff_advances TO kb_app;


--
-- Name: TABLE staff_fund_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.staff_fund_movements TO kb_app;


--
-- Name: TABLE vendors; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.supplies; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(supplies) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.gstin; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(gstin) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.payment_terms; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(payment_terms) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.nature_of_supply; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(nature_of_supply) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.contact_person; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(contact_person) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.alt_phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(alt_phone) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.email; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(email) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.address; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.opening_balance; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(opening_balance) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.bank_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(bank_name) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.account_no; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_no) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.ifsc; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(ifsc) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.upi_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(upi_id) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.notes; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(notes) ON TABLE public.vendors TO kb_app;


--
-- Name: COLUMN vendors.merged_into; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(merged_into) ON TABLE public.vendors TO kb_app;


--
-- Name: TABLE withholdings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.withholdings TO kb_app;


--
-- Name: COLUMN withholdings.deposited_on; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(deposited_on) ON TABLE public.withholdings TO kb_app;


--
-- Name: COLUMN withholdings.challan_ref; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(challan_ref) ON TABLE public.withholdings TO kb_app;


--
-- Name: COLUMN withholdings.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.withholdings TO kb_app;


--
-- Name: COLUMN withholdings.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.withholdings TO kb_app;


--
-- Name: TABLE money_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.money_movements TO kb_app;


--
-- Name: TABLE account_balances; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.account_balances TO kb_app;


--
-- Name: TABLE attendance; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.attendance TO kb_app;


--
-- Name: COLUMN attendance.extra_hours; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(extra_hours) ON TABLE public.attendance TO kb_app;


--
-- Name: TABLE due_payments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.due_payments TO kb_app;


--
-- Name: TABLE indents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.indents TO kb_app;


--
-- Name: COLUMN indents.indent_date; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(indent_date) ON TABLE public.indents TO kb_app;


--
-- Name: COLUMN indents.section_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(section_id) ON TABLE public.indents TO kb_app;


--
-- Name: COLUMN indents.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.indents TO kb_app;


--
-- Name: COLUMN indents.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.indents TO kb_app;


--
-- Name: COLUMN indents.session; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(session) ON TABLE public.indents TO kb_app;


--
-- Name: TABLE issues; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.issues TO kb_app;


--
-- Name: TABLE kitchen_closings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.kitchen_closings TO kb_app;


--
-- Name: TABLE kitchen_wastage; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.kitchen_wastage TO kb_app;


--
-- Name: TABLE non_revenue; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.non_revenue TO kb_app;


--
-- Name: TABLE off_book_orders; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.off_book_orders TO kb_app;


--
-- Name: COLUMN off_book_orders.account_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(account_id) ON TABLE public.off_book_orders TO kb_app;


--
-- Name: TABLE productions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.productions TO kb_app;


--
-- Name: TABLE purchases; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.purchases TO kb_app;


--
-- Name: COLUMN purchases.purchase_order_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(purchase_order_id) ON TABLE public.purchases TO kb_app;


--
-- Name: TABLE returns; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.returns TO kb_app;


--
-- Name: TABLE stock_counts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.stock_counts TO kb_app;


--
-- Name: COLUMN stock_counts.accepted_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(accepted_at) ON TABLE public.stock_counts TO kb_app;


--
-- Name: COLUMN stock_counts.accepted_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(accepted_by) ON TABLE public.stock_counts TO kb_app;


--
-- Name: TABLE wastage; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.wastage TO kb_app;


--
-- Name: TABLE activity_log; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.activity_log TO kb_app;


--
-- Name: TABLE staff_owes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.staff_owes TO kb_app;


--
-- Name: TABLE vendor_return_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.vendor_return_lines TO kb_app;


--
-- Name: COLUMN vendor_return_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.vendor_return_lines TO kb_app;


--
-- Name: COLUMN vendor_return_lines.reason; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(reason) ON TABLE public.vendor_return_lines TO kb_app;


--
-- Name: COLUMN vendor_return_lines.source_purchase_line_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(source_purchase_line_id) ON TABLE public.vendor_return_lines TO kb_app;


--
-- Name: TABLE vendor_returns; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.vendor_returns TO kb_app;


--
-- Name: COLUMN vendor_returns.credit_note_ref; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(credit_note_ref) ON TABLE public.vendor_returns TO kb_app;


--
-- Name: COLUMN vendor_returns.settled_against_purchase_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(settled_against_purchase_id) ON TABLE public.vendor_returns TO kb_app;


--
-- Name: COLUMN vendor_returns.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.vendor_returns TO kb_app;


--
-- Name: TABLE vendor_dues; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_dues TO kb_app;


--
-- Name: TABLE vendor_credit; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_credit TO kb_app;


--
-- Name: TABLE advances_ledger; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.advances_ledger TO kb_app;


--
-- Name: TABLE advances_outstanding; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.advances_outstanding TO kb_app;


--
-- Name: TABLE pos_fetches; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.pos_fetches TO kb_app;


--
-- Name: TABLE latest_fetches; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.latest_fetches TO kb_app;


--
-- Name: TABLE partners; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.partners TO kb_app;


--
-- Name: COLUMN partners.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.partners TO kb_app;


--
-- Name: COLUMN partners.kind; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(kind) ON TABLE public.partners TO kb_app;


--
-- Name: COLUMN partners.agreed_commission_pct; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(agreed_commission_pct) ON TABLE public.partners TO kb_app;


--
-- Name: COLUMN partners.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.partners TO kb_app;


--
-- Name: TABLE pos_orders; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.pos_orders TO kb_app;


--
-- Name: TABLE sales_current; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_current TO kb_app;


--
-- Name: TABLE aggregator_receivable; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.aggregator_receivable TO kb_app;


--
-- Name: TABLE app_users; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.app_users TO kb_app;


--
-- Name: COLUMN app_users.display_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(display_name) ON TABLE public.app_users TO kb_app;


--
-- Name: COLUMN app_users.role; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(role) ON TABLE public.app_users TO kb_app;


--
-- Name: COLUMN app_users.staff_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(staff_id) ON TABLE public.app_users TO kb_app;


--
-- Name: COLUMN app_users.password_hash; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(password_hash) ON TABLE public.app_users TO kb_app;


--
-- Name: COLUMN app_users.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.app_users TO kb_app;


--
-- Name: TABLE approval_events; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.approval_events TO kb_app;


--
-- Name: SEQUENCE approval_events_seq_seq; Type: ACL; Schema: public; Owner: -
--

GRANT USAGE ON SEQUENCE public.approval_events_seq_seq TO kb_app;


--
-- Name: TABLE approval_requests; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.decided_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(decided_by) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.decided_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(decided_at) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.decision_note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(decision_note) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.applied_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(applied_at) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.applied_result; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(applied_result) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.amount; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(amount) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.suggested_mode; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(suggested_mode),UPDATE(suggested_mode) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.routed_mode; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(routed_mode),UPDATE(routed_mode) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.routed_account_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(routed_account_id),UPDATE(routed_account_id) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.assigned_to; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(assigned_to),UPDATE(assigned_to) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.bills_from; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(bills_from),UPDATE(bills_from) ON TABLE public.approval_requests TO kb_app;


--
-- Name: COLUMN approval_requests.bills_to; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(bills_to),UPDATE(bills_to) ON TABLE public.approval_requests TO kb_app;


--
-- Name: TABLE attachments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.attachments TO kb_app;


--
-- Name: COLUMN attachments.caption; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(caption) ON TABLE public.attachments TO kb_app;


--
-- Name: TABLE attendance_current; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.attendance_current TO kb_app;


--
-- Name: SEQUENCE attendance_seq_seq; Type: ACL; Schema: public; Owner: -
--

GRANT USAGE ON SEQUENCE public.attendance_seq_seq TO kb_app;


--
-- Name: TABLE sections; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.sort_order; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sort_order) ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.codes_dishes; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(codes_dishes) ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.dept_kind; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(dept_kind) ON TABLE public.sections TO kb_app;


--
-- Name: COLUMN sections.receives_stock; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(receives_stock) ON TABLE public.sections TO kb_app;


--
-- Name: TABLE attendance_summary; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.attendance_summary TO kb_app;


--
-- Name: TABLE awaiting_me; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.awaiting_me TO kb_app;


--
-- Name: TABLE purchase_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.purchase_lines TO kb_app;


--
-- Name: COLUMN purchase_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.purchase_lines TO kb_app;


--
-- Name: COLUMN purchase_lines.expiry_date; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(expiry_date) ON TABLE public.purchase_lines TO kb_app;


--
-- Name: TABLE bills; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.bills TO kb_app;


--
-- Name: TABLE bills_outstanding; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.bills_outstanding TO kb_app;


--
-- Name: TABLE sales_by_day; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_by_day TO kb_app;


--
-- Name: TABLE missing_closes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.missing_closes TO kb_app;


--
-- Name: TABLE queries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.answer; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(answer) ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.answered_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(answered_by) ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.answered_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(answered_at) ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.resolved_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(resolved_by) ON TABLE public.queries TO kb_app;


--
-- Name: COLUMN queries.resolved_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(resolved_at) ON TABLE public.queries TO kb_app;


--
-- Name: TABLE open_queries; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.open_queries TO kb_app;


--
-- Name: TABLE restaurants; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.legal_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(legal_name) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.address_line1; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address_line1) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.address_line2; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address_line2) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.city; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(city) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.state; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(state) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.pincode; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pincode) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.email; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(email) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.gstin; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(gstin) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.fssai_number; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(fssai_number) ON TABLE public.restaurants TO kb_app;


--
-- Name: COLUMN restaurants.logo_url; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(logo_url) ON TABLE public.restaurants TO kb_app;


--
-- Name: TABLE books_completeness; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.books_completeness TO kb_app;


--
-- Name: TABLE business_day_disagreements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.business_day_disagreements TO kb_app;


--
-- Name: TABLE cash_handovers; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.cash_handovers TO kb_app;


--
-- Name: TABLE categories; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.categories TO kb_app;


--
-- Name: TABLE catering_events; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.customer; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(customer) ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.contact; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(contact) ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.covers; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(covers) ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.revenue_collected; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(revenue_collected) ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.payment_mode; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(payment_mode) ON TABLE public.catering_events TO kb_app;


--
-- Name: COLUMN catering_events.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.catering_events TO kb_app;


--
-- Name: TABLE catering_expenses; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.catering_expenses TO kb_app;


--
-- Name: COLUMN catering_expenses.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.catering_expenses TO kb_app;


--
-- Name: TABLE issue_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.issue_lines TO kb_app;


--
-- Name: COLUMN issue_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.issue_lines TO kb_app;


--
-- Name: TABLE catering_summary; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.catering_summary TO kb_app;


--
-- Name: TABLE period_closes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.period_closes TO kb_app;


--
-- Name: COLUMN period_closes.reopened_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(reopened_at) ON TABLE public.period_closes TO kb_app;


--
-- Name: COLUMN period_closes.reopened_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(reopened_by) ON TABLE public.period_closes TO kb_app;


--
-- Name: COLUMN period_closes.reopen_reason; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(reopen_reason) ON TABLE public.period_closes TO kb_app;


--
-- Name: TABLE closed_periods; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.closed_periods TO kb_app;


--
-- Name: TABLE items; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.stock_unit; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(stock_unit) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.conversion_factor; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(conversion_factor) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.opening_rate; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(opening_rate) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.gst_rate; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(gst_rate) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.par_level; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(par_level) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.brand; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(brand) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.reorder_level; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(reorder_level) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.default_vendor_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(default_vendor_id) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.item_type; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(item_type) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.notes; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(notes) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.storage_location_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(storage_location_id) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.tracks_expiry; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(tracks_expiry) ON TABLE public.items TO kb_app;


--
-- Name: COLUMN items.merged_into; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(merged_into) ON TABLE public.items TO kb_app;


--
-- Name: TABLE stock_count_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.stock_count_lines TO kb_app;


--
-- Name: COLUMN stock_count_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.stock_count_lines TO kb_app;


--
-- Name: COLUMN stock_count_lines.counted_by; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(counted_by) ON TABLE public.stock_count_lines TO kb_app;


--
-- Name: TABLE count_variances; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.count_variances TO kb_app;


--
-- Name: TABLE course_targets; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.course_targets TO kb_app;


--
-- Name: COLUMN course_targets.target_pct; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(target_pct) ON TABLE public.course_targets TO kb_app;


--
-- Name: TABLE daily_purchases; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.daily_purchases TO kb_app;


--
-- Name: TABLE day_close_ladder; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.day_close_ladder TO kb_app;


--
-- Name: SEQUENCE day_closes_seq_seq; Type: ACL; Schema: public; Owner: -
--

GRANT USAGE ON SEQUENCE public.day_closes_seq_seq TO kb_app;


--
-- Name: TABLE gst_service_by_day; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.gst_service_by_day TO kb_app;


--
-- Name: TABLE kitchen_closing_current; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.kitchen_closing_current TO kb_app;


--
-- Name: TABLE labour_cost_daily; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.labour_cost_daily TO kb_app;


--
-- Name: TABLE return_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.return_lines TO kb_app;


--
-- Name: COLUMN return_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.return_lines TO kb_app;


--
-- Name: COLUMN return_lines.reason; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(reason) ON TABLE public.return_lines TO kb_app;


--
-- Name: TABLE day_summary; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.day_summary TO kb_app;


--
-- Name: TABLE dish_cost_snapshots; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.dish_cost_snapshots TO kb_app;


--
-- Name: COLUMN dish_cost_snapshots.kind; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(kind) ON TABLE public.dish_cost_snapshots TO kb_app;


--
-- Name: COLUMN dish_cost_snapshots.unit_cost; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(unit_cost) ON TABLE public.dish_cost_snapshots TO kb_app;


--
-- Name: COLUMN dish_cost_snapshots.basis_qty; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(basis_qty) ON TABLE public.dish_cost_snapshots TO kb_app;


--
-- Name: COLUMN dish_cost_snapshots.basis_unit; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(basis_unit) ON TABLE public.dish_cost_snapshots TO kb_app;


--
-- Name: TABLE item_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.item_costs TO kb_app;


--
-- Name: TABLE recipe_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.recipe_lines TO kb_app;


--
-- Name: COLUMN recipe_lines.qty; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(qty) ON TABLE public.recipe_lines TO kb_app;


--
-- Name: COLUMN recipe_lines.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.recipe_lines TO kb_app;


--
-- Name: COLUMN recipe_lines.yield_pct; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(yield_pct) ON TABLE public.recipe_lines TO kb_app;


--
-- Name: COLUMN recipe_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.recipe_lines TO kb_app;


--
-- Name: TABLE recipes; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.output_qty; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(output_qty) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.output_unit; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(output_unit) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.selling_price; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(selling_price) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.pos_code; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(pos_code) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.course; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(course) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.diet; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(diet) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.portions; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(portions) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.portion_size; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(portion_size) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.portion_unit; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(portion_unit) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.overhead_pct; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(overhead_pct) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.photo_url; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(photo_url) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.video_url; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(video_url) ON TABLE public.recipes TO kb_app;


--
-- Name: COLUMN recipes.merged_into; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(merged_into) ON TABLE public.recipes TO kb_app;


--
-- Name: TABLE recipe_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.recipe_costs TO kb_app;


--
-- Name: TABLE dish_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.dish_costs TO kb_app;


--
-- Name: TABLE doc_sequences; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.doc_sequences TO kb_app;


--
-- Name: TABLE dues_outstanding; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.dues_outstanding TO kb_app;


--
-- Name: TABLE expense_category_kinds; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.expense_category_kinds TO kb_app;


--
-- Name: COLUMN expense_category_kinds.kind; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(kind) ON TABLE public.expense_category_kinds TO kb_app;


--
-- Name: TABLE expenses_by_category; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.expenses_by_category TO kb_app;


--
-- Name: TABLE stock_adjustments; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.stock_adjustments TO kb_app;


--
-- Name: TABLE stock_on_hand; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.stock_on_hand TO kb_app;


--
-- Name: TABLE expiring_stock; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.expiring_stock TO kb_app;


--
-- Name: TABLE pos_item_map; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.pos_item_map TO kb_app;


--
-- Name: COLUMN pos_item_map.item_name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(item_name) ON TABLE public.pos_item_map TO kb_app;


--
-- Name: COLUMN pos_item_map.recipe_id; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(recipe_id) ON TABLE public.pos_item_map TO kb_app;


--
-- Name: COLUMN pos_item_map.section_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(section_id),UPDATE(section_id) ON TABLE public.pos_item_map TO kb_app;


--
-- Name: COLUMN pos_item_map.item_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(item_id),UPDATE(item_id) ON TABLE public.pos_item_map TO kb_app;


--
-- Name: TABLE pos_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.pos_lines TO kb_app;


--
-- Name: COLUMN pos_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.pos_lines TO kb_app;


--
-- Name: TABLE sales_by_section; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_by_section TO kb_app;


--
-- Name: TABLE section_consumption; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.section_consumption TO kb_app;


--
-- Name: TABLE section_food_cost; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.section_food_cost TO kb_app;


--
-- Name: TABLE theoretical_food_cost; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.theoretical_food_cost TO kb_app;


--
-- Name: TABLE food_cost_variance; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.food_cost_variance TO kb_app;


--
-- Name: TABLE headcount_by_section; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.headcount_by_section TO kb_app;


--
-- Name: TABLE indent_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.indent_lines TO kb_app;


--
-- Name: COLUMN indent_lines.qty_requested; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(qty_requested) ON TABLE public.indent_lines TO kb_app;


--
-- Name: COLUMN indent_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.indent_lines TO kb_app;


--
-- Name: TABLE indent_fulfilment; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.indent_fulfilment TO kb_app;


--
-- Name: TABLE issue_frequency; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.issue_frequency TO kb_app;


--
-- Name: TABLE item_purchase_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.item_purchase_history TO kb_app;


--
-- Name: TABLE item_rates; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.item_rates TO kb_app;


--
-- Name: TABLE kitchen_closing_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.kitchen_closing_lines TO kb_app;


--
-- Name: COLUMN kitchen_closing_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.kitchen_closing_lines TO kb_app;


--
-- Name: SEQUENCE kitchen_closings_seq_seq; Type: ACL; Schema: public; Owner: -
--

GRANT USAGE ON SEQUENCE public.kitchen_closings_seq_seq TO kb_app;


--
-- Name: TABLE kitchen_stock_by_month; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.kitchen_stock_by_month TO kb_app;


--
-- Name: TABLE labour_cost_by_section; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.labour_cost_by_section TO kb_app;


--
-- Name: TABLE labour_hours_by_section; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.labour_hours_by_section TO kb_app;


--
-- Name: TABLE labour_summary; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.labour_summary TO kb_app;


--
-- Name: TABLE list_options; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.list_options TO kb_app;


--
-- Name: COLUMN list_options.value; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(value) ON TABLE public.list_options TO kb_app;


--
-- Name: COLUMN list_options.sort_order; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sort_order) ON TABLE public.list_options TO kb_app;


--
-- Name: COLUMN list_options.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.list_options TO kb_app;


--
-- Name: TABLE list_suggestions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.list_suggestions TO kb_app;


--
-- Name: COLUMN list_suggestions.seen_count; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(seen_count) ON TABLE public.list_suggestions TO kb_app;


--
-- Name: COLUMN list_suggestions.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.list_suggestions TO kb_app;


--
-- Name: TABLE mapping_coverage; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.mapping_coverage TO kb_app;


--
-- Name: TABLE meter_readings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.meter_readings TO kb_app;


--
-- Name: TABLE meter_reading_current; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.meter_reading_current TO kb_app;


--
-- Name: TABLE meters; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.meters TO kb_app;


--
-- Name: COLUMN meters.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.meters TO kb_app;


--
-- Name: COLUMN meters.unit; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(unit) ON TABLE public.meters TO kb_app;


--
-- Name: COLUMN meters.assumed_rate; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(assumed_rate) ON TABLE public.meters TO kb_app;


--
-- Name: COLUMN meters.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.meters TO kb_app;


--
-- Name: TABLE meter_consumption; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.meter_consumption TO kb_app;


--
-- Name: SEQUENCE meter_readings_seq_seq; Type: ACL; Schema: public; Owner: -
--

GRANT USAGE ON SEQUENCE public.meter_readings_seq_seq TO kb_app;


--
-- Name: TABLE off_book_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.off_book_lines TO kb_app;


--
-- Name: COLUMN off_book_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.off_book_lines TO kb_app;


--
-- Name: TABLE open_indents; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.open_indents TO kb_app;


--
-- Name: TABLE owners_owed; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.owners_owed TO kb_app;


--
-- Name: TABLE purchases_by_month; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.purchases_by_month TO kb_app;


--
-- Name: TABLE store_stock_by_month; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.store_stock_by_month TO kb_app;


--
-- Name: TABLE pnl_monthly; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.pnl_monthly TO kb_app;


--
-- Name: TABLE pnl_diagnostics; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.pnl_diagnostics TO kb_app;


--
-- Name: TABLE purchase_order_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.purchase_order_lines TO kb_app;


--
-- Name: COLUMN purchase_order_lines.qty; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(qty) ON TABLE public.purchase_order_lines TO kb_app;


--
-- Name: COLUMN purchase_order_lines.rate; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(rate) ON TABLE public.purchase_order_lines TO kb_app;


--
-- Name: COLUMN purchase_order_lines.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.purchase_order_lines TO kb_app;


--
-- Name: TABLE purchase_orders; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.expected_date; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(expected_date) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.sent_at; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sent_at) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.sent_by; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sent_by) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: COLUMN purchase_orders.sent_via; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sent_via) ON TABLE public.purchase_orders TO kb_app;


--
-- Name: TABLE po_fulfilment; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.po_fulfilment TO kb_app;


--
-- Name: TABLE price_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.price_movements TO kb_app;


--
-- Name: TABLE purchase_line_shorts; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.purchase_line_shorts TO kb_app;


--
-- Name: COLUMN purchase_line_shorts.settlement; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(settlement) ON TABLE public.purchase_line_shorts TO kb_app;


--
-- Name: COLUMN purchase_line_shorts.credit_note_ref; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(credit_note_ref) ON TABLE public.purchase_line_shorts TO kb_app;


--
-- Name: COLUMN purchase_line_shorts.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.purchase_line_shorts TO kb_app;


--
-- Name: TABLE purchase_register; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.purchase_register TO kb_app;


--
-- Name: TABLE purchases_by_category; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.purchases_by_category TO kb_app;


--
-- Name: TABLE reconciliation_matches; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT,DELETE ON TABLE public.reconciliation_matches TO kb_app;


--
-- Name: TABLE statement_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.statement_lines TO kb_app;


--
-- Name: COLUMN statement_lines.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.statement_lines TO kb_app;


--
-- Name: TABLE statements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.statements TO kb_app;


--
-- Name: COLUMN statements.opening_balance; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(opening_balance) ON TABLE public.statements TO kb_app;


--
-- Name: COLUMN statements.closing_balance; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(closing_balance) ON TABLE public.statements TO kb_app;


--
-- Name: COLUMN statements.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.statements TO kb_app;


--
-- Name: TABLE reconciliation_status; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.reconciliation_status TO kb_app;


--
-- Name: TABLE reorder_due; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.reorder_due TO kb_app;


--
-- Name: TABLE settings; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.settings TO kb_app;


--
-- Name: COLUMN settings.value; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(value) ON TABLE public.settings TO kb_app;


--
-- Name: TABLE sales_by_hour; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_by_hour TO kb_app;


--
-- Name: TABLE sales_per_labour_hour; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_per_labour_hour TO kb_app;


--
-- Name: TABLE sales_register; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.sales_register TO kb_app;


--
-- Name: TABLE section_consumption_daily; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.section_consumption_daily TO kb_app;


--
-- Name: TABLE section_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.section_costs TO kb_app;


--
-- Name: TABLE section_frequent_items; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.section_frequent_items TO kb_app;


--
-- Name: TABLE settlement_deductions; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.settlement_deductions TO kb_app;


--
-- Name: COLUMN settlement_deductions.restaurant_id; Type: ACL; Schema: public; Owner: -
--

GRANT INSERT(restaurant_id) ON TABLE public.settlement_deductions TO kb_app;


--
-- Name: TABLE slow_moving_stock; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.slow_moving_stock TO kb_app;


--
-- Name: TABLE staff_fund_balance; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.staff_fund_balance TO kb_app;


--
-- Name: TABLE staff_payroll_history; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.staff_payroll_history TO kb_app;


--
-- Name: TABLE starter_library; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.starter_library TO kb_app;


--
-- Name: TABLE storage_locations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,INSERT ON TABLE public.storage_locations TO kb_app;


--
-- Name: COLUMN storage_locations.name; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(name) ON TABLE public.storage_locations TO kb_app;


--
-- Name: COLUMN storage_locations.kind; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(kind) ON TABLE public.storage_locations TO kb_app;


--
-- Name: COLUMN storage_locations.sort_order; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(sort_order) ON TABLE public.storage_locations TO kb_app;


--
-- Name: COLUMN storage_locations.note; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(note) ON TABLE public.storage_locations TO kb_app;


--
-- Name: COLUMN storage_locations.status; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(status) ON TABLE public.storage_locations TO kb_app;


--
-- Name: TABLE stock_abc; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.stock_abc TO kb_app;


--
-- Name: TABLE stock_days_on_hand; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.stock_days_on_hand TO kb_app;


--
-- Name: TABLE supplier_costs; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.supplier_costs TO kb_app;


--
-- Name: TABLE units; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.units TO kb_app;


--
-- Name: TABLE unmapped_pos_items; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.unmapped_pos_items TO kb_app;


--
-- Name: TABLE unmatched_movements; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.unmatched_movements TO kb_app;


--
-- Name: TABLE unmatched_statement_lines; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.unmatched_statement_lines TO kb_app;


--
-- Name: TABLE vendor_aging; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_aging TO kb_app;


--
-- Name: TABLE vendor_performance; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_performance TO kb_app;


--
-- Name: TABLE vendor_return_reasons; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_return_reasons TO kb_app;


--
-- Name: TABLE vendor_statement; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_statement TO kb_app;


--
-- Name: TABLE vendor_supplied_items; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT ON TABLE public.vendor_supplied_items TO kb_app;


--
-- Name: TABLE secrets; Type: ACL; Schema: vault; Owner: -
--

GRANT SELECT,REFERENCES,DELETE,TRUNCATE ON TABLE vault.secrets TO postgres WITH GRANT OPTION;
GRANT SELECT,DELETE ON TABLE vault.secrets TO service_role;


--
-- Name: TABLE decrypted_secrets; Type: ACL; Schema: vault; Owner: -
--

GRANT SELECT,REFERENCES,DELETE,TRUNCATE ON TABLE vault.decrypted_secrets TO postgres WITH GRANT OPTION;
GRANT SELECT,DELETE ON TABLE vault.decrypted_secrets TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT SELECT ON TABLES TO kb_app;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--

\unrestrict 2dAC1lm4SZdZTAY3Pk69zsfaMtXrkbSRR2LR5ANMhSl5GtvYCSFUecQd3IZfCnE

