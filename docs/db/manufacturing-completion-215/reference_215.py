"""Reference model for the M215 design (docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md): posting approved M209 stage calculations,
finished-goods receipt (on_completion / on_period_costing), the single path to `done`, stage_costs as an incremental summary.

Run: python3 -I docs/db/manufacturing-completion-215/reference_215.py   ->   last line "ALL PASS (<n> checks)"
Every number in the design document is asserted here. Each RED check reproduces a wrong behaviour (legacy or rejected option) and must
show that the wrong result differs from the GREEN one; a RED check that stops differing fails the run.

No database. Stage results come from docs/db/stage-costing-260/reference_calculator.py (the calculator M209 is parity-matched to,
8,030 cases, 0 differences), imported unchanged. Money is integer halalas; stock values are 4-decimal Decimals (212/214 scale).
"""
import os
import random
import sys
from decimal import Decimal as D, ROUND_HALF_UP
from fractions import Fraction as F

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stage-costing-260"))
import reference_calculator as rc  # noqa: E402

CHECKS = 0


def check(label, got, want):
    global CHECKS
    if got != want:
        raise SystemExit(f"FAIL {label}: got {got!r} want {want!r}")
    CHECKS += 1
    print(f"PASS {label}: {got}")


def red(label, wrong, right):
    """RED: the rejected behaviour gives `wrong`; the design gives `right`; they must differ."""
    global CHECKS
    if wrong == right:
        raise SystemExit(f"FAIL RED {label}: the rejected behaviour no longer differs ({wrong!r})")
    CHECKS += 1
    print(f"RED  {label}: rejected={wrong} design={right}")


def refused(label, fn, code):
    global CHECKS
    try:
        fn()
    except Refusal as e:
        if not str(e).startswith(code):
            raise SystemExit(f"FAIL {label}: refused with {e} want {code}")
        CHECKS += 1
        print(f"PASS {label}: refused {code}")
        return
    raise SystemExit(f"FAIL {label}: not refused (want {code})")


class Refusal(Exception):
    pass


def sar(c):
    return f"{D(c) / 100:,.2f}"


def r2(x):
    return x.quantize(D("0.01"), rounding=ROUND_HALF_UP)


def month_end(m):
    y, mo = map(int, m.split("-"))
    nxt = f"{y + (mo == 12)}-{(mo % 12) + 1:02d}-01"
    import datetime
    return (datetime.date.fromisoformat(nxt) - datetime.timedelta(days=1)).isoformat()


def next_month(m):
    y, mo = map(int, m.split("-"))
    return f"{y + (mo == 12)}-{(mo % 12) + 1:02d}"


# ------------------------------------------------------------------ the org: accounts, mappings, periods, grants
WIP, RM, PK, FG, LAB, OH, ABN, VAR = "1340", "1311", "1312", "1350", "2102", "5140", "5952", "5960"


def default_mappings():
    """event -> {work_center or None: (debit, credit)}. One WIP control (K4): every WIP side is the MATERIAL_ISSUE debit."""
    return {"MATERIAL_ISSUE": {None: (WIP, RM)}, "LABOR_APPLIED": {None: (WIP, LAB)}, "OH_APPLIED": {None: (WIP, OH)},
            "ABNORMAL_SCRAP": {None: (ABN, WIP)}, "MFG_PERIOD_VARIANCE": {None: (VAR, WIP)}, "FG_RECEIPT": {None: (FG, WIP)}}


def mapping_readiness(m, needs_abnormal=True, needs_variance=False):
    """Design §4.6. Returns the blocker codes, sorted."""
    out = set()
    wip = m.get("MATERIAL_ISSUE", {}).get(None, (None, None))[0]
    if wip is None:
        return ["MATERIAL_ISSUE_MAPPING_MISSING"]
    sides = []
    for ev, side in (("LABOR_APPLIED", 0), ("OH_APPLIED", 0), ("ABNORMAL_SCRAP", 1), ("MFG_PERIOD_VARIANCE", 1), ("FG_RECEIPT", 1)):
        for wc, pair in m.get(ev, {}).items():
            sides.append((ev, pair[side]))
    for ev in ("LABOR_APPLIED", "OH_APPLIED"):
        if None not in m.get(ev, {}):
            out.add(f"{ev}_MAPPING_MISSING")
    if needs_abnormal and None not in m.get("ABNORMAL_SCRAP", {}):
        out.add("ABNORMAL_SCRAP_MAPPING_MISSING")
    if needs_variance and None not in m.get("MFG_PERIOD_VARIANCE", {}):
        out.add("STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED")
    if any(acct != wip for _, acct in sides):
        out.add("MFG_WIP_ACCOUNT_DIVERGENT")
    return sorted(out)


