#!/usr/bin/env python3
"""Reference model for the general annual fiscal close design (docs/db/ANNUAL_FISCAL_CLOSE_DESIGN.md).

Design only: no SQL, no database. It models the contract of the design over two (and a third
partial) consecutive fiscal years, and prints every number the acceptance tests in §13 expect.

Amounts are integer halalas (1 SAR = 100). Accounts:
  1100 cash, 1200 AR, 1310 raw material, 1320 finished goods, 1330 WIP,
  2100 AP, 2150 GRNI (received not invoiced), 2200 accrued expenses,
  3100 capital, 3200 retained earnings,
  4100 sales, 5100 COGS, 5200 opex, 5250 applied conversion (contra expense),
  5300 manufacturing variance, 5400 inventory count loss, 5450 purchase price variance,
  5900 rounding difference (P&L, closed by the M214 contract).

Run: python3 docs/db/annual-close/reference_annual_close.py
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json

D = dt.date
CHECKS = [0]


def check(cond: bool, label: str) -> None:
    CHECKS[0] += 1
    if not cond:
        raise SystemExit(f"FAIL: {label}")
    print(f"  ok  {label}")


def sar(c: int) -> str:
    s = "-" if c < 0 else ""
    c = abs(c)
    return f"{s}{c // 100:,}.{c % 100:02d}"


CATEGORY = {
    "1100": "ASSET", "1200": "ASSET", "1310": "ASSET", "1320": "ASSET", "1330": "ASSET",
    "2100": "LIABILITY", "2150": "LIABILITY", "2200": "LIABILITY",
    "3100": "EQUITY", "3200": "EQUITY",
    "4100": "REVENUE",
    "5100": "EXPENSE", "5200": "EXPENSE", "5250": "EXPENSE", "5300": "EXPENSE",
    "5400": "EXPENSE", "5450": "EXPENSE", "5900": "EXPENSE",
}
PNL = {a for a, c in CATEGORY.items() if c in ("REVENUE", "EXPENSE")}
RE, ROUND = "3200", "5900"


class Refused(Exception):
    pass


class Org:
    """Ledger + periods + year-close registry, per the design's contract."""

    def __init__(self, fy_start_month: int = 1):
        self.fy_start_month = fy_start_month
        self.entries: list[dict] = []
        self.periods: dict[tuple[int, int], str] = {}  # (fy, month) -> open|closed|permanently_closed
        self.year_events: list[dict] = []  # append-only: kind in prelim_close, adjust, reopen, final_close
        self.round_events: list[dict] = []  # M214 §4.4 register (contract only)
        self.opening_registered = False
        self.snapshots: dict[int, str] = {}
        self._tx = 0

    # --- calendar -------------------------------------------------------------------------
    def fy_of(self, d: dt.date) -> int:
        return d.year if d.month >= self.fy_start_month else d.year - 1

    def fy_bounds(self, fy: int) -> tuple[dt.date, dt.date]:
        start = D(fy, self.fy_start_month, 1)
        end = D(fy + 1, self.fy_start_month, 1) - dt.timedelta(days=1) if self.fy_start_month > 1 else D(fy, 12, 31)
        return start, end

    def generate_periods(self, fy: int) -> None:
        for m in range(1, 13):
            self.periods.setdefault((fy, m), "open")

    def period_status(self, d: dt.date) -> str | None:
        return self.periods.get((self.fy_of(d), d.month))

    def year_state(self, fy: int) -> str:
        evs = [e for e in self.year_events if e["fy"] == fy and e["kind"] != "adjust"]
        return evs[-1]["kind"] if evs else "open"

    # --- the period guard (79) with the design's single, registry-bound exception -----------
    def _guard(self, d: dt.date, tx: int, entry_id: int) -> None:
        st = self.period_status(d)
        if st is None:
            raise Refused("ACCOUNTING_PERIOD_UNDEFINED")  # design §4.2: fail-closed for the close engine
        if st == "open":
            return
        fy = self.fy_of(d)
        ok = any(e["entry_id"] == entry_id and e["tx"] == tx and e["fy"] == fy and d == self.fy_bounds(fy)[1]
                 for e in self.year_events + self.round_events)
        if st == "closed" and ok:
            return
        raise Refused("PERIOD_CLOSED")

    def post(self, d: dt.date, lines: dict[str, int], ref: str = "doc", tx: int | None = None,
             entry_id: int | None = None) -> int:
        if sum(lines.values()) != 0:
            raise Refused("UNBALANCED")
        if ref == "OPENING_GO_LIVE":
            if self.opening_registered:
                raise Refused("OPENING_ALREADY_POSTED")
        if ref.startswith(("YEAR_CLOSE", "ROUNDING_YEAR")) and tx is None:
            raise Refused("YEAR_CLOSE_ENTRY_FORGED")
        eid = entry_id if entry_id is not None else len(self.entries) + 1
        self._guard(d, tx if tx is not None else -1, eid)
        fy = self.fy_of(d)
        if ROUND in lines and self.round_state(fy) == "close" and not ref.startswith("ROUNDING_YEAR"):
            raise Refused("ROUNDING_YEAR_CLOSED")
        self.entries.append({"id": eid, "date": d, "lines": {a: v for a, v in lines.items() if v}, "ref": ref})
        if ref == "OPENING_GO_LIVE":
            self.opening_registered = True
        return eid

    # --- balances ---------------------------------------------------------------------------
    def balance(self, acct: str, upto: dt.date, since: dt.date | None = None) -> int:
        return sum(e["lines"].get(acct, 0) for e in self.entries
                   if e["date"] <= upto and (since is None or e["date"] >= since))

    def tb_182(self, as_of: dt.date) -> dict[str, tuple[int, int]]:
        """Current M182/183 semantics: opening = every line before FY start, for every account."""
        fs, _ = self.fy_bounds(self.fy_of(as_of))
        return {a: (self.balance(a, fs - dt.timedelta(days=1)), self.balance(a, as_of, fs)) for a in CATEGORY}

    def tb_designed(self, as_of: dt.date) -> tuple[dict[str, tuple[int, int]], int]:
        """Design §5.3: P&L opening is never shown; an unclosed prior result goes to one virtual line."""
        tb = self.tb_182(as_of)
        unclosed = sum(o for a, (o, _) in tb.items() if a in PNL)
        out = {a: ((0 if a in PNL else o), p) for a, (o, p) in tb.items()}
        return out, unclosed

    def pnl_net(self, fy: int, exclude_close: bool = True) -> int:
        fs, fe = self.fy_bounds(fy)
        return sum(v for e in self.entries if fs <= e["date"] <= fe
                   and not (exclude_close and e["ref"].startswith(("YEAR_CLOSE", "ROUNDING_YEAR")))
                   for a, v in e["lines"].items() if a in PNL)

    # --- M214 §4.4 contract (rounding account) -----------------------------------------------
    def round_state(self, fy: int) -> str:
        evs = [e for e in self.round_events if e["fy"] == fy]
        return evs[-1]["kind"] if evs else "open"

    def close_rounding_year(self, fy: int, tx: int) -> int:
        fs, fe = self.fy_bounds(fy)
        if self.round_state(fy) == "close":
            raise Refused("ROUNDING_YEAR_ALREADY_CLOSED")
        if self.balance(ROUND, fs - dt.timedelta(days=1)) != 0:
            raise Refused("ROUNDING_PRIOR_YEAR_BALANCE_NONZERO")
        amt = self.balance(ROUND, fe, fs)
        cycle = 1 + sum(1 for e in self.round_events if e["fy"] == fy and e["kind"] == "close")
        eid = len(self.entries) + 1 if amt else None
        self.round_events.append({"fy": fy, "kind": "close", "cycle": cycle, "amount": amt, "entry_id": eid, "tx": tx})
        if amt:
            self.post(fe, {ROUND: -amt, RE: amt}, "ROUNDING_YEAR_CLOSE", tx, eid)
        return amt

    def reopen_rounding_year(self, fy: int, tx: int) -> None:
        _, fe = self.fy_bounds(fy)
        last = [e for e in self.round_events if e["fy"] == fy][-1]
        eid = len(self.entries) + 1 if last["amount"] else None
        self.round_events.append({"fy": fy, "kind": "reopen", "cycle": last["cycle"], "amount": -last["amount"],
                                  "entry_id": eid, "tx": tx})
        if last["amount"]:
            self.post(fe, {ROUND: last["amount"], RE: -last["amount"]}, "ROUNDING_YEAR_REOPEN", tx, eid)

    # --- the general annual close (design §3, §4) ---------------------------------------------
    def readiness(self, fy: int, subledgers: "Subledgers") -> list[str]:
        _, fe = self.fy_bounds(fy)
        blockers = []
        if any(self.periods.get((fy, m)) is None for m in range(1, 13)):
            blockers.append("PERIODS_MISSING")
        if any(self.periods.get((fy, m)) == "open" for m in range(1, 13)):
            blockers.append("PERIODS_OPEN")
        if fy - 1 in {self.fy_of(e["date"]) for e in self.entries} and self.year_state(fy - 1) not in ("prelim_close", "final_close"):
            blockers.append("PRIOR_YEAR_NOT_CLOSED")
        for name, sub, gl in subledgers.recon(self, fe):
            if sub != gl:
                blockers.append(f"RECON_{name}_DIFF_{sar(gl - sub)}")
        if subledgers.wip_unapproved:
            blockers.append("STAGE_COSTING_NOT_APPROVED")
        if subledgers.unclassified_variances:
            blockers.append("VARIANCES_UNCLASSIFIED")
        return blockers

    def preliminary_close(self, fy: int, subledgers: "Subledgers", actor: str, approver: str) -> dict:
        if actor == approver:
            raise Refused("YEAR_CLOSE_SAME_ACTOR")
        if self.year_state(fy) in ("prelim_close", "final_close"):
            raise Refused("YEAR_ALREADY_CLOSED")
        b = self.readiness(fy, subledgers)
        if b:
            raise Refused("YEAR_CLOSE_NOT_READY:" + ",".join(b))
        self._tx += 1
        tx = self._tx
        if self.round_state(fy) != "close":
            self.close_rounding_year(fy, tx)  # §8.3: called inside the same transaction
        return self._post_closing(fy, tx, "prelim_close", actor)

    def _post_closing(self, fy: int, tx: int, kind: str, actor: str) -> dict:
        _, fe = self.fy_bounds(fy)
        lines = {a: -self.balance(a, fe, self.fy_bounds(fy)[0]) for a in PNL if a != ROUND}
        lines = {a: v for a, v in lines.items() if v}
        result = -sum(lines.values())  # credit to RE when positive income
        lines[RE] = lines.get(RE, 0) + result
        eid = len(self.entries) + 1 if any(lines.values()) else None
        ev = {"fy": fy, "kind": kind, "entry_id": eid, "tx": tx, "amount": -result, "actor": actor}  # credit to RE > 0
        self.year_events.append(ev)
        if eid:
            self.post(fe, lines, "YEAR_CLOSE", tx, eid)
        return ev

    def post_adjustment(self, fy: int, lines: dict[str, int], actor: str) -> dict:
        """Design §3.3: adjustment window between preliminary and final close."""
        if self.year_state(fy) != "prelim_close":
            raise Refused("YEAR_NOT_IN_ADJUSTMENT_WINDOW")
        if ROUND in lines:
            raise Refused("ADJUSTMENT_ON_ROUNDING_ACCOUNT")
        self._tx += 1
        tx = self._tx
        _, fe = self.fy_bounds(fy)
        eid = len(self.entries) + 1
        self.year_events.append({"fy": fy, "kind": "adjust", "entry_id": eid, "tx": tx, "actor": actor})
        self.post(fe, lines, "YEAR_CLOSE_ADJUSTMENT", tx, eid)
        # closing delta in the same transaction, so P&L stays at zero at year end
        delta = {a: -v for a, v in lines.items() if a in PNL}
        if delta:
            delta[RE] = -sum(delta.values())
            did = len(self.entries) + 1
            self.year_events.append({"fy": fy, "kind": "adjust", "entry_id": did, "tx": tx, "actor": actor})
            self.post(fe, delta, "YEAR_CLOSE_DELTA", tx, did)
        return {"entry_id": eid}

    def final_close(self, fy: int, actor: str, approver: str) -> str:
        if actor == approver:
            raise Refused("YEAR_CLOSE_SAME_ACTOR")
        if self.year_state(fy) != "prelim_close":
            raise Refused("YEAR_NOT_PRELIM_CLOSED")
        _, fe = self.fy_bounds(fy)
        if any(self.balance(a, fe, self.fy_bounds(fy)[0]) for a in PNL):
            raise Refused("YEAR_PNL_NOT_ZERO")
        self._tx += 1
        self.year_events.append({"fy": fy, "kind": "final_close", "entry_id": None, "tx": self._tx, "actor": actor})
        for m in range(1, 13):
            self.periods[(fy, m)] = "permanently_closed"
        snap = self.snapshot(fy)
        self.snapshots[fy] = snap
        return snap

    def reopen(self, fy: int, actor: str) -> None:
        if self.year_state(fy) != "prelim_close":
            raise Refused("YEAR_REOPEN_ONLY_PRELIM" if self.year_state(fy) == "final_close" else "YEAR_NOT_CLOSED")
        if self.year_state(fy + 1) in ("prelim_close", "final_close"):
            raise Refused("YEAR_NEXT_YEAR_CLOSED")
        self._tx += 1
        tx = self._tx
        _, fe = self.fy_bounds(fy)
        closings = [e for e in self.entries if self.fy_of(e["date"]) == fy and e["ref"] in ("YEAR_CLOSE", "YEAR_CLOSE_DELTA")]
        net = {}
        for e in closings:
            for a, v in e["lines"].items():
                net[a] = net.get(a, 0) - v
        net = {a: v for a, v in net.items() if v}
        eid = len(self.entries) + 1 if net else None
        self.year_events.append({"fy": fy, "kind": "reopen", "entry_id": eid, "tx": tx, "actor": actor})
        if net:
            self.post(fe, net, "YEAR_CLOSE_REOPEN", tx, eid)
        if self.round_state(fy) == "close":
            self.reopen_rounding_year(fy, tx)

    def snapshot(self, fy: int) -> str:
        _, fe = self.fy_bounds(fy)
        rows = {a: self.tb_182(fe)[a] for a in CATEGORY}
        return hashlib.sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest()[:16]


