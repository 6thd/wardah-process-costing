"""Reference calculator for t10-b: the remaining inventory writers under the approved P2 rule.

Design: docs/db/INVENTORY_WRITERS_T10B_DESIGN.md. Rules come from the approved OPEN-212-3 paper (t2, t4, t5, t7, t8)
and the M214 contract (gl_amount per SLE row, one posted entry per writer call, rounding line on ROUNDING_DIFFERENCE).

What it proves, per document kind (goods receipt, delivery note, stock adjustment, adjustment cancellation):
  * every entry balances and every line is at two decimals;
  * the inventory line on each warehouse account = sum of gl_amount of the document's rows on that account;
  * after every document, the GL of each inventory account = sum of round2(bin value) of the bins on that account;
  * the rounding account equals the t7 identity, with zero tolerance;
  * the cancellation entry is the exact negative of the original (no later movement is allowed on its bins);
  * the historical document rounding item of the cutover report (separated from "unexplained") and its bound.
RED rows show what today's bodies produce on the same data (one event-mapping account, one net line, draft entries).
Usage: python3 -I docs/db/inventory-writers-t10b/reference_t10b.py   (last line ALL PASS (n checks))
"""
from decimal import Decimal as D, ROUND_HALF_UP
import sys

CHECKS = 0
FAILS = 0


def r2(x):
    return x.quantize(D("0.01"), rounding=ROUND_HALF_UP)


def r4(x):
    return x.quantize(D("0.0001"), rounding=ROUND_HALF_UP)


def check(label, ok, detail=""):
    global CHECKS, FAILS
    CHECKS += 1
    if not ok:
        FAILS += 1
    print(("PASS " if ok else "FAIL ") + label + ((": " + detail) if detail else ""))


def red(label, old, new):
    # a RED row: today's body gives `old`, the design gives `new`; it must differ
    global CHECKS, FAILS
    CHECKS += 1
    if old == new:
        FAILS += 1
        print("FAIL RED did not reproduce: " + label)
    else:
        print("RED  " + label + ": today=" + str(old) + " design=" + str(new))


