"""Reference model for the M215 design (docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md): posting approved M209 stage calculations,
finished-goods receipt (on_completion / on_period_costing), the single path to `done`, stage_costs as an incremental summary.

Review 2026-12-07 (owner's five notes before any SQL): N1 the WIP reconciliation stage by stage after every single posting; N2 an
idempotency key bound to its organization, operation, order or calculation and user, checked after authority; N3 the contract with the
M214 control-account guard (registry, pending sources, WIP identity, WIP account pin); N4 every path to or out of `done` closed;
N5 late quantities on done orders kept apart from late cost (s4 approved for cost only).

Run: python3 -I docs/db/manufacturing-completion-215/reference_215.py   ->   last line "ALL PASS (<n> checks)"
Every number in the design document is asserted here. Each RED check reproduces a wrong behaviour (legacy or rejected option) and must
show that the wrong result differs from the GREEN one; a RED check that stops differing fails the run.

No database. Stage results come from docs/db/stage-costing-260/reference_calculator.py (the calculator M209 is parity-matched to,
8,030 cases, 0 differences), imported unchanged. Money is integer halalas; stock values are 4-decimal Decimals (212/214 scale).
"""
import copy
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
SOURCES_214 = frozenset({"material_issue", "warehouse_remap", "inventory_cutover"})   # 214 CHECK, exact
SOURCES_215 = frozenset({"mfg_stage_posting", "mfg_fg_receipt"})                       # added by 215 (design §4.14)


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
        # review 2026-12-07 (owner notes 1 and 3): the per-stage WIP subledger and the 214 integration
        self.stage_ledger = []            # (mo, stage, kind, cents, date): 214 material by stage + every 215 WIP line by stage
        self.draw_cents = {}              # (source calc, receiving calc) -> transferred cents (recognised when the receiver posts)
        self.wip_pin = None               # the WIP control account of the first 215 posting (never changes afterwards)
        self.registry_sources = SOURCES_214 | SOURCES_215   # inventory_gl_system_entries_214.source CHECK after 215 widens it
        self.pending = []                 # inventory_gl_pending_214 rows of the current transaction (sle ids)
        self.doc_drift = []               # review 4 fault injection: per-receipt drift of the document units
        self.fg_docs = []                 # mfg_fg_receipts_215: one document per receipt, linked to exactly one SLE row (review 3)
        self.faults = set()               # fault injection for RED cases
        self.org_id = "ORG-A"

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

    def control_accounts(self):
        """214 inventory_gl_is_control_account_214: warehouse inventory accounts and the WIP account (MATERIAL_ISSUE debit)."""
        return {FG, self.map.get("MATERIAL_ISSUE", {}).get(None, (None,))[0]} - {None}

    def post(self, key, date, lines, source=None):
        """source = the inventory_gl_system_entries_214 row the internal poster writes in the same transaction (None = manual)."""
        lines = [(a, c) for a, c in lines if c != 0]
        assert sum(c for _, c in lines) == 0, f"unbalanced {key}"
        if not lines:
            return None
        self.assert_open(date)
        if source is not None and source not in self.registry_sources:
            raise Refusal(f"CHECK_VIOLATION inventory_gl_system_entries_214.source = {source}")
        if source is None and any(a in self.control_accounts() for a, _ in lines):
            raise Refusal("INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY")   # the 214 deferred guard at COMMIT
        e = {"id": f"JE{len(self.gl) + 1}", "key": key, "date": date, "lines": lines, "source": source}
        self.gl.append(e)
        return e["id"]

    def manual_entry(self, key, date, lines):
        return self.post(key, date, lines, source=None)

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
        self.sle.append({"org": self.org_id, "product": product, "wh": wh, "qty": qty, "svd": (D(value_cents) / 100).quantize(D("0.0001")),
                         "gl_amount": gl_amount, "date": date, "voucher": voucher})
        self.pending.append(len(self.sle) - 1)      # 214 trigger: a pending 'sle' row the transaction must post before COMMIT
        return gl_amount

    def issue_material(self, mo, stage, cents, date, credit=RM):
        """M214: Dr WIP / Cr inventory at the issue, in the issue's own transaction (already decided, K3)."""
        self.post(f"mfg-issue-214:{mo}:{stage}:{date}:{cents}", date, [(WIP, cents), (credit, -cents)], source="material_issue")
        self.mos[mo]["material_gl"] += cents
        self.stage_ledger.append((mo, stage, "material", cents, date))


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


# ------------------------------------------------------------------ idempotency (owner note 2, design §4.13)
def idem_replay(org, key, op, target, actor, fp):
    """Runs AFTER the caller's own authority was checked, never before. The record binds the key to (org, operation, target,
    actor) and to the keys the first call needed; a replay re-checks those keys now. Returns the stored result or None."""
    rec = org.idem.get(key)
    if rec is None:
        return None
    if (rec["op"], rec["target"], rec["actor"]) != (op, target, actor):
        raise Refusal("MFG_IDEMPOTENCY_KEY_REUSED")
    for perm, explicit in rec["required"]:
        if not org.has(actor, perm, explicit_only=explicit):
            raise Refusal("MFG_COSTING_POST_DENIED" if perm == "manufacturing.costing.post" else "MFG_ORDER_COMPLETE_DENIED")
    if rec["fp"] != fp:
        raise Refusal("MFG_POSTING_IDEMPOTENCY_CONFLICT")
    return rec["result"]


def idem_record(org, key, op, target, actor, fp, required, result):
    org.idem[key] = {"op": op, "target": target, "actor": actor, "fp": fp, "required": tuple(required), "result": result}


def legacy_replay(org, key, fp):
    """RED: the first draft — the key alone, looked up before any authority check."""
    if key in org.idem:
        rec = org.idem[key]
        if fp is not None and rec["fp"] != fp:
            raise Refusal("MFG_POSTING_IDEMPOTENCY_CONFLICT")
        return rec["result"]
    return None


# ------------------------------------------------------------------ posting (design §4.1, §4.2)
def linked_effects(org, cid):
    return [e for e in org.late_effects if e["calc"] == cid and e["status"] == "open"]


def _actor_gates(org, c, actor):
    if not org.has(actor, "manufacturing.costing.post", explicit_only=True):
        raise Refusal("MFG_COSTING_POST_DENIED")
    if actor == c["saved_by"]:
        raise Refusal("MFG_COSTING_POST_SELF_DENIED")


def _done_order_gate(org, c):
    """Owner note 5: on a done order only a variance-only calculation (no units) whose every open effect is a COST effect is
    posted; any quantity (a late record, move or count, or units in the calculation) is refused and stays open, separately."""
    if org.mos[c["mo"]]["status"] != "done":
        return None
    effects = linked_effects(org, c["id"])
    if any(e["kind"] == "quantity" for e in effects) or c["res"] is not None or c.get("late_units"):
        return "MFG_LATE_QUANTITY_ON_DONE_ORDER"
    return None if effects else "MFG_ORDER_ALREADY_DONE"


def _post_gates(org, c):
    """Design §4.1 after the actor gates, in order, before any write. Each condition is (refused?, code)."""
    gates = [
        (lambda: not org.cutover, "MFG_POSTING_REQUIRES_INVENTORY_CUTOVER"),
        (lambda: c["state"] == "posted", "STAGE_COST_ALREADY_POSTED"),
        (lambda: c["state"] != "approved", "STAGE_COST_NOT_APPROVED"),
        (lambda: c["inputs_changed"], "STAGE_COST_SOURCE_INPUTS_CHANGED"),
        (lambda: any(org.calcs[s]["state"] != "posted" for s in c["sources"]), "MFG_POSTING_SOURCE_NOT_POSTED"),
        (lambda: "quantity_as_variance" not in org.faults and _done_order_gate(org, c) is not None, _done_order_gate(org, c)),
        (lambda: c["variance"] and not (c["variance_classified"] and c["variance_approved"]),
         "STAGE_COST_PERIOD_VARIANCE_NOT_APPROVED"),
        (lambda: org.wip_pin is not None and "no_wip_pin" not in org.faults and org.map["MATERIAL_ISSUE"][None][0] != org.wip_pin,
         "MFG_WIP_ACCOUNT_CHANGED"),
        (lambda: bool(org.pending), "MFG_POSTING_FOREIGN_PENDING"),
        (lambda: "allow_zero_value_output" not in org.faults and bool(c["res"]) and c["res"]["layer"]["units"] > 0
         and c["res"]["to"] == 0, "MFG_OUTPUT_ZERO_VALUE_UNSUPPORTED"),
    ]
    for refused_if, code in gates:
        if refused_if():
            raise Refusal(code)
    res = c["res"]
    blockers = mapping_readiness(org.map, needs_abnormal=bool(res and res["abnormal"] > 0), needs_variance=bool(c["variance"]))
    if blockers:
        raise Refusal(blockers[0])


