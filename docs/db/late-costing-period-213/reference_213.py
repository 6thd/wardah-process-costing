"""Reference model of the M213 late-quantity and late-move rules (docs/db/LATE_COSTING_PERIOD_213_DESIGN.md, revision 1).

Run: python3 -I docs/db/late-costing-period-213/reference_213.py
Revision 1 (owner review 2026-12-05, amendments 1-6): unit-source continuity through every approved intermediate period, the target
period pinned on the reconciliation and re-verified at record approval, the cumulative cap re-checked at reconciliation approval
(serialized by the order lock), late 209 moves keep their real date and cannot be entered twice, and late entries on finished
orders are tracked until 215 settles them.
Units only: the cost numbers of the design (EH1, EH1Q, EH1b, EH1c, EH4) stay in docs/db/group-e-230/examples_e_230.py (unchanged).
No database. Every rule here is the contract the SQL acceptance of 213 must reproduce; a failure stops with the example id.
"""
from decimal import Decimal as D


class Refused(Exception):
    """A refusal; the message is the SQL error code the migration must raise."""


def nxt(m):
    y, mo = map(int, m.split("-"))
    return f"{y + (mo == 12)}-{mo % 12 + 1:02d}"


def months(a, b):
    """Months a <= k < b."""
    out, k = [], a
    while k < b:
        out.append(k)
        k = nxt(k)
    return out


