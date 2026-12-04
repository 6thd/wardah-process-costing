-- Acceptance for Migration 210 (accounting period permissions, #162; decision paper هـ3 option 2, E3 (ج) and (د)).
-- Runs on a fresh database through 210. Fixtures are written as the table owner; every client action goes through
-- the role authenticated with a JWT subject, as PostgREST would run it. Sections:
--    1. catalog: four keys, explicit-only template exclusion, function and table ACLs, triggers
--    2. generate: refusals (unauthenticated, member, other org), grant, Org Admin bypass, idempotency, audit
--    3. close: refusals, grant, Org Admin bypass, no-op without audit
--    4. reopen (explicit grant only): Org Admin, Super Admin, closer, expired role, inactive role, inactive membership,
--       other org all refused; granted user succeeds; revocation takes effect at once
--    5. direct table writes refused for authenticated (member and Org Admin), anon and service_role (E3 ج)
--    6. permanent close (explicit grant only); permanently_closed never returns, by RPC or by owner write (E3 د);
--       owner DELETE/TRUNCATE/bounds guards; assert_period_open still refuses posting into closed periods
--    7. audit rows: one per effective change, none for refusals or no-ops
--    8. create_role_from_template: a wildcard template grants generate/close only
-- Prints ACCOUNTING_PERIOD_RBAC_210_ACCEPTANCE_OK. Rolled back at the end.
\set ON_ERROR_STOP on

BEGIN;

-- ---------------------------------------------------------------------
-- 1. Catalog (first, so the suite is RED before 210).
-- ---------------------------------------------------------------------
DO $catalog$
DECLARE
  v_src text;
  r record;
BEGIN
  IF (SELECT count(*) FROM public.permissions p JOIN public.modules m ON m.id = p.module_id
      WHERE m.name = 'accounting' AND p.permission_key IN ('accounting.periods.generate', 'accounting.periods.close',
            'accounting.periods.reopen', 'accounting.periods.permanent_close')) <> 4 THEN
    RAISE EXCEPTION 'AP210_PERMISSION_KEYS: the four accounting.periods.* keys are missing';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc
  WHERE oid = 'public.create_role_from_template(uuid,uuid,character varying,uuid)'::regprocedure;
  IF v_src NOT LIKE '%''accounting.periods.reopen''%' OR v_src NOT LIKE '%''accounting.periods.permanent_close''%'
     OR v_src LIKE '%''accounting.periods.close''%' OR v_src LIKE '%''accounting.periods.generate''%' THEN
    RAISE EXCEPTION 'AP210_TEMPLATE_EXCLUSION';
  END IF;
  FOR r IN SELECT unnest(ARRAY['anon', 'authenticated', 'service_role']) AS role LOOP
    IF has_table_privilege(r.role, 'public.accounting_periods', 'INSERT')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'UPDATE')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'DELETE')
       OR has_table_privilege(r.role, 'public.accounting_periods', 'TRUNCATE') THEN
      RAISE EXCEPTION 'AP210_TABLE_WRITE_GRANT: %', r.role;
    END IF;
    IF has_function_privilege(r.role, 'wardah_internal.accounting_period_require_explicit_210(uuid,text)', 'EXECUTE')
       OR has_function_privilege(r.role, 'wardah_internal.accounting_periods_guard_210()', 'EXECUTE') THEN
      RAISE EXCEPTION 'AP210_INTERNAL_FUNCTION_ACL: %', r.role;
    END IF;
  END LOOP;
  IF has_table_privilege('anon', 'public.accounting_periods', 'SELECT')
     OR NOT has_table_privilege('authenticated', 'public.accounting_periods', 'SELECT') THEN
    RAISE EXCEPTION 'AP210_TABLE_READ_GRANT';
  END IF;
  -- The RPC ACLs are those of migration 79 (authenticated + service_role; never PUBLIC or anon).
  IF has_function_privilege('anon', 'public.rpc_set_period_status(text,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.rpc_generate_fiscal_periods(integer,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.rpc_set_period_status(text,text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.rpc_generate_fiscal_periods(integer,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.rpc_list_periods(integer,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'AP210_RPC_ACL';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.accounting_periods'::regclass AND tgenabled = 'O'
      AND tgname IN ('accounting_periods_guard_210', 'accounting_periods_truncate_guard_210')) <> 2 THEN
    RAISE EXCEPTION 'AP210_TRIGGERS';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'accounting_periods'
                 AND policyname = 'accounting_periods_org_isolation') THEN
    RAISE EXCEPTION 'AP210_READ_POLICY_MISSING';
  END IF;
  RAISE NOTICE 'AP210 1 catalog OK';
END
$catalog$;

