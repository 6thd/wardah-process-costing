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
        svd, exact = self.outgoing(key_from, qty)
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
            _, iid, key, qty, wkey = ev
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

print()
if FAILS:
    print("FAILED:", FAILS)
    sys.exit(1)
print("ALL CHECKS PASSED")
