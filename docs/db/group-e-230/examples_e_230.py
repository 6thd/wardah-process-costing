"""Numeric examples of the Group E / #230 decision paper (docs/db/GROUP_E_230_DECISION_PAPER.md).

Run: python3 -I docs/db/group-e-230/examples_e_230.py  (revision 7: cumulative destination allocation per recovered line; revision 6: exact recovery split for decimal qty/price, several true-ups per unbuild; revision 5: K9 recoverable quantity, cap re-run at the true-up; revision 4 adds K9 unbuild; revision 3: K5c replay links returns to their sale event, transfers before a receipt carry 0, several receipts; avco_oracle cross-check)
Every number quoted in the paper is asserted here; a failure stops with the example id.
Weighted average, as decided for 209 (FIFO refused). Decimal arithmetic, rounding to the halala only at output.
No database. Imports only docs/db/stage-costing-260/reference_calculator.py (unchanged).
"""
from decimal import Decimal as D, ROUND_HALF_UP

C = D("0.01")


def r(x):
    return x.quantize(C, rounding=ROUND_HALF_UP)


def wa_stage(begin_mat, begin_conv, added_mat, added_conv, completed, wip_units, wip_mat_pct, wip_conv_pct):
    """One stage, one period, no spoilage. Returns (completed_value, wip_value, rate_mat, rate_conv)."""
    eu_mat = completed + wip_units * wip_mat_pct
    eu_conv = completed + wip_units * wip_conv_pct
    rm = (begin_mat + added_mat) / eu_mat
    rc = (begin_conv + added_conv) / eu_conv
    comp = completed * (rm + rc)
    wip = wip_units * wip_mat_pct * rm + wip_units * wip_conv_pct * rc
    return comp, wip, rm, rc


def check(label, got, want):
    if r(got) != D(want):
        raise SystemExit(f"FAIL {label}: got {r(got)} want {want}")
    print(f"PASS {label}: {r(got)}")


# EH1 — computed with the contract's reference calculator (the one M209 is parity-matched to, to the halala): weighted average,
# largest-remainder rounding, and transfers drawn from completed-layer components in halalas (transfer_from_layers).
import os, sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "stage-costing-260"))
import reference_calculator as rc  # noqa: E402


def stage(units, mat_b, conv_b, mat_a, conv_a, conv_pct=50):
    return rc.stage_wa({"stage": 1, "units": {**units, "spoiled": 0}, "normal_rate": 0, "inspection_pct": 100,
                        "groups": {"material": {"bwip": mat_b, "added": mat_a, "ewip_pct": 100, "spoil_pct": 100},
                                   "conversion": {"bwip": conv_b, "added": conv_a, "ewip_pct": conv_pct, "spoil_pct": 100}}})


def h(cents):
    return D(cents) / 100


def draw(calc, units, version):
    lines, _ = rc.transfer_from_layers([{"calc": (1, "2026-11", version), **calc["layer"]}],
                                       [{"id": "T1", "units": units, "to_stage": 2, "received_period": "2026-11"}])
    return lines[0]["total"]


NOV_UNITS = {"bwip": 0, "received": 1000, "completed": 800, "ewip": 200}
nov = stage(NOV_UNITS, {}, {}, {"material": "10000"}, {"labor": "2700", "MACHINE_OH": "1800"})
check("EH1 Nov completed", h(nov["to"]), "12000.00")
check("EH1 Nov ending WIP", h(nov["ewip"]), "2500.00")
check("EH1 transfer of 640 (layer draw)", h(draw(nov, 640, 1)), "9600.00")

# Option 1: restate November with the late 300.00 of labor.
nov_r = stage(NOV_UNITS, {}, {}, {"material": "10000"}, {"labor": "3000", "MACHINE_OH": "1800"})
check("EH1-opt1 Nov completed restated", h(nov_r["to"]), "12266.67")
check("EH1-opt1 Nov WIP restated", h(nov_r["ewip"]), "2533.33")
check("EH1-opt1 transfer of 640 restated (layer draw)", h(draw(nov_r, 640, 2)), "9813.34")
check("EH1-opt1 downstream delta", h(draw(nov_r, 640, 2) - draw(nov, 640, 1)), "213.34")
# The unrounded-rate shortcut of revision 0 gave 9,813.33; the engine draws per component in halalas (owner review, 2026-12-04).
check("EH1 shortcut that the paper no longer uses", D(640) * (D(10) + D(4800) / D(900)), "9813.33")

# Cost-only late input routed to December: opening WIP is November's ending-WIP split by component.
ew = {g: {c: rc.F(a, 100) for c, a in nov["groups"][g]["split"]["ewip"].items()} for g in ("material", "conversion")}
DEC_UNITS = {"bwip": 200, "received": 600, "completed": 700, "ewip": 100}
dec_without = stage(DEC_UNITS, ew["material"], ew["conversion"], {"material": "6000"}, {"labor": "1905", "MACHINE_OH": "1270"})
dec_with = stage(DEC_UNITS, ew["material"], ew["conversion"], {"material": "6000"}, {"labor": "2205", "MACHINE_OH": "1270"})
check("EH1-opt3 Dec completed without late", h(dec_without["to"]), "10430.00")
check("EH1-opt3 Dec WIP without late", h(dec_without["ewip"]), "1245.00")
check("EH1-opt3 Dec completed with late", h(dec_with["to"]), "10710.00")
check("EH1-opt3 Dec WIP with late", h(dec_with["ewip"]), "1265.00")
check("EH1-opt3 Dec balance", h(dec_with["to"] + dec_with["ewip"]), "11975.00")

# EH1Q — late QUANTITY (owner review): 1,000 started in November, 800 recorded complete, 100 truly in WIP, 100 complete but unrecorded.
# Q-A: November's calculation is NOT approved (frozen only by the accounting close): the record stays in November.
qa = stage({"bwip": 0, "received": 1000, "completed": 900, "ewip": 100}, {}, {}, {"material": "10000"},
           {"labor": "2850", "MACHINE_OH": "1900"})
check("EH1Q-A Nov completed with the late record", h(qa["to"]), "13500.00")
check("EH1Q-A Nov ending WIP", h(qa["ewip"]), "1250.00")
# Without the late record and with the true count (100) November cannot balance: 1,000 != 800 + 100.
try:
    stage({"bwip": 0, "received": 1000, "completed": 800, "ewip": 100}, {}, {}, {"material": "10000"}, {"labor": "1"})
    raise SystemExit("FAIL EH1Q-A unbalanced November was accepted")
except rc.StageCostError as e:
    assert str(e) == "STAGE_COST_UNITS_UNBALANCED"
    print("PASS EH1Q-A November 800 + 100 of 1,000: STAGE_COST_UNITS_UNBALANCED")
# Q-B: November was approved with a count of 200 (the 100 finished units counted as WIP). The reconciliation routes the 100 as
# December completions from opening WIP; December's own balance is the mechanical proof (DEC_UNITS above balances: 200+600 = 700+100).
# If December's count shows 200 instead (the units were not in November's count), December cannot balance and the route is refused.
try:
    stage({"bwip": 200, "received": 600, "completed": 700, "ewip": 200}, ew["material"], ew["conversion"],
          {"material": "6000"}, {"labor": "1"})
    raise SystemExit("FAIL EH1Q-B unproven route was accepted")
