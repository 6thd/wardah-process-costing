# Reference model for the OPEN-212-3 decision paper (rounding of stock values against the two-decimal general ledger).
# Design aid only: Python standard library, connects to nothing, writes no SQL, changes no writer. Every number in
# docs/db/ROUNDING_POLICY_212_3_DECISION_PAPER.md comes from `python3 -I docs/db/rounding-212-3/reference_212_3.py`.
#
# Arithmetic: exact rationals (fractions.Fraction); rounding is PostgreSQL's numeric round (half away from zero) at the
# column scale. Weighted average only (FIFO/LIFO are listed as an open point in the paper, §8).
#
# Four policies, one movement stream:
#   P0  today: stock_value and stock_value_difference rounded separately to 4 dp (numeric(20,4)); the WIP log receives the
#       issue cost at 6 dp ('cogs' round 6, cost_material numeric(18,6)); a naive M214 journal = round(svd, 2) per movement.
#   P1  4 dp kept, chained (stock_value = previous + recorded difference; an issue of the whole quantity takes the whole value);
#       one amount per movement (WIP receives -svd, not the 6 dp cost); journal = round(svd, 2) per movement.
#   P2  P1 + cumulative journal per key (the owner's proposed principles 1-3): inventory side keyed (product, warehouse), WIP side
#       keyed (MO, stage, period); each side posts round2(cum after) - round2(cum before); the gap goes to a rounding account line.
#       Under P1's chaining the inventory cumulative IS bins.stock_value and the WIP cumulative IS stage_wip_log.cost_material,
#       so the journal amount is round2(row after) - round2(row before) of rows the writer already holds locked: no tracker table.
#       Counter amounts (document amounts) are posted as they are; the gap of every entry goes to the rounding account.
#   P3  money at the halala at source: every recorded value difference is rounded once to 2 dp; chained balance; whole-quantity
#       issue takes the whole value; WIP and journal receive the same amount. No rounding line, no tracker.
#   P4  P3 + cumulative rounding per consumer stream (product, warehouse, MO, stage, period): an issue records
#       round2(exact cumulative cost of the stream) - recorded cumulative of the stream, so sub-halala costs are not lost to the
#       next consumer. The exact cost of every row is kept (trace column), so the stream sums come from rows, not a tracker.
#
# Self-check: P0 reproduces the measured output of scripts/ci/fresh-db/acceptance_212_rounding_stress.sql (runbook 212 §10 R3)
# for scenarios A and B to the last digit, so the model and the real writers agree before the other policies are compared.
import copy
import random
import sys
from fractions import Fraction as F

H = F(1, 100)


def rnd(x, places):
    """PostgreSQL round(numeric, places): half away from zero."""
    q = F(10) ** places
    y = abs(x) * q
    n = int(y)
    if y - n >= F(1, 2):
        n += 1
    return (n if x >= 0 else -n) / q


def fmt(x, places=4):
    return f"{float(x):.{places}f}"


FAILS = []


def check(label, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + label + (f": {detail}" if detail else ""))
    if not ok:
        FAILS.append(label)


class Ledger:
    """One policy applied to a stream of movements. Keeps bins, the SLE rows, the WIP log values, the journal."""

    def __init__(self, policy):
        self.p = policy
        self.bins = {}            # (product, wh) -> [qty, value]
        self.sle = []             # dicts: key, svd, sv (stock_value after), exact
        self.sum_svd = {}         # key -> sum of recorded differences
        self.wip = {}             # (mo, stage, period) -> sum of values charged to the WIP log
        self.issues = {}          # issue id -> (key, qty, recorded value, wip key)
        self.gl_inv = {}          # (product, wh) -> inventory journal total (signed, debit +)
        self.gl_wip = {}          # wip key -> WIP journal total
        self.gl_other = F(0)      # counter accounts (purchases, adjustments, transfers in transit = 0)
        self.gl_round = F(0)      # rounding differences account (P2 only)
        self.cum_inv = {}         # P2 trackers: key -> cumulative recorded value
        self.cum_wip = {}
        self.max = {"bin_vs_sle": F(0), "gl_vs_sle": F(0), "gl_wip_vs_engine": F(0), "wip_vs_sle": F(0),
                    "round_acct": F(0), "zero_qty_residual": F(0)}
        self.first = {}           # metric -> first movement number at which it reached 0.01
        self.n = 0
        self.closed = set()       # closed WIP keys (original period closed)
        self.ret_sle = {}         # wip key -> SLE value of returns credited to it
        self.stream_exact = {}    # P4: (inventory key, wip key) -> exact cumulative cost
        self.stream_rec = {}      # P4: (inventory key, wip key) -> recorded cumulative cost
        self.last_inv_amt = F(0)

    # ---- valuation -------------------------------------------------------------------------------------------------
    def _places(self):
        return 2 if self.p in ("P3", "P4") else 4

    def _r(self, x, places):
        return x if self.p == "PX" else rnd(x, places)

    def _post_inv(self, key, svd, counter="other"):
        """Journal for a stock movement on the inventory side; returns the inventory-side amount."""
        if self.p in ("P3", "P4"):
            amt = svd
        elif self.p == "P2":
            before = self.cum_inv.get(key, F(0))
            after = before + svd
            self.cum_inv[key] = after
            amt = rnd(after, 2) - rnd(before, 2)
        else:
            amt = self._r(svd, 2)
        self.gl_inv[key] = self.gl_inv.get(key, F(0)) + amt
        self.last_inv_amt = amt
        if counter in ("other", "transit"):
            if self.p == "P2":
                self.gl_other -= svd              # the counter line carries the document / transfer amount
                self.gl_round += svd - amt        # the entry's gap goes to the rounding account, with its source row
            else:
                self.gl_other -= amt
        return amt

    def _post_wip(self, wkey, value, inv_amt):
        """WIP side of an issue / return: value is what the WIP log received (signed, + = charged)."""
        if self.p in ("P3", "P4"):
            amt = value
        elif self.p == "P2":
            before = self.cum_wip.get(wkey, F(0))
            after = before + value
            self.cum_wip[wkey] = after
            amt = rnd(after, 2) - rnd(before, 2)
        else:
            amt = self._r(value, 2)
        self.gl_wip[wkey] = self.gl_wip.get(wkey, F(0)) + amt
        gap = -inv_amt - amt          # inventory credit vs WIP debit; balanced entry needs the gap somewhere
        if self.p == "P2":
            self.gl_round += gap
        elif gap != 0:
            # P0/P1: a per-movement journal of round2(svd) on both sides is balanced only when both sides round the same
            # number; in P0 they do not (4 dp vs 6 dp). The gap is booked to the rounding account so the totals are visible.
            self.gl_round += gap

    def _row(self, key, svd, exact, sv):
        self.n += 1
        self.sle.append({"n": self.n, "key": key, "svd": svd, "sv": sv, "exact": exact})
        self.sum_svd[key] = self.sum_svd.get(key, F(0)) + svd

    def receipt(self, key, qty, rate=None, value=None, counter="other"):
        b = self.bins.setdefault(key, [F(0), F(0)])
        exact = value if value is not None else qty * rate
        if self.p == "P0":
            svd = rnd(exact, 4)
            b[1] = rnd(b[1] + exact, 4)
        else:
            svd = self._r(exact, self._places())
            b[1] = b[1] + svd
        b[0] += qty
        self._row(key, svd, exact, b[1])
        self._post_inv(key, svd, counter)
        self._observe(key)
        return svd

    def outgoing(self, key, qty, stream=None):
        b = self.bins[key]
        assert qty <= b[0], "negative stock is out of scope"
        exact = qty * b[1] / b[0]
        if self.p == "P4" and stream is not None and qty < b[0]:
            ce = self.stream_exact.get(stream, F(0)) + exact
            amt = min(max(rnd(ce, 2) - self.stream_rec.get(stream, F(0)), F(0)), b[1])
            self.stream_exact[stream] = ce
            self.stream_rec[stream] = self.stream_rec.get(stream, F(0)) + amt
            svd = -amt
            b[1] = b[1] + svd
            b[0] -= qty
            self._row(key, svd, -exact, b[1])
            return svd, exact
        if self.p == "P4" and stream is not None:
            self.stream_exact[stream] = self.stream_exact.get(stream, F(0)) + exact
            self.stream_rec[stream] = self.stream_rec.get(stream, F(0)) + b[1]
        if self.p == "P0":
            new = max(b[1] - exact, F(0))
            svd = rnd(-exact, 4)
            b[1] = rnd(new, 4)
        elif qty == b[0]:
            svd = -b[1]                           # whole quantity takes the whole value (closing rule)
            b[1] = F(0)
        else:
            svd = self._r(-exact, self._places())
            b[1] = b[1] + svd
        b[0] -= qty
        self._row(key, svd, -exact, b[1])
        if b[0] == 0:
            self.max["zero_qty_residual"] = max(self.max["zero_qty_residual"], abs(b[1]))
        return svd, exact

    def issue(self, iid, key, qty, wkey):
        svd, exact = self.outgoing(key, qty, stream=(key, wkey))
        wip_value = rnd(exact, 6) if self.p == "P0" else -svd
        self.wip[wkey] = self.wip.get(wkey, F(0)) + wip_value
        self.issues[iid] = (key, qty, wip_value, wkey, svd, exact)
        inv_amt = self._post_inv(key, svd, counter="wip")
        self._post_wip(wkey, wip_value, inv_amt)
        self._observe(key, wkey)

    def ret(self, iid, qty):
        """Return to stock at the ORIGINAL issue cost (M207 C6), credited to the original WIP log (refused if closed)."""
        key, iq, ival, wkey, isvd, iexact = self.issues[iid]
        if wkey in self.closed:
            return "MFG_ISSUE_ORIGINAL_WIP_CLOSED"
        value = ival * qty / iq if self.p == "P0" else -isvd * qty / iq
        if self.p == "P4":
            if qty == iq:
                value = -isvd
            stream = (key, wkey)
            self.stream_exact[stream] -= iexact * qty / iq
            self.stream_rec[stream] -= rnd(value, 2)
        svd = self.receipt(key, qty, value=value, counter="wip")
        wip_value = -(rnd(value, 6) if self.p == "P0" else svd)
        self.wip[wkey] = self.wip.get(wkey, F(0)) + wip_value
        self.ret_sle[wkey] = self.ret_sle.get(wkey, F(0)) - svd
        self._post_wip(wkey, wip_value, self.last_inv_amt)
        self._observe(key, wkey)
        return "OK"

    def transfer(self, key_from, key_to, qty, mode="value"):
        """Warehouse transfer. mode='value' passes the recorded amount; mode='rate' passes the 4 dp outgoing rate."""
        svd, _ = self.outgoing(key_from, qty)
        self._post_inv(key_from, svd, counter="transit")
        if mode == "value":
            self.receipt(key_to, qty, value=-svd, counter="transit")
        else:
            self.receipt(key_to, qty, rate=self._r(-svd / qty, 4), counter="transit")
        self._observe(key_from)
        self._observe(key_to)

    def adjust_and_cancel(self, key, qty):
        """Stock adjustment decrease, then its cancellation (191: the reversal row copies -svd exactly)."""
        svd, exact = self.outgoing(key, qty)
        self._post_inv(key, svd)
        b = self.bins[key]
        b[0] += qty
        b[1] = (rnd(b[1] - svd, 4) if self.p == "P0" else b[1] - svd)
        self._row(key, -svd, -exact, b[1])
        self._post_inv(key, -svd)
        self._observe(key)

    # ---- observation ---------------------------------------------------------------------------------------------------
    def _observe(self, key, wkey=None):
        b = self.bins[key]
        d = abs(b[1] - self.sum_svd[key])
        self._bump("bin_vs_sle", d)
        tot_sle = sum(self.sum_svd.values(), F(0))
        tot_gl = sum(self.gl_inv.values(), F(0))
        self._bump("gl_vs_sle", abs(tot_gl - tot_sle))
        self._bump("round_acct", abs(self.gl_round))
        if wkey is not None:
            engine = rnd(self.wip[wkey], 2)                      # 209: cents = round(sum of movement values x 100)
            self._bump("gl_wip_vs_engine", abs(self.gl_wip.get(wkey, F(0)) - engine))
            sle_side = -sum((v[4] for v in self.issues.values() if v[3] == wkey), F(0))
            self._bump("wip_vs_sle", abs(self.wip[wkey] - sle_side - self._ret_sle(wkey)))

    def _ret_sle(self, wkey):
        return self.ret_sle.get(wkey, F(0))

    def _bump(self, m, d):
        if d > self.max[m]:
            self.max[m] = d
        if d >= H and m not in self.first:
            self.first[m] = self.n


POLICIES = ("P0", "P1", "P2", "P3", "P4")


def wip_key_error(led, ref):
    """Max |engine cents of a WIP key under a policy - engine cents of the same key on the exact path|."""
    return max((abs(rnd(led.wip.get(k, F(0)), 2) - rnd(v, 2)) for k, v in ref.wip.items()), default=F(0))


def exact_issue_costs(stream):
    """The exact weighted-average path (no rounding anywhere): cumulative issued cost after each issue."""
    L = {}
    out = []
    tot = F(0)
    for ev in stream:
        if ev[0] == "in":
            _, key, qty, rate = ev
            b = L.setdefault(key, [F(0), F(0)])
            b[0] += qty
            b[1] += qty * rate
        elif ev[0] == "issue":
            _, _, key, qty, _ = ev
            b = L[key]
            c = qty * b[1] / b[0]
            b[0] -= qty
            b[1] -= c
            tot += c
            out.append(tot)
    return out


def run(stream, policy):
    led = Ledger(policy)
    issued = []
    tot = F(0)
    for ev in stream:
        if ev[0] == "in":
            led.receipt(ev[1], ev[2], rate=ev[3])
        elif ev[0] == "inv":
            led.receipt(ev[1], ev[2], value=ev[3])
        elif ev[0] == "issue":
            led.issue(ev[1], ev[2], ev[3], ev[4])
            tot += -led.issues[ev[1]][4]
            issued.append(tot)
        elif ev[0] == "ret":
            led.ret(ev[1], ev[2])
        elif ev[0] == "xfer":
            led.transfer(ev[1], ev[2], ev[3], ev[4] if len(ev) > 4 else "value")
        elif ev[0] == "adjc":
            led.adjust_and_cancel(ev[1], ev[2])
        elif ev[0] == "close":
            led.closed.add(ev[1])
    return led, issued


# ======================================================================================================================
# 1. Self-check against the SQL measurement (runbook 212 §10 R3).
# ======================================================================================================================
def scenario_a():
    s = [("in", "A", F(10000), F(10))]
    for i in range(1, 1001):
        s.append(("in", "A", F(7 + i % 5), rnd(10 + F(i % 7, 7), 4)))
        s.append(("issue", f"A{i}", "A", rnd(6 + F(i % 4, 3), 6), ("MO-A", 1, "2026-11")))
    return s


def scenario_b():
    s = [("in", "B", F(10000), F("10.1235"))]
    for i in range(1, 501):
        s.append(("in", "B", F(7 + i % 5), F("10.1235")))
        s.append(("issue", f"B{i}", "B", F(6 + i % 4) + F(1, 2), ("MO-B", 1, "2026-11")))
    return s


def sql_measure(led, key):
    rows = [r for r in led.sle if r["key"] == key]
    cum = F(0)
    cum2 = F(0)
    prev_sv = F(0)
    drift_rows = 0
    first5 = first10 = firstg = None
    maxg = F(0)
    for i, r in enumerate(rows, 1):
        if r["sv"] - prev_sv - r["svd"] != 0:
            drift_rows += 1
        prev_sv = r["sv"]
        cum += r["svd"]
        cum2 += rnd(r["svd"], 2)
        c = r["sv"] - cum
        g = cum - cum2
        if abs(c) >= F(5, 1000) and first5 is None:
            first5 = i
        if abs(c) >= H and first10 is None:
            first10 = i
        if abs(g) >= H and firstg is None:
            firstg = i
        maxg = max(maxg, abs(g))
    return {"rows": len(rows), "drift_rows": drift_rows, "final_cum": rows[-1]["sv"] - cum, "first5": first5,
            "first10": first10, "final_gl2": cum - cum2, "max_gl2": maxg, "first_gl2": firstg}


