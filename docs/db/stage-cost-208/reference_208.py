# Reference model for the Migration 208 design (stage cost calculation, drafts and approval gates).
# Design aid only: Python standard library, connects to nothing, writes no SQL. Every number in
# docs/db/STAGE_COST_ENGINE_208_DESIGN.md comes from `python3 -I reference_208.py`.
#
# It wraps the #260 reference calculator (stage_wa, revision 3/4, unchanged) with the owner's group D decisions (2026-12-02):
#   D1 = 2  bom_lines.scrap_factor only raises the expected issue (M207); counted spoiled units follow the spoilage rule; a stage
#           with both gets a non-blocking readiness warning. The calculation never applies scrap_factor to cost.
#   D2 = 1  normal spoilage = rate x good units that passed the inspection point (completed + ending WIP past the point).
#   D3 = 1  a draft always saves; approval is refused with STAGE_COST_SCRAP_POLICY_UNSET when the period has spoiled units and no
#           rule applies at any of the five levels. A 0% rule is an explicit rule. No spoiled units: the gate passes.
#   D4 = 2  a category whose cost is non-zero and whose equivalent units are zero does not raise STAGE_COST_EU_ZERO any more: its
#           cost becomes a period variance (pending). Approval needs a mapped production-variance account, a classification, a
#           reason and an explicit approval. Auto-accept is disabled: there is no threshold, 0.01 SAR stays pending like 500.
#   C7      (M207) a draft saves with an unclassified issue variance; approval is refused until it is classified.
# Revision 2 (owner review of #340, 2026-12-02): R1-R6 adopted. The period-end count is explicit (zero is a count, absence is not);
#   stage 1 receives units only through approved start records, so the unit balance is an independent check; the C7 gate is evaluated
#   at the end of the calculation period (period_issue_gate); a negative category cost is refused (STAGE_COST_NEGATIVE_COST).
# Revision 3 (owner review of e7fb8349): a period-scoped classification path (classify_period): the classifier names the period and the
#   component and sends the pair they reviewed; the server recomputes the pair at that period's end, refuses a changed pair, and stores
#   the classification bound to the pair and the period.
import importlib.util
import os
from fractions import Fraction as F

_HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location("rc", os.path.join(_HERE, "..", "stage-costing-260", "reference_calculator.py"))
rc = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rc)

LEVELS = ("bom_stage", "bom_version", "item", "item_category", "company")   # most specific first; the first match applies whole


def resolve_rule(rules, ctx):
    """rules: [{level, key, rate, inspection_pct}]; ctx: the key at each level for this (order, stage). Returns (rule, level) or (None, None)."""
    for lvl in LEVELS:
        hits = [r for r in rules if r["level"] == lvl and r["key"] == ctx.get(lvl)]
        if len(hits) > 1:
            raise rc.StageCostError("STAGE_COST_SCRAP_RULE_OVERLAP")      # refused when the rule is saved; asserted here too
        if hits:
            return hits[0], lvl
    return None, None