def _non_inventory_lines(org, c):
    """§4.2: labor and overhead absorption, the approved period variance, the abnormal loss; with the stage of every WIP line
    (§4.10a). Material was posted at the issue (214); the transfer to the next stage writes no journal line (K4) but two stage rows."""
    lines, rows, st = [], [], c["stage"]
    tag = st + 1 if "labor_to_next_stage" in org.faults else st     # RED: a WIP line carrying the wrong stage
    for comp, cents in added(c["spec"], "conversion").items():
        dr, cr = org.map["LABOR_APPLIED" if comp == "labor" else "OH_APPLIED"][None]
        lines += [(dr, cents), (cr, -cents)]
        rows.append((tag if comp == "labor" else st, "labor" if comp == "labor" else "overhead", cents))
    if c["variance"]:
        dr, cr = org.map["MFG_PERIOD_VARIANCE"][None]
        v = sum(c["variance"].values())
        lines += [(dr, v), (cr, -v)]
        rows.append((st, "period_variance", -v))
    if c["res"] and c["res"]["abnormal"]:
        dr, cr = org.map["ABNORMAL_SCRAP"][None]
        lines += [(dr, c["res"]["abnormal"]), (cr, -c["res"]["abnormal"])]
        rows.append((st, "abnormal", -c["res"]["abnormal"]))
    for (src, recv), cents in org.draw_cents.items():
        if recv == c["id"]:
            rows += [(org.calcs[src]["stage"], "transfer_out", -cents), (st, "transfer_in", cents)]
    return lines, rows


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


def atomic(org, write):
    """One transaction: on any refusal after the first write, nothing stays (the model of ROLLBACK)."""
    snap = copy.deepcopy(org.__dict__)
    try:
        return write()
    except Refusal:
        org.__dict__.clear()
        org.__dict__.update(snap)
        raise


COMMIT_CHECKS = 0


def commit_checks(org, mo_id):
    """Last statements of every 215 transaction (§4.10a, §4.14): the stage subledger of the order equals the engine stage by stage,
    the WIP control equals the subledger of every order, and no 214 pending source is left (INVENTORY_GL_POSTING_MISSING at COMMIT)."""
    global COMMIT_CHECKS
    COMMIT_CHECKS += 1
    if "no_stage_recon" not in org.faults:
        sub, eng = stage_subledger(org, mo_id), stage_engine(org, mo_id)
        for s in sorted(set(sub) | set(eng)):
            if sub.get(s, 0) != eng.get(s, 0):
                raise Refusal(f"MFG_WIP_STAGE_RECON_MISMATCH: stage {s} subledger {sub.get(s, 0)} engine {eng.get(s, 0)}")
        if org.balance(org.map["MATERIAL_ISSUE"][None][0]) != sum(c for *_, c, _ in org.stage_ledger):
            raise Refusal("MFG_WIP_RECON_UNEXPLAINED")
    if org.pending:
        raise Refusal("INVENTORY_GL_POSTING_MISSING")


def post_calc(org, cid, actor, today, key, payload=None, idempotency=True):
    """Design §4.2: one transaction. Returns {'entries': [...], 'receipt': ...}. payload overrides the fingerprint (to test conflicts).
    idempotency: True = design (§4.13); 'legacy' = the key alone before authority (RED); False = no record (RED)."""
    c = org.calcs[cid]
    fp = payload or fingerprint(c)
    if idempotency == "legacy":
        hit = legacy_replay(org, key, fp)
        if hit is not None:
            return hit
    _actor_gates(org, c, actor)
    if idempotency is True:
        hit = idem_replay(org, key, "post", cid, actor, fp)
        if hit is not None:
            return hit
    _post_gates(org, c)
    mo, res = org.mos[c["mo"]], c["res"]
    date_ni = org.non_inventory_date(c["month"])
    last = c["stage"] == mo["stages"][-1]
    # review 2 (P1-2): output exists by its UNITS, never by its value ("output_by_value" is the first draft, RED)
    has_output = bool(res and last and (res["to"] > 0 if "output_by_value" in org.faults else res["layer"]["units"] > 0))
    receipt_now = has_output and mo["policy"] == "on_period_costing"
    if receipt_now:
        org.assert_open(today)          # the receipt is dated by its SLE (K2), checked before any write

    def write():
        lines, rows = _non_inventory_lines(org, c)
        je = org.post(f"mfg-post-215:{cid}", date_ni, lines, source="mfg_stage_posting")
        org.stage_ledger.extend((c["mo"], st, kind, cents, date_ni) for st, kind, cents in rows)
        entries = [je] if je else []
        receipt = None
        if receipt_now:
            receipt = fg_receipt(org, c["mo"], c["stage"], res["layer"]["units"], res["to"], today, f"mfg-fg-215:{cid}",
                                 sources=[cid])
            entries.append(receipt["entry"])
        elif has_output:
            mo["awaiting"].append((cid, res["layer"]["units"], res["to"]))
        org.stage_costs.append(_stage_costs_row(c))
        for e in linked_effects(org, cid):
            e["status"], e["settlement_ref"] = "settled", je
        c["state"] = "posted"
        if org.wip_pin is None:
            org.wip_pin = org.map["MATERIAL_ISSUE"][None][0]
        commit_checks(org, c["mo"])
        out = {"entries": entries, "receipt": receipt}
        if idempotency is True:
            idem_record(org, key, "post", cid, actor, fp, [("manufacturing.costing.post", True)], out)
        elif idempotency == "legacy":
            org.idem[key] = {"fp": fp, "result": out}
        return out
    return atomic(org, write)


RECEIPT_FAULTS = {"sle_short": F(-1), "sle_over": F(1)}     # review 3 fault injection: the SLE quantity differs from the document


def _write_receipt_sle(org, mo, doc, cents, today):
    """the 214 incoming writer for one receipt document; the faults model a writer that went wrong (RED/GREEN of review 3)."""
    if "sle_missing" in org.faults:
        return None, cents                     # the document and its journal exist, no stock row
    if "sle_reuse" in org.faults and org.fg_docs:
        return org.fg_docs[-1]["sle"], cents   # links the stock row of an earlier receipt
    qty = doc["units"] + sum(d for f, d in RECEIPT_FAULTS.items() if f in org.faults)
    wh = "W-OTHER" if "sle_wrong_wh" in org.faults else doc["wh"]
    product = "OTHER-ITEM" if "sle_wrong_product" in org.faults else doc["product"]
    ref = "RCPT-OTHER" if "sle_wrong_ref" in org.faults else doc["id"]
    if "sle_dup_ref" in org.faults and org.fg_docs:
        ref = org.fg_docs[-1]["id"]            # the reference of an earlier receipt document
    gl_amount = org.receive(product, wh, qty, cents, today, ref)
    if "sle_wrong_org" in org.faults:
        org.sle[-1]["org"] = "ORG-X"
    main = len(org.sle) - 1
    if "sle_extra_zero" in org.faults:          # review 4: a second row for the same document, 1 unit at 0.00, same reference
        org.receive(product, wh, F(1), 0, today, ref)
    return main, gl_amount


def _consume_pending(org, doc):
    """review 4: the poster consumes ONLY the pending row of the document's own SLE row; any other pending row stays and is refused at
    COMMIT (INVENTORY_GL_POSTING_MISSING). "pending_clear_all" is the review-3 model (pending.clear()), RED."""
    if "pending_clear_all" in org.faults:
        org.pending.clear()
    elif doc["sle"] in org.pending:
        org.pending.remove(doc["sle"])


def _single_sle_row(org, doc):
    """review 4: exactly one SLE row carries the document as its reference (a second row, even 1 unit at 0.00, is refused)."""
    if "no_single_sle" in org.faults:
        return
    rows = [r for r in org.sle if r["voucher"] == doc["id"]]
    if len(rows) != 1:
        raise Refusal(f"MFG_FG_RECEIPT_SLE_NOT_UNIQUE: {len(rows)} rows")


def receipt_triple_check(org, doc):
    """review 3 (§4.3.1): approved production units = receipt document units = units of the ONE SLE row linked to it; the row belongs to
    the same organization, item, warehouse and carries the document as its reference; no SLE row serves two documents. Runs in the
    receipt's own transaction, before COMMIT, independently of the money (a 99-unit row with the full value passes every money check)."""
    if "no_triple_check" in org.faults:
        return
    if doc["units"] != doc["approved_units"]:
        raise Refusal(f"MFG_FG_RECEIPT_QTY_MISMATCH: approved {doc['approved_units']} document {doc['units']}")
    if doc["sle"] is None:
        raise Refusal("MFG_FG_RECEIPT_SLE_MISSING")
    if any(d is not doc and d["sle"] == doc["sle"] for d in org.fg_docs):
        raise Refusal("MFG_FG_RECEIPT_SLE_REUSED")
    row = org.sle[doc["sle"]]
    want = {"org": org.org_id, "product": doc["product"], "wh": doc["wh"], "voucher": doc["id"]}
    bad = [k for k, v in want.items() if row[k] != v]
    if bad:
        raise Refusal(f"MFG_FG_RECEIPT_SLE_MISMATCH: {','.join(bad)}")
    _single_sle_row(org, doc)
    if row["qty"] != doc["units"]:
        raise Refusal(f"MFG_FG_RECEIPT_QTY_MISMATCH: document {doc['units']} stock {row['qty']}")


def approved_units_of(org, source_calc_ids):
    """review 4: the approved production is read from the SOURCE calculations themselves (source_calc_ids), never from the document."""
    return sum(org.calcs[cid]["res"]["layer"]["units"] for cid in source_calc_ids)


