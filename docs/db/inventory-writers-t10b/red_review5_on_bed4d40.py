"""Owner review 5: component links to the wrong entry or cutover on the calculator as it was at bed4d40 (RED),
without changing it.

Usage:
  git show bed4d40:docs/db/inventory-writers-t10b/reference_t10b.py > /tmp/ref_bed4d40.py
  python3 -I docs/db/inventory-writers-t10b/red_review5_on_bed4d40.py /tmp/ref_bed4d40.py
Loading the old file runs its own 118 checks; their output is kept aside and must end with ALL PASS (118 checks).
A trigger-like list stands in for the components table: each row is changed as it is inserted, the way the PG17
acceptance does it with a test-only BEFORE INSERT trigger. At bed4d40 the final checks compared (kind, source, SLE
ids, amount) and the sum only, never entry_id, and read only the rows of the current cutover_id, so every case below
was accepted: each line must say RED. The current reference_t10b.py refuses all of them with
CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH and keeps nothing (its section L). bed4d40 has no org_id column, so the
two-org case is shown as a copy leaked into another cutover's rows.
"""
import contextlib
import importlib.util
import io
import sys

if len(sys.argv) != 2:
    sys.exit("usage: red_review5_on_bed4d40.py <reference_t10b.py at bed4d40>")
spec = importlib.util.spec_from_file_location("ref_bed4d40", sys.argv[1])
old = importlib.util.module_from_spec(spec)
out = io.StringIO()
with contextlib.redirect_stdout(out):
    try:
        spec.loader.exec_module(old)
    except SystemExit:
        pass
if not out.getvalue().rstrip().endswith("ALL PASS (118 checks)"):
    sys.exit("RED_INPUT_NOT_bed4d40: the given file did not end with ALL PASS (118 checks)")


class TriggerList(list):
    """The components table with a BEFORE INSERT trigger: `change` returns the rows actually stored."""

    def __init__(self, change):
        super().__init__()
        self.change = change
        self.calls = 0

    def append(self, row):
        self.calls += 1
        self.extend(self.change(self.calls, dict(row)))


def first_entry_id(value):
    def change(n, row):
        if n == 1:
            row["entry_id"] = value
        return [row]
    return change


def leak_copy(n, row):
    if n == 1:
        return [row, dict(row, cutover_id="CUT-B")]
    return [row]


CASES = [
    ("L1 P1 (no cutover entry): one component linked to JE-OTHER", old.P1, first_entry_id("JE-OTHER")),
    ("L2 P2: entry_id of one component removed (NULL)", old.P2, first_entry_id(None)),
    ("L3 P3: entry_id of one component replaced by JE-OTHER", old.P3, first_entry_id("JE-OTHER")),
    ("L7 P1: a copy of one component leaked into cutover CUT-B", old.P1, leak_copy),
]
REDS = 0
for label, src, change in CASES:
    tx = old.CutoverTx()
    tx.components = TriggerList(change)
    try:
        entry, rows = old.execute_cutover(tx, *src)
        real = None if entry is None else "JE-CUT"
        leaked = [c for c in tx.components if c["cutover_id"] != "CUT-1"]
        wrong = [c for c in rows if c["entry_id"] != real]
        if wrong or leaked:
            REDS += 1
            print("RED  %s: accepted; cutover entry %s, stored entry_ids %s, rows outside CUT-1 %d"
                  % (label, real, [c["entry_id"] for c in rows], len(leaked)))
        else:
            print("FAIL not reproduced: " + label + " stored no wrong link")
    except ValueError as x:
        print("FAIL not reproduced: " + label + " refused " + str(x))
print("RED %d of %d on bed4d40" % (REDS, len(CASES)))
sys.exit(0 if REDS == len(CASES) else 1)
