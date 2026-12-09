"""Owner review 4: the tampered component lists on the calculator as it was at b3b3bfc (RED), without changing it.

Usage:
  git show b3b3bfc:docs/db/inventory-writers-t10b/reference_t10b.py > /tmp/ref_b3b3bfc.py
  python3 -I docs/db/inventory-writers-t10b/red_review4_on_b3b3bfc.py /tmp/ref_b3b3bfc.py
Loading the old file runs its own 101 checks; their output is kept aside and must end with ALL PASS (101 checks).
At b3b3bfc the final check of the components was their sum alone, so every list below, whose sum still equals the
rounding line, was accepted: each line must say RED. The current reference_t10b.py refuses all of them with
CUTOVER_ROUNDING_COMPONENTS_MISMATCH and keeps nothing (its section Q). The b3b3bfc rows carry no SLE ids, so
Q6 changes the SLE ids held in the manual source, as that version stored them.
"""
import contextlib
import importlib.util
import io
import sys
from decimal import Decimal as D

if len(sys.argv) != 2:
    sys.exit("usage: red_review4_on_b3b3bfc.py <reference_t10b.py at b3b3bfc>")
spec = importlib.util.spec_from_file_location("ref_b3b3bfc", sys.argv[1])
old = importlib.util.module_from_spec(spec)
out = io.StringIO()
with contextlib.redirect_stdout(out):
    try:
        spec.loader.exec_module(old)
    except SystemExit:
        pass
if not out.getvalue().rstrip().endswith("ALL PASS (101 checks)"):
    sys.exit("RED_INPUT_NOT_b3b3bfc: the given file did not end with ALL PASS (101 checks)")

P1 = ([("B", D("0.0030"))], [], [(("S1", "S2"), D("0.0030"), D("0.00"))])
P3 = ([("A", D("2.0098")), ("C", D("1.0050")), ("E", D("6.6667"))],
      [("GR-1", D("1.00"), D("1.0049")), ("GR-2", D("1.00"), D("1.0049")), ("GR-3", D("1.01"), D("1.0050")),
       ("GR-4", D("10.00"), D("10.0000")), ("DN-5", D("-3.33"), D("-3.3333"))], [])
CASES = [
    ("Q1 both P1 components deleted", P1, lambda c: []),
    ("Q2 source of bin B replaced by X", P1, lambda c: [(k, "X" if s == "B" else s, a) for k, s, a in c]),
    ("Q3 both P1 components stored twice", P1, lambda c: c + c),
    ("Q4 both P1 signs reversed", P1, lambda c: [(k, s, -a) for k, s, a in c]),
    ("Q5 the P3 pair -0.0050 / +0.0050 deleted", P3,
     lambda c: [x for x in c if x[2] not in (D("-0.0050"), D("0.0050"))]),
    ("Q6 SLE ids S1,S2 changed to S1,S9", P1,
     lambda c: [(k, ("S1", "S9") if s == ("S1", "S2") else s, a) for k, s, a in c]),
    ("Q7 kind manual_remainder changed to historical_doc", P1,
     lambda c: [("historical_doc" if k == "manual_remainder" else k, s, a) for k, s, a in c]),
]
REDS = 0
for label, src, tamper in CASES:
    entry, comps = old.cutover_rounding(*src)
    stored = tamper(list(comps))
    try:
        old.store_components(entry, stored)
        REDS += 1
        print("RED  " + label + ": accepted (sum %s = line)" % sum((c[2] for c in stored), D(0)))
    except ValueError as x:
        print("FAIL not reproduced: " + label + " refused " + str(x))
print("RED %d of %d on b3b3bfc" % (REDS, len(CASES)))
sys.exit(0 if REDS == len(CASES) else 1)