def fg_receipt(org, mo_id, stage, units, cents, today, key, poster="215", sources=()):
    """§4.3, §4.14: the 214 incoming writer (its trigger fills gl_amount and queues a pending 'sle' row), then the 215 poster consumes
    that row: Dr the warehouse account by gl_amount, Cr WIP by the cents, registered as 'mfg_fg_receipt'. poster='214_p2' is the RED:
    214's material-issue poster builds its lines from pending SLE and cost_material deltas only, so the WIP credit is missing and its
    rounding line takes the whole receipt. Review 3: one document per receipt, its SLE row checked three ways (receipt_triple_check)."""
    mo = org.mos[mo_id]
    if org.doc_drift:                           # review 4 fault: the document writer drifts from the calculation (79 then 21)
        units = units + org.doc_drift.pop(0)
    doc = {"id": f"RCPT-{len(org.fg_docs) + 1}", "org": org.org_id, "mo": mo_id, "product": mo["product"], "wh": mo["wh"],
           "units": units, "source_calc_ids": list(sources), "cents": cents, "key": key}
    # review 4: approved units come from the source calculations; "approved_from_doc" is the review-3 model (RED)
    doc["approved_units"] = units if "approved_from_doc" in org.faults else approved_units_of(org, sources)
    doc["sle"], gl_amount = _write_receipt_sle(org, mo, doc, cents, today)
    org.fg_docs.append(doc)
    receipt_triple_check(org, doc)
    if poster == "214_p2":
        je = org.post(key, today, [(FG, gl_amount), ("ROUNDING", -gl_amount)], source="material_issue")
    else:
        if gl_amount != cents:
            raise Refusal("MFG_POSTING_ROUNDING_UNEXPECTED")
        _, cr = org.map["FG_RECEIPT"][None]
        je = org.post(key, today, [(FG, gl_amount), (cr, -cents)], source="mfg_fg_receipt")
    _consume_pending(org, doc)
    org.stage_ledger.append((mo_id, stage, "fg_receipt", -cents, today))
    mo["received_qty"] += units
    mo["received_cents"] += cents
    mo["receipts"].append((key, units, cents))
    return {"entry": je, "units": units, "cents": cents, "gl_amount": gl_amount, "doc": doc["id"]}


def latest_posted(org, mo_id):
    """per stage, the latest posted calculation"""
    out = {}
    for c in org.calcs.values():
        if c["mo"] == mo_id and c["state"] == "posted" and c["res"]:
            if c["stage"] not in out or c["month"] > out[c["stage"]]["month"]:
                out[c["stage"]] = c
    return out


def held_layers(org, mo_id):
    """completed units of a non-last stage not yet taken by a POSTED receiving calculation (they stay in WIP)."""
    mo = org.mos[mo_id]
    held = 0
    for c in org.calcs.values():
        if c["mo"] == mo_id and c["res"] and c["stage"] != mo["stages"][-1] and c["state"] == "posted":
            taken = sum(r["draws"].get(c["id"], 0) for r in org.calcs.values() if r["state"] == "posted")
            held += c["res"]["layer"]["units"] - taken
    return held


# ------------------------------------------------------------------ the per-stage WIP reconciliation (owner note 1, design §4.10a)
def stage_subledger(org, mo_id):
    """Σ by stage of the rows written with the WIP lines: 214 material (cost_material of the stage's logs) and every 215 line."""
    out = {s: 0 for s in org.mos[mo_id]["stages"]}
    for m, s, _, cents, _ in org.stage_ledger:
        if m == mo_id:
            out[s] = out.get(s, 0) + cents
    return out


def _stage_unposted_material(org, mo_id, s, posted):
    issued = sum(cents for m, st, k, cents, _ in org.stage_ledger if m == mo_id and st == s and k == "material")
    return issued - sum(sum(added(c["spec"], "material").values()) for c in posted)


def _stage_held(org, posted):
    """completed output of the stage's posted calculations not yet taken by a POSTED receiving calculation"""
    held = 0
    for c in posted:
        taken = sum(v for (src, recv), v in org.draw_cents.items() if src == c["id"] and org.calcs.get(recv, {}).get("state") == "posted")
        held += c["res"]["to"] - taken
    return held


def stage_engine(org, mo_id):
    """What the engine (209 calculations + 214 material) says each stage holds: material not yet in a posted calculation, the ending
    WIP of the stage's latest posted calculation, its completed output not yet taken by a posted receiving calculation, and (last stage,
    on_completion) the output awaiting receipt."""
    mo = org.mos[mo_id]
    out = {}
    for s in mo["stages"]:
        posted = [c for c in org.calcs.values() if c["mo"] == mo_id and c["stage"] == s and c["state"] == "posted" and c["res"]]
        lp = max(posted, key=lambda c: c["month"], default=None)
        held = _stage_held(org, posted) if s != mo["stages"][-1] else 0
        awaiting = sum(cc for cid, _, cc in mo["awaiting"] if org.calcs[cid]["stage"] == s)
        out[s] = _stage_unposted_material(org, mo_id, s, posted) + (lp["res"]["ewip"] if lp else 0) + held + awaiting
    return out


def wip_engine_at_draw(org, mo_id):
    """RED (the first draft's formula): the transfer is taken out of the source stage when it is drawn (at the receiving calculation's
    approval), not when the receiving calculation is posted."""
    lp = latest_posted(org, mo_id)
    held = sum(c["res"]["to"] - c.get("drawn_cents", 0) for c in org.calcs.values()
               if c["mo"] == mo_id and c["res"] and c["state"] == "posted" and c["stage"] != org.mos[mo_id]["stages"][-1])
    posted_material = sum(sum(added(c["spec"], "material").values()) for c in org.calcs.values()
                          if c["mo"] == mo_id and c["state"] == "posted" and c["res"])
    awaiting = sum(c for _, _, c in org.mos[mo_id]["awaiting"])
    return sum(c["res"]["ewip"] for c in lp.values()) + held + awaiting + org.mos[mo_id]["material_gl"] - posted_material


def recon_214_wip(org):
    """RED: 214's zero-tolerance WIP identity (inventory_gl_recon_p2_214): GL WIP = Σ round(cost_material). True only while nothing
    but material reaches WIP; 215 replaces this section by the stage subledger (§4.14 item 6)."""
    return org.balance(WIP) - sum(cents for _, _, kind, cents, _ in org.stage_ledger if kind == "material")


def complete_mo(org, mo_id, actor, today, key, idempotency=True):
    """Design §4.7: the single path to `done`. idempotency='legacy' is the first draft (RED)."""
    mo = org.mos[mo_id]
    if idempotency == "legacy":
        hit = legacy_replay(org, key, None)
        if hit is not None:
            return hit
    if not org.has(actor, "manufacturing.orders.complete", explicit_only=False):
        raise Refusal("MFG_ORDER_COMPLETE_DENIED")
    if idempotency is True:
        hit = idem_replay(org, key, "complete", mo_id, actor, "complete")
        if hit is not None:
            return hit
    needs_post = mo["policy"] == "on_completion" and bool(mo["awaiting"])
    gates = [
        (lambda: mo["status"] == "done", "MFG_ORDER_ALREADY_DONE"),
        (lambda: needs_post and not org.has(actor, "manufacturing.costing.post", explicit_only=True), "MFG_COSTING_POST_DENIED"),
        (lambda: any(c["mo"] == mo_id and c["state"] != "posted" for c in org.calcs.values()), "MFG_COMPLETE_UNPOSTED_CALCULATION"),
        (lambda: any(_ewip_units_remain(org, c) for c in latest_posted(org, mo_id).values()), "MFG_COMPLETE_WIP_REMAINS"),
        (lambda: held_layers(org, mo_id) > 0, "MFG_COMPLETE_TRANSFER_PENDING"),
        (lambda: bool(org.pending), "MFG_POSTING_FOREIGN_PENDING"),
    ]
    for refused_if, code in gates:
        if refused_if():
            raise Refusal(code)

    def write():
        receipt = None
        if mo["awaiting"]:
            units = sum(u for _, u, _ in mo["awaiting"])
            cents = sum(c for _, _, c in mo["awaiting"])
            org.assert_open(today)
            last = mo["stages"][-1]
            sources = [cid for cid, _, _ in mo["awaiting"]]
            mo["awaiting"] = []
            receipt = fg_receipt(org, mo_id, last, units, cents, today, f"mfg-fg-215:complete:{mo_id}", sources=sources)
        if mo["received_qty"] == 0:
            raise Refusal("MFG_COMPLETE_NOTHING_RECEIVED")
        _completion_identities(org, mo_id)
        mo["status"] = "done"     # last write of the transaction (contract §22.3 item 12)
        mo["completed_quantity"] = mo["received_qty"]
        mo["total_cost"] = mo["received_cents"]
        commit_checks(org, mo_id)
        out = {"receipt": receipt, "status": "done", "mo": mo_id}
        required = [("manufacturing.orders.complete", False)] + ([("manufacturing.costing.post", True)] if needs_post else [])
        if idempotency is True:
            idem_record(org, key, "complete", mo_id, actor, "complete", required, out)
        elif idempotency == "legacy":
            org.idem[key] = {"fp": None, "result": out}
        return out
    return atomic(org, write)


def _ewip_units_remain(org, c):
    """review 2 (P1-1): ending WIP is judged by its UNITS; 'legacy_wip_gate' is the first draft (value > 0), RED."""
    if "legacy_wip_gate" in org.faults:
        return c["res"]["ewip"] > 0
    return c["res"]["units"]["ewip"] > 0


