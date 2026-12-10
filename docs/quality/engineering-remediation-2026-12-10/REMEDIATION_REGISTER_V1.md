# Wardah Engineering Remediation Register V1

**Reference:** `9a58439897c29c0818687c77b06131813eda08f7` · **Date:** 2026-12-10 · **Status:** proposed, all packages open; no implementation approval implied.

Priority is a proposed risk/dependency ordering, not a new GitHub issue or assignment. Existing issues are references, not assertions of complete coverage. See the [controlling review](reports/03-muse-final-review-with-addendum.ar.md) sections 6–10 and correction addendum, and the [original finding log](reports/01-muse-engineering-review.ar.md). The report's issue inventory was limited to open issues, with some title-only review.

| ID | Priority | Package / source findings | Existing issue references | Dependencies / gate | Closure evidence (required, not yet produced) |
|---|---|---|---|---|---|
| WR-001 | P0 | Canonical selected organization, remove fixed fallback; I1–I4 | #222, #357 (partial) | WR-004/005 for runtime proof | Real service paths use one validated selected org; no fallback or user-metadata authority; A/B switching, disabled/no membership, in-flight operations, negative cross-org tests; no blanket JS deletion |
| WR-002 | P0 | Membership, invitations, provisioning and RBAC boundaries; W4/W5 | #167, #169, #247, #252 | WR-001, WR-005 | Reject unauthorized membership/admin insertion; approved provisioning atomic/replay-safe; last-admin invariant; explicit permission and grant tests; dynamic writer guard negative controls |
| WR-003 | P0 | Audit provenance; AUD-171-01 | #171 | WR-001/005 | Ordinary client cannot forge trusted audit; legitimate server event succeeds; provenance and append-only tests, current authorized policy/grant evidence |
| WR-004 | P1 | Fresh DB transaction ownership and fail-fast; FRESH-01 | No known direct owner in supplied review | WR-005 for execution | 190–194 self-owned; 195–215 runner-owned; explicit future migration ownership rule; injected mid-migration failure rolls back; later files NOT_RUN; clean chain 26/26; 170/184 and affected regression |
| WR-005 | P1 | Isolated execution handoff; HANDOFF-ENV-01 | Process gate, not product issue | Before any execution | Disposable environment with no host credentials or hosted network access; allowlisted local endpoint, synthetic fixtures, contamination rejected before connection; record tool versions and baseline hashes |
| WR-006 | P1 | Remove regression exception; REG-215-01 | #354; separate trigger exception remains | WR-004/005 | Conditional FG-rule fixtures; no p2_patch; passes on 214 and unmodified 215; separately inventory and resolve/approve three-trigger exception, do not claim full coverage prematurely |
| WR-007 | P1 | Regression coverage for later migrations; T1 | #247, #351, #354 (partial) | WR-004/005 | Later SQL changes trigger 170/184 and critical contract suites; verify required checks where authorized; negative controls; no skip-based green for mandatory acceptance |
| WR-008 | P1 | T10-b inventory/GL cutover; C2, W2/W6/W9 dependencies | #354 related, not owner; no direct owner known | WR-001/002/003, WR-004–007, relevant WR-010, WR-015 decisions | Convert five writers, resolve transfers/side paths, replace legacy posting in p2, keep none behavior, catalog detector, one atomic cutover with exact reconciliations, concurrency/replay/rollback tests |
| WR-009 | P1 | Manufacturing UI integration M206–215; C1/C4 | #230, #260, #234, #288 (partial) | WR-001, WR-008, relevant WR-010 | UI-only full cycle, authorized org, no retired completion/backflush, no duplicate movements/postings, stage WIP/control reconciliation and correct status |
| WR-010 | P2 | Atomic financial, inventory and manufacturing writes; W1–W3, W6–W10 | #155, #153, #259, #158, #278, #154, #230, #229, #156, #222, #234, #260 (partial) | WR-001/002; elevate T10-b prerequisites ahead of WR-008 | Sales header/lines/journal all-or-none; adjustment draft/cancel and BOM state/version guards; WIP/MES/HR/transfer/reservation atomicity; idempotency and cross-org rejection; retire unsafe fallback paths |
| WR-011 | P2 | Integrated E2E, fiscal closure, restore, coverage; T2/T3 | #268, #275, #351, #354 (partial) | Establish tests early; full cycle requires WR-008/009 | No silent skip for mandatory flows; synthetic end-to-end receipts/issues/conversion/FG/GL, period controls, restore into disposable DB, accounting-risk coverage ratchet |
| WR-012 | P3 | Classify code before architecture cleanup; A1/A2, remaining I3/I4 | #287, #290, #288, #155, #234, #357 | WR-001; do not re-enable latent writers | Reachability and reference classification; preserve accounting oracle/evidence; explicit import/runtime resolution; remove only verified dead code; build/typecheck/regression after each small change |
| WR-013 | P3 | Supply chain/dependencies; D1–D3 | #247, #252, #358 (partial) | WR-005; safety-critical prerequisites promoted | Pinned actions/tools/dependencies; explicit least privilege; declare actually required dependencies; reassess xlsx export-only risk; clean build and tests; no credentials in artifacts |
| WR-014 | P4 | Readiness docs, reproducible setup and release; C6 | #287, #288 (partial) | All release-critical gates | README matches proven scope and evidence; working setup links; versioned release only after owner GO |
| WR-015 | OWNER | Explicit accounting/scope decisions; C3/C5 | #230, #260, #288 (partial) | Before affected WR-008/009 contracts | Preserve D1=2 non-blocking warning; inspection point and cost allocation fixed before C3 figures; FIFO/salvage/reopen safe refusal unless separately approved; approve transfer/cutover treatment and other unresolved accounting decisions |

