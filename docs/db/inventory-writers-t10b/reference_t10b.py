"""Reference calculator for t10-b: the remaining inventory writers under the approved P2 rule.

Design: docs/db/INVENTORY_WRITERS_T10B_DESIGN.md. Rules come from the approved OPEN-212-3 paper (t2, t4, t5, t7, t8)
and the M214 contract (gl_amount per SLE row, one posted entry per writer call, rounding line on ROUNDING_DIFFERENCE).

What it proves, per document kind (goods receipt, delivery note, stock adjustment, adjustment cancellation):
  * every entry balances and every line is at two decimals;
  * the inventory line on each warehouse account = sum of gl_amount of the document's rows on that account;
  * after every document, the GL of each inventory account = sum of round2(bin value) of the bins on that account;
  * the rounding account equals the t7 identity, with zero tolerance;
  * the cancellation entry is the exact negative of the original (no later movement is allowed on its bins).
Owner review 1 (2026-12-09):
  * H: a historical document is explained only when its posted line equals the replay of the old writer from the
    exact document value (1.00500 -> 1.01, 1.00496 -> 1.00); a bound alone accepts both wrong entries (RED);
  * C: cancelling a pre-cutover adjustment in p2 is refused; a linked correction posts as a P2 adjustment;
  * Z: ALL_LINES_ZERO on a 0.0040 document: no entry, registered once, audited, period checked, no trace on refusal.
RED rows show what today's bodies produce on the same data (one event-mapping account, one net line, draft entries).
Usage: python3 -I docs/db/inventory-writers-t10b/reference_t10b.py   (last line ALL PASS (n checks))
"""
import copy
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
        self.registry = {}                       # (source, doc) -> entry or ALL_LINES_ZERO (one per document)
        self.audit = []                          # audit rows of zero postings
        self.closed = set()                      # closed periods ("YYYY-MM")
        self.pre_cutover = {}                    # pre-cutover adjustments: doc -> legacy entry (they are in the openings)
        self.links = {}                          # correction doc -> original pre-cutover adjustment

    def atomic(self, fn, *args):
        """One writer call is one transaction: a refusal leaves no row, no entry, no registry or audit row."""
        keep = copy.deepcopy(self.__dict__)
        try:
            return fn(*args)
        except ValueError:
            self.__dict__.clear()
            self.__dict__.update(keep)
            raise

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
    def _post(self, doc, kind, rows, counters, period="2027-01"):
        # period check first, also when every line is zero (the rows are dated in that period)
        if period in self.closed:
            raise ValueError("ACCOUNTING_PERIOD_CLOSED")
        if (kind, doc) in self.registry:
            raise ValueError("INVENTORY_DOC_ALREADY_POSTED")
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
        self.docs[doc] = dict(kind=kind, counters=counters, rows=rows, entry=out, cancelled=False)
        if not out:
            # ALL_LINES_ZERO (214 contract): no entry, but the document is registered once and audited
            self.registry[(kind, doc)] = "ALL_LINES_ZERO"
            self.audit.append((kind, doc, "ALL_LINES_ZERO", [r["svd"] for r in rows]))
            return out
        self.entries.append((doc, out))
        self.registry[(kind, doc)] = out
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
        """Exact restore (the 124/191 body refuses when a later movement exists on any bin of the document).
        An adjustment submitted before the cutover is refused in p2: its entry is the legacy net entry inside the
        openings, so a P2 reversal would not undo it (section C)."""
        if doc in self.pre_cutover:
            raise ValueError("STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER")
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

    def correction(self, doc, original, lines):
        """Correction of a pre-cutover adjustment: an ordinary P2 adjustment linked to the original, at today's values.
        The original stays as it is; one link per correction; the original must be a pre-cutover adjustment."""
        if original not in self.pre_cutover:
            raise ValueError("STOCK_ADJUSTMENT_CORRECTION_TARGET_INVALID")
        self.links[doc] = original
        return self.adjustment(doc, lines)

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

section("H historical documents: replay of the old writer from the exact document value (owner review 1)")


def replay_receipt(rows):
    """rows: (qty, unit_cost the old writer used, recorded svd). The old body posted round2(sum exact qty x cost);
    each row must reproduce its recorded svd = round4(qty x cost), else the document is not replayable."""
    if any(r4(q * c) != svd for q, c, svd in rows):
        return None
    return r2(sum((q * c for q, c, _ in rows), D(0)))


def replay_delivery(rows):
    """rows: (qty, bin qty before, bin value before, recorded svd). Old body: cogs = qty x value/qty (weighted average),
    returned round6, summed, posted round2; svd = -round4(cogs) (the 214 bin replay)."""
    total = D(0)
    for q, bq, bv, svd in rows:
        cogs = q * bv / bq
        if r4(-cogs) != svd:
            return None
        total += cogs.quantize(D("0.000001"), rounding=ROUND_HALF_UP)
    return r2(total)


