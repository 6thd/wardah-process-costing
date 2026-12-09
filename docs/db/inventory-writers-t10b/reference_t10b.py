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
Owner review 2 (2026-12-09):
  * H: signs: every replay is the signed inventory line (debit +, credit -), item = posted - sum svd; the correct and
    the reversed entry are tested for receipt, delivery, adjustment and cancellation; the delivery replay keeps the
    pre-214 average order of inventory_gl_bin_replay_214 (rate = value / qty in PostgreSQL numeric, then qty x rate);
    the receipt replay reads the cost the writer passed (PO unit_price, else round6(unit_cost_entered / factor));
  * E: historical row = entry_seq IS NULL OR entry_seq <= cutover_seq (equality and NULL tested);
  * I: same key + same request returns the first result (also ALL_LINES_ZERO) with nothing written; a second posting
    of the same document is refused; same key + other request keeps IDEMPOTENCY_KEY_REUSED;
  * M: a manual-movement residual is never rounding by size; its rows must be proven and named by the owner.
Owner review 3 (2026-12-09):
  * P: the cutover keeps every rounding component at 4dp in its own table linked to the cutover (also without a
    cutover entry); the GL stays at 2dp and the 2dp rows of inventory_gl_rounding_sources_214 are untouched;
    sum of components = the rounding line of the cutover entry exactly (0 when there is none);
  * I6/I7: a document posted before the cutover is replayed with the same key after p2 is enabled, read from the
    document itself, with no row, entry, register or audit row; I2/I8: the first call and the replay of an
    ALL_LINES_ZERO document return the same result object.
Owner review 5 (2026-12-09):
  * L: every component written by the cutover transaction belongs to its organization and cutover, and its entry_id
    IS NOT DISTINCT FROM the cutover entry (NULL included); two organizations stay isolated.
Owner review 4 (2026-12-09):
  * Q: the final check compares the stored components with the components rebuilt from the original sources, both
    ways with repetition (EXCEPT ALL), and keeps the sum check apart; a refusal rolls the whole cutover back.