def calculate_draft(spec):
    """spec: units {bwip, received, completed, ewip, spoiled}; groups as stage_wa (amounts in SAR); rules; ctx; scrap_factor_lines (D1).
    Returns a draft: never refuses on D3/D4/C7, those are approval gates. Unit balance and negative units still refuse (as #260)."""
    if not spec.get("count_approved", True):
        raise rc.StageCostError("STAGE_COST_PERIOD_COUNT_MISSING")       # R2: absence of a count never means an empty stage
    for g, gs in spec["groups"].items():
        if sum(rc.cents(v) for part in ("bwip", "added") for v in gs.get(part, {}).values()) < 0:
            raise rc.StageCostError(f"STAGE_COST_NEGATIVE_COST: {g}")    # D4 sign: impossible by the input constraints, refused if seen
    u = {k: F(v) for k, v in spec["units"].items()}
    rule, level = resolve_rule(spec.get("rules", []), spec.get("ctx", {}))
    warnings = []
    if rule is not None and any(F(x) > 0 for x in spec.get("scrap_factor_lines", [])):
        warnings.append("STAGE_COST_LOSS_BOUNDARY_REVIEW")              # D1: non-blocking
    draft = {"rule": rule, "rule_level": level, "warnings": warnings, "variances": [], "outputs": None}
    if u["spoiled"] > 0 and rule is None:
        # D3: inputs, totals and EU are kept; the good/normal/abnormal split is not computed (absence is not 0%).
        draft["outputs_state"] = "pending_scrap_rule"
        return _with_totals(draft, spec)
    groups, variances = {}, []
    for g, gs in spec["groups"].items():
        insp = F(rule["inspection_pct"]) if rule else F(100)
        spoil_pct = gs.get("spoil_pct", insp if g == "conversion" else 100)
        eu = u["completed"] + u["spoiled"] * F(spoil_pct) / 100 + u["ewip"] * F(gs["ewip_pct"]) / 100
        c = sum(rc.cents(gs.get("bwip", {}).get(k, 0)) + rc.cents(gs.get("added", {}).get(k, 0))
                for k in set(gs.get("bwip", {})) | set(gs.get("added", {})))
        if eu == 0:
            if c > 0:
                variances.append({"category": g, "amount_cents": c, "state": "pending"})   # D4
            groups[g] = {"added": {}, "ewip_pct": gs["ewip_pct"], "spoil_pct": spoil_pct}  # kept for the inspection test, no cost
            continue
        groups[g] = {**gs, "spoil_pct": spoil_pct}
    if any(F(g.get("added", {}).get(k, 0)) or F(g.get("bwip", {}).get(k, 0)) for g in groups.values()
           for k in set(g.get("added", {})) | set(g.get("bwip", {}))):
        res = rc.stage_wa({"stage": spec.get("stage", 1), "units": spec["units"],
                           "normal_rate": F(rule["rate"]) if rule else F(0),
                           "inspection_pct": rule["inspection_pct"] if rule else 100, "groups": groups})
    else:
        res = {"to": 0, "abnormal": 0, "ewip": 0, "groups": {}, "units": {**u, "normal": 0, "abnormal": 0}}
    draft.update(outputs_state="computed", outputs=res, variances=variances)
    return _with_totals(draft, spec)


def _with_totals(draft, spec):
    draft["accounted_cents"] = sum(rc.cents(v) for gs in spec["groups"].values()
                                   for part in ("bwip", "added") for v in gs.get(part, {}).values())
    return draft


GATE_ORDER = ("STAGE_COST_DEPENDENCY_STALE", "STAGE_COST_SCRAP_POLICY_UNSET", "STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED",
              "STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED", "STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED",
              "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED")


def approval_gates(draft, state):
    """state: stale, unclassified_issue_variances (M207 count), variance_account_mapped, variance_records {category: {...}}.
    Returns the refusal codes in the fixed order; empty = the calculation may be approved."""
    out = []
    if state.get("stale"):
        out.append("STAGE_COST_DEPENDENCY_STALE")
    if draft["outputs_state"] == "pending_scrap_rule":
        out.append("STAGE_COST_SCRAP_POLICY_UNSET")
    if state.get("unclassified_issue_variances", 0) > 0:
        out.append("STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED")
    if draft["variances"]:
        recs = state.get("variance_records", {})
        if not state.get("variance_account_mapped"):
            out.append("STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED")
        if any(not (recs.get(v["category"], {}).get("classification") and recs.get(v["category"], {}).get("reason"))
               for v in draft["variances"]):
            out.append("STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED")
        if any(not recs.get(v["category"], {}).get("approved_by") for v in draft["variances"]):
            out.append("STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED")
    return [c for c in GATE_ORDER if c in out]