def replay_adjustment(svds):
    """Old body: one line of round2(|sum svd|) on each side."""
    return r2(abs(sum(svds, D(0))))


def historical(kind, posted, replay, svds):
    """Explained only when the posted line equals the replay exactly; the rounding item is replay - sum svd.
    A bound alone proves nothing: 1.00 and 1.01 are both within 0.005 of 1.0050."""
    total = sum(svds, D(0))
    if replay is None:
        return ("not_replayable", posted - total)
    if posted != replay:
        return ("unexplained", posted - total)
    return ("historical_rounding", replay - total)


def old_bound(posted, svds):
    return "explained" if abs(posted - sum(svds, D(0))) <= D("0.005") + D("0.00005") * len(svds) else "unexplained"


svd_a = r4(D("1.00500"))
check("H0 both exact values give the same recorded svd 1.0050",
      svd_a == D("1.0050") and r4(D("0.8") * D("1.2562")) == D("1.0050"))
rep = replay_receipt([(D(1), D("1.00500"), D("1.0050"))])
check("H1 exact 1.00500: the old writer posted 1.01; accepted with item +0.0050",
      historical("gr", D("1.01"), rep, [D("1.0050")]) == ("historical_rounding", D("0.0050")))
check("H1 exact 1.00500 posted 1.00: refused (unexplained)",
      historical("gr", D("1.00"), rep, [D("1.0050")])[0] == "unexplained")
red("H1 bound-only rule on 1.00500 posted 1.00", old_bound(D("1.00"), [D("1.0050")]),
    historical("gr", D("1.00"), rep, [D("1.0050")])[0])
rep = replay_receipt([(D("0.8"), D("1.2562"), D("1.0050"))])
check("H2 exact 1.00496: the old writer posted 1.00; accepted with item -0.0050",
      historical("gr", D("1.00"), rep, [D("1.0050")]) == ("historical_rounding", D("-0.0050")))
check("H2 exact 1.00496 posted 1.01: refused (unexplained)",
      historical("gr", D("1.01"), rep, [D("1.0050")])[0] == "unexplained")
red("H2 bound-only rule on 1.00496 posted 1.01", old_bound(D("1.01"), [D("1.0050")]),
    historical("gr", D("1.01"), rep, [D("1.0050")])[0])
check("H3 a row whose recorded svd the declared price does not reproduce: not replayable, never explained",
      historical("gr", D("1.00"), replay_receipt([(D("0.8"), D("1.2562"), D("1.0049"))]), [D("1.0049")])[0]
      == "not_replayable")
rep = replay_delivery([(D(1), D(3), D("10.0000"), D("-3.3333"))])
check("H4 delivery 1 of 3 at 10.0000: replay 3.33 (round6 cogs 3.333333), item 3.33 - 3.3333",
      historical("dn", D("3.33"), rep, [D("3.3333")]) == ("historical_rounding", D("-0.0033")))
check("H4 delivery posted 3.34: refused", historical("dn", D("3.34"), rep, [D("3.3333")])[0] == "unexplained")
rep = replay_adjustment([D("0.7600"), D("-1.1000"), D("-0.0033")])
check("H5 adjustment net -0.3433: replay 0.34 on each side; 0.35 refused",
      rep == D("0.34") and historical("adj", D("0.35"), rep, [D("-0.3433")])[0] == "unexplained")
check("H6 cancellation: replay = the original's posted lines negated (0.34 back), anything else refused",
      historical("cancel", D("0.34"), D("0.34"), [D("0.3433")]) == ("historical_rounding", D("-0.0033"))
      and historical("cancel", D("0.33"), D("0.34"), [D("0.3433")])[0] == "unexplained")

section("C cancellation of a pre-cutover adjustment in p2 (owner review 1)")
b = Book({"RM": "1310", "PK": "1320"})
b.bins[("RM", "A")] = [D("10.3"), D("25.7600")]
b.bins[("PK", "B")] = [D(3), D("3.3000")]
# ADJ-0 was submitted before the cutover (+0.3 at 2.5333 on RM, -1 on PK); its legacy entry, inside the openings:
b.pre_cutover["ADJ-0"] = {"ADJ_LOSS": D("0.34"), "1310": D("-0.34")}
b.docs["ADJ-0"] = dict(kind="stock_adjustment", counters=[], rows=[
    dict(doc="ADJ-0", wh="RM", p="A", qty=D("0.3"), svd=D("0.7600"), gl=D("0.76"), acc="1310"),
    dict(doc="ADJ-0", wh="PK", p="B", qty=D(-1), svd=D("-1.1000"), gl=D("-1.10"), acc="1320")], entry=[], cancelled=False)
plain_p2 = {"ADJ_GAIN": D("0.76"), "ADJ_LOSS": D("-1.10")}  # what a P2 reversal of the rows would post
after_plain = (b.pre_cutover["ADJ-0"]["ADJ_LOSS"] + plain_p2["ADJ_LOSS"], plain_p2["ADJ_GAIN"])
red("C1 plain cancellation in p2 leaves the P&L split wrong (loss, gain)", after_plain, (D("0.34"), D(0)))
try:
    b.cancel_adjustment("ADJ-0", "CANCEL-ADJ-0")
    check("C1 refused STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER", False)