except rc.StageCostError as e:
    assert str(e) == "STAGE_COST_UNITS_UNBALANCED"
    print("PASS EH1Q-B December 200 + 600 != 700 + 200: STAGE_COST_UNITS_UNBALANCED (route refused)")

# EH1c — the stage has no units in December: the 300.00 becomes a D4 period variance (zero EU), pending classification.
check("EH1c period variance", D(300), "300.00")

# EH1b — C7 pair of the late record: 100 good units x 0.5 kg = 50 kg expected, backflush 50 kg charged in December.
exp, bf = D(100) * D("0.5"), D(50)
nov_pair_exec = (D(400) + exp, D(400))           # by execution period: expected rises in Nov, issue lands in Dec
dec_pair_exec = (D(400) + exp, D(400) + bf)
nov_pair_cost = (D(400), D(400))                 # by costing period (option 3): both land in December
dec_pair_cost = (D(400) + exp, D(400) + bf)
assert nov_pair_exec == (D(450), D(400)) and dec_pair_exec == (D(450), D(450))
assert nov_pair_cost == (D(400), D(400)) and dec_pair_cost == (D(450), D(450))
print("PASS EH1b C7 pairs: execution Nov 450/400 (shortage 50), costing Nov 400/400 and Dec 450/450 (no variance)")

# EH4 — late valuation: AVCO before and after a December receipt.
avco_nov = D(10000) / D(1000)
avco_dec = (D(10000) + D(1000) * D("10.80")) / D(2000)
check("EH4 AVCO Nov", avco_nov, "10.00")
check("EH4 AVCO after 3 Dec receipt", avco_dec, "10.40")
check("EH4 opt1 late issue 50 kg at posting", D(50) * avco_dec, "520.00")
check("EH4 opt2 late issue 50 kg historical", D(50) * avco_nov, "500.00")

# EH6 — historical pin (DX1): MACHINE_OH v1 40/h from 1 Nov, v2 45/h from 1 Dec; 100 machine hours executed 20-25 Nov.
check("EH6 pin by entry date (v2)", D(100) * D(45), "4500.00")
check("EH6 backdated pin (v1)", D(100) * D(40), "4000.00")
# BOM-3 0.05 kg + 2% scrap vs BOM-4 0.06 kg + 2% scrap, 1,000 units.
q3 = D("0.05") * (1 + D(2) / 100)
q4 = D("0.06") * (1 + D(2) / 100)
assert q3 == D("0.0510") and q4 == D("0.0612")
check("EH6 expected kg BOM-3", D(1000) * q3, "51.00")
check("EH6 expected kg BOM-4", D(1000) * q4, "61.20")

# K-case 1 (canonical §22.5): two stages, abnormal loss 26.
s1_in = D(1000) + D(200) + D(100)
eu = D(100)
rate1 = s1_in / eu
check("K1 stage-1 rate", rate1, "13.00")
transfer = D(90) * rate1 + D(8) * rate1
abnormal = D(2) * rate1
check("K1 transferred-out", transfer, "1274.00")
check("K1 abnormal loss", abnormal, "26.00")
s2_own = D(90) + D(160) + D(96)
fg = transfer + s2_own
check("K1 stage-2 incremental", s2_own, "346.00")
check("K1 FG value", fg, "1620.00")
check("K1 FG unit cost", fg / D(90), "18.00")
inputs = s1_in + s2_own
check("K1 incremental inputs", inputs, "1646.00")
check("K1 invariant FG+WIP+loss", fg + D(0) + abnormal, "1646.00")
wip_gl = D(600) + D(400) + D(200) + D(100) - D(26) + D(90) + D(160) + D(96) - D(1620)
check("K1 WIP GL after FG", wip_gl, "0.00")

# K3 — material GL timing: subledger vs GL after E1 and E2 if GL waits for completion.
check("K3 RM subledger after issues", D(10000) - D(600) - D(400), "9000.00")
check("K3 RM GL gap before completion", D(1000), "1000.00")

# K-case 2: partial receipt 80 then 20.
p1 = wa_stage(D(0), D(0), D(1000), D(270), D(80), D(20), D(1), D("0.5"))
check("K5 P1 FG receipt 80", p1[0], "1040.00")
check("K5 P1 ending WIP", p1[1], "230.00")
check("K5 P2 FG receipt 20", D(230) + D(10) * D(3), "260.00")
check("K5 total MO cost", D(1040) + D(260), "1300.00")

# K5 option c — provisional FG rate 18.50, actual 18.00, 60 of 90 sold before true-up.
prov = D(90) * D("18.50")
check("K5c provisional receipt", prov, "1665.00")
diff = fg - prov
check("K5c true-up total", diff, "-45.00")
check("K5c on-hand share (30)", diff * D(30) / D(90), "-15.00")
check("K5c COGS share (60)", diff * D(60) / D(90), "-30.00")

# K5c true-up replay (revision 3, owner review 3 2026-12-04). Moving average is linear in value, so the true-up D of a provisional
# receipt is exactly what re-running the per-bin moving average with the actual value would change. D attaches to the receiving bin
# at the receipt and then moves with every later event:
#   - an issue/sale event of x from a bin holding Q takes x/Q of that bin's open D, and the event REMEMBERS its own share;
#   - a transfer carries its share into the destination bin (a transfer before the receipt carries 0, it never fails);
#   - a customer return is LINKED to its original sale event and brings back share_event * x / qty_event of that event only,
#     so a return of a sale made before the receipt brings back exactly 0 (never a pooled average of the customer's sales);
#   - events before the receipt take nothing.
# Several provisional receipts: each receipt has its own D, replayed independently (linearity) and rounded to the halala on its
# own (largest remainder per receipt), because each receipt's true-up is its own journal entry. `avco_oracle` below re-runs the
# full moving average twice (provisional vs actual) as an independent check: its exact per-destination differences must equal the
# replay's exact allocation, before rounding, in every scenario.
F = rc.F


def _replay_one(rid, d_cents, events):
    q, open_d, dest = {}, {}, {}
    sale = {}  # event id -> [destination, remaining qty, remaining share]
    seen = False
    for ev in events:
        kind = ev[0]
        if kind in ("open", "in"):
            q[ev[1]] = q.get(ev[1], 0) + ev[2]
        elif kind == "receipt":
            _, r_id, b, x, d = ev
            q[b] = q.get(b, 0) + x
            if r_id == rid:
                assert d == d_cents
                open_d[b] = open_d.get(b, F(0)) + F(d)
                seen = True
        elif kind == "out":
            _, eid, b, x, to = ev
            assert eid not in sale and x <= q[b]
            share = open_d.get(b, F(0)) * x / q[b]
            open_d[b] = open_d.get(b, F(0)) - share
            q[b] -= x
            dest[to] = dest.get(to, F(0)) + share
            sale[eid] = [to, x, share]
        elif kind == "xfer":
            _, b, x, to = ev
            assert x <= q.get(b, 0)
            share = open_d.get(b, F(0)) * x / q[b]
            open_d[b] = open_d.get(b, F(0)) - share
            q[b] -= x
            q[to] = q.get(to, 0) + x
            open_d[to] = open_d.get(to, F(0)) + share
        elif kind == "return":
            _, eid, x, b = ev
            to, left, sh = sale[eid]          # KeyError = return without its original sale event: refused, as in the design
            assert 0 < x <= left
            back = sh * x / left
            sale[eid] = [to, left - x, sh - back]
            dest[to] -= back
            q[b] = q.get(b, 0) + x
            open_d[b] = open_d.get(b, F(0)) + back
        else:
            raise ValueError(kind)
    assert seen, rid
    exact = {"bin:" + k: v for k, v in open_d.items()}
    exact.update(dest)
    assert sum(exact.values(), F(0)) == d_cents
    return exact


