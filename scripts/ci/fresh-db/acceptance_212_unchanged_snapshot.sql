\set ON_ERROR_STOP on
-- Migration 212 leaves every other object and every existing row as it was. Prints one line per function (definition
-- md5, owner, ACL), trigger, table privilege set and policy outside 212's own changes, the owner/ACL/security of the 22
-- replaced functions, and a digest of the existing stock ledger, bin, GL entry and organization rows (columns that
-- existed before 212; entry_seq is checked separately: NULL on every existing row). The workflow runs it before and
-- after 212 and diffs the two. Expected differences, checked by the acceptance suite and the postflight: the 22
-- replaced bodies, the eight new *_212 functions, the four *_212 triggers, the new column, sequence and indexes.
\pset tuples_only on
\pset format unaligned
CREATE TEMP TABLE snap212_replaced (oid oid PRIMARY KEY);
INSERT INTO snap212_replaced SELECT unnest(ARRAY[
  'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)'::regprocedure,
  'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)'::regprocedure,
  'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)'::regprocedure,
  'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)'::regprocedure,
  'public.rpc_cancel_stock_adjustment(uuid,text)'::regprocedure,
  'public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)'::regprocedure,
  'wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)'::regprocedure,
  'public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)'::regprocedure,
  'wardah_internal.mfg_issue_capture_manual_207()'::regprocedure,
  'public.rpc_manual_stock_movement_v2(jsonb)'::regprocedure,
  'public.rpc_post_goods_receipt(jsonb)'::regprocedure,
  'public.rpc_post_delivery_note(jsonb)'::regprocedure,
  'public.rpc_create_stock_adjustment(jsonb)'::regprocedure,
  'public.rpc_create_journal_entry(jsonb)'::regprocedure,
  'public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid)'::regprocedure,
  'public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date)'::regprocedure,
  'public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)'::regprocedure,
  'public.rpc_post_settlement(jsonb)'::regprocedure,
  'public.rpc_create_matched_supplier_invoice_v149(jsonb)'::regprocedure,
  'wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone)'::regprocedure,
  'public.get_stock_balance_at_date(uuid,uuid,date)'::regprocedure,
  'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])'::regprocedure,
  'public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date)'::regprocedure,
  'public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date)'::regprocedure,
  'public.rpc_reverse_manual_journal_entry(uuid,text,date)'::regprocedure]);
SELECT 'fn ' || p.oid::regprocedure::text || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || pg_get_userbyid(p.proowner)
       || ' ' || COALESCE(p.proacl::text, '-')
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname IN ('public', 'wardah_internal', 'auth') AND p.prokind IN ('f', 'p')
  AND p.proname NOT LIKE '%\_212' ESCAPE '\' AND p.oid NOT IN (SELECT oid FROM snap212_replaced)
ORDER BY 1;
SELECT 'acl-replaced ' || p.oid::regprocedure::text || ' ' || pg_get_userbyid(p.proowner) || ' ' || COALESCE(p.proacl::text, '-')
       || ' ' || p.prosecdef::text || ' ' || COALESCE(p.proconfig::text, '-') || ' ' || p.provolatile::text
FROM pg_proc p WHERE p.oid IN (SELECT oid FROM snap212_replaced) ORDER BY 1;
SELECT 'tg ' || t.tgrelid::regclass::text || ' ' || t.tgname || ' ' || t.tgenabled::text || ' ' || md5(pg_get_triggerdef(t.oid))
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT t.tgisinternal AND n.nspname IN ('public', 'wardah_internal') AND t.tgname NOT LIKE '%\_212' ESCAPE '\'
ORDER BY 1;
SELECT 'acl ' || c.oid::regclass::text || ' ' || COALESCE(c.relacl::text, '-') || ' ' || c.relrowsecurity::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('public', 'wardah_internal') AND c.relkind IN ('r', 'v', 'p', 'S') AND c.relname NOT LIKE '%\_212' ESCAPE '\'
ORDER BY 1;
SELECT 'col ' || attrelid::regclass::text || ' ' || attname || ' ' || COALESCE(attacl::text, '-')
FROM pg_attribute WHERE attrelid = 'public.stock_ledger_entries'::regclass AND attnum > 0 AND NOT attisdropped
  AND attname <> 'entry_seq' ORDER BY 1;
SELECT 'pol ' || schemaname || '.' || tablename || ' ' || policyname || ' ' || md5(COALESCE(qual, '') || '|' || COALESCE(with_check, '') || '|' || cmd || '|' || roles::text)
FROM pg_policies WHERE schemaname IN ('public', 'wardah_internal') ORDER BY 1;
SELECT 'sle ' || count(*) || ' ' || COALESCE(md5(string_agg(concat_ws('|', id, voucher_type, voucher_id, product_id, warehouse_id,
         posting_date, posting_time, posting_datetime, actual_qty, qty_after_transaction, valuation_rate, stock_value,
         stock_value_difference, stock_queue, is_cancelled, docstatus, org_id, created_at, modified_at), ',' ORDER BY id)), '-')
FROM public.stock_ledger_entries;
SELECT 'bins ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.bins t;
SELECT 'gl ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.gl_entries t;
SELECT 'gll ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.gl_entry_lines t;
SELECT 'org ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.organizations t;
SELECT 'adj ' || count(*) || ' ' || COALESCE(md5(string_agg(t::text, ',' ORDER BY id)), '-') FROM public.stock_adjustments t;
SELECT 'audit ' || count(*) FROM public.audit_logs;
SELECT 'perm ' || count(*) FROM public.permissions;
DROP TABLE snap212_replaced;
