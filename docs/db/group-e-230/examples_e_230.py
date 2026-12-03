"""Numeric examples of the Group E / #230 decision paper (docs/db/GROUP_E_230_DECISION_PAPER.md).

Run: python3 -I docs/db/group-e-230/examples_e_230.py
Every number quoted in the paper is asserted here; a failure stops with the example id.
Weighted average, as decided for 209 (FIFO refused). Decimal arithmetic, rounding to the halala only at output.
No database, no repository imports.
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


# EH1 — late labor 300.00 executed in November, approved 5 December after November's calculation was approved.
nov = wa_stage(D(0), D(0), D(10000), D(4500), D(800), D(200), D(1), D("0.5"))
check("EH1 Nov completed", nov[0], "12000.00")
check("EH1 Nov ending WIP", nov[1], "2500.00")
nov_wip_mat = D(200) * nov[2]
nov_wip_conv = D(100) * nov[3]
check("EH1 Nov WIP material", nov_wip_mat, "2000.00")
check("EH1 Nov WIP conversion", nov_wip_conv, "500.00")

# Option 1: restate November.
nov_r = wa_stage(D(0), D(0), D(10000), D(4800), D(800), D(200), D(1), D("0.5"))
check("EH1-opt1 Nov completed restated", nov_r[0], "12266.67")
check("EH1-opt1 Nov WIP restated", nov_r[1], "2533.33")
check("EH1-opt1 transfer of 640 before", D(640) * (nov[2] + nov[3]), "9600.00")
check("EH1-opt1 transfer of 640 restated", D(640) * (nov_r[2] + nov_r[3]), "9813.33")
check("EH1-opt1 downstream delta", D(640) * (nov_r[2] + nov_r[3]) - D(640) * (nov[2] + nov[3]), "213.33")

# Options 2/3: the 300.00 enters December (first open period of the key).
dec_without = wa_stage(nov_wip_mat, nov_wip_conv, D(6000), D(3175), D(700), D(100), D(1), D("0.5"))
dec_with = wa_stage(nov_wip_mat, nov_wip_conv, D(6000), D(3175) + D(300), D(700), D(100), D(1), D("0.5"))
check("EH1-opt3 Dec completed without late", dec_without[0], "10430.00")
check("EH1-opt3 Dec WIP without late", dec_without[1], "1245.00")
check("EH1-opt3 Dec completed with late", dec_with[0], "10710.00")
check("EH1-opt3 Dec WIP with late", dec_with[1], "1265.00")
check("EH1-opt3 Dec conversion rate", dec_with[3], "5.30")
check("EH1-opt3 Dec balance", dec_with[0] + dec_with[1], str(D(2000) + D(500) + D(6000) + D(3175) + D(300)) + ".00")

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

# K8 — incremental stage rows sum once.
check("K8 sum of incremental rows", s1_in + s2_own, "1646.00")
check("K8 wrong sum of cumulative rows", s1_in + fg, "2920.00")

print("ALL PASS")