print("== 1. Self-check: P0 against the SQL measurement of runbook 212 §10 R3")
la, _ = run(scenario_a(), "P0")
ma = sql_measure(la, "A")
check("R3-A rows 2001, drift rows 0, final cumulative 0.0000",
      (ma["rows"], ma["drift_rows"], ma["final_cum"]) == (2001, 0, 0), str(ma["drift_rows"]))
check("R3-A journal at 2 dp: final 0.2150, max 0.2571, first 0.01 at movement 27",
      (fmt(ma["final_gl2"]), fmt(ma["max_gl2"]), ma["first_gl2"]) == ("0.2150", "0.2571", 27),
      f'{fmt(ma["final_gl2"])} / {fmt(ma["max_gl2"])} / {ma["first_gl2"]}')
lb, _ = run(scenario_b(), "P0")
mb = sql_measure(lb, "B")
check("R3-B rows 1001, drift rows 250, final cumulative 0.0250, first 0.005 at 199, 0.01 at 399",
      (mb["rows"], mb["drift_rows"], fmt(mb["final_cum"]), mb["first5"], mb["first10"]) == (1001, 250, "0.0250", 199, 399),
      f'{mb["drift_rows"]} / {fmt(mb["final_cum"])} / {mb["first5"]} / {mb["first10"]}')
check("R3-B journal at 2 dp: final -0.5250, max 0.5267, first 0.01 at movement 17",
      (fmt(mb["final_gl2"]), fmt(mb["max_gl2"]), mb["first_gl2"]) == ("-0.5250", "0.5267", 17),
      f'{fmt(mb["final_gl2"])} / {fmt(mb["max_gl2"])} / {mb["first_gl2"]}')


# ======================================================================================================================
# 2. The four policies on A and B, and the invariants each one keeps.
# ======================================================================================================================
def report(name, stream, expect_exact_p3=True):
    print(f"\n== {name}")
    print(f"{'policy':6} {'bin-SLE':>9} {'GL-SLE':>9} {'GLwip-eng':>10} {'WIP-SLE':>9} {'round acct':>11} {'0-qty rest':>10} "
          f"{'1st GL 0.01':>11} {'max cost err':>12}")
    exact = exact_issue_costs(stream)
    res = {}
    for p in POLICIES:
        led, issued = run(stream, p)
        err = max((abs(a - b) for a, b in zip(issued, exact)), default=F(0))
        m = led.max
        res[p] = (led, m, err, issued[-1] - exact[-1], len(issued))
        print(f"{p:6} {fmt(m['bin_vs_sle']):>9} {fmt(m['gl_vs_sle']):>9} {fmt(m['gl_wip_vs_engine']):>10} "
              f"{fmt(m['wip_vs_sle'], 6):>9} {fmt(led.gl_round):>11} {fmt(m['zero_qty_residual']):>10} "
              f"{str(led.first.get('gl_vs_sle', '-')):>11} {fmt(err):>12}")
    if expect_exact_p3:
        for p in ("P3", "P4"):
            m = res[p][1]
            check(f"{name}: {p} keeps bin = sum SLE = journal = WIP = engine exactly",
                  all(m[k] == 0 for k in ("bin_vs_sle", "gl_vs_sle", "gl_wip_vs_engine", "wip_vs_sle", "round_acct",
                                          "zero_qty_residual")))
    return res


ra = report("Scenario A (rates in sevenths, quantities in thirds, 1,000 issues)", scenario_a())
rb = report("Scenario B (10.1235 x (n + 0.5): every issue an exact half tie, 500 issues)", scenario_b())
check("A/B: P1 removes the bin-vs-SLE drift (chained)", ra["P1"][1]["bin_vs_sle"] == 0 and rb["P1"][1]["bin_vs_sle"] == 0)
check("A/B: P2 keeps journal-vs-SLE within half a halala per inventory key",
      ra["P2"][1]["gl_vs_sle"] <= F(1, 200) and rb["P2"][1]["gl_vs_sle"] <= F(1, 200),
      f'{fmt(ra["P2"][1]["gl_vs_sle"])} / {fmt(rb["P2"][1]["gl_vs_sle"])}')
check("A/B: P2 rounding account ends within half a halala (receipts here carry 4 dp amounts, as in the SQL test)",
      abs(ra["P2"][0].gl_round) <= F(1, 200) and abs(rb["P2"][0].gl_round) <= F(1, 200),
      f'{fmt(ra["P2"][0].gl_round)} / {fmt(rb["P2"][0].gl_round)}')
for nm, rr in (("A", ra), ("B", rb)):
    check(f"{nm}: P3 timing error of the cumulative issued cost is within half a halala per issue",
          rr["P3"][2] <= F(1, 200) * rr["P3"][4], f'max {fmt(rr["P3"][2])} over {rr["P3"][4]} issues')


# ======================================================================================================================
# 3. Small issues: quantities whose exact cost is below half a halala.
# ======================================================================================================================
def scenario_c():
    s = [("in", "C", F(1000), F("3.7"))]
    for i in range(1, 401):
        s.append(("issue", f"C{i}", "C", F(1, 1000), ("MO-C", 1, "2026-11")))   # 0.001 kg x 3.7 = 0.0037
    s.append(("issue", "Cend", "C", F(1000) - F(400, 1000), ("MO-C", 1, "2026-11")))
    return s


rc_ = report("Scenario C (400 issues of 0.001 kg at 3.70, then the rest: tiny costs, then depletion)", scenario_c())
ledc = rc_["P3"][0]
small = [r for r in ledc.sle if r["svd"] == 0]
check("C: under P3 each 0.0037 issue records 0.00 (value stays in stock), and depletion takes the rest",
      len(small) == 400 and ledc.bins["C"] == [0, 0] and sum(r["svd"] for r in ledc.sle) == 0, f"{len(small)} zero rows")
check("C: P3 total issued = total received = 3,700.00 exactly (conservation)",
      -sum(r["svd"] for r in ledc.sle if r["svd"] < 0) == F(3700))
check("C: P3 timing error peaks at 1.48 (400 x 0.0037 deferred) and closes to 0.00 at depletion",
      (fmt(rc_["P3"][2], 2), rc_["P3"][3]) == ("1.48", 0), f'peak {fmt(rc_["P3"][2], 2)}, final {fmt(rc_["P3"][3], 2)}')


# ======================================================================================================================
# 4. Returns, closed periods, transfers, adjustment cancellation.
# ======================================================================================================================
def scenario_d():
    s = [("in", "D", F(90), F("3.3333")), ("in", "D", F(7), F("1.1111"))]
    s.append(("issue", "D1", "D", F(10), ("MO-D", 1, "2026-11")))
    s.append(("issue", "D2", "D", F(13), ("MO-D", 1, "2026-11")))
    s.append(("ret", "D1", F(3)))                       # partial return at original cost
    s.append(("ret", "D2", F(13)))                      # full return
    s.append(("close", ("MO-D", 1, "2026-11")))
    s.append(("issue", "D3", "D", F(7), ("MO-D", 1, "2026-12")))
    s.append(("ret", "D1", F(1)))                       # original period closed -> refused
    s.append(("xfer", ("D", "W1"), ("D", "W2"), F(11), "value"))
    s.append(("adjc", "D", F(5)))
    return s


def remap(stream):
    out = []
    for ev in stream:
        if ev[0] == "in":
            out.append(("in", ("D", "W1") if ev[1] == "D" else ev[1], ev[2], ev[3]))
        elif ev[0] == "issue":
            out.append(("issue", ev[1], ("D", "W1"), ev[3], ev[4]))
        elif ev[0] == "adjc":
            out.append(("adjc", ("D", "W1"), ev[2]))
        else:
            out.append(ev)
    return out


sd = remap(scenario_d())
rd = report("Scenario D (returns at original cost, closed period, transfer by value, adjustment + cancellation)", sd)
ledd = rd["P3"][0]
check("D: return to a closed original period is refused (M207) and changes nothing",
      ledd.ret("D1", F(1)) == "MFG_ISSUE_ORIGINAL_WIP_CLOSED")
check("D: P3 full return D2 gives back exactly the recorded issue amount",
      [r["svd"] for r in ledd.sle][3] == -[r["svd"] for r in ledd.sle if r["svd"] > 0][3])

print("\n== Transfer by rate vs by value (20 transfers of 123.456789 units; 3,000 units valued 10,000.00)")
for mode in ("rate", "value"):
    for p in ("P1", "P3"):
        led = Ledger(p)
        led.receipt(("T", "W1"), F(3000), value=F(10000))
        for i in range(20):
            led.transfer(("T", "W1"), ("T", "W2"), F(123456789, 10 ** 6), mode)
        moved_out = -sum(r["svd"] for r in led.sle if r["key"] == ("T", "W1") and r["svd"] < 0)
        moved_in = sum(r["svd"] for r in led.sle if r["key"] == ("T", "W2"))
        print(f"  {p} by {mode:5}: out {fmt(moved_out)}  in {fmt(moved_in)}  value created/lost {fmt(moved_in - moved_out)}")
        if mode == "value":
            check(f"transfer by value under {p}: in = out exactly", moved_in == moved_out)
        if mode == "rate" and p == "P1":
            check("transfer by a 4 dp rate under P1 loses value (the value-passing rule is needed)", moved_in != moved_out,
                  fmt(moved_in - moved_out))


# ======================================================================================================================
# 5. Randomised stress: 300 seeds, 3 products x 2 warehouses, 4 MOs x 2 stages x 3 periods, ~400 movements each.
# ======================================================================================================================
def random_stream(seed):
    rng = random.Random(seed)  # nosec B311 - seeded, reproducible test data; not used for any security purpose
    keys = [(p, w) for p in "XYZ" for w in ("W1", "W2")]
    qty = {k: F(0) for k in keys}
    s, live = [], []
    periods = ["2026-10", "2026-11", "2026-12"]
    pi = 0
    for step in range(400):
        if step in (130, 270):
            for mo in range(4):
                for st in (1, 2):
                    s.append(("close", (f"MO{mo}", st, periods[pi])))
            pi += 1
        k = rng.choice(keys)
        r = rng.random()
        if r < 0.30 or qty[k] == 0:
            q = rnd(F(rng.randint(1, 50000), rng.choice([1, 3, 7, 1000])), 6) or F(1)
            rate = rnd(F(rng.randint(100, 99999), rng.choice([100, 7, 9, 10000])), 4) or F(1, 10000)
            s.append(("inv", k, q, rnd(q * rate, 2)))     # a receipt carries its document amount (halalas)
            qty[k] += q
        elif r < 0.80:
            q = qty[k] if rng.random() < 0.08 else rnd(qty[k] * F(rng.randint(1, 60), 100), 6) or qty[k]
            wk = (f"MO{rng.randrange(4)}", rng.choice((1, 2)), periods[pi])
            iid = f"I{seed}-{step}"
            s.append(("issue", iid, k, q, wk))
            live.append((iid, k, q, wk))
            qty[k] -= q
        elif r < 0.88 and live:
            iid, ik, iq, wk = rng.choice(live)
            q = iq if rng.random() < 0.3 else rnd(iq * F(rng.randint(1, 99), 100), 6) or iq
            s.append(("ret", iid, q))
            live = [x for x in live if x[0] != iid]       # one return per issue keeps the model simple
            if wk[2] == periods[pi]:
                qty[ik] += q
        elif r < 0.95:
            k2 = (k[0], "W2" if k[1] == "W1" else "W1")
            q = rnd(qty[k] * F(rng.randint(1, 100), 100), 6) or qty[k]
            s.append(("xfer", k, k2, q, "value"))
            qty[k] -= q
            qty[k2] += q
        else:
            q = rnd(qty[k] * F(rng.randint(1, 100), 100), 6) or qty[k]
            s.append(("adjc", k, q))
    return s


print("\n== 5. Randomised stress (300 seeds)")
worst = {p: {"bin_vs_sle": F(0), "gl_vs_sle": F(0), "gl_wip_vs_engine": F(0), "wip_vs_sle": F(0), "round_acct": F(0),
             "zero_qty_residual": F(0), "wip_key_err": F(0)} for p in POLICIES}
keys_total = 0
keys_off = {p: 0 for p in POLICIES}
p2_identity_fail = []
p2_round_ratio = F(0)
first_hit = {p: [] for p in POLICIES}
moves = 0
for seed in range(1, 301):
    st = random_stream(seed)
    ref, _ = run(st, "PX")
    keys_total += len(ref.wip)
    for p in POLICIES:
        led, _ = run(st, p)
        worst[p]["wip_key_err"] = max(worst[p]["wip_key_err"], wip_key_error(led, ref))
        keys_off[p] += sum(1 for k, v in ref.wip.items() if abs(rnd(led.wip.get(k, F(0)), 2) - rnd(v, 2)) >= H)
        if p == "P0":
            moves += led.n
        for m in led.max:
            worst[p][m] = max(worst[p][m], led.max[m])
        if p == "P2":
            for key, b in led.bins.items():
                if led.gl_inv.get(key, F(0)) != rnd(b[1], 2):
                    p2_identity_fail.append((seed, key))
            for k, v in led.wip.items():
                if led.gl_wip.get(k, F(0)) != rnd(v, 2):
                    p2_identity_fail.append((seed, k))
            p2_round_ratio = max(p2_round_ratio, abs(led.gl_round) / (len(led.bins) + len(led.wip)))
        if "gl_vs_sle" in led.first:
            first_hit[p].append(led.first["gl_vs_sle"])
        if p == "P3":
            for key, b in led.bins.items():
                if b[0] == 0 and b[1] != 0:
                    FAILS.append(f"seed {seed} P3 residual at zero quantity {key}")
                if b[1] < 0:
                    FAILS.append(f"seed {seed} P3 negative bin value {key}")
print(f"  movements simulated per policy: {moves:,}; WIP keys (MO, stage, period): {keys_total:,}")
print(f"  {'policy':6} {'bin-SLE':>9} {'GL-SLE':>9} {'GLwip-eng':>10} {'WIP-SLE':>10} {'round acct':>11} {'0-qty rest':>10} "
      f"{'seeds GL>=0.01':>15} {'median 1st':>10} {'WIP key vs exact':>16} {'keys off':>9}")