def _stage_values_zero(org, mo_id):
    """review 2, value: every stage holds 0.00 in the engine's view."""
    for s, cents in stage_engine(org, mo_id).items():
        if cents != 0:
            raise Refusal(f"MFG_COMPLETE_WIP_VALUE_REMAINS: stage {s} {sar(cents)}")


def _fg_units_identity(org, mo_id):
    """review 2, units: Σ completed units of the last stage's posted calculations = Σ units received (independent of money)."""
    mo = org.mos[mo_id]
    made = sum(c["res"]["layer"]["units"] for c in org.calcs.values()
               if c["mo"] == mo_id and c["stage"] == mo["stages"][-1] and c["state"] == "posted" and c["res"])
    if made != mo["received_qty"]:
        raise Refusal(f"MFG_COMPLETE_FG_UNITS_MISMATCH: completed {made} received {mo['received_qty']}")


def _fg_docs_stock_identity(org, mo_id):
    """review 3 (§4.3.1, aggregate): Σ receipt document units = received_qty = Σ qty of the SLE rows linked to them."""
    received = org.mos[mo_id]["received_qty"]
    docs = [d for d in org.fg_docs if d["mo"] == mo_id]
    units = sum(d["units"] for d in docs)
    stock = sum(org.sle[d["sle"]]["qty"] for d in docs if d["sle"] is not None)
    if units != received or stock != received:
        raise Refusal(f"MFG_COMPLETE_FG_UNITS_MISMATCH: documents {units} stock {stock} received {received}")


def _completion_identities(org, mo_id):
    """review 2 and 3: after the receipt, before `done`. Value and quantity are checked apart, stage by stage:
    value  - every stage holds 0.00 in the engine's view (material issued after the last calculation, ending WIP value, output not
             taken, output awaiting receipt);
    units  - Σ completed units of the last stage's posted calculations = Σ units of the FG receipts (independent of money);
    stock  - those receipt documents = the SLE rows linked to them (review 3)."""
    if "legacy_wip_gate" not in org.faults:
        _stage_values_zero(org, mo_id)
    if "no_fg_unit_identity" not in org.faults:
        _fg_units_identity(org, mo_id)
    if "no_triple_check" not in org.faults:
        _fg_docs_stock_identity(org, mo_id)


def late_effects_readiness(org):
    """§4.9 / §8: open effects on done orders, cost and quantity reported apart (owner note 5)."""
    out = []
    if any(e["status"] == "open" and e["kind"] == "cost" for e in org.late_effects):
        out.append("MFG_CLOSED_ORDER_EFFECTS_OPEN")
    if any(e["status"] == "open" and e["kind"] == "quantity" for e in org.late_effects):
        out.append("MFG_LATE_QUANTITY_ON_DONE_ORDER_OPEN")
    return out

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
        org.draw_cents[(source_cid, receiving_cid)] = org.draw_cents.get((source_cid, receiving_cid), 0) + lines[0]["total"]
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
refused("W5 a duplicate posting is also caught by the per-stage WIP check (second layer)",
        lambda: post_calc(org_r, "W-S2-NOV", "u-poster", "2026-12-09", "k-w2-retry", idempotency=False), "MFG_WIP_STAGE_RECON_MISMATCH")
org_r.faults.add("no_stage_recon")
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
org.late_effects.append({"mo": "MO-C1", "calc": "C1-S2-DEC", "kind": "cost", "status": "open", "settlement_ref": None})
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

# ================================================================== N1 — owner note 1: WIP reconciled stage by stage after every single posting
def stage_pair(org, mo_id):
    sub, eng = stage_subledger(org, mo_id), stage_engine(org, mo_id)
    return {s: (sar(sub[s]), sar(eng[s])) for s in sorted(sub)}


org = scenario_w()
check("N1 before any posting: stage 1 / stage 2 (subledger, engine) = material only", stage_pair(org, "MO-W"),
      {1: ("6,200.00", "6,200.00"), 2: ("3,800.00", "3,800.00")})
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "n1a")
check("N1 after roll only: stage 1 holds WIP 1,400.00 + transferred-not-yet-received 7,500.00", stage_pair(org, "MO-W"),
      {1: ("8,900.00", "8,900.00"), 2: ("3,800.00", "3,800.00")})
check("N1 after roll only: GL WIP = Σ stages", sar(org.balance(WIP)), "12,700.00")
red("N1 after roll only: transfer taken out at the draw (first draft) vs GL WIP", sar(wip_engine_at_draw(org, "MO-W")), sar(org.balance(WIP)))
post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "n1b")
check("N1 after forming: stage 1 = ending WIP, stage 2 = 0 (FG received)", stage_pair(org, "MO-W"),
      {1: ("1,400.00", "1,400.00"), 2: ("0.00", "0.00")})
org.issue_material("MO-W", 2, 76000, "2026-12-05")
s1d = spec(1, {"bwip": 100, "completed": 100}, {}, {"labor": "80", "OH": "20"}, conv_pct=80,
           bwip={"material": ewip_comps(org, "W-S1-NOV", "material"), "conversion": ewip_comps(org, "W-S1-NOV", "conversion")})
add_calc(org, "W-S1-DEC", "MO-W", 1, "2026-12", s1d, sources=["W-S1-NOV"])
ti_d, _ = draw(org, "W-S1-DEC", 100, "W-S2-DEC")
add_calc(org, "W-S2-DEC", "MO-W", 2, "2026-12", spec(2, {"received": 100, "completed": 100}, {"material": "760"},
                                                      {"labor": "60", "OH": "40"}, ti=ti_d, mat_pct=0), sources=["W-S1-DEC", "W-S2-NOV"])
post_calc(org, "W-S1-DEC", "u-poster", "2027-01-06", "n1c")
check("N1 after roll December only", stage_pair(org, "MO-W"), {1: ("1,500.00", "1,500.00"), 2: ("760.00", "760.00")})
post_calc(org, "W-S2-DEC", "u-poster", "2027-01-06", "n1d")
check("N1 after forming December: both stages 0", stage_pair(org, "MO-W"), {1: ("0.00", "0.00"), 2: ("0.00", "0.00")})
org = scenario_c2("on_period_costing")
check("N1 single-stage order after P1: stage = ending WIP 230.00", stage_pair(org, "MO-C2"), {1: ("230.00", "230.00")})
org = scenario_w()
org.faults.add("labor_to_next_stage")
refused("N1 a WIP line on the wrong stage: the posting is refused", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "f"),
        "MFG_WIP_STAGE_RECON_MISMATCH")
check("N1 refused posting left no trace (entries, state, stage rows)", (len(org.gl), org.calcs["W-S1-NOV"]["state"], len(org.stage_ledger)),
      (2, "approved", 2))
org.faults.add("no_stage_recon")
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "f")
diff = {s: stage_subledger(org, "MO-W")[s] - stage_engine(org, "MO-W")[s] for s in (1, 2)}
red("N1 total-only reconciliation hides the wrong stage (total difference vs stage differences)",
    sar(org.balance(WIP) - sum(stage_engine(org, "MO-W").values())), f"{sar(diff[1])} / {sar(diff[2])}")
check("N1 the hidden stage differences", (sar(diff[1]), sar(diff[2])), ("-1,700.00", "1,700.00"))

# ================================================================== N2 — owner note 2: a key is bound to its order, operation and user
org = scenario_w()
grant_default(org)
org.grants["u-poster2"] = {"manufacturing.costing.post"}
p = post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "k1")
check("N2 the key record binds operation, target and actor", (org.idem["k1"]["op"], org.idem["k1"]["target"], org.idem["k1"]["actor"]),
      ("post", "W-S1-NOV", "u-poster"))
check("N2 same key, same caller: replay", post_calc(org, "W-S1-NOV", "u-poster", "2026-12-09", "k1") == p, True)
refused("N2 replay by a member without the key", lambda: post_calc(org, "W-S1-NOV", "u-nobody", "2026-12-09", "k1"), "MFG_COSTING_POST_DENIED")
refused("N2 replay by another authorized poster", lambda: post_calc(org, "W-S1-NOV", "u-poster2", "2026-12-09", "k1"),
        "MFG_IDEMPOTENCY_KEY_REUSED")
refused("N2 same key on another calculation", lambda: post_calc(org, "W-S2-NOV", "u-poster", "2026-12-09", "k1"), "MFG_IDEMPOTENCY_KEY_REUSED")
refused("N2 a posting key reused for a completion", lambda: complete_mo(org, "MO-W", "u-poster", "2026-12-09", "k1"),
        "MFG_IDEMPOTENCY_KEY_REUSED")
org.grants["u-poster"] = {"manufacturing.orders.complete"}
refused("N2 replay after the grant is revoked", lambda: post_calc(org, "W-S1-NOV", "u-poster", "2026-12-09", "k1"), "MFG_COSTING_POST_DENIED")
check("N2 refused calls reserved no key, wrote nothing", (sorted(org.idem), len(org.gl), len(org.sle)), (["k1"], 3, 0))
org_b = scenario_w()
org_b.org_id = "ORG-B"
check("N2 the same key text in another organization is its own key", bool(post_calc(org_b, "W-S1-NOV", "u-poster", "2026-12-08", "k1")["entries"]),
      True)