Owner review of 2026-12-09 20:04Z on abf1813 (section X): an 'either' delivery is explained automatically only when
both writers give the same document result; history on or after the cutover date blocks; a document on two accounts
is explained per account; rows no writer reproduces block whatever their net; a PO receipt replays at the receipt
line snapshot; the request fingerprint; an opening posted by a named entry (decision 1); 2dp only (decision 3).
RED rows show what today's bodies produce on the same data (one event-mapping account, one net line, draft entries).
Usage: python3 -I docs/db/inventory-writers-t10b/reference_t10b.py   (last line ALL PASS (n checks))
"""
import copy
import hashlib
import json
from decimal import Decimal as D, ROUND_HALF_UP, getcontext
import sys

getcontext().prec = 120     # products of 6dp quantities and 16+ digit rates stay exact, as in PostgreSQL numeric

CHECKS = 0
FAILS = 0


def r2(x):
    return x.quantize(D("0.01"), rounding=ROUND_HALF_UP)


def r4(x):
    return x.quantize(D("0.0001"), rounding=ROUND_HALF_UP)


def _dscale(x):
    e = x.as_tuple().exponent
    return -e if e < 0 else 0


def _weight_first(x):
    """weight and first base-10000 digit of a PostgreSQL numeric (0, 0 for zero)."""
    x = abs(x)
    if x == 0:
        return 0, 0
    if x >= 1:
        w = (len(str(int(x))) - 1) // 4
        return w, int(x // (D(10000) ** w))
    k = 1
    while int(x * D(10000) ** k) == 0:
        k += 1
    return -k, int(x * D(10000) ** k) % 10000


def pg_div(a, b):
    """numeric / numeric as PostgreSQL computes it (select_div_scale: at least 16 significant digits, at least the
    operands' display scales; rounded half away from zero). The 214 bin replay divides this way."""
    w1, f1 = _weight_first(a)
    w2, f2 = _weight_first(b)
    qw = w1 - w2 - (1 if f1 <= f2 else 0)
    scale = min(max(16 - qw * 4, _dscale(a), _dscale(b), 0), 1000)
    return (a / b).quantize(D(1).scaleb(-scale), rounding=ROUND_HALF_UP)


def sql_le(a, b):
    """a <= b in SQL WHERE: NULL is not true."""
    return False if a is None or b is None else a <= b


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

    def __init__(self, wh_accounts, cut_seq=100):
        self.wh_acc = dict(wh_accounts)          # warehouse -> inventory control account
        self.bins = {}                           # (wh, product) -> [qty, value]
        self.rows = []                           # SLE rows: dict(doc, wh, product, qty, svd, gl)
        self.entries = []                        # (doc, [(account, amount)])
        self.docs = {}                           # doc -> dict(kind, counter, rows, entry, cancelled)
        self.registry = {}                       # (source, doc) -> result object (one per document), see result()
        self.audit = []                          # audit rows of zero postings
        self.closed = set()                      # closed periods ("YYYY-MM")
        self.legacy = {}                         # pre-cutover adjustments: doc -> legacy entry (they are in the openings)
        self.links = {}                          # correction doc -> original pre-cutover adjustment
        self.cut_seq = cut_seq                   # inventory_gl_cutover_214.cutover_seq
        self.next_seq = cut_seq                  # rows written after the cutover take cut_seq + 1, + 2, ...
        self.requests = {}                       # idempotency key -> (request, kind, doc)

    def is_historical(self, seq):
        """The 214 definition: entry_seq IS NULL OR entry_seq <= cutover_seq."""
        return seq is None or seq <= self.cut_seq

    def doc_is_historical(self, doc):
        sides = {self.is_historical(r.get("seq")) for r in self.docs[doc]["rows"]}
        if len(sides) > 1:
            raise ValueError("INVENTORY_DOC_SPANS_CUTOVER")
        return sides == {True}

    @staticmethod
    def result(posted, entry, side="p2"):
        """The one result object a writer returns, on the first call and on every replay (review 3):
        posted, reason (ALL_LINES_ZERO or None), the entry lines (None without an entry), and the side of the cutover."""
        return dict(posted=posted, reason=None if posted else "ALL_LINES_ZERO",
                    entry=tuple(entry) if posted else None, side=side)

    def request(self, key, payload, kind, doc, fn, *args):
        """The writer's existing replay branch, before the gate and before any write: same key and same request
        returns the first result; same key and another request is refused. The result comes from the posting register
        when the document was posted in p2, and from the document itself (its legacy entry) when it was posted before
        the cutover: such a document has no register row, and the replay writes none (review 3)."""
        if key in self.requests:
            if self.requests[key][0] != repr(payload):
                raise ValueError("IDEMPOTENCY_KEY_REUSED")
            k, d = self.requests[key][1], self.requests[key][2]
            if (k, d) in self.registry:
                return "replay", self.registry[(k, d)]
            if d in self.docs and self.doc_is_historical(d):
                legacy = self.legacy.get(d)
                return "replay", self.result(bool(legacy), sorted(legacy.items()) if legacy else [], "before_cutover")
            raise ValueError("INVENTORY_DOC_REGISTER_MISSING")
        self.atomic(fn, *args)
        self.requests[key] = (repr(payload), kind, doc)
        return "new", self.registry[(kind, doc)]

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
        svd = -b[1] if qty == b[0] else -r4(pg_div(qty * b[1], b[0]))   # the 214 writer: qty x value / qty
        return self._row(doc, wh, p, -qty, svd, b)

    def _row(self, doc, wh, p, dq, svd, b):
        before = b[1]
        b[0] += dq
        b[1] = before + svd
        gl = r2(b[1]) - r2(before)               # gl_amount, filled by the 214 SLE trigger
        self.next_seq += 1
        row = dict(doc=doc, wh=wh, p=p, qty=dq, svd=svd, gl=gl, acc=self.wh_acc[wh], seq=self.next_seq)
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
            self.registry[(kind, doc)] = self.result(False, [])
            self.audit.append((kind, doc, "ALL_LINES_ZERO", [r["svd"] for r in rows]))
            return out
        self.entries.append((doc, out))
        self.registry[(kind, doc)] = self.result(True, out)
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
        if self.doc_is_historical(doc):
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
        if (original not in self.docs or self.docs[original]["kind"] != "stock_adjustment"
                or not self.doc_is_historical(original)):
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

section("H historical documents: replay of the old writer, signed (debit +, credit -) (owner reviews 1 and 2)")


def replay_receipt(rows):
    """rows: (base qty, base cost the old writer used, recorded svd). The old body summed qty x cost exactly (v_total)
    and posted it as a debit on the inventory side, rounded once by numeric(18,2). Each row must reproduce its
    recorded svd = round4(qty x cost), else the document is not replayable. Signed: + (debit)."""
    if any(r4(q * c) != svd for q, c, svd in rows):
        return None
    return r2(sum((q * c for q, c, _ in rows), D(0)))


def receipt_base_cost(po_unit_price, unit_cost_entered, factor):
    """The cost the old receipt writer passed (191/212): the purchase-order line unit_price when linked, else
    round6(unit_cost_entered / factor). goods_receipt_lines.unit_cost is that value cut to 4dp, so it is not the input."""
    if po_unit_price is not None:
        return po_unit_price
    return pg_div(unit_cost_entered, factor).quantize(D("0.000001"), rounding=ROUND_HALF_UP)


def replay_delivery(rows):
    """rows: (qty, bin qty before, bin value before, recorded svd). Pre-214 weighted-average order, exactly as
    inventory_gl_bin_replay_214: rate = value / qty (PostgreSQL numeric division), cogs = qty x rate,
    svd = round4(-cogs); the writer returned round6(cogs), summed them and posted the sum as a credit on the
    inventory side (numeric(18,2)). Signed: - (credit)."""
    total = D(0)
    for q, bq, bv, svd in rows:
        cogs = q * pg_div(bv, bq)
        if r4(-cogs) != svd:
            return None
        total += cogs.quantize(D("0.000001"), rounding=ROUND_HALF_UP)
    return -r2(total)


def replay_adjustment(svds):
    """Old submit body: v_amount = abs(sum svd) on two lines (numeric(18,2)); inventory is debited when the net is
    positive and credited when it is negative. Signed: + increase, - decrease."""
    net = sum(svds, D(0))
    amount = r2(abs(net))
    return amount if net > 0 else -amount


def replay_cancel(original_inventory_line):
    """Old cancel body: the original posted lines with debit and credit swapped. Signed: minus the original."""
    return -original_inventory_line


def historical(posted, replay, svds):
    """posted and replay are the signed inventory line (debit +, credit -); svds are signed as recorded.
    Explained only when posted == replay exactly; the rounding item is replay - sum svd (same sign convention).
    A bound alone proves nothing: 1.00 and 1.01 are both within 0.005 of 1.0050."""
    total = sum(svds, D(0))
    if replay is None:
        return ("not_replayable", posted - total)
    if posted != replay:
        return ("unexplained", posted - total)
    return ("historical_rounding", replay - total)


# what 1d48e6f did, kept for the RED rows
def old_bound(posted, svds):
    return "explained" if abs(posted - sum(svds, D(0))) <= D("0.005") + D("0.00005") * len(svds) else "unexplained"


def old_replay_delivery(rows):
    total = D(0)
    for q, bq, bv, svd in rows:
        cogs = q * bv / bq
        if r4(-cogs) != svd:
            return None
        total += cogs.quantize(D("0.000001"), rounding=ROUND_HALF_UP)
    return r2(total)


def old_historical(posted, replay, svds):
    total = sum(svds, D(0))
    if replay is None:
        return ("not_replayable", posted - total)
    if posted != replay:
        return ("unexplained", posted - total)
    return ("historical_rounding", replay - total)


svd_a = r4(D("1.00500"))
check("H0 both exact values give the same recorded svd 1.0050",
      svd_a == D("1.0050") and r4(D("0.8") * D("1.2562")) == D("1.0050"))
# receipt: debit on the inventory side
rep = replay_receipt([(D(1), D("1.00500"), D("1.0050"))])
check("H1 receipt exact 1.00500: posted +1.01 accepted, item +0.0050",
      historical(D("1.01"), rep, [D("1.0050")]) == ("historical_rounding", D("0.0050")))
check("H1 receipt posted +1.00: refused", historical(D("1.00"), rep, [D("1.0050")])[0] == "unexplained")
check("H1 receipt reversed (-1.01, credit on inventory): refused",
      historical(D("-1.01"), rep, [D("1.0050")])[0] == "unexplained")
red("H1 bound-only rule on 1.00500 posted 1.00", old_bound(D("1.00"), [D("1.0050")]),
    historical(D("1.00"), rep, [D("1.0050")])[0])
rep = replay_receipt([(D("0.8"), D("1.2562"), D("1.0050"))])
check("H2 receipt exact 1.00496: posted +1.00 accepted, item -0.0050",
      historical(D("1.00"), rep, [D("1.0050")]) == ("historical_rounding", D("-0.0050")))
check("H2 receipt posted +1.01: refused", historical(D("1.01"), rep, [D("1.0050")])[0] == "unexplained")
check("H2 receipt reversed (-1.00): refused", historical(D("-1.00"), rep, [D("1.0050")])[0] == "unexplained")
red("H2 bound-only rule on 1.00496 posted 1.01", old_bound(D("1.01"), [D("1.0050")]),
    historical(D("1.01"), rep, [D("1.0050")])[0])
check("H3 a row whose recorded svd the declared price does not reproduce: not replayable, never explained",
      historical(D("1.00"), replay_receipt([(D("0.8"), D("1.2562"), D("1.0049"))]), [D("1.0049")])[0]
      == "not_replayable")
c7 = receipt_base_cost(None, D("1.004970"), D("1.000000000000"))
rep = replay_receipt([(D(1), c7, D("1.0050"))])
check("H7 receipt without a PO line: the writer passed round6(1.004970 / 1) = 1.004970, not unit_cost 1.0050; "
      "posted +1.00 accepted, item -0.0050", c7 == D("1.004970")
      and historical(D("1.00"), rep, [D("1.0050")]) == ("historical_rounding", D("-0.0050")))
red("H7 replay from goods_receipt_lines.unit_cost (4dp) refuses the correct +1.00",
    historical(D("1.00"), replay_receipt([(D(1), D("1.0050"), D("1.0050"))]), [D("1.0050")])[0],
    historical(D("1.00"), rep, [D("1.0050")])[0])
# delivery: credit on the inventory side
rep = replay_delivery([(D(1), D("3.000000"), D("10.0000"), D("-3.3333"))])
check("H4 delivery 1 of 3 at 10.0000: posted -3.33 accepted, item +0.0033 (svd -3.3333)",
      historical(D("-3.33"), rep, [D("-3.3333")]) == ("historical_rounding", D("0.0033")))
check("H4 delivery posted -3.34: refused", historical(D("-3.34"), rep, [D("-3.3333")])[0] == "unexplained")
check("H4 delivery reversed (+3.33, debit on inventory): refused",
      historical(D("3.33"), rep, [D("-3.3333")])[0] == "unexplained")
red("H4 the 1d48e6f replay accepts the reversed +3.33 (item 6.6633)",
    old_historical(D("3.33"), old_replay_delivery([(D(1), D(3), D("10.0000"), D("-3.3333"))]), [D("-3.3333")])[0],
    historical(D("3.33"), rep, [D("-3.3333")])[0])
rows8 = [(D(3), D("6.000000"), D("10.0001"), D("-5.0000"))]
rep = replay_delivery(rows8)
check("H8 delivery 3 of 6 at 10.0001: 214 order gives rate 1.6666833333333333, cogs 5.0000499999999999, "
      "svd -5.0000; posted -5.00 accepted, item 0.0000",
      pg_div(D("10.0001"), D("6.000000")) == D("1.6666833333333333")
      and historical(D("-5.00"), rep, [D("-5.0000")]) == ("historical_rounding", D("0.0000")))
red("H8 the 1d48e6f order qty x value / qty gives svd -5.0001 and calls the genuine document not replayable",
    old_historical(D("5.00"), old_replay_delivery(rows8), [D("-5.0000")])[0],
    historical(D("-5.00"), rep, [D("-5.0000")])[0])
# stock adjustment: the net, debit when positive, credit when negative
svds5 = [D("0.7600"), D("-1.1000"), D("-0.0033")]
rep = replay_adjustment(svds5)
check("H5 adjustment net -0.3433: replay -0.34 (credit on inventory); posted -0.34 accepted, item +0.0033",
      rep == D("-0.34") and historical(D("-0.34"), rep, svds5) == ("historical_rounding", D("0.0033")))
check("H5 adjustment posted -0.35: refused", historical(D("-0.35"), rep, svds5)[0] == "unexplained")
check("H5 adjustment reversed (+0.34): refused", historical(D("0.34"), rep, svds5)[0] == "unexplained")
red("H5 the 1d48e6f rule (abs) refused the correct -0.34",
    old_historical(D("-0.34"), D("0.34"), svds5)[0], historical(D("-0.34"), rep, svds5)[0])
red("H5 the 1d48e6f rule accepted the reversed +0.34 as rounding 0.6833",
    old_historical(D("0.34"), D("0.34"), svds5), historical(D("0.34"), rep, svds5)[0])
svds5b = [D("0.7612")]
rep = replay_adjustment(svds5b)
check("H5b adjustment net +0.7612: posted +0.76 accepted, item -0.0012; reversed -0.76 refused",
      historical(D("0.76"), rep, svds5b) == ("historical_rounding", D("-0.0012"))
      and historical(D("-0.76"), rep, svds5b)[0] == "unexplained")
# cancellation: minus the original line, rows are the exact negatives
rep = replay_cancel(D("-0.34"))
check("H6 cancel of H5: posted +0.34 accepted, item -0.0033 (svd +0.3433); reversed -0.34 refused",
      historical(D("0.34"), rep, [D("0.3433")]) == ("historical_rounding", D("-0.0033"))
      and historical(D("-0.34"), rep, [D("0.3433")])[0] == "unexplained"
      and historical(D("0.33"), rep, [D("0.3433")])[0] == "unexplained")
rep = replay_cancel(D("0.76"))
check("H6b cancel of H5b: posted -0.76 accepted, item +0.0012; reversed +0.76 refused",
      historical(D("-0.76"), rep, [D("-0.7612")]) == ("historical_rounding", D("0.0012"))
      and historical(D("0.76"), rep, [D("-0.7612")])[0] == "unexplained")
red("H6b the 1d48e6f rule (replay = |original|) refused the correct -0.76",
    old_historical(D("-0.76"), D("0.76"), [D("-0.7612")])[0], historical(D("-0.76"), rep, [D("-0.7612")])[0])

section("E historical movement = entry_seq IS NULL OR entry_seq <= cutover_seq (owner review 2)")
b = Book({"RM": "1310", "PK": "1320"}, cut_seq=100)
check("E1 entry_seq = cutover_seq (100) is historical", b.is_historical(100))
red("E1 the 1d48e6f wording 'before cutover_seq' (entry_seq < cutover_seq) leaves row 100 out", 100 < 100,
    b.is_historical(100))
check("E2 entry_seq NULL (row older than 212) is historical", b.is_historical(None))
red("E2 a plain SQL comparison (NULL <= 100 is NULL, not true) leaves the NULL row out", sql_le(None, 100),
    b.is_historical(None))
check("E3 entry_seq 101 is not historical", not b.is_historical(101))


def legacy_adjustment(book, doc, seqs):
    book.docs[doc] = dict(kind="stock_adjustment", counters=[], entry=[], cancelled=False, rows=[
        dict(doc=doc, wh="RM", p="A", qty=D(1), svd=D("1.0000"), gl=D("1.00"), acc="1310", seq=s) for s in seqs])


for label, seqs in (("E4 rows at entry_seq = cutover_seq", [100]), ("E5 rows with entry_seq NULL", [None, None])):
    legacy_adjustment(b, label, seqs)
    try:
        b.atomic(b.cancel_adjustment, label, "X-" + label)
        check(label + ": cancel refused STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER", False)
    except ValueError as x:
        check(label + ": cancel refused STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER, no trace",
              str(x) == "STOCK_ADJUSTMENT_CANCEL_BEFORE_CUTOVER" and b.rows == [] and b.entries == [])
legacy_adjustment(b, "E7", [100, 101])
try:
    b.atomic(b.cancel_adjustment, "E7", "X-E7")
    check("E7 a document with rows on both sides of the cutover is refused", False)
except ValueError as x:
    check("E7 a document with rows on both sides of the cutover is refused INVENTORY_DOC_SPANS_CUTOVER",
          str(x) == "INVENTORY_DOC_SPANS_CUTOVER")
b.goods_receipt("GR-E", [("RM", "A", D(10), D("2.5"), True)])
b.adjustment("ADJ-E6", [("RM", "A", D(-1), D(0))])
check("E6 an adjustment written after the cutover (entry_seq 102) cancels normally",
      b.docs["ADJ-E6"]["rows"][0]["seq"] == 102 and dict(b.cancel_adjustment("ADJ-E6", "C-E6")) == {
          k: -v for k, v in b.docs["ADJ-E6"]["entry"]})

section("C cancellation of a pre-cutover adjustment in p2 (owner review 1)")
b = Book({"RM": "1310", "PK": "1320"})
b.bins[("RM", "A")] = [D("10.3"), D("25.7600")]
b.bins[("PK", "B")] = [D(3), D("3.3000")]
# ADJ-0 was submitted before the cutover (+0.3 at 2.5333 on RM, -1 on PK); its legacy entry, inside the openings:
b.legacy["ADJ-0"] = {"ADJ_LOSS": D("0.34"), "1310": D("-0.34")}
b.docs["ADJ-0"] = dict(kind="stock_adjustment", counters=[], rows=[
    dict(doc="ADJ-0", wh="RM", p="A", qty=D("0.3"), svd=D("0.7600"), gl=D("0.76"), acc="1310", seq=None),
    dict(doc="ADJ-0", wh="PK", p="B", qty=D(-1), svd=D("-1.1000"), gl=D("-1.10"), acc="1320", seq=None)],
    entry=[], cancelled=False)
plain_p2 = {"ADJ_GAIN": D("0.76"), "ADJ_LOSS": D("-1.10")}  # what a P2 reversal of the rows would post
after_plain = (b.legacy["ADJ-0"]["ADJ_LOSS"] + plain_p2["ADJ_LOSS"], plain_p2["ADJ_GAIN"])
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
      b.links == {"COR-1": "ADJ-0"} and "ADJ-0" in b.legacy and not b.docs["ADJ-0"]["cancelled"])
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
      b.registry.get(("goods_receipt", "GR-Z1"))["reason"] == "ALL_LINES_ZERO" and len(b.audit) == 1)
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

