\set ON_ERROR_STOP on
-- Migration 213 leaves every other object and every existing row as it was. Prints one line per function (definition
-- md5, owner, ACL), trigger, table privilege set, column set and policy outside 213's own changes, the owner/ACL/security
-- of the eight replaced functions, and a digest of every existing row of every table in public and wardah_internal on
-- the columns that existed before 213 (the six new columns are checked separately: NULL on every existing row). The
-- workflow runs it before and after 213 and diffs the two. Expected differences, checked by the acceptance suite and the
-- postflight: the eight replaced bodies, the *_213 objects, the six new columns, the 206/209 check constraints, the
-- reference index, the two permission keys, and the EXECUTE of rpc_record_stage_move_209 (revoked from client roles;
-- its body is unchanged and is printed here by md5 alone).
\pset tuples_only on
\pset format unaligned
SET client_min_messages = warning;
CREATE TEMP TABLE snap213_replaced (oid oid PRIMARY KEY);
INSERT INTO snap213_replaced SELECT unnest(ARRAY[
  'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)'::regprocedure,
  'wardah_internal.mfg_production_immutable_206()'::regprocedure,
  'wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)'::regprocedure,
  'wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)'::regprocedure,
  'wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)'::regprocedure,
  'public.rpc_decide_stage_move_209(uuid,uuid,text,text)'::regprocedure,
  'public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)'::regprocedure,
  'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure]);
CREATE TEMP TABLE snap213_new_cols (rel regclass, col name);
INSERT INTO snap213_new_cols VALUES
  ('wardah_internal.mfg_production_records_206', 'costing_period_start'),
  ('wardah_internal.mfg_production_records_206', 'costing_period_basis'),
  ('wardah_internal.mfg_production_records_206', 'late_qty_reconciliation_id'),
  ('wardah_internal.mfg_production_inputs_206', 'costing_period_start'),
  ('wardah_internal.mfg_production_inputs_206', 'costing_period_basis'),
  ('wardah_internal.mfg_production_inputs_206', 'late_qty_reconciliation_id'),
  ('wardah_internal.mfg_stage_moves_209', 'source_ref'),
  ('wardah_internal.mfg_stage_moves_209', 'similar_confirmation'),
  ('wardah_internal.mfg_stage_moves_209', 'similar_to_move_ids');
-- Digest of one table on its pre-213 columns (rows ordered by their text, so no key is assumed).
CREATE FUNCTION pg_temp.snap213_digest(p_rel regclass) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_cols text[]; v text;
BEGIN
  SELECT COALESCE(array_agg(col::text), '{}') INTO v_cols FROM snap213_new_cols WHERE rel = p_rel;
  EXECUTE format('SELECT count(*) || '' '' || COALESCE(md5(string_agg(x, '','' ORDER BY x)), ''-'')
                  FROM (SELECT (to_jsonb(t) - %L::text[])::text AS x FROM %s t) s', v_cols, p_rel) INTO v;
  RETURN v;
END
$fn$;
SELECT 'fn ' || p.oid::regprocedure::text || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || pg_get_userbyid(p.proowner)
       || ' ' || CASE WHEN p.oid = 'public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)'::regprocedure
                      THEN 'acl-changed-by-213' ELSE COALESCE(p.proacl::text, '-') END
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'wardah_internal', 'auth') AND p.prokind IN ('f', 'p')
  AND p.proname NOT LIKE '%\_213' ESCAPE '\' AND p.oid NOT IN (SELECT oid FROM snap213_replaced)
ORDER BY 1;
SELECT 'acl-replaced ' || p.oid::regprocedure::text || ' ' || pg_get_userbyid(p.proowner) || ' ' || COALESCE(p.proacl::text, '-')
       || ' ' || p.prosecdef::text || ' ' || COALESCE(p.proconfig::text, '-') || ' ' || p.provolatile::text
FROM pg_proc p WHERE p.oid IN (SELECT oid FROM snap213_replaced) ORDER BY 1;
SELECT 'tg ' || t.tgrelid::regclass::text || ' ' || t.tgname || ' ' || t.tgenabled::text || ' ' || md5(pg_get_triggerdef(t.oid))
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'wardah_internal') AND t.tgname NOT LIKE '%\_213' ESCAPE '\'
  AND c.relname NOT LIKE '%\_213' ESCAPE '\'
ORDER BY 1;
SELECT 'acl ' || c.oid::regclass::text || ' ' || COALESCE(c.relacl::text, '-') || ' ' || c.relrowsecurity::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'v', 'p', 'S') AND c.relname NOT LIKE '%\_213' ESCAPE '\'
ORDER BY 1;
SELECT 'col ' || a.attrelid::regclass::text || ' ' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod) || ' '
       || a.attnotnull::text || ' ' || COALESCE(a.attacl::text, '-')
FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'p') AND c.relname NOT LIKE '%\_213' ESCAPE '\'
  AND a.attnum > 0 AND NOT a.attisdropped
  AND NOT EXISTS (SELECT 1 FROM snap213_new_cols x WHERE x.rel = a.attrelid AND x.col = a.attname)
ORDER BY 1;
SELECT 'con ' || conrelid::regclass::text || ' ' || conname || ' ' || md5(pg_get_constraintdef(oid))
FROM pg_constraint WHERE connamespace IN ('public'::regnamespace, 'wardah_internal'::regnamespace) AND conname NOT LIKE '%\_213' ESCAPE '\'
  AND conrelid <> 0 AND conrelid NOT IN (SELECT oid FROM pg_class WHERE relname LIKE '%\_213' ESCAPE '\') AND confrelid NOT IN (SELECT oid FROM pg_class WHERE relname LIKE '%\_213' ESCAPE '\')
ORDER BY 1;
SELECT 'idx ' || indexrelid::regclass::text || ' ' || md5(pg_get_indexdef(indexrelid))
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relname NOT LIKE '%\_213%' ESCAPE '\'
ORDER BY 1;
SELECT 'pol ' || schemaname || '.' || tablename || ' ' || policyname || ' ' || md5(COALESCE(qual, '') || '|' || COALESCE(with_check, '') || '|' || cmd || '|' || roles::text)
FROM pg_policies WHERE schemaname IN ('public', 'wardah_internal') ORDER BY 1;
SELECT 'rows ' || c.oid::regclass::text || ' ' || pg_temp.snap213_digest(c.oid)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'p') AND c.relname NOT LIKE '%\_213' ESCAPE '\'
  AND c.oid NOT IN ('public.permissions'::regclass, 'public.audit_logs'::regclass)
ORDER BY 1;
SELECT 'perm ' || count(*) || ' ' || COALESCE(md5(string_agg(to_jsonb(t)::text, ',' ORDER BY t.permission_key)), '-')
FROM public.permissions t WHERE t.permission_key NOT IN ('manufacturing.late_quantity.record', 'manufacturing.late_quantity.approve');
SELECT 'audit ' || count(*) FROM public.audit_logs;
DROP FUNCTION pg_temp.snap213_digest(regclass);
DROP TABLE snap213_replaced, snap213_new_cols;
