\set ON_ERROR_STOP on
-- Migration 209 leaves every earlier object as it was (design §10 "204–207 لم تتغير", R6). Prints one line per function
-- (definition md5, owner, ACL), trigger and table privilege set outside 209's own objects; the workflow runs it on the
-- database before and after 209 and diffs the two. The only expected difference is public.create_role_from_template
-- (two explicit-grant keys join its exact-name-only list), which the workflow checks separately.
\pset tuples_only on
\pset format unaligned
SELECT 'fn ' || p.oid::regprocedure::text || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || pg_get_userbyid(p.proowner)
       || ' ' || COALESCE(p.proacl::text, '-')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'wardah_internal', 'auth') AND p.prokind IN ('f', 'p')
  AND p.proname NOT LIKE '%\_209' ESCAPE '\'
  AND p.oid <> 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure
ORDER BY 1;
SELECT 'tg ' || t.tgrelid::regclass::text || ' ' || t.tgname || ' ' || t.tgenabled::text || ' ' || md5(pg_get_triggerdef(t.oid))
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'wardah_internal') AND c.relname NOT LIKE '%\_209' ESCAPE '\'
ORDER BY 1;
SELECT 'acl ' || c.oid::regclass::text || ' ' || COALESCE(c.relacl::text, '-') || ' ' || c.relrowsecurity::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'v', 'p') AND c.relname NOT LIKE '%\_209' ESCAPE '\'
ORDER BY 1;
SELECT 'pol ' || schemaname || '.' || tablename || ' ' || policyname || ' ' || md5(COALESCE(qual, '') || '|' || COALESCE(with_check, '') || '|' || cmd || '|' || roles::text)
FROM pg_policies WHERE schemaname IN ('public', 'wardah_internal') ORDER BY 1;
