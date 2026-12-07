#!/usr/bin/env python3
"""Reference model for the general annual fiscal close design (docs/db/ANNUAL_FISCAL_CLOSE_DESIGN.md).

Revision 5 (owner, 2026-12-07: balances on previous rounding accounts are checked before the months close;
revision 4 = review 3, the rounding-year controls aligned with #349 Y8/Y9;
revision 3 = review 2, the two integration points with M214; revision 2 = review 1). Design only: no SQL, no database. The model
implements the contract of the design and prints every number the acceptance tests in §13 expect.
Every refusal is proven RED -> GREEN: the refused call leaves the whole state unchanged (entries,
periods, events, rounding events), then the cause is removed and the same call succeeds.

Scenarios:
  A  calendar years 2027 and 2028 (the revision-1 numbers, unchanged)
  B  close / reopen cycles: the revision-1 reopen bug (RED) and three cycles with and without
     adjustments (GREEN)
  C  final-close refusals: inventory difference 10.00, unapproved stage costing, open month,
     prior year not finally closed, separation of duties
  D  M210 link: month reopen and direct permanent close against the fiscal-year state
  E  the posting path: rpc_create_journal_entry refuses a closing entry in a closed period;
     the registered poster keeps every other control
  F  fiscal year April-March with repeated reopen
  G  decisions: q3 manufacturing before M215, q7 explicit rounding keys, q9 frozen year start,
     retained-earnings account mandatory although 3200 exists in M01
  H  integration with M214 (review 2), each with a zero, a debit and a credit rounding balance:
     H1 M214 alone (no annual engine): standalone rounding close / reopen work as in #349
     H2 with the engine: standalone rounding reopen refused while the year is preliminarily or
        finally closed; allowed only inside the year-reopen transaction
     H3 final readiness requires the rounding year to be closed, even at a zero balance
     H4 q7: the preliminary-close approver needs the explicit rounding close key even when the
        rounding year was already closed before; no bypass by organization or super admin
     Every H refusal is RED with the revision-2 rule reproduced first, then RED/GREEN under rev 3.
  I  the M214 rounding-year controls of #349 Y8/Y9, which revisions 1-3 of this model left out:
     I1 close refused before an earlier year with rounding movements, even netting to zero
     I2 year reopen refused (whole transaction rolled back) when the next rounding year is closed
     I3 close refused when a period of the year is missing
     I4 close refused when a period is permanently_closed, even at a zero balance
     Each is RED with the revision-3 rule reproduced first, then RED/GREEN under revision 4.
  J  previous rounding accounts (M214 registry: the ROUNDING_DIFFERENCE mapping moved A -> B, or deactivated):
     J1 revision 4 closes every month with 0.01 left on A; the M214 rounding close then refuses and the
        reclassification no longer fits (RED)
     J2 closing a month is refused while a previous rounding account has a balance in the year; reclass, then
        every month and the rounding year close (0.03 on B)
     J3 mapping deactivated: month close refused; rounding close refused (no false zero close); then 0.03
     J4 a previous account whose year movements net to zero does not block

Amounts are integer halalas (1 SAR = 100). Run: python3 docs/db/annual-close/reference_annual_close.py
"""
from __future__ import annotations

import copy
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
    "5400": "EXPENSE", "5450": "EXPENSE", "5900": "EXPENSE", "5901": "EXPENSE",
}
PNL = {a for a, c in CATEGORY.items() if c in ("REVENUE", "EXPENSE")}
CONTROL = {"1310", "1320", "1330"}          # inventory and WIP control accounts (union of M214)
RE, ROUND = "3200", "5900"
RESERVED = ("YEAR_CLOSE", "ROUNDING_YEAR", "OPENING_GO_LIVE")


class Refused(Exception):
    pass


class Subledgers:
    """Simplified subledgers: AR/AP/GRNI by document, inventory by bin, WIP by (order, stage, element)."""

    def __init__(self):
        self.ar: dict[str, int] = {}
        self.ap: dict[str, int] = {}
        self.grni: dict[str, int] = {}
        self.bins: dict[str, int] = {}
        self.wip: dict[tuple[str, str, str], dict] = {}
        self.wip_unapproved = False
        self.unclassified_variances = False
        self.mfg_incomplete_before_215 = False

    def recon(self, org: "Org", as_of: dt.date):
        yield "AR", sum(self.ar.values()), org.balance("1200", as_of)
        yield "AP", -sum(self.ap.values()), org.balance("2100", as_of)
        yield "GRNI", -sum(self.grni.values()), org.balance("2150", as_of)
        yield "RM", self.bins.get("RM", 0), org.balance("1310", as_of)
        yield "FG", self.bins.get("FG", 0), org.balance("1320", as_of)
        yield "WIP", sum(v["cost"] for v in self.wip.values()), org.balance("1330", as_of)