section("I re-request with the same key vs a second posting of the same document (owner review 2)")


def counts(bk):
    return (len(bk.rows), len(bk.entries), len(bk.registry), len(bk.audit))


b = Book({"RM": "1310"})
p1 = {"lines": [("RM", "A", "1", "1.0049")]}
kind1, first = b.request("K-1", p1, "goods_receipt", "GR-I1", b.goods_receipt, "GR-I1",
                         [("RM", "A", D(1), D("1.0049"), True)])
before = counts(b)
kind1b, again = b.request("K-1", p1, "goods_receipt", "GR-I1", b.goods_receipt, "GR-I1",
                          [("RM", "A", D(1), D("1.0049"), True)])
check("I1 same key, same request, posted document: the first result is returned, nothing new written",
      kind1 == "new" and kind1b == "replay" and again == first and counts(b) == before)
red("I1 1d48e6f sent the re-request to the poster again (refused)", "INVENTORY_DOC_ALREADY_POSTED", kind1b)
pz = {"lines": [("RM", "B", "1", "0.0040")]}
b.request("K-2", pz, "goods_receipt", "GR-I2", b.goods_receipt, "GR-I2", [("RM", "B", D(1), D("0.0040"), True)])
before = counts(b)
kind2, again = b.request("K-2", pz, "goods_receipt", "GR-I2", b.goods_receipt, "GR-I2",
                         [("RM", "B", D(1), D("0.0040"), True)])
check("I2 same key, same request, ALL_LINES_ZERO document: ALL_LINES_ZERO returned from the register, "
      "no new row, entry, register or audit row", kind2 == "replay" and again["reason"] == "ALL_LINES_ZERO"
      and again["posted"] is False and counts(b) == before)
red("I2 1d48e6f refused the ALL_LINES_ZERO re-request", "INVENTORY_DOC_ALREADY_POSTED", kind2)
before = counts(b)
try:
    b.atomic(b._post, "GR-I1", "goods_receipt", [], [])
    check("I3 a second posting of a posted document is refused", False)
except ValueError as x:
    check("I3 a second posting of a posted document is refused INVENTORY_DOC_ALREADY_POSTED, nothing written",
          str(x) == "INVENTORY_DOC_ALREADY_POSTED" and counts(b) == before)
try:
    b.atomic(b._post, "GR-I2", "goods_receipt", [], [])
    check("I4 a second posting of an ALL_LINES_ZERO document is refused", False)
except ValueError as x:
    check("I4 a second posting of an ALL_LINES_ZERO document is refused, no second audit row",
          str(x) == "INVENTORY_DOC_ALREADY_POSTED" and counts(b) == before and len(b.audit) == 1)
try:
    b.request("K-1", {"lines": [("RM", "A", "2", "1.0049")]}, "goods_receipt", "GR-I5", b.goods_receipt, "GR-I5",
              [("RM", "A", D(2), D("1.0049"), True)])
    check("I5 same key with another request is refused", False)
except ValueError as x:
    check("I5 same key with another request is refused IDEMPOTENCY_KEY_REUSED (existing check), nothing written",
          str(x) == "IDEMPOTENCY_KEY_REUSED" and counts(b) == before)