for p in POLICIES:
    w = worst[p]
    fh = sorted(first_hit[p])
    med = fh[len(fh) // 2] if fh else "-"
    print(f"  {p:6} {fmt(w['bin_vs_sle']):>9} {fmt(w['gl_vs_sle']):>9} {fmt(w['gl_wip_vs_engine']):>10} "
          f"{fmt(w['wip_vs_sle'], 6):>10} {fmt(w['round_acct']):>11} {fmt(w['zero_qty_residual']):>10} "
          f"{len(fh):>15} {str(med):>10} {fmt(w['wip_key_err'], 2):>16} {keys_off[p]:>9}")
for p in ("P3", "P4"):
    check(f"stress: {p} keeps every invariant at exactly zero in all 300 seeds",
          all(v == 0 for k, v in worst[p].items() if k != "wip_key_err"))
print(f"  MEASURE WIP keys off the exact path by >= 0.01: P3 {keys_off['P3']} ({100 * keys_off['P3'] / keys_total:.1f}%), "
      f"P4 {keys_off['P4']} ({100 * keys_off['P4'] / keys_total:.1f}%), P2 {keys_off['P2']} ({100 * keys_off['P2'] / keys_total:.1f}%)")
check("stress: P4 (cumulative per consumer stream at source) does NOT fix it: still > 40% of keys off",
      keys_off["P4"] * 100 > keys_total * 40, f'{keys_off["P4"]} keys')
check("stress: P2 per-key identities hold in every seed (journal = round2(bin value), WIP journal = round2(cost_material))",
      not p2_identity_fail, f"{len(p2_identity_fail)} failures")
check("stress: P2 rounding account stays within half a halala x keys touched",
      p2_round_ratio <= F(1, 200), f"worst |balance| / keys = {float(p2_round_ratio):.6f}; worst balance {fmt(worst['P2']['round_acct'])}")
check("stress: P2 journal-vs-SLE never exceeds half a halala x inventory keys (6)",
      worst["P2"]["gl_vs_sle"] <= F(6, 200), fmt(worst["P2"]["gl_vs_sle"]))
check("stress: P0 and P1 both reach a 0.01 journal-vs-SLE gap", bool(first_hit["P0"]) and bool(first_hit["P1"]))


# ======================================================================================================================
# 6. Worked example R1 (quoted in the paper): 3 units worth 10.00, three issues of 1 unit (MO1, MO2, MO2; the last takes all).
# ======================================================================================================================
print("\n== 6. Worked example R1")
ex = {}
for p in ("P1", "P2", "P3"):
    led = Ledger(p)
    led.receipt(("E", "W1"), F(3), value=F(10))
    lines = []
    for iid, wk in (("E1", "MO1"), ("E2", "MO2"), ("E3", "MO2")):
        g_inv, g_wip, g_r = sum(led.gl_inv.values(), F(0)), dict(led.gl_wip), led.gl_round
        led.issue(iid, ("E", "W1"), F(1), (wk, 1, "2026-12"))
        k = (wk, 1, "2026-12")
        lines.append((iid, wk, -led.issues[iid][4], -(sum(led.gl_inv.values(), F(0)) - g_inv),
                      led.gl_wip[k] - g_wip.get(k, F(0)), led.gl_round - g_r))
    ex[p] = (led, lines)
    print(f"  {p}: " + "; ".join(f"{i} {w}: SLE {fmt(v)} Cr inv {fmt(c, 2)} Dr WIP {fmt(d, 2)} rounding {fmt(r, 2)}"
                                 for i, w, v, c, d, r in lines))
    print(f"      inventory journal left {fmt(sum(led.gl_inv.values(), F(0)), 2)} with 0 units; "
          f"WIP journal MO1 {fmt(led.gl_wip[('MO1', 1, '2026-12')], 2)} / engine {fmt(rnd(led.wip[('MO1', 1, '2026-12')], 2), 2)}, "
          f"MO2 {fmt(led.gl_wip[('MO2', 1, '2026-12')], 2)} / engine {fmt(rnd(led.wip[('MO2', 1, '2026-12')], 2), 2)}; "
          f"rounding account {fmt(led.gl_round, 2)}")
l1, l2, l3 = ex["P1"][0], ex["P2"][0], ex["P3"][0]
check("R1 P1: per-movement rounding leaves 0.01 in the inventory journal with no stock",
      sum(l1.gl_inv.values(), F(0)) == H)
check("R1 P2: inventory journal 0.00, WIP journal = engine for MO1 (3.33) and MO2 (6.67), rounding line 0.01 on E2 then -0.01 on E3",
      sum(l2.gl_inv.values(), F(0)) == 0 and l2.gl_wip[("MO1", 1, "2026-12")] == F("3.33")
      and l2.gl_wip[("MO2", 1, "2026-12")] == F("6.67") and [x[5] for x in ex["P2"][1]] == [0, H, -H])
check("R1 P3: 3.33 + 3.34 + 3.33, all ledgers tie, no rounding line",
      [x[2] for x in ex["P3"][1]] == [F("3.33"), F("3.34"), F("3.33")] and l3.gl_round == 0)



# ======================================================================================================================
# REVISION 1 (owner review of #348, 2026-12-06): P2 as journal entries with explicit lines, and the three review points.
#   P1-a  repeated partial returns: cumulative rounding per original issue (rev0: each return rounded on its own).
#   P1-b  external documents: every journal line at 2 dp, the counter line included (rev0: counter = the 4 dp amount);
#         the rounding-account "cap" replaced by an exact identity; multi-line documents.
#   P2    cutover: opening balance per account, reconciliation before and after, backdated movements, history untouched.
# "before" = rev0 behaviour, "after" = rev1 rule. Every case runs both and asserts what each one shows.
# ======================================================================================================================


class P2Ledger:
    def __init__(self, rev=1, inv_account=None, linked=None, ever_linked=None, warehouse=None):
        self.rev = rev
        self._wh_fn = warehouse or (lambda key: key)   # bin key -> warehouse (default: one bin per warehouse)
        self.map_hist = {}      # rev5+: warehouse -> [(date, seq, account)] of effective mapping changes, in posting order
        self.remap_seq = 0      # rev7: an independent sequence of mapping-change events, unique even for an empty warehouse
        self.read_reversed = False   # test switch: the store returns mapping history in another physical order
        self.ever_linked = set(ever_linked or ())   # rev4: accounts linked to a warehouse at any time (mapping history)
        self.linked = set(linked or ())   # rev3: inventory accounts linked to warehouses (mapping), with or without bins
        self.cm_src = {}                  # rev3: WIP key -> cost_material explained by source rows (historical issues)
        self._acct_fn = inv_account or (lambda key: "INV")  # bin key -> inventory account (the warehouse mapping)
        self.map_override = {}                              # remap(): the mapping after a change, per warehouse
        self.bins = {}          # key -> [qty, value]  (value chained at 4 dp)
        self.rows = []          # SLE: dict(seq, key, date, svd, gl, kind, doc, hist)
        self.cm = {}            # WIP key -> cost_material (4 dp values, ت3)
        self.lines = []         # journal lines: (entry, date, account, signed amount, source)
        self.entries = 0
        self.issues = {}        # iid -> dict(key, qty, value, wkey, returned_qty, returned_value)
        self.docs = []          # (counter signed line, exact signed inventory value) per document and counter account
        self.cutover = None     # (date, seq)
        self.seq = 0
        self.opening = {}       # account -> opening balance at cutover
        self.hist_accounts = set()    # accounts with history at cutover (rev2: these must have an opening)
        self.round_c = (F(0), F(0))   # rounding account and its identity at cutover

    # -- helpers ------------------------------------------------------------------------------------------------------
    def acct(self, key):
        return self.map_override.get(self._wh_fn(key), self._acct_fn(key))

    def wh(self, key):
        return self._wh_fn(key)

    def _bin(self, key):
        return self.bins.setdefault(key, [F(0), F(0)])

    def _row(self, key, date, svd, kind, doc=None, hist=False):
        self.seq += 1
        r = {"seq": self.seq, "key": key, "date": date, "svd": svd, "gl": None, "kind": kind, "doc": doc, "hist": hist,
             "acct": self.acct(key)}                     # rev5: the account in force when the row is posted
        self.rows.append(r)
        return r

    def _entry(self, date, lines, source):
        """lines: list of (account, signed amount); a rounding line closes the entry. All lines must be at 2 dp."""
        self.entries += 1
        tot = sum((a for _, a in lines), F(0))
        if tot != 0:
            lines = lines + [("ROUND", -tot)]
        for acc, amt in lines:
            if amt != 0:
                self.lines.append((self.entries, date, acc, amt, source))
        return lines

    def _guard_date(self, date, keys=()):
        if self.cutover and date < self.cutover[0]:
            return "INVENTORY_DATE_BEFORE_CUTOVER"
        if self.rev >= 6:   # rev6 (review 5): a movement dated before its warehouse's last mapping change is refused
            for key in keys:
                last = self.last_remap(self.wh(key))
                if last and date < last[0]:
                    return "INVENTORY_DATE_BEFORE_REMAP"
        return None

    def _move(self, key, date, svd, kind, doc=None):
        """Chain the bin; return (row, inventory journal amount for this row)."""
        b = self._bin(key)
        before = b[1]
        b[1] = b[1] + svd
        r = self._row(key, date, svd, kind, doc)
        r["gl"] = rnd(b[1], 2) - rnd(before, 2)
        return r, r["gl"]

    def _wip(self, wkey, delta):
        before = self.cm.get(wkey, F(0))
        self.cm[wkey] = before + delta
        return rnd(self.cm[wkey], 2) - rnd(before, 2)

    # -- writers ------------------------------------------------------------------------------------------------------
    def receipt_doc(self, date, doc, lines, counter="GRNI"):
        """lines: [(key, qty, amount)] with the document's own (possibly 4 dp) line amounts."""
        err = self._guard_date(date, [k for k, _, _ in lines])
        if err:
            return err
        inv = {}
        exact = F(0)
        full = F(0)
        for key, qty, amount in lines:
            svd = rnd(amount, 4)
            self._bin(key)[0] += qty
            _, g = self._move(key, date, svd, "receipt", doc)
            inv[self.acct(key)] = inv.get(self.acct(key), F(0)) + g
            exact += svd
            full += amount
        if self.rev == 0:
            ctr = -exact                  # rev0: the 4 dp amount
        elif self.rev == 1:
            ctr = -rnd(exact, 2)          # rev1: the 4 dp total rounded again to 2 dp (double rounding)
        else:
            ctr = -rnd(full, 2)           # rev2: the document's exact amount (qty x price) rounded once to 2 dp
        self.docs.append((ctr, exact))
        self._entry(date, [(a, v) for a, v in inv.items()] + [(counter, ctr)], doc)
        return "OK"

    def issue(self, iid, key, qty, wkey, date):
        err = self._guard_date(date, [key])
        if err:
            return err
        b = self._bin(key)
        exact = qty * b[1] / b[0]
        svd = -b[1] if qty == b[0] else rnd(-exact, 4)
        b[0] -= qty
        _, g = self._move(key, date, svd, "issue", iid)
        w = self._wip(wkey, -svd)
        self.issues[iid] = {"key": key, "qty": qty, "value": -svd, "wkey": wkey, "rq": F(0), "rv": F(0)}
        self._entry(date, [(self.acct(key), g), ("WIP", w)], iid)
        return "OK"

    def ret(self, iid, qty, date):
        err = self._guard_date(date, [self.issues[iid]["key"]])
        if err:
            return err
        i = self.issues[iid]
        if i["rq"] + qty > i["qty"]:
            return "MFG_ISSUE_RETURN_EXCEEDS_ISSUE"            # 207 refuses this today (both revisions keep the guard)
        if self.rev == 0:
            value = rnd(i["value"] * qty / i["qty"], 4)        # rev0 (and 207 today): each return on its own
        elif i["rq"] + qty == i["qty"]:
            value = i["value"] - i["rv"]                       # the last return takes exactly what is left
        else:
            value = rnd(i["value"] * (i["rq"] + qty) / i["qty"], 4) - i["rv"]   # cumulative per original issue
        i["rq"] += qty
        i["rv"] += value
        self._bin(i["key"])[0] += qty
        _, g = self._move(i["key"], date, value, "return", iid)
        w = self._wip(i["wkey"], -value)
        self._entry(date, [(self.acct(i["key"]), g), ("WIP", w)], iid)
        return "OK"

    # -- history and cutover ------------------------------------------------------------------------------------------
    def hist_p0_receipt(self, key, qty, amount, date, journal=None):
        """journal: the amount the old writer posted for this row (default: the document at 2 dp)."""
        b = self._bin(key)
        b[0] += qty
        b[1] = rnd(b[1] + amount, 4)
        r = self._row(key, date, rnd(amount, 4), "receipt", hist=True)
        r["hj"] = rnd(amount, 2) if journal is None else journal
        r["qty"], r["amt"] = qty, amount                                   # kept for the rev3 replay of the old writer

    def hist_p0_issue(self, key, qty, wkey, date):
        b = self._bin(key)
        exact = qty * b[1] / b[0]
        b[0] -= qty
        b[1] = rnd(b[1] - exact, 4)
        r = self._row(key, date, rnd(-exact, 4), "issue", hist=True)
        r["hj"] = None                                                   # M192 today: no journal entry
        r["qty"], r["wip"], r["wkey"] = qty, rnd(exact, 6), wkey
        self.cm[wkey] = self.cm.get(wkey, F(0)) + rnd(exact, 6)        # 192/207 today: 6 dp into the WIP log
        self.cm_src[wkey] = self.cm_src.get(wkey, F(0)) + rnd(exact, 6)

    def cutover_report(self, hist_gl):
        """rev2 ت8(ب): per account, the journal before cutover minus what the historical rows explain (journalised rows at
        their posted amounts). Unjournalised issues, bin drift and rounding are named items; the rest is unexplained."""
        explained = {}
        for r in self.rows:
            if r["hist"] and r.get("hj") is not None:
                acc = self.acct(r["key"])
                explained[acc] = explained.get(acc, F(0)) + r["hj"]
        accounts = set(hist_gl) | set(explained)
        return {acc: hist_gl.get(acc, F(0)) - explained.get(acc, F(0)) for acc in accounts}

    def do_cutover(self, date, hist_gl, classified=None, drift_classified=None, _fault=None):
        """hist_gl: {account: balance} of the journal before cutover (lines dated before the cutover date).
        classified (rev2): {account: (amount, counter account)} approved by the owner for an unexplained difference.
        drift_classified (rev3): {bin key: (amount, counter account)} approved by the owner for a bin drift that the
        old writer's arithmetic does not reproduce. _fault: test-only defect injected into the entry builder, to show
        that the final check (rev3) catches a builder error the earlier checks cannot see."""
        if self.rev >= 3:
            return self._do_cutover_rev3(date, hist_gl, classified or {}, drift_classified or {}, _fault)
        classified = classified or {}
        unexplained = {}
        if self.rev >= 2:
            rep_ = self.cutover_report(hist_gl)
            unexplained = {a: v for a, v in rep_.items() if v != 0}
            for acc, v in unexplained.items():
                if acc not in classified or classified[acc][0] != v:
                    return "CUTOVER_UNEXPLAINED_DIFFERENCE"            # nothing written: no row, no line, no state
        for acc, bal in hist_gl.items():
            self.lines.append((0, date - 1, acc, bal, "history"))
        out = {"alignment": {}}
        for key, b in self.bins.items():
            drift = b[1] - sum((r["svd"] for r in self.rows if r["key"] == key), F(0))
            if drift:
                r = self._row(key, date, drift, "rounding_alignment")      # new row; stock_value unchanged
                r["gl"] = F(0)
                out["alignment"][key] = drift
        target = {}
        for key, b in self.bins.items():
            target[self.acct(key)] = target.get(self.acct(key), F(0)) + rnd(b[1], 2)
        target["WIP"] = sum((rnd(v, 2) for v in self.cm.values()), F(0))
        cur = self.balances(date - 1)
        lines = [(acc, target[acc] - cur.get(acc, F(0))) for acc in target]
        for acc, (amt, counter) in classified.items():
            if acc in unexplained:
                lines.append((counter, amt))     # the owner's classified difference, on its own line and account
        if _fault == "round_plug":
            lines.append(("SUSPENSE", F("0.03")))   # an amount with no source: the balancing line pushes it into ROUND
        out["entry"] = self._entry(date, lines, "cutover")
        out["opening"] = target
        self.opening = dict(target)
        self.hist_accounts = {self.acct(r["key"]) for r in self.rows if r["hist"]} | set(hist_gl)
        self.cutover = (date, self.seq)
        self.round_c = (self.balances().get("ROUND", F(0)),
                        -sum((rnd(b[1], 2) - b[1] for b in self.bins.values()), F(0))
                        - sum((rnd(v, 2) - v for v in self.cm.values()), F(0)))
        return out

    # -- rev3 (review 3): control-account union, forbidden classification accounts, proven drift, final check --------
    def control_accounts(self):
        """ت8(ز): the union of inventory accounts linked to warehouses, accounts of SLE rows and of bins, plus WIP."""
        inv = set(self.linked) | {self.acct(r["key"]) for r in self.rows} | {self.acct(k) for k in self.bins}
        if self.rev >= 4:
            inv |= self.ever_linked | (set(self.opening) - {"WIP"})   # rev4: unlinked historical accounts stay in
        return inv, inv | {"WIP"}

    def wip_sources(self):
        """rev4: cost_material per WIP key (order, stage, period) rebuilt independently from its source movements."""
        src = {}
        for r in self.rows:
            if r["hist"] and r["kind"] == "issue":
                src[r["wkey"]] = src.get(r["wkey"], F(0)) + r["wip"]
            elif not r["hist"] and r["kind"] in ("issue", "return"):
                w = self.issues[r["doc"]]["wkey"]
                src[w] = src.get(w, F(0)) - r["svd"]
        return src

    def replay_bin(self, key):
        """The old writer's arithmetic replayed over the bin's recorded rows (quantity, amount): the value it must hold."""
        q, v = F(0), F(0)
        for r in sorted((r for r in self.rows if r["key"] == key), key=lambda r: r["seq"]):
            if r["hist"] and r["kind"] == "receipt":
                q += r["qty"]
                v = rnd(v + r["amt"], 4)
            elif r["hist"] and r["kind"] == "issue":
                exact = r["qty"] * v / q
                q -= r["qty"]
                v = rnd(v - exact, 4)
            else:
                v += r["svd"]
        return v

    def cutover_report3(self, hist_gl):
        """Per control account (the union): journal before cutover minus what the historical rows explain."""
        _, control = self.control_accounts()
        explained = {}
        for r in self.rows:
            if r["hist"] and r.get("hj") is not None:
                explained[self.acct(r["key"])] = explained.get(self.acct(r["key"]), F(0)) + r["hj"]
        return {acc: hist_gl.get(acc, F(0)) - explained.get(acc, F(0)) for acc in control}

    def proven_rounding(self, proven_drift):
        """Every amount the cutover may put on the rounding account, each from a named source and within its bound."""
        items = []
        for key, b in self.bins.items():
            items.append(("opening rounding of bin " + key, rnd(b[1], 2) - b[1], F(1, 200)))
        for w, v in self.cm.items():
            items.append(("opening rounding of WIP " + w, rnd(v, 2) - v, F(1, 200)))
        for key, d in proven_drift.items():
            n = sum(1 for r in self.rows if r["key"] == key)
            items.append(("old-writer drift of bin " + key + " (replayed)", d, F(1, 10000) * n))
        for r in self.rows:
            if r["hist"] and r.get("hj") is not None:
                items.append((f"historical document row {r['seq']} (4 dp vs posted)", r["svd"] - r["hj"], F(1, 200)))
            elif r["hist"] and r["kind"] == "issue":
                items.append((f"unposted issue row {r['seq']} (SLE 4 dp vs WIP 6 dp)", r["svd"] + r["wip"], F(1, 10000)))
        return items

    def _rev4_validate(self, classified, drift_classified):
        """rev4: classification amounts at the halala only; WIP per key equal to the net of its own sources."""
        for amount, _ in list(classified.values()) + list(drift_classified.values()):
            if amount != rnd(amount, 2):
                return "CUTOVER_CLASSIFICATION_NOT_HALALA"            # a journal line cannot carry it
        src = self.wip_sources()
        if any(self.cm.get(w, F(0)) != src.get(w, F(0)) for w in set(self.cm) | set(src)):
            return "CUTOVER_WIP_UNEXPLAINED"                          # per key, even when the totals agree
        return None

    def _rev3_validate(self, hist_gl, classified, drift_classified):
        """ت8(ب)(ج): forbidden classification accounts, unexplained journal differences, bin drift proven or classified.
        Returns an error code, or (unexplained, proven drift, explicit drift)."""
        _, control = self.control_accounts()
        forbidden = control | {"ROUND"}
        for _, (_, counter) in list(classified.items()) + list(drift_classified.items()):
            if counter in forbidden:
                return "CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN"     # even when the amount matches exactly
        if self.rev >= 4:
            err = self._rev4_validate(classified, drift_classified)
            if err:
                return err
        unexplained = {a: v for a, v in self.cutover_report3(hist_gl).items() if v != 0}
        for acc, v in unexplained.items():
            if acc not in classified or classified[acc][0] != v:
                return "CUTOVER_UNEXPLAINED_DIFFERENCE"
        proven, explicit = {}, {}
        for key, b in self.bins.items():
            drift = b[1] - sum((r["svd"] for r in self.rows if r["key"] == key), F(0))
            if not drift:
                continue
            if self.replay_bin(key) == b[1]:
                proven[key] = drift                                   # the old writer's own rounding, shown by replay
            elif key in drift_classified and drift_classified[key][0] == drift:
                explicit[key] = drift                                 # the owner's explicit treatment
            else:
                return "CUTOVER_BIN_DRIFT_UNEXPLAINED"
        return unexplained, proven, explicit

    def _rev3_final_check(self, date, entry, target, proven):
        """ت8(ح): no residual on any control account; ROUND equals the proven-source items, each within its bound."""
        items = self.proven_rounding(proven)
        expected_round = -sum((v for _, v, _ in items), F(0))
        posted_round = sum((a for acc, a in entry if acc == "ROUND"), F(0))
        after = self.balances(date)
        residual = {acc: after.get(acc, F(0)) - target[acc] for acc in target if after.get(acc, F(0)) != target[acc]}
        out_of_bound = [n for n, v, bound in items if abs(v) > bound]
        not_2dp = [(acc, a) for acc, a in entry if a != rnd(a, 2)] if self.rev >= 4 else []
        if residual or posted_round != expected_round or out_of_bound or not_2dp:
            return None, {"residual": residual, "round_posted": posted_round, "round_proven": expected_round,
                          "out_of_bound": out_of_bound, "not_2dp": not_2dp}
        return items, None

    def _do_cutover_rev3(self, date, hist_gl, classified, drift_classified, fault):
        checked = self._rev3_validate(hist_gl, classified, drift_classified)
        if isinstance(checked, str):
            return checked
        unexplained, proven, explicit = checked
        inv_ctrl, _ = self.control_accounts()
        saved = copy.deepcopy({k: v for k, v in self.__dict__.items() if k != "acct"})
        for acc, bal in hist_gl.items():
            self.lines.append((0, date - 1, acc, bal, "history"))
        out = {"alignment": {}}
        for key, d in list(proven.items()) + list(explicit.items()):
            r = self._row(key, date, d, "rounding_alignment" if key in proven else "classified_alignment")
            r["gl"] = F(0) if key in proven else d
            out["alignment"][key] = d
        target = {acc: F(0) for acc in inv_ctrl}
        for key, b in self.bins.items():
            target[self.acct(key)] += rnd(b[1], 2)
        target["WIP"] = sum((rnd(v, 2) for v in self.cm.values()), F(0))
        cur = self.balances(date - 1)
        lines = [(acc, target[acc] - cur.get(acc, F(0))) for acc in sorted(target)]
        if fault == "drop_account":
            lines = [ln for ln in lines if ln[0] != "INV-X"]          # a builder that forgets one control account
        for acc, (amt, counter) in classified.items():
            if acc in unexplained:
                lines.append((counter, amt))
        for key, (amt, counter) in drift_classified.items():
            if key in explicit:
                lines.append((counter, -amt))
        if fault == "round_plug":
            lines.append(("SUSPENSE", F("0.03")))
        if fault == "sub_halala_pair":
            lines += [("SUSPENSE", F("0.005")), ("SUSPENSE-2", F("-0.005"))]   # balanced, off control, below a halala
        entry = self._entry(date, lines, "cutover")
        # ت8(ح) final check, inside the same transaction: any failure undoes everything above
        items, failure = self._rev3_final_check(date, entry, target, proven)
        if failure:
            self.__dict__.update(saved)
            return ("CUTOVER_FINAL_CHECK_FAILED", failure)
        out["entry"] = entry
        out["opening"] = target
        out["round_items"] = items
        self.opening = dict(target)
        self.hist_accounts = {self.acct(r["key"]) for r in self.rows if r["hist"]} | set(hist_gl) | inv_ctrl
        self.cutover = (date, self.seq)
        self.round_c = (self.balances().get("ROUND", F(0)),
                        -sum((rnd(b[1], 2) - b[1] for b in self.bins.values()), F(0))
                        - sum((rnd(v, 2) - v for v in self.cm.values()), F(0)))
        return out

    def remap(self, wh, new_account, date):
        """Change a warehouse's inventory account. rev4: only the mapping changes. rev5: the move is a dated event:
        a reclass entry of round2(bin) from the old account to the new one, carried by two zero-value SLE rows per bin
        whose gl_amount is the reclass, so history keeps its accounts and both reconciliations stay exact. Like every other
        writer, a change dated before the cutover is refused with no effect (ت8هـ; Codex review of ce325b47).
        rev6 (review 5): every check runs before any write, and a refusal leaves no row, line, mapping or history:
        not before the warehouse's last effective change, not before its latest posted movement, and never to a
        historical account whose opening is missing."""
        err = self._remap_guard(wh, new_account, date)
        if err:
            return err
        keys = sorted(k for k in self.bins if self.wh(k) == wh)
        old = self.acct(keys[0]) if keys else self.map_override.get(wh, self._acct_fn(wh))
        if self.rev >= 5 and new_account != old:
            v = F(0)
            for key in keys:
                b = rnd(self._bin(key)[1], 2)
                self._row(key, date, F(0), "remap_out")["gl"] = -b
                v += b
            self.map_override[wh] = new_account
            for key in keys:
                self._row(key, date, F(0), "remap_in")["gl"] = rnd(self._bin(key)[1], 2)
            self.linked.add(new_account)
            self._entry(date, [(new_account, v), (old, -v)], "remap")
            if self.rev >= 7:
                self.remap_seq += 1                             # its own sequence: never shared with SLE rows
                self.map_hist.setdefault(wh, []).append((date, self.remap_seq, new_account))
            else:
                self.map_hist.setdefault(wh, []).append((date, self.seq, new_account))   # rev5/6: last SLE seq
        else:
            self.map_override[wh] = new_account
            self.linked.add(new_account)
        return "OK"

    def _remap_guard(self, wh, new_account, date):
        if self.rev >= 5 and self._guard_date(date):
            return self._guard_date(date)
        if self.rev < 6:
            return None
        last = self.last_remap(wh)
        if last and date < last[0]:
            return "INVENTORY_REMAP_BEFORE_LAST_REMAP"          # mapping changes of one warehouse are dated in order
        last_move = max((r["date"] for r in self.rows if self.wh(r["key"]) == wh
                         and r["kind"] not in ("remap_out", "remap_in")), default=None)
        if last_move is not None and date < last_move:
            return "INVENTORY_REMAP_BEFORE_LAST_MOVEMENT"       # never reclassify a balance that did not exist on that date
        if self.cutover and new_account in self.hist_accounts and new_account not in self.opening:
            return "CUTOVER_OPENING_MISSING"                    # refused before any write, not found later by the recon
        return None

    def _read_hist(self, wh):
        """The mapping history as the store returns it (a set: no physical order may be relied on)."""
        h = list(self.map_hist.get(wh, []))
        return h[::-1] if self.read_reversed else h

    def last_remap(self, wh):
        h = self._read_hist(wh)
        if not h:
            return None
        if self.rev >= 7:
            return max(h, key=lambda t: (t[0], t[1]))         # rev7: (date, event sequence) is a total order
        return h[-1]                                           # rev5/6: the last one read

    def mapping_at(self, wh, asof):
        """The account in force for a warehouse at the end of a date: its last effective change dated <= asof.
        rev6: ordered by (date, last SLE seq), which ties for an empty warehouse, so the read order decides.
        rev7: ordered by (date, event sequence), unique, so the result never depends on the read order."""
        acc = self._acct_fn(wh)
        for d, _, a in sorted(self._read_hist(wh), key=lambda t: (t[0], t[1])):
            if d <= asof:
                acc = a
        return acc

    def replayed_amounts(self, key):
        """rev7 oracle helper: the journal amount of each movement row of a bin, rebuilt from the recorded values alone,
        replayed in insertion order (cumulative round2 before and after); never reads the stored gl_amount."""
        out, c = {}, F(0)
        for r in sorted((r for r in self.rows if r["key"] == key and r["kind"] not in ("remap_out", "remap_in")),
                        key=lambda r: r["seq"]):
            out[r["seq"]] = rnd(c + r["svd"], 2) - rnd(c, 2)
            c += r["svd"]
        return out

    def expected_by_mapping(self, asof):
        """Independent oracle for review 5 (ledgers with no history before cutover): what each inventory account must
        hold at the end of a date. rev6: Σ round2(bin value at that date); rev7: Σ of each movement's amount replayed
        from the recorded values in insertion order (review 6), over the bins of the warehouses mapped to it on that
        date. It reads only movement values, dates, insertion order and the dated mapping; never gl_amount, never the
        stored row account."""
        out = {acc: F(0) for acc in self.control_accounts()[0]}
        for key in self.bins:
            acc = self.mapping_at(self.wh(key), asof)
            if self.rev >= 7:   # rev7: cumulative rounding in insertion order, summed over the rows dated <= asof
                amt = self.replayed_amounts(key)
                v = sum((amt[r["seq"]] for r in self.rows if r["seq"] in amt and r["date"] <= asof), F(0))
            else:               # rev6: round2 of the value at the date, wrong once a movement is backdated
                v = rnd(sum((r["svd"] for r in self.rows if r["key"] == key and r["date"] <= asof), F(0)), 2)
            out[acc] = out.get(acc, F(0)) + v
        return out

    def close_year(self, date, account="ROUND", equity="RETAINED_EARNINGS"):
        """Year-end closing of a P&L account into retained earnings; the entry is flagged so the identity can set it apart."""
        bal = self.balances(date).get(account, F(0))
        if bal:
            self.entries += 1
            self.lines.append((self.entries, date, account, -bal, "year_close"))
            self.lines.append((self.entries, date, equity, bal, "year_close"))
        return bal

    # -- reading ------------------------------------------------------------------------------------------------------
    def balances(self, asof=None):
        bal = {}
        for _, d, acc, amt, _ in self.lines:
            if asof is None or d <= asof:
                bal[acc] = bal.get(acc, F(0)) + amt
        return bal

    def all_lines_2dp(self):
        return all(amt == rnd(amt, 2) for _, _, _, amt, _ in self.lines)

    def entries_balanced(self):
        tot = {}
        for e, _, _, amt, _ in self.lines:
            tot[e] = tot.get(e, F(0)) + amt
        return all(v == 0 for e, v in tot.items() if e != 0)

    def recon_now(self):
        """Inventory accounts = Σ round2(bin) per account; WIP = Σ round2(cost_material); rounding = exact identity."""
        bal = self.balances()
        inv = {acc: F(0) for acc in sorted(self.control_accounts()[0])} if self.rev >= 4 else {}   # rev4: the same union
        for key, b in self.bins.items():
            inv[self.acct(key)] = inv.get(self.acct(key), F(0)) + rnd(b[1], 2)
        diffs = {acc: bal.get(acc, F(0)) - v for acc, v in inv.items()}
        diffs["WIP"] = bal.get("WIP", F(0)) - sum((rnd(v, 2) for v in self.cm.values()), F(0))
        expected_round = (-sum((rnd(b[1], 2) - b[1] for b in self.bins.values()), F(0))
                          - sum((rnd(v, 2) - v for v in self.cm.values()), F(0))
                          - sum((c + x for c, x in self.docs), F(0)))
        rnd_bal = bal.get("ROUND", F(0))
        if self.rev >= 2:   # rev2: closing entries are set apart; the identity is about rounding activity, not closings
            rnd_bal -= sum((a for _, _, acc, a, src in self.lines if acc == "ROUND" and src == "year_close"), F(0))
        if self.cutover is None:
            diffs["ROUND"] = rnd_bal - expected_round
        else:   # after cutover the identity runs from the cutover state (documents before it are history)
            diffs["ROUND"] = (rnd_bal - self.round_c[0]) - (expected_round - self.round_c[1])
        return diffs, expected_round

    def recon_asof_rev0(self, asof):
        """rev0 formula applied at a date: Σ round2(Σ svd of rows dated <= asof) per bin."""
        bal = self.balances(asof)
        sub = {}
        for key in self.bins:
            s = sum((r["svd"] for r in self.rows if r["key"] == key and r["date"] <= asof), F(0))
            sub[self.acct(key)] = sub.get(self.acct(key), F(0)) + rnd(s, 2)
        return {acc: bal.get(acc, F(0)) - v for acc, v in sub.items()}

    def recon_asof_rev1(self, asof):
        """rev1: account at a date = opening at cutover + Σ gl_amount of post-cutover rows dated <= asof (ت6ج)."""
        bal = self.balances(asof)
        out = {acc: F(0) for acc in sorted(self.control_accounts()[0])} if self.rev >= 4 else {}   # rev4: the same union
        cdate, cseq = self.cutover
        if self.rev >= 5:   # rev5: each row counts on the account stored at posting, never on today's mapping
            for r in self.rows:
                if r["seq"] > cseq and r["date"] <= asof:
                    out[r["acct"]] = out.get(r["acct"], F(0)) + r["gl"]
        else:
            for key in self.bins:
                acc = self.acct(key)
                post = sum((r["gl"] for r in self.rows if r["key"] == key and r["seq"] > cseq and r["date"] <= asof), F(0))
                out[acc] = out.get(acc, F(0)) + post
        res = {}
        for acc, post in out.items():
            if asof < cdate:
                res[acc] = None
            elif acc in self.opening:
                res[acc] = bal.get(acc, F(0)) - (self.opening[acc] + post)
            elif self.rev < 2:
                res[acc] = bal.get(acc, F(0)) - (self.opening[acc] + post)          # rev1: KeyError, no rule
            elif acc in self.hist_accounts:
                res[acc] = "CUTOVER_OPENING_MISSING"     # an account with history but no opening: an error, never zero
            else:
                res[acc] = bal.get(acc, F(0)) - post     # created after cutover: its opening is zero by definition
        return res


def lines_of(led, source):
    return [(acc, amt) for _, _, acc, amt, src in led.lines if src == source]


def f2(x):
    return f"{float(x):,.2f}"


def f4(x):
    return f"{float(x):,.4f}"


# ---- P1-a: repeated partial returns ------------------------------------------------------------------------------------
print("\n== 7. Review P1-a: three single-unit returns of a 3-unit issue (values 10.00 and 20.00), then a fourth return")
for total in (F(10), F(20)):
    res = {}
    for rev in (0, 1):
        led = P2Ledger(rev)
        led.receipt_doc(1, "R", [("M", F(9), total * 3)])          # 9 units, so 3 units cost exactly `total`
        v0 = led.bins["M"][1]
        led.issue("I", "M", F(3), "MO1", 2)
        rets = [led.ret("I", F(1), 3) for _ in range(3)]
        fourth = led.ret("I", F(1), 3)
        vals = [r["svd"] for r in led.rows if r["kind"] == "return"]
        bal = led.balances()
        res[rev] = (led.bins["M"][1] - v0, led.cm["MO1"], bal.get("WIP", F(0)), fourth, vals, bal.get("ROUND", F(0)))
        tag = "before (rev0)" if rev == 0 else "after (rev1) "
        print(f"  {f2(total)} {tag}: issue {f4(led.issues['I']['value'])}, returns {', '.join(f4(v) for v in vals)}; "
              f"stock vs original {f4(res[rev][0])}; WIP log {f4(res[rev][1])}; WIP journal {f2(res[rev][2])}; "
              f"4th return: {fourth}")
    b, a = res[0], res[1]
    check(f"P1-a {f2(total)} before: stock not restored and WIP log not zero (each return rounded on its own)",
          b[0] != 0 and b[1] != 0, f"stock {f4(b[0])}, WIP {f4(b[1])}")
    check(f"P1-a {f2(total)} after: stock back to its original value, WIP log 0.0000, WIP journal 0.00, rounding 0.00",
          a[0] == 0 and a[1] == 0 and a[2] == 0 and a[5] == 0, f"returns {', '.join(f4(v) for v in a[4])}")
    check(f"P1-a {f2(total)}: the fourth return is refused (MFG_ISSUE_RETURN_EXCEEDS_ISSUE)",
          a[3] == "MFG_ISSUE_RETURN_EXCEEDS_ISSUE")

# ---- P1-b: external documents ------------------------------------------------------------------------------------------
print("\n== 8. Review P1-b: three independent receipts of 1.0049 on one bin; one three-line document")
for rev in (0, 1):
    led = P2Ledger(rev)
    for n in range(3):
        led.receipt_doc(1 + n, f"R{n + 1}", [("M", F(1), F("1.0049"))])
    tag = "before (rev0)" if rev == 0 else "after (rev1) "
    for n in range(3):
        ls = lines_of(led, f"R{n + 1}")
        print(f"  {tag} R{n + 1}: " + ", ".join(f"{a} {f4(v)}" for a, v in ls))
    diffs, exp_r = led.recon_now()
    bal = led.balances()
    print(f"  {tag} inventory {f4(bal['INV'])} vs Σ round2(bin) {f2(rnd(led.bins['M'][1], 2))}; rounding account "
          f"{f4(bal.get('ROUND', F(0)))}, expected by identity {f4(exp_r)}; rev0 cap 0.005 x keys = 0.0050")
    if rev == 0:
        check("P1-b before: counter lines carry 1.0049 (not 2 dp)", not led.all_lines_2dp())
    else:
        check("P1-b after: every line at 2 dp; inventory 1.00 / 1.01 / 1.00, counter 1.00 x3, rounding -0.01 on R2",
              led.all_lines_2dp() and led.entries_balanced()
              and [v for a, v in lines_of(led, "R2")] == [F("1.01"), F("-1.00"), F("-0.01")]
              and bal["ROUND"] == F("-0.01"))
        check("P1-b after: rounding account = its exact identity (-0.0100); the rev0 cap (0.005 x 1 key) would have raised "
              "a false alarm", bal["ROUND"] == exp_r and abs(bal["ROUND"]) > F(1, 200))
for rev in (0, 1):
    led = P2Ledger(rev, inv_account=lambda k: "INV-PACK" if k == "Z" else "INV-RM")
    led.receipt_doc(1, "GRN-3", [("X", F(1), F("1.0049")), ("Y", F(1), F("1.0049")), ("Z", F(1), F("1.0049"))])
    ls = lines_of(led, "GRN-3")
    tag = "before (rev0)" if rev == 0 else "after (rev1) "
    print(f"  {tag} GRN-3: " + ", ".join(f"{a} {f4(v)}" for a, v in ls))
    if rev == 1:
        diffs, exp_r = led.recon_now()
        check("P1-b multi-line after: INV-RM 2.00, INV-PACK 1.00, GRNI -3.01 (document total), rounding 0.01; "
              "all 2 dp; reconciliation zero", led.all_lines_2dp() and dict(ls) == {"INV-RM": F(2), "INV-PACK": F(1),
                                                                                    "GRNI": F("-3.01"), "ROUND": H}
              and all(v == 0 for v in diffs.values()))

# ---- P2: cutover, opening balance, backdated movements ------------------------------------------------------------------
print("\n== 9. Review P2: cutover with an opening balance of 100,000, a later issue of 5,000, backdated movements")
led = P2Ledger(1)
NOV, DEC = 20261100, 20261200          # dates as integers: 20261128 < 20261201
led.hist_p0_receipt("M", F(20000), F("100005.00"), 20261102)               # journalised then: Dr inventory 100,005.00
led.hist_p0_issue("M", F(1), "MO-H", 20261120)                             # M192 today: no journal entry
hist_snapshot = [dict(r) for r in led.rows]
sub_hist = sum((r["svd"] for r in led.rows), F(0))
print(f"  history: bin {f4(led.bins['M'][1])}, Σ svd {f4(sub_hist)}, WIP log MO-H {float(led.cm['MO-H']):.5f}; journal: inventory 100,005.00, WIP 0.00")
pre = {"INV": F("100005.00") - sub_hist}
print(f"  reconciliation BEFORE cutover (as of 30 Nov): inventory journal − Σ svd = {f4(pre['INV'])} "
      f"= unjournalised issue {f4(-[r for r in led.rows if r['kind'] == 'issue'][0]['svd'])} "
      f"(+ bin drift {f4(led.bins['M'][1] - sub_hist)} reported separately)")
check("P2 before cutover: the whole difference is named (unjournalised issue), nothing hidden",
      pre["INV"] == -[r for r in led.rows if r["kind"] == "issue"][0]["svd"])
co = led.do_cutover(20261201, {"INV": F("100005.00")})
print(f"  cutover 1 Dec: alignment row {', '.join(f'{k} {f4(v)}' for k, v in co['alignment'].items())}; entry "
      + ", ".join(f"{a} {f2(v)}" for a, v in co["entry"]) + "; opening " + ", ".join(f"{a} {f2(v)}" for a, v in co["opening"].items()))
check("P2 cutover: opening inventory 100,000.00 = Σ round2(bin), WIP 5.00 = Σ round2(cost_material), entry balanced",
      co["opening"] == {"INV": F("100000.00"), "WIP": F("5.00")} and led.entries_balanced() and led.all_lines_2dp())
qty5000 = F(99995, 100)
print(f"  issue of {float(qty5000):.2f} units (≈ 5,000.00) dated 3 Dec:", led.issue("I1", "M", qty5000, "MO-1", 20261203),
      f"→ SLE {f4(led.rows[-1]['svd'])}, journal " + ", ".join(f"{a} {f2(v)}" for a, v in lines_of(led, "I1")))
led.receipt_doc(20261210, "R1", [("M", F(1), F("5.0052"))])
led.issue("I2", "M", F(2, 10), "MO-1", 20261207)                          # entered after R1, dated before it
early = led.issue("I3", "M", F(1), "MO-1", 20261128)
rev0_asof = led.recon_asof_rev0(20261208)
rev1_asof = led.recon_asof_rev1(20261208)
diffs, _ = led.recon_now()
print(f"  backdated I2 (entered after R1 of 10 Dec, dated 7 Dec): as of 8 Dec, rev0 formula Σ round2(Σ svd ≤ date) "
      f"differs by {f4(rev0_asof['INV'])}; rev1 (opening + Σ gl_amount ≤ date) differs by {f4(rev1_asof['INV'])}")
print(f"  movement dated 28 Nov (before cutover): {early}")
check("P2 after cutover: reconciliation now is zero on inventory, WIP and the rounding identity",
      all(v == 0 for v in diffs.values()) and set(diffs) == {"INV", "WIP", "ROUND"}, str({k: f4(v) for k, v in diffs.items()}))
check("P2 backdated: rev0 as-of formula shows a false difference; rev1 (gl_amount per row) is exact",
      rev0_asof["INV"] != 0 and rev1_asof["INV"] == 0, f"{f4(rev0_asof['INV'])} -> {f4(rev1_asof['INV'])}")
check("P2: a movement dated before the cutover is refused and writes nothing",
      early == "INVENTORY_DATE_BEFORE_CUTOVER" and "I3" not in led.issues)
check("P2: historical rows unchanged (values, dates, order); only new rows were added",
      [dict(r) for r in led.rows[:len(hist_snapshot)]] == hist_snapshot)

# ---- rev1 stress: non-halala documents, multi-line documents, repeated returns -------------------------------------------
print("\n== 10. Rev1 stress: 200 seeds, 4 dp document amounts, multi-line documents, repeated partial returns (run under the revision-2 rules)")
worst_round = F(0)
bad = []
nret = 0
for seed in range(1, 201):
    rng = random.Random(seed)  # nosec B311 - seeded, reproducible test data; not used for any security purpose
    pled = P2Ledger(2, inv_account=lambda k: "INV-B" if k[0] == "Z" else "INV-A")
    keys = [(p, w) for p in "XYZ" for w in ("W1", "W2")]
    qty = {k: F(0) for k in keys}
    open_issues = []
    for step in range(150):
        r = rng.random()
        k = rng.choice(keys)
        if r < 0.3 or qty[k] == 0:
            n = rng.randint(1, 3)
            ls = []
            for kk in rng.sample(keys, n):
                q = F(rng.randint(1, 900))
                ls.append((kk, q, F(rng.randint(1, 10 ** 7), 10 ** 4)))      # 4 dp document line amounts
                qty[kk] += q
            pled.receipt_doc(step, f"D{step}", ls)
        elif r < 0.75:
            q = qty[k] if rng.random() < 0.1 else rnd(qty[k] * F(rng.randint(1, 60), 100), 6) or qty[k]
            iid = f"I{step}"
            pled.issue(iid, k, q, (f"MO{rng.randrange(3)}", rng.choice((1, 2))), step)
            open_issues.append(iid)
            qty[k] -= q
        elif open_issues:
            iid = rng.choice(open_issues)
            i = pled.issues[iid]
            left = i["qty"] - i["rq"]
            q = left if rng.random() < 0.4 else rnd(left * F(rng.randint(1, 99), 100), 6) or left
            if pled.ret(iid, q, step) == "OK":
                nret += 1
                qty[i["key"]] += q
        diffs, exp_r = pled.recon_now()
        if any(v != 0 for v in diffs.values()):
            bad.append((seed, step))
            break
    if not pled.entries_balanced() or not pled.all_lines_2dp():
        bad.append((seed, "lines"))
    for iid, i in pled.issues.items():
        if i["rq"] == i["qty"] and i["rv"] != i["value"]:
            bad.append((seed, iid, "fully returned issue not restored"))
    worst_round = max(worst_round, abs(pled.balances().get("ROUND", F(0))))
print(f"  returns applied: {nret:,}; worst |rounding account| {f4(worst_round)} (moves with 4 dp documents; checked by identity)")
check("rev1 stress: after every movement — inventory per account, WIP and the rounding identity all exactly zero; every line "
      "2 dp; every entry balanced; every fully returned issue restored exactly", not bad, str(bad[:3]))

# ======================================================================================================================
# REVISION 2 (owner review 2 of #348, 2026-12-06). Each case runs with the rev1 rules (expected to fail) and rev2 (to pass).
#   R2-1  cutover with an unexplained difference (stock 100, journal 99): refused with no effect (acceptance test 15).
#   R2-2  receipt 0.8 x 1.2562: no double rounding (counter 1.00, inventory 1.01, rounding credit 0.01).
#   R2-3  year-end closing of the rounding account, next year, identity still zero; the closing entry set apart.
#   R2-4  an inventory account created after cutover vs a historical account whose opening is missing.
# ======================================================================================================================
def snapshot(led):
    return (len(led.rows), len(led.lines), led.entries, led.cutover, {k: list(v) for k, v in led.bins.items()}, dict(led.cm))


print("\n== 11. Review 2, R2-1: stock 100.00, journal 99.00, no named reason")
for rev in (1, 2):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)            # posted then at 100.00
    before = snapshot(led)
    res = led.do_cutover(20261201, {"INV": F(99)})               # someone took 1.00 off the account by hand
    after = snapshot(led)
    tag = "before (rev1)" if rev == 1 else "after (rev2) "
    if rev == 1:
        print(f"  {tag}: cutover accepted; entry " + ", ".join(f"{a} {f2(v)}" for a, v in res["entry"])
              + " (the 1.00 lands in the rounding account)")
        check("R2-1 before: the unexplained 1.00 is absorbed into the rounding account (the failure the owner named)",
              isinstance(res, dict) and dict(res["entry"]).get("ROUND") == F(-1))
    else:
        print(f"  {tag}: {res}; report {({a: f2(v) for a, v in led.cutover_report({'INV': F(99)}).items()})}; state unchanged: {before == after}")
        check("R2-1 after (acceptance 15): refused CUTOVER_UNEXPLAINED_DIFFERENCE with no row, no line, no state",
              res == "CUTOVER_UNEXPLAINED_DIFFERENCE" and before == after and led.cutover is None and not led.lines)
        res2 = led.do_cutover(20261201, {"INV": F(99)}, classified={"INV": (F(-1), "INVENTORY_DIFFERENCE_APPROVED")})
        print("  after (rev2) with the owner's classification (-1.00 to an approved account): entry "
              + ", ".join(f"{a} {f2(v)}" for a, v in res2["entry"]))
        check("R2-1 after: with an explicit classification the cutover posts the 1.00 on its own line, rounding untouched",
              {a: v for a, v in res2["entry"] if v} == {"INV": F(1), "INVENTORY_DIFFERENCE_APPROVED": F(-1)}
              and led.entries_balanced())
        led3 = P2Ledger(2)
        led3.hist_p0_receipt("M", F(100), F(100), 20261105)
        res3 = led3.do_cutover(20261201, {"INV": F(99)}, classified={"INV": (F("-0.99"), "INVENTORY_DIFFERENCE_APPROVED")})
        check("R2-1 after: a classification of a different amount (0.99) is refused too", res3 == "CUTOVER_UNEXPLAINED_DIFFERENCE")

