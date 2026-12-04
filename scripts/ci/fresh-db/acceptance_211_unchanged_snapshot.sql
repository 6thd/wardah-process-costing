\set ON_ERROR_STOP on
-- Migration 211 leaves every other object as it was. Prints one line per function (definition md5, owner, ACL), trigger,
-- table privilege set and policy outside 211's own changes, plus the stage WIP and audit rows; the workflow runs it
-- before and after 211 and diffs the two. Expected differences, checked by the acceptance suite and the postflight:
-- the five replaced bodies (rpc_consume_material_event, rpc_manage_material_issue_setup, rpc_get_material_issue_context,
-- mfg_issue_capture_manual_207, mfg_issue_lock_wip_207), the two new *_211 functions and the new *_211 trigger.
\pset tuples_only on
\pset format unaligned
SELECT 'fn ' || p.oid::regprocedure::text || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || pg_get_userbyid(p.proowner)
       || ' ' || COALESCE(p.proacl::text, '-')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'wardah_internal', 'auth') AND p.prokind IN ('f', 'p')
  AND p.proname NOT LIKE '%\_211' ESCAPE '\'
  AND p.oid NOT IN ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'::regprocedure,
                    'public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)'::regprocedure,
                    'public.rpc_get_material_issue_context(uuid)'::regprocedure,
                    'wardah_internal.mfg_issue_capture_manual_207()'::regprocedure,
                    'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure)
ORDER BY 1;
SELECT 'acl-replaced ' || p.oid::regprocedure::text || ' ' || pg_get_userbyid(p.proowner) || ' ' || COALESCE(p.proacl::text, '-')
       || ' ' || p.prosecdef::text || ' ' || COALESCE(p.proconfig::text, '-')
FROM pg_proc p
WHERE p.oid IN ('public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'::regprocedure,
                'public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)'::regprocedure,
                'public.rpc_get_material_issue_context(uuid)'::regprocedure,
                'wardah_internal.mfg_issue_capture_manual_207()'::regprocedure,
                'wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)'::regprocedure)
ORDER BY 1;
SELECT 'tg ' || t.tgrelid::regclass::text || ' ' || t.tgname || ' ' || t.tgenabled::text || ' ' || md5(pg_get_triggerdef(t.oid))
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'wardah_internal') AND t.tgname NOT LIKE '%\_211' ESCAPE '\'
ORDER BY 1;
SELECT 'acl ' || c.oid::regclass::text || ' ' || COALESCE(c.relacl::text, '-') || ' ' || c.relrowsecurity::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'v', 'p')
ORDER BY 1;
SELECT 'pol ' || schemaname || '.' || tablename || ' ' || policyname || ' ' || md5(COALESCE(qual, '') || '|' || COALESCE(with_check, '') || '|' || cmd || '|' || roles::text)
FROM pg_policies WHERE schemaname IN ('public', 'wardah_internal') ORDER BY 1;
SELECT 'wip ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.stage_wip_log t;
SELECT 'audit ' || count(*) FROM public.audit_logs;
SELECT 'perm ' || count(*) FROM public.permissions;