class Org:
    def __init__(self, periods=None):
        self.periods = periods or {"2026-11": "open", "2026-12": "open", "2027-01": "open"}
        self.map = default_mappings()
        self.gl = []                      # entries {id, key, date, lines: [(acct, cents)]}
        self.bins = {}                    # (product, wh) -> [qty Fraction, value Decimal]
        self.sle = []                     # {product, wh, qty, svd, gl_amount, date, voucher}
        self.cutover = True               # 214 cutover done (mode p2)
        self.grants = {}                  # user -> set of keys held by an explicit role
        self.admins = set()               # org admins (bypass ordinary keys only)
        self.idem = {}                    # idempotency key -> (fingerprint, result)
        self.calcs = {}
        self.stage_costs = []
        self.mos = {}
        self.late_effects = []
        self.pending_draws = {}

    # 210/214 accounting period helpers (design §4.4)
    def status(self, month):
        return self.periods.get(month)

    def assert_open(self, date):
        st = self.status(date[:7])
        if st is None:
            raise Refusal("ACCOUNTING_PERIOD_UNDEFINED")
        if st != "open":
            raise Refusal("PERIOD_CLOSED")

    def non_inventory_date(self, costing_month):
        """K2: end of the costing period if its accounting period is open, else the first open date after it; a missing period on the way
        is refused (213 M4)."""
        m = costing_month
        first = True
        while True:
            st = self.status(m)
            if st is None:
                raise Refusal("ACCOUNTING_PERIOD_UNDEFINED")
            if st == "open":
                return month_end(m) if first else f"{m}-01"
            m, first = next_month(m), False

    def post(self, key, date, lines):
        lines = [(a, c) for a, c in lines if c != 0]
        assert sum(c for _, c in lines) == 0, f"unbalanced {key}"
        if not lines:
            return None
        self.assert_open(date)
        e = {"id": f"JE{len(self.gl) + 1}", "key": key, "date": date, "lines": lines}
        self.gl.append(e)
        return e["id"]

    def balance(self, acct, upto=None):
        return sum(c for e in self.gl if upto is None or e["date"] <= upto for a, c in e["lines"] if a == acct)

    def has(self, user, key, explicit_only):
        if key in self.grants.get(user, set()):
            return True
        return (not explicit_only) and user in self.admins

    # 214-shaped incoming writer, by value (design §4.5): svd = value exactly; gl_amount = round(after,2) - round(before,2)
    def receive(self, product, wh, qty, value_cents, date, voucher):
        b = self.bins.setdefault((product, wh), [F(0), D("0.0000")])
        before = b[1]
        b[0] += qty
        b[1] = before + D(value_cents) / 100
        gl_amount = int((r2(b[1]) - r2(before)) * 100)
        self.sle.append({"product": product, "wh": wh, "qty": qty, "svd": (D(value_cents) / 100).quantize(D("0.0001")), "gl_amount": gl_amount, "date": date,
                         "voucher": voucher})
        return gl_amount

    def issue_material(self, mo, stage, cents, date, credit=RM):
        """M214: Dr WIP / Cr inventory at the issue, in the issue's own transaction (already decided, K3)."""
        self.post(f"mfg-issue-214:{mo}:{stage}:{date}:{cents}", date, [(WIP, cents), (credit, -cents)])
        self.mos[mo]["material_gl"] += cents


# ------------------------------------------------------------------ manufacturing order and calculations
def new_mo(org, mo, stages, policy, wh="W-FG", product="FG-1"):
    org.mos[mo] = {"stages": stages, "policy": policy, "status": "in_progress", "wh": wh, "product": product, "material_gl": 0,
                   "awaiting": [], "received_qty": F(0), "received_cents": 0, "receipts": []}


def add_calc(org, cid, mo, stage, month, spec, saved_by="u-saver", approved_by="u-approver", sources=(), state="approved",
             variance=None):
    """spec is the reference_calculator stage spec (the 209 inputs). variance: {"conversion": cents} for a D4 period variance (M3 shape:
    cost in a period with no equivalent units)."""
    res = rc.stage_wa(spec) if variance is None else None
    org.calcs[cid] = {"id": cid, "mo": mo, "stage": stage, "month": month, "spec": spec, "res": res, "saved_by": saved_by,
                      "approved_by": approved_by, "sources": list(sources), "state": state, "variance": variance,
                      "variance_approved": False, "variance_classified": False, "inputs_changed": False,
                      "draws": org.pending_draws.pop(cid, {})}
    return org.calcs[cid]


def added(spec, group):
    g = spec["groups"].get(group)
    return {c: rc.cents(a) for c, a in (g or {}).get("added", {}).items()}


def bwip_total(spec):
    return sum(rc.cents(a) for g in spec["groups"].values() for a in g.get("bwip", {}).values())


def fingerprint(calc):
    return (calc["id"], calc["res"]["to"] if calc["res"] else 0, calc["res"]["units"]["completed"] if calc["res"] else 0)


def _post_gates(org, c, actor):
    """Design §4.1, in order, before any write. Each condition is (refused?, code)."""
    mo = org.mos[c["mo"]]
    settles_effect = any(e["status"] == "open" and e["calc"] == c["id"] for e in org.late_effects)
    gates = [
        (lambda: not org.has(actor, "manufacturing.costing.post", explicit_only=True), "MFG_COSTING_POST_DENIED"),
        (lambda: actor == c["saved_by"], "MFG_COSTING_POST_SELF_DENIED"),
        (lambda: not org.cutover, "MFG_POSTING_REQUIRES_INVENTORY_CUTOVER"),
        (lambda: c["state"] == "posted", "STAGE_COST_ALREADY_POSTED"),
        (lambda: c["state"] != "approved", "STAGE_COST_NOT_APPROVED"),
        (lambda: c["inputs_changed"], "STAGE_COST_SOURCE_INPUTS_CHANGED"),
        (lambda: any(org.calcs[s]["state"] != "posted" for s in c["sources"]), "MFG_POSTING_SOURCE_NOT_POSTED"),
        (lambda: mo["status"] == "done" and not settles_effect, "MFG_ORDER_ALREADY_DONE"),
        (lambda: c["variance"] and not (c["variance_classified"] and c["variance_approved"]),
         "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED"),
    ]
    for refused_if, code in gates:
        if refused_if():
            raise Refusal(code)
    res = c["res"]
    blockers = mapping_readiness(org.map, needs_abnormal=bool(res and res["abnormal"] > 0), needs_variance=bool(c["variance"]))
    if blockers:
        raise Refusal(blockers[0])