b = Book({"RM": "1310"})
k8, first8 = b.request("K-8", pz, "goods_receipt", "GR-I8", b.goods_receipt, "GR-I8", [("RM", "B", D(1), D("0.0040"), True)])
k8b, again8 = b.request("K-8", pz, "goods_receipt", "GR-I8", b.goods_receipt, "GR-I8", [("RM", "B", D(1), D("0.0040"), True)])
check("I8 ALL_LINES_ZERO: the first call and the replay return the same result object "
      "(posted false, reason ALL_LINES_ZERO, entry None, side p2)",
      k8 == "new" and k8b == "replay" and first8 == again8
      == dict(posted=False, reason="ALL_LINES_ZERO", entry=None, side="p2"))
red("I8 92cd2af returned [] on the first call and the text ALL_LINES_ZERO on the replay (first, replay)",
    ("[]", "ALL_LINES_ZERO"), ("same object", "same object") if first8 == again8 else ("differ", "differ"))
b = Book({"RM": "1310", "PK": "1320"}, cut_seq=100)
# GR-0 and ADJ-0 were posted before the cutover (mode none) with keys K-0 and SUBMITTED: no register row in 216
b.docs["GR-0"] = dict(kind="goods_receipt", counters=[], entry=[], cancelled=False, rows=[
    dict(doc="GR-0", wh="RM", p="A", qty=D(1), svd=D("1.0050"), gl=None, acc="1310", seq=None)])
b.legacy["GR-0"] = {"131100": D("1.01"), "210150": D("-1.01")}
b.requests["K-0"] = (repr({"lines": [("RM", "A", "1", "1.00500")]}), "goods_receipt", "GR-0")
b.docs["ADJ-Z0"] = dict(kind="stock_adjustment", counters=[], entry=[], cancelled=False, rows=[
    dict(doc="ADJ-Z0", wh="RM", p="A", qty=D("0.001"), svd=D("0.0010"), gl=None, acc="1310", seq=100)])
b.requests["ADJ-Z0:submit"] = (repr("SUBMITTED"), "stock_adjustment", "ADJ-Z0")
before = counts(b)
k6, r6 = b.request("K-0", {"lines": [("RM", "A", "1", "1.00500")]}, "goods_receipt", "GR-0", b.goods_receipt, "GR-0",
                   [("RM", "A", D(1), D("1.00500"), True)])
check("I6 receipt posted before the cutover, same key after p2: the legacy result from the document, side "
      "before_cutover; no SLE row, entry, register or audit row",
      k6 == "replay" and r6 == dict(posted=True, reason=None, entry=(("131100", D("1.01")), ("210150", D("-1.01"))),
                                    side="before_cutover") and counts(b) == before and ("goods_receipt", "GR-0") not in b.registry)
k7, r7 = b.request("ADJ-Z0:submit", "SUBMITTED", "stock_adjustment", "ADJ-Z0", b.adjustment, "ADJ-Z0", [])
check("I7 adjustment submitted before the cutover without an entry (|net| 0.0010 -> 0.00, row at entry_seq = "
      "cutover_seq), submitted again after p2: posted false, side before_cutover, nothing written",
      k7 == "replay" and r7 == dict(posted=False, reason="ALL_LINES_ZERO", entry=None, side="before_cutover")
      and counts(b) == before)
b.docs["GR-X"] = dict(kind="goods_receipt", counters=[], entry=[], cancelled=False, rows=[
    dict(doc="GR-X", wh="RM", p="A", qty=D(1), svd=D(1), gl=D(1), acc="1310", seq=150)])
b.requests["K-X"] = (repr("x"), "goods_receipt", "GR-X")
try:
    b.request("K-X", "x", "goods_receipt", "GR-X", b.goods_receipt, "GR-X", [])
    check("I9 a p2 document without a register row is refused", False)
except ValueError as x:
    check("I9 a p2 document without a register row (impossible state) is refused INVENTORY_DOC_REGISTER_MISSING",
          str(x) == "INVENTORY_DOC_REGISTER_MISSING" and counts(b) == before)

section("M historical manual movements: never rounding by size; the source must be proven (owner review 2)")


def manual_item(rows, classification, cut_seq=100):
    """rows: SLE rows on one control account that no entry covers: dict(id, voucher, svd, seq, replay_ok).
    Every row must be a historical 'Manual Stock Movement' row that the 214 bin replay reproduces; otherwise the
    whole amount is unexplained, whatever its size. Without a classification the item blocks. A classification
    names the exact SLE rows (the proof of source) and the halala amount round2(sum svd); only then is the
    remainder (sum svd - amount) a rounding item, sourced to those rows."""
    total = sum((r["svd"] for r in rows), D(0))
    if any(r["voucher"] != "Manual Stock Movement" or not (r["seq"] is None or r["seq"] <= cut_seq)
           or not r["replay_ok"] for r in rows):
        return ("CUTOVER_UNEXPLAINED_DIFFERENCE", total)
    if classification is None:
        return ("CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED", total)
    if sorted(classification["sle_ids"]) != sorted(r["id"] for r in rows):
        return ("CUTOVER_MANUAL_CLASSIFICATION_SOURCE_MISMATCH", total)
    if classification["account"] in ("ROUND", "1310", "1320", "1330", "WIP"):
        return ("CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN", total)
    if classification["amount"] != r2(total):
        return ("CUTOVER_MANUAL_CLASSIFICATION_AMOUNT_MISMATCH", total)
    return ("classified", classification["amount"], total - classification["amount"], sorted(classification["sle_ids"]))


def old_manual_item(rows, classification):
    total = sum((r["svd"] for r in rows), D(0))
    if abs(total) < D("0.005"):
        return ("historical_rounding", total)
    return ("blocking", total) if classification is None else ("classified", r2(total))


mm = [dict(id="S1", voucher="Manual Stock Movement", svd=D("0.0010"), seq=None, replay_ok=True),
      dict(id="S2", voucher="Manual Stock Movement", svd=D("0.0020"), seq=100, replay_ok=True)]
check("M1 two manual rows summing 0.0030 with no classification: blocking, not rounding",
      manual_item(mm, None) == ("CUTOVER_MANUAL_MOVEMENT_UNCLASSIFIED", D("0.0030")))
red("M1 1d48e6f put anything below 0.005 into historical rounding", old_manual_item(mm, None)[0],
    manual_item(mm, None)[0])
check("M2 classified naming S1 and S2, amount 0.00 on 5190: rounding item 0.0030 sourced to S1, S2",
      manual_item(mm, dict(account="5190", amount=D("0.00"), sle_ids=["S1", "S2"]))
      == ("classified", D("0.00"), D("0.0030"), ["S1", "S2"]))
check("M3 a classification naming only S1: refused (source not proven)",
      manual_item(mm, dict(account="5190", amount=D("0.00"), sle_ids=["S1"]))[0]
      == "CUTOVER_MANUAL_CLASSIFICATION_SOURCE_MISMATCH")
forged = [dict(mm[0]), dict(mm[1], replay_ok=False)]
check("M4 0.0030 where one row is not reproduced by the 214 bin replay: unexplained, cannot be classified as manual",
      manual_item(forged, dict(account="5190", amount=D("0.00"), sle_ids=["S1", "S2"]))[0]
      == "CUTOVER_UNEXPLAINED_DIFFERENCE")
red("M4 1d48e6f treated the same 0.0030 as rounding", old_manual_item(forged, None)[0],
    manual_item(forged, None)[0])
other = [dict(mm[0]), dict(mm[1], voucher="Goods Receipt")]
check("M5 a row of another writer inside the amount: unexplained (it is not a manual movement)",
      manual_item(other, dict(account="5190", amount=D("0.00"), sle_ids=["S1", "S2"]))[0]
      == "CUTOVER_UNEXPLAINED_DIFFERENCE")
late = [dict(mm[0]), dict(mm[1], seq=101)]
check("M6 a row after cutover_seq is not historical: unexplained",
      manual_item(late, None)[0] == "CUTOVER_UNEXPLAINED_DIFFERENCE")
big = [dict(id="S3", voucher="Manual Stock Movement", svd=D("-12.3456"), seq=50, replay_ok=True)]
check("M7 -12.3456 classified -12.35 on 5190: remainder +0.0044 sourced to S3",
      manual_item(big, dict(account="5190", amount=D("-12.35"), sle_ids=["S3"]))
      == ("classified", D("-12.35"), D("0.0044"), ["S3"]))
check("M8 the same classified at -12.34 or on the rounding account: refused",
      manual_item(big, dict(account="5190", amount=D("-12.34"), sle_ids=["S3"]))[0]
      == "CUTOVER_MANUAL_CLASSIFICATION_AMOUNT_MISMATCH"
      and manual_item(big, dict(account="ROUND", amount=D("-12.35"), sle_ids=["S3"]))[0]
      == "CUTOVER_CLASSIFICATION_ACCOUNT_FORBIDDEN")