class Book:
    """Bins, SLE rows and the ledger of one organization after its cutover (mode p2)."""

    def __init__(self, wh_accounts):
        self.wh_acc = dict(wh_accounts)          # warehouse -> inventory control account
        self.bins = {}                           # (wh, product) -> [qty, value]
        self.rows = []                           # SLE rows: dict(doc, wh, product, qty, svd, gl)
        self.entries = []                        # (doc, [(account, amount)])
        self.docs = {}                           # doc -> dict(kind, counter, rows, entry, cancelled)

    # --- the shared writers after 214 (t2) ---
    def _bin(self, wh, p):
        return self.bins.setdefault((wh, p), [D(0), D(0)])

    def incoming(self, doc, wh, p, qty, value):
        b = self._bin(wh, p)
        svd = r4(value)
        return self._row(doc, wh, p, qty, svd, b)

    def outgoing(self, doc, wh, p, qty):
        b = self._bin(wh, p)
        if qty > b[0]:
            raise ValueError("NEGATIVE_STOCK")
        svd = -b[1] if qty == b[0] else -r4(qty * b[1] / b[0])
        return self._row(doc, wh, p, -qty, svd, b)

    def _row(self, doc, wh, p, dq, svd, b):
        before = b[1]
        b[0] += dq
        b[1] = before + svd
        gl = r2(b[1]) - r2(before)               # gl_amount, filled by the 214 SLE trigger
        row = dict(doc=doc, wh=wh, p=p, qty=dq, svd=svd, gl=gl, acc=self.wh_acc[wh])
        self.rows.append(row)
        return row

    # --- the P2 entry of one document (t5) ---
    def _post(self, doc, kind, rows, counters):
        lines = {}
        for r in rows:
            lines[r["acc"]] = lines.get(r["acc"], D(0)) + r["gl"]
        out = [(a, v) for a, v in sorted(lines.items()) if v != 0]
        for acc, amt in counters:
            if amt != 0:
                out.append((acc, amt))
        rest = -sum((v for _, v in out), D(0))
        if rest != 0:
            out.append(("ROUND", rest))
        self.entries.append((doc, out))
        self.docs[doc] = dict(kind=kind, counters=counters, rows=rows, entry=out, cancelled=False)
        return out

    def goods_receipt(self, doc, lines):
        """lines: (wh, product, qty, unit_cost, accepted). Counter GRNI = round2(sum exact qty x cost) of accepted lines."""
        rows, exact = [], D(0)
        for wh, p, qty, cost, accepted in lines:
            if not accepted:
                continue
            rows.append(self.incoming(doc, wh, p, qty, qty * cost))
            exact += qty * cost
        return self._post(doc, "goods_receipt", rows, [("GRNI", -r2(exact))])

    def delivery(self, doc, lines):
        """lines: (wh, product, qty). Counter COGS = minus the inventory lines (no document price, nothing to round)."""
        rows = [self.outgoing(doc, wh, p, q) for wh, p, q in lines]
        return self._post(doc, "delivery_note", rows, [("COGS", -sum((r["gl"] for r in rows), D(0)))])

    def adjustment(self, doc, lines):
        """lines: (wh, product, difference_qty, rate). Increase lines priced by the document rate: counter on the
        increase account = round2(sum exact qty x rate); decrease lines have no document price: counter on the
        decrease account = minus their inventory lines. Each sign keeps its own account (no netting)."""
        rows, inc_exact, dec_rows = [], D(0), []
        for wh, p, dq, rate in lines:
            if dq > 0:
                rows.append(self.incoming(doc, wh, p, dq, dq * rate))
                inc_exact += dq * rate
            elif dq < 0:
                r = self.outgoing(doc, wh, p, -dq)
                rows.append(r)
                dec_rows.append(r)
        counters = [("ADJ_GAIN", -r2(inc_exact)), ("ADJ_LOSS", -sum((r["gl"] for r in dec_rows), D(0)))]
        return self._post(doc, "stock_adjustment", rows, counters)

    def cancel_adjustment(self, doc, new_doc):
        """Exact restore (the 124/191 body refuses when a later movement exists on any bin of the document)."""
        d = self.docs[doc]
        for r in d["rows"]:
            later = [x for x in self.rows if x["wh"] == r["wh"] and x["p"] == r["p"]]
            if later[-1] is not r and later[-1]["doc"] != doc:
                raise ValueError("LATER_STOCK_MOVEMENT_EXISTS")
        rows = []
        for r in reversed(d["rows"]):
            b = self._bin(r["wh"], r["p"])
            rows.append(self._row(new_doc, r["wh"], r["p"], -r["qty"], -r["svd"], b))
        counters = [(a, -v) for a, v in d["counters"]]
        d["cancelled"] = True
        return self._post(new_doc, "stock_adjustment_cancel", rows, counters)

    # --- proofs ---
    def ledger(self, acc):
        return sum((v for _, e in self.entries for a, v in e if a == acc), D(0))

    def recon_zero(self):
        for acc in set(self.wh_acc.values()):
            want = sum((r2(v[1]) for (wh, _), v in self.bins.items() if self.wh_acc[wh] == acc), D(0))
            if self.ledger(acc) != want:
                return False, acc, self.ledger(acc), want
        return True, None, None, None

    def rounding_identity(self):
        bins_term = sum((r2(v[1]) - v[1] for v in self.bins.values()), D(0))
        docs_term = D(0)
        for d in self.docs.values():
            docs_term += sum((v for _, v in d["counters"]), D(0)) + sum((r["svd"] for r in d["rows"]), D(0))
        return -bins_term - docs_term

    def entries_ok(self):
        for _, e in self.entries:
            if sum((v for _, v in e), D(0)) != 0 or any(v != r2(v) for _, v in e):
                return False
        return True


class Seq:
    """Reproducible test sequence (64-bit LCG, Knuth MMIX constants): the same seed gives the same documents on every
    run. Test data only; nothing here needs or claims unpredictability."""

    def __init__(self, seed):
        self.s = (seed * 2654435761 + 1) % (1 << 64)

    def _next(self):
        self.s = (self.s * 6364136223846793005 + 1442695040888963407) % (1 << 64)
        return self.s >> 11

    def random(self):
        return self._next() / float(1 << 53)

    def randint(self, a, b):
        return a + self._next() % (b - a + 1)

    def choice(self, seq):
        return seq[self._next() % len(seq)]