-- ---------------------------------------------------------------------
-- Fixtures (as owner).
-- ---------------------------------------------------------------------
INSERT INTO public.organizations (id, name, code) VALUES
  ('52100210-0000-0000-0000-0000000000a1', 'AP210 A', 'AP210-A'),
  ('52100210-0000-0000-0000-0000000000b1', 'AP210 B', 'AP210-B');
CREATE TEMP TABLE ap_users (k text PRIMARY KEY, id uuid, org uuid, admin boolean, active boolean);
INSERT INTO ap_users VALUES
  ('admin',    '52100210-0000-0000-0000-000000000a01', '52100210-0000-0000-0000-0000000000a1', true,  true),  -- Org Admin, no role
  ('super',    '52100210-0000-0000-0000-000000000a02', '52100210-0000-0000-0000-0000000000a1', false, true),  -- Super Admin + member
  ('member',   '52100210-0000-0000-0000-000000000a03', '52100210-0000-0000-0000-0000000000a1', false, true),  -- plain member
  ('gen',      '52100210-0000-0000-0000-000000000a04', '52100210-0000-0000-0000-0000000000a1', false, true),  -- generate
  ('closer',   '52100210-0000-0000-0000-000000000a05', '52100210-0000-0000-0000-0000000000a1', false, true),  -- close
  ('reopener', '52100210-0000-0000-0000-000000000a06', '52100210-0000-0000-0000-0000000000a1', false, true),  -- reopen
  ('perm',     '52100210-0000-0000-0000-000000000a07', '52100210-0000-0000-0000-0000000000a1', false, true),  -- permanent_close
  ('expired',  '52100210-0000-0000-0000-000000000a08', '52100210-0000-0000-0000-0000000000a1', false, true),  -- reopen, expired
  ('offrole',  '52100210-0000-0000-0000-000000000a09', '52100210-0000-0000-0000-0000000000a1', false, true),  -- reopen, role inactive
  ('gone',     '52100210-0000-0000-0000-000000000a0a', '52100210-0000-0000-0000-0000000000a1', false, false), -- reopen, membership inactive
  ('adminx',   '52100210-0000-0000-0000-000000000a0b', '52100210-0000-0000-0000-0000000000a1', true,  true),  -- Org Admin + explicit role
  ('b_admin',  '52100210-0000-0000-0000-000000000b01', '52100210-0000-0000-0000-0000000000b1', true,  true),  -- Org Admin of B
  ('b_reopen', '52100210-0000-0000-0000-000000000b02', '52100210-0000-0000-0000-0000000000b1', false, true);  -- reopen in B only
GRANT SELECT ON ap_users TO authenticated;
INSERT INTO auth.users (id, email) SELECT id, k || '@ap210.example.test' FROM ap_users;
INSERT INTO public.user_organizations (user_id, org_id, role, is_active, is_org_admin)
SELECT id, org, CASE WHEN admin THEN 'admin' ELSE 'user' END, true, admin FROM ap_users;
INSERT INTO public.super_admins (user_id, email, is_active)
VALUES ('52100210-0000-0000-0000-000000000a02', 'super@ap210.example.test', true);
INSERT INTO public.roles (id, org_id, name, name_ar, is_active) VALUES
  ('52100210-0000-0000-0000-0000000000c1', '52100210-0000-0000-0000-0000000000a1', 'AP210 generate', 'توليد', true),
  ('52100210-0000-0000-0000-0000000000c2', '52100210-0000-0000-0000-0000000000a1', 'AP210 close', 'إغلاق', true),
  ('52100210-0000-0000-0000-0000000000c3', '52100210-0000-0000-0000-0000000000a1', 'AP210 reopen', 'إعادة فتح', true),
  ('52100210-0000-0000-0000-0000000000c4', '52100210-0000-0000-0000-0000000000a1', 'AP210 permanent', 'إقفال نهائي', true),
  ('52100210-0000-0000-0000-0000000000c5', '52100210-0000-0000-0000-0000000000a1', 'AP210 reopen off', 'معطل', false),
  ('52100210-0000-0000-0000-0000000000c6', '52100210-0000-0000-0000-0000000000a1', 'AP210 controller', 'مراقب', true),
  ('52100210-0000-0000-0000-0000000000c7', '52100210-0000-0000-0000-0000000000b1', 'AP210 B reopen', 'إعادة فتح ب', true);