org_l = scenario_w()
post_calc(org_l, "W-S1-NOV", "u-poster", "2026-12-08", "k1", idempotency="legacy")
red("N2 first draft (key looked up before authority): a member without the key gets the result",
    "result returned" if post_calc(org_l, "W-S1-NOV", "u-nobody", "2026-12-09", "k1", idempotency="legacy") else "refused",
    "MFG_COSTING_POST_DENIED")


def two_ready_orders():
    o = Org()
    grant_default(o)
    for m in ("MO-A", "MO-B"):
        new_mo(o, m, [1], "on_period_costing", product=f"FG-{m}")
        o.issue_material(m, 1, 50000, "2026-11-02")
        add_calc(o, f"{m}-P1", m, 1, "2026-11", spec(1, {"received": 10, "completed": 10}, {"material": "500"}, {"labor": "50"}))
        post_calc(o, f"{m}-P1", "u-poster", "2026-12-01", f"post-{m}")
    return o


o = two_ready_orders()
complete_mo(o, "MO-A", "u-completer", "2026-12-02", "kc")
refused("N2 completion key of MO-A reused for MO-B", lambda: complete_mo(o, "MO-B", "u-completer", "2026-12-02", "kc"),
        "MFG_IDEMPOTENCY_KEY_REUSED")
check("N2 MO-B untouched", o.mos["MO-B"]["status"], "in_progress")
o = two_ready_orders()
complete_mo(o, "MO-A", "u-completer", "2026-12-02", "kc", idempotency="legacy")
wrong = complete_mo(o, "MO-B", "u-completer", "2026-12-02", "kc", idempotency="legacy")
red("N2 first draft: MO-B's completion silently returns MO-A's result", (wrong["mo"], o.mos["MO-B"]["status"]),
    ("refused MFG_IDEMPOTENCY_KEY_REUSED", "in_progress"))
org = Org()
grant_default(org)
new_mo(org, "MO-Q", [1], "on_completion", product="FG-Q")
org.issue_material("MO-Q", 1, 50000, "2026-11-02")
add_calc(org, "Q-P1", "MO-Q", 1, "2026-11", spec(1, {"received": 10, "completed": 10}, {"material": "500"}, {"labor": "50"}))
post_calc(org, "Q-P1", "u-poster", "2026-12-01", "q1")
complete_mo(org, "MO-Q", "u-poster", "2026-12-02", "qc")
org.grants["u-poster"] = {"manufacturing.orders.complete"}
refused("N2 completion replay re-checks the explicit costing.post its receipt needed", lambda: complete_mo(org, "MO-Q", "u-poster", "2026-12-03", "qc"),
        "MFG_COSTING_POST_DENIED")

# ================================================================== N3 — owner note 3: the contract with the M214 control-account guard
org = scenario_w()
post_calc(org, "W-S1-NOV", "u-poster", "2026-12-08", "a")
post_calc(org, "W-S2-NOV", "u-poster", "2026-12-08", "b")
check("N3 every entry on a control account is registered, 215 ones with a 215 source", sorted({e["source"] for e in org.gl}),
      ["material_issue", "mfg_fg_receipt", "mfg_stage_posting"])
check("N3 no 214 pending source left at COMMIT", org.pending, [])
check("N3 215 WIP identity: GL WIP = Σ stage subledger", sar(org.balance(WIP) - sum(c for *_, c, _ in org.stage_ledger)), "0.00")
red("N3 214's WIP identity (GL WIP = Σ cost_material) once 215 has posted", sar(recon_214_wip(org)), "0.00")
check("N3 the 214 identity's gap = what 215 added to and took from WIP", sar(recon_214_wip(org)), "-8,600.00")
refused("N3 manual entry on the WIP control (any user, also an org admin)",
        lambda: org.manual_entry("m1", "2026-12-10", [(WIP, 10000), (LAB, -10000)]), "INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY")
refused("N3 manual entry on the FG warehouse account", lambda: org.manual_entry("m2", "2026-12-10", [(FG, -10000), (ABN, 10000)]),
        "INVENTORY_CONTROL_ACCOUNT_MANUAL_ENTRY")
o = scenario_w()
o.registry_sources = SOURCES_214
refused("N3 214 registry CHECK not widened: the posting fails", lambda: post_calc(o, "W-S1-NOV", "u-poster", "2026-12-08", "a"),
        "CHECK_VIOLATION")
check("N3 ... and leaves no trace", (len(o.gl), o.calcs["W-S1-NOV"]["state"]), (2, "approved"))
o = scenario_w()
o.pending.append(0)        # an SLE of another writer in this transaction, not yet posted by its own poster
refused("N3 posting inside a transaction that holds another writer's pending SLE", lambda: post_calc(o, "W-S1-NOV", "u-poster", "2026-12-08", "a"),
        "MFG_POSTING_FOREIGN_PENDING")
o = scenario_w()
post_calc(o, "W-S1-NOV", "u-poster", "2026-12-08", "a")
fg_receipt(o, "MO-W", 2, F(500), 1180000, "2026-12-08", "x", poster="214_p2", sources=["W-S2-NOV"])
red("N3 FG receipt through 214's material-issue poster: rounding line", sar(abs(o.balance("ROUNDING"))), "0.00")
def attempt(fn):
    try:
        fn()
        return "accepted"
    except Refusal as e:
        return str(e)


o, o1 = Org(), Org()
o.map = seed77
red("N3 seed 77: a manual entry on the packing WIP 134500 escapes the 214 guard (single WIP control: refused)",
    attempt(lambda: o.manual_entry("m3", "2026-12-10", [("134500", 10000), (LAB, -10000)])),
    attempt(lambda: o1.manual_entry("m3", "2026-12-10", [(WIP, 10000), (LAB, -10000)])))
o = scenario_w()
post_calc(o, "W-S1-NOV", "u-poster", "2026-12-08", "a")
o.map = {ev: {wc: tuple("1345" if a == WIP else a for a in pair) for wc, pair in rows.items()} for ev, rows in o.map.items()}
refused("N3 WIP control account changed after the first 215 posting", lambda: post_calc(o, "W-S2-NOV", "u-poster", "2026-12-08", "b"),
        "MFG_WIP_ACCOUNT_CHANGED")
o.faults |= {"no_wip_pin", "no_stage_recon"}
post_calc(o, "W-S2-NOV", "u-poster", "2026-12-08", "b")
red("N3 without the pin: GL on the new WIP account vs the order's WIP", sar(o.balance("1345")), sar(sum(c for *_, c, _ in o.stage_ledger)))


# ================================================================== N4 — owner note 4: every path to (and out of) `done` is closed
COMPLETION_COLS = ("completed_quantity", "total_cost", "unit_cost", "completed_date", "scrap_quantity")


def norm_status(s):
    s = s.strip().lower().replace("-", "_")
    return "done" if s in ("done", "completed") else s


class MoTable:
    """manufacturing_orders with the 215 guard (design §4.7.1) or the naive guard of the first draft (BEFORE UPDATE OF status, literal
    'done', ENABLE (skipped in replica), GUC marker)."""

    def __init__(self, design=True):
        self.design, self.rows, self.markers, self.completions = design, {}, set(), set()
        self.guc, self.replica, self.xact, self.disabled = None, False, 100, False
        for i, st in (("MO-1", "in_progress"), ("MO-2", "done"), ("MO-3", "in_progress")):
            self.rows[i] = {"id": i, "status": st, **{k: None for k in COMPLETION_COLS}}
        self.completions.add((1, "MO-2"))       # MO-2 was completed by 215 in an earlier transaction

    def guard(self, op, old, new):
        if self.disabled:
            return
        (self._design_guard if self.design else self._naive_guard)(op, old, new)

    def _naive_guard(self, op, old, new):
        if self.replica or op != "UPDATE" or old["status"] == new["status"]:
            return
        if new["status"] == "done" and self.guc != new["id"]:
            raise Refusal("MFG_DONE_REQUIRES_COMPLETION_215")

    def _design_guard(self, op, old, new):
        """ENABLE ALWAYS (fires in replica too); INSERT, UPDATE, DELETE and TRUNCATE; status compared normalized; the marker is a row
        bound to (transaction, order) that only rpc_complete_manufacturing_order_215 writes; a GUC is never read."""
        if op == "TRUNCATE" or (op == "DELETE" and norm_status(old["status"]) == "done"):
            raise Refusal("MFG_DONE_ORDER_IMMUTABLE")
        if op == "DELETE":
            return
        if op == "UPDATE" and norm_status(old["status"]) == "done":
            if norm_status(new["status"]) != "done" or any(new[k] != old[k] for k in COMPLETION_COLS):
                raise Refusal("MFG_DONE_ORDER_IMMUTABLE")
            return
        changes = norm_status(new["status"]) == "done" or any(new.get(k) != (old or {}).get(k) for k in COMPLETION_COLS)
        if changes and (self.xact, new["id"]) not in self.markers:
            raise Refusal("MFG_DONE_REQUIRES_COMPLETION_215")

    def commit(self, touched):
        """design only: the deferred constraint check — a row done at COMMIT and changed in this transaction needs this transaction's
        completion row (catches a BEFORE trigger that rewrote the status after the guard ran)."""
        if self.design and not self.disabled:
            for i in touched:
                r = self.rows.get(i)
                if r and norm_status(r["status"]) == "done" and (self.xact, i) not in self.completions:
                    raise Refusal("MFG_DONE_REQUIRES_COMPLETION_215")

    def write(self, op, mo_id=None, later_rewrite=None, **new):
        snap = copy.deepcopy(self.rows)
        try:
            if op == "TRUNCATE":
                self.guard(op, None, None)
                self.rows = {}
                return "allowed"
            old = self.rows.get(mo_id)
            if op == "DELETE":
                self.guard(op, old, None)
                del self.rows[mo_id]
                return "allowed"
            row = {**(old or {"id": mo_id, **{k: None for k in COMPLETION_COLS}}), **new}
            self.guard(op, old, row)
            if later_rewrite:
                row["status"] = later_rewrite          # a BEFORE trigger that fires after the guard
            self.rows[mo_id] = row
            self.commit([mo_id])
            return "allowed"
        except Refusal as e:
            self.rows = snap
            return str(e)