## Issue reconciliation / no duplicate work

- Use #357 for its existing inventory-valuation and JS/TS scope; create/expand an umbrella only after owner approval for I1/I2 and live consumers, rather than duplicate #357. Link #222, #167, #169, #171 as applicable.
- #358 is cross-platform tooling, not identity. Draft PR #359 is ProcessStage error text, not live cycle progress.
- #354 owns FG fixture exception removal, not the separate three-trigger exception.
- FRESH-01 and T10-b are proposed distinct work packages. Confirm current open/closed issues and other agent branches before creating or assigning any issue.
- C5 is an owner decision, not an instruction to convert a warning into a blocker. D1 accounting decision is distinct from dependency finding D1.
- All entries remain OPEN / runtime evidence NOT RUN or BLOCKED. Do not close by merge alone.

## Priority discipline

P0 is risk to organization/data integrity, not proof of an active production exploit. P1 is critical verification or manufacturing release dependency. P2–P4 are ordered by risk and can be promoted if they block P0/P1. Work on a branch, with small reviewable Draft PRs, never directly on main or hosted databases without explicit authorization.

## Independent corroboration addendum (2026-12-10)

See [reconciliation](WATEEN_CORROBORATION_RECONCILIATION.md) for evidence and qualifications. No new WR IDs or closure decisions. WR-001 includes CACHE-ORG-01 (two work-center hooks share one key but differ in org source), the UI/service/database identity contract, and all 72 reported non-test references by fix or explicit containment, not a claim of 72 runtime consumers. WR-003 includes effective final-schema policy/grant verification and audit provenance. WR-010 distinguishes stock fail-closed from configurable credit fail-open; preserve owner credit policy. WR-007 retains the verified narrow 170/184 paths while the aggregate workflow subset count is reconciled. All priorities and gates unchanged. Actual hosted organization UUID is unverified; no hosted access authorized.

## Claude review — proposed V2 overlay

Read [Claude reconciliation](CLAUDE_REVIEW_RECONCILIATION.md) before assigning any work. It supersedes conflicting scope/ordering in this historical V1 proposal, without closing a finding or changing owner-approved contracts. WR-008 belongs to existing #356; WR-009 begins with 195–198 lifecycle; WR-003 expands to privilege review; WR-011 includes financial statements and q9/#350; WR-016 is a proposed environmental gate. Single-factory pilot deferrals need explicit scope/containment approval. No new implementation or issue authorized.