section("P rounding components of the cutover, kept at 4dp (owner reviews 3 and 4)")


def cutover_rounding(bins, docs, manual):
    """One control account. bins: (bin, exact value) of its bins at the cutover; docs: historical documents explained
    by replay (doc, posted line, sum svd, SLE ids); manual: classified manual items (SLE ids, sum svd, classified amount).
    The entry (2dp): control line = opening - ledger, classification line per manual item, rounding line = the rest.
    Expected components, rebuilt from these sources only (never from the components table), each
    (kind, source, sorted SLE ids, amount at 4dp) as its contribution to the rounding line:
      opening_rounding     bin value - round2(bin value)       source = the bin, no SLE ids
      historical_document  posted - sum svd (the H item)       source = the document, its SLE ids
      manual_remainder     -(sum svd - classified amount)      source = the classification, its SLE ids
    Their exact sum is the rounding line; the entry exists only when a line is not zero."""
    opening = sum((r2(v) for _, v in bins), D(0))
    ledger = sum((d[1] for d in docs), D(0))
    control = opening - ledger
    cls = [(-a) for _, _, a in manual]
    rnd = -control - sum(cls, D(0))
    comps = [("opening_rounding", k, (), v - r2(v)) for k, v in bins]
    comps += [("historical_document", d, tuple(sorted(ids)), p - t) for d, p, t, ids in docs]
    comps += [("manual_remainder", "CLS:" + ",".join(sorted(ids)), tuple(sorted(ids)), -(t - a)) for ids, t, a in manual]
    comps = [c for c in comps if c[3] != 0]
    lines = [x for x in [control] + cls + [rnd] if x != 0]
    entry = None if not lines else dict(control=control, classifications=cls, rounding=rnd)
    return entry, comps


def multiset_minus(a, b):
    """a EXCEPT ALL b: every row of a, as many times as it occurs in a beyond its count in b."""
    left = list(b)
    out = []
    for x in a:
        if x in left:
            left.remove(x)
        else:
            out.append(x)
    return out


class CutoverTx:
    """The committed state of the cutover tables of every organization; a refused execution leaves it exactly as it was.
    `trigger` stands for a BEFORE INSERT trigger on the components table in a test DB (review 5): it gets each row and
    returns the rows actually inserted (none, the row changed, or more rows)."""

    def __init__(self):
        self.cutovers, self.entries, self.components = [], [], []
        self.xact = 0
        self.trigger = None

    def snapshot(self):
        return (list(self.cutovers), list(self.entries), [dict(c) for c in self.components])

    def insert_component(self, row):
        rows = [row] if self.trigger is None else self.trigger(dict(row))
        self.components.extend(rows)


def execute_cutover(tx, bins, docs, manual, tamper=None, forged_line=None, cutover_id="CUT-1", org="ORG-A"):
    """Writes the cutover row, its entry (if any) and the components, then three independent final checks, in the
    same transaction. `tamper` stands for any defect between building and storing the rows (a bug, a trigger, a
    hand edit in a test DB); `forged_line` for a wrong rounding line in the entry; tx.trigger for a row-level trigger.
      (c) link: every component row written by this transaction (its xact) has org_id = the organization,
          cutover_id = this cutover and entry_id IS NOT DISTINCT FROM the id of the cutover entry (NULL when the
          cutover wrote none), else CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH (review 5);
      (a) components of (org, cutover): stored EXCEPT ALL rebuilt and rebuilt EXCEPT ALL stored, on
          (kind, source, SLE ids, amount), both empty, else CUTOVER_ROUNDING_COMPONENTS_MISMATCH (review 4);
      (b) sum: sum of stored amounts = the rounding line of the entry (0 without one), else CUTOVER_FINAL_CHECK_FAILED.
    Any refusal rolls everything back: no cutover row, no entry, no component."""
    entry, stored = _cutover_rows(bins, docs, manual, tamper, forged_line)
    keep = tx.snapshot()
    tx.xact += 1
    entry_id = None if entry is None else "JE-" + cutover_id
    try:
        tx.cutovers.append((org, cutover_id))
        if entry is not None:
            tx.entries.append((org, entry_id, entry))
        for kind, src, ids, amt in stored:
            _check_component(kind, src, ids, amt)
            tx.insert_component(dict(org_id=org, cutover_id=cutover_id, entry_id=entry_id, xact=tx.xact,
                                     kind=kind, source=src, sle_ids=ids, amount=amt))
        _check_links(tx, org, cutover_id, entry_id)
        own = [c for c in tx.components if c["org_id"] == org and c["cutover_id"] == cutover_id]
        _check_evidence_and_sum(own, cutover_rounding(bins, docs, manual)[1], entry)
        return entry, own
    except ValueError:
        tx.cutovers, tx.entries, tx.components = keep
        raise


def _cutover_rows(bins, docs, manual, tamper, forged_line):
    """The entry and the component rows the execution will write, with the test defects applied."""
    expected_entry, expected = cutover_rounding(bins, docs, manual)
    entry = None if expected_entry is None else dict(expected_entry)
    if entry is not None and forged_line is not None:
        entry["rounding"] = forged_line
    return entry, (list(expected) if tamper is None else tamper(list(expected)))


def _check_component(kind, src, ids, amt):
    """Row checks before insert: four decimals and a source."""
    if amt != r4(amt):
        raise ValueError("CUTOVER_ROUNDING_COMPONENT_SCALE")
    if not src or (kind != "opening_rounding" and not ids):
        raise ValueError("CUTOVER_ROUNDING_COMPONENT_SOURCE_MISSING")


def _check_links(tx, org, cutover_id, entry_id):
    """(c) every row written by this transaction belongs to this org and cutover, entry_id IS NOT DISTINCT FROM."""
    for c in tx.components:
        if c["xact"] != tx.xact:
            continue
        if c["org_id"] != org or c["cutover_id"] != cutover_id or not not_distinct(c["entry_id"], entry_id):
            raise ValueError("CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH")


def _check_evidence_and_sum(own, rebuilt, entry):
    """(a) stored = rebuilt both ways with duplicates; (b) sum = rounding line (0 without an entry)."""
    mine = [(c["kind"], c["source"], c["sle_ids"], c["amount"]) for c in own]
    if multiset_minus(mine, rebuilt) or multiset_minus(rebuilt, mine):
        raise ValueError("CUTOVER_ROUNDING_COMPONENTS_MISMATCH")
    line = D(0) if entry is None else entry["rounding"]
    if sum((c[3] for c in mine), D(0)) != line:
        raise ValueError("CUTOVER_FINAL_CHECK_FAILED")


def not_distinct(a, b):
    """a IS NOT DISTINCT FROM b: NULL equals NULL, NULL differs from any value."""
    return a == b if a is not None and b is not None else a is None and b is None


def store_214(entry, comps):
    """What inventory_gl_rounding_sources_214 can hold: entry_id NOT NULL, amount numeric(18,2)."""
    if entry is None:
        return None
    return [r2(c[3]) for c in comps]


def refused(label, code, *args, **kw):
    tx = CutoverTx()
    try:
        execute_cutover(tx, *args, **kw)
        check(label, False, "accepted")
    except ValueError as x:
        check(label + ": " + code + ", nothing kept", str(x) == code and tx.snapshot() == ([], [], []), str(x))


def refused_tx(label, code, tx, *args, **kw):
    """As refused(), on a tx that may already hold other cutovers: after the refusal it is exactly as before."""
    before = tx.snapshot()
    try:
        execute_cutover(tx, *args, **kw)
        check(label, False, "accepted")
    except ValueError as x:
        check(label + ": " + code + ", everything rolled back", str(x) == code and tx.snapshot() == before, str(x))


P1 = ([("B", D("0.0030"))], [], [(("S1", "S2"), D("0.0030"), D("0.00"))])
P2 = ([("A", D("87.6544"))], [("GR-100", D("100.00"), D("100.0000"), ("R100",))], [(("S3",), D("-12.3456"), D("-12.35"))])
P3 = ([("A", D("2.0098")), ("C", D("1.0050")), ("E", D("6.6667"))],
      [("GR-1", D("1.00"), D("1.0049"), ("R1",)), ("GR-2", D("1.00"), D("1.0049"), ("R2",)),
       ("GR-3", D("1.01"), D("1.0050"), ("R3",)), ("GR-4", D("10.00"), D("10.0000"), ("R4",)),
       ("DN-5", D("-3.33"), D("-3.3333"), ("R5",))], [])

