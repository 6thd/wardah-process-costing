-- Acceptance for Migration 215, owner review 6 (2026-12-09, on head 4097223). Every case runs in a subtransaction that
-- is rolled back, and records its outcome; the run fails, listing each case as "R6_RED <case>: want ... got ...",
-- when any outcome differs. On the 4097223 body the cases marked RED below fail (CI step "RED on 4097223"); on the
-- current body all pass.
--   V  the approver reads the FG receipt rules in full through an authorized RPC, bound to the revision approved
--      V1 author attaches three rules (company, item category, item); the approver reads them with the revision and
--         approval fingerprint, approves that revision; the rules read = the rules of the approved version, level by
--         level, reference by reference, option by option                                    (RED on 4097223: no RPC)
--      V2 read before the rules (none, not in the fingerprint), rules attached, approval of that read refused
--                                                                                            (RED on 4097223: no RPC)
--      V3 who may read: plain member refused; a user with only the explicit approve key reads; another organization's
--         admin does not find the draft                                                      (RED on 4097223: no RPC)
--   P  replay contract of the 205 draft creation after rules changed payload_hash
--      P1 same key, same author, same content after the rules: replay of the same draft, current revision, nothing
--         created, no audit row, rules kept                                    (RED on 4097223: IDEMPOTENCY_CONFLICT)
--      P2 same key, other content: COST_POLICY_IDEMPOTENCY_CONFLICT
--      P3 same key and content, another author: COST_POLICY_IDEMPOTENCY_CONFLICT
--      P4 after approval: replay returns the approved draft, creates no draft or version   (RED on 4097223: conflict)
--      P5 after a 205 edit of the payload: the original content is a conflict (205 contract unchanged)
-- One transaction, rolled back. Run from scripts/ci/fresh-db as the owner:
--   psql -X -v ON_ERROR_STOP=1 -d <db> -f acceptance_215_review6.sql
\set ON_ERROR_STOP on
BEGIN;
DO $chk$
BEGIN
  IF to_regclass('wardah_internal.mfg_stage_cost_postings_215') IS NULL THEN
    RAISE EXCEPTION 'MC215_NOT_APPLIED';
  END IF;
END
$chk$;
SET TimeZone = 'UTC';
\ir acceptance_215_fixtures.sql

CREATE TEMP TABLE r6 (n serial PRIMARY KEY, label text, want text, got text);
-- Outcome of p_call as p_user: the result as text, or SQLSTATE:message (never raises).
CREATE FUNCTION pg_temp.out(p_user text, p_call text) RETURNS text LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text;
BEGIN
  SELECT COALESCE((SELECT id::text FROM mc_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  BEGIN
    EXECUTE 'SELECT (' || p_call || ')::text' INTO v_got;
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  RETURN v_got;
END
$fn$;
CREATE FUNCTION pg_temp.rec6(p_label text, p_want text, p_got text) RETURNS void LANGUAGE sql AS $fn$
  INSERT INTO r6 (label, want, got) VALUES (p_label, p_want, p_got) $fn$;
-- The content of a second version draft of M (effective tomorrow), as the client sends it.
CREATE FUNCTION pg_temp.content6() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT jsonb_build_object(
    'effective_from', (wardah_internal.mfg_cost_policy_org_today_204(current_setting('mc.org')::uuid, true) + 1)::text,
    'labor_cost_source', 'work_center_rate', 'default_labor_rate_per_hour', 12, 'pin_event', 'mo_created',
    'overhead_pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'name', 'Machine overhead', 'basis', 'machine_hours',
      'rate', 10, 'activity', 'run', 'budgets', jsonb_build_array('ELECTRICITY'))),
    'work_center_rules', jsonb_build_array(
      jsonb_build_object('work_center_id', pg_temp.wc('WC-R'), 'labor_rate_per_hour', 12,
        'pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10))),
      jsonb_build_object('work_center_id', pg_temp.wc('WC-F'), 'labor_rate_per_hour', 12,
        'pools', jsonb_build_array(jsonb_build_object('pool_code', 'MACHINE_OH', 'applies', true, 'rate', 10)))),
    'budgets', jsonb_build_array(jsonb_build_object('budget_code', 'ELECTRICITY', 'gl_account_id', pg_temp.acc('5101'),
      'setup_related', false, 'amount', 9000))) $fn$;
CREATE FUNCTION pg_temp.expected6() RETURNS integer LANGUAGE sql AS $fn$
  SELECT max(version_no) FROM wardah_internal.mfg_cost_policy_versions WHERE org_id = current_setting('mc.org')::uuid $fn$;
-- p_expected: the expected latest version number the original request carried (default: the current latest).
CREATE FUNCTION pg_temp.create6(p_user text, p_key uuid, p_content jsonb, p_expected integer DEFAULT NULL) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out(p_user, format('public.rpc_create_mfg_cost_policy_draft_205(%L, %L::jsonb, %s, %L)',
    current_setting('mc.org'), p_content, COALESCE(p_expected, pg_temp.expected6()), p_key)) $fn$;
-- The three-level rules: company on_period_costing, category Bags on_completion, item FG-P on_period_costing.
CREATE FUNCTION pg_temp.rules6() RETURNS jsonb LANGUAGE sql AS $fn$
  SELECT jsonb_build_array(
    jsonb_build_object('level', 'item', 'ref_id', '52150215-0000-0000-0000-0000000001a1', 'option', 'on_period_costing'),
    jsonb_build_object('level', 'company', 'option', 'on_period_costing'),
    jsonb_build_object('level', 'item_category', 'ref_id', '52150215-0000-0000-0000-0000000009c1', 'option', 'on_completion')) $fn$;
-- A rules array as a canonical text: level:ref:option, sorted.
CREATE FUNCTION pg_temp.canon(p_rules jsonb) RETURNS text LANGUAGE sql AS $fn$
  SELECT COALESCE(string_agg(concat_ws(':', r->>'level', COALESCE(r->>'ref_id', '-'), r->>'option'), ','
                             ORDER BY r->>'level', COALESCE(r->>'ref_id', '-')), 'none')
  FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_rules) = 'array' THEN p_rules ELSE '[]'::jsonb END) r $fn$;