class Key:
    """One (order, stage). Months are 'YYYY-MM'; `today` is the organization-local current month (212)."""

    def __init__(self, today, mo_done=False):
        self.today = today
        self.mo_done = mo_done
        self.calcs = {}        # month -> {"id", "ewip"} for approved/posted calculations only
        self.records = {}      # id -> {"exec", "units", "status", "costing", "recon"}
        self.recons = {}       # id -> {"record", "source", "target", "chain", "units", "status", "recorded_by", "consumed"}
        self.moves = []        # approved/recorded 209 moves: {"period", "moved_on", "units", "ref", "status"}
        self.effects = {}      # (kind, entry_id) -> {"costing", "status"}  (amendment 6, q2)
        self._n = 0

    # -- freeze and routing (4.2) --
    def frozen(self, m):
        return m in self.calcs

    def first_unfrozen(self, p):
        m = p
        while self.frozen(m):
            m = nxt(m)
        if m > self.today:
            raise Refused("MFG_LATE_NO_OPEN_COSTING_PERIOD")
        return m

    def chain(self, source, target):
        """The approved calculations the units must have stayed in: every month source <= k < target (amendment 1)."""
        return tuple((k, self.calcs[k]["id"], self.calcs[k]["ewip"]) for k in months(source, target))

    def ewip(self, k):
        return self.calcs[k]["ewip"]

    # -- the cap (amendments 1 and 3) --
    def live(self, r):
        """An approved reconciliation reserves units while its record can still use it, and forever once used."""
        return r["status"] == "approved" and (r["consumed"] or not self.frozen(r["target"]))

    def claimed(self, k, exclude=None):
        return sum((r["units"] for rid, r in self.recons.items()
                    if rid != exclude and self.live(r) and r["source"] <= k < r["target"]), D(0))

    def check_cap(self, rid, r):
        for k in months(r["source"], r["target"]):
            if self.ewip(k) < r["units"]:
                raise Refused("MFG_LATE_RECONCILIATION_SOURCE_DEPLETED")   # the units were not in WIP at the end of k
            if self.claimed(k, exclude=rid) + r["units"] > self.ewip(k):
                raise Refused("MFG_LATE_RECONCILIATION_CAP_EXCEEDED")      # other reconciliations already hold them

    def check_pinned(self, r):
        """Amendment 2: the pinned target and the source chain must be exactly what they were when the reconciliation was made."""
        if not all(self.calcs.get(k, {}).get("id") == cid for k, cid, _ in r["chain"]):
            raise Refused("MFG_LATE_RECONCILIATION_SOURCE_CHANGED")
        if self.frozen(r["target"]) or self.first_unfrozen(r["source"]) != r["target"]:
            raise Refused("MFG_LATE_RECONCILIATION_TARGET_STALE")

    # -- 206 records and 209 calculations --
    def submit(self, rid, exec_month, units):
        self.records[rid] = {"exec": exec_month, "units": D(units), "status": "submitted", "costing": None, "recon": None}

    def approve_calc(self, m, bwip, received, completed, ewip):
        """209 R2: beginning + received = completed (recorded + reconciled into m) + ending count."""
        if m in self.calcs:
            raise Refused("STAGE_COST_ALREADY_APPROVED")
        late = sum((x["units"] for x in self.records.values() if x["status"] == "approved" and x["costing"] == m
                    and x["recon"] is not None), D(0))
        if D(bwip) + D(received) != D(completed) + late + D(ewip):
            raise Refused("STAGE_COST_UNITS_UNBALANCED")
        self._n += 1
        self.calcs[m] = {"id": f"C{self._n}", "ewip": D(ewip)}

    # -- reconciliation RPCs (4.4) --
    def record_recon(self, rid, record_id, by):
        rec = self.records[record_id]
        if rec["status"] != "submitted" or not self.frozen(rec["exec"]):
            raise Refused("MFG_LATE_RECONCILIATION_INVALID")
        target = self.first_unfrozen(rec["exec"])
        r = {"record": record_id, "source": rec["exec"], "target": target, "chain": self.chain(rec["exec"], target),
             "units": rec["units"], "status": "recorded", "recorded_by": by, "consumed": False}
        self.check_cap(rid, r)                       # early refusal; re-checked at approval
        self.recons[rid] = r
        return target

    def approve_recon(self, rid, by):
        """Under the 206 order lock: two approvals of the same key are serialized, so the second sees the first."""
        r = self.recons[rid]
        if r["status"] != "recorded" or by == r["recorded_by"]:
            raise Refused("MFG_LATE_RECONCILIATION_INVALID")
        if self.records[r["record"]]["status"] != "submitted":
            raise Refused("MFG_LATE_RECONCILIATION_INVALID")
        if any(self.live(x) and not x["consumed"] for x in self.recons.values() if x["record"] == r["record"]):
            raise Refused("MFG_LATE_RECONCILIATION_INVALID")   # one live reconciliation per record
        self.check_pinned(r)
        self.check_cap(rid, r)
        r["status"] = "approved"

    def approve_record(self, record_id):
        rec = self.records[record_id]
        p = rec["exec"]
        if not self.frozen(p):
            rec.update(status="approved", costing=p)
        else:
            mine = [(rid, r) for rid, r in self.recons.items()
                    if r["record"] == record_id and r["status"] == "approved" and not r["consumed"]]
            if not mine:
                raise Refused("MFG_LATE_QTY_RECONCILIATION_REQUIRED")
            live = [(rid, r) for rid, r in mine if self.live(r)]
            rid, r = (live or mine)[-1]
            self.check_pinned(r)                     # amendment 2: a changed target needs a new approved reconciliation
            self.check_cap(rid, r)
            r["consumed"] = True
            rec.update(status="approved", costing=r["target"], recon=rid)
        if self.mo_done:
            self.effects.setdefault(("record", record_id), {"costing": rec["costing"], "status": "open"})

    # -- late cost input on a finished order (q2, amendment 6) --
    def approve_cost_input(self, input_id, exec_month):
        costing = self.first_unfrozen(exec_month)
        if self.mo_done:
            self.effects.setdefault(("input", input_id), {"costing": costing, "status": "open"})
        return costing

    def settle_effect(self, key, by):
        if by != "215":
            raise Refused("MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")
        if self.effects[key]["status"] != "open":
            raise Refused("MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")
        self.effects[key]["status"] = "settled"

    def delete_effect(self, key):
        raise Refused("MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")

    # -- 209 moves into a frozen period (q4, amendment 5) --
    def record_move(self, period, moved_on, units, ref=None):
        occurred = moved_on[:7]
        if self.frozen(period):
            raise Refused("MFG_LATE_QTY_PERIOD_FROZEN")
        if occurred > period:
            raise Refused("STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD")
        if occurred < period:
            # Late route: every month from the real one up to the period before must be frozen, and the period is the first open one.
            if any(not self.frozen(k) for k in months(occurred, period)) or self.first_unfrozen(occurred) != period:
                raise Refused("STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD")
            if not ref:
                raise Refused("MFG_LATE_MOVE_SOURCE_REF_REQUIRED")
            if any(m["status"] != "rejected" and (m["ref"] == ref or (m["moved_on"], m["units"]) == (moved_on, D(units)))
                   for m in self.moves):
                raise Refused("MFG_LATE_MOVE_DUPLICATE")
        elif ref and any(m["status"] != "rejected" and m["ref"] == ref for m in self.moves):
            raise Refused("MFG_LATE_MOVE_DUPLICATE")
        mv = {"period": period, "moved_on": moved_on, "units": D(units), "ref": ref, "status": "approved"}
        self.moves.append(mv)
        return mv


