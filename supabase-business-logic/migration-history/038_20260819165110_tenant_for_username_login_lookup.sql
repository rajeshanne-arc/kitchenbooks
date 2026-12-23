-- 0035: the one lookup that must cross tenants.
--
-- Authentication crosses tenants by definition: at login there is no
-- session, so there is no tenant to announce, and app_users is RLS'd on
-- restaurant_id. KB_TENANT has been naming one restaurant per deployment
-- to bridge that — which is why a second restaurant cannot sign in.
--
-- A SECURITY DEFINER function is the narrow hole for exactly this. It is
-- narrow on purpose:
--   * it returns ONLY the tenant id — never the password hash, never the
--     role. The app announces the tenant it gets back and then re-reads
--     app_users normally under RLS, so authentication itself stays
--     inside the policy.
--   * search_path is pinned, or a caller could shadow app_users.
--   * EXECUTE is revoked from PUBLIC first. Postgres grants it by
--     default, and a definer function open to PUBLIC is the hole this
--     was meant to avoid.
--   * inactive users resolve to NULL, so a retired account fails exactly
--     as an unknown one does.
--
-- It does leak whether a username exists. The app must answer an unknown
-- username and a wrong password with the SAME message and the SAME
-- delay, or the leak becomes an enumeration oracle.

create function tenant_for_username(p_username text)
returns uuid
language sql
stable
security definer
set search_path = public
as $$
  select restaurant_id
  from app_users
  where lower(username) = lower(trim(p_username))
    and status = 'active'
  limit 1
$$;

revoke all on function tenant_for_username(text) from public;
grant execute on function tenant_for_username(text) to kb_app;
