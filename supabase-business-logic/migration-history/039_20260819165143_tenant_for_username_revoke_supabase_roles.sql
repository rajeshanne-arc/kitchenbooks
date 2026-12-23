-- 0036: close the hole 0035's own comment claimed to have closed.
--
-- "revoke all on function ... from public" is not enough on Supabase.
-- Supabase's default privileges grant EXECUTE explicitly to anon,
-- authenticated and service_role, and an explicit grant survives a
-- revoke from PUBLIC. So tenant_for_username was callable with the ANON
-- key — a username-to-tenant enumeration oracle on a SECURITY DEFINER
-- function, which is precisely what the definer design was meant to
-- avoid.
--
-- Verified rather than assumed this time: routine_privileges listed
-- {postgres, anon, authenticated, service_role, kb_app}.
-- THE RULE: on Supabase, revoking from PUBLIC does not revoke the
-- default role grants. Name them.

revoke execute on function tenant_for_username(text) from anon;
revoke execute on function tenant_for_username(text) from authenticated;
revoke execute on function tenant_for_username(text) from service_role;

-- the other definer function has the same exposure
revoke execute on function next_doc_no(uuid, text, text) from anon;
revoke execute on function next_doc_no(uuid, text, text) from authenticated;
revoke execute on function next_doc_no(uuid, text, text) from service_role;