print("\n== 12. Review 2, R2-2: receipt 0.8 x 1.2562 = 1.00496")
for rev in (1, 2):
    led = P2Ledger(rev)
    led.receipt_doc(1, "R", [("M", F(8, 10), F(8, 10) * F("1.2562"))])
    ls = dict(lines_of(led, "R"))
    diffs, exp_r = led.recon_now()
    tag = "before (rev1)" if rev == 1 else "after (rev2) "
    print(f"  {tag}: SLE {f4(led.rows[0]['svd'])}; " + ", ".join(f"{a} {f2(v)}" for a, v in ls.items())
          + f"; reconciliation {({k: f4(v) for k, v in diffs.items()})}")
    if rev == 1:
        check("R2-2 before: the counter is the 4 dp value rounded again (1.0050 -> 1.01): double rounding",
              ls.get("GRNI") == F("-1.01") and "ROUND" not in ls)
    else:
        check("R2-2 after: counter 1.00 (1.00496 rounded once), inventory 1.01, rounding credit 0.01; identity zero",
              ls == {"INV": F("1.01"), "GRNI": F("-1.00"), "ROUND": F("-0.01")} and all(v == 0 for v in diffs.values()))

print("\n== 13. Review 2, R2-3: year-end closing of the rounding account, then the next year")
for rev in (1, 2):
    led = P2Ledger(rev)
    for n in range(3):
        led.receipt_doc(20261201 + n, f"R{n}", [("M", F(8, 10), F(8, 10) * F("1.2562"))])
    led.issue("I1", "M", F(1, 3), "MO1", 20261215)
    y1, _ = led.recon_now()
    closed = led.close_year(20261231)
    y1c, _ = led.recon_now()
    for n in range(3):
        led.receipt_doc(20270102 + n, f"S{n}", [("M", F(7, 10), F(7, 10) * F("1.4393"))])
    led.issue("I2", "M", F(1, 2), "MO2", 20270110)
    y2, _ = led.recon_now()
    bal = led.balances()
    tag = "before (rev1)" if rev == 1 else "after (rev2) "
    print(f"  {tag}: 2026 rounding {f2(closed)} closed to retained earnings; identity before close "
          f"{f4(y1['ROUND'])}, after close {f4(y1c['ROUND'])}, 2027 {f4(y2['ROUND'])}; "
          f"rounding balance 2027 {f2(bal.get('ROUND', F(0)))}; inventory/WIP diffs {f4(y2['INV'])}/{f4(y2['WIP'])}")
    if rev == 1:
        check("R2-3 before: after closing, the identity is off by exactly the closed amount", y1c["ROUND"] == -closed and closed != 0)
    else:
        check("R2-3 after: identity zero before closing, after closing and through 2027; inventory and WIP unaffected",
              y1["ROUND"] == 0 and y1c["ROUND"] == 0 and y2["ROUND"] == 0 and y2["INV"] == 0 and y2["WIP"] == 0)
        check("R2-3 after: the 2027 rounding balance is only 2027 activity; the closing entry is set apart, flagged",
              bal.get("ROUND", F(0)) == sum((a for _, d, acc, a, src in led.lines if acc == "ROUND" and d > 20261231), F(0))
              and bal.get("RETAINED_EARNINGS") == closed and led.entries_balanced())