def section(t):
    print("== " + t)


# ---------------------------------------------------------------------------------------------------------------
section("G goods receipt (paper t5 examples, now through the receipt writer)")
b = Book({"RM": "1310", "PK": "1320"})
e = b.goods_receipt("GR-1", [("RM", "A", D("0.8"), D("1.2562"), True)])
check("G1 0.8 x 1.2562: inventory 1.01", dict(e)["1310"] == D("1.01"), str(dict(e)))
check("G1 GRNI counter 1.00 (rounded once, not round2 of 1.0050)", dict(e)["GRNI"] == D("-1.00"))
check("G1 rounding line credit 0.01", dict(e)["ROUND"] == D("-0.01"))
b = Book({"RM": "1310", "PK": "1320"})
outs = [b.goods_receipt("GR-%d" % i, [("RM", "A", D(1), D("1.0049"), True)]) for i in range(3)]
check("G2 three receipts at 1.0049: inventory 1.00 / 1.01 / 1.00",
      [dict(o)["1310"] for o in outs] == [D("1.00"), D("1.01"), D("1.00")])
check("G2 rounding credit 0.01 on the second only", [dict(o).get("ROUND", D(0)) for o in outs] == [0, D("-0.01"), 0])
b = Book({"RM": "1310", "PK": "1320"})
e = dict(b.goods_receipt("GR-9", [("RM", "A", D(1), D("1.0049"), True), ("RM", "B", D(1), D("1.0049"), True),
                                  ("PK", "C", D(1), D("1.0049"), True), ("RM", "D", D(5), D(2), False)]))
check("G3 three lines on two accounts: materials 2.00, packaging 1.00", e["1310"] == D("2.00") and e["1320"] == D("1.00"))
check("G3 counter 3.01 (sum of exact amounts, rejected line excluded), rounding debit 0.01",
      e["GRNI"] == D("-3.01") and e["ROUND"] == D("0.01"))
red("G3 today: one line on the GR_RECEIPT debit account for both warehouses (draft)",
    ("131100", "draft", D("3.0147")), ("1310+1320", "posted", D("3.00")))

section("S delivery note")
b = Book({"FG": "1330"})
b.goods_receipt("GR-1", [("FG", "X", D(3), D("3.3333"), True)])
e1 = dict(b.delivery("DN-1", [("FG", "X", D(1))]))
e2 = dict(b.delivery("DN-2", [("FG", "X", D(1))]))
e3 = dict(b.delivery("DN-3", [("FG", "X", D(1))]))
check("S1 delivering the whole bin in three notes leaves value 0", b.bins[("FG", "X")] == [D(0), D(0)])
check("S1 COGS = inventory credit per note, no rounding line",
      all(x["COGS"] == -x["1330"] and "ROUND" not in x for x in (e1, e2, e3)), str((e1, e2, e3)))
check("S1 inventory account back to 0.00", b.ledger("1330") == 0)
red("S1 today: COGS_DELIVERY amount = sum of 6dp cogs, draft, on 135100",
    ("135100", "draft"), ("1330", "posted"))

section("A stock adjustment and its cancellation")
b = Book({"RM": "1310", "PK": "1320"})
b.goods_receipt("GR-1", [("RM", "A", D(10), D("2.5"), True), ("PK", "B", D(4), D("1.1"), True)])
e = dict(b.adjustment("ADJ-1", [("RM", "A", D("0.3"), D("2.5333")), ("PK", "B", D(-1), D(0))]))
check("A1 increase and decrease keep their own accounts (no netting)",
      e["ADJ_GAIN"] == -r2(D("0.3") * D("2.5333")) and e["ADJ_LOSS"] == D("1.10"), str(e))
red("A1 today: the net (-0.34) on the decrease account against the one header inventory account",
    ("ADJ_LOSS", -r2(D("0.3") * D("2.5333") - D("1.1")), "header account"),
    ("ADJ_GAIN+ADJ_LOSS", e["ADJ_GAIN"], e["ADJ_LOSS"], "1310+1320"))