class Org:
    """Ledger + periods + year-close registry + rounding registry, per the design's contract."""

    def __init__(self, fy_start_month: int = 1, manufacturing: bool = True):
        self.fy_start_month = fy_start_month
        self.manufacturing = manufacturing
        self.entries: list[dict] = []
        self.periods: dict[tuple[int, int], str] = {}
        self.events: list[dict] = []        # fiscal_year_close_events (append-only)
        self.round_events: list[dict] = []  # rounding_year_events_214 (append-only)
        self.opening_registered = False
        self.snapshots: dict[int, str] = {}
        self.settings: dict[str, str | None] = {"re_account": None}
        self.grants: dict[str, set[str]] = {}
        self.sub = Subledgers()
        self._tx = 0
        self.cur_tx: int | None = None
        self.annual_engine = True   # False = M214 alone, before the annual engine exists (H1)
        self.rev = 5                # 2 / 3 / 4 reproduce the earlier rules for the RED proofs
        # M214 (#349 ccbc874c): every account ever used for rounding (append-only registry) and the account of the
        # active ROUNDING_DIFFERENCE mapping (None = mapping inactive)
        self.round_accounts: list[str] = [ROUND]
        self.round_mapping: str | None = ROUND
        self.admins: set[str] = set()  # organization / super admins: never a substitute for an explicit key

    # --- transactions: a refusal leaves the whole state unchanged ---------------------------------
    def _state(self):
        return copy.deepcopy((self.entries, self.periods, self.events, self.round_events,
                              self.opening_registered, self.snapshots, self.settings, self.fy_start_month,
                              self.round_accounts, self.round_mapping))

    def atomic(self, fn, *args, **kw):
        saved = self._state()
        self._tx += 1
        self.cur_tx = self._tx
        try:
            return fn(*args, **kw)
        except Refused:
            (self.entries, self.periods, self.events, self.round_events,
             self.opening_registered, self.snapshots, self.settings, self.fy_start_month,
             self.round_accounts, self.round_mapping) = saved
            raise
        finally:
            self.cur_tx = None

    def fingerprint(self) -> str:
        return hashlib.sha256(repr(self._state()).encode()).hexdigest()

    def grant(self, user: str, *keys: str) -> None:
        self.grants.setdefault(user, set()).update(keys)

    def need(self, user: str, key: str) -> None:
        """Explicit keys only: an organization or super admin without the grant is refused (pattern 210)."""
        if key not in self.grants.get(user, set()):
            raise Refused(f"PERMISSION_DENIED:{key}")

    # --- calendar --------------------------------------------------------------------------------
    def fy_of(self, d: dt.date) -> int:
        return d.year if d.month >= self.fy_start_month else d.year - 1

    def idx_of(self, d: dt.date) -> int:
        return (d.month - self.fy_start_month) % 12 + 1

    def fy_bounds(self, fy: int) -> tuple[dt.date, dt.date]:
        start = D(fy, self.fy_start_month, 1)
        nxt = D(fy + 1, self.fy_start_month, 1)
        return start, nxt - dt.timedelta(days=1)

    def generate_periods(self, fy: int) -> None:
        for i in range(1, 13):
            self.periods.setdefault((fy, i), "open")

    def period_status(self, d: dt.date) -> str | None:
        return self.periods.get((self.fy_of(d), self.idx_of(d)))

    def set_fy_start(self, month: int) -> None:
        """q9: frozen after the first posted entry."""
        if self.entries:
            raise Refused("FISCAL_YEAR_START_FROZEN")
        self.fy_start_month = month

    def year_state(self, fy: int) -> str:
        evs = [e for e in self.events if e["fy"] == fy and e["kind"] in ("prelim_close", "reopen", "final_close")]
        return evs[-1]["kind"] if evs else "open"

    def cycle(self, fy: int) -> int:
        return 1 + sum(1 for e in self.events if e["fy"] == fy and e["kind"] == "reopen")

    def rounding_set(self) -> set[str]:
        """Accounts treated as rounding accounts: revision 5 = the whole M214 registry; before, 5900 only."""
        return set(self.round_accounts) if self.rev >= 5 else {ROUND}

    def remap_rounding(self, new: str | None) -> None:
        """M214: the ROUNDING_DIFFERENCE mapping moves to `new` (None = deactivated); the registry only grows."""
        if new is not None and new not in self.round_accounts:
            self.round_accounts.append(new)
        self.round_mapping = new

    def previous_rounding_nonzero(self, fy: int) -> list[str]:
        """Review 4: rounding accounts other than the active mapping's with a nonzero balance in the year."""
        fs, fe = self.fy_bounds(fy)
        return sorted(a for a in self.round_accounts if a != self.round_mapping and self.balance(a, fe, fs) != 0)

    def round_state(self, fy: int) -> str:
        evs = [e for e in self.round_events if e["fy"] == fy]
        return evs[-1]["kind"] if evs else "open"

    # --- path 1: rpc_create_journal_entry (179/212) + trg_gl_entries_period_guard (79) ---------------
    def post(self, d: dt.date, lines: dict[str, int], ref: str = "doc") -> int:
        """Ordinary documents and manual journals. assert_period_open runs BEFORE the insert (179:47)."""
        st = self.period_status(d)
        if st is not None and st != "open":
            raise Refused("PERIOD_CLOSED")       # explicit pre-check, never reaches the trigger
        if ref.startswith(RESERVED):
            if ref.startswith("YEAR"):
                raise Refused("YEAR_CLOSE_ENTRY_FORGED")
            if ref.startswith("ROUNDING"):
                raise Refused("ROUNDING_YEAR_CLOSE_FORGED")
            raise Refused("OPENING_REQUIRES_RPC")
        return self._insert(d, lines, ref)

    def post_opening(self, d: dt.date, lines: dict[str, int]) -> int:
        if self.opening_registered:
            raise Refused("OPENING_ALREADY_POSTED")
        eid = self._insert(d, lines, "OPENING_GO_LIVE")
        self.opening_registered = True
        return eid

    def _insert(self, d: dt.date, lines: dict[str, int], ref: str) -> int:
        lines = {a: v for a, v in lines.items() if v}
        if len(lines) < 2:
            raise Refused("EMPTY_ENTRY")
        if sum(lines.values()) != 0:
            raise Refused("UNBALANCED_ENTRY")
        if any(a not in CATEGORY for a in lines):
            raise Refused("ACCOUNT_INVALID")
        if self.rounding_set() & set(lines) and self.round_state(self.fy_of(d)) == "close" and not ref.startswith("ROUNDING_YEAR"):
            raise Refused("ROUNDING_YEAR_CLOSED")
        eid = len(self.entries) + 1
        self.entries.append({"id": eid, "date": d, "lines": lines, "ref": ref, "tx": self.cur_tx})
        return eid

    # --- path 2: the registered period-end poster (design §3.6) -----------------------------------
    def post_registered(self, registry: list[dict], event: dict, ref: str) -> int | None:
        """Only for an event of THIS transaction, year-end date, its own lines; every other control kept."""
        if not event["lines"]:
            return None
        if event not in registry or event["tx"] != self.cur_tx or self.cur_tx is None:
            raise Refused("PERIOD_END_EVENT_NOT_IN_TRANSACTION")
        _, fe = self.fy_bounds(event["fy"])
        st = self.period_status(fe)
        if st is None:
            raise Refused("ACCOUNTING_PERIOD_UNDEFINED")
        if st == "permanently_closed":
            raise Refused("PERIOD_CLOSED")
        eid = self._insert(fe, dict(event["lines"]), ref)
        event["entry_ids"].append(eid)
        return eid

    # --- balances and reports ----------------------------------------------------------------------
    def balance(self, acct: str, upto: dt.date, since: dt.date | None = None) -> int:
        return sum(e["lines"].get(acct, 0) for e in self.entries
                   if e["date"] <= upto and (since is None or e["date"] >= since))

    def tb_182(self, as_of: dt.date) -> dict[str, tuple[int, int]]:
        fs, _ = self.fy_bounds(self.fy_of(as_of))
        return {a: (self.balance(a, fs - dt.timedelta(days=1)), self.balance(a, as_of, fs)) for a in CATEGORY}

    def tb_designed(self, as_of: dt.date) -> tuple[dict[str, tuple[int, int]], int]:
        tb = self.tb_182(as_of)
        unclosed = sum(o for a, (o, _) in tb.items() if a in PNL)
        return {a: ((0 if a in PNL else o), p) for a, (o, p) in tb.items()}, unclosed

    def pnl_net(self, fy: int) -> int:
        """Result of the year without closing, delta, reopen and rounding-close entries."""
        fs, fe = self.fy_bounds(fy)
        skip = ("YEAR_CLOSE", "YEAR_CLOSE_DELTA", "YEAR_CLOSE_REOPEN", "ROUNDING_YEAR_CLOSE", "ROUNDING_YEAR_REOPEN")
        return sum(v for e in self.entries if fs <= e["date"] <= fe and e["ref"] not in skip
                   for a, v in e["lines"].items() if a in PNL)

    def snapshot(self, fy: int) -> str:
        _, fe = self.fy_bounds(fy)
        return hashlib.sha256(json.dumps(self.tb_182(fe), sort_keys=True).encode()).hexdigest()[:16]

    # --- M210 linked to the fiscal-year state (owner note 4) ---------------------------------------
    def set_period_status(self, fy: int, idx: int, target: str, actor: str, via_final_close: bool = False) -> None:
        cur = self.periods.get((fy, idx))
        if cur is None:
            raise Refused("PERIOD_NOT_FOUND")
        if cur == "permanently_closed":
            raise Refused("PERIOD_LOCKED")
        if target == "permanently_closed" and not via_final_close:
            raise Refused("PERIOD_PERMANENT_CLOSE_VIA_YEAR_FINAL_CLOSE")
        if target == "open":
            self.need(actor, "accounting.periods.reopen")
            if self.year_state(fy) in ("prelim_close", "final_close"):
                raise Refused("PERIOD_REOPEN_REQUIRES_YEAR_REOPEN")
        if target == "closed" and cur == "open" and self.rev >= 5:
            # review 4 (owner, 2026-12-07): before a month closes, a balance left on a previous rounding account
            # (mapping moved A -> B, or deactivated) must be reclassified while the year still has an open month
            prev = self.previous_rounding_nonzero(fy)
            if prev:
                raise Refused("ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:" + ",".join(prev))
        self.periods[(fy, idx)] = target

    # --- M214 §4.4 contract (rounding account), with q7 explicit keys ------------------------------
    def _close_rounding_year(self, fy: int, actor: str, from_engine: bool = False) -> None:
        fs, fe = self.fy_bounds(fy)
        if from_engine and self.rev >= 3:
            # q7 (review 2, point 2): the approver needs the key even when the rounding year is already closed
            self.need(actor, "accounting.rounding_year.close")
        if self.round_state(fy) == "close":
            if from_engine:
                return            # the engine reuses the earlier close; M214 itself refuses a second close
            raise Refused("ROUNDING_YEAR_ALREADY_CLOSED")
        self.need(actor, "accounting.rounding_year.close")
        if self.rev >= 4:
            self._rounding_close_checks_y8_y9(fy)
        elif any(self.period_status(d) == "open" for d in self._year_dates(fy)):
            raise Refused("ROUNDING_YEAR_PERIODS_OPEN")
        acct = ROUND
        if self.rev >= 5:
            # M214 ccbc874c: no close without an active mapping (no false zero close), and no close of B alone
            # while a previous rounding account still carries a balance of the year
            if self.round_mapping is None:
                raise Refused("ROUNDING_DIFFERENCE_MAPPING_MISSING")
            acct = self.round_mapping
            prev = self.previous_rounding_nonzero(fy)
            if prev:
                raise Refused("ROUNDING_YEAR_BALANCE_ON_OTHER_ACCOUNT:" + ",".join(prev))
        if any(self.balance(a, fs - dt.timedelta(days=1)) != 0 for a in self.rounding_set()):
            raise Refused("ROUNDING_PRIOR_YEAR_BALANCE_NONZERO")
        amt = self.balance(acct, fe, fs)
        cyc = 1 + sum(1 for e in self.round_events if e["fy"] == fy and e["kind"] == "reopen")
        ev = {"fy": fy, "kind": "close", "cycle": cyc, "amount": amt, "tx": self.cur_tx, "entry_ids": [],
              "lines": {acct: -amt, RE: amt} if amt else {}}
        self.round_events.append(ev)
        self.post_registered(self.round_events, ev, "ROUNDING_YEAR_CLOSE")

    def _reopen_rounding_year(self, fy: int, actor: str, from_engine: bool = False) -> None:
        if self.round_state(fy) != "close":
            if from_engine:
                return
            raise Refused("ROUNDING_YEAR_NOT_CLOSED")
        if self.annual_engine and self.rev >= 3 and self.year_state(fy) in ("prelim_close", "final_close"):
            # the gate hook runs first (#349 §4.4 (8)). Review 2, point 1: allowed only inside the year-reopen
            # transaction, proven by the year-close registry (a `reopen` event of this year in this
            # transaction), never by a flag or a GUC
            if not any(e["fy"] == fy and e["kind"] == "reopen" and e["tx"] == self.cur_tx for e in self.events):
                raise Refused("ROUNDING_YEAR_REOPEN_REQUIRES_YEAR_REOPEN")
        self.need(actor, "accounting.rounding_year.reopen")
        if self.rev >= 4:
            # #349 §4.4 (6): newest first; never a year with a permanently closed month
            if self.round_state(fy + 1) == "close":
                raise Refused("ROUNDING_NEXT_YEAR_CLOSED")
            if "permanently_closed" in [self.periods.get((fy, i)) for i in range(1, 13)]:
                raise Refused("ROUNDING_YEAR_PERIOD_PERMANENT")
        last = [e for e in self.round_events if e["fy"] == fy][-1]
        ev = {"fy": fy, "kind": "reopen", "cycle": last["cycle"], "amount": -last["amount"], "tx": self.cur_tx,
              "entry_ids": [], "lines": {a: -v for a, v in last["lines"].items()}}
        self.round_events.append(ev)
        self.post_registered(self.round_events, ev, "ROUNDING_YEAR_REOPEN")

    def _rounding_close_checks_y8_y9(self, fy: int) -> None:
        """#349 §4.4 (3) and (4), tests Y8/Y9: sequence, zero opening, every period defined and closed."""
        fs, _ = self.fy_bounds(fy)
        moved = {self.fy_of(e["date"]) for e in self.entries if self.rounding_set() & set(e["lines"]) and e["date"] < fs}
        if any(self.round_state(y) != "close" for y in moved):
            raise Refused("ROUNDING_PRIOR_YEAR_NOT_CLOSED")   # movements count, even when they net to zero
        sts = [self.periods.get((fy, i)) for i in range(1, 13)]
        if None in sts:
            raise Refused("ROUNDING_YEAR_PERIODS_MISSING")
        if "open" in sts:
            raise Refused("ROUNDING_YEAR_PERIODS_OPEN")
        if "permanently_closed" in sts:
            raise Refused("ROUNDING_YEAR_PERIOD_PERMANENT")  # checked before the amount: a zero close writes no entry

    def _year_dates(self, fy: int) -> list[dt.date]:
        fs, _ = self.fy_bounds(fy)
        return [D(fs.year + (fs.month - 1 + i) // 12, (fs.month - 1 + i) % 12 + 1, 1) for i in range(12)]

    def rounding_close(self, fy: int, actor: str) -> None:
        """M214 rpc_close_rounding_year_214, called directly (works with or without the annual engine)."""
        self.atomic(self._close_rounding_year, fy, actor)

    def rounding_reopen(self, fy: int, actor: str) -> None:
        """M214 rpc_reopen_rounding_year_214, called directly."""
        self.atomic(self._reopen_rounding_year, fy, actor)

    # --- readiness (design §9) ----------------------------------------------------------------------
    def readiness(self, fy: int, stage: str) -> list[str]:
        """Design §9: every blocker, recomputed from current state (never from a stored hash)."""
        b: list[str] = []
        if self.settings["re_account"] is None:
            b.append("YEAR_CLOSE_RE_ACCOUNT_NOT_SET")
        b += self._readiness_periods(fy, stage)
        b += self._readiness_prior(fy, stage)
        b += self._readiness_subledgers(fy)
        if self.rev >= 5:
            b += ["ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:" + a for a in self.previous_rounding_nonzero(fy)]
        return b

    def _readiness_periods(self, fy: int, stage: str) -> list[str]:
        sts = [self.periods.get((fy, i)) for i in range(1, 13)]
        b = []
        if None in sts:
            b.append("YEAR_PERIODS_MISSING")
        if "open" in sts:
            b.append("YEAR_PERIODS_OPEN")
        if stage == "prelim" and "permanently_closed" in sts:
            b.append("YEAR_PERIODS_PERMANENT_BEFORE_CLOSE")
        return b

    def _readiness_prior(self, fy: int, stage: str) -> list[str]:
        fs, _ = self.fy_bounds(fy)
        if not any(e["date"] < fs for e in self.entries):
            return []
        b = []
        ps = self.year_state(fy - 1)
        if stage == "prelim" and ps not in ("prelim_close", "final_close"):
            b.append("YEAR_PRIOR_NOT_CLOSED")
        if stage == "final" and ps != "final_close":
            b.append("YEAR_PRIOR_NOT_FINAL")
        if any(self.balance(a, fs - dt.timedelta(days=1)) for a in PNL):
            b.append("YEAR_PNL_OPENING_NONZERO")
        return b

    def _readiness_subledgers(self, fy: int) -> list[str]:
        _, fe = self.fy_bounds(fy)
        b = [f"RECON_{name}_DIFF_{sar(g - s)}" for name, s, g in self.sub.recon(self, fe) if s != g]
        if self.sub.wip_unapproved:
            b.append("STAGE_COSTING_NOT_APPROVED")
        if self.sub.unclassified_variances:
            b.append("VARIANCES_UNCLASSIFIED")
        if self.manufacturing and self.sub.mfg_incomplete_before_215:
            b.append("MFG_INCOMPLETE_BEFORE_215")
        return b

    # --- the annual close (design §3, §4) -------------------------------------------------------------
    def preview_close(self, fy: int) -> dict:
        """Read-only: allowed with blockers (q3)."""
        fs, fe = self.fy_bounds(fy)
        lines = {a: -self.balance(a, fe, fs) for a in PNL if a not in self.rounding_set()}
        return {"lines": {a: v for a, v in lines.items() if v}, "blockers": self.readiness(fy, "prelim")}

    def preliminary_close(self, fy: int, preparer: str, approver: str, classify: dict | None = None) -> dict:
        return self.atomic(self._preliminary_close, fy, preparer, approver, classify)

    def _preliminary_close(self, fy, preparer, approver, classify):
        self.need(preparer, "accounting.year_close.prepare")
        self.need(approver, "accounting.year_close.approve")
        if preparer == approver:
            raise Refused("YEAR_CLOSE_SAME_ACTOR")
        if self.year_state(fy) in ("prelim_close", "final_close"):
            raise Refused("YEAR_ALREADY_CLOSED")
        b = self.readiness(fy, "prelim")
        # q3: an owner classification never lifts MFG_INCOMPLETE_BEFORE_215; `classify` is ignored for it
        del classify
        if b:
            raise Refused("YEAR_CLOSE_NOT_READY:" + ",".join(b))
        self._close_rounding_year(fy, approver, from_engine=True)
        fs, fe = self.fy_bounds(fy)
        lines = {a: -self.balance(a, fe, fs) for a in PNL if a not in self.rounding_set()}
        lines = {a: v for a, v in lines.items() if v}
        result = -sum(lines.values())
        if lines:
            lines[self.settings["re_account"]] = lines.get(self.settings["re_account"], 0) + result
        ev = {"fy": fy, "kind": "prelim_close", "cycle": self.cycle(fy), "tx": self.cur_tx, "actor": preparer,
              "approver": approver, "lines": lines, "entry_ids": [], "amount": -result}
        self.events.append(ev)
        self.post_registered(self.events, ev, "YEAR_CLOSE")
        return ev

    def post_adjustment(self, fy: int, lines: dict[str, int], actor: str) -> dict:
        return self.atomic(self._post_adjustment, fy, lines, actor)

    def _post_adjustment(self, fy, lines, actor):
        self.need(actor, "accounting.year_close.adjust")
        if self.year_state(fy) != "prelim_close":
            raise Refused("YEAR_NOT_IN_ADJUSTMENT_WINDOW")
        if self.rounding_set() & set(lines):
            raise Refused("ADJUSTMENT_ON_ROUNDING_ACCOUNT")
        if CONTROL & set(lines):
            raise Refused("ADJUSTMENT_ON_CONTROL_ACCOUNT")
        cyc = self.cycle(fy)
        adj = {"fy": fy, "kind": "adjust", "cycle": cyc, "tx": self.cur_tx, "actor": actor, "lines": dict(lines),
               "entry_ids": [], "role": "adjustment"}
        self.events.append(adj)
        self.post_registered(self.events, adj, "YEAR_CLOSE_ADJUSTMENT")
        delta = {a: -v for a, v in lines.items() if a in PNL}
        if delta:
            delta[self.settings["re_account"]] = -sum(delta.values())
            dev = {"fy": fy, "kind": "adjust", "cycle": cyc, "tx": self.cur_tx, "actor": actor, "lines": delta,
                   "entry_ids": [], "role": "delta"}
            self.events.append(dev)
            self.post_registered(self.events, dev, "YEAR_CLOSE_DELTA")
        return adj

    def reopen(self, fy: int, actor: str, scope: str = "current_cycle") -> None:
        self.atomic(self._reopen, fy, actor, scope)

    def _reopen(self, fy, actor, scope):
        self.need(actor, "accounting.year_close.reopen")
        st = self.year_state(fy)
        if st == "final_close":
            raise Refused("YEAR_REOPEN_ONLY_PRELIM")
        if st != "prelim_close":
            raise Refused("YEAR_NOT_CLOSED")
        if self.year_state(fy + 1) in ("prelim_close", "final_close"):
            raise Refused("YEAR_NEXT_YEAR_CLOSED")
        cyc = self.cycle(fy)
        if scope == "current_cycle":   # revision 2: only the cycle in force
            src = [e for e in self.events if e["fy"] == fy and e["cycle"] == cyc
                   and (e["kind"] == "prelim_close" or e.get("role") == "delta")]
        else:                          # revision 1 (bug kept for the RED proof): every closing entry of the year
            src = [e for e in self.events if e["fy"] == fy and (e["kind"] == "prelim_close" or e.get("role") == "delta")]
        net: dict[str, int] = {}
        for e in src:
            for a, v in e["lines"].items():
                net[a] = net.get(a, 0) - v
        ev = {"fy": fy, "kind": "reopen", "cycle": cyc, "tx": self.cur_tx, "actor": actor,
              "lines": {a: v for a, v in net.items() if v}, "entry_ids": []}
        self.events.append(ev)
        self.post_registered(self.events, ev, "YEAR_CLOSE_REOPEN")
        self._reopen_rounding_year(fy, actor, from_engine=True)

    def final_close(self, fy: int, requester: str, approver: str) -> str:
        return self.atomic(self._final_close, fy, requester, approver)

    def _final_close(self, fy, requester, approver):
        self.need(requester, "accounting.year_close.final_request")
        self.need(approver, "accounting.year_close.final_approve")
        self.need(approver, "accounting.periods.permanent_close")
        if self.year_state(fy) != "prelim_close":
            raise Refused("YEAR_NOT_PRELIM_CLOSED")
        cyc = self.cycle(fy)
        prelim = [e for e in self.events if e["fy"] == fy and e["cycle"] == cyc and e["kind"] == "prelim_close"][-1]
        adjusters = {e["actor"] for e in self.events if e["fy"] == fy and e["cycle"] == cyc and e["kind"] == "adjust"}
        if approver in {requester, prelim["actor"]} | adjusters:
            raise Refused("YEAR_CLOSE_SAME_ACTOR")
        # full readiness again, inside the transaction, under the locks (owner note 2)
        b = self.readiness(fy, "final")
        fs, fe = self.fy_bounds(fy)
        if any(self.balance(a, fe, fs) for a in PNL):
            b.append("YEAR_PNL_NOT_ZERO")
        if self.rev >= 3 and self.round_state(fy) != "close":
            b.append("ROUNDING_YEAR_NOT_CLOSED")   # review 2, point 1: even at a zero rounding balance
        if b:
            raise Refused("YEAR_FINAL_NOT_READY:" + ",".join(b))
        ev = {"fy": fy, "kind": "final_close", "cycle": cyc, "tx": self.cur_tx, "actor": requester,
              "approver": approver, "lines": {}, "entry_ids": []}
        self.events.append(ev)
        for i in range(1, 13):
            self.set_period_status(fy, i, "permanently_closed", approver, via_final_close=True)
        snap = self.snapshot(fy)
        self.snapshots[fy] = snap
        return snap


def expect_refused(org: Org, fn, code: str, label: str) -> None:
    before = org.fingerprint()
    try:
        fn()
    except Refused as e:
        check(code in str(e) and org.fingerprint() == before, f"RED   {label} -> {code}, state unchanged")
        return
    check(False, f"RED   {label}: expected {code}")


def staff(org: Org) -> None:
    org.grant("acc1", "accounting.year_close.prepare", "accounting.year_close.adjust", "accounting.year_close.final_request")
    org.grant("acc2", "accounting.year_close.prepare", "accounting.year_close.adjust")
    org.grant("ctl1", "accounting.year_close.approve", "accounting.rounding_year.close", "accounting.year_close.final_request",
              "accounting.year_close.reopen", "accounting.rounding_year.reopen", "accounting.periods.reopen")
    org.grant("cfo1", "accounting.year_close.final_approve", "accounting.periods.permanent_close",
              "accounting.year_close.reopen", "accounting.rounding_year.reopen", "accounting.periods.reopen")


def close_all(org: Org, fy: int) -> None:
    for i in range(1, 13):
        org.set_period_status(fy, i, "closed", "acc1")


# ===================================================================================================
def scenario_a() -> Org:
    print("== A: calendar years 2027 and 2028 ==")
    org = Org()
    staff(org)
    sub = org.sub
    org.generate_periods(2027)
    org.post_opening(D(2027, 1, 1), {"1100": 10_000_000, "3100": -10_000_000})
    expect_refused(org, lambda: org.post_opening(D(2027, 1, 2), {"1100": 1, "3100": -1}), "OPENING_ALREADY_POSTED", "O1 second go-live opening")
    expect_refused(org, lambda: org.post(D(2027, 1, 2), {"1100": 1, "3100": -1}, "OPENING_GO_LIVE"), "OPENING_REQUIRES_RPC", "O1b opening-tagged manual entry")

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
    check(org.pnl_net(2027) == -2_404_997, "A0 P&L 2027 before close = credit 24,049.97")

    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "YEAR_CLOSE_RE_ACCOUNT_NOT_SET",
                   "G4 no retained-earnings account set although 3200 exists in the chart (M01 seed)")
    org.settings["re_account"] = RE
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "YEAR_PERIODS_OPEN", "R1 periods open")
    close_all(org, 2027)
    sub.wip_unapproved = True
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "STAGE_COSTING_NOT_APPROVED", "R2 December costing not approved")
    sub.wip_unapproved = False
    expect_refused(org, lambda: org.preliminary_close(2027, "ctl1", "ctl1"), "PERMISSION_DENIED", "S1a approver without the prepare key")
    org.grant("ctl1", "accounting.year_close.prepare")
    expect_refused(org, lambda: org.preliminary_close(2027, "ctl1", "ctl1"), "YEAR_CLOSE_SAME_ACTOR", "S1 preparer = approver")
    expect_refused(org, lambda: org.post(D(2027, 12, 31), {"5200": 100, "1100": -100}), "PERIOD_CLOSED", "G1 ordinary entry in a closed period")
    expect_refused(org, lambda: org.post(D(2027, 5, 31), {"4100": 100, "3200": -100}, "YEAR_CLOSE"), "PERIOD_CLOSED",
                   "G2 closing-tagged entry through rpc_create_journal_entry stops at its own assert_period_open")

    ev = org.preliminary_close(2027, "acc1", "ctl1")
    check(org.round_state(2027) == "close" and org.round_events[-1]["amount"] == 3, "GREEN M1 rounding closed first (0.03) in the same transaction")
    check(ev["amount"] == 2_405_000, "GREEN C1 closing entry credits retained earnings 24,050.00 (rounding excluded)")
    check(all(org.balance(a, D(2027, 12, 31), D(2027, 1, 1)) == 0 for a in PNL), "C2 every P&L account zero at 2027-12-31")
    check(org.balance(RE, D(2027, 12, 31)) == -2_404_997, "C3 retained earnings = 24,049.97 credit")
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "YEAR_ALREADY_CLOSED", "C4 second preliminary close")

    org.post_adjustment(2027, {"5200": 50_000, "2200": -50_000}, "acc1")
    check(org.balance("5200", D(2027, 12, 31), D(2027, 1, 1)) == 0, "A1 adjustment + closing delta keep opex 2027 at zero")
    check(org.balance(RE, D(2027, 12, 31)) == -2_354_997, "A2 retained earnings after the 500.00 accrual = 23,549.97")
    expect_refused(org, lambda: org.post_adjustment(2027, {ROUND: 1, "2200": -1}, "acc1"), "ADJUSTMENT_ON_ROUNDING_ACCOUNT", "A3 adjustment on the rounding account")
    for acct, name in (("1310", "raw material"), ("1320", "finished goods"), ("1330", "WIP")):
        expect_refused(org, lambda a=acct: org.post_adjustment(2027, {a: 1_000, "2200": -1_000}, "acc1"),
                       "ADJUSTMENT_ON_CONTROL_ACCOUNT", f"A4 adjustment on the {name} control account {acct}")

    org.generate_periods(2028)
    tb, unclosed = org.tb_designed(D(2028, 1, 15))
    check(unclosed == 0 and all(tb[a][0] == 0 for a in PNL), "T1 2028 TB: no P&L opening, no unclosed prior result")
    check(sum(o for o, _ in tb.values()) == 0, "T2 2028 opening TB balances")

    snap = org.final_close(2027, "ctl1", "cfo1")
    check(all(org.periods[(2027, i)] == "permanently_closed" for i in range(1, 13)), "GREEN F1 final close: every 2027 period permanently_closed")
    expect_refused(org, lambda: org.reopen(2027, "cfo1"), "YEAR_REOPEN_ONLY_PRELIM", "F2 reopen after final close")
    expect_refused(org, lambda: org.post_adjustment(2027, {"5200": 1, "2200": -1}, "acc1"), "YEAR_NOT_IN_ADJUSTMENT_WINDOW", "F3 adjustment after final close")
    bs27 = {a: org.balance(a, D(2027, 12, 31)) for a in CATEGORY if a not in PNL}
    check(sum(bs27.values()) == 0, "B1 balance sheet 2027-12-31 balances")
    check(all(s == g for _, s, g in sub.recon(org, D(2027, 12, 31))), "S2 every subledger equals GL at 2027-12-31")

    check(not any(e["ref"].startswith("OPENING") and e["date"].year == 2028 for e in org.entries), "O2 no 2028 opening entry")
    tb28 = org.tb_182(D(2028, 1, 1))
    check(all(tb28[a][0] == bs27[a] for a in bs27) and all(tb28[a][0] == 0 for a in PNL), "O3/O4 2028 opening = 2027 closing; P&L 0")

    beg = {k: dict(v) for k, v in sub.wip.items()}
    check(sum(v["cost"] for v in beg.values()) == org.balance("1330", D(2027, 12, 31)) == 600_000, "W1 beginning WIP = 6,000.00 = WIP GL")
    check(beg[("MO-1", "S2", "material")]["eu"] == 400 and beg[("MO-1", "S2", "conversion")]["eu"] == 200, "W2 EU carried: 400 / 200")
    mat_in, conv_in = 600_000, 520_000
    mat_total = beg[("MO-1", "S2", "material")]["cost"] + mat_in
    conv_total = beg[("MO-1", "S2", "conversion")]["cost"] + conv_in
    mat_to, conv_to = mat_total * 900 // 1000, conv_total * 900 // 940
    mat_end, conv_end = mat_total - mat_to, conv_total - conv_to
    org.post(D(2028, 1, 10), {"1330": mat_in, "1310": -mat_in})
    org.post(D(2028, 1, 31), {"1330": conv_in, "5250": -conv_in})
    org.post(D(2028, 1, 31), {"1320": mat_to + conv_to, "1330": -(mat_to + conv_to)})
    sub.bins["RM"] -= mat_in
    sub.bins["FG"] += mat_to + conv_to
    sub.wip[("MO-1", "S2", "material")] = {"units": 100, "eu": 100, "cost": mat_end}
    sub.wip[("MO-1", "S2", "conversion")] = {"units": 100, "eu": 40, "cost": conv_end}
    check((mat_to, conv_to, mat_end, conv_end) == (900_000, 689_361, 100_000, 30_639), "W3 Jan-2028 weighted average from the carried cost")
    check(org.balance("1330", D(2028, 1, 31)) == mat_end + conv_end, "W4 WIP GL = Σ ending WIP")
    org.post(D(2028, 1, 12), {"2150": 200_000, "5450": 5_000, "2100": -205_000})
    sub.grni["GRN-9"] = 0
    sub.ap["SI-3"] = 205_000
    check(org.balance("2150", D(2028, 1, 31)) == 0, "P1 GRNI cleared in 2028, price difference in 2028")
    expect_refused(org, lambda: org.post(D(2027, 12, 31), {"5200": 100, "2200": -100}), "PERIOD_CLOSED", "H1 entry dated 2027 after final close")
    org.post(D(2028, 5, 1), {"1200": 6_000_000, "4100": -6_000_000})
    sub.ar["INV-2"] = 6_000_000
    org.post(D(2028, 5, 1), {"5100": 2_900_000, "1320": -2_900_000})
    sub.bins["FG"] -= 2_900_000
    org.post(D(2028, 6, 1), {"5200": 1_500_000, "1100": -1_500_000})
    org.post(D(2028, 7, 1), {"2200": 50_000, "1100": -50_000})
    org.post(D(2028, 8, 3), {"1310": -2, ROUND: 2})
    sub.bins["RM"] -= 2
    check(org.balance(ROUND, D(2027, 12, 31)) == 0, "M2 rounding balance at 2027-12-31 is zero")
    org.generate_periods(2029)
    _, unclosed29 = org.tb_designed(D(2029, 1, 10))
    check(unclosed29 == org.pnl_net(2028) == -2_114_998, "T3 2029 TB before closing 2028: one line 21,149.98 credit")
    check(any(org.tb_182(D(2029, 1, 10))[a][0] for a in PNL), "T4 current M182 semantics show 2028 P&L as 2029 opening (F-9)")
    close_all(org, 2028)
    ev28 = org.preliminary_close(2028, "acc2", "ctl1")
    check(org.round_events[-1]["amount"] == 2 and ev28["amount"] == 2_115_000, "M3/C5 2028: rounding 0.02 only; closing 21,150.00")
    org.reopen(2028, "cfo1")
    check(org.balance("4100", D(2028, 12, 31), D(2028, 1, 1)) == -6_000_000, "C7/C8 reopen 2028: revenue 60,000.00 visible again")
    org.set_period_status(2028, 12, "open", "cfo1")
    org.post(D(2028, 12, 30), {"5200": 10_000, "1100": -10_000})
    org.set_period_status(2028, 12, "closed", "acc1")
    ev28b = org.preliminary_close(2028, "acc2", "ctl1")
    check(ev28b["amount"] == 2_105_000 and org.balance(RE, D(2028, 12, 31)) == -4_459_995,
          "C9/C10 second 2028 close 21,050.00; retained earnings 44,599.95")
    org.final_close(2028, "acc1", "cfo1")
    check(org.snapshot(2027) == snap, "H2 2027 TB recomputed after closing 2028 = frozen snapshot")
    check(all(s == g for _, s, g in sub.recon(org, D(2028, 12, 31))), "S3 every subledger equals GL at 2028-12-31")
    return org