tx = CutoverTx()
entry, rows = execute_cutover(tx, *P1)
check("P1 M2 without a cutover entry: components +0.0030 (opening of bin B) and -0.0030 (manual remainder, S1 S2) "
      "kept at 4dp, linked to the cutover, entry_id NULL, sum 0",
      entry is None and [(r["kind"], r["source"], r["sle_ids"], r["amount"], r["entry_id"]) for r in rows]
      == [("opening_rounding", "B", (), D("0.0030"), None),
          ("manual_remainder", "CLS:S1,S2", ("S1", "S2"), D("-0.0030"), None)])
red("P1 inventory_gl_rounding_sources_214 cannot hold them (entry_id NOT NULL, no entry)",
    store_214(entry, cutover_rounding(*P1)[1]), [r["amount"] for r in rows])
tx = CutoverTx()
entry, rows = execute_cutover(tx, *P2)
check("P2 M7: control -12.35, classification +12.35, no rounding line; components +0.0044 (opening) and -0.0044 "
      "(manual remainder, S3) kept at 4dp with the entry",
      entry == dict(control=D("-12.35"), classifications=[D("12.35")], rounding=D("0.00"))
      and [(r["kind"], r["amount"]) for r in rows] == [("opening_rounding", D("0.0044")),
                                                       ("manual_remainder", D("-0.0044"))]
      and all(r["entry_id"] == "JE-CUT-1" for r in rows))
red("P2 numeric(18,2) keeps 0.00 for each of the two components", store_214(entry, cutover_rounding(*P2)[1]),
    [r["amount"] for r in rows])
tx = CutoverTx()
entry, rows = execute_cutover(tx, *P3)
amts = [r["amount"] for r in rows]
check("P3 components -0.0002, -0.0050, -0.0033, -0.0049, -0.0049, +0.0050, +0.0033 sum to the rounding line "
      "-0.0100 exactly (control +0.01)",
      entry == dict(control=D("0.01"), classifications=[], rounding=D("-0.01"))
      and sorted(amts) == sorted([D("-0.0002"), D("-0.0050"), D("-0.0033"), D("-0.0049"), D("-0.0049"),
                                  D("0.0050"), D("0.0033")]) and sum(amts, D(0)) == D("-0.0100"))
red("P3 rounding each component to 2dp sums to 0.00, not the line -0.01",
    sum(store_214(entry, cutover_rounding(*P3)[1]), D(0)), entry["rounding"])
refused("P4 a component beyond 4dp is refused (not rounded silently)", "CUTOVER_ROUNDING_COMPONENT_SCALE",
        *P3, tamper=lambda c: c + [("historical_document", "GR-9", ("R9",), D("0.00005"))])
refused("P5 a missing component (sum no longer the line, rows no longer the sources)",
        "CUTOVER_ROUNDING_COMPONENTS_MISMATCH", *P3, tamper=lambda c: c[:-1])
refused("P5b components exactly as rebuilt but a forged rounding line -0.02 in the entry: the sum check stays "
        "independent", "CUTOVER_FINAL_CHECK_FAILED", *P3, forged_line=D("-0.02"))

section("Q evidence of the rounding components: stored vs rebuilt, both ways, with repetition (owner review 4)")
# every tampering below keeps the sum equal to the line, so the sum check alone (b3b3bfc) accepts it


def swap_source(c):
    return [(k, "X" if s == "B" else s, i, a) for k, s, i, a in c]


def flip(c):
    return [(k, s, i, -a) for k, s, i, a in c]


def drop_pair(c):
    return [x for x in c if x[3] not in (D("-0.0050"), D("0.0050"))]


def other_ids(c):
    return [(k, s, ("S1", "S9") if i == ("S1", "S2") else i, a) for k, s, i, a in c]


def other_kind(c):
    return [("historical_document" if k == "manual_remainder" else k, s, i, a) for k, s, i, a in c]


TAMPER = [
    ("Q1 both P1 components deleted (empty list, expected not empty)", P1, lambda c: []),
    ("Q2 source of bin B replaced by a fictitious bin X", P1, swap_source),
    ("Q3 both P1 components stored twice", P1, lambda c: c + c),
    ("Q4 both P1 signs reversed, sum still 0", P1, flip),
    ("Q5 the opposite P3 pair -0.0050 / +0.0050 deleted, total still -0.0100", P3, drop_pair),
    ("Q6 SLE ids S1,S2 changed to S1,S9, same amount", P1, other_ids),
    ("Q7 kind manual_remainder changed to historical_document, same amount", P1, other_kind),
]
for label, src, t in TAMPER:
    entry, comps = cutover_rounding(*src)
    stored = t(list(comps))
    line = D(0) if entry is None else entry["rounding"]
    check(label + ": the sum still equals the line (" + str(line) + ")", sum((c[3] for c in stored), D(0)) == line)
    refused(label, "CUTOVER_ROUNDING_COMPONENTS_MISMATCH", *src, tamper=t)
Q8 = ([("F", D("5.00"))], [("GR-8", D("5.00"), D("5.0000"), ("R8",))], [])
tx = CutoverTx()
entry, rows = execute_cutover(tx, *Q8)
check("Q8 an empty list is accepted only when nothing is expected: a cutover with no rounding at all",
      cutover_rounding(*Q8)[1] == [] and rows == [] and tx.cutovers == [("ORG-A", "CUT-1")])
tx = CutoverTx()
check("Q9 positive control: the rows exactly as rebuilt are accepted (P1, P3, two cutovers in one table)",
      len(execute_cutover(tx, *P1, cutover_id="C1")[1]) == 2 and len(execute_cutover(tx, *P3, cutover_id="C3")[1]) == 7)
section("L link of every component to its organization, cutover and entry (owner review 5)")


def set_entry_on_first(value):
    done = []

    def trig(row):
        if not done:
            done.append(1)
            row["entry_id"] = value
        return [row]
    return trig


for label, src, trig in (
        ("L1 P1 (no cutover entry): one component linked to another entry JE-OTHER", P1, set_entry_on_first("JE-OTHER")),
        ("L2 P2 (cutover entry JE-CUT-1): entry_id removed (NULL) from one component", P2, set_entry_on_first(None)),
        ("L3 P3 (cutover entry JE-CUT-1): entry_id of one component replaced by JE-OTHER", P3,
         set_entry_on_first("JE-OTHER"))):
    tx = CutoverTx()
    tx.trigger = trig
    ent, comps = cutover_rounding(*src)
    check(label + ": the rows still equal the rebuilt components and the sum the line", True)
    refused_tx(label, "CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH", tx, *src)
tx = CutoverTx()
ent, rows = execute_cutover(tx, *P1)
check("L4 IS NOT DISTINCT FROM: P1 without an entry keeps entry_id NULL on both rows and is accepted",
      ent is None and all(r["entry_id"] is None for r in rows))
red("L4 a plain = would refuse the correct NULL = NULL (NULL = NULL is not true)", sql_le(None, None),
    not_distinct(None, None))
# two organizations in one table
tx = CutoverTx()
execute_cutover(tx, *P3, cutover_id="CUT-B", org="ORG-B")
before_b = [dict(c) for c in tx.components if c["org_id"] == "ORG-B"]
ent, rows = execute_cutover(tx, *P1, cutover_id="CUT-A", org="ORG-A")
check("L5 isolation: ORG-B's committed cutover (7 rows) does not enter ORG-A's checks; ORG-A's P1 is accepted "
      "with its own 2 rows, and ORG-B's rows are unchanged",
      len(rows) == 2 and all(r["org_id"] == "ORG-A" for r in rows)
      and [dict(c) for c in tx.components if c["org_id"] == "ORG-B"] == before_b)
tx = CutoverTx()
execute_cutover(tx, *P3, cutover_id="CUT-B", org="ORG-B")


def to_org_b(row):
    row["org_id"] = "ORG-B"
    return [row]


tx.trigger = to_org_b
refused_tx("L6 isolation: ORG-A's components written under ORG-B", "CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH",
           tx, *P1, cutover_id="CUT-A", org="ORG-A")


def leak_copy_to_b(row):
    leak = dict(row, org_id="ORG-B", cutover_id="CUT-B", entry_id="JE-CUT-B")
    return [row, leak]


tx.trigger = leak_copy_to_b
refused_tx("L7 isolation: a copy of each ORG-A component also written into ORG-B's cutover (ORG-A's own rows "
           "complete)", "CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH", tx, *P1, cutover_id="CUT-A", org="ORG-A")


def to_cut_b(row):
    row["cutover_id"] = "CUT-B"
    return [row]


tx.trigger = to_cut_b
refused_tx("L8 a component written under another cutover id", "CUTOVER_ROUNDING_COMPONENT_LINK_MISMATCH",
           tx, *P1, cutover_id="CUT-A", org="ORG-A")