def _round(d_cents, exact):
    keys = sorted(exact)
    sign = -1 if d_cents < 0 else 1
    vals = rc.largest_remainder(abs(d_cents), [abs(exact[k]) for k in keys])
    return dict(zip(keys, (sign * v for v in vals)))


def replay(events, detail=False):
    """events in time order: ('open'|'in', bin, qty) | ('receipt', rid, bin, qty, d_cents) | ('out', event_id, bin, qty, dest)
    | ('xfer', src, qty, dst) | ('return', sale_event_id, qty, bin). Returns {destination: Decimal} summed over receipts, each
    receipt rounded on its own; with detail=True also {rid: {destination: Decimal}} and the exact Fractions."""
    rids = [(ev[1], ev[4]) for ev in events if ev[0] == "receipt"]
    assert len({r_ for r_, _ in rids}) == len(rids)
    per, exact_all = {}, {}
    for rid, d in rids:
        ex = _replay_one(rid, d, events)
        per[rid] = {k: D(v) / 100 for k, v in _round(d, ex).items()}
        for k, v in ex.items():
            exact_all[k] = exact_all.get(k, F(0)) + v
    tot = {}
    for alloc in per.values():
        for k, v in alloc.items():
            tot[k] = tot.get(k, D(0)) + v
    return (tot, per, exact_all) if detail else tot


def avco_oracle(events, unit_cost_open, prov_rate, actual_rate):
    """Independent check: full per-bin moving average run twice, provisional rates vs actual rates (cents per unit, Fractions);
    returns are re-received at their own sale event's unit cost. Returns exact {destination: actual - provisional} in cents."""
    def run(rates):
        q, v, dest, sale = {}, {}, {}, {}
        for ev in events:
            kind = ev[0]
            if kind in ("open", "in"):
                b, x = ev[1], ev[2]
                q[b] = q.get(b, 0) + x
                v[b] = v.get(b, F(0)) + F(unit_cost_open) * x
            elif kind == "receipt":
                _, rid, b, x, _d = ev
                q[b] = q.get(b, 0) + x
                v[b] = v.get(b, F(0)) + rates[rid] * x
            elif kind in ("out", "xfer"):
                if kind == "out":
                    _, eid, b, x, to = ev
                else:
                    _, b, x, to = ev
                cost = v[b] * x / q[b]
                v[b] -= cost
                q[b] -= x
                if kind == "out":
                    dest[to] = dest.get(to, F(0)) + cost
                    sale[eid] = [to, x, cost]
                else:
                    q[to] = q.get(to, 0) + x
                    v[to] = v.get(to, F(0)) + cost
            elif kind == "return":
                _, eid, x, b = ev
                to, left, c = sale[eid]
                back = c * x / left
                sale[eid] = [to, left - x, c - back]
                dest[to] -= back
                q[b] = q.get(b, 0) + x
                v[b] = v.get(b, F(0)) + back
        out = {"bin:" + k: val for k, val in v.items()}
        out.update(dest)
        return out
    a, p = run(actual_rate), run(prov_rate)
    return {k: a.get(k, F(0)) - p.get(k, F(0)) for k in set(a) | set(p)}


def oracle_matches(events, open_rate=1700):
    """Provisional/actual unit rates from each receipt's qty and D (D = qty * (actual - provisional)); assert exact equality."""
    prov, act = {}, {}
    for ev in events:
        if ev[0] == "receipt":
            _, rid, _b, x, d = ev
            prov[rid] = F(1850)
            act[rid] = F(1850) + F(d) / x
    _, _, exact = replay(events, detail=True)
    orc = avco_oracle(events, open_rate, prov, act)
    keys = set(exact) | {k for k, v in orc.items() if v != 0}
    return all(exact.get(k, F(0)) == orc.get(k, F(0)) for k in keys)


def oracle_check(label, events):
    if not oracle_matches(events):
        raise SystemExit(f"FAIL {label}: replay differs from the full moving-average re-run")
    print(f"PASS {label}: replay == full moving-average re-run (exact)")


def R(d, x=90, b="W1", rid="R1"):
    return ("receipt", rid, b, x, d)


E0 = [R(-4500), ("out", "s1", "W1", 60, "sales")]
r0 = replay(E0)
check("K5c-0 no opening, 60 sold: COGS", r0["sales"], "-30.00")
check("K5c-0 no opening, 30 left: inventory", r0["bin:W1"], "-15.00")
oracle_check("K5c-0 oracle", E0)
# Owner's test (review 2): 50 opening units all sold BEFORE the receipt carry nothing.
E1 = [("open", "W1", 50), ("out", "s0", "W1", 50, "sales_before"), R(-4500), ("out", "s1", "W1", 60, "sales")]
r1 = replay(E1)
check("K5c-1 sales before the receipt", r1.get("sales_before", D(0)), "0.00")
check("K5c-1 sales after the receipt", r1["sales"], "-30.00")
check("K5c-1 inventory", r1["bin:W1"], "-15.00")
oracle_check("K5c-1 oracle", E1)
# The quantity-base method of revision 1 would have charged 35.36 to sales including the 50 sold before the receipt.
check("K5c-1 revision-1 method (rejected)", D(-4500) * (50 + 60) / (50 + 90) / 100, "-35.36")
r1b = replay([R(-4500), ("out", "s1", "W1", 90, "sales")])
check("K5c-1b all sold before true-up", r1b["sales"], "-45.00")

# Owner's test (review 3): the same customer returns 10 units OF THE FIRST (pre-receipt) SALES. The return is linked to event s0,
# whose share is 0, so it brings back 0. Pooled by customer (revision 2 code) it gave inventory -17.73 / COGS -27.27: wrong.
E1r = E1 + [("return", "s0", 10, "W1")]
r1r = replay(E1r)
check("K5c-1r return of a pre-receipt sale: brings back", r1r.get("sales_before", D(0)), "0.00")
check("K5c-1r inventory (30 from receipt + 10 returned)", r1r["bin:W1"], "-15.00")
check("K5c-1r COGS", r1r["sales"], "-30.00")
oracle_check("K5c-1r oracle", E1r)
pooled = F(-4500) * 60 / 90 * 10 / 110                       # rejected: share of the customer's pooled 110 units
check("K5c-1r pooled method (rejected): inventory", D(pooled.numerator) / D(pooled.denominator) / 100 - D(15), "-17.73")
# Same customer returns 10 of the POST-receipt sale s1 instead: brings back 10/60 of -30.00.
E1s = E1 + [("return", "s1", 10, "W1")]
r1s = replay(E1s)
check("K5c-1s return of a post-receipt sale: inventory", r1s["bin:W1"], "-20.00")
check("K5c-1s COGS", r1s["sales"], "-25.00")
oracle_check("K5c-1s oracle", E1s)

