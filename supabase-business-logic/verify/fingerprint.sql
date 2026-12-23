-- Catalogue fingerprint. Catalogue reads only: no table data is selected.
-- Run identically against production and each reconstruction; outputs are diffed.
set default_transaction_read_only = on;
select set_config('search_path', '', false) \g /dev/null
\pset tuples_only on
\pset format unaligned

-- helper: objects that belong to an extension are excluded everywhere
-- 01 relations
select 'rel|'||c.relname||'|kind='||c.relkind::text||'|rls='||c.relrowsecurity||'|force='||c.relforcerowsecurity
       ||'|opts='||coalesce(array_to_string(c.reloptions, ','), '')||'|persist='||c.relpersistence::text
       ||'|owner='||pg_get_userbyid(c.relowner)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relkind in ('r','p','v','m','S','f')
  and not exists (select 1 from pg_depend d where d.objid = c.oid and d.deptype = 'e')
order by 1;

-- 02 columns
select 'col|'||c.relname||'|'||lpad((row_number() over (partition by c.oid order by a.attnum))::text, 3, '0')
       ||'|'||a.attname||'|'||format_type(a.atttypid, a.atttypmod)
       ||'|notnull='||a.attnotnull
       ||'|gen='||a.attgenerated::text||'|ident='||a.attidentity::text
       ||'|coll='||coalesce((select co.collname from pg_collation co where co.oid = a.attcollation and a.attcollation <> (select t.typcollation from pg_type t where t.oid = a.atttypid)), '')
       ||'|default='||coalesce(pg_get_expr(ad.adbin, ad.adrelid), '')
from pg_class c join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
left join pg_attrdef ad on ad.adrelid = c.oid and ad.adnum = a.attnum
where n.nspname = 'public' and c.relkind in ('r','p','v','m','f')
order by 1;

-- 03 constraints
select 'con|'||cl.relname||'|'||co.conname||'|'||co.contype::text||'|valid='||co.convalidated||'|'||pg_get_constraintdef(co.oid)
from pg_constraint co join pg_class cl on cl.oid = co.conrelid join pg_namespace n on n.oid = cl.relnamespace
where n.nspname = 'public'
order by 1;

-- 04 indexes
select 'idx|'||t.relname||'|'||i.relname||'|uniq='||x.indisunique||'|pk='||x.indisprimary||'|valid='||x.indisvalid||'|'||pg_get_indexdef(x.indexrelid)
from pg_index x join pg_class i on i.oid = x.indexrelid join pg_class t on t.oid = x.indrelid
join pg_namespace n on n.oid = t.relnamespace
where n.nspname = 'public'
order by 1;

-- 05 views (hash of the deparsed definition)
select 'view|'||c.relname||'|'||md5(pg_get_viewdef(c.oid, true))
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relkind in ('v','m')
order by 1;

-- 06 functions
select 'func|'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')'
       ||'|lang='||l.lanname||'|definer='||p.prosecdef||'|vol='||p.provolatile::text||'|strict='||p.proisstrict
       ||'|config='||coalesce(array_to_string(p.proconfig, ','), '')
       ||'|ret='||pg_get_function_result(p.oid)
       ||'|owner='||pg_get_userbyid(p.proowner)
       ||'|md5='||md5(pg_get_functiondef(p.oid))
from pg_proc p join pg_namespace n on n.oid = p.pronamespace join pg_language l on l.oid = p.prolang
where n.nspname = 'public' and p.prokind in ('f','p')
  and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
order by 1;

-- 07 policies
select 'pol|'||c.relname||'|'||p.polname||'|cmd='||p.polcmd::text||'|permissive='||p.polpermissive
       ||'|roles='||coalesce((select string_agg(case when r = 0 then 'PUBLIC' else pg_get_userbyid(r) end, ',' order by 1) from unnest(p.polroles) r), '')
       ||'|using='||coalesce(pg_get_expr(p.polqual, p.polrelid), '')
       ||'|check='||coalesce(pg_get_expr(p.polwithcheck, p.polrelid), '')
from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public'
order by 1;

-- 08 relation grants (table, view, sequence)
select 'grant_rel|'||c.relname||'|'||case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
       ||'|'||a.privilege_type||'|grantable='||a.is_grantable||'|grantor='||pg_get_userbyid(a.grantor)
from pg_class c join pg_namespace n on n.oid = c.relnamespace,
     lateral aclexplode(coalesce(c.relacl, acldefault(case when c.relkind = 'S' then 's'::"char" else 'r'::"char" end, c.relowner))) a
where n.nspname = 'public' and c.relkind in ('r','p','v','m','S','f')
  and not exists (select 1 from pg_depend d where d.objid = c.oid and d.deptype = 'e')
order by 1;

-- 09 column grants
select 'grant_col|'||c.relname||'|'||at.attname||'|'||case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
       ||'|'||a.privilege_type||'|grantable='||a.is_grantable||'|grantor='||pg_get_userbyid(a.grantor)