def expect(label, fn, code):
    try:
        fn()
    except Refused as e:
        if str(e) != code:
            raise SystemExit(f"FAIL {label}: refused {e} want {code}")
        print(f"PASS {label}: {code}")
        return
    raise SystemExit(f"FAIL {label}: accepted, want {code}")


def check(label, got, want):
    if got != want:
        raise SystemExit(f"FAIL {label}: got {got!r} want {want!r}")
    print(f"PASS {label}: {got}")


# ------------------------------------------------------------------------------------------------------------------------------
# R1 (amendment 1): November WIP 200, December WIP 0, late November record of 150 reconciled in January.
# ------------------------------------------------------------------------------------------------------------------------------
def r1(dec_ewip, dec_completed, late_units):
    k = Key(today="2027-01")
    k.approve_calc("2026-11", 0, 1000, 800, 200)
    k.approve_calc("2026-12", 200, 600, dec_completed, dec_ewip)
    k.submit("LATE", "2026-11", late_units)
    return k


k = r1(0, 800, 150)
# The rule of revision 0 looked at November alone (150 <= 200) and January would balance with the 150 (0 + 500 = 350 + 150 + 0):
check("R1 revision-0 bound (November ending WIP only) would accept", D(150) <= k.ewip("2026-11"), True)
check("R1 January balances numerically with the double-counted 150", D(0) + 500 == D(350) + 150 + 0, True)
check("R1 target", k.first_unfrozen("2026-11"), "2027-01")
expect("R1 December WIP 0: units consumed before January", lambda: k.record_recon("Q1", "LATE", "u1"),
       "MFG_LATE_RECONCILIATION_SOURCE_DEPLETED")
expect("R1 record without reconciliation", lambda: k.approve_record("LATE"), "MFG_LATE_QTY_RECONCILIATION_REQUIRED")

k = r1(120, 680, 150)
expect("R1b December WIP 120 < 150", lambda: k.record_recon("Q1", "LATE", "u1"), "MFG_LATE_RECONCILIATION_SOURCE_DEPLETED")
k = r1(120, 680, 100)
check("R1c December WIP 120 >= 100: target January", k.record_recon("Q1", "LATE", "u1"), "2027-01")
k.approve_recon("Q1", "u2")
k.approve_record("LATE")
check("R1c record costed in January", k.records["LATE"]["costing"], "2027-01")
k.approve_calc("2027-01", 120, 500, 520, 0)          # 120 + 500 = 520 recorded + 100 reconciled + 0
check("R1c January approved with the 100", "2027-01" in k.calcs, True)
expect("R1c the R2 balance itself is unchanged", lambda: Key("2027-01").approve_calc("2026-11", 0, 10, 5, 4),
       "STAGE_COST_UNITS_UNBALANCED")