# A return must name its original sale event and cannot exceed what that event still holds: otherwise refused.
for bad in ([R(-4500), ("out", "s1", "W1", 60, "sales"), ("return", "unknown", 10, "W1")],
            [R(-4500), ("out", "s1", "W1", 60, "sales"), ("return", "s1", 61, "W1")]):
    try:
        replay(bad)
    except (KeyError, AssertionError):
        print("PASS K5c-1t unlinked or excess return refused")
    else:
        raise SystemExit("FAIL K5c-1t unlinked or excess return accepted")

E2 = [("open", "W1", 50), R(-4500), ("out", "s1", "W1", 80, "sales"), ("out", "i1", "W1", 20, "mo_b")]
r2 = replay(E2)
check("K5c-2 mixed with opening: inventory", r2["bin:W1"], "-12.86")
check("K5c-2 COGS", r2["sales"], "-25.71")
check("K5c-2 MO-B stage WIP", r2["mo_b"], "-6.43")
oracle_check("K5c-2 oracle", E2)
E2b = [("open", "W1", 50), ("out", "i0", "W1", 20, "mo_b"), R(-4500), ("out", "s1", "W1", 80, "sales")]
r2b = replay(E2b)
check("K5c-2b MO-B issue before the receipt", r2b.get("mo_b", D(0)), "0.00")
check("K5c-2b COGS", r2b["sales"], "-30.00")
check("K5c-2b inventory (40 of 120)", r2b["bin:W1"], "-15.00")
oracle_check("K5c-2b oracle", E2b)
E3 = [("open", "W1", 50), R(-4500), ("out", "s1", "W1", 80, "sales"), ("xfer", "W1", 10, "W2"), ("out", "i1", "W1", 20, "mo_b")]
r3 = replay(E3)
check("K5c-3 transfer: W1 (30 left)", r3["bin:W1"], "-9.64")
check("K5c-3 transfer: W2 (10)", r3["bin:W2"], "-3.22")
check("K5c-3 COGS", r3["sales"], "-25.71")
check("K5c-3 MO-B", r3["mo_b"], "-6.43")
oracle_check("K5c-3 oracle", E3)
# Owner's test (review 3): transfer of 10 to W2 BEFORE the receipt. Revision 2 code raised KeyError('W1'); now W2 takes 0.
E3b = [("open", "W1", 50), ("xfer", "W1", 10, "W2"), R(-4500), ("out", "s1", "W1", 60, "sales")]
r3b = replay(E3b)
check("K5c-3b transfer before the receipt: W2", r3b.get("bin:W2", D(0)), "0.00")
check("K5c-3b COGS (60 of 130)", r3b["sales"], "-20.77")
check("K5c-3b W1 (70 of 130)", r3b["bin:W1"], "-24.23")
oracle_check("K5c-3b oracle", E3b)
E4 = [("open", "W1", 50), R(-4500), ("out", "s1", "W1", 80, "sales"), ("return", "s1", 10, "W1"), ("out", "i1", "W1", 20, "mo_b")]
r4 = replay(E4)
check("K5c-4 return of 10 (of post-receipt sale s1): inventory", r4["bin:W1"], "-16.07")
check("K5c-4 COGS", r4["sales"], "-22.50")
check("K5c-4 MO-B", r4["mo_b"], "-6.43")
oracle_check("K5c-4 oracle", E4)
E5 = [("open", "W1", 50), R(4500), ("out", "s1", "W1", 80, "sales"), ("out", "i1", "W1", 20, "mo_b")]
r5 = replay(E5)
check("K5c-5 positive D: inventory", r5["bin:W1"], "12.86")
check("K5c-5 positive D: COGS", r5["sales"], "25.71")
check("K5c-5 positive D: MO-B", r5["mo_b"], "6.43")
oracle_check("K5c-5 oracle", E5)

# K5c-6 (owner review 3): two provisional receipts at different prices, positive and negative D, a sale between them, a transfer,
# a return of a sale made BETWEEN the receipts, and an MO issue from the transfer bin. Both rates provisional 18.50.
#   R1: 100 units, actual 18.80 -> D = +30.00.  R2: 60 units, actual 18.10 -> D = -24.00.
E6 = [("open", "W1", 40),
      ("receipt", "R1", "W1", 100, 3000),
      ("out", "s1", "W1", 70, "sales"),          # between the receipts: takes R1 share only
      ("xfer", "W1", 30, "W2"),
      ("receipt", "R2", "W1", 60, -2400),
      ("out", "s2", "W1", 50, "sales"),          # after both
      ("return", "s1", 20, "W1"),                # linked to s1: brings back R1 share only, R2 share 0
      ("out", "i1", "W2", 25, "mo_c")]
t6, p6, x6 = replay(E6, detail=True)
oracle_check("K5c-6 oracle (two receipts)", E6)
check("K5c-6 R1 sales (s1 70 -> 15.00, s2 50 -> 4.29, return 20 of s1 -> -4.29)", p6["R1"]["sales"], "15.00")
check("K5c-6 R1 W1", p6["R1"]["bin:W1"], "8.57")
check("K5c-6 R1 W2", p6["R1"]["bin:W2"], "1.07")
check("K5c-6 R1 MO-C", p6["R1"]["mo_c"], "5.36")
check("K5c-6 R1 total", sum(p6["R1"].values()), "30.00")
check("K5c-6 R2 sales", p6["R2"]["sales"], "-12.00")
check("K5c-6 R2 W1", p6["R2"]["bin:W1"], "-12.00")
check("K5c-6 R2 W2 (transfer before R2)", p6["R2"].get("bin:W2", D(0)), "0.00")
check("K5c-6 R2 MO-C (issued from W2)", p6["R2"].get("mo_c", D(0)), "0.00")
check("K5c-6 R2 total", sum(p6["R2"].values()), "-24.00")
check("K5c-6 net sales", t6["sales"], "3.00")
check("K5c-6 net W1", t6["bin:W1"], "-3.43")
check("K5c-6 net W2", t6["bin:W2"], "1.07")
check("K5c-6 net MO-C", t6["mo_c"], "5.36")
check("K5c-6 net total", sum(t6.values()), "6.00")

