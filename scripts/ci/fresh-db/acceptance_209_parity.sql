-- Migration 209 parity: the SQL arithmetic against the reference calculator, to the halala.
-- Input: table parity_209.cases(j jsonb), one row per line of gen_209_parity_cases.py (loaded by the workflow with \copy).
-- Every worked example (E1-E10, A1-A4, A3c, T1, M1-M3b), counterexample (CX1-CX3), the 5,000 seeded stages (seed 260)
-- and the 3,000 seeded transfers (seed 2601) must match field by field: outputs, component splits, the completed-output
-- layer, equivalent units and spoilage units as exact fractions, and every refusal code.
\set ON_ERROR_STOP on

DO $parity$
DECLARE
  c record;
  r jsonb;
  e jsonb;
  err text;
  bad integer := 0;
  n_ok integer := 0;
  n_err integer := 0;
  n_draw integer := 0;
  msgs text[] := '{}';
  g jsonb;
  eg jsonb;
  i integer;
  v_layer jsonb;
  k text;

BEGIN
  FOR c IN SELECT j FROM parity_209.cases ORDER BY id_no LOOP
    e := c.j;
    err := NULL;
    r := NULL;
    BEGIN
      IF e->>'kind' = 'stage_wa' THEN
        r := wardah_internal.mfg_sc_stage_wa_209(e->'spec');
      ELSE
        r := wardah_internal.mfg_sc_draw_209(e->'layers', e->'moves');
      END IF;
    EXCEPTION WHEN OTHERS THEN
      err := SQLERRM;
    END;

    IF e->>'error' IS NOT NULL THEN
      IF err IS DISTINCT FROM e->>'error' THEN
        bad := bad + 1;
        msgs := msgs || format('%s: expected refusal %s, got %s', e->>'id', e->>'error', COALESCE(err, 'success'));
      ELSE
        n_err := n_err + 1;
      END IF;
      CONTINUE;
    END IF;
    IF err IS NOT NULL THEN
      bad := bad + 1;
      msgs := msgs || format('%s: unexpected refusal %s', e->>'id', err);
      CONTINUE;
    END IF;

    IF e->>'kind' = 'draw' THEN
      n_draw := n_draw + 1;
      IF jsonb_array_length(r->'lines') <> jsonb_array_length(e->'expect'->'lines')
         OR jsonb_array_length(r->'left') <> jsonb_array_length(e->'expect'->'left') THEN
        bad := bad + 1;
        msgs := msgs || format('%s: line/layer count %s vs %s', e->>'id', r, e->'expect');
        CONTINUE;
      END IF;
      FOR i IN 0 .. jsonb_array_length(r->'lines') - 1 LOOP
        g := r->'lines'->i;
        eg := e->'expect'->'lines'->i;
        IF g->>'move' <> eg->>'move' OR g->>'source' <> eg->>'source' OR (g->>'units')::numeric <> (eg->>'units')::numeric
           OR (g->>'total')::numeric <> (eg->>'total')::numeric
           OR (SELECT jsonb_agg(x->'cents' ORDER BY o) FROM jsonb_array_elements(g->'components') WITH ORDINALITY t(x, o))
              IS DISTINCT FROM COALESCE(NULLIF(eg->'cents', '[]'::jsonb), NULL) THEN
          bad := bad + 1;
          msgs := msgs || format('%s: line %s: %s vs %s', e->>'id', i, g, eg);
        END IF;
      END LOOP;
      FOR i IN 0 .. jsonb_array_length(r->'left') - 1 LOOP
        g := r->'left'->i;
        eg := e->'expect'->'left'->i;
        IF g->>'calc' <> eg->>'calc' OR (g->>'units')::numeric <> (eg->>'units')::numeric
           OR (SELECT jsonb_agg(x->'cents' ORDER BY o) FROM jsonb_array_elements(g->'components') WITH ORDINALITY t(x, o))
              IS DISTINCT FROM COALESCE(NULLIF(eg->'cents', '[]'::jsonb), NULL) THEN
          bad := bad + 1;
          msgs := msgs || format('%s: left %s: %s vs %s', e->>'id', i, g, eg);
        END IF;
      END LOOP;
      CONTINUE;
    END IF;

    n_ok := n_ok + 1;
    FOREACH k IN ARRAY ARRAY['to', 'abnormal', 'ewip', 'accounted'] LOOP
      IF (r->>k)::numeric <> (e->'expect'->>k)::numeric THEN
        bad := bad + 1;
        msgs := msgs || format('%s: %s %s vs %s', e->>'id', k, r->>k, e->'expect'->>k);
      END IF;
    END LOOP;
    FOREACH k IN ARRAY ARRAY['normal', 'abnormal', 'passing', 'ewip_passed'] LOOP
      IF (r->'units'->>k)::numeric * split_part(e->'expect'->'units'->>k, '/', 2)::numeric
         <> split_part(e->'expect'->'units'->>k, '/', 1)::numeric THEN
        bad := bad + 1;
        msgs := msgs || format('%s: units.%s %s vs %s', e->>'id', k, r->'units'->>k, e->'expect'->'units'->>k);
      END IF;
    END LOOP;
    IF jsonb_array_length(r->'groups') <> jsonb_array_length(e->'expect'->'groups') THEN
      bad := bad + 1;
      msgs := msgs || format('%s: group count', e->>'id');
      CONTINUE;
    END IF;
    FOR i IN 0 .. jsonb_array_length(r->'groups') - 1 LOOP
      g := r->'groups'->i;
      eg := e->'expect'->'groups'->i;
      IF g->>'g' <> eg->>'g'
         OR (g->>'total')::numeric <> (eg->>'total')::numeric
         OR (g->>'to')::numeric <> (eg->>'to')::numeric
         OR (g->>'abnormal')::numeric <> (eg->>'abnormal')::numeric
         OR (g->>'ewip')::numeric <> (eg->>'ewip')::numeric
         OR (g->>'normal_display')::numeric <> (eg->>'normal_display')::numeric
         OR (g->>'eu')::numeric * split_part(eg->>'eu', '/', 2)::numeric <> split_part(eg->>'eu', '/', 1)::numeric
         OR g->'split'->'to' <> eg->'split'->'to'
         OR g->'split'->'abnormal' <> eg->'split'->'abnormal'
         OR g->'split'->'ewip' <> eg->'split'->'ewip' THEN
        bad := bad + 1;
        msgs := msgs || format('%s: group %s: %s vs %s', e->>'id', eg->>'g', g, eg);
      END IF;
    END LOOP;
    -- The completed-output layer, built exactly as mfg_sc_compute_209 builds it: every group's "to" split, keyed,
    -- ordered by origin stage then mfg_sc_comp_rank_209 (bytewise).
    SELECT COALESCE(jsonb_agg(jsonb_build_object('key', x.key, 'cents', x.cents)
                              ORDER BY (x.key->>'s')::integer, wardah_internal.mfg_sc_comp_rank_209(x.key->>'g', x.key->>'c') COLLATE "C"),
                    '[]'::jsonb)
      INTO v_layer
      FROM (SELECT cc->'key' AS key, (gg->'split'->'to'->>(o::integer - 1))::numeric AS cents
              FROM jsonb_array_elements(r->'groups') gg,
                   jsonb_array_elements(gg->'components') WITH ORDINALITY t(cc, o)) x;
    IF v_layer <> e->'expect'->'layer' THEN
      bad := bad + 1;
      msgs := msgs || format('%s: layer %s vs %s', e->>'id', v_layer, e->'expect'->'layer');
    END IF;
  END LOOP;

  IF bad > 0 THEN
    RAISE EXCEPTION 'M209 PARITY FAILED: % mismatches; first: %', bad, array_to_string(msgs[1:10], E'\n');
  END IF;
  IF n_ok < 5000 OR n_draw < 3000 OR n_err < 10 THEN
    RAISE EXCEPTION 'M209 PARITY: too few cases (stage %, draw %, refusals %)', n_ok, n_draw, n_err;
  END IF;
  RAISE NOTICE 'M209 PARITY PASS: % stage calculations, % transfer draws, % refusals, 0 mismatches', n_ok, n_draw, n_err;
END
$parity$;

-- Component order (reference component_order / origin_rank) for own components, bytewise.
DO $rank$
DECLARE
  v text[];
BEGIN
  SELECT array_agg(c ORDER BY wardah_internal.mfg_sc_comp_rank_209('conversion', c) COLLATE "C")
    INTO v FROM unnest(ARRAY['ZZ_OH', 'MACHINE_OH', 'labor', 'LABOR_OH', 'a_oh', 'Z1']) c;
  IF v <> ARRAY['labor', 'LABOR_OH', 'MACHINE_OH', 'Z1', 'ZZ_OH', 'a_oh'] THEN
    RAISE EXCEPTION 'M209 PARITY: component order %', v;
  END IF;
  SELECT array_agg(g ORDER BY wardah_internal.mfg_sc_comp_rank_209(g, g) COLLATE "C")
    INTO v FROM unnest(ARRAY['conversion', 'material', 'transferred_in']) g;
  IF v <> ARRAY['transferred_in', 'material', 'conversion'] THEN
    RAISE EXCEPTION 'M209 PARITY: category order %', v;
  END IF;
  RAISE NOTICE 'M209 PARITY PASS: component and category order';
END
$rank$;