INSERT INTO public.role_permissions (role_id, permission_id)
SELECT r.role_id::uuid, p.id FROM (VALUES
  ('52100210-0000-0000-0000-0000000000c1', 'accounting.periods.generate'),
  ('52100210-0000-0000-0000-0000000000c2', 'accounting.periods.close'),
  ('52100210-0000-0000-0000-0000000000c3', 'accounting.periods.reopen'),
  ('52100210-0000-0000-0000-0000000000c4', 'accounting.periods.permanent_close'),
  ('52100210-0000-0000-0000-0000000000c5', 'accounting.periods.reopen'),
  ('52100210-0000-0000-0000-0000000000c6', 'accounting.periods.reopen'),
  ('52100210-0000-0000-0000-0000000000c6', 'accounting.periods.permanent_close'),
  ('52100210-0000-0000-0000-0000000000c7', 'accounting.periods.reopen')
) r(role_id, key) JOIN public.permissions p ON p.permission_key = r.key;
INSERT INTO public.user_roles (user_id, role_id, org_id, expires_at)
SELECT u.id, r.role_id::uuid, u.org, r.expires FROM (VALUES
  ('gen',      '52100210-0000-0000-0000-0000000000c1', NULL::timestamptz),
  ('closer',   '52100210-0000-0000-0000-0000000000c2', NULL),
  ('reopener', '52100210-0000-0000-0000-0000000000c3', NULL),
  ('perm',     '52100210-0000-0000-0000-0000000000c4', NULL),
  ('expired',  '52100210-0000-0000-0000-0000000000c3', now() - interval '1 day'),
  ('offrole',  '52100210-0000-0000-0000-0000000000c5', NULL),
  ('gone',     '52100210-0000-0000-0000-0000000000c3', NULL),
  ('adminx',   '52100210-0000-0000-0000-0000000000c6', NULL),
  ('b_reopen', '52100210-0000-0000-0000-0000000000c7', NULL)
) r(k, role_id, expires) JOIN ap_users u ON u.k = r.k;
-- The role is assigned while the membership is active (175 requires it), then the membership ends.
UPDATE public.user_organizations uo SET is_active = false
FROM ap_users u WHERE u.id = uo.user_id AND u.org = uo.org_id AND NOT u.active;