# K9 — unbuild (owner request 2026-12-04; review 5 the same day). MO produced 1,000 cartons. Pinned BOM snapshot (206): PP net 9.0 kg per carton
# with scrap_factor 5% (snapshot qty_per_unit = 9.45 gross), packing carton 1, inner bag 1. Net actual issue (207, after returns): PP 9,500 kg =
# 15,200.00 (1.60/kg; 50 kg over plan, a C7 variance), cartons 1,000 = 1,000.00, bags 1,000 = 500.00; conversion 3,300.00. FG 20.00/carton.
mo_mat = {"pp": (D(9500), D("15200")), "carton": (D(1000), D("1000")), "bag": (D(1000), D("500"))}
mo_total = sum(v for _, v in mo_mat.values()) + D(3300)
check("K9 MO total", mo_total, "20000.00")
check("K9 FG unit cost", mo_total / 1000, "20.00")
fg_out = D(100) * D(20)                                   # FG bin moving average x qty unbuilt (H4: value at posting, bin AVCO)
check("K9 FG credited (100 cartons)", fg_out, "2000.00")
unit = {k: v / q for k, (q, v) in mo_mat.items()}        # original net issue cost per unit of each component
snap = {"pp": (D("9.45"), D(5)), "carton": (D(1), D(0)), "bag": (D(1), D(0))}   # qty_per_unit (gross), scrap_factor %


def recoverable_per_unit(line, good_units=D(1000)):
    """Review 5: planned scrap is never recoverable. Per FG unit = min(embodied net qty = snapshot gross / (1 + scrap%), actual net issue per
    good unit). Over-consumption (C7) and planned scrap stay in the unbuild loss."""
    gross, sf = snap[line]
    return min(gross / (1 + sf / 100), mo_mat[line][0] / good_units)


check("K9 PP recoverable per carton (9.45 / 1.05, not 9.50)", recoverable_per_unit("pp"), "9.00")
check("K9 favorable consumption caps at actual (8,800 kg issued)",
      min(snap["pp"][0] / D("1.05"), D(8800) / D(1000)), "8.80")


def recover(lines, fg_value):
    """lines: [(name, qty, unit_value)] with any decimal qty/price. Review 6: exact Fractions until the single final split, never a per-line
    truncation first. Exact line values v_i (cents); total T. Target = FG value out if T exceeds it (cap, no gain), else T rounded half-up to
    the halala; the target is split over the lines by largest remainder in proportion to v_i. Loss = FG value - recovered."""
    F = rc.F
    exact = [F(str(q)) * F(str(u)) * 100 for _, q, u in lines]
    tot = sum(exact, F(0))
    fg_cents = F(str(fg_value)) * 100
    assert fg_cents.denominator == 1
    if tot > fg_cents:
        target = int(fg_cents)
    else:
        target = int(r(D(tot.numerator) / D(tot.denominator) / 100) * 100)
    ex = [v * target / tot if tot else F(0) for v in exact]
    vals = [D(c) / 100 for c in rc.largest_remainder(target, ex)]
    return dict(zip([n for n, _, _ in lines], vals)), fg_value - sum(vals)


# Review 6 (owner): decimal quantities. 100.125 kg + 40.125 kg at 1.50 = 150.1875 + 60.1875 = 210.375 > 185.00. Revision 5 truncated each
# line to whole halalas before the split and failed inside largest_remainder; now exact to the final split.
dq, dl = recover([("m1", D("100.125"), D("1.50")), ("m2", D("40.125"), D("1.50"))], D(185))
check("K9-0 decimals, capped: m1 (150.1875 x 185 / 210.375)", dq["m1"], "132.07")
check("K9-0 decimals, capped: m2", dq["m2"], "52.93")
check("K9-0 decimals, capped: loss", dl, "0.00")
dq2, dl2 = recover([("m1", D("100.125"), D("1.50")), ("m2", D("40.125"), D("1.50"))], D(250))
check("K9-0 decimals, uncapped: total 210.375 -> 210.38", dq2["m1"] + dq2["m2"], "210.38")
check("K9-0 decimals, uncapped: m1", dq2["m1"], "150.19")
check("K9-0 decimals, uncapped: m2", dq2["m2"], "60.19")
check("K9-0 decimals, uncapped: loss", dl2, "39.62")
dq3, dl3 = recover([("pp", D("333.333"), D("1.6025")), ("bag", D("7.5"), D("0.4999")), ("scrap", D("12.75"), D(0))], D("400.01"))
check("K9-0 three decimal lines, capped at 400.01", sum(dq3.values()), "400.01")
check("K9-0 three decimal lines, scrap at 0 stays 0", dq3["scrap"], "0.00")
dq4, dl4 = recover([("pp", D("333.333"), D("1.6025")), ("bag", D("7.5"), D("0.4999")), ("scrap", D("12.75"), D(0))], D(600))
check("K9-0 three decimal lines, uncapped: 537.9153825 -> 537.92", sum(dq4.values()), "537.92")
check("K9-0 three decimal lines, uncapped: loss", dl4, "62.08")


# K9-1 matching recovery: the recoverable quantity, not the issued one: PP 100 x 9.0 = 900 kg (not 950).
m, loss_m = recover([("pp", 100 * recoverable_per_unit("pp"), unit["pp"]), ("carton", D(100), unit["carton"]),
                     ("bag", D(100), unit["bag"])], fg_out)
check("K9-1 matching: PP 900 kg", m["pp"], "1440.00")
check("K9-1 matching: cartons 100", m["carton"], "100.00")
check("K9-1 matching: bags 100", m["bag"], "50.00")
check("K9-1 matching: unbuild loss", loss_m, "410.00")
check("K9-1 loss = conversion 330 + planned scrap and over-use 50 kg x 1.60", D(330) + D(50) * unit["pp"], "410.00")
# K9-2 actual recovery: PP 880 kg, cartons 85, bags 90, 20 kg plastic to the scrap location at 0.00.
a, loss_a = recover([("pp", D(880), unit["pp"]), ("carton", D(85), unit["carton"]), ("bag", D(90), unit["bag"]),
                     ("scrap", D(20), D(0))], fg_out)
check("K9-2 actual: PP 880 kg", a["pp"], "1408.00")
check("K9-2 actual: cartons 85", a["carton"], "85.00")
check("K9-2 actual: bags 90", a["bag"], "45.00")
check("K9-2 actual: scrap 20 kg", a["scrap"], "0.00")
check("K9-2 actual: unbuild loss", loss_a, "462.00")
check("K9-2 loss = 330 + 80 + physical 52", D(330) + D(80) + (D(20) * unit["pp"] + D(15) * unit["carton"] + D(10) * unit["bag"]), "462.00")
# K9-3 recycle: the cartons become PP regrind (a different item) at an approved recovery price 1.10/kg, mass ratio 1:1 to PP, so at most 900 kg.
c, loss_c = recover([("regrind", D(880), D("1.10")), ("carton", D(85), unit["carton"]), ("scrap", D(20), D(0))], fg_out)
check("K9-3 recycle: regrind 880 kg", c["regrind"], "968.00")
check("K9-3 recycle: cartons 85", c["carton"], "85.00")
check("K9-3 recycle: unbuild loss", loss_c, "947.00")
# K9-4 cap: the FG bin holds older cheaper stock, moving average 15.00, so 100 cartons leave at 1,500.00 < matching value 1,590.00.
k, loss_k = recover([("pp", D(900), unit["pp"]), ("carton", D(100), unit["carton"]), ("bag", D(100), unit["bag"])], D(1500))
check("K9-4 cap: PP", k["pp"], "1358.49")
check("K9-4 cap: cartons", k["carton"], "94.34")
check("K9-4 cap: bags", k["bag"], "47.17")
check("K9-4 cap: loss", loss_k, "0.00")