# ------------------------------------------------------------------------------------------------------------------------------
# R2 (amendment 2): the target is pinned; a change of target needs a new approved reconciliation.
# ------------------------------------------------------------------------------------------------------------------------------
k = Key(today="2027-01")
k.approve_calc("2026-11", 0, 1000, 800, 200)
k.submit("L2", "2026-11", 100)
check("R2 pinned target", k.record_recon("Q1", "L2", "u1"), "2026-12")
k.approve_recon("Q1", "u2")
check("R2 Q1 holds 100 of November", k.claimed("2026-11"), D(100))
k.approve_calc("2026-12", 200, 600, 700, 100)        # December approved before the record: the target is now frozen
expect("R2 record approval after the target froze", lambda: k.approve_record("L2"), "MFG_LATE_RECONCILIATION_TARGET_STALE")
check("R2 the dead reconciliation releases its units", k.claimed("2026-11"), D(0))
check("R2 record still submitted", k.records["L2"]["status"], "submitted")
check("R2 new reconciliation targets January", k.record_recon("Q2", "L2", "u1"), "2027-01")
expect("R2 record cannot use the new one before it is approved", lambda: k.approve_record("L2"),
       "MFG_LATE_RECONCILIATION_TARGET_STALE")
k.approve_recon("Q2", "u2")
k.approve_record("L2")
check("R2 record costed in January through Q2", (k.records["L2"]["costing"], k.records["L2"]["recon"]), ("2027-01", "Q2"))
check("R2 Q2 holds November and December", (k.claimed("2026-11"), k.claimed("2026-12")), (D(100), D(100)))

# Target changed between recording and approving the reconciliation.
k = Key(today="2027-01")
k.approve_calc("2026-11", 0, 1000, 800, 200)
k.submit("L3", "2026-11", 50)
k.record_recon("Q1", "L3", "u1")
k.approve_calc("2026-12", 200, 600, 750, 50)
expect("R2b approval of a reconciliation whose target froze", lambda: k.approve_recon("Q1", "u2"),
       "MFG_LATE_RECONCILIATION_TARGET_STALE")

# Source re-verified at record approval (defensive: an approved calculation is never replaced in 209).
k = Key(today="2027-01")
k.approve_calc("2026-11", 0, 1000, 800, 200)
k.submit("L4", "2026-11", 50)
k.record_recon("Q1", "L4", "u1")
k.approve_recon("Q1", "u2")
k.calcs["2026-11"]["id"] = "C-other"
expect("R2c source calculation changed", lambda: k.approve_record("L4"), "MFG_LATE_RECONCILIATION_SOURCE_CHANGED")

# ------------------------------------------------------------------------------------------------------------------------------
# R3 (amendment 3): two reconciliations 150 + 150 against a WIP of 200, approved in two sessions, in both orders.
# The 206 order lock serializes the two approvals; the second one re-reads the claims and is refused.
# ------------------------------------------------------------------------------------------------------------------------------
for first, second in (("QA", "QB"), ("QB", "QA")):
    k = Key(today="2026-12")
    k.approve_calc("2026-11", 0, 1000, 800, 200)
    k.submit("RA", "2026-11", 150)
    k.submit("RB", "2026-11", 150)
    k.record_recon("QA", "RA", "u1")
    k.record_recon("QB", "RB", "u1")                 # each fits on its own when recorded
    k.approve_recon(first, "u2")
    expect(f"R3 {first} then {second}: second approval", lambda: k.approve_recon(second, "u2"),
           "MFG_LATE_RECONCILIATION_CAP_EXCEEDED")
    check(f"R3 {first} then {second}: claimed November", k.claimed("2026-11"), D(150))
    check(f"R3 {first} then {second}: never above 200", k.claimed("2026-11") <= k.ewip("2026-11"), True)
