#!/usr/bin/env python3
"""Parity cases for Migration 209 (stage cost engine): the SQL pure functions against the reference calculator.

Every call the reference makes to stage_wa and transfer_from_layers while it runs its worked examples, counterexamples and
seeded property checks (docs/db/stage-costing-260/reference_calculator.py, docs/db/stage-cost-208/reference_208.py) is
recorded with its exact result and written as one JSON line:

  {"id", "kind": "stage_wa", "spec": <mfg_sc_stage_wa_209 input>, "expect": {...} | null, "error": "<code>" | null}
  {"id", "kind": "draw", "layers": [...], "moves": [...], "expect": {...} | null, "error": "<code>" | null}

Exact fractions are written as "num/den" strings; amounts are integer cents. The acceptance SQL
(scripts/ci/fresh-db/acceptance_209_parity.sql) loads the file and compares every field, to the halala.

Usage: python3 -I scripts/ci/fresh-db/gen_209_parity_cases.py OUT.jsonl
"""
import importlib.util
import json
import os
import sys
from decimal import Decimal, getcontext
from fractions import Fraction as F

getcontext().prec = 60

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", "..", ".."))
_spec = importlib.util.spec_from_file_location("ref208", os.path.join(ROOT, "docs", "db", "stage-cost-208", "reference_208.py"))
ref208 = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(ref208)
rc = ref208.rc

CASES = []
_orig_stage_wa = rc.stage_wa
_orig_draw = rc.transfer_from_layers
_context = ["init"]


def frac(x):
    x = F(x)
    return f"{x.numerator}/{x.denominator}"


def pct(x):
    """an exact number as a plain decimal string; every percent and unit count in the references terminates"""
    x = F(x)
    d = x.denominator
    for p in (2, 5):
        while d % p == 0:
            d //= p
    assert d == 1, f"non-terminating decimal {x}"
    return format(Decimal(x.numerator) / Decimal(x.denominator), "f")


def key_json(stage, g, c):
    if isinstance(c, tuple):
        return {"s": int(c[0]), "g": c[1], "c": c[2]}
    return {"s": int(stage), "g": g, "c": c}


def to_sql_spec(s):
    stage = int(s.get("stage", 1))
    groups = []
    for g in rc.GROUP_ORDER:
        if g not in s["groups"]:
            continue
        spec = s["groups"][g]
        comps = rc.component_order(set(spec.get("bwip", {})) | set(spec.get("added", {})))
        groups.append({"g": g, "ewip_pct": pct(spec["ewip_pct"]), "spoil_pct": pct(spec["spoil_pct"]),
                       "components": [{"key": key_json(stage, g, c),
                                       "cents": rc.cents(spec.get("bwip", {}).get(c, 0)) + rc.cents(spec.get("added", {}).get(c, 0))}
                                      for c in comps]})
    conv = s["groups"].get("conversion", {}).get("ewip_pct", 0)
    return {"units": {k: pct(v) for k, v in s["units"].items()},
            "normal_rate_pct": pct(F(s["normal_rate"]) * 100), "inspection_pct": pct(s["inspection_pct"]),
            "conv_ewip_pct": pct(conv), "groups": groups}