print("\n== 14. Review 2, R2-4: an account created after cutover vs a historical account whose opening is missing")
def acct(k):
    return {"M": "INV-RM", "N": "INV-NEW"}.get(k, "INV-OLD")


for rev in (1, 2):
    led = P2Ledger(rev, inv_account=acct)
    led.hist_p0_receipt("M", F(10), F(100), 20261105)
    led.hist_p0_receipt("O", F(5), F(50), 20261106)
    res = led.do_cutover(20261201, {"INV-RM": F(100), "INV-OLD": F(50)})
    led.receipt_doc(20261205, "RN", [("N", F(2), F("20.00"))])  # INV-NEW: first used after cutover
    tag = "before (rev1)" if rev == 1 else "after (rev2) "
    if rev == 1:
        try:
            r = led.recon_asof_rev1(20261210)
        except KeyError as e:
            r = f"KeyError {e}"
        print(f"  {tag} new account only: {r}")
        check("R2-4 before: no rule for an account created after cutover; the reconciliation breaks on it",
              r == "KeyError 'INV-NEW'")
        led.opening["INV-NEW"] = F(0)
        del led.opening["INV-OLD"]                               # simulate an opening that was never recorded
        alt = {a: (bal - led.opening.get(a, F(0))) for a, bal in led.balances(20261210).items() if a.startswith("INV")}
        print(f"  {tag} missing historical opening, read as zero: INV-OLD shows {f2(alt['INV-OLD'])} "
              "as an ordinary difference, indistinguishable from a real one")
        check("R2-4 before: a missing historical opening read as zero shows its whole history (50.00) as a plain difference",
              alt["INV-OLD"] == F(50))
        continue
    del led.opening["INV-OLD"]                                   # simulate an opening that was never recorded
    r = led.recon_asof_rev1(20261210)
    print(f"  {tag}: " + ", ".join(f"{a} {v if isinstance(v, str) else f2(v)}" for a, v in r.items()))
    check("R2-4 after: INV-NEW reconciles at zero with opening 0 (no history); INV-OLD is reported "
          "CUTOVER_OPENING_MISSING, never treated as zero; INV-RM zero",
          r == {"INV-RM": 0, "INV-OLD": "CUTOVER_OPENING_MISSING", "INV-NEW": 0})