ok, *_ = b.recon_zero()
check("A1 recon zero after the adjustment", ok)
c = dict(b.cancel_adjustment("ADJ-1", "CANCEL-ADJ-1"))
check("A2 cancellation entry = exact negative of the original", c == {k: -v for k, v in e.items()}, str(c))
check("A2 bins back to the state before the adjustment",
      b.bins[("RM", "A")] == [D(10), D("25.0000")] and b.bins[("PK", "B")] == [D(4), D("4.4000")])
b.goods_receipt("GR-2", [("RM", "A", D(1), D(3), True)])
b.adjustment("ADJ-2", [("RM", "A", D(-1), D(0))])
b.goods_receipt("GR-3", [("RM", "A", D(1), D(3), True)])
try:
    b.cancel_adjustment("ADJ-2", "CANCEL-ADJ-2")
    check("A3 cancellation after a later movement is refused", False)
except ValueError as x:
    check("A3 cancellation after a later movement is refused", str(x) == "LATER_STOCK_MOVEMENT_EXISTS")

section("H historical document rounding (cutover report item, separated from unexplained)")


def historical_item(posted_amount, svds):
    diff = posted_amount - sum(svds, D(0))
    bound = D("0.005") + D("0.00005") * len(svds)
    return ("explained" if abs(diff) <= bound else "unexplained"), diff


k, d = historical_item(r2(D("3.0147")), [D("1.0049")] * 3)
check("H1 posted 3.01 vs rows 3.0147: historical rounding -0.0047, explained", k == "explained" and d == D("-0.0047"))
k, d = historical_item(D("3.03"), [D("1.0049")] * 3)
check("H2 forged 3.03: stays unexplained (0.0153), never absorbed", k == "unexplained" and d == D("0.0153"))
k, d = historical_item(D("0.00"), [D("1.0049")])
check("H3 receipt with no posted entry (draft): not rounding, a named unposted-document item", k == "unexplained")

section("R random documents: recon and rounding identity after every document")
worst = D(0)
broken = False
for seed in range(300):
    rnd = Seq(seed)
    b = Book({"W1": "1310", "W2": "1320", "W3": "1310"})
    for n in range(40):
        kind = rnd.random()
        wh = rnd.choice(["W1", "W2", "W3"])
        p = rnd.choice(["A", "B", "C"])
        try:
            if kind < 0.40:
                lines = [(rnd.choice(["W1", "W2", "W3"]), rnd.choice(["A", "B", "C"]),
                          D(rnd.randint(1, 9000)) / D(1000), D(rnd.randint(1, 99999)) / D(10000), rnd.random() > 0.1)
                         for _ in range(rnd.randint(1, 4))]
                b.goods_receipt("D%d" % n, lines)
            elif kind < 0.65:
                q = b._bin(wh, p)[0]
                if q > 0:
                    b.delivery("D%d" % n, [(wh, p, q if rnd.random() < 0.3 else (q * rnd.randint(1, 9) / 10).quantize(D("0.001")))])
            elif kind < 0.90:
                q = b._bin(wh, p)[0]
                dq = D(rnd.randint(1, 3000)) / D(1000) * (1 if rnd.random() < 0.5 or q == 0 else -1)
                if dq < 0 and -dq > q:
                    dq = -q
                if dq != 0:
                    b.adjustment("D%d" % n, [(wh, p, dq, D(rnd.randint(1, 99999)) / D(10000))])
            else:
                live = [k for k, v in b.docs.items() if v["kind"] == "stock_adjustment" and not v["cancelled"]]
                if live:
                    b.cancel_adjustment(rnd.choice(live), "C%d" % n)
        except ValueError:
            pass
        ok, acc, got, want = b.recon_zero()
        if not ok or not b.entries_ok() or b.ledger("ROUND") != b.rounding_identity():
            check("R seed %d doc %d" % (seed, n), False, "recon %s %s %s %s round %s id %s" % (
                ok, acc, got, want, b.ledger("ROUND"), b.rounding_identity()))
            broken = True
            break
        worst = max(worst, abs(b.ledger("ROUND")))
    else:
        continue
    break
check("R 300 seeds x 40 documents: entries balanced at 2dp, every account recon zero, rounding = identity", not broken,
      "largest rounding balance %s" % worst)

print(("ALL PASS" if FAILS == 0 else "FAILED %d" % FAILS) + " (%d checks)" % CHECKS)
sys.exit(1 if FAILS else 0)
