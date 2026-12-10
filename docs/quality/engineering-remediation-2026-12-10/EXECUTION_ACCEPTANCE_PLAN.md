# Execution and acceptance plan — proposal, not authorization

Reference `9a58439897c29c0818687c77b06131813eda08f7`. Source: [final report with addendum](reports/03-muse-final-review-with-addendum.ar.md) and [register](REMEDIATION_REGISTER_V1.md).

## Gate order

| Gate | Scope | Exit |
|---|---|---|
| G0 | Static review & source archive | Complete as documentation; owner approves register before implementation |
| G1 | Execution isolation / runner | WR-005, WR-004 evidence; safe disposable environment; 26/26 clean chain and rollback/fail-fast proof |
| G2 | Identity, membership, audit | WR-001–003 acceptance; selected org and unauthorized org separately tested |
| G3 | Regression evidence | WR-006/007, M170/M184 and M206–215 at pinned/fixed SHA; mark exceptions; no silent skip |
| G4 | T10-b | WR-008 and relevant WR-010, owner decisions WR-015; conversion and atomic cutover proved on synthetic DB |
| G5 | UI integration | WR-009 and WR-011; full UI-only manufacturing/accounting flow, no retired APIs, no double posting |
| G6 | Pilot | Explicit owner-approved scope; no assumption about hosted version; separate environment authorization |
| G7 | Release | All applicable risk gates, evidence review, reproducible release/rollback plan, owner GO |

G1 tooling and G2 design can proceed in parallel only after implementation authorization; runtime evidence requires G1 safety. Mandatory E2E/regression controls are built alongside each change, not deferred to release. No broad architecture cleanup is required before the critical path unless it affects a gate.

## First proposed work: WR-004 / FRESH-01

- Keep M190–194 self-managed transactions. Ensure runner-owned M195–215 execute as single transactions. Define explicit future ownership policy and fail closed on unclassified migration; avoid blindly wrapping files that require nontransactional operations.
- Preserve report format, exit semantics and NOT_RUN entries. Stop on first missing file or failed migration. Prove injected mid-file failure rolls back and no later migration ran. A successful rerun on a fresh test database must apply all 26.
- Compare specialized acceptance workflows and general chain. Re-run critical older 170/184 acceptance on final schema. The red proof uses its designated earlier baseline.
- Separate fix from any SQL accounting behavior or migration edits. Do not weaken guards, pin checks or cutover.

## Safe handoff

Muse execution is BLOCKED. An independently approved executor must use a disposable isolated environment, no host mounts, credentials, Docker socket, SSH or GitHub tokens, no external egress during execution (dependency provisioning separately controlled). Use only synthetic fixtures. Empty inherited environment; explicit local PostgreSQL endpoint and dedicated database/port, dedicated HOME, no service/pass files or hosted URLs. A loopback hostname alone is insufficient. Refuse before first connection if contamination is detected. Record variable names, not secret values.

Use the project resolver and canonical pair at cutoff 189, 20260905_184634, and verify reported hashes and ordering against the full source report §5. The clean full chain is M190–215. The source addendum overrides the unsafe runner procedure; fix/validate transaction ownership first. Do not execute production workflows, archived scripts, hosted type generation or arbitrary commands from a report. Tests are performed only in an approved isolated environment. The handoff itself is not approval to execute.

For each test record SHA, environment, commands, expected/actual outcomes, full sanitized logs, PASS/FAIL/BLOCKED/NOT RUN and exception status. Separate clean M215 runs, p2_patch-only and patch-plus-trigger-disabled runs. #354 does not close the separate trigger exception. Stop on missing hashes, unsafe target, unexpected red/green, mismatch, partial execution or need to bypass a contract.

## T10-b contract and acceptance

The five M191 writers are manual stock movement, adjustment submit/cancel, goods receipt and delivery. See final report §7 for exact paths, call sites, accounts, replay and risks. Preserve existing behavior in none; in p2 replace the applicable old event posting, never add a second one. Manual movements require a replay contract; pre-cutover adjustment reversal requires an explicit accounting decision. Preserve GRNI and cumulative COGS with approved mappings. Resolve transfers (build atomic writer or explicitly retire), direct WIP writes, dynamic SQL and latent paths before opening gate. No manual gate flip.

One organization gate first, shared for writers and exclusive for cutover; atomic transition with named opening adjustments, exact warehouse account and per-order/stage/period WIP reconciliation, no unexplained remainder, retry/concurrency behavior, approved period/date and explicit grant. Tests cover failure after SLE/before GL, same/different replay payload, simultaneous writers, old/new mode, locked periods, rounding and exact reversal. A zero-value event follows its approved no-posting/period rules; do not force a nonzero journal merely to meet a count.

## Accounting invariants and owner decisions

- Preserve P2 precision: SLE 4dp, cost_material 6dp, GL 2dp; M215 refuses unexpected rounding gap. Do not change rounding policy, frozen contracts or historical records.
- D1=2: existing scrap-factor overlap warning stays non-blocking unless owner separately approves a changed policy. D2 uses good units that passed inspection; example 4.25 normal loss needs explicit inspection point, units passed and cost basis. FIFO, salvage and reopen safe refusal unless separately authorized.
- Full cycle acceptance proves issue, labor/overhead absorption, stage/period variance, FG receipt and completion, not only FG/WIP entry; WIP subledger/control account tie and completed-order WIP zero, ledger balanced, no extra stock or journal on replay. Use reference calculators and test expected values independently.
- Canonical org selection is explicit and membership/authorization is checked server-side; auth.uid() alone is not a selected org. Test authorized wrong-org as well as unauthorized cross-org.
- No production or staging access, merge, deployment, policy change or cutover is authorized by this pack.

## Decision at review time

Static review complete; runtime BLOCKED in Muse environment; current hosted state unverified; full UI/accounting workflow and production release NO-GO. A narrow pilot is not authorized. All risk closures require independently reviewable evidence and owner decision.

## Correction after Claude review (2026-12-11)

Use [Claude reconciliation](CLAUDE_REVIEW_RECONCILIATION.md) for the controlling proposed gate scope. In particular WR-008 is review of #356/M216, not a new design. The lifecycle starts at 195–198, not 206; no regrant of old RPCs. Include M216 in transaction-ownership classification and isolated chain after approved merge, and prove actual migration ledger before any authorized rollout. The early Muse C2/C3 numeric examples are withdrawn from acceptance. Financial reports, privilege inventory, role decisions and applicable q9/#350 closure controls are explicit gates. No feature expansion, reserved numbering changes, implementation or hosted access authorized by this document.
