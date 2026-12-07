-- Migration 214: body fingerprints after 214 (runbook §4): every function 214 creates or replaces, and the pinned
-- unchanged bodies. Output: one line "signature md5(prosrc)", sorted. Compared with acceptance_214_fingerprints.expected.
SELECT p.oid::regprocedure::text || ' ' || md5(p.prosrc)
FROM pg_proc p
WHERE p.oid::regprocedure::text IN (
  'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date)',
  'public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid)',
  'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date)',
  'public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)',
  'public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)',
  'public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)',
  'wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)',
  'public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid)',
  'public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)',
  'wardah_internal.inventory_gl_account_historical_214(uuid,uuid)',
  'wardah_internal.warehouse_new_account_opening_guard_214()',
  'wardah_internal.mfg_issue_capture_manual_207()',
  'wardah_internal.mfg_issue_wip_add_207(uuid,numeric)',
  'public.rpc_set_gl_event_mapping(uuid,text,text,text,text,text,boolean)',
  'public.update_warehouse_gl_mapping(uuid,uuid,uuid,uuid,uuid,uuid,uuid)',
  'public.rpc_complete_manufacturing_order(jsonb)',
  'public.trg_gl_entries_period_guard()',
  'public.assert_period_open(uuid,date)',
  'public.rpc_create_journal_entry(jsonb)',
  'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])',
  'public.create_role_from_template(uuid,uuid,character varying,uuid)')
   OR (p.pronamespace = 'wardah_internal'::regnamespace AND (p.proname ~ '_214$' OR p.proname = 'post_registered_period_end_entry'))
   OR (p.pronamespace = 'public'::regnamespace AND p.proname ~ '_214$')
ORDER BY 1;