# ===================================================================================================
def simple_org(fy_start: int = 1) -> Org:
    org = Org(fy_start)
    staff(org)
    org.settings["re_account"] = RE
    return org


def one_sale_org() -> Org:
    org = simple_org()
    org.generate_periods(2027)
    org.post(D(2027, 6, 1), {"1100": 10_000, "4100": -10_000})
    close_all(org, 2027)
    return org


def scenario_b() -> None:
    print("== B: close / reopen cycles (owner note 1) ==")
    fe = D(2027, 12, 31)
    org = one_sale_org()
    org.preliminary_close(2027, "acc1", "ctl1")
    org.reopen(2027, "cfo1", scope="all")
    org.preliminary_close(2027, "acc1", "ctl1")
    org.reopen(2027, "cfo1", scope="all")
    rev, re_ = org.balance("4100", fe), org.balance(RE, fe)
    check((rev, re_) == (-20_000, 10_000),
          f"RED   B1 revision-1 reopen (every cycle) twice: revenue {sar(-rev)}, retained earnings {sar(-re_)} (the reported bug)")

    for adjust in (False, True):
        org = one_sale_org()
        tag = "with" if adjust else "without"
        for cyc in (1, 2, 3):
            org.preliminary_close(2027, "acc1", "ctl1")
            if adjust:
                org.post_adjustment(2027, {"5200": 1_000 * cyc, "2200": -1_000 * cyc}, "acc2")
            exp = sum(1_000 * c for c in range(1, cyc + 1)) if adjust else 0
            check(org.balance("4100", fe) == 0 and org.balance("5200", fe) == 0 and org.balance(RE, fe) == -10_000 + exp,
                  f"GREEN B2 {tag} adjustments, cycle {cyc} closed: P&L 0, retained earnings {sar(10_000 - exp)}")
            org.reopen(2027, "cfo1")
            check(org.balance("4100", fe) == -10_000 and org.balance("5200", fe) == exp and org.balance(RE, fe) == 0,
                  f"GREEN B3 {tag} adjustments, cycle {cyc} reopened: revenue 100.00, opex {sar(exp)}, retained earnings 0")
        org.preliminary_close(2027, "acc1", "ctl1")
        n = len([e for e in org.events if e["kind"] in ("prelim_close", "reopen")])
        check(org.cycle(2027) == 4 and n == 7, f"B4 {tag} adjustments: 4 closes + 3 reopens, append-only, cycle 4 in force")


