-- Migration 215: body fingerprints after 215 (runbook §4): every function 215 creates (suffix _215), the one body it
-- edits (wardah_internal.inventory_gl_recon_p2_214, WIP section only), and the bodies it relies on unchanged (every
-- 209, 213 and 214 function, the shared registered poster, the public reconciliation and journal RPCs, the retired
-- legacy completion and the legacy stage_costs upsert), and the 205 draft creation whose replay comparison 215
-- replaces (owner review 6). Output: one line "signature md5(prosrc)", sorted. Compared with
-- acceptance_215_fingerprints.expected.
SELECT p.oid::regprocedure::text || ' ' || md5(p.prosrc)
FROM pg_proc p
WHERE p.oid::regprocedure::text IN (
  'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])',
  'public.rpc_create_journal_entry(jsonb)',
  'public.rpc_complete_manufacturing_order(jsonb)',
  'public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)',
  'wardah_internal.post_registered_period_end_entry(regclass,uuid)',
  'public.rpc_create_mfg_cost_policy_draft_205(uuid,jsonb,integer,uuid)')
   OR (p.pronamespace IN ('public'::regnamespace, 'wardah_internal'::regnamespace) AND p.proname ~ '_(209|213|214|215)$')
   OR (p.pronamespace = 'public'::regnamespace AND p.proname = 'upsert_stage_cost_core')
ORDER BY 1;
