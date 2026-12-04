-- Migration 211 readiness report (owner condition, 2026-12-04). READ ONLY: run before applying 211, on the target
-- database, inside a read-only transaction, e.g.
--   psql -X -At -F '|' -v ON_ERROR_STOP=1 -c 'SET default_transaction_read_only = on' -f readiness_211.sql
-- It changes nothing and grants nothing. Every row is a decision for the owner, not an automatic fix.
--
-- One row per finding: finding | org_id | subject | detail (json)
--   ORG_WITHOUT_CALENDAR       an organization with manufacturing activity (an order in draft, confirmed, in_progress
--                              or on_hold, or an open stage WIP log) and no 206 period calendar in force today: after
--                              211 its issue screen, manual issue, automatic issue (production record approval),
--                              auto-open and open_stage_wip are refused (Q3). Documented exception: a direct client
--                              INSERT of a whole-month stage WIP log is NOT refused (the month trigger reads the row
--                              alone), but it does not let the organization issue anything.
--   LOG_NOT_CALENDAR_MONTH     a stage WIP log whose bounds are not one whole calendar month: 211 leaves it as it is
--                              (it still takes issues while open); 209 refuses to cost it (STAGE_COST_PERIOD_MISMATCH).
--   OPEN_LOGS_OVERLAP          two open logs of the same order and stage with overlapping bounds: an issue on a date
--                              both cover is refused (AMBIGUOUS_OPEN_STAGE_WIP_LOG).
--   USER_LACKS_OPEN_PERMISSION an active member who can issue materials (manufacturing.material_consumption.consume) or
--                              approve production records (manufacturing.production_records.approve) but does not hold
--                              manufacturing.stage_costs.create: after 211 their first issue of a month on a stage with
--                              no log for that month is refused (WIP_CREATE_PERMISSION_DENIED) until someone who holds
--                              the key issues first or opens the log (Q1-b). Evaluated as has_permission does (super
--                              admin, org admin for non-sensitive keys, active unexpired role with the exact key).
WITH member AS (
  SELECT uo.user_id, uo.org_id, uo.is_org_admin,
         EXISTS (SELECT 1 FROM public.super_admins s WHERE s.user_id = uo.user_id AND s.is_active) AS is_super
  FROM public.user_organizations uo WHERE uo.is_active IS TRUE
), granted AS (
  SELECT ur.user_id, ur.org_id, p.permission_key
  FROM public.user_roles ur
  JOIN public.user_organizations uo ON uo.user_id = ur.user_id AND uo.org_id = ur.org_id AND uo.is_active IS TRUE
  JOIN public.roles r ON r.id = ur.role_id AND r.org_id = ur.org_id AND COALESCE(r.is_active, true)
  JOIN public.role_permissions rp ON rp.role_id = r.id
  JOIN public.permissions p ON p.id = rp.permission_id
  WHERE ur.expires_at IS NULL OR ur.expires_at > now()
), holds AS (
  SELECT m.user_id, m.org_id, k.key,
         m.is_super OR (m.is_org_admin AND NOT COALESCE(public.wardah_is_sensitive_permission(k.key), false))
         OR EXISTS (SELECT 1 FROM granted g WHERE g.user_id = m.user_id AND g.org_id = m.org_id AND g.permission_key = k.key) AS has
  FROM member m
  CROSS JOIN (VALUES ('manufacturing.material_consumption.consume'), ('manufacturing.production_records.approve'),
                     ('manufacturing.stage_costs.create')) k(key)
)
SELECT 'ORG_WITHOUT_CALENDAR' AS finding, o.id AS org_id, o.name::text AS subject,
       jsonb_build_object('organization_timezone', o.timezone,
         'active_orders', (SELECT count(*) FROM public.manufacturing_orders mo
                           WHERE mo.org_id = o.id AND mo.status IN ('draft', 'confirmed', 'in_progress', 'on_hold')),
         'open_logs', (SELECT count(*) FROM public.stage_wip_log w WHERE w.org_id = o.id AND NOT COALESCE(w.is_closed, false))) AS detail
FROM public.organizations o
WHERE (EXISTS (SELECT 1 FROM public.manufacturing_orders mo
               WHERE mo.org_id = o.id AND mo.status IN ('draft', 'confirmed', 'in_progress', 'on_hold'))
       OR EXISTS (SELECT 1 FROM public.stage_wip_log w WHERE w.org_id = o.id AND NOT COALESCE(w.is_closed, false)))
  AND NOT EXISTS (SELECT 1 FROM wardah_internal.mfg_period_calendars_206 c
                  WHERE c.org_id = o.id AND (now() AT TIME ZONE c.timezone)::date >= c.effective_from)
UNION ALL
SELECT 'LOG_NOT_CALENDAR_MONTH', w.org_id, w.id::text,
       jsonb_build_object('mo_id', w.mo_id, 'stage_id', w.stage_id, 'period_start', w.period_start,
                          'period_end', w.period_end, 'is_closed', COALESCE(w.is_closed, false))
FROM public.stage_wip_log w
WHERE w.period_start <> date_trunc('month', w.period_start)::date
   OR w.period_end <> (w.period_start + interval '1 month' - interval '1 day')::date
UNION ALL
SELECT 'OPEN_LOGS_OVERLAP', a.org_id, a.id::text || ' ~ ' || b.id::text,
       jsonb_build_object('mo_id', a.mo_id, 'stage_id', a.stage_id,
                          'first', jsonb_build_array(a.period_start, a.period_end),
                          'second', jsonb_build_array(b.period_start, b.period_end))
FROM public.stage_wip_log a
JOIN public.stage_wip_log b ON b.org_id = a.org_id AND b.mo_id = a.mo_id AND b.stage_id = a.stage_id AND b.id > a.id
 AND NOT COALESCE(b.is_closed, false) AND b.period_start <= a.period_end AND a.period_start <= b.period_end
WHERE NOT COALESCE(a.is_closed, false)
UNION ALL
SELECT 'USER_LACKS_OPEN_PERMISSION', h.org_id, h.user_id::text,
       jsonb_build_object('consume', bool_or(h.has) FILTER (WHERE h.key = 'manufacturing.material_consumption.consume'),
                          'approve_production', bool_or(h.has) FILTER (WHERE h.key = 'manufacturing.production_records.approve'))
FROM holds h
GROUP BY h.org_id, h.user_id
HAVING bool_or(h.has) FILTER (WHERE h.key IN ('manufacturing.material_consumption.consume', 'manufacturing.production_records.approve'))
   AND NOT bool_or(h.has) FILTER (WHERE h.key = 'manufacturing.stage_costs.create')
ORDER BY 1, 2, 3;