# ===================================================================================================
def scenario_c() -> None:
    print("== C: final-close refusals (owner notes 2 and 3) ==")
    org = simple_org()
    for fy in (2027, 2028):
        org.generate_periods(fy)
    org.post(D(2027, 3, 1), {"1310": 100_000, "2100": -100_000})
    org.sub.bins["RM"] = 100_000
    org.sub.ap["SI-1"] = 100_000
    org.post(D(2027, 6, 1), {"1100": 50_000, "4100": -50_000})
    close_all(org, 2027)
    org.preliminary_close(2027, "acc1", "ctl1")

    org.sub.bins["RM"] += 1_000   # subledger drift of 10.00 after the preliminary close
    expect_refused(org, lambda: org.final_close(2027, "ctl1", "cfo1"), "RECON_RM_DIFF_-10.00", "C1 final close with an inventory difference of 10.00")
    org.sub.bins["RM"] -= 1_000
    org.sub.wip_unapproved = True
    expect_refused(org, lambda: org.final_close(2027, "ctl1", "cfo1"), "STAGE_COSTING_NOT_APPROVED", "C2 final close with an unapproved stage cost")
    org.sub.wip_unapproved = False
    org.periods[(2027, 12)] = "open"  # injected by the table owner (M210 itself refuses it, scenario D)
    expect_refused(org, lambda: org.final_close(2027, "ctl1", "cfo1"), "YEAR_PERIODS_OPEN", "C3 final close with an open month")
    org.periods[(2027, 12)] = "closed"
    expect_refused(org, lambda: org.final_close(2027, "cfo1", "cfo1"), "PERMISSION_DENIED", "C5a requester without the final_request key")
    org.grant("cfo1", "accounting.year_close.final_request")
    expect_refused(org, lambda: org.final_close(2027, "cfo1", "cfo1"), "YEAR_CLOSE_SAME_ACTOR", "C5b requester = approver")
    org.grant("acc1", "accounting.year_close.final_approve", "accounting.periods.permanent_close")
    expect_refused(org, lambda: org.final_close(2027, "ctl1", "acc1"), "YEAR_CLOSE_SAME_ACTOR", "C5c approver = preparer of the preliminary close")
    org.post_adjustment(2027, {"5200": 500, "2200": -500}, "acc2")
    org.grant("acc2", "accounting.year_close.final_approve", "accounting.periods.permanent_close")
    expect_refused(org, lambda: org.final_close(2027, "ctl1", "acc2"), "YEAR_CLOSE_SAME_ACTOR", "C5d approver posted an adjustment")

    org.post(D(2028, 2, 1), {"1100": 20_000, "4100": -20_000})
    close_all(org, 2028)
    org.preliminary_close(2028, "acc1", "ctl1")
    expect_refused(org, lambda: org.final_close(2028, "ctl1", "cfo1"), "YEAR_PRIOR_NOT_FINAL", "C4 final close of 2028 while 2027 is only preliminary")
    org.final_close(2027, "ctl1", "cfo1")
    check(org.year_state(2027) == "final_close", "GREEN C1-C3, C5 2027 final close after every cause removed")
    org.final_close(2028, "ctl1", "cfo1")
    check(org.year_state(2028) == "final_close", "GREEN C4 2028 final close after 2027 is final")