def period_issue_gate(key, period):
    """C7 at the end of a calculation period (owner review, 2026-12-02). key: records [(period, expected_qty)] of the current approved
    versions, by execution period; movements [(period, signed_qty)] by the period of the stage WIP log they charged (reversals and returns
    charge the original log); classifications [(expected, net)] as stored by M207. The variance standing at the end of `period` is
    (expected up to it, net up to it); it is classified only by a classification of exactly that pair."""
    exp = sum((F(q) for p, q in key["records"] if p <= period), F(0))
    net = sum((F(q) for p, q in key["movements"] if p <= period), F(0))
    if exp == net:
        return {"expected": exp, "net": net, "state": "none"}
    ok = (exp, net) in [(F(a), F(b)) for a, b in key["classifications"]] or \
        (period, exp, net) in [(p, F(a), F(b)) for p, a, b in key.get("period_classifications", [])]
    return {"expected": exp, "net": net, "state": "classified" if ok else "unclassified"}


def classify_period(key, period, reviewed, has_explicit_grant=True):
    """The 208 period classification path. Refusals mirror the SQL design: no explicit grant, no variance at that period's end, or a pair
    that changed since the classifier reviewed it (they must review the current pair again)."""
    if not has_explicit_grant:
        raise rc.StageCostError("MFG_ISSUE_EXPLICIT_GRANT_REQUIRED")
    g = period_issue_gate(key, period)
    if g["state"] == "none":
        raise rc.StageCostError("MFG_VARIANCE_NONE")
    if (F(reviewed[0]), F(reviewed[1])) != (g["expected"], g["net"]):
        raise rc.StageCostError(f"STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED: {g['expected']}/{g['net']}")
    key.setdefault("period_classifications", []).append((period, g["expected"], g["net"]))
    return g


def sar(c):
    return f"{F(c) / 100:,.2f}"


E4_GROUPS = {"material": {"added": {"material": "9000"}, "ewip_pct": 100, "spoil_pct": 100},
             "conversion": {"added": {"labor": "1900", "LABOR_OH": "760", "MACHINE_OH": "1900"}, "ewip_pct": 50}}
E4_UNITS = {"bwip": 0, "received": 1000, "completed": 900, "ewip": 40, "spoiled": 60}
CTX = {"bom_stage": "ITEM-X/BOM-3/STAGE-2", "bom_version": "ITEM-X/BOM-3", "item": "ITEM-X", "item_category": "CAT-FILM", "company": "ORG"}