# 150 + 50 fits exactly.
k = Key(today="2026-12")
k.approve_calc("2026-11", 0, 1000, 800, 200)
k.submit("RA", "2026-11", 150)
k.submit("RC", "2026-11", 50)
k.record_recon("QA", "RA", "u1")
k.record_recon("QC", "RC", "u1")
k.approve_recon("QA", "u2")
k.approve_recon("QC", "u2")
check("R3 150 + 50 = 200 accepted", k.claimed("2026-11"), D(200))
expect("R3 a third reconciliation of 1 unit is refused when recorded", lambda: (k.submit("RD", "2026-11", 1),
       k.record_recon("QD", "RD", "u1")), "MFG_LATE_RECONCILIATION_CAP_EXCEEDED")
k = Key(today="2026-12")
k.approve_calc("2026-11", 0, 1000, 800, 200)
k.submit("RE", "2026-11", 10)
k.record_recon("QE", "RE", "u1")
expect("R3 the recorder cannot approve", lambda: k.approve_recon("QE", "u1"), "MFG_LATE_RECONCILIATION_INVALID")

# ------------------------------------------------------------------------------------------------------------------------------
# R4 (amendment 5, q4): a 209 move that really happened in a frozen month keeps its date and cannot be entered twice.
# ------------------------------------------------------------------------------------------------------------------------------
k = Key(today="2026-12")
k.approve_calc("2026-11", 0, 1000, 800, 200)
expect("R4 move into the frozen November", lambda: k.record_move("2026-11", "2026-11-28", 40), "MFG_LATE_QTY_PERIOD_FROZEN")
expect("R4 late move without a source reference", lambda: k.record_move("2026-12", "2026-11-28", 40),
       "MFG_LATE_MOVE_SOURCE_REF_REQUIRED")
mv = k.record_move("2026-12", "2026-11-28", 40, "TR-118")
check("R4 costed in December, real date kept", (mv["period"], mv["moved_on"]), ("2026-12", "2026-11-28"))
expect("R4 same reference again", lambda: k.record_move("2026-12", "2026-11-28", 40, "TR-118"), "MFG_LATE_MOVE_DUPLICATE")
expect("R4 same date and units under another reference", lambda: k.record_move("2026-12", "2026-11-28", 40, "TR-119"),
       "MFG_LATE_MOVE_DUPLICATE")
expect("R4 ordinary move reusing a late reference", lambda: k.record_move("2026-12", "2026-12-02", 40, "TR-118"),
       "MFG_LATE_MOVE_DUPLICATE")
expect("R4 late route skipping an open month", lambda: Key("2027-01").record_move("2027-01", "2026-11-28", 1, "X"),
       "STAGE_COST_MOVE_DATE_OUTSIDE_PERIOD")
check("R4 a December move is unchanged", k.record_move("2026-12", "2026-12-03", 40)["period"], "2026-12")

# ------------------------------------------------------------------------------------------------------------------------------
# R5 (amendment 6, q2): late entries on a finished order are tracked, open, until 215 settles them.
# ------------------------------------------------------------------------------------------------------------------------------
k = Key(today="2026-12", mo_done=True)
k.approve_calc("2026-11", 0, 1000, 1000, 0)
check("R5 late labor on the finished order costed in December", k.approve_cost_input("LAB", "2026-11"), "2026-12")
k.approve_cost_input("LAB", "2026-11")
check("R5 one open effect per entry", (len(k.effects), k.effects[("input", "LAB")]["status"]), (1, "open"))
expect("R5 cannot be settled outside 215", lambda: k.settle_effect(("input", "LAB"), "user"), "MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")
expect("R5 cannot be deleted", lambda: k.delete_effect(("input", "LAB")), "MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")
k.settle_effect(("input", "LAB"), "215")
expect("R5 settled once", lambda: k.settle_effect(("input", "LAB"), "215"), "MFG_CLOSED_ORDER_EFFECT_IMMUTABLE")

print("ALL PASS")