def _non_inventory_lines(org, c):
    """§4.2: labor and overhead absorption, the approved period variance, the abnormal loss. Material was posted at the issue (214);
    the transfer to the next stage writes nothing (K4)."""
    lines = []
    for comp, cents in added(c["spec"], "conversion").items():
        dr, cr = org.map["LABOR_APPLIED" if comp == "labor" else "OH_APPLIED"][None]
        lines += [(dr, cents), (cr, -cents)]
    if c["variance"]:
        dr, cr = org.map["MFG_PERIOD_VARIANCE"][None]
        v = sum(c["variance"].values())
        lines += [(dr, v), (cr, -v)]
    if c["res"] and c["res"]["abnormal"]:
        dr, cr = org.map["ABNORMAL_SCRAP"][None]
        lines += [(dr, c["res"]["abnormal"]), (cr, -c["res"]["abnormal"])]
    return lines


def _stage_costs_row(c):
    """K8: incremental summary; transferred-in in its own column, never in the incremental cost."""
    res, spec = c["res"], c["spec"]
    row = {"mo": c["mo"], "stage": c["stage"], "month": c["month"], "calc": c["id"]}
    if res:
        return {**row, "incremental": sum(added(spec, "material").values()) + sum(added(spec, "conversion").values()),
                "transferred_in": sum(added(spec, "transferred_in").values()), "beginning_wip": bwip_total(spec),
                "to": res["to"], "abnormal": res["abnormal"], "ewip": res["ewip"], "accounted": res["accounted"]}
    v = sum(c["variance"].values())
    return {**row, "incremental": v, "transferred_in": 0, "beginning_wip": 0, "to": 0, "abnormal": 0, "ewip": 0, "accounted": v,
            "variance": v}


def post_calc(org, cid, actor, today, key, payload=None, idempotency=True):
    """Design §4.2: one transaction. Returns {'entries': [...], 'receipt': ...}. payload overrides the fingerprint (to test conflicts)."""
    c = org.calcs[cid]
    fp = payload or fingerprint(c)
    if idempotency and key in org.idem:
        if org.idem[key][0] != fp:
            raise Refusal("MFG_POSTING_IDEMPOTENCY_CONFLICT")
        return org.idem[key][1]
    _post_gates(org, c, actor)
    mo, res = org.mos[c["mo"]], c["res"]
    date_ni = org.non_inventory_date(c["month"])
    last = c["stage"] == mo["stages"][-1]
    has_output = bool(res and last and res["to"] > 0)
    receipt_now = has_output and mo["policy"] == "on_period_costing"
    if receipt_now:
        org.assert_open(today)          # the receipt is dated by its SLE (K2), checked before any write
    # ---- writes (all or nothing: every check above ran first)
    je = org.post(f"mfg-post-215:{cid}", date_ni, _non_inventory_lines(org, c))
    entries = [je] if je else []
    receipt = None
    if receipt_now:
        receipt = fg_receipt(org, c["mo"], res["layer"]["units"], res["to"], today, f"mfg-fg-215:{cid}")
        entries.append(receipt["entry"])
    elif has_output:
        mo["awaiting"].append((cid, res["layer"]["units"], res["to"]))
    org.stage_costs.append(_stage_costs_row(c))
    for e in org.late_effects:
        if e["calc"] == cid and e["status"] == "open":
            e["status"], e["settlement_ref"] = "settled", je
    c["state"] = "posted"
    out = {"entries": entries, "receipt": receipt}
    org.idem[key] = (fp, out)
    return out


def fg_receipt(org, mo_id, units, cents, today, key):
    mo = org.mos[mo_id]
    gl_amount = org.receive(mo["product"], mo["wh"], units, cents, today, key)
    _, cr = org.map["FG_RECEIPT"][None]
    je = org.post(key, today, [(FG, gl_amount), (cr, -cents), *([("ROUNDING", cents - gl_amount)] if cents != gl_amount else [])])
    mo["received_qty"] += units
    mo["received_cents"] += cents
    mo["receipts"].append((key, units, cents))
    return {"entry": je, "units": units, "cents": cents, "gl_amount": gl_amount}


def latest_posted(org, mo_id):
    """per stage, the latest posted calculation"""
    out = {}
    for c in org.calcs.values():
        if c["mo"] == mo_id and c["state"] == "posted" and c["res"]:
            if c["stage"] not in out or c["month"] > out[c["stage"]]["month"]:
                out[c["stage"]] = c
    return out


def held_layers(org, mo_id):
    """completed output of a non-last stage not yet drawn by a transfer (stays in WIP)."""
    mo = org.mos[mo_id]
    drawn = {}
    for c in org.calcs.values():
        if c["mo"] == mo_id:
            for s, u in c.get("draws", {}).items():
                drawn[s] = drawn.get(s, 0) + u
    held = 0
    for c in org.calcs.values():
        if c["mo"] == mo_id and c["res"] and c["stage"] != mo["stages"][-1] and c["state"] == "posted":
            held += c["res"]["layer"]["units"] - drawn.get(c["id"], 0)
    return held


