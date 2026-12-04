"""Numeric examples of the Group E / #230 decision paper (docs/db/GROUP_E_230_DECISION_PAPER.md).

Run: python3 -I docs/db/group-e-230/examples_e_230.py  (revision 1: EH1 via the contract reference calculator)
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

# K5c true-up replay (revision 2, owner review 2026-12-04): moving average is linear in value, so the true-up D of a provisional
# receipt is exactly what re-running the per-bin moving average with the actual value would change. D attaches to the receiving bin
# at the receipt and then moves with every later event: an issue of x from a bin holding Q takes x/Q of that bin's open D; a transfer
# carries its share into the destination bin; a customer return brings back the share its quantity took; events BEFORE the receipt
# take nothing. Exact fractions, then largest remainder to the halala over all destinations.
def replay(d_cents, receipt_bin, events):
    """events: ('open'|'in', bin, qty) | ('out', bin, qty, dest) | ('xfer', src, qty, dst) | ('return', dest_from, qty, bin)
    in time order; exactly one ('receipt', bin, qty) marks the provisional receipt."""
    F = rc.F
    q, open_d, dest, taken = {}, {}, {}, {}
    seen = False
    for ev in events:
        kind = ev[0]
        if kind in ("open", "in"):
            q[ev[1]] = q.get(ev[1], 0) + ev[2]
        elif kind == "receipt":
            q[ev[1]] = q.get(ev[1], 0) + ev[2]
            open_d[ev[1]] = open_d.get(ev[1], F(0)) + F(d_cents)
            seen = True
        elif kind == "out":
            _, b, x, to = ev
            share = open_d.get(b, F(0)) * x / q[b] if q[b] else F(0)
            open_d[b] = open_d.get(b, F(0)) - share
            q[b] -= x
            dest[to] = dest.get(to, F(0)) + share
            taken[to] = taken.get(to, 0) + x
        elif kind == "xfer":
            _, b, x, to = ev
            share = open_d.get(b, F(0)) * x / q[b] if q[b] else F(0)
            open_d[b] -= share
            q[b] -= x
            q[to] = q.get(to, 0) + x
            open_d[to] = open_d.get(to, F(0)) + share
        elif kind == "return":
            _, frm, x, b = ev
            share = dest[frm] * x / taken[frm]
            dest[frm] -= share
            taken[frm] -= x
            q[b] += x
            open_d[b] = open_d.get(b, F(0)) + share
    assert seen
    parts = [("bin:" + k, v) for k, v in sorted(open_d.items())] + sorted(dest.items())
    total = sum(v for _, v in parts)
    assert total == d_cents
    sign = -1 if d_cents < 0 else 1
    vals = rc.largest_remainder(abs(d_cents), [abs(v) for _, v in parts])
    return {k: D(sign * v) / 100 for (k, _), v in zip(parts, vals)}


r0 = replay(-4500, "W1", [("receipt", "W1", 90), ("out", "W1", 60, "sales")])
check("K5c-0 no opening, 60 sold: COGS", r0["sales"], "-30.00")
check("K5c-0 no opening, 30 left: inventory", r0["bin:W1"], "-15.00")
# Owner's test: 50 opening units all sold BEFORE the receipt carry nothing.
r1 = replay(-4500, "W1", [("open", "W1", 50), ("out", "W1", 50, "sales_before"), ("receipt", "W1", 90), ("out", "W1", 60, "sales")])
check("K5c-1 sales before the receipt", r1.get("sales_before", D(0)), "0.00")
check("K5c-1 sales after the receipt", r1["sales"], "-30.00")
check("K5c-1 inventory", r1["bin:W1"], "-15.00")
# The quantity-base method of revision 1 would have charged 35.36 to sales including the 50 sold before the receipt.
check("K5c-1 revision-1 method (rejected)", D(-4500) * (50 + 60) / (50 + 90) / 100, "-35.36")
r1b = replay(-4500, "W1", [("receipt", "W1", 90), ("out", "W1", 90, "sales")])
check("K5c-1b all sold before true-up", r1b["sales"], "-45.00")
r2 = replay(-4500, "W1", [("open", "W1", 50), ("receipt", "W1", 90), ("out", "W1", 80, "sales"), ("out", "W1", 20, "mo_b")])
check("K5c-2 mixed with opening: inventory", r2["bin:W1"], "-12.86")
check("K5c-2 COGS", r2["sales"], "-25.71")
check("K5c-2 MO-B stage WIP", r2["mo_b"], "-6.43")
r2b = replay(-4500, "W1", [("open", "W1", 50), ("out", "W1", 20, "mo_b"), ("receipt", "W1", 90), ("out", "W1", 80, "sales")])
check("K5c-2b MO-B issue before the receipt", r2b.get("mo_b", D(0)), "0.00")
check("K5c-2b COGS", r2b["sales"], "-30.00")
check("K5c-2b inventory (40 of 120)", r2b["bin:W1"], "-15.00")
r3 = replay(-4500, "W1", [("open", "W1", 50), ("receipt", "W1", 90), ("out", "W1", 80, "sales"),
                          ("xfer", "W1", 10, "W2"), ("out", "W1", 20, "mo_b")])
check("K5c-3 transfer: W1 (30 left)", r3["bin:W1"], "-9.64")
check("K5c-3 transfer: W2 (10)", r3["bin:W2"], "-3.22")
check("K5c-3 COGS", r3["sales"], "-25.71")
check("K5c-3 MO-B", r3["mo_b"], "-6.43")
r4 = replay(-4500, "W1", [("open", "W1", 50), ("receipt", "W1", 90), ("out", "W1", 80, "sales"),
                          ("return", "sales", 10, "W1"), ("out", "W1", 20, "mo_b")])
check("K5c-4 return of 10: inventory", r4["bin:W1"], "-16.07")
check("K5c-4 return of 10: COGS", r4["sales"], "-22.50")
check("K5c-4 return of 10: MO-B", r4["mo_b"], "-6.43")
r5 = replay(4500, "W1", [("open", "W1", 50), ("receipt", "W1", 90), ("out", "W1", 80, "sales"), ("out", "W1", 20, "mo_b")])
check("K5c-5 positive D: inventory", r5["bin:W1"], "12.86")
check("K5c-5 positive D: COGS", r5["sales"], "25.71")
check("K5c-5 positive D: MO-B", r5["mo_b"], "6.43")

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