# ===================================================================================================
def scenario_d() -> None:
    print("== D: M210 linked to the fiscal-year state (owner note 4) ==")
    org = simple_org()
    org.generate_periods(2027)
    org.post(D(2027, 6, 1), {"1100": 10_000, "4100": -10_000})
    expect_refused(org, lambda: org.atomic(org.set_period_status, 2027, 3, "permanently_closed", "cfo1"),
                   "PERIOD_PERMANENT_CLOSE_VIA_YEAR_FINAL_CLOSE", "D1 direct permanent close of a month of an open year")
    close_all(org, 2027)
    org.set_period_status(2027, 6, "open", "cfo1")
    check(org.periods[(2027, 6)] == "open", "GREEN D2 reopening a month while the year is open is allowed (210 key)")
    org.set_period_status(2027, 6, "closed", "acc1")
    org.preliminary_close(2027, "acc1", "ctl1")
    expect_refused(org, lambda: org.atomic(org.set_period_status, 2027, 12, "open", "cfo1"), "PERIOD_REOPEN_REQUIRES_YEAR_REOPEN",
                   "D3 reopening December inside a preliminarily closed year")
    expect_refused(org, lambda: org.atomic(org.set_period_status, 2027, 12, "permanently_closed", "cfo1"),
                   "PERIOD_PERMANENT_CLOSE_VIA_YEAR_FINAL_CLOSE", "D4 direct permanent close inside a preliminarily closed year")
    org.reopen(2027, "cfo1")
    org.set_period_status(2027, 12, "open", "cfo1")
    check(org.periods[(2027, 12)] == "open", "GREEN D3 after the approved year reopen, December can be reopened")
    org.set_period_status(2027, 12, "closed", "acc1")
    org.preliminary_close(2027, "acc1", "ctl1")
    org.final_close(2027, "ctl1", "cfo1")
    check(all(org.periods[(2027, i)] == "permanently_closed" for i in range(1, 13)), "GREEN D4 permanent close only through the final close")
    expect_refused(org, lambda: org.atomic(org.set_period_status, 2027, 12, "open", "cfo1"), "PERIOD_LOCKED", "D5 any change after the final close")