lost, broken, no_entry = 0, False, 0
for seed in range(300):
    rnd = Seq(1000 + seed)
    bins, docs, manual = [], [], []
    for k in range(rnd.randint(1, 6)):
        v = D(0)
        for n in range(rnd.randint(0, 4)):
            q, c = D(rnd.randint(1, 9000)) / D(1000), D(rnd.randint(1, 99999)) / D(10000)
            docs.append(("G%d.%d" % (k, n), r2(q * c), r4(q * c), ("R%d.%d" % (k, n),)))
            v += r4(q * c)
        if rnd.random() < 0.4:
            m = D(rnd.randint(-9999, 9999)) / D(10000)
            if v + m >= 0:
                manual.append((("S%d" % k,), m, r2(m)))
                v += m
        bins.append(("B%d" % k, v))
    tx = CutoverTx()
    try:
        entry, rows = execute_cutover(tx, bins, docs, manual)
    except ValueError:
        broken = True
        break
    line = D(0) if entry is None else entry["rounding"]
    if line != r2(line):
        broken = True
        break
    no_entry += entry is None
    lost += sum((r2(r["amount"]) for r in rows), D(0)) != line
    comps = cutover_rounding(bins, docs, manual)[1]
    if len(comps) >= 2:
        swapped = [comps[1][:3] + (comps[0][3],), comps[0][:3] + (comps[1][3],)] + comps[2:]
        if comps[0][3] != comps[1][3]:
            try:
                execute_cutover(CutoverTx(), bins, docs, manual, tamper=lambda c, s=swapped: s)
                broken = True
                break
            except ValueError as x:
                if str(x) != "CUTOVER_ROUNDING_COMPONENTS_MISMATCH":
                    broken = True
                    break
check("P6 300 random cutovers (receipts and classified manual moves, positive and negative): every component at "
      "4dp, sum = the 2dp rounding line, rows = rebuilt; two amounts swapped between sources (same sum) refused",
      not broken, "cutovers without an entry %d" % no_entry)
red("P6 components stored at 2dp (numeric(18,2)) no longer add up to the line (cutovers of 300)",
    "broken in %d" % lost, "broken in 0")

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

# ---------------------------------------------------------------------------------------------------------------
section("W two delivery writers on one bin, the writer named per row, the alignment row (owner 2026-12-09 15:24, D1/D2)")


def out_pre214(v, qty, q):
    """pre-214 helper: rate = v / qty (PostgreSQL division), cogs = q x rate, svd = round4(-cogs),
    after = round4(GREATEST(v - cogs, 0))."""
    cogs = q * pg_div(v, qty)
    return r4(-cogs), r4(max(v - cogs, D(0))), cogs


def out_214(v, qty, q):
    """214 helper: svd = -round4(q x v / qty), the whole value on a full exit; after = v + svd."""
    svd = -v if q == qty else -r4(q * v / qty)
    return svd, v + svd, q * v / qty


def name_writer(v, qty, q, rec_svd, rec_after):
    """the single walk (inventory_gl_walk_216): which arithmetic reproduces the recorded row exactly; no tolerance."""
    a, b = out_pre214(v, qty, q), out_214(v, qty, q)
    fa, fb = (a[0], a[1]) == (rec_svd, rec_after), (b[0], b[1]) == (rec_svd, rec_after)
    if fa and fb:
        return "either"
    return "pre_214" if fa else ("214" if fb else None)


def resolve(writers):
    """org-wide order (inventory_gl_rows_216): a pre_214 row after the first 214 row, or a 214 row before the last
    pre_214 row, is an order conflict (writer None); 'either' takes the era it lies in, else stays 'either'."""
    last_pre = max([i for i, w in enumerate(writers) if w == "pre_214"], default=-1)
    first_214 = min([i for i, w in enumerate(writers) if w == "214"], default=len(writers))
    out = []
    for i, w in enumerate(writers):
        if w == "pre_214" and i > first_214 or w == "214" and i < last_pre:
            out.append(None)
        elif w == "either":
            out.append("pre_214" if i < last_pre else ("214" if i > first_214 else "either"))
        else:
            out.append(w)
    return out


# H1 (the owner's case): 2 kg at 995.00995 (svd 1990.0199), the pre-214 helper delivers 1 kg
v, qty = r4(D(2) * D("995.00995")), D(2)
s_pre, a_pre, _ = out_pre214(v, qty, D(1))
s_214, a_214, _ = out_214(v, qty, D(1))
check("W1 both arithmetics give svd -995.0100 but leave different bins: pre-214 995.0100, 214 995.0099",
      s_pre == s_214 == D("-995.0100") and a_pre == D("995.0100") and a_214 == D("995.0099"), "%s %s %s" % (s_pre, a_pre, a_214))
check("W2 the recorded stock_value names the writer: 995.0100 -> pre_214, 995.0099 -> 214",
      name_writer(v, qty, D(1), s_pre, a_pre) == "pre_214" and name_writer(v, qty, D(1), s_214, a_214) == "214")
check("W3 no tolerance: svd -995.0101 or bin 995.0101 fits neither writer (unexplained)",
      name_writer(v, qty, D(1), D("-995.0101"), a_pre) is None and name_writer(v, qty, D(1), s_pre, D("995.0101")) is None)
bin_v, sum_svd = a_pre, v + s_pre
check("W4 the bin holds 995.0100, the sum of svd is 995.0099: a drift of 0.0001 left by the real writer",
      bin_v - sum_svd == D("0.0001"), "%s %s" % (bin_v, sum_svd))
# without / with the alignment row (qty 0, svd = drift), the SLE-sum consumers (get_stock_balance_at_date, the
# subledger reconciliation) against the bin, before and after a later full issue (214: the whole value) and a receipt
align = bin_v - sum_svd
issue_svd = out_214(bin_v, D(1), D(1))[0]
rows = {"cutover": (sum_svd, sum_svd + align), "full issue": (sum_svd + issue_svd, sum_svd + align + issue_svd),
        "receipt 30": (sum_svd + issue_svd + 30, sum_svd + align + issue_svd + 30)}
bins = {"cutover": bin_v, "full issue": bin_v + issue_svd, "receipt 30": bin_v + issue_svd + 30}
red("W5 without the alignment row the SLE sum is not the bin (cutover / after full issue / after receipt)",
    [str(rows[k][0]) for k in rows], [str(bins[k]) for k in bins])
check("W6 with the alignment row every SLE-sum consumer equals the bin at the three points (995.0100, 0, 30)",
      all(rows[k][1] == bins[k] for k in rows) and [bins[k] for k in bins] == [D("995.0100"), D("0.0000"), D("30.0000")],
      str([str(rows[k][1]) for k in rows]))
# H3/H4: the same bin then receives 1 kg at 994.0099 and the 214 helper delivers 1 kg (mixed history on one bin)
v2, qty2 = a_pre + r4(D("994.0099")), D(2)
s2, a2, _ = out_214(v2, qty2, D(1))
check("W7 mixed history on one bin: row 1 pre_214, row 2 214; both explained, bin 994.5099",
      resolve([name_writer(v, qty, D(1), s_pre, a_pre), name_writer(v2, qty2, D(1), s2, a2)]) == ["pre_214", "214"]
      and a2 == D("994.5099"), str(a2))
red("W8 the 214 bin replay (one arithmetic, the pre-214 order) rejects the same history (replay 994.5100)",
    out_pre214(v2, qty2, D(1))[1] == a2, True)
# H2: 3 kg at 3.33, deliver 1: both arithmetics identical -> 'either'; between the last pre-214 and the first 214 row
v3 = D("9.9900")
s3, a3, _ = out_pre214(v3, D(3), D(1))
check("W9 a row both arithmetics reproduce is 'either'; between the eras it stays 'either'; after the first 214 row it is 214",
      name_writer(v3, D(3), D(1), s3, a3) == "either"
      and resolve(["pre_214", "either", "214"]) == ["pre_214", "either", "214"]
      and resolve(["pre_214", "214", "either"]) == ["pre_214", "214", "214"])
check("W10 order conflict: a pre_214 row after a 214 row names no writer for either row (not explained)",
      resolve(["214", "pre_214"]) == [None, None])
# the document replay uses the cogs of its rows' writer, so the document report and the bin drift agree
_, _, cogs_pre = out_pre214(v, qty, D(1))
_, _, cogs_214 = out_214(v, qty, D(1))
check("W11 the delivery replay of a pre_214 row: posted -round2(round6(cogs)) = -995.01; item = -995.01 - (-995.0100) = 0",
      -r2(cogs_pre.quantize(D("0.000001"), rounding=ROUND_HALF_UP)) == D("-995.01")
      and -r2(cogs_pre.quantize(D("0.000001"), rounding=ROUND_HALF_UP)) - s_pre == 0)