def examples():
    ex = {}
    # M1 (D2 + D1): E4 data, stage rule 2% at the end, a 2% scrap_factor on the stage's film line.
    m1 = calculate_draft({"units": E4_UNITS, "groups": E4_GROUPS, "ctx": CTX, "scrap_factor_lines": ["2.00"],
                          "rules": [{"level": "bom_stage", "key": "ITEM-X/BOM-3/STAGE-2", "rate": F(2, 100), "inspection_pct": 100},
                                    {"level": "company", "key": "ORG", "rate": F(3, 100), "inspection_pct": 100}]})
    o = m1["outputs"]
    assert o["units"]["normal"] == 18 and o["units"]["abnormal"] == 42
    assert o["to"] + o["abnormal"] + o["ewip"] == m1["accounted_cents"] == 1356000
    assert m1["warnings"] == ["STAGE_COST_LOSS_BOUNDARY_REVIEW"] and m1["rule_level"] == "bom_stage"
    ex["M1"] = m1
    # M2 (D3): same period, no rule at any level -> draft saves, split pending, approval refused.
    m2 = calculate_draft({"units": E4_UNITS, "groups": E4_GROUPS, "ctx": CTX, "rules": []})
    assert m2["outputs_state"] == "pending_scrap_rule"
    assert approval_gates(m2, {}) == ["STAGE_COST_SCRAP_POLICY_UNSET"]
    # M2b: an explicit 0% company rule -> all 60 abnormal, approvable.
    m2b = calculate_draft({"units": E4_UNITS, "groups": E4_GROUPS, "ctx": CTX,
                           "rules": [{"level": "company", "key": "ORG", "rate": F(0), "inspection_pct": 100}]})
    assert m2b["outputs"]["units"]["abnormal"] == 60 and approval_gates(m2b, {}) == []
    # M2c: no spoiled units and no rule -> gate passes.
    m2c = calculate_draft({"units": {"bwip": 0, "received": 1000, "completed": 960, "ewip": 40, "spoiled": 0},
                           "groups": E4_GROUPS, "ctx": CTX, "rules": []})
    assert approval_gates(m2c, {}) == []
    ex["M2"] = {"unset": m2, "zero_rule": m2b, "no_spoilage": m2c}
    # M3 (D4): stage 2 in December has no units; 500.00 labor for it is approved in December.
    m3 = calculate_draft({"stage": 2, "units": {"bwip": 0, "received": 0, "completed": 0, "ewip": 0, "spoiled": 0},
                          "groups": {"conversion": {"added": {"labor": "500"}, "ewip_pct": 0}}, "ctx": CTX, "rules": []})
    assert m3["variances"] == [{"category": "conversion", "amount_cents": 50000, "state": "pending"}]
    # M3b: units exist but conversion EU is zero (100 units in ending WIP at 0% conversion) -> only conversion becomes a variance.
    m3b = calculate_draft({"stage": 2, "units": {"bwip": 0, "received": 100, "completed": 0, "ewip": 100, "spoiled": 0},
                           "groups": {"material": {"added": {"material": "300"}, "ewip_pct": 100, "spoil_pct": 100},
                                      "conversion": {"added": {"labor": "40"}, "ewip_pct": 0}}, "ctx": CTX, "rules": []})
    assert m3b["variances"] == [{"category": "conversion", "amount_cents": 4000, "state": "pending"}]
    assert m3b["outputs"]["ewip"] == 30000 and m3b["outputs"]["to"] == 0
    ex["M3"] = {"no_units": m3, "zero_conversion_eu": m3b}
    # A1 (acceptance, D4): 0.01 SAR with zero EU, step by step.
    a1 = calculate_draft({"stage": 2, "units": {"bwip": 0, "received": 0, "completed": 0, "ewip": 0, "spoiled": 0},
                          "groups": {"conversion": {"added": {"labor": "0.01"}, "ewip_pct": 0}}, "ctx": CTX, "rules": []})
    steps = []
    st = {}
    steps.append(("save draft", "saved", a1["variances"][0]["state"], approval_gates(a1, st)))
    st["variance_account_mapped"] = True
    steps.append(("map the variance account", "done", "pending", approval_gates(a1, st)))
    st["variance_records"] = {"conversion": {"classification": "TEST-LATE-LABOR", "reason": "test"}}
    steps.append(("classify + reason", "done", "pending", approval_gates(a1, st)))
    st["variance_records"]["conversion"]["approved_by"] = "U2"
    steps.append(("explicit variance approval", "done", "approved", approval_gates(a1, st)))
    assert [s[3] for s in steps] == [
        ["STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED", "STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED", "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED"],
        ["STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED", "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED"],
        ["STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED"], []]
    a1z = calculate_draft({"stage": 2, "units": {"bwip": 0, "received": 0, "completed": 0, "ewip": 0, "spoiled": 0},
                           "groups": {"conversion": {"added": {"labor": "0"}, "ewip_pct": 0}}, "ctx": CTX, "rules": []})
    assert a1z["variances"] == [] and approval_gates(a1z, {}) == []
    ex["A1"] = {"steps": steps, "zero": a1z}
    # A2 (acceptance, C7): E1 data with one unclassified M207 variance on the stage.
    a2 = calculate_draft({"units": {"bwip": 0, "received": 1000, "completed": 800, "ewip": 200, "spoiled": 0},
                          "groups": {"material": {"added": {"material": "10000"}, "ewip_pct": 100, "spoil_pct": 100},
                                     "conversion": {"added": {"labor": "2000", "MACHINE_OH": "3000"}, "ewip_pct": 50}},
                          "ctx": CTX, "rules": []})
    assert a2["outputs"]["to"] == 1244444 and a2["outputs"]["ewip"] == 255556
    g1 = approval_gates(a2, {"unclassified_issue_variances": 1})
    g2 = approval_gates(a2, {"unclassified_issue_variances": 0})
    g3 = approval_gates(a2, {"unclassified_issue_variances": 0, "stale": True})
    assert g1 == ["STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED"] and g2 == [] and g3 == ["STAGE_COST_DEPENDENCY_STALE"]
    ex["A2"] = {"draft": a2, "gates_unclassified": g1, "gates_classified": g2, "gates_classified_but_stale": g3}
    # A3 (C7 by period, both directions): November and December of one key, quantities in kg.
    k1 = {"records": [("2026-11", 40), ("2026-12", 10)], "movements": [("2026-11", 40), ("2026-12", 15)], "classifications": []}
    k2 = {"records": [("2026-11", 40), ("2026-12", 10)], "movements": [("2026-11", 43), ("2026-12", 12)],
          "classifications": [(50, 55)]}
    a3 = {"dec_variance_nov": period_issue_gate(k1, "2026-11"), "dec_variance_dec": period_issue_gate(k1, "2026-12"),
          "nov_kept_nov": period_issue_gate(k2, "2026-11"), "nov_kept_dec": period_issue_gate(k2, "2026-12")}
    assert a3["dec_variance_nov"]["state"] == "none" and a3["dec_variance_dec"]["state"] == "unclassified"
    assert a3["nov_kept_nov"]["state"] == "unclassified" and a3["nov_kept_dec"]["state"] == "classified"
    ex["A3"] = a3
    # A3 continued: December already at (50, 55); the authorized classifier classifies November's (40, 43) through the period path.
    k3 = {"records": [("2026-11", 40), ("2026-12", 10)], "movements": [("2026-11", 43), ("2026-12", 12)], "classifications": []}
    steps = [("before", period_issue_gate(k3, "2026-11")["state"], period_issue_gate(k3, "2026-12")["state"])]
    for label, kwargs in (("admin without explicit grant", {"reviewed": (40, 43), "has_explicit_grant": False}),
                          ("stale reviewed pair (40, 42)", {"reviewed": (40, 42)})):
        try:
            classify_period(k3, "2026-11", **kwargs)
            steps.append((label, "accepted"))
        except rc.StageCostError as exc:
            steps.append((label, str(exc)))
    classify_period(k3, "2026-11", (40, 43))
    steps.append(("classify Nov (40, 43)", period_issue_gate(k3, "2026-11")["state"], period_issue_gate(k3, "2026-12")["state"]))
    k3["movements"].append(("2026-11", 1))          # a later approved change moves November to (40, 44)
    steps.append(("Nov becomes (40, 44)", period_issue_gate(k3, "2026-11")["state"], period_issue_gate(k3, "2026-12")["state"]))
    assert steps == [("before", "unclassified", "unclassified"),
                     ("admin without explicit grant", "MFG_ISSUE_EXPLICIT_GRANT_REQUIRED"),
                     ("stale reviewed pair (40, 42)", "STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED: 40/43"),
                     ("classify Nov (40, 43)", "classified", "unclassified"),
                     ("Nov becomes (40, 44)", "unclassified", "unclassified")]
    ex["A3b"] = steps
    # A3c (owner review of 96961385): November and December stand at the same pair (40, 43), with no M207 classification. A 208 classification
    # binds key + period + pair, so classifying November does not classify December; each period needs its own classification.
    k4 = {"records": [("2026-11", 40)], "movements": [("2026-11", 43), ("2026-12", 2), ("2026-12", -2)], "classifications": []}
    c_steps = [("before", period_issue_gate(k4, "2026-11"), period_issue_gate(k4, "2026-12"))]
    classify_period(k4, "2026-11", (40, 43))
    c_steps.append(("classify Nov (40, 43) via 208", period_issue_gate(k4, "2026-11"), period_issue_gate(k4, "2026-12")))
    assert [(lbl, (n["expected"], n["net"], n["state"]), (d["expected"], d["net"], d["state"])) for lbl, n, d in c_steps] == [
        ("before", (40, 43, "unclassified"), (40, 43, "unclassified")),
        ("classify Nov (40, 43) via 208", (40, 43, "classified"), (40, 43, "unclassified"))]
    ex["A3c"] = [(lbl, n["state"], d["state"]) for lbl, n, d in c_steps]
    # A4 (D4 sign and R2): -0.01 is refused; a missing count is refused; an explicit zero count with 0.01 is a pending variance.
    a4 = {}
    for name, spec in (("negative", {"groups": {"conversion": {"added": {"labor": "-0.01"}, "ewip_pct": 0}}, "count_approved": True}),
                       ("no_count", {"groups": {"conversion": {"added": {"labor": "0.01"}, "ewip_pct": 0}}, "count_approved": False})):
        try:
            calculate_draft({"stage": 2, "units": {"bwip": 0, "received": 0, "completed": 0, "ewip": 0, "spoiled": 0}, "ctx": CTX,
                             "rules": [], **spec})
            a4[name] = None
        except rc.StageCostError as exc:
            a4[name] = str(exc)
    assert a4 == {"negative": "STAGE_COST_NEGATIVE_COST: conversion", "no_count": "STAGE_COST_PERIOD_COUNT_MISSING"}
    ex["A4"] = a4
    # T1 (R3): E1's 800 completed units, an approved move of 640; 160 stay in the stage-1 layer, traceable.
    e1 = rc.stage1_p1()
    lines, left = rc.transfer_from_layers([{"calc": (1, 1, 1), "units": 800, "components": e1["layer"]["components"]}],
                                          [{"id": "MV-1", "units": 640, "to_stage": 2, "received_period": 1}])
    moved = sum(lines[0]["components"].values())
    assert moved + sum(left[0]["components"].values()) == e1["to"] and left[0]["units"] == 160
    ex["T1"] = {"moved_units": 640, "moved_cents": moved, "held_units": left[0]["units"], "held_cents": sum(left[0]["components"].values())}
    return ex