# K9-7 (review 5) recoverable-quantity guard across partial, repeated unbuilds of the same MO.
class UnbuildLedger:
    """Per document: each line <= units x recoverable per unit (unused capacity of an earlier document does NOT carry over: what was not
    recovered then is physically gone). Across documents: units <= received - already unbuilt."""
    def __init__(self, received):
        self.received, self.units, self.recovered = D(received), D(0), {}

    def post(self, units, lines):
        units = D(units)
        if self.units + units > self.received:
            return "MFG_UNBUILD_QTY_EXCEEDS_AVAILABLE"
        for line, qty in lines.items():
            if D(qty) > units * recoverable_per_unit(line):
                return "MFG_UNBUILD_RECOVERY_EXCEEDS_RECOVERABLE"
        self.units += units
        for line, qty in lines.items():
            self.recovered[line] = self.recovered.get(line, D(0)) + D(qty)
        return "OK"


def expect(label, got, want):
    if got != want:
        raise SystemExit(f"FAIL {label}: got {got} want {want}")
    print(f"PASS {label}: {got}")


L = UnbuildLedger(1000)
expect("K9-7 first 100: PP 920 kg (> 900) refused", L.post(100, {"pp": 920}), "MFG_UNBUILD_RECOVERY_EXCEEDS_RECOVERABLE")
expect("K9-7 first 100: PP 880 kg", L.post(100, {"pp": 880, "carton": 85}), "OK")
expect("K9-7 second 50: PP 470 kg refused (cap 450; 20 kg not carried over)", L.post(50, {"pp": 470}), "MFG_UNBUILD_RECOVERY_EXCEEDS_RECOVERABLE")
expect("K9-7 second 50: PP 450 kg", L.post(50, {"pp": 450, "carton": 50}), "OK")
expect("K9-7 third 850", L.post(850, {"pp": 7650, "carton": 850}), "OK")
expect("K9-7 fourth 1 refused (1,000 of 1,000 unbuilt)", L.post(1, {"pp": 9}), "MFG_UNBUILD_QTY_EXCEEDS_AVAILABLE")
check("K9-7 cumulative PP recovered", L.recovered["pp"], "8980.00")
check("K9-7 cumulative PP <= 1,000 x 9.0", D(1000) * recoverable_per_unit("pp"), "9000.00")
check("K9-7 cumulative cartons", L.recovered["carton"], "985.00")

# K9-6 unlinked unbuild (opening stock, exceptional approval): no MO consumption, so every line at an approved recovery price; composition and
# recoverable quantity from the BOM version effective on the unbuild date (net 9.0 kg PP per carton -> at most 450 kg for 50 cartons).
u, loss_u = recover([("regrind", D(440), D("1.10")), ("carton", D(45), D("1.00")), ("scrap", D(10), D(0))], D(50) * D(18))
check("K9-6 unlinked: FG credited", D(50) * D(18), "900.00")
check("K9-6 unlinked: regrind 440 kg", u["regrind"], "484.00")
check("K9-6 unlinked: cartons 45", u["carton"], "45.00")
check("K9-6 unlinked: unbuild loss", loss_u, "371.00")

# K9-5 unbuild before the provisional true-up (K5). In the replay the unbuild is an outgoing event of the FG bin and takes share s of the
# receipt's D. Review 5: s is NOT simply booked to the loss. The cap is re-evaluated at the true-up on the actual FG value out:
#   final recovered = recover(uncapped lines, provisional out + s); per-line delta = final - recovered at the unbuild; loss delta = s - sum(delta).
# Each recovered line's delta is a new D attached to the unbuild's receipt into that line's bin, replayed (K5-4) through whatever happened to the
# recovered material since (issued to another MO, sold, transferred, returned). So the loss never goes below 0 and nothing is dropped.
E9 = [R(-4500), ("out", "s1", "W1", 60, "sales"), ("out", "u1", "W1", 10, "unbuild")]
r9 = replay(E9)
check("K9-5 FG replay: COGS", r9["sales"], "-30.00")
check("K9-5 FG replay: unbuild share s", r9["unbuild"], "-5.00")
check("K9-5 FG replay: FG W1 (20 left)", r9["bin:W1"], "-10.00")
oracle_check("K9-5 oracle", E9)
E9b = [("open", "W1", 50), ("out", "u0", "W1", 10, "unbuild"), R(-4500), ("out", "s1", "W1", 60, "sales")]
check("K9-5b unbuild of opening stock before the receipt", replay(E9b).get("unbuild", D(0)), "0.00")
oracle_check("K9-5b oracle", E9b)


def unbuild_trueup(lines, prov_out, s):
    """Returns (per-line delta, loss before, loss after)."""
    before, loss0 = recover(lines, prov_out)
    after, loss1 = recover(lines, prov_out + s)
    return {k: after[k] - before[k] for k in before}, loss0, loss1


# Owner's case (review 5): provisional FG out 185.00 (10 units at 18.50); recoverable PP 100 kg x 1.50 + cartons 40 x 1.00 = 190.00; capped to
# 185.00, loss 0.00; actual 18.00 -> FG out 180.00, s = -5.00. Revision 4 put -5.00 on the loss (a gain): rejected.
lines5 = [("pp", D(100), D("1.50")), ("carton", D(40), D(1))]
v5, l5 = recover(lines5, D(185))
check("K9-5c at unbuild: PP (capped)", v5["pp"], "146.05")
check("K9-5c at unbuild: cartons (capped)", v5["carton"], "38.95")
check("K9-5c at unbuild: loss", l5, "0.00")
check("K9-5c revision 4 rule (rejected): loss after true-up", l5 + D(-5), "-5.00")
d5, _, l5b = unbuild_trueup(lines5, D(185), D(-5))
check("K9-5c true-up: PP delta", d5["pp"], "-3.94")
check("K9-5c true-up: cartons delta", d5["carton"], "-1.06")
check("K9-5c true-up: loss stays", l5b, "0.00")
check("K9-5c true-up: deltas + loss delta = s", d5["pp"] + d5["carton"] + (l5b - l5), "-5.00")
# Follow-through: the 100 kg PP went into RM-PP holding 400 kg; 250 kg then issued to MO-X before the true-up; the 40 cartons went into PK
# (empty) and 10 were issued to MO-Y. Each line delta is replayed from the unbuild's receipt into its bin.
E5c = [("open", "RM-PP", 400), ("receipt", "U-PP", "RM-PP", 100, int(d5["pp"] * 100)), ("out", "i1", "RM-PP", 250, "mo_x"),
       ("receipt", "U-CT", "PK", 40, int(d5["carton"] * 100)), ("out", "i2", "PK", 10, "mo_y")]