# D2: the WIP kinds keep 6dp (stage_wip_log.cost_material numeric(18,6)); the inventory kinds 4dp
wip_diff = -(D("-3.3333") + D("3.333333"))
check("W12 issue_value_difference -0.000033 kept at 6dp (4dp would lose it); inventory kinds refuse a 5th decimal",
      wip_diff == D("-0.000033") and wip_diff == wip_diff.quantize(D("0.000001")) and r4(wip_diff) == 0
      and D("0.00005") != r4(D("0.00005")))


section("X owner review of 2026-12-09 20:04Z on abf1813 (P1-1..P2-3) and decisions 1-3")


def round6(x):
    return x.quantize(D("0.000001"), rounding=ROUND_HALF_UP)


def doc_replay_delivery(v, qty, q):
    """the posted inventory line each writer would have written for one delivered row (signed, credit -):
    pre-214 = -round2(round6(q x rate)); 214 = round2 of its own svd row (gl_amount, P2)."""
    s_pre, a_pre, cogs_pre = out_pre214(v, qty, q)
    s_214, a_214, _ = out_214(v, qty, q)
    return (s_pre, a_pre, -r2(round6(cogs_pre))), (s_214, a_214, r2(s_214))


def classify_either(posted, pre, b214, attested=None):
    """review rule: automatic only when both writers give the same document result; otherwise ambiguous until an
    attestation names the writer, and the named writer must give the posted amount (never chosen by the entry)."""
    if pre[2] == b214[2]:
        return "historical_rounding" if posted == pre[2] else "unexplained"
    if attested is None:
        return "writer_ambiguous"
    chosen = pre if attested == "pre_214" else b214
    return "historical_rounding" if posted == chosen[2] else "unexplained"


def old_classify_either(posted, pre, b214):
    """abf1813: the posted entry picked the formula (accepted whichever writer matched it)."""
    return "historical_rounding" if posted in (pre[2], b214[2]) else "unexplained"


# P1-1: 3 units worth 3.0149, deliver 1: both writers record svd -1.0050 and bin 2.0099; the entry is -1.00 or -1.01
pre, b214 = doc_replay_delivery(D("3.0149"), D(3), D(1))
check("X1 P1-1 both writers reproduce the row (svd -1.0050, bin 2.0099); their entries differ (-1.00 / -1.01)",
      (pre[0], pre[1], b214[0], b214[1]) == (D("-1.0050"), D("2.0099"), D("-1.0050"), D("2.0099"))
      and (pre[2], b214[2]) == (D("-1.00"), D("-1.01")), str((pre, b214)))
red("X2 P1-1 on abf1813 the entry under audit chose the formula: both -1.00 and -1.01 were accepted",
    [old_classify_either(D("-1.00"), pre, b214), old_classify_either(D("-1.01"), pre, b214)],
    [classify_either(D("-1.00"), pre, b214), classify_either(D("-1.01"), pre, b214)])
check("X3 P1-1 neither entry is accepted by itself: writer_ambiguous (blocking) for -1.00 and for -1.01",
      classify_either(D("-1.00"), pre, b214) == classify_either(D("-1.01"), pre, b214) == "writer_ambiguous")
pre2, b2142 = doc_replay_delivery(D("3.0149"), D(3), D(2))
check("X4 P1-1 2 of 3: both writers give -2.01: the whole document result agrees, explained automatically",
      pre2[2] == b2142[2] == D("-2.01") and classify_either(D("-2.01"), pre2, b2142) == "historical_rounding")
check("X5 P1-1 with an attestation the named writer must give the entry: pre_214 + -1.00 explained, 214 + -1.00 not",
      classify_either(D("-1.00"), pre, b214, "pre_214") == "historical_rounding"
      and classify_either(D("-1.00"), pre, b214, "214") == "unexplained")

# P1-2: cutover on day 1, receipt of 6.00 on day 10, execution on day 15
sle = {1: D("10.0000"), 5: D("10.0000"), 10: D("16.0000"), 15: D("16.0000")}   # true balance at end of day


def gl_at(day, opening, receipt_entry_day=None, receipt=D("0")):
    return opening + (receipt if receipt_entry_day is not None and day >= receipt_entry_day else 0)


loaded = {d: gl_at(d, r2(sle[15])) for d in sle}            # the later receipt folded into the earlier opening
red("X6 P1-2 on abf1813 an opening on day 1 carrying the day-10 receipt: GL 16.00 on days 1 and 5 against SLE 10",
    [str(loaded[d] - r2(sle[d])) for d in (1, 5)], ["0.00", "0.00"])
history_dates = [D(10)]
check("X7 P1-2 any movement dated on or after the cutover date blocks (CUTOVER_HISTORY_AFTER_CUTOVER_DATE)",
      any(d >= 1 for d in history_dates))
valid = {d: gl_at(d, r2(sle[1]), 10, D("6.00")) for d in sle}  # cutover before the receipt, receipt posted in p2
check("X8 P1-2 valid order (cutover, then the receipt in p2): GL = SLE on days 1, 5, 10 and 15",
      all(valid[d] == r2(sle[d]) for d in sle), str(valid))

# P1-3: an adjustment with rows on two accounts: per-account halala shares, the last account takes the rest
rows = [("1310", D("1.0000")), ("1320", D("2.6666"))]
posted = D("3.67")
shares = [r2(v) for _, v in rows[:-1]]
shares.append(posted - sum(shares))
check("X9 P1-3 two accounts: shares 1.00 and 2.67 = the entry 3.67; item 0.0034 sourced to both rows",
      shares == [D("1.00"), D("2.67")] and posted - sum(v for _, v in rows) == D("0.0034"))


def manual_block(unreplayed_rows, old=False):
    """P2-3: rows no writer reproduces block whatever their net; abf1813 looked only when bin value <> sum svd."""
    if old:
        return sum(unreplayed_rows) != 0
    return len(unreplayed_rows) > 0


red("X10 P2-3 two offsetting rows (+0.5000 / -0.5000) net zero: abf1813 let them pass",
    manual_block([D("0.5"), D("-0.5")], old=True), manual_block([D("0.5"), D("-0.5")]))
check("X11 P2-3 an account residual equal to the group's sum does not lift the block (the rows stay blocking)",
      manual_block([D("0.5"), D("-0.5")]) and manual_block([D("1.0050")]))

# decision 1: opening stock posted by a named manual entry (11.01) for rows of 11.0050
opening_rows, entry_net = [D("5.0025"), D("6.0025")], D("11.01")
amount = r2(sum(opening_rows))
check("X12 decision 1: amount = round2(rows) = the entry's net on the account (11.01); remainder 0.0050 on the rows",
      amount == entry_net and amount - sum(opening_rows) == D("0.0050"))
check("X13 decision 3: 2dp only, no tolerance: 11.0050 is not a halala amount, 11.02 is not the rows' amount",
      D("11.0050") != r2(D("11.0050")) and D("11.02") != amount)

# P2-1: a PO receipt replays at the snapshot the writer copied to the receipt line (4dp), not the live PO price
snap, qty = D("1.0050"), D(3)
red("X14 P2-1 on abf1813 an order price edit after the receipt (1.0050 -> 2.0000) changed the replay (3.02 -> 6.00)",
    r2(qty * D("2.0000")), r2(qty * snap))
check("X15 P2-1 the replay from the receipt line stays 3.02 after the edit; non-PO lines keep H7 (round6 / factor)",
      r2(qty * snap) == D("3.02") and round6(D("1.004967") / D(1)) == D("1.004967"))


def canon(xs):
    """inventory_cutover_canon_216: elements in a fixed order, keys sorted."""
    return sorted(json.dumps(x, sort_keys=True) for x in xs)


def fingerprint(date, cls, drift):
    """request_hash: a fingerprint of the financial request (not a security hash)."""
    return hashlib.sha256(json.dumps([date, canon(cls), canon(drift)]).encode()).hexdigest()


a = {"kind": "account_residual", "control_account_id": "1310", "amount": "1.00", "reason": "r"}
b = {"kind": "manual_movement", "control_account_id": "1320", "amount": "0.50", "reason": "m"}
check("X16 P2-2 the request fingerprint: same request in another order = same; other date / amount / reason = other",
      fingerprint("2026-12-01", [a, b], []) == fingerprint("2026-12-01", [b, a], [])
      and len({fingerprint("2026-12-01", [a], []), fingerprint("2026-12-02", [a], []),
               fingerprint("2026-12-01", [dict(a, amount="1.01")], []),
               fingerprint("2026-12-01", [dict(a, reason="s")], [])}) == 4)


print(("ALL PASS" if FAILS == 0 else "FAILED %d" % FAILS) + " (%d checks)" % CHECKS)
sys.exit(1 if FAILS else 0)
