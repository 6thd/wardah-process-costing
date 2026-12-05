-- Migration 213 readiness report (design docs/db/LATE_COSTING_PERIOD_213_DESIGN.md §7 and §9 Q3/M4).
-- READ ONLY: run before applying 213 (and again after it), on the target database, inside a read-only transaction:
--   psql -X -At -F '|' -v ON_ERROR_STOP=1 -c 'SET default_transaction_read_only = on' -f readiness_213.sql
-- It changes nothing and grants nothing. Every row is a decision for the owner, not an automatic fix. The same file runs
-- on 212 and on 213: the sections that read 213's objects run only when they exist (psql \if).
--
-- One row per finding: finding | org_id | subject | detail (json).
--
-- No finding blocks the application (design §11 condition 2); each one is attached to the application record:
--   LATE_LEGACY_ENTRY              an approved record or input that 209 calls late (after_close; approved after its
--                                  period's first calculation approval; or, for a record, an automatic issue on another
--                                  month's WIP log) and that has no costing period: after 213 its period's calculation is
--                                  refused STAGE_COST_LATE_LEGACY_ENTRY until the owner decides (Q1, no backfill)
--   FROZEN_PERIOD                  a key and month whose 209 calculation is approved or posted: what 213 treats as frozen
--   SUBMITTED_IN_FROZEN_PERIOD     a submitted record (it will need an approved reconciliation) or input (it will be
--                                  routed to the first month not frozen) executed in a frozen month
--   CLOSED_LOG_WITH_SUBMITTED      a closed WIP log of a month that has submitted records: a record whose approval issues
--                                  automatically is refused MFG_LATE_QTY_WIP_ROW_CLOSED after 213
--   AFTER_CLOSE_APPROVED           an entry approved on a done order before 213: no effect row is written for it (Q1)
--   MOVE_WITHOUT_REFERENCE         a 209 move with no operational reference: kept as is (no backfill), outside the
--                                  duplicate check, inside the look-alike check
--   ACCOUNTING_PERIOD_MISSING      a month of an organization (an execution or costing month of a submitted or approved
--                                  entry, or the current local month) with no accounting period: 213 accepts it; the first
--                                  accounting posting refuses it in 214 (material entry) and 215 (calculation, completion)
--   QUANTITY_NOT_FINITE            a 206 record or input, 209 move or 209 count holding NaN, Infinity or -Infinity (review 3,
--                                  P1): after 213 no such value can be written, and an existing one is refused at approval
--                                  (MFG_QUANTITY_NOT_FINITE); correct it explicitly (reject and re-record), never in place
-- After 213 only:
--   NO_LATE_QTY_APPROVER           an organization where nobody holds manufacturing.late_quantity.approve by an explicit,
--                                  active grant (condition 3: grant it to a role before the first late record)
--   RECONCILIATION_PENDING         a recorded reconciliation not yet decided
--   RECONCILIATION_TARGET_FROZEN   an approved, unconsumed reconciliation whose target month is now frozen: its record's
--                                  approval is refused MFG_LATE_QTY_RECONCILIATION_TARGET_STALE (record a new one)
--   CLOSED_ORDER_EFFECT_OPEN       an open row of mfg_closed_order_late_effects_213 (settled by 215)
\set QUIET on
SELECT to_regclass('wardah_internal.mfg_late_qty_reconciliations_213') IS NOT NULL AS m213 \gset
\pset tuples_only on
\pset format unaligned
\pset fieldsep '|'
\set QUIET off
WITH first_approval AS (
  SELECT c.mo_id, c.stage_id, c.period_start, min(c.approved_at) AS at
  FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.approved_at IS NOT NULL GROUP BY 1, 2, 3
), entries AS (
  SELECT 'record' AS kind, r.id, r.org_id, r.mo_id, r.stage_id, r.execution_period_start, r.status, r.after_close, r.decided_at,
         to_jsonb(r) ->> 'costing_period_start' AS costing_period_start,
         EXISTS (SELECT 1 FROM wardah_internal.mfg_issue_movements_207 m JOIN public.stage_wip_log w ON w.id = m.stage_wip_log_id
                 WHERE m.record_id = r.id AND m.kind = 'backflush' AND w.period_start <> r.execution_period_start) AS other_log
  FROM wardah_internal.mfg_production_records_206 r
  UNION ALL
  SELECT 'input', i.id, i.org_id, i.mo_id, i.stage_id, i.execution_period_start, i.status, i.after_close, i.decided_at,
         to_jsonb(i) ->> 'costing_period_start', false
  FROM wardah_internal.mfg_production_inputs_206 i
)
SELECT 'LATE_LEGACY_ENTRY', e.org_id, e.id::text,
       jsonb_build_object('kind', e.kind, 'mo_id', e.mo_id, 'stage_id', e.stage_id, 'execution_period_start', e.execution_period_start,
                          'after_close', e.after_close, 'approved_after_calculation', COALESCE(e.decided_at > f.at, false),
                          'issue_on_other_month', e.other_log)
FROM entries e LEFT JOIN first_approval f ON (f.mo_id, f.stage_id, f.period_start) = (e.mo_id, e.stage_id, e.execution_period_start)
WHERE e.status = 'approved' AND e.costing_period_start IS NULL AND (e.after_close OR e.decided_at > f.at OR e.other_log)
UNION ALL
SELECT 'FROZEN_PERIOD', c.org_id, c.id::text,
       jsonb_build_object('mo_id', c.mo_id, 'stage_id', c.stage_id, 'period_start', c.period_start, 'state', c.state)
FROM wardah_internal.mfg_stage_cost_calcs_209 c WHERE c.state IN ('approved', 'posted')
UNION ALL
SELECT 'SUBMITTED_IN_FROZEN_PERIOD', e.org_id, e.id::text,
       jsonb_build_object('kind', e.kind, 'mo_id', e.mo_id, 'stage_id', e.stage_id, 'execution_period_start', e.execution_period_start)
FROM entries e
WHERE e.status = 'submitted' AND EXISTS (SELECT 1 FROM wardah_internal.mfg_stage_cost_calcs_209 c
  WHERE (c.mo_id, c.stage_id, c.period_start) = (e.mo_id, e.stage_id, e.execution_period_start) AND c.state IN ('approved', 'posted'))
UNION ALL
SELECT 'CLOSED_LOG_WITH_SUBMITTED', w.org_id, w.id::text,
       jsonb_build_object('mo_id', w.mo_id, 'stage_id', w.stage_id, 'period_start', w.period_start,
                          'submitted_records', (SELECT count(*) FROM entries e WHERE e.kind = 'record' AND e.status = 'submitted'
                            AND (e.mo_id, e.stage_id, e.execution_period_start) = (w.mo_id, w.stage_id, w.period_start)))
FROM public.stage_wip_log w
WHERE w.is_closed IS TRUE AND EXISTS (SELECT 1 FROM entries e WHERE e.kind = 'record' AND e.status = 'submitted'
  AND (e.mo_id, e.stage_id, e.execution_period_start) = (w.mo_id, w.stage_id, w.period_start))
UNION ALL
SELECT 'AFTER_CLOSE_APPROVED', e.org_id, e.id::text,
       jsonb_build_object('kind', e.kind, 'mo_id', e.mo_id, 'stage_id', e.stage_id, 'execution_period_start', e.execution_period_start)
FROM entries e WHERE e.status = 'approved' AND e.after_close AND e.costing_period_start IS NULL
UNION ALL
SELECT 'MOVE_WITHOUT_REFERENCE', m.org_id, m.id::text,
       jsonb_build_object('mo_id', m.mo_id, 'kind', m.kind, 'period_start', m.period_start, 'units', m.units, 'status', m.status)
FROM wardah_internal.mfg_stage_moves_209 m WHERE to_jsonb(m) ->> 'source_ref' IS NULL
UNION ALL
SELECT 'QUANTITY_NOT_FINITE', q.org_id, q.id::text, jsonb_build_object('table', q.tbl, 'status', q.status, 'values', q.vals)
FROM (
  SELECT 'mfg_production_records_206' AS tbl, r.org_id, r.id, r.status,
         jsonb_build_object('good_quantity', r.good_quantity::text, 'spoiled_quantity', r.spoiled_quantity::text) AS vals
  FROM wardah_internal.mfg_production_records_206 r
  UNION ALL
  SELECT 'mfg_production_inputs_206', i.org_id, i.id, i.status, jsonb_build_object('quantity', i.quantity::text)
  FROM wardah_internal.mfg_production_inputs_206 i
  UNION ALL
  SELECT 'mfg_stage_moves_209', m.org_id, m.id, m.status, jsonb_build_object('units', m.units::text)
  FROM wardah_internal.mfg_stage_moves_209 m
  UNION ALL
  SELECT 'mfg_stage_period_counts_209', c.org_id, c.id, c.status,
         jsonb_build_object('units', c.units::text, 'material_pct', c.material_pct::text, 'conversion_pct', c.conversion_pct::text)
  FROM wardah_internal.mfg_stage_period_counts_209 c
) q
WHERE EXISTS (SELECT 1 FROM jsonb_each_text(q.vals) v WHERE v.value IN ('NaN', 'Infinity', '-Infinity'))
UNION ALL
SELECT 'ACCOUNTING_PERIOD_MISSING', x.org_id, x.month::text, jsonb_build_object('source', string_agg(DISTINCT x.source, ',' ORDER BY x.source))
FROM (
  SELECT e.org_id, e.execution_period_start AS month, 'execution' AS source FROM entries e WHERE e.status IN ('submitted', 'approved')
  UNION ALL
  SELECT e.org_id, e.costing_period_start::date, 'costing' FROM entries e WHERE e.costing_period_start IS NOT NULL
  UNION ALL
  SELECT k.org_id, date_trunc('month', now() AT TIME ZONE k.timezone)::date, 'current'
  FROM wardah_internal.mfg_period_calendars_206 k
) x
WHERE x.month IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.accounting_periods a WHERE a.org_id = x.org_id AND x.month BETWEEN a.start_date AND a.end_date)
GROUP BY x.org_id, x.month
ORDER BY 1, 2, 3;
\if :m213
SELECT 'NO_LATE_QTY_APPROVER', o.id, o.name::text, '{}'::jsonb
FROM public.organizations o
WHERE EXISTS (SELECT 1 FROM wardah_internal.mfg_period_calendars_206 k WHERE k.org_id = o.id)
  AND NOT EXISTS (
    SELECT 1 FROM public.user_roles ur
    JOIN public.roles r ON r.id = ur.role_id AND r.is_active IS TRUE
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id AND p.permission_key = 'manufacturing.late_quantity.approve'
    JOIN public.user_organizations uo ON uo.user_id = ur.user_id AND uo.org_id = ur.org_id AND uo.is_active IS TRUE
    WHERE ur.org_id = o.id AND (ur.expires_at IS NULL OR ur.expires_at > now()))