t5c, p5c, _ = replay(E5c, detail=True)
oracle_check("K9-5c follow-through oracle", E5c)
check("K9-5c follow-through: MO-X WIP (250 of 500)", p5c["U-PP"]["mo_x"], "-1.97")
check("K9-5c follow-through: RM-PP (250 left)", p5c["U-PP"]["bin:RM-PP"], "-1.97")
check("K9-5c follow-through: MO-Y WIP (10 of 40; tie 0.265 to the earlier key)", p5c["U-CT"]["mo_y"], "-0.26")
check("K9-5c follow-through: PK (30 left)", p5c["U-CT"]["bin:PK"], "-0.80")
check("K9-5c follow-through total = s", sum(t5c.values()), "-5.00")
# Positive differences: actual 18.80 (s = +3.00): the cap still binds at 188.00, recovered rises by 3.00, loss stays 0.00.
d6, _, l6 = unbuild_trueup(lines5, D(185), D(3))
check("K9-5d s=+3: recovered delta", d6["pp"] + d6["carton"], "3.00")
check("K9-5d s=+3: loss", l6, "0.00")
# actual 19.50 (s = +10.00): FG out 195.00 > 190.00, the cap stops binding: recovered +5.00 to its uncapped 190.00, loss 5.00.
d7, _, l7 = unbuild_trueup(lines5, D(185), D(10))
check("K9-5e s=+10: PP delta to uncapped 150.00", d7["pp"], "3.95")
check("K9-5e s=+10: cartons delta to uncapped 40.00", d7["carton"], "1.05")
check("K9-5e s=+10: loss", l7, "5.00")
# No cap at the unbuild (K9-2 shape, loss 462.00) and s = -5.00: recovered values unchanged, loss 457.00 (still >= 0).
d8, l8a, l8 = unbuild_trueup([("pp", D(880), unit["pp"]), ("carton", D(85), unit["carton"]), ("bag", D(90), unit["bag"])], fg_out, D(-5))
check("K9-5f uncapped: recovered delta", sum(d8.values()), "0.00")
check("K9-5f uncapped: loss 462 -> 457", l8, "457.00")
# A drop below the uncapped recovered value converts the loss into a cap: loss 462.00, s = -500.00 -> FG out 1,500 < 1,538 recovered.
d9, _, l9 = unbuild_trueup([("pp", D(880), unit["pp"]), ("carton", D(85), unit["carton"]), ("bag", D(90), unit["bag"])], fg_out, D(-500))
check("K9-5g large drop: recovered delta", sum(d9.values()), "-38.00")
check("K9-5g large drop: loss", l9, "0.00")

# K9-8 (review 6): several true-ups hit one unbuild document (its FG units came from bins carrying D of two provisional receipts, or the same
# receipt's true-up is followed by a second one). Each true-up starts from the CURRENT state of the document, never from the unbuild moment:
#   cumulative s = sum of all applied shares; target recovered = recover(uncapped lines, provisional out + cumulative s);
#   entry = target - currently recorded (per line and loss). The final state depends only on the cumulative s, so any order ends equal, and the
#   per-line entries telescope (sum of entries = final - initial, no rounding drift). Each true-up is keyed (true-up event, unbuild document):
#   the same key again posts nothing; the same key with another s is refused.
class UnbuildDoc:
    def __init__(self, lines, prov_out):
        self.lines, self.prov_out = lines, D(prov_out)
        self.rec, self.loss = recover(lines, self.prov_out)
        self.initial = (dict(self.rec), self.loss)
        self.applied, self.entries = {}, []

    def trueup(self, key, s):
        s = D(s)
        if key in self.applied:
            return "REPLAY_NO_ENTRY" if self.applied[key] == s else "MFG_UNBUILD_TRUEUP_KEY_CONFLICT"
        self.applied[key] = s
        target, loss = recover(self.lines, self.prov_out + sum(self.applied.values()))
        entry = {k: target[k] - self.rec[k] for k in target}
        entry["loss"] = loss - self.loss
        self.entries.append((key, entry))
        self.rec, self.loss = target, loss
        assert self.loss >= 0
        return entry


# Owner's case: FG out provisional 185.00, recovered 183.00 (uncapped), loss 2.00; true-up A s = -4.00, true-up B s = -4.00.
lines8 = [("pp", D(100), D("1.50")), ("carton", D(33), D(1))]          # 150.00 + 33.00 = 183.00
for order in (("A", "B"), ("B", "A")):
    doc = UnbuildDoc(lines8, 185)
    sv = {"A": -4, "B": -4}
    for key in order:
        doc.trueup(key, sv[key])
    tag = "".join(order)
    check(f"K9-8 owner case {tag}: FG actual", doc.prov_out + sum(doc.applied.values()), "177.00")
    check(f"K9-8 owner case {tag}: recovered final", sum(doc.rec.values()), "177.00")
    check(f"K9-8 owner case {tag}: loss final", doc.loss, "0.00")
    check(f"K9-8 owner case {tag}: Σ entries = final - initial (recovered)",
          sum(sum(v for k, v in e.items() if k != "loss") for _, e in doc.entries), str(D(177) - D(183)))
    check(f"K9-8 owner case {tag}: Σ entries + loss entries = Σ s",
          sum(sum(e.values()) for _, e in doc.entries), "-8.00")
doc = UnbuildDoc(lines8, 185)
e1 = doc.trueup("A", -4)
check("K9-8 first true-up: recovered entry (loss 2.00 absorbs first)", e1["pp"] + e1["carton"], "-2.00")
check("K9-8 first true-up: loss entry", e1["loss"], "-2.00")
e2 = doc.trueup("B", -4)
check("K9-8 second true-up starts from 181.00: recovered entry", e2["pp"] + e2["carton"], "-4.00")
check("K9-8 second true-up: loss entry", e2["loss"], "0.00")
expect("K9-8 same key replayed: no entry", doc.trueup("B", -4), "REPLAY_NO_ENTRY")
expect("K9-8 same key, other amount: refused", doc.trueup("B", -3), "MFG_UNBUILD_TRUEUP_KEY_CONFLICT")
check("K9-8 entries posted once each", D(len(doc.entries)), "2")
# Mixed signs, both orders: A = -4.00, B = +5.00 -> cumulative +1.00 -> FG 186.00 >= 183.00 -> recovered 183.00, loss 3.00.
finals = []
for order in (("A", "B"), ("B", "A")):
    doc = UnbuildDoc(lines8, 185)
    sv = {"A": -4, "B": 5}
    path = []
    for key in order:
        doc.trueup(key, sv[key])
        path.append((sum(doc.rec.values()), doc.loss))
    tag = "".join(order)
    check(f"K9-8 mixed {tag}: recovered final", sum(doc.rec.values()), "183.00")
    check(f"K9-8 mixed {tag}: loss final", doc.loss, "3.00")
    check(f"K9-8 mixed {tag}: loss after the first true-up (never negative)", path[0][1], "0.00" if tag == "AB" else "7.00")
    finals.append((dict(doc.rec), doc.loss))