def complete_mo(org, mo_id, actor, today, key):
    """Design §4.3: the single path to `done`."""
    mo = org.mos[mo_id]
    if key in org.idem:
        return org.idem[key][1]
    gates = [
        (lambda: not org.has(actor, "manufacturing.orders.complete", explicit_only=False), "MFG_ORDER_COMPLETE_DENIED"),
        (lambda: mo["status"] == "done", "MFG_ORDER_ALREADY_DONE"),
        (lambda: mo["policy"] == "on_completion" and mo["awaiting"]
         and not org.has(actor, "manufacturing.costing.post", explicit_only=True), "MFG_COSTING_POST_DENIED"),
        (lambda: any(c["mo"] == mo_id and c["state"] != "posted" for c in org.calcs.values()), "MFG_COMPLETE_UNPOSTED_CALCULATION"),
        (lambda: any(c["res"]["ewip"] > 0 for c in latest_posted(org, mo_id).values()), "MFG_COMPLETE_WIP_REMAINS"),
        (lambda: held_layers(org, mo_id) > 0, "MFG_COMPLETE_TRANSFER_PENDING"),
        (lambda: any(e["mo"] == mo_id and e["status"] == "open" for e in org.late_effects), "MFG_CLOSED_ORDER_EFFECTS_OPEN"),
    ]
    for refused_if, code in gates:
        if refused_if():
            raise Refusal(code)
    receipt = None
    if mo["awaiting"]:
        units = sum(u for _, u, _ in mo["awaiting"])
        cents = sum(c for _, _, c in mo["awaiting"])
        org.assert_open(today)
        receipt = fg_receipt(org, mo_id, units, cents, today, f"mfg-fg-215:complete:{mo_id}")
        mo["awaiting"] = []
    if mo["received_qty"] == 0:
        raise Refusal("MFG_COMPLETE_NOTHING_RECEIVED")
    mo["status"] = "done"     # last write of the transaction (contract §22.3 item 12)
    mo["completed_quantity"] = mo["received_qty"]
    mo["total_cost"] = mo["received_cents"]
    out = {"receipt": receipt, "status": "done"}
    org.idem[key] = ("complete", out)
    return out


def wip_engine(org, mo_id):
    """engine side of the WIP control for one MO: Σ latest ending WIP per stage + held layers value + awaiting receipt + unposted material"""
    lp = latest_posted(org, mo_id)
    ewip = sum(c["res"]["ewip"] for c in lp.values())
    awaiting = sum(c for _, _, c in org.mos[mo_id]["awaiting"])
    held = 0
    for c in org.calcs.values():
        if c["mo"] == mo_id and c["res"] and c["state"] == "posted" and c["stage"] != org.mos[mo_id]["stages"][-1]:
            held += c["res"]["to"] - c.get("drawn_cents", 0)
    posted_material = sum(sum(added(c["spec"], "material").values()) for c in org.calcs.values()
                          if c["mo"] == mo_id and c["state"] == "posted" and c["res"])
    unposted_material = org.mos[mo_id]["material_gl"] - posted_material
    return ewip + awaiting + held + unposted_material


def grant_default(org):
    org.grants = {"u-poster": {"manufacturing.costing.post", "manufacturing.orders.complete"},
                  "u-completer": {"manufacturing.orders.complete"}}
    org.admins = {"u-admin"}


# ------------------------------------------------------------------ specs
def spec(stage, units, mat_added=None, conv_added=None, conv_pct=50, ti=None, mat_pct=100, bwip=None, normal_rate=0, spoil_pct=100):
    g = {}
    if ti is not None:
        g["transferred_in"] = {"added": ti, "ewip_pct": 100, "spoil_pct": spoil_pct}
    if mat_added is not None or (bwip and "material" in bwip):
        g["material"] = {"added": mat_added or {}, "ewip_pct": mat_pct, "spoil_pct": spoil_pct}
    g["conversion"] = {"added": conv_added or {}, "ewip_pct": conv_pct, "spoil_pct": spoil_pct}
    for grp, comps in (bwip or {}).items():
        g[grp]["bwip"] = comps
    u = {"bwip": 0, "received": 0, "completed": 0, "ewip": 0, "spoiled": 0, **units}
    return {"stage": stage, "units": u, "normal_rate": normal_rate, "inspection_pct": 100, "groups": g}


def draw(org, source_cid, units, receiving_cid=None):
    src = org.calcs[source_cid]
    lines, _ = rc.transfer_from_layers([{"calc": (src["stage"], src["month"], 1), **src["res"]["layer"]}],
                                       [{"id": "T", "units": units, "to_stage": src["stage"] + 1, "received_period": src["month"]}])
    src["drawn_cents"] = src.get("drawn_cents", 0) + lines[0]["total"]
    if receiving_cid:
        org.pending_draws.setdefault(receiving_cid, {})[source_cid] = units
    return rc.ti_from_lines(lines), lines[0]["total"]


def ewip_comps(org, cid, group):
    return rc.ewip_components(org.calcs[cid]["res"], group)


# ================================================================== W — the owner's two-stage example (roll -> forming), 13,500
def scenario_w(policy="on_period_costing", idempotency=True):
    org = Org()
    grant_default(org)
    new_mo(org, "MO-W", [1, 2], policy, product="CUP-1")
    # material issued in November through 214 (Dr WIP / Cr RM at each issue)
    org.issue_material("MO-W", 1, 620000, "2026-11-03")
    org.issue_material("MO-W", 2, 380000, "2026-11-20")
    s1 = spec(1, {"received": 620, "completed": 500, "ewip": 100, "spoiled": 20}, {"material": "6200"},
              {"labor": "1700", "OH": "1300"}, conv_pct=80)
    add_calc(org, "W-S1-NOV", "MO-W", 1, "2026-11", s1)
    org.calcs["W-S1-NOV"]["res"] = rc.stage_wa(s1)
    ti, _ = draw(org, "W-S1-NOV", 500, "W-S2-NOV")
    s2 = spec(2, {"received": 500, "completed": 500}, {"material": "3800"}, {"labor": "300", "OH": "200"}, ti=ti, mat_pct=0)
    add_calc(org, "W-S2-NOV", "MO-W", 2, "2026-11", s2, sources=["W-S1-NOV"])
    return org