except ValueError as x:
    check("C1 refused STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER", str(x) == "STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER")
e = dict(b.correction("COR-1", "ADJ-0", [("RM", "A", D("-0.3"), D(0)), ("PK", "B", D(1), D("1.1"))]))
check("C2 linked correction posts as an ordinary P2 adjustment at today's values",
      e == {"1310": D("-0.75"), "1320": D("1.10"), "ADJ_GAIN": D("-1.10"), "ADJ_LOSS": D("0.75")}, str(e))
check("C2 the correction is linked to the original, which stays as it is",
      b.links == {"COR-1": "ADJ-0"} and "ADJ-0" in b.pre_cutover)
try:
    b.correction("COR-2", "COR-1", [("RM", "A", D(1), D(1))])
    check("C3 a correction of a non pre-cutover adjustment is refused", False)
except ValueError as x:
    check("C3 a correction of a non pre-cutover adjustment is refused", str(x) == "STOCK_ADJUSTMENT_CORRECTION_TARGET_INVALID")

section("Z ALL_LINES_ZERO (214 contract) on a 0.0040 document (owner review 1)")
b = Book({"RM": "1310"})
e = b.goods_receipt("GR-Z1", [("RM", "A", D(1), D("0.0040"), True)])
check("Z1 receipt of 0.0040: svd 0.0040, gl_amount 0.00, GRNI 0.00, no rounding: no entry",
      e == [] and b.rows[-1]["svd"] == D("0.0040") and b.rows[-1]["gl"] == 0 and b.entries == [])
check("Z1 registered once as ALL_LINES_ZERO and audited",
      b.registry.get(("goods_receipt", "GR-Z1")) == "ALL_LINES_ZERO" and len(b.audit) == 1)
ok, *_ = b.recon_zero()
check("Z1 recon zero and rounding identity zero", ok and b.ledger("ROUND") == b.rounding_identity() == 0)
try:
    b._post("GR-Z1", "goods_receipt", [], [])
    check("Z2 the same document cannot be posted twice", False)
except ValueError as x:
    check("Z2 the same document cannot be posted twice", str(x) == "INVENTORY_DOC_ALREADY_POSTED")
red("Z2 the 214 poster keeps no record of a zero posting (records)", 0, len([k for k in b.registry if k[1] == "GR-Z1"]))
e = dict(b.goods_receipt("GR-Z2", [("RM", "A", D(1), D("0.0040"), True)]))
check("Z3 second 0.0040: bin 0.0080 rounds to 0.01: inventory 0.01, GRNI 0.00, rounding credit 0.01",
      e == {"1310": D("0.01"), "ROUND": D("-0.01")}, str(e))
ok, *_ = b.recon_zero()
check("Z3 recon zero and rounding identity zero", ok and b.ledger("ROUND") == b.rounding_identity())
b.closed.add("2027-01")
try:
    b.atomic(b.goods_receipt, "GR-Z4", [("RM", "A", D(1), D("0.0040"), True)])
    check("Z4 a zero document in a closed period is refused, with no trace", False)
except ValueError as x:
    check("Z4 a zero document in a closed period is refused, with no trace",
          str(x) == "ACCOUNTING_PERIOD_CLOSED" and b.bins[("RM", "A")] == [D(2), D("0.0080")] and len(b.audit) == 1)
b.closed.clear()
d = b.delivery("DN-Z5", [("RM", "A", D(1))])
check("Z5 delivery of 1 of 2 units of the 0.0080 bin (0.0040): gl -0.01 (0.01 -> 0.00), COGS 0.01",
      dict(d) == {"1310": D("-0.01"), "COGS": D("0.01")}, str(d))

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
                b.atomic(b.goods_receipt, "D%d" % n, lines)
            elif kind < 0.65:
                q = b._bin(wh, p)[0]
                if q > 0:
                    b.atomic(b.delivery, "D%d" % n, [(wh, p, q if rnd.random() < 0.3 else (q * rnd.randint(1, 9) / 10).quantize(D("0.001")))])
            elif kind < 0.90:
                q = b._bin(wh, p)[0]
                dq = D(rnd.randint(1, 3000)) / D(1000) * (1 if rnd.random() < 0.5 or q == 0 else -1)
                if dq < 0 and -dq > q:
                    dq = -q
                if dq != 0:
                    b.atomic(b.adjustment, "D%d" % n, [(wh, p, dq, D(rnd.randint(1, 99999)) / D(10000))])
            else:
                live = [k for k, v in b.docs.items() if v["kind"] == "stock_adjustment" and not v["cancelled"]]
                if live:
                    b.atomic(b.cancel_adjustment, rnd.choice(live), "C%d" % n)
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
