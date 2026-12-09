"""Migration 215: parity between the reference calculator and the SQL acceptance.

Reads the output of docs/db/manufacturing-completion-215/reference_215.py from standard input (the workflow runs the
calculator once and passes the same output here), takes the figures it prints for the owner's example (sections W1-W7
and C), and requires each figure to be the value the SQL acceptance pins
(scripts/ci/fresh-db/acceptance_215_completion.sql). The SQL acceptance itself proves the database reaches those
values; this script proves they are the calculator's, to the halala. Exit 1 on any difference, on empty or truncated
calculator output, or when the calculator did not end with ALL PASS. The calculator's own exit status is checked by
the caller (set -o pipefail in the workflow).
Usage: python3 -I docs/db/manufacturing-completion-215/reference_215.py > /tmp/ref.out
       python3 -I scripts/ci/fresh-db/acceptance_215_parity.py < /tmp/ref.out
"""
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
SQL = os.path.join(ROOT, "scripts", "ci", "fresh-db", "acceptance_215_completion.sql")

if sys.stdin.isatty():
    sys.exit("PARITY215_USAGE: pipe the output of reference_215.py into this script on standard input")
out = sys.stdin.read()
lines = out.rstrip().splitlines()
if not lines:
    sys.exit("PARITY215_CALCULATOR_OUTPUT_MISSING")
if not lines[-1].startswith("ALL PASS"):
    sys.exit("PARITY215_CALCULATOR_FAILED")
with open(SQL, encoding="utf-8") as fh:
    sql = fh.read()


def calc(prefix):
    for line in lines:
        if line.startswith("PASS " + prefix):
            return line[len("PASS " + prefix):].strip()
    sys.exit("PARITY215_CALCULATOR_LINE_MISSING: " + prefix)


def money(text):
    return text.replace(",", "")


# (calculator line, value the calculator prints, SQL fragment that pins the same value)
CASES = [
    ("W1 roll: transferred to forming:", "7,500.00", "'750000/30000/140000'"),
    ("W1 roll: abnormal scrap (period loss):", "300.00", "'750000/30000/140000'"),
    ("W1 roll: ending WIP (100 u, material 100%, conversion 80%):", "1,400.00", "'750000/30000/140000'"),
    ("W1 forming: finished goods 500 u:", "11,800.00", "'1180000/0/0'"),
    ("W3 Σ incremental inputs (RM + labor + OH):", "13,500.00", "13500.00"),
    ("W3 GL WIP after posting = ending WIP:", "1,400.00", "pg_temp.bal('1340'), 1400.00"),
    ("W4 stage_costs incremental Σ = inputs:", "13,500.00", "manufacturing_order_id = pg_temp.id('W')), 13500.00"),
    ("W7 roll December transferred (1,400.00 carried + 100.00 added):", "1,500.00", "v->>'output', '1500.00'"),
    ("W7 forming December FG 100 u (1,500.00 + 760.00 + 100.00):", "2,360.00", "v->>'output', '2360.00'"),
    ("W7 order done; FG 600 u / 14,160.00:", "('done', Fraction(600, 1), '14,160.00')", "'done/600/14160.00'"),
]
fails = 0
for prefix, want_calc, sql_pin in CASES:
    got = calc(prefix)
    ok_calc = got == want_calc
    ok_sql = sql.count(sql_pin) >= 1
    # the pinned SQL figure must be the calculator's figure (cents for the engine triples)
    if sql_pin.startswith("'") and "/" in sql_pin and "done" not in sql_pin:
        cents = [int(x) for x in sql_pin.strip("'").split("/")]
        idx = {"transferred": 0, "abnormal": 1, "ending WIP": 2, "finished goods": 0}
        pos = next(v for k, v in idx.items() if k in prefix)
        ok_sql = ok_sql and cents[pos] == round(float(money(got)) * 100)
    print(("PASS " if ok_calc and ok_sql else "FAIL ") + prefix + " " + got + " <-> " + sql_pin)
    fails += 0 if ok_calc and ok_sql else 1
if fails:
    sys.exit("PARITY215_FAIL (%d)" % fails)
print("PARITY215_OK (%d figures)" % len(CASES))
