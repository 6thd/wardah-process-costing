-- Migration 216: body fingerprints after 216 (runbook §4): every function 216 creates (suffix _216), the bodies it
-- replaces (the five stock writers, the 214 cutover report core, the 214 execute RPC (5 arguments) and its 6-argument
-- overload, the unconverted-writer scanner), and the bodies it relies on unchanged (every 209, 213, 214 and 215
-- function, the shared registered poster, the public reconciliation, stock balance and journal RPCs, the v1 manual
-- movement wrapper). Output: one line "signature md5(prosrc)", sorted. Compared with acceptance_216_fingerprints.expected.
SELECT p.oid::regprocedure::text || ' ' || md5(p.prosrc)
FROM pg_proc p
WHERE p.oid::regprocedure::text IN (
  'public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[])',
  'public.rpc_create_journal_entry(jsonb)',
  'public.get_stock_balance_at_date(uuid,uuid,date)',
  'public.rpc_post_goods_receipt(jsonb)',
  'public.rpc_post_delivery_note(jsonb)',
  'public.rpc_submit_stock_adjustment(uuid)',
  'public.rpc_cancel_stock_adjustment(uuid,text)',
  'public.rpc_manual_stock_movement_v2(jsonb)',
  'public.rpc_manual_stock_movement(uuid,numeric,text,uuid,text)',
  'public.rpc_create_stock_adjustment(jsonb)',
  'public.wardah_apply_stock_incoming_value_214(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid)',
  'wardah_internal.post_registered_period_end_entry(regclass,uuid)')
   OR (p.pronamespace IN ('public'::regnamespace, 'wardah_internal'::regnamespace) AND p.proname ~ '_(209|213|214|215|216)$')
ORDER BY 1;