def stage_wa_rec(s):
    spec = to_sql_spec(s)
    try:
        r = _orig_stage_wa(s)
    except rc.StageCostError as ex:
        CASES.append({"id": f"{_context[0]}#{len(CASES)}", "kind": "stage_wa", "spec": spec, "expect": None, "error": str(ex)})
        raise
    stage = int(s.get("stage", 1))
    groups = []
    for g in rc.GROUP_ORDER:
        if g not in r["groups"]:
            continue
        v = r["groups"][g]
        groups.append({"g": g, "total": v["total"], "eu": frac(v["eu"]), "to": v["to"], "abnormal": v["abnormal"], "ewip": v["ewip"],
                       "normal_display": v["normal_display"],
                       "split": {o: [v["split"][o][c] for c in v["components"]] for o in rc.OUTPUTS}})
    u = r["units"]
    layer = sorted(r["layer"]["components"].items(), key=lambda kv: rc.origin_rank(kv[0]))
    CASES.append({"id": f"{_context[0]}#{len(CASES)}", "kind": "stage_wa", "spec": spec, "error": None,
                  "expect": {"units": {k: frac(u[k]) for k in ("normal", "abnormal", "passing", "ewip_passed")},
                             "groups": groups, "to": r["to"], "abnormal": r["abnormal"], "ewip": r["ewip"], "accounted": r["accounted"],
                             "layer": [{"key": key_json(stage, k[1], k), "cents": a} for k, a in layer]}})
    return r


def draw_rec(layers, moves):
    def calc_id(c):
        return "-".join(str(x) for x in c) if isinstance(c, tuple) else str(c)

    def comps_of(lyr):
        keys = sorted(lyr["components"], key=lambda k: rc.origin_rank(k) if isinstance(k, tuple) else (0, k))
        return keys, [{"key": (key_json(0, k[1], k) if isinstance(k, tuple) else {"c": k}), "cents": lyr["components"][k]} for k in keys]

    jl = []
    orders = []
    for lyr in layers:
        keys, comps = comps_of(lyr)
        orders.append(keys)
        jl.append({"calc": calc_id(lyr["calc"]), "units": str(F(lyr["units"])), "components": comps})
    jm = [{"id": str(m["id"]), "units": str(F(m["units"]))} for m in moves]
    try:
        lines, left = _orig_draw(layers, moves)
    except rc.StageCostError as ex:
        CASES.append({"id": f"{_context[0]}#{len(CASES)}", "kind": "draw", "layers": jl, "moves": jm, "expect": None, "error": str(ex)})
        raise
    by_calc = {calc_id(lyr["calc"]): k for lyr, k in zip(layers, orders)}
    CASES.append({"id": f"{_context[0]}#{len(CASES)}", "kind": "draw", "layers": jl, "moves": jm, "error": None, "expect": {
        "lines": [{"move": str(ln["move"]), "source": calc_id(ln["source"]), "units": str(F(ln["units"])),
                   "cents": [ln["components"][k] for k in by_calc[calc_id(ln["source"])]], "total": ln["total"]} for ln in lines],
        "left": [{"calc": calc_id(lyr["calc"]), "units": str(F(lyr["units"])),
                  "cents": [lyr["components"][k] for k in by_calc[calc_id(lyr["calc"])]]} for lyr in left]}})
    return lines, left


rc.stage_wa = stage_wa_rec
rc.transfer_from_layers = draw_rec


def run(label, fn):
    _context[0] = label
    fn()


def overdraw_case():
    try:
        rc.transfer_from_layers([{"calc": (1, 1, 1), "units": 10, "components": {"material": 1000}}],
                                [{"id": "X", "units": 11, "to_stage": 2, "received_period": 1}])
    except rc.StageCostError:
        pass


def main(out):
    run("rc.examples", rc.examples)
    run("rc.counterexamples", rc.counterexamples)
    run("ref208.examples", ref208.examples)
    run("rc.property_checks", lambda: rc.property_checks(5000, 260))
    run("rc.transfer_property_checks", lambda: rc.transfer_property_checks(3000, 2601))
    run("overdraw", overdraw_case)
    with open(out, "w", encoding="utf-8") as fh:
        for c in CASES:
            fh.write(json.dumps(c, separators=(",", ":"), sort_keys=True) + "\n")
    kinds = {}
    for c in CASES:
        k = (c["kind"], "error" if c["error"] else "ok")
        kinds[k] = kinds.get(k, 0) + 1
    print("PARITY_CASES", len(CASES), sorted(kinds.items()))


if __name__ == "__main__":
    main(sys.argv[1])