def path_results(design):
    def fresh(**kw):
        t = MoTable(design)
        for k, v in kw.items():
            setattr(t, k, v)
        return t
    out = {}
    out["direct UPDATE status='done' (table owner)"] = fresh().write("UPDATE", "MO-1", status="done")
    out["rpc_transition_mo_status(...,'done') (grant revoked in 195, body still there)"] = fresh().write("UPDATE", "MO-1", status="done")
    out["work-order trigger writes 'COMPLETED'"] = fresh().write("UPDATE", "MO-1", status="COMPLETED")
    out["legacy create_mo_with_reservation INSERT status 'completed'"] = fresh().write("INSERT", "MO-9", status="completed")
    out["leaving done: done -> in_progress"] = fresh().write("UPDATE", "MO-2", status="in_progress")
    out["leaving done: done -> cancelled"] = fresh().write("UPDATE", "MO-2", status="cancelled")
    out["completion columns on an open order (total_cost)"] = fresh().write("UPDATE", "MO-1", total_cost=999)
    out["completion columns on a done order"] = fresh().write("UPDATE", "MO-2", total_cost=999)
    out["forged GUC marker (set_config) then UPDATE done"] = fresh(guc="MO-1").write("UPDATE", "MO-1", status="done")
    t = fresh()
    t.markers.add((t.xact, "MO-3"))
    out["the 215 marker of MO-3 used for MO-1 in the same transaction"] = t.write("UPDATE", "MO-1", status="done")
    t = fresh()
    t.markers.add((t.xact - 1, "MO-1"))
    out["a marker left by an earlier transaction"] = t.write("UPDATE", "MO-1", status="done")
    out["session_replication_role = replica"] = fresh(replica=True).write("UPDATE", "MO-1", status="done")
    out["DELETE of a done order"] = fresh().write("DELETE", "MO-2")
    out["TRUNCATE manufacturing_orders"] = fresh().write("TRUNCATE")
    out["a later BEFORE trigger rewrites the status to 'done'"] = fresh().write("UPDATE", "MO-1", later_rewrite="done", status="on_hold")
    return out


design, naive = path_results(True), path_results(False)
for path, got in design.items():
    check(f"N4 {path}", got if got == "allowed" else got.split(":")[0],
          "MFG_DONE_ORDER_IMMUTABLE" if any(w in path for w in ("leaving", "done order", "DELETE", "TRUNCATE")) else "MFG_DONE_REQUIRES_COMPLETION_215")
red("N4 paths the first draft's guard lets through", sum(v == "allowed" for v in naive.values()), sum(v == "allowed" for v in design.values()))
check("N4 the first draft's open paths (of 15)", sum(v == "allowed" for v in naive.values()), 11)
t = MoTable(True)
t.markers.add((t.xact, "MO-1"))
t.completions.add((t.xact, "MO-1"))
check("N4 the 215 completion itself (row marker + completion row of this transaction)",
      t.write("UPDATE", "MO-1", status="done", completed_quantity=600, total_cost=1416000), "allowed")
t.markers.discard((t.xact, "MO-1"))
t.xact += 1
check("N4 ... and the done row is frozen afterwards", t.write("UPDATE", "MO-1", total_cost=1), "MFG_DONE_ORDER_IMMUTABLE")
t = MoTable(True)
t.disabled = True          # ALTER TABLE ... DISABLE TRIGGER by the table owner: not preventable inside the database
t.write("UPDATE", "MO-1", status="done")
check("N4 residual (owner disables the trigger): readiness lists done without a completion row",
      sorted(i for i, r in t.rows.items() if norm_status(r["status"]) == "done" and not any(m == i for _, m in t.completions)), ["MO-1"])

# ================================================================== N5 — owner note 5: late QUANTITIES on done orders kept apart (s4 = cost only)
def scenario_c1_done():
    o = Org()
    grant_default(o)
    new_mo(o, "MO-C1", [1, 2], "on_completion", product="FG-C1")
    o.issue_material("MO-C1", 1, 100000, "2026-11-02")
    o.issue_material("MO-C1", 2, 9000, "2026-11-10", credit=PK)
    a = spec(1, {"received": 100, "completed": 90, "spoiled": 10}, {"material": "1000"}, {"labor": "200", "OH": "100"}, normal_rate=F(8, 90))
    add_calc(o, "C1-S1", "MO-C1", 1, "2026-11", a)
    ti1, _ = draw(o, "C1-S1", 90, "C1-S2")
    add_calc(o, "C1-S2", "MO-C1", 2, "2026-11", spec(2, {"received": 90, "completed": 90}, {"material": "90"}, {"labor": "160", "OH": "96"},
                                                     ti=ti1), sources=["C1-S1"])
    post_calc(o, "C1-S1", "u-poster", "2026-11-30", "a")
    post_calc(o, "C1-S2", "u-poster", "2026-11-30", "b")
    complete_mo(o, "MO-C1", "u-poster", "2026-11-30", "c")
    return o


def late_calc(o, cid, cents, effects, late_units=0):
    add_calc(o, cid, "MO-C1", 2, "2026-12", None, sources=["C1-S2"], variance={"conversion": cents})
    o.calcs[cid].update(variance_classified=True, variance_approved=True, late_units=late_units,
                        spec={"groups": {"conversion": {"added": {"labor": str(D(cents) / 100)}}}})
    for kind, entry in effects:
        o.late_effects.append({"mo": "MO-C1", "calc": cid, "kind": kind, "entry": entry, "status": "open", "settlement_ref": None})


o = scenario_c1_done()
late_calc(o, "Q-DEC", 6500, [("quantity", "stage_move +5 u")], late_units=5)
n = len(o.gl)
refused("N5 a late stage move (+5 u) on a done order", lambda: post_calc(o, "Q-DEC", "u-poster", "2027-01-05", "q"), "MFG_LATE_QUANTITY_ON_DONE_ORDER")
check("N5 nothing written; the quantity effect stays open", (len(o.gl), o.late_effects[0]["status"], o.calcs["Q-DEC"]["state"]), (n, "open", "approved"))
check("N5 readiness reports it apart from cost effects", late_effects_readiness(o), ["MFG_LATE_QUANTITY_ON_DONE_ORDER_OPEN"])
o.faults.add("quantity_as_variance")
post_calc(o, "Q-DEC", "u-poster", "2027-01-05", "q")
red("N5 a quantity settled as a cost variance: units that vanish from the order (produced 95, FG 90)",
    95 - int(o.mos["MO-C1"]["received_qty"]), 0)
o = scenario_c1_done()
late_calc(o, "X-DEC", 12000, [("cost", "labor 2 h"), ("quantity", "count +3 u")])
refused("N5 late labor and a late quantity in the same stage and period", lambda: post_calc(o, "X-DEC", "u-poster", "2027-01-05", "x"),
        "MFG_LATE_QUANTITY_ON_DONE_ORDER")
check("N5 ... both stay open (one calculation per stage and period)", [e["status"] for e in o.late_effects], ["open", "open"])
check("N5 ... readiness lists both kinds", late_effects_readiness(o), ["MFG_CLOSED_ORDER_EFFECTS_OPEN", "MFG_LATE_QUANTITY_ON_DONE_ORDER_OPEN"])
o = scenario_c1_done()
add_calc(o, "U-DEC", "MO-C1", 2, "2026-12", spec(2, {"received": 5, "completed": 5}, {"material": "65"}, {}), sources=["C1-S2"])
refused("N5 a calculation with units on a done order, no effect row", lambda: post_calc(o, "U-DEC", "u-poster", "2027-01-05", "u"),
        "MFG_LATE_QUANTITY_ON_DONE_ORDER")
o = scenario_c1_done()
late_calc(o, "L-DEC", 12000, [("cost", "labor 2 h")])
post_calc(o, "L-DEC", "u-poster", "2027-01-05", "l")
check("N5 cost only (s4 as approved): settled as a period variance; FG and WIP unchanged",
      (o.late_effects[0]["status"], sar(o.balance(VAR)), sar(o.balance(FG)), o.balance(WIP), late_effects_readiness(o)),
      ("settled", "120.00", "1,620.00", 0, []))

# ================================================================== R — review 2 (P1): units and value checked apart, on both receipt policies
POLICIES = ("on_period_costing", "on_completion")