from pg_class c join pg_namespace n on n.oid = c.relnamespace
join pg_attribute at on at.attrelid = c.oid and at.attnum > 0 and not at.attisdropped and at.attacl is not null,
     lateral aclexplode(at.attacl) a
where n.nspname = 'public'
order by 1;

-- 10 function grants
select 'grant_func|'||p.proname||'('||pg_get_function_identity_arguments(p.oid)||')|'
       ||case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
       ||'|'||a.privilege_type||'|grantable='||a.is_grantable||'|grantor='||pg_get_userbyid(a.grantor)
from pg_proc p join pg_namespace n on n.oid = p.pronamespace,
     lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
where n.nspname = 'public'
  and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
order by 1;

-- 11 schema public: owner and grants
select 'schema|public|owner='||pg_get_userbyid(n.nspowner) from pg_namespace n where n.nspname = 'public';
select 'grant_schema|public|'||case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
       ||'|'||a.privilege_type||'|grantable='||a.is_grantable||'|grantor='||pg_get_userbyid(a.grantor)
from pg_namespace n, lateral aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
where n.nspname = 'public'
order by 1;

-- 12 default privileges (schema public and database-wide)
select 'defacl|role='||pg_get_userbyid(d.defaclrole)||'|schema='||coalesce(n.nspname, '(all)')||'|objtype='||d.defaclobjtype::text
       ||'|'||case when a.grantee = 0 then 'PUBLIC' else pg_get_userbyid(a.grantee) end
       ||'|'||a.privilege_type||'|grantable='||a.is_grantable
from pg_default_acl d left join pg_namespace n on n.oid = d.defaclnamespace,
     lateral aclexplode(d.defaclacl) a
where d.defaclnamespace = 0 or n.nspname = 'public'
order by 1;

-- 13 sequences (definition, not current value)
select 'seq|'||s.sequencename||'|type='||s.data_type||'|start='||s.start_value||'|min='||s.min_value||'|max='||s.max_value
       ||'|inc='||s.increment_by||'|cycle='||s.cycle||'|cache='||s.cache_size
       ||'|owned_by='||coalesce((select t.relname||'.'||a.attname from pg_depend d join pg_class t on t.oid = d.refobjid
                                  join pg_attribute a on a.attrelid = t.oid and a.attnum = d.refobjsubid
                                  where d.objid = (quote_ident(s.schemaname)||'.'||quote_ident(s.sequencename))::regclass
                                    and d.deptype in ('a','i') and d.classid = 'pg_class'::regclass limit 1), '')
from pg_sequences s where s.schemaname = 'public'
order by 1;

-- 14 extensions
select 'ext|'||e.extname||'|schema='||n.nspname||'|version='||e.extversion
from pg_extension e join pg_namespace n on n.oid = e.extnamespace
order by 1;

-- 15 comments
select 'comment|rel|'||c.relname||'|'||md5(d.description)
from pg_description d join pg_class c on c.oid = d.objoid and d.classoid = 'pg_class'::regclass and d.objsubid = 0
join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public'
union all
select 'comment|col|'||c.relname||'.'||a.attname||'|'||md5(d.description)
from pg_description d join pg_class c on c.oid = d.objoid and d.classoid = 'pg_class'::regclass and d.objsubid > 0
join pg_attribute a on a.attrelid = c.oid and a.attnum = d.objsubid
join pg_namespace n on n.oid = c.relnamespace where n.nspname = 'public'
union all
select 'comment|func|'||p.proname||'|'||md5(d.description)
from pg_description d join pg_proc p on p.oid = d.objoid and d.classoid = 'pg_proc'::regclass
join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public'
  and not exists (select 1 from pg_depend x where x.objid = p.oid and x.deptype = 'e')
union all
select 'comment|con|'||co.conname||'|'||md5(d.description)
from pg_description d join pg_constraint co on co.oid = d.objoid and d.classoid = 'pg_constraint'::regclass
join pg_namespace n on n.oid = co.connamespace where n.nspname = 'public'
order by 1;

-- 16 triggers (user), types, event triggers
select 'trg|'||c.relname||'|'||t.tgname||'|'||pg_get_triggerdef(t.oid)
from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and not t.tgisinternal
order by 1;
select 'type|'||t.typname||'|kind='||t.typtype::text
from pg_type t join pg_namespace n on n.oid = t.typnamespace
where n.nspname = 'public' and t.typtype in ('e','d','r','m')
  and not exists (select 1 from pg_depend d where d.objid = t.oid and d.deptype = 'e')
order by 1;

-- 17 tables without a primary key
select 'nopk|'||c.relname
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'public' and c.relkind in ('r','p')
  and not exists (select 1 from pg_constraint co where co.conrelid = c.oid and co.contype = 'p')
order by 1;
