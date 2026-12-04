\set ON_ERROR_STOP on
-- Migration 210 leaves every other object as it was. Prints one line per function (definition md5, owner, ACL), trigger,
-- table privilege set and policy outside 210's own changes; the workflow runs it before and after 210 and diffs the two.
-- Expected differences, checked separately by the acceptance suite: rpc_generate_fiscal_periods, rpc_set_period_status,
-- create_role_from_template (bodies), the two new wardah_internal *_210 functions, and accounting_periods (ACL, triggers).
\pset tuples_only on
\pset format unaligned
SELECT 'fn ' || p.oid::regprocedure::text || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || pg_get_userbyid(p.proowner)
       || ' ' || COALESCE(p.proacl::text, '-')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'wardah_internal', 'auth') AND p.prokind IN ('f', 'p')
  AND p.proname NOT LIKE '%\_210' ESCAPE '\'
  AND p.oid NOT IN ('public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure,
                    'public.rpc_generate_fiscal_periods(integer,uuid)'::regprocedure,
                    'public.rpc_set_period_status(text,text,uuid)'::regprocedure)
ORDER BY 1;
SELECT 'tg ' || t.tgrelid::regclass::text || ' ' || t.tgname || ' ' || t.tgenabled::text || ' ' || md5(pg_get_triggerdef(t.oid))
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'wardah_internal') AND t.tgname NOT LIKE '%\_210' ESCAPE '\'
ORDER BY 1;
SELECT 'acl ' || c.oid::regclass::text || ' ' || COALESCE(c.relacl::text, '-') || ' ' || c.relrowsecurity::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'v', 'p')
  AND c.oid <> 'public.accounting_periods'::regclass
ORDER BY 1;
SELECT 'pol ' || schemaname || '.' || tablename || ' ' || policyname || ' ' || md5(COALESCE(qual, '') || '|' || COALESCE(with_check, '') || '|' || cmd || '|' || roles::text)
FROM pg_policies WHERE schemaname IN ('public', 'wardah_internal') ORDER BY 1;
SELECT 'rls ' || relrowsecurity::text || ' ' || relforcerowsecurity::text FROM pg_class WHERE oid = 'public.accounting_periods'::regclass;
SELECT 'rows ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.accounting_periods t;
SELECT 'perm ' || count(*) FROM public.permissions WHERE permission_key NOT LIKE 'accounting.periods.%';