class Subledgers:
    """Simplified subledgers: AR/AP/GRNI by document, inventory by bin, WIP by (order, stage, element)."""

    def __init__(self):
        self.ar: dict[str, int] = {}
        self.ap: dict[str, int] = {}
        self.grni: dict[str, int] = {}
        self.bins: dict[str, int] = {}
        self.wip: dict[tuple[str, str, str], dict] = {}  # (mo, stage, element) -> {units, eu, cost}
        self.wip_unapproved = False
        self.unclassified_variances = False

    def recon(self, org: Org, as_of: dt.date):
        yield "AR", sum(self.ar.values()), org.balance("1200", as_of)
        yield "AP", -sum(self.ap.values()), org.balance("2100", as_of)
        yield "GRNI", -sum(self.grni.values()), org.balance("2150", as_of)
        yield "RM", self.bins.get("RM", 0), org.balance("1310", as_of)
        yield "FG", self.bins.get("FG", 0), org.balance("1320", as_of)
        yield "WIP", sum(v["cost"] for v in self.wip.values()), org.balance("1330", as_of)


def main() -> None:
    org, sub = Org(), Subledgers()
    print("== Year 1 (2027) ==")
    org.generate_periods(2027)
    org.post(D(2027, 1, 1), {"1100": 10_000_000, "3100": -10_000_000}, "OPENING_GO_LIVE")
    try:
        org.post(D(2027, 1, 2), {"1100": 1, "3100": -1}, "OPENING_GO_LIVE")
        check(False, "second go-live opening refused")
    except Refused as e:
        check(str(e) == "OPENING_ALREADY_POSTED", "O1 a second go-live opening entry is refused (OPENING_ALREADY_POSTED)")

    org.post(D(2027, 2, 1), {"1310": 3_000_000, "2100": -3_000_000})
    sub.bins["RM"] = 3_000_000
    sub.ap["SI-1"] = 3_000_000
    org.post(D(2027, 12, 20), {"1310": 200_000, "2150": -200_000})
    sub.bins["RM"] += 200_000
    sub.grni["GRN-9"] = 200_000
    org.post(D(2027, 3, 1), {"1330": 2_400_000, "1310": -2_400_000})
    sub.bins["RM"] -= 2_400_000
    org.post(D(2027, 3, 31), {"1330": 900_000, "5250": -900_000})
    org.post(D(2027, 4, 30), {"1320": 2_700_000, "1330": -2_700_000})
    sub.bins["FG"] = 2_700_000
    sub.wip[("MO-1", "S2", "material")] = {"units": 400, "eu": 400, "cost": 400_000}
    sub.wip[("MO-1", "S2", "conversion")] = {"units": 400, "eu": 200, "cost": 200_000}
    org.post(D(2027, 6, 1), {"1200": 5_000_000, "4100": -5_000_000})
    sub.ar["INV-1"] = 5_000_000
    org.post(D(2027, 6, 1), {"5100": 2_250_000, "1320": -2_250_000})
    sub.bins["FG"] -= 2_250_000
    org.post(D(2027, 7, 1), {"5200": 1_200_000, "1100": -1_200_000})
    org.post(D(2027, 8, 1), {"1100": 3_500_000, "1200": -3_500_000})
    sub.ar["INV-1"] -= 3_500_000
    org.post(D(2027, 9, 1), {"2100": 2_000_000, "1100": -2_000_000})
    sub.ap["SI-1"] -= 2_000_000
    org.post(D(2027, 10, 1), {"5300": 30_000, "2100": -30_000})
    sub.ap["SI-2"] = 30_000
    org.post(D(2027, 12, 31), {"5400": 15_000, "1310": -15_000})
    sub.bins["RM"] -= 15_000
    org.post(D(2027, 11, 5), {ROUND: 3, "1310": -3})
    sub.bins["RM"] -= 3

    pnl27 = org.pnl_net(2027)
    check(pnl27 == -2_404_997, f"P&L 2027 before close = credit {sar(-pnl27)} (net income)")

    # readiness: periods open
    try:
        org.preliminary_close(2027, sub, "acc1", "ctl1")
        check(False, "close with open periods refused")
    except Refused as e:
        check("PERIODS_OPEN" in str(e), "R1 preliminary close refused while periods are open (readiness blocker PERIODS_OPEN)")
    for m in range(1, 13):
        org.periods[(2027, m)] = "closed"
    sub.wip_unapproved = True
    try:
        org.preliminary_close(2027, sub, "acc1", "ctl1")
        check(False, "close with unapproved costing refused")
    except Refused as e:
        check("STAGE_COSTING_NOT_APPROVED" in str(e), "R2 refused while December stage costing is not approved")
    sub.wip_unapproved = False
    try:
        org.preliminary_close(2027, sub, "acc1", "acc1")
        check(False, "same actor refused")
    except Refused as e:
        check(str(e) == "YEAR_CLOSE_SAME_ACTOR", "S1 preparer and approver must differ (YEAR_CLOSE_SAME_ACTOR)")
    # a manual entry in a closed period is still refused (no general bypass)
    try:
        org.post(D(2027, 12, 31), {"5200": 100, "1100": -100})
        check(False, "manual entry in closed period refused")
    except Refused as e:
        check(str(e) == "PERIOD_CLOSED", "G1 an ordinary entry dated in a closed period is refused (PERIOD_CLOSED)")
    try:
        org.post(D(2027, 12, 31), {"4100": 100, "3200": -100}, "YEAR_CLOSE")
        check(False, "forged closing refused")
    except Refused as e:
        check(str(e) == "YEAR_CLOSE_ENTRY_FORGED", "G2 a closing-tagged entry outside the close RPC is refused (YEAR_CLOSE_ENTRY_FORGED)")

    ev = org.preliminary_close(2027, sub, "acc1", "ctl1")
    check(org.round_state(2027) == "close" and org.round_events[-1]["amount"] == 3,
          "M1 rounding account closed first through the M214 contract (0.03 debit) in the same transaction")
    check(ev["amount"] == 2_405_000, f"C1 closing entry credits retained earnings {sar(ev['amount'])} (rounding excluded)")
    check(all(org.balance(a, D(2027, 12, 31), D(2027, 1, 1)) == 0 for a in PNL),
          "C2 every revenue/expense account is zero at 2027-12-31 after the close")
    check(org.balance(RE, D(2027, 12, 31)) == -2_404_997, "C3 retained earnings = net income 24,049.97 (credit)")
    try:
        org.preliminary_close(2027, sub, "acc1", "ctl1")
        check(False, "double close refused")
    except Refused as e:
        check(str(e) == "YEAR_ALREADY_CLOSED", "C4 a second preliminary close is refused (YEAR_ALREADY_CLOSED)")

    # adjustment window
    org.post_adjustment(2027, {"5200": 50_000, "2200": -50_000}, "acc1")
    check(org.balance("5200", D(2027, 12, 31), D(2027, 1, 1)) == 0, "A1 adjustment + closing delta keep opex 2027 at zero")
    check(org.balance(RE, D(2027, 12, 31)) == -2_354_997, "A2 retained earnings after the 500.00 accrual = 23,549.97")
    try:
        org.post_adjustment(2027, {ROUND: 1, "1310": -1}, "acc1")
        check(False, "adjust rounding refused")
    except Refused as e:
        check(str(e) == "ADJUSTMENT_ON_ROUNDING_ACCOUNT", "A3 adjustments may not touch the rounding account")

    # reports during 2028 before and after
    org.generate_periods(2028)
    tb, unclosed = org.tb_designed(D(2028, 1, 15))
    check(unclosed == 0 and all(tb[a][0] == 0 for a in PNL), "T1 2028 TB: no P&L opening, no unclosed prior result (2027 closed)")
    check(sum(o for o, _ in tb.values()) == 0, "T2 2028 opening TB balances (Σ opening = 0)")

    snap = org.final_close(2027, "ctl1", "cfo1")
    check(all(org.periods[(2027, m)] == "permanently_closed" for m in range(1, 13)), "F1 final close makes every 2027 period permanently_closed")
    try:
        org.reopen(2027, "cfo1")
        check(False, "reopen after final refused")
    except Refused as e:
        check(str(e) == "YEAR_REOPEN_ONLY_PRELIM", "F2 a finally closed year cannot be reopened (YEAR_REOPEN_ONLY_PRELIM)")
    try:
        org.post_adjustment(2027, {"5200": 1, "2200": -1}, "acc1")
        check(False, "adjust after final refused")
    except Refused as e:
        check(str(e) == "YEAR_NOT_IN_ADJUSTMENT_WINDOW", "F3 no adjustment after the final close")

    bs27 = {a: org.balance(a, D(2027, 12, 31)) for a in CATEGORY if a not in PNL}
    print("   balance sheet 2027-12-31:", {a: sar(v) for a, v in bs27.items() if v})
    check(sum(bs27.values()) == 0, "B1 balance sheet at 2027-12-31 balances with retained earnings")
    ok = all(s == g for _, s, g in sub.recon(org, D(2027, 12, 31)))
    check(ok, "S2 AR, AP, GRNI, RM, FG and WIP subledgers equal GL at 2027-12-31")

    print("== Year 2 (2028) ==")
    # opening derived, never posted
    check(not any(e["ref"].startswith("OPENING") and e["date"].year == 2028 for e in org.entries),
          "O2 no opening entry is posted for 2028; the opening is derived from history")
    tb28 = org.tb_182(D(2028, 1, 1))
    check(all(tb28[a][0] == bs27[a] for a in bs27), "O3 2028 opening of every balance-sheet account = 2027 closing")
    check(all(tb28[a][0] == 0 for a in PNL), "O4 2028 opening of every P&L account = 0")

    # WIP carry: beginning WIP of January 2028 = ending WIP of December 2027, per element, units and EU
    beg = {k: dict(v) for k, v in sub.wip.items()}
    check(sum(v["cost"] for v in beg.values()) == org.balance("1330", D(2027, 12, 31)) == 600_000,
          "W1 beginning WIP Jan-2028 = 6,000.00 = WIP GL at 2027-12-31, carried per element (no GL entry)")
    check(beg[("MO-1", "S2", "material")]["eu"] == 400 and beg[("MO-1", "S2", "conversion")]["eu"] == 200,
          "W2 equivalent units carried: material 400 EU (100%), conversion 200 EU (50%) of 400 units")
    # January: add 600 units, complete 900, end 100 units (material 100%, conversion 40%) — weighted average
    mat_cost_in, conv_cost_in = 600_000, 520_000
    eu_mat = 900 + 100          # completed + ending * 100%
    eu_conv = 900 + 40          # completed + ending * 40%
    mat_total = beg[("MO-1", "S2", "material")]["cost"] + mat_cost_in
    conv_total = beg[("MO-1", "S2", "conversion")]["cost"] + conv_cost_in
    mat_rate_num, conv_rate_num = mat_total, conv_total
    mat_to = mat_rate_num * 900 // eu_mat
    conv_to = conv_rate_num * 900 // eu_conv
    mat_end, conv_end = mat_total - mat_to, conv_total - conv_to
    org.post(D(2028, 1, 10), {"1330": mat_cost_in, "1310": -mat_cost_in})
    org.post(D(2028, 1, 31), {"1330": conv_cost_in, "5250": -conv_cost_in})
    org.post(D(2028, 1, 31), {"1320": mat_to + conv_to, "1330": -(mat_to + conv_to)})
    sub.bins["RM"] -= mat_cost_in
    sub.bins["FG"] += mat_to + conv_to
    sub.wip[("MO-1", "S2", "material")] = {"units": 100, "eu": 100, "cost": mat_end}
    sub.wip[("MO-1", "S2", "conversion")] = {"units": 100, "eu": 40, "cost": conv_end}
    check((mat_to, conv_to, mat_end, conv_end) == (900_000, 689_361, 100_000, 30_639),
          f"W3 Jan-2028 weighted average uses the carried cost: TO {sar(mat_to)}+{sar(conv_to)}, EWIP {sar(mat_end)}+{sar(conv_end)}")
    check(org.balance("1330", D(2028, 1, 31)) == mat_end + conv_end, "W4 WIP GL = Σ ending WIP after January 2028")

    # GRNI settled in 2028 at a different price
    org.post(D(2028, 1, 12), {"2150": 200_000, "5450": 5_000, "2100": -205_000})
    sub.grni["GRN-9"] = 0
    sub.ap["SI-3"] = 205_000
    check(org.balance("2150", D(2028, 1, 31)) == 0, "P1 GRNI of the 2027 receipt cleared in 2028, price difference 50.00 in 2028 P&L")

    # an entry dated 2027 is refused now (permanently closed)
    try:
        org.post(D(2027, 12, 31), {"5200": 100, "2200": -100})
        check(False, "post into permanently closed year refused")
    except Refused as e:
        check(str(e) == "PERIOD_CLOSED", "H1 any entry dated in 2027 is refused after the final close")

    org.post(D(2028, 5, 1), {"1200": 6_000_000, "4100": -6_000_000})
    sub.ar["INV-2"] = 6_000_000
    org.post(D(2028, 5, 1), {"5100": 2_900_000, "1320": -2_900_000})
    sub.bins["FG"] -= 2_900_000
    org.post(D(2028, 6, 1), {"5200": 1_500_000, "1100": -1_500_000})
    org.post(D(2028, 7, 1), {"2200": 50_000, "1100": -50_000})
    org.post(D(2028, 8, 3), {"1310": -2, ROUND: 2})
    sub.bins["RM"] -= 2

    # rounding: prior years are not recomputed
    check(org.balance(ROUND, D(2027, 12, 31)) == 0, "M2 rounding account balance at 2027-12-31 is zero (closed)")

    # T3: the designed TB before the 2028 close but after 2029 starts shows the unclosed result on one line
    org.generate_periods(2029)
    _, unclosed29 = org.tb_designed(D(2029, 1, 10))
    check(unclosed29 == org.pnl_net(2028), f"T3 2029 TB before closing 2028: unclosed prior result on one line = {sar(-unclosed29)} credit")
    tb182_29 = org.tb_182(D(2029, 1, 10))
    check(any(tb182_29[a][0] for a in PNL), "T4 today's M182 semantics would show 2028 P&L as 2029 opening (finding F-3)")

    for m in range(1, 13):
        org.periods[(2028, m)] = "closed"
    ev28 = org.preliminary_close(2028, sub, "acc2", "ctl1")
    check(org.round_events[-1]["fy"] == 2028 and org.round_events[-1]["amount"] == 2,
          "M3 2028 rounding close = 0.02 from 2028 lines only (not 0.05)")
    check(ev28["amount"] == 2_115_000, f"C5 2028 closing credits retained earnings {sar(ev28['amount'])}")
    check(org.balance(RE, D(2028, 12, 31)) == -2_354_997 - 2_114_998, "C6 retained earnings at 2028-12-31 = 44,699.95 (two years)")

    # reopen the preliminary close of 2028, fix, close again; 2027 history unchanged
    org.reopen(2028, "cfo1")
    check(org.year_state(2028) == "reopen" and org.round_state(2028) == "reopen", "C7 reopen of 2028 reverses closing and rounding close")
    check(org.balance("4100", D(2028, 12, 31), D(2028, 1, 1)) == -6_000_000, "C8 after reopen 2028 revenue is visible again")
    org.periods[(2028, 12)] = "open"
    org.post(D(2028, 12, 30), {"5200": 10_000, "1100": -10_000})
    org.periods[(2028, 12)] = "closed"
    ev28b = org.preliminary_close(2028, sub, "acc2", "ctl1")
    check(ev28b["amount"] == 2_105_000, "C9 second 2028 close after the 100.00 fix credits RE 21,050.00")
    check(org.balance(RE, D(2028, 12, 31)) == -2_354_997 - 2_104_998, "C10 retained earnings at 2028-12-31 = 44,599.95")
    check(len([e for e in org.year_events if e["fy"] == 2028 and e["kind"] != "adjust"]) == 3,
          "C11 year-event log for 2028 is append-only: prelim_close, reopen, prelim_close")
    org.final_close(2028, "ctl1", "cfo1")

    check(org.snapshot(2027) == snap, "H2 the 2027 trial balance re-computed after closing 2028 equals the frozen 2027 snapshot")
    bs28 = {a: org.balance(a, D(2028, 12, 31)) for a in CATEGORY if a not in PNL}
    check(sum(bs28.values()) == 0, "B2 balance sheet at 2028-12-31 balances")
    check(all(s == g for _, s, g in sub.recon(org, D(2028, 12, 31))), "S3 every subledger equals GL at 2028-12-31")
    try:
        org.reopen(2027, "cfo1")
        check(False, "reopen 2027 refused")
    except Refused as e:
        check(str(e) == "YEAR_REOPEN_ONLY_PRELIM", "F4 2027 still cannot be reopened")

    print(f"\nALL CHECKS PASSED ({CHECKS[0]} checks)")


if __name__ == "__main__":
    main()