org = scenario_w()
c1, c2 = org.calcs["W-S1-NOV"]["res"], org.calcs["W-S2-NOV"]["res"]
check("W1 roll: transferred to forming", sar(c1["to"]), "7,500.00")
check("W1 roll: abnormal scrap (period loss)", sar(c1["abnormal"]), "300.00")
check("W1 roll: ending WIP (100 u, material 100%, conversion 80%)", sar(c1["ewip"]), "1,400.00")
check("W1 forming: finished goods 500 u", sar(c2["to"]), "11,800.00")
check("W1 forming: unit cost", f"{D(c2['to']) / 100 / 500:.2f}", "23.60")
refused("W2 forming posted before roll", lambda: post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "k-w2"),
        "MFG_POSTING_SOURCE_NOT_POSTED")
check("W2 refusal left no trace (entries, SLE)", (len(org.gl), len(org.sle)), (2, 0))
p1 = post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "k-w1")
p2 = post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "k-w2")
inputs = 620000 + 380000 + 170000 + 130000 + 30000 + 20000
check("W3 Σ incremental inputs (RM + labor + OH)", sar(inputs), "13,500.00")
check("W3 RM / labor / OH", (sar(620000 + 380000), sar(170000 + 30000), sar(130000 + 20000)), ("10,000.00", "2,000.00", "1,500.00"))
fg, ewip, abn = c2["to"], c1["ewip"] + c2["ewip"], c1["abnormal"] + c2["abnormal"]
check("W3 outputs FG / ending WIP / abnormal", (sar(fg), sar(ewip), sar(abn)), ("11,800.00", "1,400.00", "300.00"))
check("W3 FG + WIP + abnormal = inputs", sar(fg + ewip + abn), "13,500.00")
check("W3 GL WIP after posting = ending WIP", sar(org.balance(WIP)), "1,400.00")
check("W3 GL FG = FG bin = SLE", (sar(org.balance(FG)), str(org.bins[("CUP-1", "W-FG")][1]), len(org.sle)), ("11,800.00", "11800.0000", 1))
check("W3 GL abnormal loss / labor clearing / OH applied", (sar(org.balance(ABN)), sar(-org.balance(LAB)), sar(-org.balance(OH))),
      ("300.00", "2,000.00", "1,500.00"))
check("W3 the transfer of 7,500.00 writes no journal line (K4)", any(abs(c) == 750000 for e in org.gl for _, c in e["lines"]), False)
sc = [r for r in org.stage_costs if r["mo"] == "MO-W"]
check("W4 stage_costs incremental Σ = inputs", sar(sum(r["incremental"] for r in sc)), "13,500.00")
check("W4 stage_costs transferred-in in its own column", [sar(r["transferred_in"]) for r in sc], ["0.00", "7,500.00"])
red("W4 cumulative stage_costs (Σ stage totals) double counts the transfer", sar(sum(r["accounted"] for r in sc)), sar(inputs))
check("W4 double count = the transferred cost exactly", sar(sum(r["accounted"] for r in sc) - inputs), "7,500.00")
n_gl, n_sle = len(org.gl), len(org.sle)
again = post_calc(org, "W-S2-NOV", "u-poster", "2026-12-09", "k-w2")
check("W5 retry, same key: same result", again == p2, True)
check("W5 retry: no second SLE, no second journal", (len(org.gl), len(org.sle)), (n_gl, n_sle))
check("W5 retry: FG bin unchanged", (org.bins[("CUP-1", "W-FG")][0], str(org.bins[("CUP-1", "W-FG")][1])), (F(500), "11800.0000"))
refused("W5 same key, other payload (501 u)", lambda: post_calc(org, "W-S2-NOV", "u-poster", "2026-12-09", "k-w2",
                                                                  payload=("W-S2-NOV", 1180000, F(501))), "MFG_POSTING_IDEMPOTENCY_CONFLICT")
refused("W5 new key on a posted calculation", lambda: post_calc(org, "W-S2-NOV", "u-poster", "2026-12-09", "k-w2b"),
        "STAGE_COST_ALREADY_POSTED")
# RED: the same retry without the idempotency record (what a retry does on a writer with no key)
org_r = scenario_w()
post_calc(org_r, "W-S1-NOV", "u-poster", "2026-12-08", "k-w1")
post_calc(org_r, "W-S2-NOV", "u-poster", "2026-12-08", "k-w2")
org_r.calcs["W-S2-NOV"]["state"] = "approved"      # a writer that does not record that it posted
post_calc(org_r, "W-S2-NOV", "u-poster", "2026-12-09", "k-w2-retry", idempotency=False)
red("W5 retry without an idempotency record: FG SLE rows", len(org_r.sle), 1)
red("W5 retry without an idempotency record: FG value", str(org_r.bins[("CUP-1", "W-FG")][1]), "11800.0000")
refused("W6 completion with 100 u in roll WIP", lambda: complete_mo(org, "MO-W", "u-poster", "2026-12-10", "k-cw"),
        "MFG_COMPLETE_WIP_REMAINS")
check("W6 order stays in_progress", org.mos["MO-W"]["status"], "in_progress")

# December: the 100 roll units finish; forming takes them; then completion
org.issue_material("MO-W", 2, 76000, "2026-12-05")
s1d = spec(1, {"bwip": 100, "completed": 100}, {}, {"labor": "80", "OH": "20"}, conv_pct=80,
           bwip={"material": ewip_comps(org, "W-S1-NOV", "material"), "conversion": ewip_comps(org, "W-S1-NOV", "conversion")})