check("K9-8 mixed: both orders end per line equal", D(int(finals[0] == finals[1])), "1")
# Mixed signs crossing the cap with decimals, both orders, compared per line: 100.125 kg + 40.125 kg at 1.50 (210.375), FG 205.00,
# A = -30.00, B = +12.34 -> FG 187.34 (capped).
dec = [("m1", D("100.125"), D("1.50")), ("m2", D("40.125"), D("1.50"))]
ends = []
for order in (("A", "B"), ("B", "A")):
    doc = UnbuildDoc(dec, 205)
    sv = {"A": D("-30"), "B": D("12.34")}
    for key in order:
        doc.trueup(key, sv[key])
    ends.append((dict(doc.rec), doc.loss))
    check(f"K9-8 decimal mixed {''.join(order)}: recovered = FG 187.34 (cap)", sum(doc.rec.values()), "187.34")
    check(f"K9-8 decimal mixed {''.join(order)}: Σ all entries = Σ s",
          sum(sum(e.values()) for _, e in doc.entries), "-17.66")
check("K9-8 decimal mixed: m1 equal in both orders", ends[0][0]["m1"], str(ends[1][0]["m1"]))
check("K9-8 decimal mixed: m2 equal in both orders", ends[0][0]["m2"], str(ends[1][0]["m2"]))
check("K9-8 decimal mixed: equal to a single true-up of the sum", ends[0][0]["m1"], str(recover(dec, D("187.34"))[0]["m1"]))

# K9-9 (review 7): cumulative allocation at destination level too. When a recovered line receives several true-up entries, rounding each
# entry's replay on its own can leave the halalas on different destinations depending on the order. Rule: at every true-up, the line's
# CUMULATIVE delta (recorded now - recorded at the unbuild) is replayed exactly and rounded once; the posting per destination is that target
# minus what was already posted there. Final destination amounts then depend only on the cumulative delta.
def follow_line(events_after_unbuild, line_bin, qty, cum_cents):
    ev = [("receipt", "UL", line_bin, qty, cum_cents)] + events_after_unbuild
    return replay(ev) if cum_cents else {}


class UnbuildDocTracked(UnbuildDoc):
    def __init__(self, lines, prov_out, line_bins, after):
        super().__init__(lines, prov_out)
        self.line_bins, self.after = line_bins, after          # line -> (bin, qty); line -> events after the unbuild
        self.posted = {k: {} for k in line_bins}               # line -> destination -> amount posted so far
        self.dest_entries = []

    def trueup(self, key, s):
        e = super().trueup(key, s)
        if not isinstance(e, dict):
            return e
        for line, (b, q) in self.line_bins.items():
            cum = int((self.rec[line] - self.initial[0][line]) * 100)
            target = follow_line(self.after[line], b, q, cum)
            done = self.posted[line]
            post = {d: target.get(d, D(0)) - done.get(d, D(0)) for d in set(target) | set(done)}
            post = {d: v for d, v in post.items() if v}
            for d, v in post.items():
                done[d] = done.get(d, D(0)) + v
            self.dest_entries.append((key, line, post))
        return e


def naive_follow(doc_entries, line_bins, after):
    """Revision 6 behaviour (rejected): each entry replayed and rounded on its own, then summed."""
    out = {}
    for _, e in doc_entries:
        for line, (b, q) in line_bins.items():
            for d, v in follow_line(after[line], b, q, int(e[line] * 100)).items():
                out[d] = out.get(d, D(0)) + v
    return out


# Owner's case: FG provisional 185.00; one recovered line 100 kg x 1.8501 = 185.01 > 185.00 (capped to 185.00); half of it sold after the
# unbuild; true-ups -0.01 and +0.02 in both orders. Document state: 185.00 -> 184.99 -> 185.01, or 185.00 -> 185.00 -> 185.01.
lines9 = [("pp", D(100), D("1.8501"))]
bins9 = {"pp": ("RM-PP", 100)}
after9 = {"pp": [("out", "s9", "RM-PP", 50, "sales")]}
res, naive = {}, {}
for order in (("A", "B"), ("B", "A")):
    doc = UnbuildDocTracked(lines9, 185, bins9, after9)
    sv = {"A": D("-0.01"), "B": D("0.02")}
    for key in order:
        doc.trueup(key, sv[key])
    tag = "".join(order)
    check(f"K9-9 {tag}: document recovered final", sum(doc.rec.values()), "185.01")
    res[tag] = dict(doc.posted["pp"])
    naive[tag] = naive_follow(doc.entries, bins9, after9)
    check(f"K9-9 {tag}: Σ destination postings = cumulative line delta", sum(res[tag].values()), "0.01")
check("K9-9 naive per-entry rounding differs by order (rejected): RM-PP",
      D(int(naive["AB"].get("bin:RM-PP", D(0)) != naive["BA"].get("bin:RM-PP", D(0)))), "1")
check("K9-9 cumulative: RM-PP equal in both orders", res["AB"].get("bin:RM-PP", D(0)), str(res["BA"].get("bin:RM-PP", D(0))))
check("K9-9 cumulative: COGS equal in both orders", res["AB"].get("sales", D(0)), str(res["BA"].get("sales", D(0))))
check("K9-9 cumulative = one replay of +0.01 (tie to the earlier key)", res["AB"].get("bin:RM-PP", D(0)), "0.01")
check("K9-9 cumulative: COGS", res["AB"].get("sales", D(0)), "0.00")
# Three true-ups in all six orders with two lines and a transfer: final destination postings identical.
from itertools import permutations
lines10 = [("m1", D("100.125"), D("1.50")), ("m2", D("40.125"), D("1.50"))]
bins10 = {"m1": ("W-A", 100125), "m2": ("W-B", 40125)}         # quantities in grams for the replay
after10 = {"m1": [("in", "W-A", 7000), ("out", "x1", "W-A", 33300, "mo_z")],
           "m2": [("xfer", "W-B", 10000, "W-C"), ("out", "x2", "W-B", 12500, "sales")]}
sv10 = {"A": D("-30"), "B": D("12.34"), "C": D("-0.07")}
finals10 = set()
for order in permutations("ABC"):
    doc = UnbuildDocTracked(lines10, 205, bins10, after10)
    for key in order:
        doc.trueup(key, sv10[key])
    finals10.add(tuple(sorted((ln, d, v) for ln, m in doc.posted.items() for d, v in m.items())))
check("K9-9 three true-ups, six orders: one final destination allocation", D(len(finals10)), "1")

# K2 date reconciliation (owner review): provisional FG receipts dated in November, November calc posted on 8 December.
# Entries touching an inventory account take their SLE date; the true-up revalues stock on 8 December, so at 30 November
# FG GL = FG subledger (provisional), and WIP GL differs from the 209 subledger by exactly the undated-yet true-up.
wip_gl_nov30 = D(1646) - D(26) - D(1665)
check("K2 WIP GL at 30 Nov (over-relieved by provisional)", wip_gl_nov30, "-45.00")
check("K2 reconciling item listed for 30 Nov", D(0) - wip_gl_nov30, "45.00")

# K8 — incremental stage rows sum once.
check("K8 sum of incremental rows", s1_in + s2_own, "1646.00")
check("K8 wrong sum of cumulative rows", s1_in + fg, "2920.00")

print("ALL PASS")