# ======================================================================================================================
# REVISION 3 (owner review 3 of #348, 2026-12-06): four blockers for the final approval of ت8.
#   R3-1  a classified difference may never go to ROUND or to an inventory / WIP control account, even at the exact amount.
#   R3-2  openings and reconciliation over the union of linked inventory accounts, SLE, bins and the journal:
#         a historical account with 50.00 and no bin, classified -> zeroed, counter to the approved account only, no ROUND.
#   R3-3  bin 107 against SLE and journal 100: no automatic alignment; proven by replaying the old writer, or refused.
#   R3-4  a final check inside the cutover transaction: any residual on a control account, or any amount on ROUND
#         without a proven source, undoes the whole cutover.
# "before" = rev2 rules, "after" = rev3 rules.
# ======================================================================================================================
APPROVED = "INVENTORY_DIFFERENCE_APPROVED"


def tagof(rev):
    return "before (rev2)" if rev == 2 else "after (rev3) "


def entry_str(res):
    return ", ".join(f"{a} {f2(v)}" for a, v in res["entry"] if v)


print("\n== 15. Review 3, R3-1: classification to ROUND or to a control account is refused, even at the exact amount")
for rev in (2, 3):
    results = {}
    for counter in ("ROUND", "INV", "INV-B", "WIP"):
        led = P2Ledger(rev, linked={"INV", "INV-B"})
        led.hist_p0_receipt("M", F(100), F(100), 20261105)
        before = snapshot(led)
        res = led.do_cutover(20261201, {"INV": F(99)}, classified={"INV": (F(-1), counter)})
        results[counter] = (res if isinstance(res, str) else "accepted: " + entry_str(res), before == snapshot(led))
    print(f"  {tagof(rev)}: " + "; ".join(f"to {c}: {r[0]}" for c, r in results.items()))
    if rev == 2:
        check("R3-1 before: the exact amount classified to ROUND, to the same or another inventory account, or to WIP "
              "is accepted", all(r[0].startswith("accepted") for r in results.values()))
    else:
        check("R3-1 after: all four refused CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN with no effect",
              all(r == ("CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN", True) for r in results.values()))
        led = P2Ledger(3, linked={"INV", "INV-B"})
        led.hist_p0_receipt("M", F(100), F(100), 20261105)
        ok = led.do_cutover(20261201, {"INV": F(99)}, classified={"INV": (F(-1), APPROVED)})
        print(f"  {tagof(rev)}: to {APPROVED}: accepted: {entry_str(ok)}")
        check("R3-1 after: the same amount to an approved non-control account is accepted, its own line, no ROUND",
              {a: v for a, v in ok["entry"] if v} == {"INV": F(1), APPROVED: F(-1)})

print("\n== 16. Review 3, R3-2: historical account INV-X with 50.00, linked to a warehouse, no bin and no SLE row")
for rev in (2, 3):
    led = P2Ledger(rev, linked={"INV", "INV-X"})
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    hist = {"INV": F(100), "INV-X": F(50)}
    refused = None
    if rev == 3:
        refused = led.do_cutover(20261201, hist)
    res = led.do_cutover(20261201, hist, classified={"INV-X": (F(50), APPROVED)})
    bal = led.balances()
    print(f"  {tagof(rev)}: entry {entry_str(res)}; after: INV-X {f2(bal.get('INV-X', F(0)))}, "
          f"{APPROVED} {f2(bal.get(APPROVED, F(0)))}, ROUND {f2(bal.get('ROUND', F(0)))}; opening "
          + ", ".join(f"{a} {f2(v)}" for a, v in sorted(res["opening"].items())))
    if rev == 2:
        check("R3-2 before: INV-X is outside the bins' accounts: it keeps 50.00 and the counter's 50.00 lands in ROUND",
              bal.get("INV-X") == F(50) and bal.get("ROUND") == F(-50) and "INV-X" not in res["opening"])
    else:
        check("R3-2 after: unclassified, the 50.00 is refused CUTOVER_UNEXPLAINED_DIFFERENCE",
              refused == "CUTOVER_UNEXPLAINED_DIFFERENCE")
        check("R3-2 after: classified, INV-X is zeroed (opening 0.00), the counter goes to the approved account only, "
              "no rounding line", bal.get("INV-X", F(0)) == 0 and bal.get(APPROVED) == F(50)
              and "ROUND" not in dict(res["entry"]) and res["opening"]["INV-X"] == 0 and led.entries_balanced())

print("\n== 17. Review 3, R3-3: bin 107.00 against SLE 100.00 and journal 100.00")
for rev in (2, 3):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    led.bins["M"][1] = F(107)                                    # written outside any writer; no row explains it
    before = snapshot(led)
    res = led.do_cutover(20261201, {"INV": F(100)})
    if rev == 2:
        print(f"  {tagof(rev)}: accepted; automatic alignment row {f4(res['alignment']['M'])}; entry {entry_str(res)}")
        check("R3-3 before: the 7.00 is taken as an automatic rounding alignment and lands in ROUND",
              res["alignment"]["M"] == 7 and dict(res["entry"]).get("ROUND") == F(-7))
        continue
    print(f"  {tagof(rev)}: replay of the old writer gives {f4(led.replay_bin('M'))} against bin 107.0000: {res}; "
          f"state unchanged: {before == snapshot(led)}")
    check("R3-3 after: not reproduced by replaying the old writer -> CUTOVER_BIN_DRIFT_UNEXPLAINED, no effect",
          res == "CUTOVER_BIN_DRIFT_UNEXPLAINED" and before == snapshot(led))
    bad = led.do_cutover(20261201, {"INV": F(100)}, drift_classified={"M": (F(7), "ROUND")})
    ok = led.do_cutover(20261201, {"INV": F(100)}, drift_classified={"M": (F(7), APPROVED)})
    print(f"  {tagof(rev)}: explicit treatment to ROUND: {bad}; to {APPROVED}: alignment "
          f"{f4(ok['alignment']['M'])} (gl_amount {f2(led.rows[-1]['gl'])}), entry {entry_str(ok)}")
    check("R3-3 after: an explicit treatment is accepted only to an approved account, on its own line, no ROUND",
          bad == "CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN"
          and {a: v for a, v in ok["entry"] if v} == {"INV": F(7), APPROVED: F(-7)} and led.recon_now()[0]["INV"] == 0)
# the 0.0001 drift of the section-9 history is the old writer's own rounding: proven by replay, accepted, same opening
led = P2Ledger(3)
led.hist_p0_receipt("M", F(20000), F("100005.00"), 20261102)
led.hist_p0_issue("M", F(1), "MO-H", 20261120)
co = led.do_cutover(20261201, {"INV": F("100005.00")})
print(f"  after (rev3) : section-9 history: drift {f4(co['alignment']['M'])} reproduced by replay; opening "
      + ", ".join(f"{a} {f2(v)}" for a, v in co["opening"].items()) + "; rounding sources "
      + "; ".join(f"{n} {float(v):.6f}" for n, v, _ in co["round_items"] if v))
check("R3-3 after: the section-9 drift 0.0001 is proven by replay; opening 100,000.00 / 5.00 unchanged; final check passes",
      co["alignment"] == {"M": F(1, 10000)} and co["opening"] == {"INV": F("100000.00"), "WIP": F("5.00")})

print("\n== 18. Review 3, R3-4: final check inside the cutover transaction")
cases = {}
for rev in (2, 3):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    led.cm["MO-X"] = F(7)                                        # a WIP log row of 7.00 with no issue behind it
    before = snapshot(led)
    cases[("wip", rev)] = (led.do_cutover(20261201, {"INV": F(100)}), before == snapshot(led))
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    before = snapshot(led)
    cases[("plug", rev)] = (led.do_cutover(20261201, {"INV": F(100)}, _fault="round_plug"), before == snapshot(led))
led = P2Ledger(3, linked={"INV", "INV-X"})
led.hist_p0_receipt("M", F(100), F(100), 20261105)
before = snapshot(led)
cases[("drop", 3)] = (led.do_cutover(20261201, {"INV": F(100), "INV-X": F(50)},
                                     classified={"INV-X": (F(50), APPROVED)}, _fault="drop_account"), before == snapshot(led))


def show(r):
    res, same = r
    if isinstance(res, dict):
        return "accepted: " + entry_str(res)
    if isinstance(res, tuple):
        d = res[1]
        return (f"{res[0]} (residual {({a: f2(v) for a, v in d['residual'].items()})}, ROUND posted "
                f"{f2(d['round_posted'])} vs proven {float(d['round_proven']):.4f}); state unchanged: {same}")
    return res


for name, label in (("wip", "WIP log row 7.00 with no source"), ("plug", "builder adds 0.03 with no source")):
    print(f"  {label}: before (rev2) {show(cases[(name, 2)])}")
    print(f"  {label}: after (rev3)  {show(cases[(name, 3)])}")
print(f"  builder forgets control account INV-X (classified 50.00): after (rev3) {show(cases[('drop', 3)])}")
check("R3-4 before: an unproven amount (WIP row with no source, or a builder error) is accepted into ROUND",
      isinstance(cases[("wip", 2)][0], dict) and dict(cases[("wip", 2)][0]["entry"]).get("ROUND") == F(-7)
      and isinstance(cases[("plug", 2)][0], dict) and dict(cases[("plug", 2)][0]["entry"]).get("ROUND") == F("-0.03"))
check("R3-4 after: each is refused CUTOVER_FINAL_CHECK_FAILED and the whole cutover is undone (state identical)",
      all(isinstance(cases[(n, 3)][0], tuple) and cases[(n, 3)][0][0] == "CUTOVER_FINAL_CHECK_FAILED" and cases[(n, 3)][1]
          for n in ("wip", "plug", "drop")))
check("R3-4 after: the check names the cause: ROUND -7.00 vs proven 0 (WIP), -0.03 vs 0 (builder), residual INV-X 50.00",
      cases[("wip", 3)][0][1]["round_posted"] == F(-7) and cases[("wip", 3)][0][1]["round_proven"] == 0
      and cases[("plug", 3)][0][1]["round_posted"] == F("-0.03")
      and cases[("drop", 3)][0][1]["residual"] == {"INV-X": F(50)})

# earlier cutover cases, rerun under the rev3 rules: same results
led = P2Ledger(3)
led.hist_p0_receipt("M", F(100), F(100), 20261105)
r1 = led.do_cutover(20261201, {"INV": F(99)}, classified={"INV": (F(-1), APPROVED)})
led = P2Ledger(3, inv_account=acct)
led.hist_p0_receipt("M", F(10), F(100), 20261105)
led.hist_p0_receipt("O", F(5), F(50), 20261106)
led.do_cutover(20261201, {"INV-RM": F(100), "INV-OLD": F(50)})
led.receipt_doc(20261205, "RN", [("N", F(2), F("20.00"))])
del led.opening["INV-OLD"]
r4 = led.recon_asof_rev1(20261210)
check("rev3: the review-2 cutover cases (R2-1 classified, R2-4 new vs missing opening) give the same results",
      {a: v for a, v in r1["entry"] if v} == {"INV": F(1), APPROVED: F(-1)}
      and r4 == {"INV-RM": 0, "INV-OLD": "CUTOVER_OPENING_MISSING", "INV-NEW": 0})