# ===================================================================================================
def scenario_e() -> None:
    print("== E: posting path (owner note 5) ==")
    org = one_sale_org()
    expect_refused(org, lambda: org.post(D(2027, 12, 31), {"4100": 10_000, RE: -10_000}), "PERIOD_CLOSED",
                   "E1 the closing entry through rpc_create_journal_entry: its assert_period_open runs before the trigger")
    ev = org.preliminary_close(2027, "acc1", "ctl1")
    check(len(ev["entry_ids"]) == 1 and org.entries[-1]["tx"] == ev["tx"], "GREEN E2 the registered poster writes it in the event's own transaction")
    expect_refused(org, lambda: org.atomic(org.post_registered, org.events, ev, "YEAR_CLOSE"), "PERIOD_END_EVENT_NOT_IN_TRANSACTION",
                   "E3 replaying the event from a later transaction")

    def register_and_post(lines):
        bad = {"fy": 2027, "kind": "adjust", "cycle": 1, "tx": org.cur_tx, "lines": lines, "entry_ids": []}
        org.events.append(bad)
        org.post_registered(org.events, bad, "YEAR_CLOSE_ADJUSTMENT")
    expect_refused(org, lambda: org.atomic(register_and_post, {"5200": 100, "2200": -50}), "UNBALANCED_ENTRY",
                   "E4 the registered poster keeps the balance control")
    expect_refused(org, lambda: org.atomic(register_and_post, {"5200": 100}), "EMPTY_ENTRY", "E5 the registered poster keeps the two-line control")
    expect_refused(org, lambda: org.atomic(register_and_post, {"9999": 100, "2200": -100}), "ACCOUNT_INVALID",
                   "E5b the registered poster keeps the account control")
    org.final_close(2027, "ctl1", "cfo1")
    org.generate_periods(2028)
    org.post(D(2028, 2, 1), {"1100": 1, "4100": -1})
    close_all(org, 2028)
    org.periods[(2028, 12)] = "permanently_closed"  # injected: a legacy permanently closed month
    expect_refused(org, lambda: org.preliminary_close(2028, "acc1", "ctl1"), "YEAR_PERIODS_PERMANENT_BEFORE_CLOSE",
                   "E6 a legacy permanently closed month blocks the close (no exception ever accepts it)")


# ===================================================================================================
def scenario_f() -> None:
    print("== F: fiscal year April-March, repeated reopen ==")
    org = simple_org(fy_start=4)
    org.generate_periods(2027)   # FY2027 = 2027-04-01 .. 2028-03-31
    check(org.fy_bounds(2027) == (D(2027, 4, 1), D(2028, 3, 31)) and org.fy_of(D(2028, 3, 15)) == 2027 and org.idx_of(D(2028, 3, 15)) == 12,
          "F1 FY2027 runs 2027-04-01..2028-03-31; March 2028 is month 12 of FY2027")
    org.post(D(2027, 6, 1), {"1100": 30_000, "4100": -30_000})
    org.post(D(2028, 2, 10), {"5200": 8_000, "1100": -8_000})
    org.post(D(2028, 3, 20), {"1100": -1, ROUND: 1})
    fe = D(2028, 3, 31)
    close_all(org, 2027)
    for cyc in (1, 2, 3):
        ev = org.preliminary_close(2027, "acc1", "ctl1")
        expected_close = 22_000 + (cyc - 1) * 500
        check(org.entries[ev["entry_ids"][0] - 1]["date"] == fe and ev["amount"] == expected_close,
              f"F2 cycle {cyc}: closing entry dated 2028-03-31, credits retained earnings {sar(expected_close)}")
        check(org.balance(RE, fe) == -(21_999 + (cyc - 1) * 500), f"F3 cycle {cyc}: retained earnings {sar(21_999 + (cyc - 1) * 500)} (rounding 0.01 included)")
        org.post_adjustment(2027, {"2200": 500, "5200": -500}, "acc2")
        org.reopen(2027, "cfo1")
        check(org.balance("4100", fe) == -30_000 and org.balance(RE, fe) == 0 and org.round_state(2027) == "reopen",
              f"F4 cycle {cyc} reopened: revenue 300.00, retained earnings 0, rounding year reopened")
    org.preliminary_close(2027, "acc1", "ctl1")
    check(org.balance(RE, fe) == -23_499, "F5 cycle 4: retained earnings 234.99 = 300.00 - 80.00 + 3 x 5.00 - 0.01")
    org.generate_periods(2028)
    tb, unclosed = org.tb_designed(D(2028, 4, 15))
    check(unclosed == 0 and tb[RE][0] == -23_499 and all(tb[a][0] == 0 for a in PNL), "F6 FY2028 opening (2028-04-15): RE 234.99, P&L 0")
    expect_refused(org, lambda: org.atomic(org.set_period_status, 2027, 12, "open", "cfo1"), "PERIOD_REOPEN_REQUIRES_YEAR_REOPEN",
                   "F7 reopening March 2028 (month 12 of FY2027) while FY2027 is closed")
    org.final_close(2027, "ctl1", "cfo1")
    org.post(D(2028, 4, 2), {"1100": 1_000, "4100": -1_000})
    close_all(org, 2028)
    org.preliminary_close(2028, "acc1", "ctl1")
    check(org.entries[-1]["date"] == D(2029, 3, 31) and org.balance(RE, D(2029, 3, 31)) == -24_499, "F8 FY2028 closes on 2029-03-31; RE 244.99")


# ===================================================================================================
def scenario_g() -> None:
    print("== G: decisions q3, q7, q9 ==")
    org = one_sale_org()
    org.sub.mfg_incomplete_before_215 = True
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1", classify={"MFG_INCOMPLETE_BEFORE_215": 10_000}),
                   "MFG_INCOMPLETE_BEFORE_215", "q3a manufacturing effect incomplete before M215, even with an owner classification")
    pv = org.preview_close(2027)
    check(pv["lines"] == {"4100": 10_000} and "MFG_INCOMPLETE_BEFORE_215" in pv["blockers"], "q3b preview still shows the closing lines and the blocker")
    trading = one_sale_org()
    trading.manufacturing = False
    trading.sub.mfg_incomplete_before_215 = True
    trading.preliminary_close(2027, "acc1", "ctl1")
    check(trading.year_state(2027) == "prelim_close", "GREEN q3c an organization without manufacturing is not affected")
    org.sub.mfg_incomplete_before_215 = False
    org.preliminary_close(2027, "acc1", "ctl1")
    check(org.year_state(2027) == "prelim_close", "GREEN q3a the same close passes once manufacturing is complete")
    org.reopen(2027, "cfo1")

    org.set_period_status(2027, 11, "open", "cfo1")
    org.post(D(2027, 11, 5), {ROUND: 2, "1100": -2})
    org.set_period_status(2027, 11, "closed", "acc1")
    org.grants["ctl1"].discard("accounting.rounding_year.close")
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "PERMISSION_DENIED:accounting.rounding_year.close",
                   "q7a year approver without the explicit rounding close key")
    org.grant("ctl1", "accounting.rounding_year.close")
    org.preliminary_close(2027, "acc1", "ctl1")
    org.grant("rop1", "accounting.year_close.reopen")
    expect_refused(org, lambda: org.reopen(2027, "rop1"), "PERMISSION_DENIED:accounting.rounding_year.reopen",
                   "q7b year reopen without the explicit rounding reopen key")
    org.grant("rop1", "accounting.rounding_year.reopen")
    org.reopen(2027, "rop1")
    check(org.year_state(2027) == "reopen" and org.round_state(2027) == "reopen", "GREEN q7 both keys present: year and rounding reopened")

    fresh = Org()
    fresh.set_fy_start(4)
    check(fresh.fy_start_month == 4, "GREEN q9a year start can change before any posted entry")
    fresh.post(D(2027, 6, 1), {"1100": 1, "4100": -1})
    expect_refused(fresh, lambda: fresh.atomic(fresh.set_fy_start, 1), "FISCAL_YEAR_START_FROZEN", "q9b year start frozen after the first posted entry")

