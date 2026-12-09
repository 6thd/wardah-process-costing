"""Owner review 3: the replay cases on the calculator as it was at 92cd2af (RED), without changing that file.

Usage:
  git show 92cd2af:docs/db/inventory-writers-t10b/reference_t10b.py > /tmp/ref_92cd2af.py
  python3 -I docs/db/inventory-writers-t10b/red_review3_on_92cd2af.py /tmp/ref_92cd2af.py
Loading the old file runs its own 86 checks; their output is kept aside and must end with ALL PASS (86 checks).
Every line below must say RED. The P1 rounding components are a storage rule of the design (a new table next to
inventory_gl_rounding_sources_214, whose amount is numeric(18,2) and whose entry_id is NOT NULL); the old calculator
had no cutover components, so their RED rows are in reference_t10b.py section P, against the 214 table definition.
"""
import contextlib
import importlib.util
import io
import sys
from decimal import Decimal as D

if len(sys.argv) != 2:
    sys.exit("usage: red_review3_on_92cd2af.py <reference_t10b.py at 92cd2af>")
spec = importlib.util.spec_from_file_location("ref_92cd2af", sys.argv[1])
old = importlib.util.module_from_spec(spec)
out = io.StringIO()
with contextlib.redirect_stdout(out):
    try:
        spec.loader.exec_module(old)
    except SystemExit:
        pass
if not out.getvalue().rstrip().endswith("ALL PASS (86 checks)"):
    sys.exit("RED_INPUT_NOT_92cd2af: the given file did not end with ALL PASS (86 checks)")
REDS = 0


def red(label, wrong):
    global REDS
    if wrong:
        REDS += 1
        print("RED  " + label)
    else:
        print("FAIL not reproduced: " + label)


# I8: one ALL_LINES_ZERO document, the first call and the replay with the same key
b = old.Book({"RM": "1310"})
pz = {"lines": [("RM", "B", "1", "0.0040")]}
lines = [("RM", "B", D(1), D("0.0040"), True)]
_, first = b.request("K-8", pz, "goods_receipt", "GR-I8", b.goods_receipt, "GR-I8", lines)
_, again = b.request("K-8", pz, "goods_receipt", "GR-I8", b.goods_receipt, "GR-I8", lines)
red("I8 ALL_LINES_ZERO: first call %r, replay %r (not the same result)" % (first, again), first != again)

# I6: a receipt posted before the cutover (mode none), replayed with the same key after p2: no register row in 216
b = old.Book({"RM": "1310"})
b.docs["GR-0"] = dict(kind="goods_receipt", counters=[], entry=[], cancelled=False, rows=[
    dict(doc="GR-0", wh="RM", p="A", qty=D(1), svd=D("1.0050"), gl=None, acc="1310", seq=None)])
b.legacy["GR-0"] = {"131100": D("1.01"), "210150": D("-1.01")}
b.requests["K-0"] = (repr({"lines": [("RM", "A", "1", "1.00500")]}), "goods_receipt", "GR-0")
try:
    b.request("K-0", {"lines": [("RM", "A", "1", "1.00500")]}, "goods_receipt", "GR-0", b.goods_receipt, "GR-0",
              [("RM", "A", D(1), D("1.00500"), True)])
    red("I6 pre-cutover receipt replayed after p2", False)
except KeyError as x:
    red("I6 pre-cutover receipt replayed after p2: no result (the replay reads only the 216 register, KeyError %s)" % x,
        True)

# I7: an adjustment submitted before the cutover with no entry, submitted again after p2
b = old.Book({"RM": "1310"})
b.docs["ADJ-Z0"] = dict(kind="stock_adjustment", counters=[], entry=[], cancelled=False, rows=[
    dict(doc="ADJ-Z0", wh="RM", p="A", qty=D("0.001"), svd=D("0.0010"), gl=None, acc="1310", seq=100)])
b.requests["ADJ-Z0:submit"] = (repr("SUBMITTED"), "stock_adjustment", "ADJ-Z0")
try:
    b.request("ADJ-Z0:submit", "SUBMITTED", "stock_adjustment", "ADJ-Z0", b.adjustment, "ADJ-Z0", [])
    red("I7 pre-cutover adjustment submitted again after p2", False)
except KeyError as x:
    red("I7 pre-cutover adjustment submitted again after p2: no result (KeyError %s)" % x, True)
print("RED %d of 3 on 92cd2af" % REDS)
sys.exit(0 if REDS == 3 else 1)