def single_stage_order(policy, sp, faults=(), material=None):
    o = Org()
    grant_default(o)
    o.faults |= set(faults)
    new_mo(o, "MO-R", [1], policy, product="FG-R")
    o.issue_material("MO-R", 1, material if material is not None else sum(added(sp, "material").values()), "2026-11-02")
    add_calc(o, "R-P1", "MO-R", 1, "2026-11", sp)
    post_calc(o, "R-P1", "u-poster", "2026-12-01", "r1")
    return o


wip0 = spec(1, {"received": 101, "completed": 100, "ewip": 1}, {"material": "100"}, {"labor": "10"}, conv_pct=0, mat_pct=0)
wip_round = spec(1, {"received": 101, "completed": 100, "ewip": 1}, {"material": "1"}, {}, conv_pct=0, mat_pct=1)
for pol in POLICIES:
    for label, sp in (("1 WIP unit at 0% completion", wip0), ("1 WIP unit whose value rounds to 0.00", wip_round)):
        o = single_stage_order(pol, sp)
        res = o.calcs["R-P1"]["res"]
        check(f"R1 {pol}: {label}: WIP units / value", (res["units"]["ewip"], sar(res["ewip"])), (F(1), "0.00"))
        n = (len(o.gl), len(o.sle))
        refused(f"R1 {pol}: {label}: completion refused", lambda: complete_mo(o, "MO-R", "u-poster", "2026-12-02", "c"), "MFG_COMPLETE_WIP_REMAINS")
        check(f"R1 {pol}: {label}: no partial effect", (o.mos["MO-R"]["status"], len(o.gl), len(o.sle)), ("in_progress",) + n)
        bad = single_stage_order(pol, sp, faults=["legacy_wip_gate"])
        complete_mo(bad, "MO-R", "u-poster", "2026-12-02", "c")
        red(f"R1 {pol}: {label}: first draft (WIP judged by value) closes the order with a unit still in WIP",
            (bad.mos["MO-R"]["status"], bad.calcs["R-P1"]["res"]["units"]["ewip"]), ("in_progress", F(1)))
    o = single_stage_order(pol, spec(1, {"received": 100, "completed": 100}, {"material": "100"}, {"labor": "10"}))
    o.issue_material("MO-R", 1, 5000, "2026-12-03")         # material issued after the last calculation: value, no units
    refused(f"R1 {pol}: value without units (50.00 issued after the last calculation)",
            lambda: complete_mo(o, "MO-R", "u-poster", "2026-12-04", "c"), "MFG_COMPLETE_WIP_VALUE_REMAINS")
    check(f"R1 {pol}: ... no partial effect", (o.mos["MO-R"]["status"], len(o.sle), sar(o.balance(WIP))),
          ("in_progress", 1 if pol == "on_period_costing" else 0, "50.00" if pol == "on_period_costing" else "160.00"))

for pol in POLICIES:
    o = Org()
    grant_default(o)
    new_mo(o, "MO-T", [1, 2], pol, product="FG-T")
    o.issue_material("MO-T", 1, 10000, "2026-11-02")
    add_calc(o, "T-S1", "MO-T", 1, "2026-11", spec(1, {"received": 101, "completed": 100, "ewip": 1}, {"material": "100"}, {"labor": "10"},
                                                    conv_pct=0, mat_pct=0))
    t_ti, _ = draw(o, "T-S1", 100, "T-S2")
    add_calc(o, "T-S2", "MO-T", 2, "2026-11", spec(2, {"received": 100, "completed": 100}, None, {"labor": "20"}, ti=t_ti), sources=["T-S1"])
    post_calc(o, "T-S1", "u-poster", "2026-12-01", "t1")
    post_calc(o, "T-S2", "u-poster", "2026-12-01", "t2")
    check(f"R1 {pol}: two stages, last stage clean, stage 1 holds 1 u at 0.00 (units, value by stage)",
          ({s: c["res"]["units"]["ewip"] for s, c in latest_posted(o, "MO-T").items()}, stage_engine(o, "MO-T")[1]),
          ({1: F(1), 2: F(0)}, 0))
    refused(f"R1 {pol}: two stages: completion refused on stage 1's unit", lambda: complete_mo(o, "MO-T", "u-poster", "2026-12-02", "c"),
            "MFG_COMPLETE_WIP_REMAINS")


def two_period_zero_second(policy, faults=()):
    o = Org()
    grant_default(o)
    o.faults |= set(faults)
    new_mo(o, "MO-Z", [1], policy, product="FG-Z")
    o.issue_material("MO-Z", 1, 10000, "2026-11-02")
    add_calc(o, "Z-P1", "MO-Z", 1, "2026-11", spec(1, {"received": 100, "completed": 100}, {"material": "100"}, {}))
    add_calc(o, "Z-P2", "MO-Z", 1, "2026-12", spec(1, {"received": 100, "completed": 100}, {}, {}), sources=["Z-P1"])
    post_calc(o, "Z-P1", "u-poster", "2026-12-01", "z1")
    return o


for pol in POLICIES:
    o = two_period_zero_second(pol)
    check(f"R2 {pol}: period 2 = 100 u at 0.00", (o.calcs["Z-P2"]["res"]["layer"]["units"], o.calcs["Z-P2"]["res"]["to"]), (F(100), 0))
    n = (len(o.gl), len(o.sle), len(o.mos["MO-Z"]["awaiting"]), len(o.stage_costs))
    refused(f"R2 {pol}: posting a positive-quantity zero-value output", lambda: post_calc(o, "Z-P2", "u-poster", "2027-01-04", "z2"),
            "MFG_OUTPUT_ZERO_VALUE_UNSUPPORTED")
    check(f"R2 {pol}: no partial effect (entries, SLE, awaiting, stage_costs, state)",
          (len(o.gl), len(o.sle), len(o.mos["MO-Z"]["awaiting"]), len(o.stage_costs), o.calcs["Z-P2"]["state"]), n + ("approved",))
    refused(f"R2 {pol}: completion meanwhile", lambda: complete_mo(o, "MO-Z", "u-poster", "2027-01-04", "zc"), "MFG_COMPLETE_UNPOSTED_CALCULATION")
    o = two_period_zero_second(pol, faults=["allow_zero_value_output", "output_by_value"])
    post_calc(o, "Z-P2", "u-poster", "2027-01-04", "z2")
    refused(f"R2 {pol}: general unit identity alone (output judged by value, zero-value gate off)",
            lambda: complete_mo(o, "MO-Z", "u-poster", "2027-01-04", "zc"), "MFG_COMPLETE_FG_UNITS_MISMATCH")
    check(f"R2 {pol}: ... order not done, nothing received for the 100 u", (o.mos["MO-Z"]["status"], o.mos["MO-Z"]["received_qty"]),
          ("in_progress", F(100) if pol == "on_period_costing" else F(0)))
    bad = two_period_zero_second(pol, faults=["allow_zero_value_output", "output_by_value", "no_fg_unit_identity"])
    post_calc(bad, "Z-P2", "u-poster", "2027-01-04", "z2")
    complete_mo(bad, "MO-Z", "u-poster", "2027-01-04", "zc")
    red(f"R2 {pol}: first draft completes with 100 u and loses the other 100",
        (bad.mos["MO-Z"]["status"], bad.mos["MO-Z"]["completed_quantity"], 200 - int(bad.mos["MO-Z"]["completed_quantity"])),
        ("in_progress", None, 0))
o = scenario_w()
post_calc(o, "W-S1-NOV", "u-poster", "2026-12-08", "a")
post_calc(o, "W-S2-NOV", "u-poster", "2026-12-08", "b")
check("R3 the owner's example: last-stage completed units = FG receipt units", (o.calcs["W-S2-NOV"]["res"]["layer"]["units"], o.mos["MO-W"]["received_qty"]),
      (F(500), F(500)))

# ================================================================== T — review 3: production = receipt document = linked SLE (quantity, three ways)
def t_order(o, mo, policy, units=100, cents=10000):
    new_mo(o, mo, [1], policy, product=f"FG-{mo}")
    o.issue_material(mo, 1, cents, "2026-11-02")
    add_calc(o, f"{mo}-P1", mo, 1, "2026-11", spec(1, {"received": units, "completed": units}, {"material": str(D(cents) / 100)}, {}))


def t_state(o):
    return (len(o.gl), len(o.sle), len(o.fg_docs), {k: (v[0], str(v[1])) for k, v in o.bins.items()},
            {c["id"]: c["state"] for c in o.calcs.values()}, len(o.stage_costs), {m: v["status"] for m, v in o.mos.items()})


def t_receive(o, mo, policy, key):
    """the step that writes the receipt: the posting (on_period_costing) or the completion (on_completion)"""
    if policy == "on_period_costing":
        return post_calc(o, f"{mo}-P1", "u-poster", "2026-12-01", key)
    return complete_mo(o, mo, "u-poster", "2026-12-01", key)


FAULTS = (("sle_short", "the owner's case: 100 produced, document 100, stock row 99 at the full value", "MFG_FG_RECEIPT_QTY_MISMATCH"),
          ("sle_over", "stock row 101 for a document of 100", "MFG_FG_RECEIPT_QTY_MISMATCH"),
          ("sle_missing", "document and journal without a stock row", "MFG_FG_RECEIPT_SLE_MISSING"),
          ("sle_wrong_wh", "stock row in another warehouse", "MFG_FG_RECEIPT_SLE_MISMATCH"),
          ("sle_wrong_product", "stock row for another item", "MFG_FG_RECEIPT_SLE_MISMATCH"),
          ("sle_wrong_org", "stock row of another organization", "MFG_FG_RECEIPT_SLE_MISMATCH"),
          ("sle_wrong_ref", "stock row with another reference", "MFG_FG_RECEIPT_SLE_MISMATCH"))