add_calc(org, "W-S1-DEC", "MO-W", 1, "2026-12", s1d, sources=["W-S1-NOV"])
ti_d, _ = draw(org, "W-S1-DEC", 100, "W-S2-DEC")
s2d = spec(2, {"received": 100, "completed": 100}, {"material": "760"}, {"labor": "60", "OH": "40"}, ti=ti_d, mat_pct=0)
add_calc(org, "W-S2-DEC", "MO-W", 2, "2026-12", s2d, sources=["W-S1-DEC", "W-S2-NOV"])
check("W7 roll December transferred (1,400.00 carried + 100.00 added)", sar(org.calcs["W-S1-DEC"]["res"]["to"]), "1,500.00")
check("W7 forming December FG 100 u (1,500.00 + 760.00 + 100.00)", sar(org.calcs["W-S2-DEC"]["res"]["to"]), "2,360.00")
post_calc(org, "W-S1-DEC", "u-poster", "2027-01-06", "k-w7a")
post_calc(org, "W-S2-DEC", "u-poster", "2027-01-06", "k-w7b")
refused("W7 completion by a member without orders.complete", lambda: complete_mo(org, "MO-W", "u-nobody", "2027-01-06", "k-cw2"),
        "MFG_ORDER_COMPLETE_DENIED")
done = complete_mo(org, "MO-W", "u-completer", "2027-01-06", "k-cw2")
check("W7 order done; FG 600 u / 14,160.00", (org.mos["MO-W"]["status"], org.mos["MO-W"]["completed_quantity"], sar(org.mos["MO-W"]["total_cost"])),
      ("done", F(600), "14,160.00"))
check("W7 GL WIP = 0 after the last receipt", org.balance(WIP), 0)
check("W7 all inputs = FG + abnormal", sar(inputs + 76000 + 10000 + 10000), sar(org.mos["MO-W"]["total_cost"] + 30000))
check("W7 completion replay returns the same result", complete_mo(org, "MO-W", "u-completer", "2027-01-07", "k-cw2") == done, True)
refused("W7 second completion with a new key", lambda: complete_mo(org, "MO-W", "u-completer", "2027-01-07", "k-cw3"),
        "MFG_ORDER_ALREADY_DONE")

# ================================================================== K2 — dates (dual rule) and the named WIP item
org = scenario_w()
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a")
post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "b")
check("D1 non-inventory lines dated at the end of the costing period (Nov open)", sorted({e["date"] for e in org.gl[2:4]}), ["2026-11-30"])
check("D1 FG receipt dated by its SLE (posting day)", (org.gl[-1]["date"], org.sle[-1]["date"]), ("2026-12-08", "2026-12-08"))
check("D1 inventory GL = SLE at every date (Nov 30: FG 0; Dec 8: 11,800.00)", (org.balance(FG, "2026-11-30"), sar(org.balance(FG, "2026-12-08"))),
      (0, "11,800.00"))
wip_nov30 = org.balance(WIP, "2026-11-30")
check("D1 GL WIP at Nov 30", sar(wip_nov30), "13,200.00")
check("D1 named item at Nov 30: Nov FG received Dec 8", sar(wip_nov30 - 140000), "11,800.00")
check("D1 named item gone after Dec 8", sar(org.balance(WIP, "2026-12-08") - 140000), "0.00")
# rejected option (a): receipt journal at the period end while its SLE is dated Dec 8
red("D1 option (a): FG GL at Nov 30 vs SLE at Nov 30", sar(org.balance(FG)), sar(org.balance(FG, "2026-11-30")))
org = scenario_w()
org.periods["2026-11"] = "closed"
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a")
check("D2 Nov closed: non-inventory lines move to the first open date", org.gl[-1]["date"], "2026-12-01")
org = scenario_w()
del org.periods["2026-11"]
org.gl = []            # the 214 issues would themselves have been refused without a period (M4 in 214)
refused("D3 no accounting period for the costing month (213 M4)", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"),
        "ACCOUNTING_PERIOD_UNDEFINED")
check("D3 refusal left no trace", (len(org.gl), org.calcs["W-S1-NOV"]["state"]), (0, "approved"))
org = scenario_w()
org.periods["2026-12"] = "closed"
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a")
n = len(org.gl)
refused("D4 FG receipt day in a closed period: whole posting refused", lambda: post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "b"),
        "PERIOD_CLOSED")
check("D4 nothing written (no labor lines, no SLE)", (len(org.gl), len(org.sle), org.calcs["W-S2-NOV"]["state"]), (n, 0, "approved"))

# ================================================================== K1 — authority
org = scenario_w()
refused("A1 member without any key", lambda: post_calc(org, "W-S1-NOV", "u-nobody", "2026-12-08", "a"), "MFG_COSTING_POST_DENIED")
refused("A2 org admin without an explicit grant (no bypass)", lambda: post_calc(org, "W-S1-NOV", "u-admin", "2026-12-08", "a"),
        "MFG_COSTING_POST_DENIED")