# --- H: integration with M214 (owner review 2) --------------------------------------------------------
BALANCES = (("zero", 0), ("debit", 3), ("credit", -2))


def rounding_org(amount: int, engine: bool = True) -> Org:
    """One sale of 100.00 in 2027, plus rounding lines netting to `amount` halalas; every month closed."""
    org = simple_org()
    org.annual_engine = engine
    org.grant("rnd1", "accounting.rounding_year.close", "accounting.rounding_year.reopen")
    org.admins.add("adm1")
    org.grant("adm1", "accounting.year_close.prepare", "accounting.year_close.approve")
    org.generate_periods(2027)
    org.post(D(2027, 6, 1), {"1100": 10_000, "4100": -10_000})
    if amount:
        org.post(D(2027, 7, 1), {ROUND: amount, "1100": -amount})
    else:   # a debit and a credit that net to zero: a zero balance with movements
        org.post(D(2027, 7, 1), {ROUND: 1, "1100": -1})
        org.post(D(2027, 8, 1), {ROUND: -1, "1100": 1})
    close_all(org, 2027)
    return org


def h1_m214_alone(name: str, amt: int) -> None:
    org = rounding_org(amt, engine=False)
    org.rounding_close(2027, "rnd1")
    ev = org.round_events[-1]
    check(org.round_state(2027) == "close" and ev["amount"] == amt and bool(ev["entry_ids"]) == bool(amt)
          and org.balance(ROUND, D(2027, 12, 31)) == 0,
          f"GREEN H1 {name}: M214 alone closes the rounding year ({sar(amt)}, entry {'yes' if amt else 'none'}), balance 0")
    org.rounding_reopen(2027, "rnd1")
    check(org.round_state(2027) == "reopen" and org.balance(ROUND, D(2027, 12, 31)) == amt,
          f"GREEN H1 {name}: M214 alone reopens it without any annual engine; balance back to {sar(amt)}")


def h2_standalone_reopen(name: str, amt: int) -> None:
    old = rounding_org(amt)
    old.rev = 2
    old.preliminary_close(2027, "acc1", "ctl1")
    old.rounding_reopen(2027, "rnd1")
    check(old.year_state(2027) == "prelim_close" and old.round_state(2027) == "reopen",
          f"RED   H2 {name}: revision 2 let the rounding year reopen alone under a preliminarily closed year (the gap)")
    org = rounding_org(amt)
    org.preliminary_close(2027, "acc1", "ctl1")
    expect_refused(org, lambda: org.rounding_reopen(2027, "rnd1"), "ROUNDING_YEAR_REOPEN_REQUIRES_YEAR_REOPEN",
                   f"H2 {name}: standalone rounding reopen while the year is preliminarily closed")
    org.reopen(2027, "cfo1")
    check(org.year_state(2027) == "reopen" and org.round_state(2027) == "reopen"
          and org.balance(ROUND, D(2027, 12, 31)) == amt and org.balance(RE, D(2027, 12, 31)) == 0,
          f"GREEN H2 {name}: reopened inside the year-reopen transaction; rounding balance {sar(amt)}, retained earnings 0")
    org.preliminary_close(2027, "acc1", "ctl1")
    org.final_close(2027, "acc1", "cfo1")
    expect_refused(org, lambda: org.rounding_reopen(2027, "rnd1"), "ROUNDING_YEAR_REOPEN_REQUIRES_YEAR_REOPEN",
                   f"H2 {name}: standalone rounding reopen while the year is finally closed")


def h3_final_requires_rounding_closed(name: str, amt: int) -> None:
    old = rounding_org(amt)
    old.rev = 2
    old.preliminary_close(2027, "acc1", "ctl1")
    old.rounding_reopen(2027, "rnd1")       # the revision-2 gap leaves the rounding year open
    new = copy.deepcopy(old)                # the same state, judged by revision-3 readiness below
    new.rev = 3
    if amt == 0:
        old.final_close(2027, "acc1", "cfo1")
        check(old.year_state(2027) == "final_close" and old.round_state(2027) == "reopen",
              "RED   H3 zero: revision 2 finally closed the year with the rounding year still open (no P&L residue to catch it)")
    else:
        expect_refused(old, lambda: old.final_close(2027, "acc1", "cfo1"), "YEAR_PNL_NOT_ZERO",
                       f"H3 {name}: revision 2 caught it only through the residue {sar(amt)}")
    expect_refused(new, lambda: new.final_close(2027, "acc1", "cfo1"), "ROUNDING_YEAR_NOT_CLOSED",
                   f"H3 {name}: final readiness with the rounding year open")
    new.rounding_close(2027, "rnd1")
    new.final_close(2027, "acc1", "cfo1")
    check(new.year_state(2027) == "final_close" and new.round_state(2027) == "close",
          f"GREEN H3 {name}: final close passes once the rounding year is closed again")


def h4_q7_key(name: str, amt: int) -> None:
    old = rounding_org(amt)
    old.rev = 2
    old.rounding_close(2027, "rnd1")
    old.grants["ctl1"].discard("accounting.rounding_year.close")
    old.preliminary_close(2027, "acc1", "ctl1")
    check(old.year_state(2027) == "prelim_close",
          f"RED   H4 {name}: revision 2 let an approver without the rounding key close after an earlier rounding close")
    org = rounding_org(amt)
    org.rounding_close(2027, "rnd1")
    n_round = len(org.round_events)
    org.grants["ctl1"].discard("accounting.rounding_year.close")
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "ctl1"), "PERMISSION_DENIED:accounting.rounding_year.close",
                   f"H4 {name}: approver without the explicit rounding key, rounding year already closed")
    expect_refused(org, lambda: org.preliminary_close(2027, "acc1", "adm1"), "PERMISSION_DENIED:accounting.rounding_year.close",
                   f"H4 {name}: organization / super admin is no substitute for the explicit key")
    org.grant("ctl1", "accounting.rounding_year.close")
    org.preliminary_close(2027, "acc1", "ctl1")
    check(org.year_state(2027) == "prelim_close" and len(org.round_events) == n_round
          and org.balance(ROUND, D(2027, 12, 31)) == 0,
          f"GREEN H4 {name}: with the key the close reuses the earlier rounding close (no second rounding event)")


def scenario_h() -> None:
    print("== H: integration with M214 (owner review 2) ==")
    for name, amt in BALANCES:
        h1_m214_alone(name, amt)
        h2_standalone_reopen(name, amt)
        h3_final_requires_rounding_closed(name, amt)
        h4_q7_key(name, amt)


# --- I: the rounding-year controls of #349 Y8/Y9 (owner review 3) ----------------------------------------
def two_year_rounding_org(rev: int) -> Org:
    """2027: rounding +0.01 and -0.01 (nets to zero); 2028: rounding 0.02. All months of both years closed."""
    org = simple_org()
    org.rev = rev
    org.grant("rnd1", "accounting.rounding_year.close", "accounting.rounding_year.reopen")
    for fy in (2027, 2028):
        org.generate_periods(fy)
        org.post(D(fy, 6, 1), {"1100": 10_000, "4100": -10_000})
    org.post(D(2027, 7, 1), {ROUND: 1, "1100": -1})
    org.post(D(2027, 8, 1), {ROUND: -1, "1100": 1})
    org.post(D(2028, 7, 1), {ROUND: 2, "1100": -2})
    close_all(org, 2027)
    close_all(org, 2028)
    return org


def i1_prior_year_sequence() -> None:
    old = two_year_rounding_org(3)
    old.rounding_close(2028, "rnd1")
    check(old.round_state(2028) == "close" and old.round_state(2027) == "open",
          "RED   I1 revision 3 closed 2028 while 2027 (movements netting to zero) was still open")
    org = two_year_rounding_org(4)
    expect_refused(org, lambda: org.rounding_close(2028, "rnd1"), "ROUNDING_PRIOR_YEAR_NOT_CLOSED",
                   "I1 close 2028 before 2027, whose rounding movements net to zero")
    org.rounding_close(2027, "rnd1")
    check(org.round_events[-1]["amount"] == 0 and not org.round_events[-1]["entry_ids"],
          "GREEN I1 2027 closes first: amount 0.00, event without entry")
    org.rounding_close(2028, "rnd1")
    check(org.round_state(2028) == "close" and org.round_events[-1]["amount"] == 2,
          "GREEN I1 then 2028 closes with its own 0.02")