CREATE FUNCTION pg_temp.read6(p_user text, p_org text, p_draft uuid) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out(p_user, format('public.rpc_get_mfg_fg_receipt_rules_215(%L, %L)', p_org, p_draft)) $fn$;
CREATE FUNCTION pg_temp.approve6(p_draft uuid, p_revision integer) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out('admin2', format('public.rpc_approve_mfg_cost_policy_draft_205(%L, %L, %s)', current_setting('mc.org'), p_draft, p_revision)) $fn$;
CREATE FUNCTION pg_temp.attach6(p_draft uuid, p_rules jsonb) RETURNS text LANGUAGE sql AS $fn$
  SELECT pg_temp.out('admin', format('public.rpc_set_mfg_fg_receipt_rules_215(%L, %L, %L::jsonb)', current_setting('mc.org'), p_draft, p_rules)) $fn$;
CREATE FUNCTION pg_temp.is_json(p text) RETURNS boolean LANGUAGE sql AS $fn$ SELECT left(p, 1) = '{' $fn$;

-- ---------------------------------------------------------------------
-- V. The approver's read of the rules.
-- ---------------------------------------------------------------------
DO $v$
DECLARE
  v_d uuid;
  v_read text;
  v_after text;
  v_got text;
  v_r0 integer;
BEGIN
  -- V1
  BEGIN
    v_d := (pg_temp.create6('admin', gen_random_uuid(), pg_temp.content6())::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('V1 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    v_read := pg_temp.read6('admin2', current_setting('mc.org'), v_d);
    IF NOT pg_temp.is_json(v_read) THEN
      v_got := 'read ' || v_read;
    ELSE
      v_got := 'read rev ' || ((v_read::jsonb->>'revision')::integer
                               = (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d))::text
               || ' fingerprint ' || ((v_read::jsonb->>'approval_fingerprint')
                               = (SELECT payload_hash FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d))::text
               || ' bound ' || (v_read::jsonb->>'rules_in_fingerprint')
               || ' rules ' || pg_temp.canon(v_read::jsonb->'rules');
      v_got := v_got || ' | approve ' || pg_temp.approve6(v_d, (v_read::jsonb->>'revision')::integer);
      v_after := pg_temp.read6('admin2', current_setting('mc.org'), v_d);
      v_got := v_got || ' | ' || (v_after::jsonb->>'status') || ' v' || (v_after::jsonb->>'version_no')
               || ' version rules ' || pg_temp.canon(v_after::jsonb->'version_rules')
               || ' match ' || (pg_temp.canon(v_after::jsonb->'version_rules') = pg_temp.canon(v_read::jsonb->'rules'))::text
               || ' table ' || (pg_temp.canon(v_read::jsonb->'rules') = (
                    SELECT string_agg(concat_ws(':', r.level, COALESCE(r.ref_id::text, '-'), r.option), ',' ORDER BY r.level, COALESCE(r.ref_id::text, '-'))
                    FROM wardah_internal.mfg_fg_receipt_rules_215 r JOIN wardah_internal.mfg_cost_policy_versions v ON v.id = r.policy_version_id
                    WHERE v.idempotency_key = v_d))::text;
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('V1 approver reads the three-level rules with the revision and approves them',
    'read rev true fingerprint true bound true rules company:-:on_period_costing,item:52150215-0000-0000-0000-0000000001a1:on_period_costing,'
    || 'item_category:52150215-0000-0000-0000-0000000009c1:on_completion | approve {'
    || '%| approved v2 version rules company:-:on_period_costing,item:52150215-0000-0000-0000-0000000001a1:on_period_costing,'
    || 'item_category:52150215-0000-0000-0000-0000000009c1:on_completion match true table true', v_got);
  -- V2
  BEGIN
    v_d := (pg_temp.create6('admin', gen_random_uuid(), pg_temp.content6())::jsonb)->>'draft_id';
    v_read := pg_temp.read6('admin2', current_setting('mc.org'), v_d);
    IF NOT pg_temp.is_json(v_read) THEN
      v_got := 'read ' || v_read;
    ELSE
      v_r0 := (v_read::jsonb->>'revision')::integer;
      v_got := 'before: rules ' || pg_temp.canon(v_read::jsonb->'rules') || ' bound ' || (v_read::jsonb->>'rules_in_fingerprint');
      PERFORM pg_temp.eq('V2 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
      v_got := v_got || ' | approve the read ' || pg_temp.approve6(v_d, v_r0);
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('V2 read before the rules, approval of that read',
    'before: rules none bound false | approve the read 22023:COST_POLICY_DRAFT_REVISION_CONFLICT', v_got);
  -- V3
  BEGIN
    v_d := (pg_temp.create6('admin', gen_random_uuid(), pg_temp.content6())::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('V3 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    v_got := 'member ' || pg_temp.read6('member', current_setting('mc.org'), v_d);
    v_got := v_got || ' | whset before the key ' || pg_temp.read6('whset', current_setting('mc.org'), v_d);
    INSERT INTO public.role_permissions (role_id, permission_id)
    SELECT '52150215-0000-0000-0000-0000000000c7'::uuid, p.id FROM public.permissions p
    WHERE p.permission_key = 'manufacturing.cost_policy.approve' ON CONFLICT DO NOTHING;
    v_read := pg_temp.read6('whset', current_setting('mc.org'), v_d);
    v_got := v_got || ' | whset with the approve key ' || CASE WHEN pg_temp.is_json(v_read)
               THEN 'rules ' || (jsonb_array_length(v_read::jsonb->'rules'))::text ELSE v_read END;
    v_got := v_got || ' | other org admin ' || pg_temp.read6('b_admin', '52150215-0000-0000-0000-0000000000b1', v_d);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('V3 who may read the rules',
    'member 42501:MANUFACTURING_SETTINGS_READ_DENIED | whset before the key 42501:MANUFACTURING_SETTINGS_READ_DENIED'
    || ' | whset with the approve key rules 3 | other org admin P0002:MFG_COST_POLICY_DRAFT_NOT_FOUND', v_got);
END
$v$;

-- ---------------------------------------------------------------------
-- P. Replay of the draft creation with the original key and content after the rules.
-- ---------------------------------------------------------------------
DO $p$
DECLARE
  v_key uuid;
  v_c jsonb;
  v_d uuid;
  v_res text;
  v_got text;
  v_n_drafts bigint;
  v_n_audit bigint;
  v_n_versions bigint;
  v_hash text;
BEGIN
  -- P1
  BEGIN
    v_key := gen_random_uuid();
    v_c := pg_temp.content6();
    v_d := (pg_temp.create6('admin', v_key, v_c)::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('P1 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    v_hash := (SELECT payload_hash FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d);
    v_n_drafts := (SELECT count(*) FROM wardah_internal.mfg_cost_policy_drafts_205);
    v_n_audit := (SELECT count(*) FROM public.audit_logs);
    v_res := pg_temp.create6('admin', v_key, v_c);
    IF pg_temp.is_json(v_res) THEN
      v_got := concat_ws(' ', 'replayed', v_res::jsonb->>'replayed', 'same draft', ((v_res::jsonb->>'draft_id')::uuid = v_d)::text,
                         'revision', v_res::jsonb->>'revision', 'status', v_res::jsonb->>'status',
                         'rules attached', v_res::jsonb->>'fg_receipt_rules_attached',
                         'drafts +', (SELECT count(*) FROM wardah_internal.mfg_cost_policy_drafts_205) - v_n_drafts,
                         'audit +', (SELECT count(*) FROM public.audit_logs) - v_n_audit,
                         'fingerprint kept', ((SELECT payload_hash FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d) = v_hash)::text,
                         'rules', pg_temp.canon((SELECT rules FROM wardah_internal.mfg_fg_receipt_draft_rules_215 WHERE draft_id = v_d)));
    ELSE
      v_got := v_res;
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('P1 replay with the original key and content after the rules',
    'replayed true same draft true revision 2 status draft rules attached true drafts + 0 audit + 0 fingerprint kept true rules '
    || 'company:-:on_period_costing,item:52150215-0000-0000-0000-0000000001a1:on_period_costing,item_category:52150215-0000-0000-0000-0000000009c1:on_completion',
    v_got);
  -- P2, P3
  BEGIN
    v_key := gen_random_uuid();
    v_c := pg_temp.content6();
    v_d := (pg_temp.create6('admin', v_key, v_c)::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('P2 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    v_got := pg_temp.create6('admin', v_key, v_c || jsonb_build_object('default_labor_rate_per_hour', 13));
    v_res := pg_temp.create6('admin2', v_key, v_c);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('P2 same key, other content', '22023:COST_POLICY_IDEMPOTENCY_CONFLICT', v_got);
  PERFORM pg_temp.rec6('P3 same key and content, another author', '22023:COST_POLICY_IDEMPOTENCY_CONFLICT', v_res);
  -- P4
  BEGIN
    v_key := gen_random_uuid();
    v_c := pg_temp.content6();
    v_d := (pg_temp.create6('admin', v_key, v_c)::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('P4 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    PERFORM pg_temp.eq('P4 approved', pg_temp.approve6(v_d, (SELECT revision FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d)) LIKE '{%', true);
    v_n_drafts := (SELECT count(*) FROM wardah_internal.mfg_cost_policy_drafts_205);
    v_n_versions := (SELECT count(*) FROM wardah_internal.mfg_cost_policy_versions);
    -- the original request: its expected latest version is the one before this approval
    v_res := pg_temp.create6('admin', v_key, v_c, (SELECT expected_latest_version_no FROM wardah_internal.mfg_cost_policy_drafts_205 WHERE id = v_d));
    IF pg_temp.is_json(v_res) THEN
      v_got := concat_ws(' ', 'replayed', v_res::jsonb->>'replayed', 'same draft', ((v_res::jsonb->>'draft_id')::uuid = v_d)::text,
                         'status', v_res::jsonb->>'status',
                         'drafts +', (SELECT count(*) FROM wardah_internal.mfg_cost_policy_drafts_205) - v_n_drafts,
                         'versions +', (SELECT count(*) FROM wardah_internal.mfg_cost_policy_versions) - v_n_versions);
    ELSE
      v_got := v_res;
    END IF;
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('P4 replay after approval', 'replayed true same draft true status approved drafts + 0 versions + 0', v_got);
  -- P5
  BEGIN
    v_key := gen_random_uuid();
    v_c := pg_temp.content6();
    v_d := (pg_temp.create6('admin', v_key, v_c)::jsonb)->>'draft_id';
    PERFORM pg_temp.eq('P5 rules attached', left(pg_temp.attach6(v_d, pg_temp.rules6()), 1), '{');
    PERFORM pg_temp.sc('admin', 'P5 205 edit', format('public.rpc_update_mfg_cost_policy_draft_205(%L, %L, %L::jsonb, %s)',
      current_setting('mc.org'), v_d, v_c || jsonb_build_object('default_labor_rate_per_hour', 13), pg_temp.expected6()));
    v_got := pg_temp.create6('admin', v_key, v_c);
    RAISE EXCEPTION 'MC215_PROBE_ROLLBACK';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'MC215_PROBE_ROLLBACK' THEN RAISE; END IF;
  END;
  PERFORM pg_temp.rec6('P5 original content after a 205 edit of the payload', '22023:COST_POLICY_IDEMPOTENCY_CONFLICT', v_got);
END
$p$;

-- Report and verdict. A want may hold one '%' (any text).
SELECT 'R6_RED ' || label || ': want ' || want || ' got ' || got AS red FROM r6 WHERE got NOT LIKE '%' || want || '%' ORDER BY n;
SELECT 'R6 ' || label || ': ' || got AS outcome FROM r6 WHERE got LIKE '%' || want || '%' ORDER BY n;
DO $verdict$
BEGIN
  IF EXISTS (SELECT 1 FROM r6 WHERE got NOT LIKE '%' || want || '%') THEN
    RAISE EXCEPTION 'MC215_REVIEW6_FAILED (% of % cases)', (SELECT count(*) FROM r6 WHERE got NOT LIKE '%' || want || '%'), (SELECT count(*) FROM r6);
  END IF;
END
$verdict$;
SELECT 'MC215 REVIEW6: ALL PASS (' || (SELECT count(*) FROM r6) || ' cases, ' || count(*) || ' checks)' FROM mc_checks;
ROLLBACK;