org.grants["u-saver"] = {"manufacturing.costing.post"}
refused("A3 the calculation's saver (R4)", lambda: post_calc(org, "W-S1-NOV", "u-saver", "2026-12-08", "a"), "MFG_COSTING_POST_SELF_DENIED")
org.grants["u-poster"] = set()
refused("A4 revoked grant", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"), "MFG_COSTING_POST_DENIED")
org = scenario_w()
org.cutover = False
refused("A5 before the 214 inventory cutover", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"),
        "MFG_POSTING_REQUIRES_INVENTORY_CUTOVER")
org = scenario_w()
org.calcs["W-S1-NOV"]["state"] = "calculated"
refused("A6 calculation not approved", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"), "STAGE_COST_NOT_APPROVED")
org = scenario_w()
org.calcs["W-S1-NOV"]["inputs_changed"] = True
refused("A7 approved but its live inputs changed", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"),
        "STAGE_COST_SOURCE_INPUTS_CHANGED")

# ================================================================== M — mapping readiness (single WIP control, K4/K6)
seed77 = default_mappings()
seed77["LABOR_APPLIED"] = {None: ("134100", LAB)}
seed77["MATERIAL_ISSUE"] = {None: ("134100", RM)}
seed77["OH_APPLIED"] = {None: ("134100", OH), "PACKING": ("134500", OH)}
seed77["FG_RECEIPT"] = {None: ("135100", "134500")}
seed77["ABNORMAL_SCRAP"] = {None: ("595200", "135100")}
check("M1 legacy seed 77 (per-stage WIP 134100/134500, abnormal credit to FG)", mapping_readiness(seed77), ["MFG_WIP_ACCOUNT_DIVERGENT"])
m = default_mappings()
del m["ABNORMAL_SCRAP"]
check("M2 abnormal > 0 without ABNORMAL_SCRAP", mapping_readiness(m), ["ABNORMAL_SCRAP_MAPPING_MISSING"])
check("M2 abnormal = 0 without ABNORMAL_SCRAP passes", mapping_readiness(m, needs_abnormal=False), [])
org = scenario_w()
org.map = seed77
refused("M3 posting with the seed-77 mapping", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a"), "MFG_WIP_ACCOUNT_DIVERGENT")

# ================================================================== C1 — canonical case 1 (contract §22.5) under on_completion
org = Org()
grant_default(org)
new_mo(org, "MO-C1", [1, 2], "on_completion", product="FG-C1")
org.issue_material("MO-C1", 1, 60000, "2026-11-02")
org.issue_material("MO-C1", 1, 40000, "2026-11-03")
org.issue_material("MO-C1", 2, 9000, "2026-11-10", credit=PK)
s1 = spec(1, {"received": 100, "completed": 90, "spoiled": 10}, {"material": "1000"}, {"labor": "200", "OH": "100"},
          normal_rate=F(8, 90))
add_calc(org, "C1-S1", "MO-C1", 1, "2026-11", s1)
ti, _ = draw(org, "C1-S1", 90, "C1-S2")
s2 = spec(2, {"received": 90, "completed": 90}, {"material": "90"}, {"labor": "160", "OH": "96"}, ti=ti)
add_calc(org, "C1-S2", "MO-C1", 2, "2026-11", s2, sources=["C1-S1"])
check("C1 stage 1 transferred (good 90 + normal scrap 8 absorbed)", sar(org.calcs["C1-S1"]["res"]["to"]), "1,274.00")
check("C1 stage 1 abnormal 2 u", sar(org.calcs["C1-S1"]["res"]["abnormal"]), "26.00")
check("C1 FG 90 u", sar(org.calcs["C1-S2"]["res"]["to"]), "1,620.00")
post_calc(org, "C1-S1", "u-poster", "2026-11-30", "c1a")
post_calc(org, "C1-S2", "u-poster", "2026-11-30", "c1b")
check("C1 on_completion: posting the last stage receives nothing yet", (len(org.sle), sar(org.balance(WIP))), (0, "1,620.00"))
refused("C1 completion by orders.complete alone (on_completion needs costing.post)",
        lambda: complete_mo(org, "MO-C1", "u-completer", "2026-11-30", "c1c"), "MFG_COSTING_POST_DENIED")
complete_mo(org, "MO-C1", "u-poster", "2026-11-30", "c1c")
check("C1 FG SLE +90 @ 18.00", (org.sle[-1]["qty"], str(org.sle[-1]["svd"])), (F(90), "1620.0000"))
check("C1 invariant FG + WIP + abnormal = 1,646.00", sar(org.balance(FG) + org.balance(WIP) + org.balance(ABN)), "1,646.00")
check("C1 GL WIP 0, MO done", (org.balance(WIP), org.mos["MO-C1"]["status"]), (0, "done"))
red("C1 legacy 186 completion total (Σ material only)", sar(100000 + 9000), sar(org.mos["MO-C1"]["total_cost"]))
# M6: late labor on the done order (213 routes it to December, stage 2); D4 period variance; settled by the posting
org.periods["2026-12"] = "open"
add_calc(org, "C1-S2-DEC", "MO-C1", 2, "2026-12", None, sources=["C1-S2"], variance={"conversion": 12000})
org.late_effects.append({"mo": "MO-C1", "calc": "C1-S2-DEC", "status": "open", "settlement_ref": None})
refused("C1-L variance not approved", lambda: post_calc(org, "C1-S2-DEC", "u-poster", "2027-01-05", "l1"),
        "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED")
org.calcs["C1-S2-DEC"]["variance_classified"] = org.calcs["C1-S2-DEC"]["variance_approved"] = True
org.calcs["C1-S2-DEC"]["spec"] = {"groups": {"conversion": {"added": {"labor": "120"}}}}
post_calc(org, "C1-S2-DEC", "u-poster", "2027-01-05", "l1")
check("C1-L late labor 120.00: Dr WIP / Cr labor, Dr variance / Cr WIP, dated Dec 31", (org.gl[-1]["date"], sar(org.balance(VAR)), org.balance(WIP)),
      ("2026-12-31", "120.00", 0))
check("C1-L FG untouched, effect settled with its journal", (sar(org.balance(FG)), org.late_effects[0]["status"], org.late_effects[0]["settlement_ref"]),
      ("1,620.00", "settled", org.gl[-1]["id"]))

# ================================================================== C2 — canonical case 2 (partial receipts), both receipt policies
def scenario_c2(policy):
    org = Org()
    grant_default(org)
    new_mo(org, "MO-C2", [1], policy, product="FG-C2")
    org.issue_material("MO-C2", 1, 100000, "2026-11-02")
    s = spec(1, {"received": 100, "completed": 80, "ewip": 20}, {"material": "1000"}, {"labor": "180", "OH": "90"})
    add_calc(org, "C2-P1", "MO-C2", 1, "2026-11", s)
    post_calc(org, "C2-P1", "u-poster", "2026-12-02", "p1")
    return org


org = scenario_c2("on_period_costing")
check("C2 P1 receipt 80 u @ 13.00", (org.mos["MO-C2"]["received_qty"], sar(org.mos["MO-C2"]["received_cents"])), (F(80), "1,040.00"))
check("C2 P1 ending WIP stays valued", sar(org.balance(WIP)), "230.00")
refused("C2 completion after P1", lambda: complete_mo(org, "MO-C2", "u-completer", "2026-12-02", "x"), "MFG_COMPLETE_WIP_REMAINS")
red("C2 legacy completion at P1 (1,000 / 80 = 12.50 per unit, WIP lost)", "12.50", f"{D(org.mos['MO-C2']['received_cents']) / 100 / 80:.2f}")


def c2_p2(org):
    s = spec(1, {"bwip": 20, "completed": 20}, {}, {"labor": "20", "OH": "10"},
             bwip={"material": ewip_comps(org, "C2-P1", "material"), "conversion": ewip_comps(org, "C2-P1", "conversion")})
    add_calc(org, "C2-P2", "MO-C2", 1, "2026-12", s, sources=["C2-P1"])
    post_calc(org, "C2-P2", "u-poster", "2027-01-04", "p2")
    return complete_mo(org, "MO-C2", "u-poster", "2027-01-04", "done")


c2_p2(org)
check("C2 P2 receipt 20 u = 260.00; total 1,300.00; done", (sar(org.mos["MO-C2"]["receipts"][-1][2]), sar(org.mos["MO-C2"]["total_cost"]),
                                                         org.mos["MO-C2"]["status"]), ("260.00", "1,300.00", "done"))
check("C2 two receipt events, two SLE rows", len(org.sle), 2)
org2 = scenario_c2("on_completion")
check("C2 on_completion: P1 posts labor/OH, receives nothing", (len(org2.sle), sar(org2.balance(WIP))), (0, "1,270.00"))
c2_p2(org2)
check("C2 on_completion: one receipt 100 u / 1,300.00 at completion", (len(org2.sle), org2.sle[0]["qty"], str(org2.sle[0]["svd"])),
      (1, F(100), "1300.0000"))
check("C2 both policies end at the same FG value and WIP 0", (org.balance(FG), org.balance(WIP)), (org2.balance(FG), org2.balance(WIP)))

# ================================================================== P — properties
rng = random.Random(215)  # nosec B311 - seeded, reproducible test data; not used for any security purpose
bad = 0
for _ in range(10000):
    before = D(rng.randrange(0, 10 ** 9)) / 10000
    cents = rng.randrange(1, 10 ** 8)
    if int((r2(before + D(cents) / 100) - r2(before)) * 100) != cents:
        bad += 1
check("P1 receipt of a halala value into a 4-dp bin: gl_amount = value exactly (10,000 random bins), so no rounding line", bad, 0)
viol = dbl = 0
for i in range(500):
    g, a, w = rng.randrange(10, 400), rng.randrange(0, 20), rng.randrange(0, 80)
    mat, lab, oh = rng.randrange(1, 9000), rng.randrange(1, 3000), rng.randrange(1, 2000)
    pct = rng.choice([10, 25, 40, 50, 75, 90])
    o = Org()
    grant_default(o)
    new_mo(o, "R", [1, 2], "on_period_costing")
    o.issue_material("R", 1, mat * 100, "2026-11-02")
    sa = spec(1, {"received": g + a + w, "completed": g, "ewip": w, "spoiled": a}, {"material": str(mat)},
              {"labor": str(lab), "OH": str(oh)}, conv_pct=pct)
    add_calc(o, "R1", "R", 1, "2026-11", sa)
    o.calcs["R1"]["res"] = rc.stage_wa(sa)
    if o.calcs["R1"]["res"]["to"] == 0:
        continue
    gt = rng.randrange(1, g + 1)
    ti, _ = draw(o, "R1", gt, "R2")
    l2, o2 = rng.randrange(0, 900), rng.randrange(0, 900)
    sb = spec(2, {"received": gt, "completed": gt}, None, {"labor": str(l2), "OH": str(o2)}, ti=ti)
    add_calc(o, "R2", "R", 2, "2026-11", sb, sources=["R1"])
    post_calc(o, "R1", "u-poster", "2026-12-01", "x1")
    post_calc(o, "R2", "u-poster", "2026-12-01", "x2")
    ins = (mat + lab + oh + l2 + o2) * 100
    if o.balance(FG) + o.balance(WIP) + o.balance(ABN) != ins or o.balance(WIP) != wip_engine(o, "R"):
        viol += 1
    if sum(r["incremental"] for r in o.stage_costs) != ins:
        viol += 1
    if sum(r["accounted"] for r in o.stage_costs) != ins:
        dbl += 1
check("P2 500 random two-stage orders: FG + WIP + abnormal = inputs; GL WIP = engine WIP; incremental Σ = inputs", viol, 0)
check("P2 the cumulative sum double counts in every one of them", dbl > 450, True)

print(f"ALL PASS ({CHECKS} checks)")