for pol in POLICIES:
    o = Org()
    grant_default(o)
    t_order(o, "MO-T", pol)
    if pol == "on_completion":
        post_calc(o, "MO-T-P1", "u-poster", "2026-12-01", "p")
    t_receive(o, "MO-T", pol, "ok")
    d = o.fg_docs[0]
    check(f"T {pol}: GREEN approved 100 = document 100 = stock row 100 (same org, item, warehouse, reference)",
          (d["approved_units"], d["units"], o.sle[d["sle"]]["qty"], o.sle[d["sle"]]["voucher"] == d["id"]), (F(100), F(100), F(100), True))
    for fault, label, code in FAULTS:
        o = Org()
        grant_default(o)
        t_order(o, "MO-T", pol)
        if pol == "on_completion":
            post_calc(o, "MO-T-P1", "u-poster", "2026-12-01", "p")
        before = t_state(o)
        o.faults.add(fault)
        refused(f"T {pol}: {label}", lambda: t_receive(o, "MO-T", pol, "k"), code)
        check(f"T {pol}: {label}: full rollback (entries, SLE, documents, bins, states, stage_costs, order)", t_state(o), before)
    for fault, label in (("sle_reuse", "the stock row of another order's receipt reused"),
                         ("sle_dup_ref", "a stock row carrying another receipt's reference")):
        o = Org()
        grant_default(o)
        t_order(o, "MO-A", pol)
        t_order(o, "MO-B", pol)
        if pol == "on_completion":
            post_calc(o, "MO-A-P1", "u-poster", "2026-12-01", "pa")
            post_calc(o, "MO-B-P1", "u-poster", "2026-12-01", "pb")
        t_receive(o, "MO-A", pol, "ka")
        before = t_state(o)
        o.faults.add(fault)
        refused(f"T {pol}: {label}", lambda: t_receive(o, "MO-B", pol, "kb"),
                "MFG_FG_RECEIPT_SLE_REUSED" if fault == "sle_reuse" else "MFG_FG_RECEIPT_SLE_MISMATCH")
        check(f"T {pol}: {label}: full rollback", t_state(o), before)
    bad = Org()
    grant_default(bad)
    t_order(bad, "MO-T", pol)
    if pol == "on_completion":
        post_calc(bad, "MO-T-P1", "u-poster", "2026-12-01", "p")
    bad.faults |= {"sle_short", "no_triple_check"}
    t_receive(bad, "MO-T", pol, "k")
    check(f"T {pol}: without the check every money identity still holds (GL FG = bin value = 100.00)",
          (sar(bad.balance(FG)), str(bad.bins[("FG-MO-T", "W-FG")][1])), ("100.00", "100.0000"))
    red(f"T {pol}: without the check the stock holds 99 units at the value of 100 (1.0101 a unit instead of 1.00)",
        bad.bins[("FG-MO-T", "W-FG")][0], F(100))

# ================================================================== U — review 4: independence of the reference match
def u_order(o, policy):
    """one stage, two periods: 80 completed in November (80.00), 20 in December (20.00)."""
    new_mo(o, "MO-U", [1], policy, product="FG-U")
    o.issue_material("MO-U", 1, 8000, "2026-11-02")
    add_calc(o, "U-P1", "MO-U", 1, "2026-11", spec(1, {"received": 80, "completed": 80}, {"material": "80"}, {}))
    o.issue_material("MO-U", 1, 2000, "2026-12-02")
    add_calc(o, "U-P2", "MO-U", 1, "2026-12", spec(1, {"received": 20, "completed": 20}, {"material": "20"}, {}), sources=["U-P1"])


def u_run(o, policy, upto=3):
    """the steps that write receipts: post P1, post P2, complete (on_completion receives once, at completion, from both)."""
    steps = [lambda: post_calc(o, "U-P1", "u-poster", "2026-12-01", "u1"),
             lambda: post_calc(o, "U-P2", "u-poster", "2027-01-04", "u2"),
             lambda: complete_mo(o, "MO-U", "u-poster", "2027-01-04", "uc")]
    for step in steps[:upto]:
        step()


def u_step(o, policy):
    """the first step that writes a receipt: posting P1 (on_period_costing) or the completion (on_completion)."""
    if policy == "on_period_costing":
        return post_calc(o, "U-P1", "u-poster", "2026-12-01", "u1")
    return complete_mo(o, "MO-U", "u-poster", "2027-01-04", "uc")


def u_org(policy, faults=(), drift=()):
    o = Org()
    grant_default(o)
    u_order(o, policy)
    o.faults |= set(faults)
    o.doc_drift = list(drift)
    return o


for pol in POLICIES:
    o = u_org(pol)
    u_run(o, pol)
    check(f"U1 {pol}: GREEN 80 then 20: every document's approved units read from its source calculations",
          [(d["source_calc_ids"], d["approved_units"], d["units"], o.sle[d["sle"]]["qty"]) for d in o.fg_docs],
          [(["U-P1"], F(80), F(80), F(80)), (["U-P2"], F(20), F(20), F(20))] if pol == "on_period_costing"
          else [(["U-P1", "U-P2"], F(100), F(100), F(100))])
    check(f"U1 {pol}: GREEN order done with 100 units at 100.00", (o.mos["MO-U"]["status"], o.mos["MO-U"]["received_qty"],
          o.mos["MO-U"]["received_cents"]), ("done", F(100), 10000))
    # case 1: the document writer records 79 then 21 against approved 80 then 20 (on_completion: one receipt, 99 against 80 + 20)
    o = u_org(pol, drift=(-1, 1))
    if pol == "on_completion":
        u_run(o, pol, 2)
    before = t_state(o)
    label = ("first receipt 79 against approved 80 (its source calculation), although the totals could match later"
             if pol == "on_period_costing" else "the single receipt 99 against approved 100 (80 + 20 read from both source calculations)")
    refused(f"U1 {pol}: {label}", lambda: u_step(o, pol), "MFG_FG_RECEIPT_QTY_MISMATCH")
    check(f"U1 {pol}: full rollback (entries, SLE, documents, bins, states, stage_costs, order)", t_state(o), before)
    if pol == "on_period_costing":
        bad = u_org(pol, faults={"approved_from_doc"}, drift=(-1, 1))
        u_run(bad, pol)
        check(f"U1 {pol}: with approved units taken from the document the totals match at completion (100 = 100 = 100)",
              (bad.mos["MO-U"]["status"], bad.mos["MO-U"]["received_qty"], sum(r["qty"] for r in bad.sle)), ("done", F(100), F(100)))
        red(f"U1 {pol}: ... and November's receipt carried 79 units at the cost of 80 (80.00, 1.0127 a unit)",
            (bad.fg_docs[0]["units"], bad.fg_docs[0]["cents"]), (F(80), 8000))
    # case 2: two SLE rows for one document, same reference: 100 (or 80) at the full value and 1 more unit at 0.00
    o = u_org(pol, faults={"sle_extra_zero"})
    if pol == "on_completion":
        u_run(o, pol, 2)
    before = t_state(o)
    refused(f"U2 {pol}: a second SLE row for the same document (+1 unit at 0.00)", lambda: u_step(o, pol), "MFG_FG_RECEIPT_SLE_NOT_UNIQUE")
    check(f"U2 {pol}: full rollback (entries, SLE, documents, bins, states, stage_costs, order)", t_state(o), before)
    o = u_org(pol, faults={"sle_extra_zero", "no_single_sle"})
    if pol == "on_completion":
        u_run(o, pol, 2)
    before = t_state(o)
    refused(f"U2 {pol}: second layer: without the one-row rule, only the document's own pending row is consumed, the extra row's stays",
            lambda: u_step(o, pol), "INVENTORY_GL_POSTING_MISSING")
    check(f"U2 {pol}: second layer: full rollback", t_state(o), before)
    bad = u_org(pol, faults={"sle_extra_zero", "no_single_sle", "pending_clear_all"})
    u_run(bad, pol, 1 if pol == "on_period_costing" else 3)
    units = F(80) if pol == "on_period_costing" else F(100)
    b = bad.bins[("FG-U", "W-FG")]
    check(f"U2 {pol}: with pending.clear() every money identity holds (GL FG = bin value)", sar(bad.balance(FG)), str(r2(b[1])))
    red(f"U2 {pol}: ... and the bin holds {units + 1} units for {units} produced", b[0], units)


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
    if o.balance(FG) + o.balance(WIP) + o.balance(ABN) != ins or o.balance(WIP) != sum(stage_engine(o, "R").values()):
        viol += 1
    if sum(r["incremental"] for r in o.stage_costs) != ins:
        viol += 1
    if sum(r["accounted"] for r in o.stage_costs) != ins:
        dbl += 1
check("P2 500 random two-stage orders: FG + WIP + abnormal = inputs; GL WIP = engine WIP; incremental Σ = inputs", viol, 0)
check("P2 the cumulative sum double counts in every one of them", dbl > 450, True)
check("P2 the per-stage WIP check ran at the end of every posting and completion", COMMIT_CHECKS > 1000, True)

print(f"ALL PASS ({CHECKS} checks)")