UNION ALL
SELECT 'RECONCILIATION_PENDING', q.org_id, q.id::text,
       jsonb_build_object('record_id', q.record_id, 'mo_id', q.mo_id, 'stage_id', q.stage_id, 'target_period_start', q.target_period_start,
                          'recorded_at', q.recorded_at)
FROM wardah_internal.mfg_late_qty_reconciliations_213 q WHERE q.status = 'recorded'
UNION ALL
SELECT 'RECONCILIATION_TARGET_FROZEN', q.org_id, q.id::text,
       jsonb_build_object('record_id', q.record_id, 'mo_id', q.mo_id, 'stage_id', q.stage_id, 'target_period_start', q.target_period_start)
FROM wardah_internal.mfg_late_qty_reconciliations_213 q
WHERE q.status = 'approved' AND q.consumed_at IS NULL
  AND wardah_internal.mfg_costing_frozen_213(q.mo_id, q.stage_id, q.target_period_start)
UNION ALL
SELECT 'CLOSED_ORDER_EFFECT_OPEN', f.org_id, f.id::text,
       jsonb_build_object('entry_kind', f.entry_kind, 'entry_id', f.entry_id, 'mo_id', f.mo_id, 'costing_period_start', f.costing_period_start)
FROM wardah_internal.mfg_closed_order_late_effects_213 f WHERE f.status = 'open'
ORDER BY 1, 2, 3;
\endif