# ======================================================================================================================
# REVISION 4 (owner review 4 of #348, 2026-12-06): three more blockers inside ت8 only.
#   R4-1  WIP per (order, stage, period) against the net of its own source movements, independently of the totals.
#   R4-2  the control-account union keeps historical inventory accounts after they are unlinked from warehouses, and the
#         same union drives the current and the as-of reconciliation.
#   R4-3  a classification below the halala is refused; the final cutover check also requires every line at 2 dp.
# "before" = rev3 rules, "after" = rev4 rules. A WIP key in the calculator stands for (order, stage, period).
# ======================================================================================================================
def tag4(rev):
    return "before (rev3)" if rev == 3 else "after (rev4) "


print("\n== 19. Review 4, R4-1: issues of 30.00 (MO-A) and 20.00 (MO-B) against WIP 23.00 and 27.00")
for rev in (3, 4):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(10), F(100), 20261105)
    led.hist_p0_issue("M", F(3), "MO-A/S1/2026-11", 20261110)        # 30.00
    led.hist_p0_issue("M", F(2), "MO-B/S1/2026-11", 20261112)        # 20.00
    led.cm["MO-A/S1/2026-11"], led.cm["MO-B/S1/2026-11"] = F(23), F(27)   # the log rows disagree per key; total still 50
    before = snapshot(led)
    res = led.do_cutover(20261201, {"INV": F(100)})
    src = led.wip_sources()
    detail = "; ".join(f"{w}: WIP {f2(led.cm[w])} vs source {f2(src[w])}" for w in sorted(src))
    if rev == 3:
        print(f"  {tag4(rev)}: totals WIP {f2(sum(led.cm.values(), F(0)))} = source {f2(sum(src.values(), F(0)))}; "
              f"accepted: {entry_str(res)}")
        check("R4-1 before: equal totals hide the per-key mismatch; the cutover is accepted", isinstance(res, dict))
    else:
        print(f"  {tag4(rev)}: {detail}: {res}; state unchanged: {before == snapshot(led)}")
        check("R4-1 after: refused CUTOVER_WIP_UNEXPLAINED although the totals agree, with no effect",
              res == "CUTOVER_WIP_UNEXPLAINED" and before == snapshot(led))
# with the WIP rows matching their sources (30 / 20) the same history passes, and a P2 issue + return keeps matching
led = P2Ledger(4)
led.hist_p0_receipt("M", F(10), F(100), 20261105)
led.hist_p0_issue("M", F(3), "MO-A/S1/2026-11", 20261110)
led.hist_p0_issue("M", F(2), "MO-B/S1/2026-11", 20261112)
ok = led.do_cutover(20261201, {"INV": F(100)})
led.issue("J1", "M", F(1, 3), "MO-A/S1/2026-12", 20261203)
led.ret("J1", F(1, 6), 20261204)
check("R4-1 after: matching per key the cutover passes; after a P2 issue and return every key still equals its sources",
      isinstance(ok, dict) and all(led.cm.get(w, F(0)) == v for w, v in led.wip_sources().items())
      and set(led.cm) == set(led.wip_sources()))

print("\n== 20. Review 4, R4-2: INV-H unlinked with 50.00; INV-L linked, no bin, a later entry of 17.00")
for rev in (3, 4):
    led = P2Ledger(rev, linked={"INV", "INV-L"}, ever_linked={"INV", "INV-L", "INV-H"})
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    before = snapshot(led)
    res = led.do_cutover(20261201, {"INV": F(100), "INV-H": F(50)})
    if rev == 3:
        print(f"  {tag4(rev)}: INV-H outside the union: cutover accepted ({entry_str(res) or 'no lines'}); "
              f"INV-H keeps {f2(led.balances().get('INV-H', F(0)))} with no opening")
        check("R4-2 before: the unlinked historical account is left out; its 50.00 is never examined",
              isinstance(res, dict) and "INV-H" not in res["opening"] and led.balances().get("INV-H") == F(50))
    else:
        print(f"  {tag4(rev)}: unclassified: {res}; state unchanged: {before == snapshot(led)}")
        check("R4-2 after: INV-H is in the union: unclassified 50.00 refused CUTOVER_UNEXPLAINED_DIFFERENCE, no effect",
              res == "CUTOVER_UNEXPLAINED_DIFFERENCE" and before == snapshot(led))
        res = led.do_cutover(20261201, {"INV": F(100), "INV-H": F(50)}, classified={"INV-H": (F(50), APPROVED)})
        print(f"  {tag4(rev)}: classified: {entry_str(res)}; opening INV-H {f2(res['opening']['INV-H'])}")
        check("R4-2 after: classified, INV-H is zeroed and the 50.00 goes to the approved account only, no ROUND",
              {a: v for a, v in res["entry"] if v} == {"INV-H": F(-50), APPROVED: F(50)})
    led._entry(20261205, [("INV-L", F(17)), ("ACCRUALS", F(-17))], "manual")   # a manual entry on INV-L after cutover
    now, _ = led.recon_now()
    asof = led.recon_asof_rev1(20261210)
    print(f"  {tag4(rev)}: after an entry of 17.00 on INV-L: current reconciliation {({a: f2(v) for a, v in now.items()})}; "
          f"as of 10 Dec {({a: (v if isinstance(v, str) else f2(v)) for a, v in asof.items()})}")
    if rev == 3:
        check("R4-2 before: INV-L (no bin) is absent from both reconciliations: the 17.00 is invisible",
              "INV-L" not in now and "INV-L" not in asof)
    else:
        check("R4-2 after: the same union in both reconciliations: INV-L shows 17.00 now and as of the date; INV-H 0.00",
              now.get("INV-L") == F(17) and asof.get("INV-L") == F(17) and now.get("INV-H") == 0 and asof.get("INV-H") == 0)

print("\n== 21. Review 4, R4-3: an unexplained bin drift of 0.0001; every cutover line at 2 dp")
for rev in (3, 4):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    led.bins["M"][1] = F("100.0001")                             # not reproduced by the old writer's arithmetic
    before = snapshot(led)
    plain = led.do_cutover(20261201, {"INV": F(100)})
    res = led.do_cutover(20261201, {"INV": F(100)}, drift_classified={"M": (F("0.0001"), APPROVED)})
    if rev == 3:
        print(f"  {tag4(rev)}: unclassified {plain}; classified 0.0001: accepted: "
              + ", ".join(f"{a} {float(v):.4f}" for a, v in res["entry"] if v))
        check("R4-3 before: a 0.0001 classification is accepted and puts lines below the halala in the journal",
              isinstance(res, dict) and any(v != rnd(v, 2) for _, v in res["entry"]))
    else:
        print(f"  {tag4(rev)}: unclassified {plain}; classified 0.0001: {res}; state unchanged: {before == snapshot(led)}")
        check("R4-3 after: refused CUTOVER_CLASSIFICATION_NOT_HALALA, no effect; the drift stays unexplained until "
              "corrected before cutover", plain == "CUTOVER_BIN_DRIFT_UNEXPLAINED"
              and res == "CUTOVER_CLASSIFICATION_NOT_HALALA" and before == snapshot(led))
fin = {}
for rev in (3, 4):
    led = P2Ledger(rev)
    led.hist_p0_receipt("M", F(100), F(100), 20261105)
    before = snapshot(led)
    fin[rev] = (led.do_cutover(20261201, {"INV": F(100)}, _fault="sub_halala_pair"), before == snapshot(led))
print("  balanced pair 0.005 / -0.005 off the control accounts: before (rev3) accepted: "
      + ", ".join(f"{a} {float(v):.4f}" for a, v in fin[3][0]["entry"] if v))
print(f"  balanced pair 0.005 / -0.005 off the control accounts: after (rev4)  {fin[4][0][0]} "
      f"(lines not at 2 dp: {[(a, float(v)) for a, v in fin[4][0][1]['not_2dp']]}); state unchanged: {fin[4][1]}")
check("R4-3 before: the rev3 final check lets balanced sub-halala lines through", isinstance(fin[3][0], dict))
check("R4-3 after: the final check refuses any line not at 2 dp and undoes the whole cutover",
      isinstance(fin[4][0], tuple) and fin[4][0][0] == "CUTOVER_FINAL_CHECK_FAILED" and fin[4][1]
      and len(fin[4][0][1]["not_2dp"]) == 2)

# earlier cutover cases under the rev4 rules: same results
led = P2Ledger(4)
led.hist_p0_receipt("M", F(20000), F("100005.00"), 20261102)
led.hist_p0_issue("M", F(1), "MO-H", 20261120)
c9 = led.do_cutover(20261201, {"INV": F("100005.00")})
led = P2Ledger(4, linked={"INV", "INV-X"})
led.hist_p0_receipt("M", F(100), F(100), 20261105)
c16 = led.do_cutover(20261201, {"INV": F(100), "INV-X": F(50)}, classified={"INV-X": (F(50), APPROVED)})
led = P2Ledger(4)
led.hist_p0_receipt("M", F(100), F(100), 20261105)
led.bins["M"][1] = F(107)
c17 = led.do_cutover(20261201, {"INV": F(100)}, drift_classified={"M": (F(7), APPROVED)})
check("rev4: the section-9 cutover, R3-2 (50.00 classified) and R3-3 (7.00 classified) give the same results",
      c9["opening"] == {"INV": F("100000.00"), "WIP": F("5.00")}
      and {a: v for a, v in c16["entry"] if v} == {"INV-X": F(-50), APPROVED: F(50)}
      and {a: v for a, v in c17["entry"] if v} == {"INV": F(7), APPROVED: F(-7)})

# ======================================================================================================================
# M214 ACCEPTANCE 26 (owner, final approval 2026-12-06): historical reconciliation is stable when a warehouse's inventory
# account mapping changes. Each SLE row keeps the account in force at posting; a mapping change is a dated reclass event and
# never re-routes earlier movements. "before" = rev4 (account read from today's mapping), "after" = rev5.
# ======================================================================================================================
def fmt_ab(d):
    return {a: f2(v) for a, v in d.items() if a in ("INV-A", "INV-B")}


print("\n== 22. M214 acceptance 26: receipt of 40.00 on account A, then the warehouse is remapped to account B")
for rev in (4, 5):
    led = P2Ledger(rev, inv_account=lambda k: "INV-A", linked={"INV-A"}, ever_linked={"INV-A", "INV-B"})
    led.do_cutover(20261201, {})
    led.receipt_doc(20261203, "R40", [("M", F(4), F("40.00"))])
    if rev == 5:
        before_early = snapshot(led)
        early = led.remap("M", "INV-B", 20261120)               # dated before the cutover of 1 Dec
        print(f"  {'after (rev5) '}: a change dated 20 Nov (before cutover): {early}; state unchanged: "
              f"{before_early == snapshot(led) and not led.map_override}")
        check("A26 after: a mapping change dated before the cutover is refused INVENTORY_DATE_BEFORE_CUTOVER with no "
              "effect", early == "INVENTORY_DATE_BEFORE_CUTOVER" and before_early == snapshot(led) and not led.map_override)
    pre_change = led.recon_asof_rev1(20261205)
    led.remap("M", "INV-B", 20261210)
    asof_before = led.recon_asof_rev1(20261205)
    asof_after = led.recon_asof_rev1(20261215)
    now, _ = led.recon_now()
    tag = "before (rev4)" if rev == 4 else "after (rev5) "

    print(f"  {tag}: as of 5 Dec before the change {fmt_ab(pre_change)}; as of 5 Dec after the change {fmt_ab(asof_before)}; "
          f"as of 15 Dec {fmt_ab(asof_after)}; now {fmt_ab(now)}; GL A {f2(led.balances().get('INV-A', F(0)))}, "
          f"B {f2(led.balances().get('INV-B', F(0)))}")
    if rev == 4:
        check("A26 before: the change re-routes the old receipt to B: the 5 Dec reconciliation turns from zero to "
              "A 40.00 / B -40.00", all(v == 0 for v in pre_change.values())
              and asof_before.get("INV-A") == F(40) and asof_before.get("INV-B") == F(-40))
    else:
        check("A26 after: the 5 Dec reconciliation stays zero after the change; 15 Dec and now are zero; the receipt "
              "row still carries A", all(v == 0 for v in pre_change.values()) and all(v == 0 for v in asof_before.values())
              and all(v == 0 for v in asof_after.values()) and all(v == 0 for v in now.values())
              and next(r for r in led.rows if r["doc"] == "R40")["acct"] == "INV-A")
        check("A26 after: the change is one dated reclass (B 40.00 / A -40.00) carried by two zero-value rows; bin "
              "value unchanged; history rows untouched", {a: v for a, v in lines_of(led, "remap")} == {"INV-B": F(40), "INV-A": F(-40)}
              and led.bins["M"][1] == F(40) and [r["kind"] for r in led.rows[-2:]] == ["remap_out", "remap_in"]
              and all(r["svd"] == 0 for r in led.rows[-2:]) and led.entries_balanced() and led.all_lines_2dp())

# A26 again under the rev6 rules: same results
led = P2Ledger(6, inv_account=lambda k: "INV-A", linked={"INV-A"}, ever_linked={"INV-A", "INV-B"})
led.do_cutover(20261201, {})
led.receipt_doc(20261203, "R40", [("M", F(4), F("40.00"))])
a26_early = led.remap("M", "INV-B", 20261120)
a26_ok = led.remap("M", "INV-B", 20261210)
check("rev6: acceptance 26 gives the same results (pre-cutover change refused; 5 Dec, 15 Dec and now reconcile at zero)",
      a26_early == "INVENTORY_DATE_BEFORE_CUTOVER" and a26_ok == "OK"
      and all(v == 0 for d in (20261205, 20261215) for v in led.recon_asof_rev1(d).values())
      and all(v == 0 for v in led.recon_now()[0].values()))

# ======================================================================================================================
# REVISION 6 (owner review 5 of #348, 2026-12-06): four blockers on the warehouse mapping change (ت6د), nothing else.
#   R5-1  a change dated before the warehouse's last effective change is refused (INVENTORY_REMAP_BEFORE_LAST_REMAP).
#   R5-2  a change dated before the warehouse's latest posted movement is refused (INVENTORY_REMAP_BEFORE_LAST_MOVEMENT),
#         so a balance that did not exist on that date is never reclassified.
#   R5-3  a change to a historical account whose opening is missing is refused CUTOVER_OPENING_MISSING before any write.
#   R5-4  a movement dated before its warehouse's last mapping change (it would cross the change) is refused
#         INVENTORY_DATE_BEFORE_REMAP until a treatment is approved (OPEN-ت-3).
# Each case checks, for every date, the actual balance of each inventory account against an independent oracle (the bins'
# values at that date, on the account mapped on that date), as well as the zero reconciliation, and that a refusal leaves
# no row, line, mapping or mapping history. "before" = rev5 (21afb2b1), "after" = rev6.
# ======================================================================================================================
DAYS = (20261201, 20261203, 20261205, 20261208, 20261210, 20261212, 20261215)


def tag5(rev):
    return "before (rev5)" if rev == 5 else "after (rev6) "


def state(led):
    return (snapshot(led), dict(led.map_override), copy.deepcopy(led.map_hist), set(led.linked), list(led.lines))


def by_date(led, days=DAYS):
    """Per date: actual inventory balances, the oracle, the as-of reconciliation; and the dates where they disagree."""
    inv = sorted(led.control_accounts()[0])
    rows, bad, rec_bad = [], [], []
    for d in days:
        bal = led.balances(d)
        actual = {a: bal.get(a, F(0)) for a in inv}
        want = {a: v for a, v in led.expected_by_mapping(d).items() if a in inv}
        rec = led.recon_asof_rev1(d)
        rows.append((d, actual, want, rec))
        if actual != want:
            bad.append(d)
        if any(v != 0 for v in rec.values()):
            rec_bad.append(d)
    return rows, bad, rec_bad


