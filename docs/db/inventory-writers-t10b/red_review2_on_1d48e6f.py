"""Owner review 2: the same cases on the calculator as it was at 1d48e6f (RED), without changing that file.

Usage:
  git show 1d48e6f:docs/db/inventory-writers-t10b/reference_t10b.py > /tmp/ref_1d48e6f.py
  python3 -I docs/db/inventory-writers-t10b/red_review2_on_1d48e6f.py /tmp/ref_1d48e6f.py
Loading the old file runs its own 45 checks; their output is kept aside and must end with ALL PASS (45 checks), so
the input is the 1d48e6f calculator and not another file. Every line below must say RED: the old rules give the wrong
answer, and the current reference_t10b.py gives the right one (its sections H and I). The rules of sections E and M
live in the design text, not in the old calculator (design, review 2).
"""
import contextlib
import importlib.util
import io
import sys
from decimal import Decimal as D

if len(sys.argv) != 2:
    sys.exit("usage: red_review2_on_1d48e6f.py <reference_t10b.py at 1d48e6f>")
spec = importlib.util.spec_from_file_location("ref_1d48e6f", sys.argv[1])
old = importlib.util.module_from_spec(spec)
out = io.StringIO()
with contextlib.redirect_stdout(out):
    try:
        spec.loader.exec_module(old)
    except SystemExit:
        pass
if not out.getvalue().rstrip().endswith("ALL PASS (45 checks)"):
    sys.exit("RED_INPUT_NOT_1d48e6f: the given file did not end with ALL PASS (45 checks)")
REDS = 0


def red(label, wrong):
    global REDS
    if wrong:
        REDS += 1
        print("RED  " + label)
    else:
        print("FAIL not reproduced: " + label)


h, ra, rd, rr = old.historical, old.replay_adjustment, old.replay_delivery, old.replay_receipt
svds5 = [D("0.7600"), D("-1.1000"), D("-0.0033")]
red("H5 correct entry -0.34 (credit on inventory) refused", h("adj", D("-0.34"), ra(svds5), svds5)[0] == "unexplained")
red("H5 reversed entry +0.34 accepted as rounding 0.6833",
    h("adj", D("0.34"), ra(svds5), svds5) == ("historical_rounding", D("0.6833")))
red("H6b correct cancel -0.76 of an increase refused (replay = |original| = +0.76)",
    h("cancel", D("-0.76"), D("0.76"), [D("-0.7612")])[0] == "unexplained")
rep = rd([(D(1), D(3), D("10.0000"), D("-3.3333"))])
red("H4 delivery: the replay is positive, so the reversed +3.33 is accepted",
    h("dn", D("3.33"), rep, [D("-3.3333")])[0] == "historical_rounding")
red("H4 delivery: the correct -3.33 is refused", h("dn", D("-3.33"), rep, [D("-3.3333")])[0] == "unexplained")
red("H8 delivery 3 of 6 at 10.0001 with recorded svd -5.0000 (214 order): called not replayable",
    rd([(D(3), D(6), D("10.0001"), D("-5.0000"))]) is None)
red("H7 receipt without PO read from unit_cost 1.0050 (4dp): the correct +1.00 refused",
    h("gr", D("1.00"), rr([(D(1), D("1.0050"), D("1.0050"))]), [D("1.0050")])[0] == "unexplained")
for doc, cost, label in (("GR-I1", D("1.0049"), "I1 posted receipt"), ("GR-I2", D("0.0040"), "I2 ALL_LINES_ZERO receipt")):
    b = old.Book({"RM": "1310"})
    b.goods_receipt(doc, [("RM", "A", D(1), cost, True)])
    try:
        b.atomic(b.goods_receipt, doc, [("RM", "A", D(1), cost, True)])
        red(label + ": same-key re-request", False)
    except ValueError as x:
        red(label + ": same-key re-request refused, no replay path (" + str(x) + ")",
            str(x) == "INVENTORY_DOC_ALREADY_POSTED")
print("RED %d of 9 on 1d48e6f" % REDS)
sys.exit(0 if REDS == 9 else 1)