-- Runs p_call as p_user (NULL: no JWT subject) under p_role and requires p_expected ('OK' or text contained in
-- SQLSTATE:message). A refused call leaves no trace (the block's subtransaction is rolled back).
CREATE FUNCTION pg_temp.ap(p_user text, p_label text, p_call text, p_expected text DEFAULT 'OK',
                           p_role text DEFAULT 'authenticated') RETURNS jsonb
LANGUAGE plpgsql AS $fn$
DECLARE v_got text; v_uid text; v_res jsonb;
BEGIN
  SELECT COALESCE((SELECT id::text FROM ap_users WHERE k = p_user), '') INTO v_uid;
  PERFORM set_config('request.jwt.claim.sub', v_uid, true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', NULLIF(v_uid, ''), 'role', p_role)::text, true);
  PERFORM set_config('role', p_role, true);
  BEGIN
    EXECUTE p_call INTO v_res;
    v_got := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_got := SQLSTATE || ':' || SQLERRM;
  END;
  PERFORM set_config('role', 'none', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claims', '', true);
  IF (p_expected = 'OK' AND v_got <> 'OK') OR position(p_expected IN v_got) = 0 THEN
    RAISE EXCEPTION 'AP210_EXPECT_FAILED [%]: expected % got %', p_label, p_expected, v_got;
  END IF;
  RETURN v_res;
END
$fn$;
CREATE FUNCTION pg_temp.eq(p_label text, p_got anycompatible, p_want anycompatible) RETURNS void LANGUAGE plpgsql AS $fn$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'AP210_VALUE_MISMATCH [%]: got % want %', p_label, p_got, p_want;
  END IF;
END
$fn$;
CREATE FUNCTION pg_temp.gen(p_year integer, p_org text DEFAULT 'A') RETURNS text LANGUAGE sql AS $fn$
  SELECT format('SELECT public.rpc_generate_fiscal_periods(%s, %L)', p_year,
                CASE p_org WHEN 'A' THEN '52100210-0000-0000-0000-0000000000a1' ELSE '52100210-0000-0000-0000-0000000000b1' END) $fn$;
CREATE FUNCTION pg_temp.st(p_code text, p_status text, p_org text DEFAULT 'A') RETURNS text LANGUAGE sql AS $fn$
  SELECT format('SELECT public.rpc_set_period_status(%L, %L, %L)', p_code, p_status,
                CASE p_org WHEN 'A' THEN '52100210-0000-0000-0000-0000000000a1' ELSE '52100210-0000-0000-0000-0000000000b1' END) $fn$;
CREATE FUNCTION pg_temp.status(p_code text) RETURNS text LANGUAGE sql AS $fn$
  SELECT status FROM public.accounting_periods
  WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = p_code $fn$;
CREATE FUNCTION pg_temp.audits() RETURNS bigint LANGUAGE sql AS $fn$
  SELECT count(*) FROM public.audit_logs
  WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND action LIKE 'accounting.period.%' $fn$;

-- ---------------------------------------------------------------------
-- 2. Generate.
-- ---------------------------------------------------------------------
DO $generate$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ap(NULL, 'generate unauthenticated', pg_temp.gen(2031), 'TENANT_MISSING');
  PERFORM pg_temp.ap('member', 'generate member', pg_temp.gen(2031), '42501:ACCOUNTING_PERIOD_PERMISSION_DENIED: accounting.periods.generate');
  PERFORM pg_temp.ap('closer', 'generate closer', pg_temp.gen(2031), 'ACCOUNTING_PERIOD_PERMISSION_DENIED');
  PERFORM pg_temp.ap('gone', 'generate inactive member', pg_temp.gen(2031), 'TENANT_MISSING');
  PERFORM pg_temp.ap('b_admin', 'generate other org', pg_temp.gen(2031), 'TENANT_MISSING');
  PERFORM pg_temp.ap('gen', 'generate bad year', pg_temp.gen(1999), 'INVALID_YEAR');
  PERFORM pg_temp.eq('no rows after refusals', (SELECT count(*) FROM public.accounting_periods
                     WHERE org_id = '52100210-0000-0000-0000-0000000000a1'), 0::bigint);
  PERFORM pg_temp.eq('no audit after refusals', pg_temp.audits(), 0::bigint);

  v := pg_temp.ap('gen', 'generate granted', pg_temp.gen(2031));
  PERFORM pg_temp.eq('created', (v->>'periods_created')::int, 12);
  PERFORM pg_temp.eq('audit after generate', pg_temp.audits(), 1::bigint);
  v := pg_temp.ap('admin', 'generate org admin (idempotent)', pg_temp.gen(2031));
  PERFORM pg_temp.eq('existing', (v->>'periods_existing')::int, 12);
  PERFORM pg_temp.eq('no audit for nothing created', pg_temp.audits(), 1::bigint);
  v := pg_temp.ap('super', 'generate super admin', pg_temp.gen(2032));
  PERFORM pg_temp.eq('created 2032', (v->>'periods_created')::int, 12);
  -- A claim naming an organization the caller is not a member of is ignored (get_current_tenant_id).
  PERFORM set_config('request.jwt.claim.sub', '52100210-0000-0000-0000-000000000b01', true);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', '52100210-0000-0000-0000-000000000b01', 'role', 'authenticated',
                     'org_id', '52100210-0000-0000-0000-0000000000a1')::text, true);
  PERFORM set_config('role', 'authenticated', true);
  PERFORM public.rpc_generate_fiscal_periods(2034);
  PERFORM set_config('role', 'none', true);
  PERFORM pg_temp.eq('foreign claim ignored', (SELECT count(*) FROM public.accounting_periods
                     WHERE fiscal_year = 2034 AND org_id = '52100210-0000-0000-0000-0000000000a1'), 0::bigint);
  PERFORM pg_temp.eq('foreign claim resolved to own org', (SELECT count(*) FROM public.accounting_periods
                     WHERE fiscal_year = 2034 AND org_id = '52100210-0000-0000-0000-0000000000b1'), 12::bigint);
  -- The claim-based tenant path (p_tenant NULL) resolves to the caller's own organization: org B's admin generates in B,
  -- never in A; the audit row belongs to B.
  v := pg_temp.ap('b_admin', 'generate claim path', 'SELECT public.rpc_generate_fiscal_periods(2033)');
  PERFORM pg_temp.eq('claim path created in B', (SELECT count(*) FROM public.accounting_periods
                     WHERE org_id = '52100210-0000-0000-0000-0000000000b1' AND fiscal_year = 2033), 12::bigint);
  PERFORM pg_temp.eq('claim path nothing in A', (SELECT count(*) FROM public.accounting_periods
                     WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND fiscal_year = 2033), 0::bigint);
  PERFORM pg_temp.eq('claim path audit in B', (SELECT count(*) FROM public.audit_logs
                     WHERE org_id = '52100210-0000-0000-0000-0000000000b1' AND action = 'accounting.period.generate'), 2::bigint);
  PERFORM pg_temp.eq('audit rows', pg_temp.audits(), 2::bigint);
  RAISE NOTICE 'AP210 2 generate OK';
END
$generate$;

-- ---------------------------------------------------------------------
-- 3. Close.
-- ---------------------------------------------------------------------
DO $close$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ap('member', 'close member', pg_temp.st('2031-01', 'closed'), '42501:ACCOUNTING_PERIOD_PERMISSION_DENIED: accounting.periods.close');
  PERFORM pg_temp.ap('gen', 'close generator', pg_temp.st('2031-01', 'closed'), 'ACCOUNTING_PERIOD_PERMISSION_DENIED');
  PERFORM pg_temp.ap('reopener', 'close reopener', pg_temp.st('2031-01', 'closed'), 'ACCOUNTING_PERIOD_PERMISSION_DENIED');
  PERFORM pg_temp.ap('b_admin', 'close other org', pg_temp.st('2031-01', 'closed'), 'TENANT_MISSING');
  PERFORM pg_temp.ap('b_admin', 'close own org, unknown code', pg_temp.st('2031-01', 'closed', 'B'), 'PERIOD_NOT_FOUND');
  PERFORM pg_temp.ap('b_reopen', 'reopen granted in B does not reach A', pg_temp.st('2031-01', 'open'), 'TENANT_MISSING');
  PERFORM pg_temp.ap('closer', 'close bad status', pg_temp.st('2031-01', 'frozen'), 'INVALID_STATUS');
  PERFORM pg_temp.ap('closer', 'close null status', pg_temp.st('2031-01', NULL), 'INVALID_STATUS');
  PERFORM pg_temp.eq('still open', pg_temp.status('2031-01'), 'open');

  v := pg_temp.ap('closer', 'close granted', pg_temp.st('2031-01', 'closed'));
  PERFORM pg_temp.eq('changed', (v->>'changed')::boolean, true);
  PERFORM pg_temp.eq('previous', v->>'previous_status', 'open');
  PERFORM pg_temp.ap('admin', 'close org admin', pg_temp.st('2031-02', 'closed'));
  PERFORM pg_temp.ap('admin', 'close org admin 2031-03', pg_temp.st('2031-03', 'closed'));
  PERFORM pg_temp.ap('super', 'close super admin', pg_temp.st('2031-04', 'closed'));
  PERFORM pg_temp.eq('closed', pg_temp.status('2031-01') || pg_temp.status('2031-02') || pg_temp.status('2031-04'), 'closedclosedclosed');
  PERFORM pg_temp.eq('audit rows', pg_temp.audits(), 6::bigint);
  v := pg_temp.ap('closer', 'close again (no-op)', pg_temp.st('2031-01', 'closed'));
  PERFORM pg_temp.eq('no-op', (v->>'changed')::boolean, false);
  PERFORM pg_temp.eq('no audit for no-op', pg_temp.audits(), 6::bigint);
  PERFORM pg_temp.ap('closer', 'close unknown period', pg_temp.st('2031-13', 'closed'), 'PERIOD_NOT_FOUND');
  RAISE NOTICE 'AP210 3 close OK';
END
$close$;

-- ---------------------------------------------------------------------
-- 4. Reopen (explicit grant only), E3 (ج) by RPC.
-- ---------------------------------------------------------------------
DO $reopen$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ap('member', 'reopen member', pg_temp.st('2031-01', 'open'),
                     '42501:ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED: accounting.periods.reopen');
  PERFORM pg_temp.ap('admin', 'reopen org admin without grant', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('super', 'reopen super admin without grant', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('closer', 'reopen closer', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('perm', 'reopen with permanent_close only', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('expired', 'reopen expired role', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('offrole', 'reopen inactive role', pg_temp.st('2031-01', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('gone', 'reopen inactive membership', pg_temp.st('2031-01', 'open'), 'TENANT_MISSING');
  PERFORM pg_temp.ap('b_reopen', 'reopen other org (tenant A)', pg_temp.st('2031-01', 'open'), 'TENANT_MISSING');
  PERFORM pg_temp.ap('b_admin', 'reopen other org admin', pg_temp.st('2031-01', 'open'), 'TENANT_MISSING');
  PERFORM pg_temp.eq('still closed', pg_temp.status('2031-01'), 'closed');
  PERFORM pg_temp.eq('no audit after refusals', pg_temp.audits(), 6::bigint);

  v := pg_temp.ap('reopener', 'reopen granted', pg_temp.st('2031-01', 'open'));
  PERFORM pg_temp.eq('reopened', v->>'status', 'open');
  PERFORM pg_temp.eq('reopen previous', v->>'previous_status', 'closed');
  PERFORM pg_temp.ap('adminx', 'reopen org admin with explicit role', pg_temp.st('2031-02', 'open'));
  PERFORM pg_temp.eq('audit rows', pg_temp.audits(), 8::bigint);

  -- Revocation takes effect at once: the reopen key leaves the role; the next reopen is refused.
  DELETE FROM public.role_permissions
  WHERE role_id = '52100210-0000-0000-0000-0000000000c3'
    AND permission_id = (SELECT id FROM public.permissions WHERE permission_key = 'accounting.periods.reopen');
  PERFORM pg_temp.ap('reopener', 'reopen after revocation', pg_temp.st('2031-03', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  -- Role assignment removed: same.
  DELETE FROM public.user_roles WHERE user_id = '52100210-0000-0000-0000-000000000a0b';
  PERFORM pg_temp.ap('adminx', 'reopen after unassignment', pg_temp.st('2031-03', 'open'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  INSERT INTO public.user_roles (user_id, role_id, org_id)
  VALUES ('52100210-0000-0000-0000-000000000a0b', '52100210-0000-0000-0000-0000000000c6', '52100210-0000-0000-0000-0000000000a1');
  PERFORM pg_temp.eq('2031-03 closed', pg_temp.status('2031-03'), 'closed');
  RAISE NOTICE 'AP210 4 reopen OK';
END
$reopen$;

-- ---------------------------------------------------------------------
-- 5. Direct table writes, E3 (ج) by table.
-- ---------------------------------------------------------------------
DO $direct$
DECLARE
  c_upd CONSTANT text := $q$UPDATE public.accounting_periods SET status = 'open'
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-03'$q$;
  c_del CONSTANT text := $q$DELETE FROM public.accounting_periods
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-03'$q$;
  c_ins CONSTANT text := $q$INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type,
    start_date, end_date, fiscal_year, status) VALUES ('52100210-0000-0000-0000-0000000000a1', 'X-2031', 'x', 'year',
    DATE '2031-03-01', DATE '2031-03-31', 2031, 'open')$q$;
  c_trunc CONSTANT text := 'TRUNCATE public.accounting_periods';
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES ('member', 'authenticated'), ('admin', 'authenticated'), ('reopener', 'authenticated'),
                                 (NULL, 'anon'), (NULL, 'service_role')) t(u, role) LOOP
    PERFORM pg_temp.ap(r.u, 'direct update ' || r.role || '/' || COALESCE(r.u, '-'), c_upd, '42501', r.role);
    PERFORM pg_temp.ap(r.u, 'direct delete ' || r.role || '/' || COALESCE(r.u, '-'), c_del, '42501', r.role);
    PERFORM pg_temp.ap(r.u, 'direct insert ' || r.role || '/' || COALESCE(r.u, '-'), c_ins, '42501', r.role);
    PERFORM pg_temp.ap(r.u, 'direct truncate ' || r.role || '/' || COALESCE(r.u, '-'), c_trunc, '42501', r.role);
  END LOOP;
  PERFORM pg_temp.ap(NULL, 'anon read', 'SELECT to_jsonb(count(*)) FROM public.accounting_periods', '42501', 'anon');
  -- Members still read their own organization's periods (tenant policy), not another's.
  PERFORM pg_temp.eq('member reads own',
    (pg_temp.ap('member', 'member read', $q$SELECT to_jsonb(count(*)) FROM public.accounting_periods
       WHERE org_id = '52100210-0000-0000-0000-0000000000a1'$q$))::text::bigint, 24::bigint);
  PERFORM pg_temp.eq('rpc_list_periods unchanged',
    jsonb_array_length(pg_temp.ap('member', 'list periods', $q$SELECT public.rpc_list_periods(2031,
       '52100210-0000-0000-0000-0000000000a1')$q$)), 12);
  PERFORM pg_temp.eq('2031-03 still closed', pg_temp.status('2031-03'), 'closed');
  PERFORM pg_temp.eq('24 periods', (SELECT count(*) FROM public.accounting_periods
                     WHERE org_id = '52100210-0000-0000-0000-0000000000a1'), 24::bigint);
  RAISE NOTICE 'AP210 5 direct writes OK';
END
$direct$;

-- ---------------------------------------------------------------------
-- 6. Permanent close (explicit grant only); E3 (د): permanently_closed never returns.
-- ---------------------------------------------------------------------
DO $permanent$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ap('admin', 'permanent close org admin', pg_temp.st('2031-03', 'permanently_closed'),
                     '42501:ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED: accounting.periods.permanent_close');
  PERFORM pg_temp.ap('super', 'permanent close super admin', pg_temp.st('2031-03', 'permanently_closed'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('closer', 'permanent close closer', pg_temp.st('2031-03', 'permanently_closed'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');
  PERFORM pg_temp.ap('member', 'permanent close member', pg_temp.st('2031-03', 'permanently_closed'), 'ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED');

  v := pg_temp.ap('perm', 'permanent close from closed', pg_temp.st('2031-03', 'permanently_closed'));
  PERFORM pg_temp.eq('permanent', v->>'status', 'permanently_closed');
  PERFORM pg_temp.ap('perm', 'permanent close from open', pg_temp.st('2031-05', 'permanently_closed'));
  PERFORM pg_temp.ap('perm', 'permanent close again', pg_temp.st('2031-03', 'permanently_closed'), 'PERIOD_LOCKED');
  PERFORM pg_temp.ap('adminx', 'reopen permanent', pg_temp.st('2031-03', 'open'), 'PERIOD_LOCKED');
  PERFORM pg_temp.ap('closer', 'close permanent', pg_temp.st('2031-03', 'closed'), 'PERIOD_LOCKED');
  PERFORM pg_temp.eq('audit rows', pg_temp.audits(), 10::bigint);

  -- Owner writes (bypass grants and RLS) hit the table guard.
  BEGIN
    UPDATE public.accounting_periods SET status = 'open'
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-03';
    RAISE EXCEPTION 'AP210_OWNER_REOPENED_PERMANENT';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'PERIOD_LOCKED%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.accounting_periods SET end_date = DATE '2031-03-30'
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-03';
    RAISE EXCEPTION 'AP210_OWNER_MOVED_PERMANENT';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'PERIOD_LOCKED%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.accounting_periods SET start_date = DATE '2031-04-02'
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-04';
    RAISE EXCEPTION 'AP210_OWNER_MOVED_CLOSED';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_CLOSED_BOUNDS_IMMUTABLE%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM public.accounting_periods WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-03';
    RAISE EXCEPTION 'AP210_OWNER_DELETED_PERMANENT';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_DELETE_DENIED%' THEN RAISE; END IF;
  END;
  BEGIN
    DELETE FROM public.accounting_periods WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-04';
    RAISE EXCEPTION 'AP210_OWNER_DELETED_CLOSED';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_DELETE_DENIED%' THEN RAISE; END IF;
  END;
  BEGIN
    TRUNCATE public.accounting_periods;
    RAISE EXCEPTION 'AP210_OWNER_TRUNCATED';
  EXCEPTION WHEN insufficient_privilege THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_TRUNCATE_DENIED%' THEN RAISE; END IF;
  END;
  -- What stays allowed for the owner: renaming a closed period, deleting or reshaping an open one.
  UPDATE public.accounting_periods SET period_name = 'renamed'
  WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code IN ('2031-03', '2031-04');
  BEGIN
    DELETE FROM public.accounting_periods WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-12';
    RAISE EXCEPTION 'AP210_ROLLBACK_OK';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'AP210_ROLLBACK_OK' THEN RAISE; END IF;
  END;
  -- Regenerating a year whose months are closed or permanently closed stays a no-op.
  v := pg_temp.ap('admin', 'regenerate closed year', pg_temp.gen(2031));
  PERFORM pg_temp.eq('regenerate existing', (v->>'periods_existing')::int, 12);

  -- Overlap: a new open month must not shadow a closed period of another code (assert_period_open takes the
  -- latest-starting covering period). A closed year row, then generate as Org Admin: refused, nothing written.
  INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
  VALUES ('52100210-0000-0000-0000-0000000000a1', 'FY2035', 'FY 2035', 'year', DATE '2035-01-01', DATE '2035-12-31', 2035, 'closed');
  PERFORM pg_temp.ap('admin', 'generate over closed year', pg_temp.gen(2035), '23P01:ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN: 2035-01');
  PERFORM pg_temp.ap('gen', 'generate over closed year (granted)', pg_temp.gen(2035), 'ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN');
  PERFORM pg_temp.eq('no 2035 months', (SELECT count(*) FROM public.accounting_periods
                     WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_type = 'month' AND fiscal_year = 2035), 0::bigint);
  BEGIN
    INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
    VALUES ('52100210-0000-0000-0000-0000000000a1', 'M2035-05', 'x', 'month', DATE '2035-05-01', DATE '2035-05-31', 2035, 'open');
    RAISE EXCEPTION 'AP210_OWNER_SHADOWED_CLOSED';
  EXCEPTION WHEN exclusion_violation THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN%' THEN RAISE; END IF;
  END;
  BEGIN
    UPDATE public.accounting_periods SET start_date = DATE '2035-06-01', end_date = DATE '2035-06-30'
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-12';
    RAISE EXCEPTION 'AP210_OWNER_MOVED_OPEN_OVER_CLOSED';
  EXCEPTION WHEN exclusion_violation THEN
    IF SQLERRM NOT LIKE 'ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN%' THEN RAISE; END IF;
  END;
  -- A closed row may still be inserted over open ones (it does not open anything).
  INSERT INTO public.accounting_periods (org_id, period_code, period_name, period_type, start_date, end_date, fiscal_year, status)
  VALUES ('52100210-0000-0000-0000-0000000000a1', 'Q2031-4', 'Q4', 'quarter', DATE '2031-10-01', DATE '2031-12-31', 2031, 'closed');
  BEGIN
    PERFORM public.assert_period_open('52100210-0000-0000-0000-0000000000a1', DATE '2035-05-15');
    RAISE EXCEPTION 'AP210_POSTING_GUARD_OPEN_YEAR';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PERIOD_CLOSED%' THEN RAISE; END IF;
  END;

  PERFORM pg_temp.eq('2031-03 permanent', pg_temp.status('2031-03'), 'permanently_closed');
  PERFORM pg_temp.eq('2031-05 permanent', pg_temp.status('2031-05'), 'permanently_closed');

  -- Posting into closed and permanently closed periods is still refused by assert_period_open; an open one passes.
  BEGIN
    PERFORM public.assert_period_open('52100210-0000-0000-0000-0000000000a1', DATE '2031-03-15');
    RAISE EXCEPTION 'AP210_POSTING_GUARD_OPEN_PERMANENT';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PERIOD_CLOSED%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM public.assert_period_open('52100210-0000-0000-0000-0000000000a1', DATE '2031-04-15');
    RAISE EXCEPTION 'AP210_POSTING_GUARD_OPEN_CLOSED';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'PERIOD_CLOSED%' THEN RAISE; END IF;
  END;
  PERFORM public.assert_period_open('52100210-0000-0000-0000-0000000000a1', DATE '2031-01-15');
  RAISE NOTICE 'AP210 6 permanent close OK';
END
$permanent$;

-- ---------------------------------------------------------------------
-- 7. Audit rows.
-- ---------------------------------------------------------------------
DO $audit$
DECLARE r record;
BEGIN
  PERFORM pg_temp.eq('generate audits', (SELECT count(*) FROM public.audit_logs
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND action = 'accounting.period.generate'), 2::bigint);
  PERFORM pg_temp.eq('status audits', (SELECT count(*) FROM public.audit_logs
    WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND action = 'accounting.period.status_change'), 8::bigint);
  SELECT * INTO r FROM public.audit_logs
  WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND action = 'accounting.period.status_change'
    AND new_data->>'period_code' = '2031-01' AND new_data->>'status' = 'open';
  PERFORM pg_temp.eq('reopen audit user', r.user_id, '52100210-0000-0000-0000-000000000a06'::uuid);
  PERFORM pg_temp.eq('reopen audit old', r.old_data->>'status', 'closed');
  PERFORM pg_temp.eq('reopen audit key', r.metadata->>'permission_key', 'accounting.periods.reopen');
  PERFORM pg_temp.eq('reopen audit entity', r.entity_id,
    (SELECT id::text FROM public.accounting_periods WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND period_code = '2031-01'));
  SELECT * INTO r FROM public.audit_logs
  WHERE org_id = '52100210-0000-0000-0000-0000000000a1' AND action = 'accounting.period.generate' AND entity_id = '2031';
  PERFORM pg_temp.eq('generate audit user', r.user_id, '52100210-0000-0000-0000-000000000a04'::uuid);
  PERFORM pg_temp.eq('generate audit codes', jsonb_array_length(r.new_data->'period_codes'), 12);
  PERFORM pg_temp.eq('generate audit migration', r.metadata->>'migration', '210');
  RAISE NOTICE 'AP210 7 audit OK';
END
$audit$;

-- ---------------------------------------------------------------------
-- 8. Template expansion.
-- ---------------------------------------------------------------------
DO $template$
DECLARE
  v_role uuid;
  v_keys text[];
BEGIN
  INSERT INTO public.role_templates (id, name, name_ar, permission_keys)
  VALUES ('52100210-0000-0000-0000-0000000000f1', 'AP210 all accounting', 'كل المحاسبة', ARRAY['accounting.%']);
  v_role := (pg_temp.ap('admin', 'role from wildcard template', $q$SELECT to_jsonb(public.create_role_from_template(
      '52100210-0000-0000-0000-0000000000a1', '52100210-0000-0000-0000-0000000000f1', 'AP210 from template'))$q$))#>>'{}';
  SELECT array_agg(p.permission_key ORDER BY p.permission_key) INTO v_keys
  FROM public.role_permissions rp JOIN public.permissions p ON p.id = rp.permission_id
  WHERE rp.role_id = v_role AND p.permission_key LIKE 'accounting.periods.%';
  PERFORM pg_temp.eq('wildcard template keys', v_keys, ARRAY['accounting.periods.close', 'accounting.periods.generate']);

  INSERT INTO public.role_templates (id, name, name_ar, permission_keys)
  VALUES ('52100210-0000-0000-0000-0000000000f2', 'AP210 exact', 'صريح',
          ARRAY['accounting.periods.reopen', 'accounting.periods.permanent_close']);
  v_role := (pg_temp.ap('admin', 'role from exact template', $q$SELECT to_jsonb(public.create_role_from_template(
      '52100210-0000-0000-0000-0000000000a1', '52100210-0000-0000-0000-0000000000f2', 'AP210 exact'))$q$))#>>'{}';
  SELECT array_agg(p.permission_key ORDER BY p.permission_key) INTO v_keys
  FROM public.role_permissions rp JOIN public.permissions p ON p.id = rp.permission_id
  WHERE rp.role_id = v_role;
  PERFORM pg_temp.eq('exact template keys', v_keys, ARRAY['accounting.periods.permanent_close', 'accounting.periods.reopen']);
  RAISE NOTICE 'AP210 8 template OK';
END
$template$;

ROLLBACK;
\echo ACCOUNTING_PERIOD_RBAC_210_ACCEPTANCE_OK