def show_dates(tag, rows, accts):
    for d, actual, want, rec in rows:
        flag = "" if actual == want else "   <-- differs"
        print(f"    {tag} {d}: actual " + " ".join(f"{a[4:]} {f2(actual.get(a, F(0)))}" for a in accts)
              + " | expected " + " ".join(f"{a[4:]} {f2(want.get(a, F(0)))}" for a in accts)
              + f" | recon {'zero' if all(v == 0 for v in rec.values()) else rec}{flag}")


ABC = ("INV-A", "INV-B", "INV-C")


def ledger5(rev, warehouse=None):
    led = P2Ledger(rev, inv_account=lambda k: "INV-A", linked={"INV-A"}, ever_linked=set(ABC), warehouse=warehouse)
    led.do_cutover(20261201, {})
    return led


print("\n== 23. Review 5, R5-1: receipt 40.00 on A (3 Dec), change to B on 10 Dec, then a change to C dated 5 Dec")
r51 = {}
for rev in (5, 6):
    led = ledger5(rev)
    led.receipt_doc(20261203, "R40", [("M", F(4), F("40.00"))])
    led.remap("M", "INV-B", 20261210)
    before = state(led)
    res = led.remap("M", "INV-C", 20261205)
    rows, bad, rec_bad = by_date(led)
    r51[rev] = (res, before == state(led), bad, rec_bad, rows)
    print(f"  {tag5(rev)}: change to C dated 5 Dec -> {res}")
    show_dates(tag5(rev), rows, ABC)
check("R5-1 before: accepted; the reconciliation stays zero on every date, yet the actual balances are wrong from 5 Dec "
      "(A 40.00 / B -40.00 / C 40.00 on 5-8 Dec, C 40.00 instead of B on 10-15 Dec)",
      r51[5][0] == "OK" and r51[5][3] == [] and r51[5][2] == [20261205, 20261208, 20261210, 20261212, 20261215]
      and r51[5][4][2][1] == {"INV-A": F(40), "INV-B": F(-40), "INV-C": F(40)})
check("R5-1 after: refused INVENTORY_REMAP_BEFORE_LAST_REMAP with no effect; every date: actual = expected, recon zero",
      r51[6][0] == "INVENTORY_REMAP_BEFORE_LAST_REMAP" and r51[6][1] and r51[6][2] == [] and r51[6][3] == [])

print("\n== 24. Review 5, R5-2: warehouse W with two bins: M 40.00 on 3 Dec, N 60.00 on 12 Dec, then a change to B dated 10 Dec")
r52 = {}
for rev in (5, 6):
    led = ledger5(rev, warehouse=lambda k: "W")
    led.receipt_doc(20261203, "RM", [("M", F(4), F("40.00"))])
    led.receipt_doc(20261212, "RN", [("N", F(6), F("60.00"))])
    before = state(led)
    res = led.remap("W", "INV-B", 20261210)
    rows, bad, rec_bad = by_date(led)
    r52[rev] = (res, before == state(led), bad, rec_bad, rows)
    print(f"  {tag5(rev)}: change dated 10 Dec -> {res}")
    show_dates(tag5(rev), rows, ABC)
    if rev == 6:
        same_day = led.remap("W", "INV-B", 20261212)                  # dated on the latest movement: allowed
        rows2, bad2, rec_bad2 = by_date(led)
        print(f"  {tag5(rev)}: the same change dated 12 Dec (the latest movement's date) -> {same_day}")
        show_dates(tag5(rev), rows2, ABC)
        r52["ok"] = (same_day, bad2, rec_bad2, rows2, {a: v for a, v in lines_of(led, "remap")})
check("R5-2 before: accepted; the 10 Dec reclass moves 100.00 although W held 40.00 that day: A -60.00 / B 100.00 on "
      "10 Dec while the reconciliation still shows zero",
      r52[5][0] == "OK" and r52[5][3] == [] and 20261210 in r52[5][2]
      and r52[5][4][4][1] == {"INV-A": F(-60), "INV-B": F(100), "INV-C": F(0)})
check("R5-2 after: refused INVENTORY_REMAP_BEFORE_LAST_MOVEMENT (a movement of another bin of W counts) with no effect; "
      "every date: actual = expected, recon zero",
      r52[6][0] == "INVENTORY_REMAP_BEFORE_LAST_MOVEMENT" and r52[6][1] and r52[6][2] == [] and r52[6][3] == [])
check("R5-2 after: dated on the latest movement (12 Dec) it is accepted: reclass B 100.00 / A -100.00; A 40.00 on 3-10 Dec, "
      "B 100.00 from 12 Dec; every date: actual = expected, recon zero",
      r52["ok"][0] == "OK" and r52["ok"][1] == [] and r52["ok"][2] == []
      and r52["ok"][4] == {"INV-B": F(100), "INV-A": F(-100)}
      and r52["ok"][3][4][1] == {"INV-A": F(40), "INV-B": F(0), "INV-C": F(0)}
      and r52["ok"][3][5][1] == {"INV-A": F(0), "INV-B": F(100), "INV-C": F(0)})

print("\n== 25. Review 5, R5-3: a change to a historical account whose opening is missing (INV-OLD, setup of R2-4)")
r53 = {}
for rev in (5, 6):
    led = P2Ledger(rev, inv_account=acct)
    led.hist_p0_receipt("M", F(10), F(100), 20261105)
    led.hist_p0_receipt("O", F(5), F(50), 20261106)
    led.do_cutover(20261201, {"INV-RM": F(100), "INV-OLD": F(50)})
    del led.opening["INV-OLD"]                                   # simulate an opening that was never recorded
    before = state(led)
    res = led.remap("M", "INV-OLD", 20261205)
    rec = led.recon_asof_rev1(20261210)
    r53[rev] = (res, before == state(led), rec, len(led.rows) - before[0][0], len(led.lines) - len(before[4]))
    print(f"  {tag5(rev)}: change M from INV-RM to INV-OLD -> {res}; rows written {r53[rev][3]}, lines written "
          f"{r53[rev][4]}; recon 10 Dec: " + ", ".join(f"{a} {v if isinstance(v, str) else f2(v)}" for a, v in rec.items()))
check("R5-3 before: accepted and written (2 rows, 2 lines, mapping changed); the missing opening is only found later by "
      "the reconciliation", r53[5][0] == "OK" and r53[5][3] == 2 and r53[5][4] == 2
      and r53[5][2].get("INV-OLD") == "CUTOVER_OPENING_MISSING")
check("R5-3 after: refused CUTOVER_OPENING_MISSING before any write: no row, no line, mapping and history unchanged",
      r53[6][0] == "CUTOVER_OPENING_MISSING" and r53[6][1] and r53[6][3] == 0 and r53[6][4] == 0)

print("\n== 26. Review 5, R5-4: receipt 40.00 on A (3 Dec), change to B on 10 Dec, then movements dated 8 Dec posted later")
r54 = {}
for rev in (5, 6):
    led = ledger5(rev)
    led.receipt_doc(20261203, "R40", [("M", F(4), F("40.00"))])
    led.issue("I1", "M", F(1), "MO1/S1/2026-12", 20261204)
    led.remap("M", "INV-B", 20261210)
    before = state(led)
    rr = led.receipt_doc(20261208, "R20", [("M", F(2), F("20.00"))])
    ri = led.issue("I2", "M", F(1), "MO1/S1/2026-12", 20261208) if rev == 6 else None
    rt = led.ret("I1", F(1), 20261208) if rev == 6 else None
    unchanged = before == state(led)
    rows, bad, rec_bad = by_date(led)
    r54[rev] = (rr, ri, rt, unchanged, bad, rec_bad, rows)
    print(f"  {tag5(rev)}: receipt dated 8 Dec -> {rr}" + (f"; issue dated 8 Dec -> {ri}; return dated 8 Dec -> {rt}"
                                                             if rev == 6 else ""))
    show_dates(tag5(rev), rows, ABC)
    if rev == 6:
        same_day = led.receipt_doc(20261210, "R20b", [("M", F(2), F("20.00"))])   # on the change date, after it: allowed
        rows2, bad2, rec_bad2 = by_date(led)
        print(f"  {tag5(rev)}: the same receipt dated 10 Dec (the change date) -> {same_day}, posted on "
              f"{next(r for r in led.rows if r['doc'] == 'R20b')['acct']}")
        show_dates(tag5(rev), rows2, ABC)
        r54["ok"] = (same_day, bad2, rec_bad2, next(r for r in led.rows if r["doc"] == "R20b")["acct"], rows2)
check("R5-4 before: the 8 Dec receipt is accepted onto B while W was still on A: on 8 Dec A 30.00 / B 20.00 instead of "
      "A 50.00 / B 0.00, and the reconciliation still shows zero",
      r54[5][0] == "OK" and r54[5][5] == [] and r54[5][4] == [20261208]
      and r54[5][6][3][1] == {"INV-A": F(30), "INV-B": F(20), "INV-C": F(0)}
      and r54[5][6][3][2] == {"INV-A": F(50), "INV-B": F(0), "INV-C": F(0)})
check("R5-4 after: receipt, issue and return dated 8 Dec are each refused INVENTORY_DATE_BEFORE_REMAP with no effect; "
      "every date: actual = expected, recon zero",
      r54[6][:3] == ("INVENTORY_DATE_BEFORE_REMAP",) * 3 and r54[6][3] and r54[6][4] == [] and r54[6][5] == [])
check("R5-4 after: dated on the change date (10 Dec) the receipt is accepted onto B; every date: actual = expected, "
      "recon zero; B 50.00 from 10 Dec",
      r54["ok"][0] == "OK" and r54["ok"][3] == "INV-B" and r54["ok"][1] == [] and r54["ok"][2] == []
      and r54["ok"][4][4][1] == {"INV-A": F(0), "INV-B": F(50), "INV-C": F(0)})

# ======================================================================================================================
# REVISION 7 (owner review 6 of #348, 2026-12-06): two points, nothing else.
#   R6-1  mapping-change events carry their own sequence, unique even for an empty warehouse; two changes on the same day
#         give the same account in force whatever order the store returns the history in.
#   R6-2  the oracle replays cumulative rounding in insertion order when a movement is backdated, from the recorded
#         values only (two receipts of 1.0049 dated 12 then 5 Dec), never from the stored gl_amount.
# "before" = rev6 (e07eff28), "after" = rev7.
# ======================================================================================================================
def tag6(rev):
    return "before (rev6)" if rev == 6 else "after (rev7) "


print("\n== 27. Review 6, R6-1: empty warehouse E: change A->B then B->C, both on 10 Dec; history read in two orders")
r61 = {}
for rev in (6, 7):
    led = ledger5(rev, warehouse=lambda k: k[:1])
    a = led.remap("E", "INV-B", 20261210)
    b = led.remap("E", "INV-C", 20261210)
    seqs = [t[1] for t in led.map_hist["E"]]
    res = {}
    for rev_read in (False, True):
        led.read_reversed = rev_read
        res[rev_read] = (led.mapping_at("E", 20261210), led.last_remap("E")[2])
    led.read_reversed = True
    rr = led.receipt_doc(20261210, "RE", [("E1", F(1), F("7.00"))])  # bin E1 of warehouse E, posted after both changes
    rows, bad, rec_bad = by_date(led)
    led.read_reversed = False
    rows_f, bad_f, _ = by_date(led)
    r61[rev] = (a, b, seqs, res, rr, bad, bad_f, rec_bad, next(r for r in led.rows if r["doc"] == "RE")["acct"])
    print(f"  {tag6(rev)}: changes {a}/{b}; event sequences {seqs}; in force on 10 Dec, read forward: {res[False][0]}, "
          f"read reversed: {res[True][0]}; last change read: {res[False][1]} / {res[True][1]}")
    print(f"  {tag6(rev)}: receipt 7.00 into E on 10 Dec posted on {r61[rev][8]}; dates where actual != expected: "
          f"read forward {bad_f}, read reversed {bad}")
check("R6-1 before: an empty warehouse gives both events the same sequence (0, 0); the account in force on 10 Dec "
      "depends on the read order (C forward, B reversed), and the reversed read disagrees with the ledger from 10 Dec",
      r61[6][2] == [0, 0] and r61[6][3][False][0] == "INV-C" and r61[6][3][True][0] == "INV-B"
      and r61[6][6] == [] and r61[6][5] == [20261210, 20261212, 20261215])
check("R6-1 after: the events carry their own unique sequence (1, 2) although no SLE row was written; C is in force on "
      "10 Dec in both read orders, the last change is C both ways; every date: actual = expected, recon zero",
      r61[7][2] == [1, 2] and r61[7][3][False] == ("INV-C", "INV-C") and r61[7][3][True] == ("INV-C", "INV-C")
      and r61[7][8] == "INV-C" and r61[7][5] == [] and r61[7][6] == [] and r61[7][7] == [])

print("\n== 28. Review 6, R6-2: two receipts of 1.0049 into one bin, dated 12 Dec then (posted second) 5 Dec")
r62 = {}
for rev in (6, 7):
    led = ledger5(rev)
    led.receipt_doc(20261212, "R1", [("M", F(1), F("1.0049"))])
    led.receipt_doc(20261205, "R2", [("M", F(1), F("1.0049"))])
    stored = [r["gl"] for r in led.rows if r["doc"] in ("R1", "R2")]
    for r in led.rows:                                   # the oracle must not need the stored amounts
        r["gl_saved"], r["gl"] = r["gl"], None
    exp = {d: led.expected_by_mapping(d)["INV-A"] for d in (20261203, 20261205, 20261212)}
    for r in led.rows:
        r["gl"] = r.pop("gl_saved")
    rows, bad, rec_bad = by_date(led)
    act = {d: led.balances(d).get("INV-A", F(0)) for d in (20261203, 20261205, 20261212)}
    r62[rev] = (stored, exp, act, bad, rec_bad)
    print(f"  {tag6(rev)}: stored gl_amount {[f2(x) for x in stored]}; A actual "
          + ", ".join(f"{d % 100} Dec {f2(v)}" for d, v in act.items()) + "; expected (stored amounts hidden) "
          + ", ".join(f"{d % 100} Dec {f2(v)}" for d, v in exp.items()) + f"; dates differing {bad}; recon "
          + ("zero" if not rec_bad else str(rec_bad)))
check("R6-2 before: the rev6 oracle expects round2(1.0049) = 1.00 on 5 Dec, but the ledger correctly holds 1.01 (the second "
      "row, posted after 1.0049, carries round2(2.0098) - 1.00); a false difference on 5-10 Dec",
      r62[6][0] == [F("1.00"), F("1.01")] and r62[6][1][20261205] == F("1.00") and r62[6][2][20261205] == F("1.01")
      and r62[6][3] == [20261205, 20261208, 20261210] and r62[6][4] == [])
check("R6-2 after: replaying insertion order from the recorded values alone (stored amounts hidden) expects 0.00 / 1.01 / "
      "2.01 on 3 / 5 / 12 Dec; every date: actual = expected, recon zero",
      r62[7][1] == {20261203: 0, 20261205: F("1.01"), 20261212: F("2.01")} and r62[7][2] == r62[7][1]
      and r62[7][3] == [] and r62[7][4] == [])

# earlier review-5 cases rerun with the rev7 oracle and sequence: same results
led = ledger5(7)
led.receipt_doc(20261203, "R40", [("M", F(4), F("40.00"))])
led.remap("M", "INV-B", 20261210)
e1 = led.remap("M", "INV-C", 20261205)
led2 = ledger5(7, warehouse=lambda k: "W")
led2.receipt_doc(20261203, "RM", [("M", F(4), F("40.00"))])
led2.receipt_doc(20261212, "RN", [("N", F(6), F("60.00"))])
e2 = led2.remap("W", "INV-B", 20261210)
ok2 = led2.remap("W", "INV-B", 20261212)
check("rev7: review-5 cases give the same results (27 and 28 refused, the 12 Dec change accepted; every date matches)",
      e1 == "INVENTORY_REMAP_BEFORE_LAST_REMAP" and e2 == "INVENTORY_REMAP_BEFORE_LAST_MOVEMENT" and ok2 == "OK"
      and by_date(led)[1] == [] and by_date(led2)[1] == [] and by_date(led2)[2] == [])

print()
if FAILS:
    print("FAILED:", FAILS)
    sys.exit(1)
print("ALL CHECKS PASSED (revision 7: review 6)")