def i2_year_reopen_next_rounding_closed() -> None:
    old = two_year_rounding_org(3)
    old.preliminary_close(2027, "acc1", "ctl1")
    old.rounding_close(2028, "rnd1")
    old.reopen(2027, "cfo1")
    check(old.year_state(2027) == "reopen" and old.round_state(2027) == "reopen" and old.round_state(2028) == "close",
          "RED   I2 revision 3 reopened 2027 and its rounding year under a closed 2028 rounding year")
    org = two_year_rounding_org(4)
    org.preliminary_close(2027, "acc1", "ctl1")
    org.rounding_close(2028, "rnd1")
    n_ev, n_entries = len(org.events), len(org.entries)
    expect_refused(org, lambda: org.reopen(2027, "cfo1"), "ROUNDING_NEXT_YEAR_CLOSED",
                   "I2 year reopen of 2027 while the 2028 rounding year is closed (whole transaction)")
    check(org.year_state(2027) == "prelim_close" and len(org.events) == n_ev and len(org.entries) == n_entries,
          "I2 rollback: no year reopen event, no reversing entry, 2027 still preliminarily closed")
    alone = two_year_rounding_org(4)
    alone.annual_engine = False
    alone.rounding_close(2027, "rnd1")
    alone.rounding_close(2028, "rnd1")
    expect_refused(alone, lambda: alone.rounding_reopen(2027, "rnd1"), "ROUNDING_NEXT_YEAR_CLOSED",
                   "I2 M214 alone: direct rounding reopen of 2027 while 2028 is closed")
    org.rounding_reopen(2028, "rnd1")
    org.reopen(2027, "cfo1")
    check(org.year_state(2027) == "reopen" and org.round_state(2027) == "reopen",
          "GREEN I2 after reopening the 2028 rounding year (newest first), the 2027 year reopens")


def i3_period_missing() -> None:
    old = two_year_rounding_org(3)
    del old.periods[(2027, 5)]
    old.rounding_close(2027, "rnd1")
    check(old.round_state(2027) == "close", "RED   I3 revision 3 closed 2027 with May 2027 missing")
    org = two_year_rounding_org(4)
    del org.periods[(2027, 5)]
    expect_refused(org, lambda: org.rounding_close(2027, "rnd1"), "ROUNDING_YEAR_PERIODS_MISSING",
                   "I3 close with a missing period")
    org.generate_periods(2027)
    org.set_period_status(2027, 5, "closed", "acc1")
    org.rounding_close(2027, "rnd1")
    check(org.round_state(2027) == "close", "GREEN I3 closes once the period exists and is closed")


def i4_period_permanent(name: str, amt: int) -> None:
    def build(rev: int) -> Org:
        org = rounding_org(amt)
        org.rev = rev
        org.periods[(2027, 3)] = "permanently_closed"   # legacy month, as found on an environment (#350 §3.8)
        return org
    old = build(3)
    old.rounding_close(2027, "rnd1")
    check(old.round_state(2027) == "close",
          f"RED   I4 {name}: revision 3 closed with March permanently_closed (the poster checks only the year-end month)")
    org = build(4)
    expect_refused(org, lambda: org.rounding_close(2027, "rnd1"), "ROUNDING_YEAR_PERIOD_PERMANENT",
                   f"I4 {name}: close with a permanently closed month")
    control = rounding_org(amt)
    control.rounding_close(2027, "rnd1")
    check(control.round_state(2027) == "close",
          f"GREEN I4 {name}: the identical year without the permanently closed month closes (the month itself is never reopened)")


def scenario_i() -> None:
    print("== I: rounding-year controls of #349 Y8/Y9 (owner review 3) ==")
    i1_prior_year_sequence()
    i2_year_reopen_next_rounding_closed()
    i3_period_missing()
    for name, amt in (("zero", 0), ("debit", 3)):
        i4_period_permanent(name, amt)


# --- J: previous rounding accounts checked before the months close (owner review 4, 2026-12-07) -----------
A_OLD, B_NEW = ROUND, "5901"


def moved_rounding_org(rev: int, close_upto: int = 0) -> Org:
    """2027: a sale of 100.00; rounding 0.01 on A (5900) in March; the ROUNDING_DIFFERENCE mapping moves to
    B (5901) in May; rounding 0.02 on B in July. Months 1..close_upto closed (A is still the mapping then)."""
    org = simple_org()
    org.rev = rev
    org.grant("rnd1", "accounting.rounding_year.close", "accounting.rounding_year.reopen")
    org.generate_periods(2027)
    org.post(D(2027, 2, 1), {"1100": 10_000, "4100": -10_000})
    org.post(D(2027, 3, 10), {A_OLD: 1, "1100": -1})
    for i in range(1, close_upto + 1):
        org.set_period_status(2027, i, "closed", "acc1")
    org.remap_rounding(B_NEW)
    org.post(D(2027, 7, 10), {B_NEW: 2, "1100": -2})
    return org


def j1_trapped_after_months_closed() -> None:
    old = moved_rounding_org(4)
    close_all(old, 2027)
    fs, fe = old.fy_bounds(2027)
    check(all(old.periods[(2027, i)] == "closed" for i in range(1, 13)) and old.balance(A_OLD, fe, fs) == 1,
          "RED   J1 revision 4 closed all twelve months with 0.01 still on the previous rounding account A")
    old.rev = 5   # the same state under the M214 rounding-close rules (#349 ccbc874c)
    expect_refused(old, lambda: old.rounding_close(2027, "rnd1"), "ROUNDING_YEAR_BALANCE_ON_OTHER_ACCOUNT:5900",
                   "J1 rounding close of B with 0.01 left on A (M214 rule)")
    expect_refused(old, lambda: old.post(D(2027, 12, 31), {B_NEW: 1, A_OLD: -1}), "PERIOD_CLOSED",
                   "J1 ... and the reclassification A -> B no longer fits: every month is closed (needs a month reopen)")
    check("ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:5900" in old.readiness(2027, "prelim"),
          "J1 readiness (revision 5) reports ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:5900 as a blocker")


def j2_checked_before_month_close() -> None:
    org = moved_rounding_org(5, close_upto=4)
    check(all(org.periods[(2027, i)] == "closed" for i in range(1, 5)),
          "GREEN J2 January-April close while A is the active mapping (no previous account yet)")
    expect_refused(org, lambda: org.set_period_status(2027, 5, "closed", "acc1"),
                   "ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:5900", "J2 close May with 0.01 on the previous account A")
    org.post(D(2027, 5, 31), {B_NEW: 1, A_OLD: -1})   # an ordinary reclassification while May is open
    close_all(org, 2027)
    org.rounding_close(2027, "rnd1")
    fs, fe = org.fy_bounds(2027)
    check(org.round_events[-1]["amount"] == 3 and org.balance(A_OLD, fe, fs) == 0 and org.balance(B_NEW, fe) == 0,
          "GREEN J2 after the reclass every month closes; the rounding year closes B with 0.03; A and B at zero")
    org.preliminary_close(2027, "acc1", "ctl1")
    ev = org.events[-1]
    check(A_OLD not in ev["lines"] and B_NEW not in ev["lines"] and org.balance(RE, fe) == -9_997
          and all(org.balance(a, fe, fs) == 0 for a in PNL),
          "GREEN J2 the year close leaves both rounding accounts to M214; retained earnings credit 99.97")


def j3_mapping_deactivated() -> None:
    org = moved_rounding_org(5, close_upto=4)
    org.post(D(2027, 5, 31), {B_NEW: 1, A_OLD: -1})
    org.remap_rounding(None)          # ROUNDING_DIFFERENCE deactivated with 0.03 posted on B
    expect_refused(org, lambda: org.set_period_status(2027, 5, "closed", "acc1"),
                   "ROUNDING_PREVIOUS_ACCOUNT_BALANCE_NONZERO:5901", "J3 close May with the mapping deactivated over 0.03 on B")
    org.periods.update({(2027, i): "closed" for i in range(5, 13)})   # months closed by an earlier path
    expect_refused(org, lambda: org.rounding_close(2027, "rnd1"), "ROUNDING_DIFFERENCE_MAPPING_MISSING",
                   "J3 rounding close without an active mapping: refused, no false zero close")
    org.remap_rounding(B_NEW)
    org.rounding_close(2027, "rnd1")
    check(org.round_state(2027) == "close" and org.round_events[-1]["amount"] == 3,
          "GREEN J3 mapping active again: the close records 0.03, not zero")


def j4_previous_account_netting_zero() -> None:
    org = moved_rounding_org(5, close_upto=4)
    org.post(D(2027, 5, 20), {A_OLD: -1, "1100": 1})   # A's year movements now net to zero
    close_all(org, 2027)
    org.rounding_close(2027, "rnd1")
    check(all(org.periods[(2027, i)] == "closed" for i in range(1, 13)) and org.round_events[-1]["amount"] == 2,
          "GREEN J4 a previous account whose year movements net to zero does not block the months; B closes 0.02")


def scenario_j() -> None:
    print("== J: previous rounding accounts before the months close (owner review 4) ==")
    j1_trapped_after_months_closed()
    j2_checked_before_month_close()
    j3_mapping_deactivated()
    j4_previous_account_netting_zero()


def main() -> None:
    scenario_a()
    scenario_b()
    scenario_c()
    scenario_d()
    scenario_e()
    scenario_f()
    scenario_g()
    scenario_h()
    scenario_i()
    scenario_j()
    print(f"\nALL CHECKS PASSED ({CHECKS[0]} checks, revision 5)")


if __name__ == "__main__":
    main()