if __name__ == "__main__":
    ex = examples()
    o = ex["M1"]["outputs"]
    print("M1 rule:", ex["M1"]["rule_level"], "normal", o["units"]["normal"], "abnormal", o["units"]["abnormal"], "warnings", ex["M1"]["warnings"])
    for g, v in o["groups"].items():
        print(f"  {g}: C={sar(v['total'])} EU={float(v['eu'])} unit={float(v['unit'])/100:.4f} to={sar(v['to'])} normal={sar(v['normal_display'])} abn={sar(v['abnormal'])} ewip={sar(v['ewip'])}")
    print("  totals to", sar(o["to"]), "abnormal", sar(o["abnormal"]), "ewip", sar(o["ewip"]), "accounted", sar(ex["M1"]["accounted_cents"]))
    print("M2 unset gates:", approval_gates(ex["M2"]["unset"], {}))
    z = ex["M2"]["zero_rule"]["outputs"]
    print("M2 0% rule: abnormal", sar(z["abnormal"]), "to", sar(z["to"]), "ewip", sar(z["ewip"]))
    print("M3:", ex["M3"]["no_units"]["variances"], "| M3b:", ex["M3"]["zero_conversion_eu"]["variances"], "ewip", sar(ex["M3"]["zero_conversion_eu"]["outputs"]["ewip"]))
    for s in ex["A1"]["steps"]:
        print("A1", s)
    print("A2", sar(ex["A2"]["draft"]["outputs"]["to"]), sar(ex["A2"]["draft"]["outputs"]["ewip"]), ex["A2"]["gates_unclassified"], ex["A2"]["gates_classified"], ex["A2"]["gates_classified_but_stale"])
    for k, v in ex["A3"].items():
        print("A3", k, v["expected"], v["net"], v["state"])
    for st in ex["A3b"]:
        print("A3b", st)
    for st in ex["A3c"]:
        print("A3c", st)
    print("A4", ex["A4"])
    print("T1 moved", ex["T1"]["moved_units"], sar(ex["T1"]["moved_cents"]), "held", ex["T1"]["held_units"], sar(ex["T1"]["held_cents"]))
    print("OK")
