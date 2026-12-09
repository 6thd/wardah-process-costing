# Wardah Process Costing — Project Manifest

**آخر تحديث موثق:** 2026-09-05
**Repository:** `6thd/wardah-process-costing`  
**Supabase project:** `uutfztmqvajmsxnrqeiv`

## القاعدة الذهبية

لا تحذف جدولًا أو عمودًا أو migration أو Baseline أو بيانات تاريخية لمعالجة مشكلة. فضّل دائمًا:

- additive migrations.
- `CREATE OR REPLACE FUNCTION`.
- أعمدة nullable للمواءمة.
- RPC ذرية وFail-closed.
- عكس قانوني موثق بدل تعديل أو حذف التاريخ.

أي تغيير Production يمر عبر PR وCI وrunbook واختبارات قبل/بعد التطبيق.

## Stack

React 18 + TypeScript + Vite، shadcn/ui + Tailwind، Zustand + TanStack Query، Supabase/PostgreSQL 17، Vitest + Playwright، GitHub Actions، ونشر خارجي عبر Vercel/Netlify.

## افصل حالات قاعدة البيانات

1. **Repository latest migration:** أعلى ملف مرقم في `sql/migrations/`.
2. **Fresh DB:** Baseline + migrations الأحدث من cutoff.
3. **Production:** سجل `supabase_migrations.schema_migrations`.

<!-- DATABASE_STATE_START -->
الحالة الحية الموثقة بعد Baseline المولد في 2026-09-05:

- Baseline الحالي: `000_schema_baseline_20260905_184634.sql`, cutoff 189.
- Production: مطبقة حتى 189 (`189_hr_read_rbac_alignment`).
- Repository: أعلى migration مرقمة هي 189.
- Fresh DB: لا توجد migrations معلقة بعد cutoff عند لحظة التوليد.
- لا تعدّ أي migration مطبقة حيًا لمجرد نجاح Fresh DB؛ سجل Production هو المرجع.
<!-- DATABASE_STATE_END -->

الكتلة أعلاه مملوكة بالكامل لـ`scripts/ci/update_baseline_docs.py` وتُستبدل عند كل
توليد Baseline. أي تحقق أو فجوة لاحقة للّقطة يجب أن تُسجّل في المراجع خارج الماركرين
حتى لا يمحوها التشغيل التالي بصمت.

> **Post-snapshot repository reconciliation — 2026-09-26 (updated after the PR #258 merge):** the generated block above is intentionally left byte-owned by `scripts/ci/update_baseline_docs.py` and remains a 2026-09-05 live-state snapshot. Current `main@3c43f3d460ce499bab29dd78e1355ca645dd9a06` contains repository Migrations 190 (`190_material_consumption_authorization_boundary.sql`) and **191** (`191_f2_stock_write_concurrency_closure.sql`, merged via PR #241; PR #246 was merged into the #241 branch first). PR #258 is also merged; its independently reviewed M191 §8 pre-Production performance characterization is technically complete. Do **not** infer that Production is at 190 or 191 from repository presence, and do not hand-edit the generated block to say so. **Operational precondition for M191:** 190 must be present exactly once in the live ledger with its postflight passing; M191 is never applied first; apply only the migrations the live ledger is missing. Repository closure of #258 does not authorize Production/Staging rollout. Staging trust is **UNVERIFIED / REBUILD RECOMMENDED**. Use `docs/architecture/CURRENT_STABILIZATION_20260925.md` for the repository/workflow restart point, `docs/architecture/MANUFACTURING_INVENTORY_RECONCILIATION_20260925.md` for the manufacturing/inventory findings (#229/#230/#234/#259/#260), and a fresh live ledger/readback for any Production claim.

> **Live Production update — 2026-09-27 (outside generated DATABASE_STATE markers; supersedes the 2026-09-26 note for current Production status):** M190 was applied once to project `uutfztmqvajmsxnrqeiv` under ledger version `20260927082227`, from the canonical `main@dd04bc30` file (SHA-256 `0fa01345…ba2f`). An executor-run read-only Production readback on 2026-09-27, later independently rechecked by a read-only reviewer, confirmed the exact permission, the retired backflush boundary, removal of the automatic trigger, tightened table policy/grants, zero active SLE rows and zero stock-balance mismatches. M191 remains **unapplied** to Production. The cutoff-189 generated block above is a historical snapshot until baseline regeneration. See [M190 Production application and readback](docs/db/M190_PRODUCTION_APPLICATION_20260927.md) for the evidence boundary and outstanding M191 gates.

> **Live Production update at M191 application — 2026-09-28 (outside generated DATABASE_STATE markers; superseded for current Production status by the M192 note below):** M191 was applied **once** to `uutfztmqvajmsxnrqeiv` under ledger version `20260928074428` from the canonical `main@76689dc` file (SHA-256 `637a81ca…3f40`). Executor-run read-only Production postflight confirmed its new restricted stock-lock helper, preserved ACLs for the 12 replaced functions, zero product/bin projection mismatches and zero `validate_stock_balance` rows. The owner/local agent reported a full restore of a private **post-M190/pre-M191** archive on a compatible Supabase PostgreSQL 17.6 image; the private archive/logs were not inspected here. **M192 had not been applied at this M191 snapshot.** See [M191 Production application and readback](docs/db/M191_PRODUCTION_APPLICATION_20260928.md) for evidence limits and the separate M192 decision.

> **Live Production update — 2026-09-28, 11:11:41 UTC (outside generated DATABASE_STATE markers; supersedes the earlier 2026-09-28 M191 status note; superseded for current Production status by the M194 note below):** M192 was applied once to Production `uutfztmqvajmsxnrqeiv` as `192_material_consumption_retry_and_policy`, ledger version `20260928111141`. The executor submitted the exact `main@76689dc` file (SHA-256 `d0068597…77b8653`), received `success=true`, and independently read back the ledger, catalog, privileges and stock/projection invariants. M190 and M191 remain present once each. The historical M191 note above describes the earlier state; Staging was not changed. The employee UI and live user-session behavior remain unverified; #229, #230, #154 and #170 remain open. See [M192 Production application and readback](docs/db/M192_PRODUCTION_APPLICATION_20260928.md) for details and limits.

> **Live Production update — 2026-09-29 (outside generated DATABASE_STATE markers; M193):** `193_posted_material_history_delete_guard` was applied once to `uutfztmqvajmsxnrqeiv`, ledger version `20260929070702`, from `main@f5d6d837` (SHA-256 `ac7b824e…7943`). Executor SELECT-only readback confirmed the three DELETE guards, eight TRUNCATE guards and closed client DELETE/TRUNCATE grants; no live DELETE/TRUNCATE or ordinary-user test was run. See [M193 Production application and readback](docs/db/M193_PRODUCTION_APPLICATION_20260929.md).

> **Live Production update — 2026-09-30, 07:37:11 UTC (outside generated DATABASE_STATE markers; supersedes the earlier notes above for current Production status):** M194 `194_stage_wip_posted_cost_boundary` was applied once to `uutfztmqvajmsxnrqeiv`, ledger version `20260930073711`, from `main@145b536` (PR #284; SHA-256 `c32918e3…f1df`). The ledger shows M190–M194 once each and the stored SQL hashes match the canonical files. Executor read-only postflight confirmed the stage-WIP write guard, the close RPC and preserved M192/M193 guards and grants, with unchanged business rows and zero stock/tenant drift; Vercel production deployment for that commit is `READY`. The owner/local agent's backup, restore and rehearsal report was not inspected here. **Not verified live:** an ordinary-user WIP close, material issue, browser session or concurrency test. The M192 event hold and employee-UI restriction remain; #229, #230, #260, #154 and #170 remain open, and #278 awaits independent review of the application record. See [M194 Production application and readback](docs/db/M194_PRODUCTION_APPLICATION_20260930.md).

> **Live Production update — 2026-10-21 (outside generated DATABASE_STATE markers; supersedes the M194 note above; status as of 2026-10-21):** M195–M203 were applied once each to `uutfztmqvajmsxnrqeiv` from the exact `main@034aad39` bytes (PR #318), with the scoped CRLF script between 201 and 202 (`PRE_M202_CRLF_REPLACED`, no ledger row). Ledger versions: 195 `20261021110437`, 196 `20261021110625`, 197 `20261021110723`, 198 `20261021110816`, 199 `20261021110932`, 200 `20261021111047`, 201 `20261021111156`, 202 `20261021111813`, 203 `20261021111915`; the ledger had 96 rows after this window and every stored statement equals its file. Every pre-registered per-step check passed (ledger, catalog signature against the pre-built expected state, data invariants, QC/role/lock-function checks) and the owner closed the application phase after an independent read-only review. **Not established:** atomicity under connection loss/timeouts, and restore of the hosted project (B0/B1 were restored only locally). **Still in force:** the G9 containment of 195 (MO/WO/reservation maintenance via legacy functions and direct writes revoked for client roles), the writer/user holds, and the M192 event hold; no client was deployed in this window. Later Production changes (M204 on 2026-10-26) are recorded separately. Descriptions written before this date that call 195–203 "repository only / not applied" are historical. See [M195–M203 Production application](docs/db/M195_M203_PRODUCTION_APPLICATION_20261021.md).

استثناءات سجل Production التاريخية محفوظة دون تعديل في:
`sql/migrations/migration_ledger_exceptions.json`:

- 101 و102 طُبقتا مرتين بإصدارات زمنية محددة؛ أي تكرار إضافي يفشل التدقيق.
- سجل 121 يحمل الاسم التاريخي `fail_closed_tenant_isolation` ويطابق قانونيًا الملف `121_fail_closed_tenant_isolation.sql`.
- سجل 163 يحمل الاسم التاريخي `payment_voucher_guarded_draft_inserts` (version `20260731102524`) ويطابق قانونيًا الملف `163_payment_voucher_atomic_draft_creation.sql`. **ظل هذا الاستثناء غير معلن حتى 2026-08-09، فكان `Audit Production Migration Ledger` يفشل مغلقًا في كل تشغيل** برسالة `has no exact repository file … and no documented alias`. الصفّ الحي لم يُمسّ.

المراجع:

- `sql/migrations/STATUS_122_124.md` — اسم تاريخي، والمحتوى ممتد حتى 127.
- `docs/db/INTEGRITY_HARDENING_122_124_RUNBOOK.md`
- `docs/db/INTEGRITY_HARDENING_125_127_ADDENDUM.md`
- `docs/db/BASELINE_PRODUCTION_CUTOFF_POLICY.md`
- `docs/db/UOM_PARTIAL_RECEIPT_148_RUNBOOK.md` — 148: الاستلام الجزئي وبوابة
  اعتماد أمر الشراء وعقد الكميات حسب الجودة. يتضمن **ترتيب النشر الإلزامي حين
  تقترن migration بواجهة خلف علم مفعّل**.
- `docs/db/AP_THREE_WAY_MATCH_149_152_RUNBOOK.md` — 149–152: المطابقة الثلاثية،
  idempotency، hardening أمني، وترتيب تطبيق Production الإلزامي
  `149 → 150 → 151 → 152` مع فحوص قبل/بعد التطبيق.
- `docs/db/VOUCHER_RESET_166_RUNBOOK.md`، `docs/db/VOUCHER_ALLOCATION_167_RUNBOOK.md`،
  `docs/db/VOUCHER_ATOMIC_LIFECYCLE_168_RUNBOOK.md` — 166–168: انتقال دورة سندات
  القبض والصرف إلى RPCs ذرية (Create/Edit/Post/Reset/Cancel).
- `docs/db/VOUCHER_WRITE_CLOSURE_169_RUNBOOK.md` — 169: إغلاق سطح الكتابة المؤقت
  على رؤوس السندات وأسطر التخصيص وحقول الدفع المشتقة عبر حارس مزدوج (مالك RPC
  موثوق + GUC محلي للمعاملة معًا، لا GUC وحده).
- `docs/db/PERMISSION_HARDENING_170_173_CHAIN.md` — **170–173 مجتمعة**: العرض
  المركّب لسلسلة عزل المستأجرين وتشديد `has_permission()`. ثلاث migrations تستبدل
  **الدالة نفسها**، فالعقد الحي هو اتحادها لا آخرها؛ اقرأ هذا الملف قبل أي تعديل
  لاحق على `has_permission`. يتضمن الحالة الحية المتحقَّقة، وما لم تغيّره السلسلة
  عمدًا (تجاوز org admin — Issue #93).
- `docs/db/SENSITIVE_PERMISSIONS_174_RUNBOOK.md` — 174: فئة الصلاحيات الحساسة عبر
  مصنّف مركزي، وتضييق تجاوز org admin، وRPCs ذرية لإدارة الأدوار والتعيينات مع
  `rpc_permission_snapshot` مصدرًا وحيدًا لقرارات الواجهة. يتضمن **المعاملة التشغيلية
  الإلزامية قبل التطبيق** وترتيب Production السباعي.
- `docs/db/TENANT_ISOLATION_170_RUNBOOK.md`، `docs/db/AI_USAGE_DAILY_171_RUNBOOK.md`،
  `docs/db/HAS_PERMISSION_172_RUNBOOK.md`، `docs/db/HAS_PERMISSION_173_RUNBOOK.md`
  — تفصيل كل migration على حدة.
- `docs/db/RBAC_CONSUMER_175_RUNBOOK.md` — **Migration 175 (مطبّقة على Production،
  تحقق `20260811132302`)**: لا تسحب منح الجداول، لكنها ترفض تعيين دور بلا
  عضوية نشطة عند حدّ قاعدة البيانات، وتغلق سباق آخر مسؤول بقفل مشترك على صف
  المؤسسة. تضيف `rpc_remove_org_member` الذرية المدقَّقة، وتحصّن فرعي المنح
  الصريحة في دالتي الصلاحيات، وتُلحق سجل تدقيق بـ`create_role_from_template`.
  أتت بعدها Migration 176 لإغلاق الكتابة المباشرة على `roles` و`role_permissions`
  و`user_roles` بعد نجاح مسار المستهلك، فلا تعتبر 176 مؤجلة أو محجوزة بعد الآن.
- `sql/migrations/176_rbac_direct_write_closure.sql` +
  `.github/workflows/rbac-direct-write-176-acceptance.yml` — **Migration 176
  (مطبّقة على Production، `20260823091140`)**: إغلاق الكتابة المباشرة الموثقة على
  جداول RBAC الثلاثة مع قبول Fresh DB مخصص. لا توجد runbook مستقلة لـ176؛ هذه
  الملفات هي المرجع القانوني الحالي ولا يُنشأ رابط توثيقي غير موجود.
- `docs/db/GOODS_RECEIPT_NUMBER_SEQUENCE_177_RUNBOOK.md` — **Migration 177
  (مطبّقة على Production، `20260822084608`)**: إصلاح تصادم مولّد أرقام سندات
  الاستلام الذي كشفه Pilot الإنتاجي لـIssue #45 بعد أول استلام جزئي. تستخدم عدّادًا
  عالميًا يطابق قيد التفرد العالمي، وتُبقي عقد 148 الذرّي والسلوك الوظيفي دون تغيير.
- `sql/migrations/178_journal_rbac_and_canonical_manual_lifecycle.sql` +
  `scripts/ci/fresh-db/acceptance_178_journal_rbac.sql` +
  `.github/workflows/journal-rbac-178-acceptance.yml` — **Migration 178
  (مطبّقة على Production، `20260823205023`)**: حدّ قاعدة البيانات للقيود اليدوية
  القانونية على `gl_entries`، وإغلاق البدائيات العامة/التاريخية أمام العميل مع
  إبقاء RPCs create/post/reverse اليدوية القانونية متاحة لـ`authenticated`.
  لا توجد runbook مستقلة لـ178 في `docs/db` حاليًا؛ لا تستنتجها أو تخترع اسمًا لها.
- `docs/db/GL_IDEMPOTENCY_179_RUNBOOK.md` — **Migration 179 (مطبّقة على Production،
  `20260824133648`)**: تثبيت idempotency للـGL بشكل race-safe مع إعادة تثبيت إغلاق
  `rpc_create_journal_entry(jsonb)` عن `PUBLIC` و`anon` و`authenticated`.
- `docs/db/LEGACY_JOURNAL_APPROVAL_180_RUNBOOK.md` — **Migration 180 (مطبّقة على
  Production، `20260824201045`)**: سحب كل وصول غير مالك إلى سطح اعتماد القيود
  التاريخي (`journal_entry_approvals` والدالتان القديمتان) مع إبقاء الكائنات والبيانات
  التاريخية في مكانها، ودون تغيير دورة `gl_entries` القانونية.
- `docs/db/SUPPLIER_INVOICE_CANDIDATE_READ_181_RUNBOOK.md` — **Migration 181
  (مطبّقة على Production، `20260826112454`)**: تضيف عقد القراءة
  `rpc_list_supplier_invoice_candidates` لمرشحي فواتير المورد المطابقين لـPO/GRN؛
  الحارس يتطلب عضوية نشطة وصلاحيتي D4 معًا، وEXECUTE متاح فقط لـ`authenticated`،
  بينما يبقى `PUBLIC` و`anon` و`service_role` مرفوضين. تحقق ما بعد التطبيق أثبت
  نجاح استدعاء read-only تحت سياق مستخدم مصادق وإرجاع مرشحين حقيقيين دون أي كتابة
  تجارية. لا يعني تطبيق 181 أن PR الواجهة التالي جاهز للدمج؛ يبقى ترتيب DB-first
  للواجهة قائمًا، كما تبقى خرائط GL المطلوبة خطوة مستقلة قبل أي pilot للكتابة.
- `docs/db/TRIAL_BALANCE_LEDGER_TRUTH_182_RUNBOOK.md` — **Migration 182 (مطبّقة
  على Production، `20260828214043`)**: تنقل `rpc_get_trial_balance` من
  `journal_entries/journal_lines` التاريخيين إلى `gl_entries/gl_entry_lines`
  القانونيين، وتضيف أرصدة افتتاحية حسب السنة المالية وتحفظ الحسابات المعطلة
  والأسطر التاريخية ذات `account_id IS NULL`. تحقق Production بهوية
  `authenticated` أعاد 12 حسابًا متوازنة وصفر اختلافات عن الحساب القانوني المستقل؛
  دوران الدفتر `30,805.00` لكل جانب وصافي أرصدته `27,685.00`، والفرق `3,120.00`
  يساوي `SUM(LEAST(debit, credit))` داخل الحسابات. تحذير Supabase Advisor من
  `SECURITY DEFINER` الممنوحة لـ`authenticated` هو **SEC-172** نفسه، وقد أغلقته
  Migration 183 لاحقًا. بوابة `Trial Balance Ledger Truth` مفروضة بوضع
  `RPC_CONTRACT=enforced`.
- `docs/db/TRIAL_BALANCE_CONTRACT_182_183_CHAIN.md` — **182 و183 مجتمعتان**:
  الـmigrationان تستبدلان **الدالة نفسها** `rpc_get_trial_balance(uuid, date)`،
  فالعقد الحي هو اتحادهما لا آخرهما — جسم الدفتر القانوني من 182 وطبقة صلاحية
  القراءة المالية من 183. إعادة جسم 182 وحده تعيد فتح التسريب الأمني، وإعادة طبقة
  183 فوق جسم قديم تعيد التقرير إلى الدفتر التاريخي الخاطئ. اقرأ هذا الملف قبل أي
  `CREATE OR REPLACE` لاحق على الدالة، تمامًا كسلسلة 170–173.
- `docs/db/FINANCIAL_REPORT_READ_RBAC_183_RUNBOOK.md` +
  `scripts/ci/fresh-db/acceptance_183_financial_report_read_rbac.sql` +
  `.github/workflows/financial-report-rbac-183-acceptance.yml` — **Migration 183
  (مطبّقة على Production، `20260829105053`)**: تحسم SEC-172 بتشديد أربعة حدود قراءة
  مالية عبر `wardah_178_assert_permission` بمفاتيح موجودة في كتالوج RBAC، وتشترط
  `reports.financial.read` بعد حارس العضوية، وتسحب القراءة المباشرة من
  `v_trial_balance` عن `authenticated` و`anon` فلا يبقى عرض `SECURITY INVOKER`
  مسارًا موازيًا يكتفي بعزل المستأجر. تعيد إنتاج جسم 182 كاملًا؛ لا تقرأها منفردة.
- `docs/db/GL_POSTING_INTEGRITY_184_RUNBOOK.md` +
  `scripts/ci/fresh-db/acceptance_184_gl_posting_integrity.sql` +
  `.github/workflows/gl-posting-integrity-184-acceptance.yml` — **Migration 184
  (مطبّقة على Production، `20260829133146`)**: كل قيد لمسته المعاملة وحالته
  `posted` يجب أن ينهيها بسطرين قانونيين على الأقل، متوازنين، ومساويين لإجمالي
  الرأس. توسّع `check_balance_before_post` إلى `BEFORE INSERT OR UPDATE`، وتضيف
  **أول `CREATE CONSTRAINT TRIGGER` في المخطط** (`DEFERRABLE INITIALLY DEFERRED`
  على `gl_entries` و`gl_entry_lines`) ليمر المسار الذري رأسًا-أولًا. دالة الحارس
  `SECURITY DEFINER` **عمدًا**: الحدث المؤجل يُقيَّم عند `COMMIT` بعد عودة الـRPC
  إلى `authenticated`، فلو بقيت `SECURITY INVOKER` لأخفت RLS قيد مؤسسة أخرى
  وتحوّل `NOT FOUND` إلى تجاوز صامت للعقد — والقبول يثبت ذلك حيًا بمستخدم عضو في
  مؤسستين بلا claim. لا تعالج القيود التاريخية الثلاثة المرحّلة بلا أسطر
  (`JE-2025-11-0001/2/3`، 9,955.00 لكل جانب)؛ وبعد 184 صار أي `UPDATE` منفرد على
  أحد رؤوسها يُرفض بـ`POSTED_ENTRY_LINES_MISSING`، فأي معالجة لاحقة تُدخل الأسطر
  الموثوقة والتعديل داخل المعاملة الذرية نفسها.
- `sql/migrations/185_stock_write_surface_closure.sql` +
  `scripts/ci/fresh-db/acceptance_185_stock_write_surface_closure.sql` +
  `.github/workflows/stock-write-surface-185-acceptance.yml` — **Migration 185
  (مطبّقة على Production، `20260830081533`)**: تغلق كتابة العميل المباشرة على
  `stock_ledger_entries` و`bins` مع إبقاء قراءة `authenticated` ومسارات الـRPC
  الذرية، وتسحب `anon/PUBLIC` من `consume_materials_for_mo` و
  `update_warehouse_gl_mapping`. لا تشمل `warehouses` ولا تصلح بيانات تاريخية.
- `docs/architecture/INVENTORY_CONSUMER_INVENTORY_20260901.md` و
  `docs/ai-simulation-lab/INVENTORY_INTEGRITY_PROGRESS_20260902.md` — جرد Round 3
  الحالي وحدود الانتقال إلى Phase 0. يثبت الجرد أن `stock_moves` و
  `stock_movements` غير موجودين، ويفصل `bins.avg_rate` القديم عن حقل
  `simulate_cogs.avg_rate` الصحيح. هذا الجرد تاريخي؛ حالة 186 الحية موثقة أدناه.
- `sql/migrations/186_stock_moves_contract_repair.sql` +
  `docs/db/STOCK_MOVES_CONTRACT_186_RUNBOOK.md` — **Migration 186 (مدموجة عبر
  PR #213 ومطبقة على Production، `20260903083010`)**: لا تعيد
  إنشاء الجداول القديمة؛ تعيد توجيه الحجز والتحقق والاستهلاك إلى
  `stock_ledger_entries`/`bins` والـRPC الذري، تزيل المرآة الخاملة من إتمام
  التصنيع، وتجعل تقرير انحراف المواد غير القابل للحساب يفشل صراحةً بدل نتيجة
  فارغة مضللة. postflight الحي أثبت صفر مراجع `stock_moves`، وثبات بيانات
  المخزون، وSQLSTATE `0A000` للتقاعد؛ زوج Baseline cutoff 186 وُلد في run
  `33734325356` ونُشر عبر PR #214 المدموج عند `3ce8b295`.
- `sql/migrations/187_stock_adjustment_ledger_idempotency.sql` +
  `docs/db/STOCK_ADJUSTMENT_IDEMPOTENCY_187_RUNBOOK.md` — **Migration 187
  (مدموجة عبر PR #216 عند `e2b6a075` ومطبقة على Production،
  `20260903202341`)**: تصحح تعريف `INV-02` من قيد عالمي غير قانوني إلى حد
  prospective خاص بـStock Adjustment، وتربط الحركة بسطر
  `stock_adjustment_items`. أثبت postflight أن الفهرس الجزئي valid/ready وأن
  الـtrigger مفعّل وأن الـRPC يمرر `v_item.id`، مع بقاء صفوف SLE الخمسة
  والتكرار التاريخي `ADJ-000001` ذي المصدر المجهول دون حذف أو backfill
  تخميني. هذا يغلق الحد المستقبلي فقط؛ remediation التاريخي قرار بيانات منفصل.
  نُشر زوج Baseline cutoff 187 عبر PR #217 عند `3917231b`.
  وثائق المختبر السابقة راجعها PR #218 المدموج عند `8e26fc8`.
- `sql/migrations/188_hr_multi_org_rls.sql` +
  `docs/db/HR_MULTI_ORG_RLS_188_RUNBOOK.md` — **Migration 188 مدموجة عبر PR #223
  ومطبقة على Production (`20260905070642`)**: تعالج Issue #222 عبر استبدال 75 سياسة HR قديمة على
  19 جدولًا كانت إمّا تنهار مع عضويتين نشطتين، أو تختار `LIMIT 1` بلا ترتيب، أو
  تقاطع المؤسسة الصريحة مع fallback `wardah_org_id(NULL)`. يحافظ على سرية P13
  وبوابات `admin/manager` الحالية، ولا يطوي ترحيل RBAC المتابع في #156 ولا قناة
  اختيار المؤسسة FU-6. postflight الحي أثبت 75 policy، كلها `authenticated`، وصفر
  legacy selector أو policy بلا حارس. ولّد run `33952026388` زوج Baseline cutoff
  188، ونشره PR #224 عند merge commit `20746954`.
- `sql/migrations/199_manufacturing_quality_control.sql` +
  `docs/db/MANUFACTURING_QUALITY_CONTROL_199_RUNBOOK.md` +
  `.github/workflows/quality-control-199-acceptance.yml` — **Migration 199 (مطبّقة على
  Production في 2026-10-21، `20261021110932`، بعد 195–198)**: وظيفة الضبط (الجودة) في التصنيع. أسئلة
  جرد 2026-10-02 صارت إعدادات لكل مؤسسة في `wardah_internal.quality_policies`
  (البوابة `off` افتراضيًا)، والفحوص ثابتة لا تُعدَّل وتُكتب عبر RPC فقط، وبوابة
  الإفراج trigger على `manufacturing_orders` فيرثها أي مسار إتمام لاحق (#230).
  مفاتيح `manufacturing.quality_inspections.*` مستثناة من توسيع القوالب بالـwildcard.
- `sql/migrations/200_gl_event_mapping_write_closure.sql` +
  `docs/db/GL_EVENT_MAPPING_WRITE_CLOSURE_200_RUNBOOK.md` +
  `.github/workflows/gl-event-mapping-200-acceptance.yml` — **Migration 200 (مطبّقة على
  Production في 2026-10-21، `20261021111047`، بعد 195–199 بالترتيب)**: تغلق الكتابة المباشرة على
  `gl_event_mappings` (MS-01: كان أي عضو يعيد توجيه حسابات القيود)، وتُبقي `SELECT`
  للأعضاء، وتضيف `rpc_set_gl_event_mapping` المحروسة بمسؤول المؤسسة والمدققة. تطبيقها
  قبل 195–199 يجعل الـBaseline التالي يطوي migrations لم تُطبَّق. **العقد في §8 من
  الـrunbook — اقرأه قبل أي `CREATE OR REPLACE` على الدالة** (حارسها تستبدله 201 في المستودع)؛ والملاحظات المؤجلة (ثغرة اتساق AP، الكاتب الثاني `rpc_upsert_event_mapping`،
  حدث غير معروف، نشاط الحساب وقت الضبط فقط) في §9.
- `sql/migrations/201_manufacturing_settings_permissions.sql` +
  `docs/db/MANUFACTURING_SETTINGS_PERMISSIONS_201_RUNBOOK.md` +
  `.github/workflows/manufacturing-settings-201-acceptance.yml` — **Migration 201 (مطبّقة على
  Production في 2026-10-21، `20261021111156`، بعد 195–199 ثم 200)**: قرارا المالك D1/D3 — إعدادات التصنيع داخل
  الإعدادات العامة (المسار `/settings/manufacturing` اقتراح تصميم)، وتعديلها صلاحية `manufacturing.settings.update` يمنحها مسؤول
  المؤسسة للأدوار (مع `manufacturing.settings.read` لبوابة الصفحة). توسّع حارس كتّاب الإعدادات
  الثلاثة (`rpc_set_gl_event_mapping`، `rpc_set_material_issue_wo_statuses`،
  `rpc_set_quality_policy`) إلى محدِّد واحد `wardah_internal.manufacturing_settings_can_update_201`
  = Super Admin أو `wardah_is_org_admin` أو حامل المفتاح — **مجموعة عليا للحارس السابق، لا يفقد
  مسؤول حالي شيئًا** (مثبتة بمصفوفة هويات في القبول) (`has_permission` وحدها كانت ستقفل المسؤول المعرَّف بالدور فقط). المفتاحان
  مستثنيان من توسيع القوالب بالـwildcard. تستبدل خمس دوال، وتشترط بصمة تامة
  (`md5(prosrc)`) لأجسامها من 192 و199 و200، فأي استبدال بينها يوقفها مغلقة. **العقد والبصمات
  قبل 201 وبعدها وتنسيق #313 (مثبت بالترتيبين) في §4 من الـrunbook — اقرأه قبل أي
  `CREATE OR REPLACE` عليها**.
- `sql/migrations/202_qc_privileged_write_closure.sql` +
  `docs/db/QC_PRIVILEGED_WRITE_CLOSURE_202_RUNBOOK.md` +
  `docs/db/qc-privileged-write-closure-202/` +
  `.github/workflows/qc-privileged-write-202-acceptance.yml` — **Migration 202 (مطبّقة على
  Production في 2026-10-21، `20261021111813`، بعد 195–201 وسكربت CRLF، بتفويض المالك)**: تصحيح F1 من
  #313. تسحب كل امتياز مباشر على `quality_inspections` من `service_role` وغيره؛ الكاتب الوحيد هو
  `rpc_record_quality_inspection` المملوكة لدور NOLOGIN مخصص يملك دالة واحدة، بحارس
  `SECURITY INVOKER` (`ENABLE ALWAYS`) يشترط دور المدخل وmarker مربوطًا بـ`xid8` ورسمًا تنفيذيًا مغلقًا
  (`qc_assert_closed_graph_202`)، مع اختيار NULL-safe وsupersession append-only لا يحذف التاريخ. لا تستبدل
  أيًا من دوال 201 الخمس (بصماتها بعد 201 مثبتة في preflight)، وتستبدل ثلاثًا من M199 بعد تثبيت أجسامها.
  **قبل أي Baseline يطوي 202 ولأي استعادة منطقية اقرأ §6 من الـrunbook** (المالك والدور لا يظهران في
  `pg_dump --no-owner`). لا يغلق سياج الإيقاف G05 ولا تدريب Supabase المستضاف.
- `sql/migrations/204_manufacturing_cost_policies.sql` +
  `docs/db/MANUFACTURING_COST_POLICIES_204_RUNBOOK.md` +
  `.github/workflows/manufacturing-cost-policy-204-acceptance.yml` — **Migration 204 (طُبّقت على
  Production في 2026-10-26، الإصدار `20261026075012` — السجل `docs/db/M204_PRODUCTION_APPLICATION_20261026.md`؛ بعد 201–203، بمعاملة يملكها المشغّل)**: سياسات تكلفة التصنيع لكل شركة — إصدارات مؤرخة غير
  قابلة للتعديل (مصدر العمالة، مجمعات أوفرهيد على ساعات العمالة أو الماكينة، قواعد مراكز العمل، وتوقيت التثبيت
  `pin_event`)، حفظ توقيت كل أمر عند إنشائه ثم تثبيت الإصدار مرة واحدة عند الإنشاء أو عند أول بدء إنتاج
  (§3.8)، ودالة حساب واحدة `mfg_cost_policy_compute_204` يستدعيها محرك #260 ومنسق #230. حارس M201؛
  لا كتابة على `stage_costs` ولا قيود. **عقد التكلفة المنقولة بين المراحل وفصل تقييم المخزون عن تكلفة المراحل في
  §5 من الـrunbook — اقرأه قبل إصلاح #260**.
  **الحالة الحية 2026-10-26:** السجل 97 صفًا؛ واجهة إعدادات التصنيع (#326) وتبويب سياسات التكلفة (#327) دُمجا ونُشرا على
  Vercel Production؛ الكتّاب والمستخدمون ما زالوا موقوفين، واحتواء 195 قائم، و#260 و#230 مفتوحتان.

- `sql/migrations/206_production_recording_foundation.sql` +
  `docs/db/PRODUCTION_RECORDING_206_RUNBOOK.md` +
  `.github/workflows/production-recording-206-acceptance.yml` — **Migration 206 (في المستودع فقط، غير مطبّقة؛
  تشترط 205 أولًا)**: المرحلة 2 من #260/#230 بقرارات المالك ب1–ب7 (2026-11-25): لقطات BOM لكل أمر (ب1 العائد ≠ 100
  يمنع الاعتماد، ب3 ربط `bom_operations` بالمرحلة بالتسلسل ومركز العمل وفحص أمر العمل عند الإدخال والاعتماد، ب4 لقطة
  بديلة من وقت سريان)، وسجلات إنتاج ومدخلات عمالة/ماكينة/عدّ بالتواريخ الأربعة وفصل المسؤوليات (ب7)، وتقويم شهري
  بتوقيت المؤسسة (ب6)، ومهلة تسجيل لاحق لكل مؤسسة دون رقم مفترض (ب5). لا مخزون ولا WIP ولا GL. اختيارات التصميم
  غير المحسومة في §4 من الـrunbook.
- `sql/migrations/207_material_backflush.sql` +
  `docs/db/MATERIAL_BACKFLUSH_207_DESIGN.md` +
  `.github/workflows/material-backflush-207-acceptance.yml` — **Migration 207 (في المستودع فقط على فرع PR #339، غير
  مطبّقة؛ تشترط 206 أولًا)**: المرحلة 3 (#234) بقرارات المالك ج1–ج7 وX2/X3/X5 وج4 (2026-11-30): صرف آلي عند اعتماد كمية سجل الإنتاج
  داخل معاملة الاعتماد نفسها (يدوي افتراضيًا بلا سياسة)، تسوية تراكمية أو تخصيص صريح، تصحيح بسجل بديل مرتبط والأصل محفوظ، مرتجع بتكلفة
  الصرف الأصلي، بدائل بمعامل معتمد، وفروق ج7 بلا أسباب مبذورة. المفتاح (الأمر، المرحلة، منتج المكوّن)، وصف الأمر `FOR UPDATE` أول قفل
  صفّي في كل مسار (توسّع ج4 الموثّق). **اقرأ §4 من وثيقة التصميم قبل أي تعديل على مسارات الصرف أو أمر العمل.** لا GL.
- `sql/migrations/208_material_issue_org_local_wip_period.sql` +
  `docs/db/MATERIAL_ISSUE_LOCAL_PERIOD_208_RUNBOOK.md` +
  `.github/workflows/material-issue-local-period-208-acceptance.yml` — **Migration 208 (في المستودع فقط، غير
  مطبّقة؛ تشترط 207)**: الشرط المستقل في §12 من تصميم محرك المراحل قبل تطبيق 207 على Staging. الصرف الآلي يختار صف
  `stage_wip_log` الحالي بتاريخ المؤسسة المحلي من تقويم 206 (`mfg_issue_local_date_208`، ترفض بلا تقويم نافذ) بدل
  `CURRENT_DATE` (UTC). `CREATE OR REPLACE` على `mfg_issue_lock_wip_207` ببصمة جسم 207؛ مسار الصفوف الأصلية للعكس والمرتجع
  دون تغيير. الصرف اليدوي M192 و`posting_date` وصيانة 196–198 باقية على `CURRENT_DATE` عمدًا (§3 من الـrunbook). ملف SQL لمحرك
  تكلفة المراحل يأخذ الرقم 209 (قرار المالك، 2026-12-03)، والتصميم يبقى باسم «208».
  **متطلبات مفتوحة قبل الإطلاق** (قرار المالك): توقيت الصرف اليدوي M192 و`posting_date` وفتح صف الشهر — OPEN-208-1..3 في §6 من الـrunbook.
- `sql/migrations/209_stage_cost_engine.sql` +
  `docs/db/STAGE_COST_ENGINE_209_RUNBOOK.md` +
  `.github/workflows/stage-cost-engine-209-acceptance.yml` — **Migration 209 (في المستودع فقط على فرع Draft PR، غير مدموجة وغير
  مطبّقة؛ تشترط 208)**: محرك تكلفة المراحل بالمتوسط المرجّح وفق التصميم المعتمد «208» (#340) بقرارات د1–د4 وR1–R6 وC7: مسودات
  واعتماد ببوابات، عدّ نهاية الفترة، سجلات بدء وتحويل من طبقات التام، فروق فترة بتصنيف واعتماد صريحين بلا قبول آلي. أسماء
  التصميم `_208` تقابلها `_209`. لا GL ولا كتابة على `stage_wip_log` أو `stage_costs`؛ المجموعة هـ تُرفض مغلقة
  (`STAGE_COST_LATE_PERIOD_UNDECIDED`)، و#230 وOPEN-208-1..3 مستقلة. القبول يطابق الحاسبة المرجعية حتى الهللة (8,030 حالة).
- `sql/migrations/210_accounting_period_rbac.sql` +
  `docs/db/ACCOUNTING_PERIOD_RBAC_210_RUNBOOK.md` +
  `.github/workflows/accounting-period-rbac-210-acceptance.yml` — **Migration 210 (في المستودع فقط على فرع Draft PR، غير مدموجة وغير
  مطبّقة؛ بعد 209 بالترتيب فقط)**: إغلاق #162، شرط هـ3 في ورقة القرارات (#343). أربعة مفاتيح `accounting.periods.*`: التوليد والإغلاق
  عبر `has_permission`، وإعادة الفتح والإقفال النهائي **بمنح صريح فقط** (بلا تجاوز Org Admin أو Super Admin، وخارج توسيع القوالب
  بالـwildcard). الدالتان تُستبدلان ببصمة، وتفحصان صلاحية الحالة الهدف قبل قراءة الفترة، وتقفلان الصف، وتدقّقان كل تغيير. الكتابة
  المباشرة على `accounting_periods` مغلقة (`SELECT` فقط)، وحارس الجدول يمنع حتى المالك من إعادة `permanently_closed` أو حذف فترة غير
  مفتوحة. **بصمات الدالتين بعد 210 في §3 من الـrunbook — 218 تضيف حارس الإغلاق فوقها (كانت 217 قبل قرار ب5).** الشرط التشغيلي (دور صريح لإعادة الفتح) في §5.
- `sql/migrations/211_material_issue_local_wip_period.sql` +
  `docs/db/MATERIAL_ISSUE_LOCAL_WIP_211_RUNBOOK.md` +
  `.github/workflows/material-issue-local-wip-211-acceptance.yml` — **Migration 211 (مدموجة عبر PR #345 عند `b6565551`، غير
  مطبّقة على أي بيئة؛ بعد 210 بالترتيب فقط)**: OPEN-208-1 وOPEN-208-3 بقرارات المالك ق1–ق3 (2026-12-04). الصرف اليدوي M192/194 وtrigger الالتقاط 207 وشاشة
  الصرف 195 و`open_stage_wip` 198 تختار صف WIP بتاريخ المؤسسة المحلي (`mfg_issue_local_date_208`) لا `CURRENT_DATE`؛ أول صرف في الشهر (يدوي أو
  آلي) يفتح صف الشهر لمرحلة مستمرة فقط، بصلاحية `manufacturing.stage_costs.create` عند الإنشاء وحده، وبتدقيق، في معاملة الصرف نفسها؛ كل صف جديد
  شهر تقويمي كامل؛ بلا تقويم يُرفض. `posting_date` باقٍ على UTC حتى 212. **بصمات الأجسام الخمسة بعد 211 في §4 من الـrunbook**، وتقرير الجاهزية
  (بلا إصلاح ولا منح تلقائي) في §5، واستثناءات حزمتي 207/208 في §7.
- `sql/migrations/212_org_local_posting_date.sql` +
  `docs/db/ORG_LOCAL_DATE_212_RUNBOOK.md` +
  `.github/workflows/org-local-date-212-acceptance.yml` — **Migration 212 (مدموجة عبر PR #346 عند `3d24493b`، غير
  مطبّقة على أي بيئة؛ بعد 211 بالترتيب فقط)**: هـ7 الخيار 1 وOPEN-208-2 في القاعدة، بتصميم معتمد عند `e18556c5`. «اليوم» في كل كتّاب المخزون والقيود
  (S1–S11، G1–G7) = `wardah_internal.org_local_date_212` (تقويم 206 وإلا `organizations.timezone`، بلا UTC، ورفض عدم تطابقهما)؛
  `organizations.timezone` مجمّدة (`ORG_TIMEZONE_CHANGE_FROZEN`)؛ `stock_ledger_entries.entry_seq` رقم إدخال من الخادم، فريد وثابت، والتاريخي NULL؛
  إلغاء التسوية يرتب به؛ والرصيد في تاريخ والمطابقة مجموع القيم المسجلة (لا «آخر صف»، ولا إعادة تقييم رجعي: OPEN-212-2 في §8). **بصمات ما بعد
  212 في §4، والجاهزية بدقتين منفصلتين للكمية والقيمة في §5، واستثناءات حزم 204/206/207/208/211 في §7.** الواجهة (37 ملفًا) وافتراضات الأعمدة
  (OPEN-212-1) خارجها. **مراجعة 2026-12-05 (§10):** التاريخ الصريح لا يتجاوز فحص المنطقة (`org_posting_date_212` وtrigger على `gl_entries`)،
  ومعيار واحد لصلاحية المنطقة (الاسم المشذّب في `pg_timezone_names`)، وتراكم فروق التقريب مقيس متابعةً مستقلة OPEN-212-3. **المراجعة الرسمية على `08f4187d` (§11):** المسارات العامة للقيود (178) لا تفترض يوم UTC.
  **متابعات مفتوحة قبل الإطلاق المحاسبي (قرار المالك 2026-12-05):** تواريخ «حتى تاريخ» الافتراضية في التقارير (ميزان المراجعة والمطابقة)
  والواجهة (37 ملفًا) وOPEN-212-1 وفروق التقريب OPEN-212-3.
- `sql/migrations/213_late_costing_period.sql` +
  `docs/db/LATE_COSTING_PERIOD_213_RUNBOOK.md` +
  `.github/workflows/late-costing-period-213-acceptance.yml` — **Migration 213 (في المستودع فقط على فرع Draft PR #347، غير مدموجة وغير
  مطبّقة؛ بعد 212 بالترتيب فقط)**: المجموعة هـ من ورقة القرارات (#343) بتصميم معتمد نهائيًا عند `1134342d`
  (`docs/db/LATE_COSTING_PERIOD_213_DESIGN.md`؛ ق1–ق7 الخيار أ، م1–م6، P1/P2، تفرد المرجع على مستوى المؤسسة). فترة تحميل على سجلات ومدخلات 206 تُكتب
  مرة واحدة عند الاعتماد ولا تتغير (`MFG_COSTING_PERIOD_IMMUTABLE`)؛ العمالة والماكينة المتأخرة إلى أول شهر غير مجمّد (هـ1-أ)؛ السجل المتأخر في شهر
  مجمّد بتسوية كمية معتمدة فقط (`manufacturing.late_quantity.approve` بمنح صريح، خارج توسيع القوالب؛ استمرار المصدر، هدف مثبّت، سقف تحت القفل،
  وتحرير عند الرفض أو السحب)؛ الصرف الآلي على صف WIP فترة التحميل؛ مدخل واحد لحركات 209 (`rpc_record_stage_move_213`) بمرجع إلزامي فريد في
  المؤسسة و`rpc_record_stage_move_209` مسحوبة من العملاء؛ اعتماد عدّ أو حركة في شهر مجمّد مرفوض؛ آثار الأوامر المنتهية مسجلة حتى 215. تستبدل رفض
  `STAGE_COST_LATE_PERIOD_UNDECIDED` في 209 (الصف القديم المتأخر `STAGE_COST_LATE_LEGACY_ENTRY`، بلا backfill). **البصمات قبلها وبعدها في §4 من
  الـrunbook، والجاهزية (لا بند مانع) في §5، واستثناءات حزم 204/206/207/208/209/211 في §7.** الحاسبة المرجعية
  `docs/db/late-costing-period-213/reference_213.py`. **المراجعة الثالثة (§9 من الـrunbook):** كل كمية تمر بـ213 منتهية
(`MFG_QUANTITY_NOT_FINITE` على 206/209 والتسويات)، والنص الأبيض وحده مرفوض بتطبيع Unicode واحد (`mfg_text_norm_213`)، ومفتاح مرجع واحد
`mfg_move_ref_key_213` للفهرس الفريد وفحص التكرار وإعادة الفحص عند الاعتماد (RED على `14b23b9e`). **قبل 214:** قرار OPEN-212-3 (شرط المالك).
- `sql/migrations/215_manufacturing_completion.sql` +
  `docs/db/MANUFACTURING_COMPLETION_215_RUNBOOK.md` +
  `.github/workflows/manufacturing-completion-215-acceptance.yml` — **Migration 215 (في المستودع فقط على فرع Draft PR #353، غير مدموجة
  وغير مطبّقة؛ بعد 214 بالترتيب فقط)**: إكمال محاسبة التصنيع #230 بتصميم معتمد نهائيًا عند `58f8a33`
  (`docs/db/MANUFACTURING_COMPLETION_215_DESIGN.md`). ترحيل حسابات 209 المعتمدة (`manufacturing.costing.post` بمنح صريح فقط)، دفتر WIP لكل
  (أمر، مرحلة)، استلام التام بمطابقة ثلاثية (المعتمد من الحسابات المصدرية = المستند = حركة SLE واحدة)، و`done` فقط عبر
  `rpc_complete_manufacturing_order_215` (حراس صف وTRUNCATE وفحص مؤجل، كلها ENABLE ALWAYS)، و`stage_costs` تزايدي ومغلق للعملاء. الترحيل
  يُرفض قبل قطع 214؛ بوابات ت10-ب وق9 قائمة. **اختيارات التنفيذ (منها قيد `stage_costs` الفريد المستبدل بفهرس جزئي و`upsert_stage_cost_core`
  القديمة، الموقوفة برفض مسمّى `STAGE_COSTS_LEGACY_UPSERT_RETIRED_215` بقرار المالك) في §3 من الـrunbook، والبصمات في §4، والاستثناءات
الموثقة (حارسا done في حزمة 206، و`posted` المباشر في 209، والحزم السابقة التي تعتمد إصدارات سياسة بلا قواعد استلام — المراجعة 5) في §7.**
المراجعة 5: قواعد الاستلام جزء من مراجعة المسودة وبصمتها، والإكمال يُرفض مع مدخل معتمد بلا حساب مرحّل (`MFG_COMPLETE_UNCOSTED_ENTRY`)، وكل
إصدار سياسة بعد 215 يحتاج قاعدة الشركة (الاستثناء للإصدارات المسجلة في `mfg_fg_historical_versions_215` عند التطبيق).
المراجعة 6: المعتمِد يقرأ القواعد كاملة بالمراجعة وبصمة الاعتماد عبر `rpc_get_mfg_fg_receipt_rules_215`، وإعادة إنشاء المسودة بالمفتاح والمحتوى
الأصليين بعد إرفاق القواعد إعادةٌ لا تعارض (المقارنة بمحتوى المسودة لا `payload_hash`؛ §3 بند 14). استثناء P2 مؤقت، وإزالته في #354.
- `sql/migrations/216_inventory_writers_p2.sql` +
  `docs/db/INVENTORY_WRITERS_216_RUNBOOK.md` +
  `.github/workflows/inventory-writers-216-acceptance.yml` — **Migration 216 (في المستودع فقط على فرع Draft PR #356، غير مدموجة
  وغير مطبّقة؛ بعد 215 بالترتيب فقط)**: ت10-ب بتصميم معتمد نهائيًا عند `295e0b8` (`docs/db/INVENTORY_WRITERS_T10B_DESIGN.md`) وشروط المالك
  (2026-12-09). الكتّاب الخمسة الباقون (استلام، تسليم، اعتماد التسوية وإلغاؤها، الحركة اليدوية المرفوضة في p2) يأخذون بوابة 214، ووضع none
  دون تغيير (مثبت مقابل أجسام 215)؛ في p2 قيد واحد مرحّل لكل مستند وسجل `inventory_doc_postings_216`. جسم الانتقال الكاتب: انتقال واحد لكل
  معاملة، مكوّنات تقريب بمصادرها و`created_xact` مفروض في القاعدة، الفحوص أ/ب/ج/د، وصف مواءمة لكل bin منجرف كي تساوي مستهلكات مجموع SLE
  (`get_stock_balance_at_date`) الـbins. مشي واحد يسمّي كاتب كل صف تسليم تاريخي (قبل 214 أو 214) للمستند والانجراف معًا، بلا هامش.
  **الاختيارات والاستثناءات الموثقة (§3 و§7) في الـrunbook.** مراجعة المالك 20:04Z على `abf1813` (§10): تسليم `either` آليًا فقط إن اتفق
  الكاتبان على نتيجة المستند وإلا إقرار بدليل مستقل، لا تاريخ ≥ تاريخ الانتقال، حصص لكل حساب، الصفوف غير المعادة تمنع أيًا كان صافيها،
  إعادة الاستلام بلقطة سطر الاستلام، بصمة الطلب للمفتاح، تصنيف «مرحّل بقيد مسمّى» للافتتاحي، ودفتر نشط شرط مانع. تنفيذ الانتقال لأي مؤسسة
  قرار مستقل؛ ق9 قائمة.

## Baseline

`.github/workflows/generate-baseline.yml` يقرأ سجل Production كاملًا ويمرره إلى `scripts/ci/validate_migration_ledger.py`. لا يستخدم أعلى رقم ملف بوصفه cutoff، ولا يعتمد مطابقة glob ملتبسة. اللقطات الجديدة تحمل timestamp وتُضاف دون حذف القديمة، وتصل إلى `main` عبر PR فقط بعد نجاح إعادة البناء النظيفة.

### الـBaseline طبقتان لا طبقة

```
000_schema_baseline_<stamp>.sql        ← البنية
001_system_reference_data_<stamp>.sql  ← البيانات المرجعية النظامية
```

الطابع الزمني متطابق، وMigration Governance يرفض انفصالهما. يُطبَّقان بهذا الترتيب دائمًا قبل أي migration أحدث من الـcutoff.

**السبب:** الطبقة الأولى تُولَّد بـ`pg_dump --schema-only`، فلا تحمل صفًا **بالبناء**. وحين يرتفع الـcutoff فوق migration بذرت بيانات مرجعية، تُطوى كمخطط فقط وتضيع بذرتها. حدث ذلك مع 130 و140: صارت كل Fresh DB تُبنى بجداول UoM فارغة بينما Production يحمل 82 صفًا، ولم تكشفه أي بوابة لأن فحوص ما بعد الـBaseline تعدّ الجداول والدوال والسياسات ولا تعدّ صفًا.

والفراغ لا ينتج «بيانات ناقصة» بل **يقلب حراسًا إلى fail-open**: `rpc_create_org_uom` تقرأ الصفوف النظامية لترفض اختطاف رمز محجوز (`SYSTEM_UOM_CODE_RESERVED`) أو مرادف محجوز (`SYSTEM_UOM_ALIAS_RESERVED`)، وكلا الشرطين يمر خاويًا بلا بذرة — وقد أُثبت عمليًا بإنشاء وحدة بالرمز `PCS` على قاعدة بلا لقطة.

**لا تعالج هذا بـmigration جديدة.** تدوم دورة baseline واحدة ثم تُطوى بدورها فتعود الفجوة — وهو ما حدث بـ130 و140 أصلًا.

العقد في `sql/baseline/system_reference_manifest.yml`: allowlist صريحة بـpredicate صريح لكل جدول، وأعمدة متوقعة، وترتيب تصدير حسب المفاتيح الأجنبية، ومفاتيح ترتيب، وحدود دنيا. `pg_dump --data-only` مرفوض: `uoms` و`uom_aliases` تحملان صفوف مؤسسات مخصصة لا مكان لها في لقطة عامة.

النطاق عند لقطة cutoff 187: `modules` (10) · `permissions` (171) · `uom_categories` (6) · `uoms` (17، `org_id IS NULL`) · `uom_aliases` (59، `org_id IS NULL`) = 263 صفًا. و`journals` و`manufacturing_stages` و`roles` مستبعدة لأنها org-scoped، ومصدرها onboarding لا الـBaseline.

**هذه الأعداد لقطة لا ثابت، وقد شاخت هنا فعلًا.** `permissions` صار 171 اعتبارًا من لقطة `001_system_reference_data_20260826_131415.sql` وبقي كذلك في لقطات 182 و184 و185 و186 و187، بينما ظل هذا السطر يقول 166 و258 حتى 2026-08-30 — ثلاث دورات توليد. ولم تكشفه بوابة: الـmanifest يفرض **حدودًا دنيا** وبصمة محتوى، فارتفاع العدد يمر بحكم التصميم، والنص هنا نثر بشري خارج ماركري `DATABASE_STATE` فلا يلمسه المولّد. أي مقارنة تعتمد هذا السطر تحتاج تحقّقًا من اللقطة الفعلية ومن `sql/baseline/system_reference_manifest.yml` أولًا، وأي لقطة جديدة توجب تحديثه يدويًا في PR الـBaseline نفسه.

(المفاتيح الخمسة الزائدة لم تأتِ من 182 أو 183 أو 184 أو 185 أو 186 — لا واحدة منها تُدرج صفًا في `permissions`؛ 183 تشترط مفاتيح موجودة فقط. مصدرها أسبق ولم يُثبت هنا، فلا تُنسب إلى migration بعينها دون تدقيق.)

الحراسة ثلاث طبقات: حدّ أدنى لكل جدول (يكشف الفراغ لا التبديل)، وبصمة محتوى لكل جدول (تكشف تبديل صف بعدد ثابت؛ أعمدة الزمن مستثناة من البصمة لا من التصدير)، واختبارات دلالية تثبت السلوك المعتمد على البيانات لا وجودها. التفاصيل في `sql/baseline/README.md`.

## Generated Columns

المخطط يحتوي 22 عمودًا `GENERATED ALWAYS AS ... STORED` وقت Baseline 121، منها:

- `bins.projected_qty`
- `stage_wip_log.cost_total`
- `stock_ledger_entries.posting_datetime`
- `sales_invoices.balance`
- `supplier_invoices.balance`
- `sales_invoice_lines.line_total`
- `purchase_order_lines.line_total`

لا ترسل Generated Columns في `INSERT` أو `UPDATE`. لا تستخدم `SELECT *` ثم spread كاملًا لإعادة الإدخال.

## Inventory architecture

- `stock_ledger_entries`: سجل الحركة القانوني.
- `bins`: الرصيد والتقييم حسب المنتج والمخزن.
- `products.stock_quantity`: مجمع مرجعي مشتق من bins للمنتجات ذات bins.
- `gl_entries/gl_entry_lines`: الدفتر المحاسبي القانوني.
- `journal_entries/journal_lines`: تاريخي، لا تنشئ مسارًا جديدًا عليه.

الكتابة التشغيلية يجب أن تكون داخل RPC ذرية واحدة. لا تفصل SLE وbin وproduct وGL إلى طلبات مستقلة.

PR #32 أضاف أو حسّن:

- `rpc_create_stock_adjustment`
- `rpc_submit_stock_adjustment`
- `rpc_cancel_stock_adjustment`
- `rpc_manual_stock_movement`
- `rpc_consume_reserved_materials`
- helper داخلي `wardah_apply_stock_outgoing`

قيمة GL لتسوية المخزون تُشتق من `stock_ledger_entries.stock_value_difference` الفعلية، لا من تقدير الواجهة. الحسابات القانونية:

- زيادة: مدين مخزون، دائن مكسب/فائض.
- نقص: مدين مصروف/خسارة، دائن مخزون.

## Security model

- RLS على جداول المؤسسات.
- `wardah_assert_org_member` و`wardah_assert_org_admin` للحراسة.
- العضوية النشطة تعني `is_active IS TRUE`.
- دوال `SECURITY DEFINER` الجديدة تحتاج حارسًا معروفًا أو سحب EXECUTE من PUBLIC والعملاء.
- helpers الداخلية لا تُمنح لـ`anon` أو`authenticated`.

`scripts/ci/check_definer_guards.py` يفحص migrations الأحدث من cutoff بحثًا عن مرجع حارس معروف أو سحب PUBLIC. لا يثبت ترتيب أول statement أو صحة المنطق كاملة؛ المراجعة البشرية والاختبارات السلبية لازمة.

### عقد `has_permission()` الحي بعد 173

الدالة `public.has_permission(uuid, uuid, varchar)` هي اتحاد ثلاث migrations لا آخرها
(170 حارس هوية المستدعي، 172 مطابقة تامة للمفتاح، 173 اشتراط دور نشط)، بالإضافة إلى
انتهاء صلاحية الدور ونطاق المؤسسة الموروثَين. أي `CREATE OR REPLACE` لاحق يجب أن يعيد
تثبيت الطبقات الخمس جميعًا — تفصيلها وفحص ما بعد التطبيق المركّب في
`docs/db/PERMISSION_HARDENING_170_173_CHAIN.md`.

**تجاوز org admin قائم ولم تغيّره السلسلة:** فرع `is_org_admin` لا يقرأ
`p_permission_key` إطلاقًا، فأي مسؤول مؤسسة نشط يجتاز **كل** مفتاح بما فيه المفاتيح
المحاسبية الحساسة (`unpost`/`cancel`/`reverse`). ينطبق ذلك على `has_permission`
و`wardah_has_exact_permission` معًا — الأخيرة «تامة» في المفتاح لا في التجاوز. ونتيجةً
لذلك **عدّ صفوف `role_permissions` لا يقيس الصلاحية الفعلية**؛ الفحص الصحيح هو استدعاء
دالة الصلاحية لكل مستخدم نشط.

**Migration 174 (مطبّقة على Production، تحقق `20260809112236`، سبقت 175 مباشرة)** تحسم Issue #93: مصنّف مركزي
واحد `wardah_is_sensitive_permission(text)` — `IMMUTABLE STRICT`، مفتاحان فقط
(`accounting.vouchers.unpost` و`accounting.vouchers.cancel`) — تستدعيه الدالتان معًا فلا
تتباعدان. Super Admin يحتفظ بالتجاوز الكامل؛ Org Admin يحتفظ به لكل المفاتيح العادية
وإدارة المستخدمين والأدوار، ويفقده للمفاتيح الحساسة فتحتاج منحًا صريحًا عبر دور نشط
غير منتهٍ — ويجوز لمسؤول المؤسسة إنشاء الدور ومنحه لنفسه، فتتحول السلطة من تجاوز خفي
إلى قرار صريح مُدقَّق في `audit_logs`. `accounting.vouchers.reverse` **غير موجود** حيًا ولا
في المستودع، ولم يُضَف افتراضيًا. التفاصيل وترتيب النشر الإلزامي في
`docs/db/SENSITIVE_PERMISSIONS_174_RUNBOOK.md`.

**الـLockout لم يكن احتمالًا نظريًا وقت صياغة 174:** وفق جرد 2026-08-09 (قبل كتابة أي
كود)، كان Super Admins = 0، وتعيينات الأدوار = 0، والمفتاحان ممنوحان لصفر دور — ودور
`Full Access` لا يحتويهما (166 من 169). لذلك يشترط الـrunbook (§6) إنشاء دور
`Financial Controller` ومنحه المفتاحين وتعيينه للمسؤول الحالي وإثبات
`via_explicit_grant = true` كخطوات تشغيلية **يجب أن تسبق** تطبيق 174، لا تتبعه؛ الـmigration
نفسها لا تتحقق منها برمجيًا (تتحقق فقط من وجود المفتاحين في `permissions`، لا من وجود
منح صريح). وهي بيانات org-scoped فمكانها معاملة تشغيلية موثقة، لا migration ولا Baseline.
يبقى هذا الإجراء المرجع الموثق لأي إعادة تطبيق أو تدقيق مستقبلي — لا إثبات بحد ذاته أن
الخطوات نُفذت بالفعل على Production.

## i18n

البوابة الحاجزة تمنع نمط legacy:

```text
isRTL ? 'نص عربي' : 'English text'
```

الفحص الموسع للنصوص العربية المباشرة في JSX وattributes إعلامي وليس بوابة صفر شاملة بعد.

## CI gates

1. i18n legacy gate.
2. generated types presence.
3. TypeScript.
4. ESLint.
5. unit/integration tests.
6. pglast migration syntax.
7. migration numbering.
8. migration governance: أسماء قانونية + أرقام غير مكررة + استثناءات سجل حية دقيقة + اقتران طبقتَي الـBaseline.
9. SECURITY DEFINER guard.
10. Fresh DB على PostgreSQL 17.
11. البيانات المرجعية النظامية: حدود دنيا + بصمة محتوى لكل جدول + رفض تسرب صفوف org-scoped.
12. قبول دلالي للبيانات المرجعية: حراسة UoM المحجوزة، وترابط RBAC وبنية مفاتيحه.
13. build.
14. SonarCloud Quality Gate عند توفر `SONAR_TOKEN`.

التدقيق الحي لسجل Production يعمل أسبوعيًا وبشكل يدوي عبر
`Audit Production Migration Ledger`، وهو قراءة فقط ويرفع Artifact لمدة 90 يومًا.

## E2E

Playwright يحتاج staging URL وحسابات اختبار منفصلة للأدوار والمؤسستين. لا تعتبر T4 مثبتة دون تشغيل فعلي وArtifact ناجح. لا تستخدم حسابات Production الحقيقية.

## Environment topology and Preview/Staging policy

اعتبارًا من 2026-08-27، بيئات الواجهة وقواعد البيانات منفصلة صراحةً. الهدف هو منع أي Preview أو PR تجريبي من الكتابة على Production، ومنع Staging من مطاردة كل commit على فروع العمل.

| طبقة النشر | مصدر الكود | قاعدة Supabase | قاعدة المزامنة |
|---|---|---|---|
| **Production** | `main` المستقر فقط | `Manufacturing Process` — `uutfztmqvajmsxnrqeiv` | سجل Production هو المرجع القانوني |
| **Preview العام / Staging** | آخر حالة مستقرة مدموجة في `main` | `Wardah-Staging` — حاليًا project ref `bhomjavdkzcvjyymzyla` | يطابق `main` المدموج فقط، لا HEAD لكل فرع |
| **Preview خاص بفرع/PR** | الفرع أو PR نفسه | Supabase branch/project معزول لذلك الاختبار عند وجود DB changes | يتبع ذلك PR فقط، ولا يُعتبر Staging الدائم |

قواعد التشغيل:

1. **Staging يطابق `main`، وليس آخر commit في أي فرع تطوير.** لا تُطبَّق عليه migration موجودة فقط في PR مفتوح.
2. أي PR واجهة فقط، ولا يعتمد على Schema/RPC جديدة، يمكنه استخدام Preview العام و`Wardah-Staging`.
3. أي PR يضيف أو يغيّر migration/RPC/RLS أو عقد قاعدة بيانات يحتاج بيئة Supabase معزولة وVercel Custom Preview Branch إذا كان الاختبار قبل الدمج مطلوبًا.
4. بعد دمج migration إلى `main`، حدّث Staging إلى نفس baseline/ledger المستقر ثم نفّذ smoke/acceptance؛ لا تجعل Staging يتقدم على `main`.
5. Production وPreview لا يشتركان في قيم Supabase. في Vercel يجب أن تكون `VITE_SUPABASE_URL` و`VITE_SUPABASE_ANON_KEY` scoped منفصلة لـProduction وPreview. أي branch-specific Preview قد يملك override خاصًا به.
6. لا تستخدم `service_role` أو أي secret إداري في متغير يبدأ بـ`VITE_`. مفاتيح Vite تصل إلى المتصفح؛ المسموح فقط Project URL وanon/publishable key مع RLS وحراس قاعدة البيانات.
7. لا تستخدم حسابات Production الحقيقية في Preview/Staging أو E2E.
8. قبل أي Redeploy للـPreview العام، تحقق أن Staging وصل إلى baseline المطلوب من `main` وأن الفجوات المعروفة مغلقة. قبل أي Redeploy لـProduction، تحقق من أن متغيراته تشير فقط إلى Supabase Production.
9. اسم مشروع Staging الدائم يجب أن يبقى واضحًا تنظيميًا (`Wardah-Staging` مفضل). تغيير الاسم لا يغيّر `project_ref` أو URL.

ملاحظة تاريخية: المشروع `bhomjavdkzcvjyymzyla` أُنشئ أصلًا كـ`Wardah-E2E-PR114-a77f6d2` لاختبار معزول، ثم اختير ليصبح Staging العام بعد التحقق والتحديث. لا يُعتبر جاهزًا تلقائيًا لمجرد تغيير اسمه؛ يجب إثبات تطابقه مع `main` المستقر قبل الاعتماد.

## Migration workflow

1. ابدأ من أحدث `main`.
2. اسم الملف إلزاميًا `NNN_snake_case.sql`، والاسم المرسل إلى `apply_migration` يساوي stem الملف كاملًا.
3. أضف migration جديدة؛ لا تغيّر migration مطبقة حيًا.
4. حدث runbook/status.
5. شغّل CI وFresh DB وMigration Governance.
6. راجع SQL أمنيًا ووظيفيًا.
7. **إذا اعتمدت الواجهة على RPC أو Schema جديدة، افصل التغيير إلى PRين: ادمج PR الـMigration المتوافقة للخلف أولًا، ثم طبّقها على Production وتحقق منها، وبعد ذلك فقط ادمج PR الواجهة التابعة لها** (انظر أدناه).
8. ادمج PR الـMigration إلى `main`.
9. طبّق على Production بالترتيب. **لا تطبّق أبدًا SQL غير موجودة في `main`.**
10. نفذ استعلامات التحقق وتأكد من ظهور الاسم القانوني مرة واحدة في السجل.
11. ادمج PR الواجهة التابعة (إن وُجد) بعد نجاح الخطوة 10.
12. حدّث Baseline بعد ظهور migration في سجل Production فقط عبر workflow المخصص وPR مستقل.

لا تعدّل أو تحذف صفوف `supabase_migrations.schema_migrations` لتجميل التاريخ؛ وثّق الاستثناء بدقة واجعل الحارس يرفض أي انحراف جديد.

### ترتيب النشر: `repository-first` للـMigration ثم `DB-first` للواجهة

الدمج ينشر الواجهة تلقائيًا عبر Vercel/Netlify، **بينما قاعدة البيانات لا تتغير بالدمج**. فأي واجهة مدموجة تستدعي RPC أو Schema لم تُطبَّق بعد تكون معطّلة عند كل مؤسسة تصل إليها. القاعدة الناتجة لها شقّان لا يُفصل أحدهما عن الآخر:

1. **`repository-first` للـMigration:** الملف يصل إلى `main` قبل تطبيقه على Production. سجل Production هو المرجع القانوني، لكن `Audit Production Migration Ledger` و`Generate Schema Baseline` يقرآن `main` ويطالبان بملف مطابق تمامًا لكل صف حي؛ فتطبيق SQL غير مدموجة يجعل Production متقدمًا على المستودع ويُفشل التدقيق، وإن تعذّر دمج الـPR لاحقًا يصبح التقدّم دائمًا بلا ملف يقابله.
2. **`DB-first` للواجهة:** لا تُدمج واجهة تعتمد على RPC أو Schema قبل تطبيق الـmigration على Production والتحقق منها.

الشقّان معًا يعنيان أن **الـmigration والواجهة التي تعتمد عليها لا يُدمجان في PR واحد**: PR قاعدة بيانات مستقل يُدمج ويُطبَّق ويُتحقَّق منه، ثم PR الواجهة التابعة له.

| الحالة | القرار |
|---|---|
| Migration بلا واجهة تابعة | **دمج DB PR → تطبيق → تحقق** |
| واجهة تعتمد على RPC أو Schema جديدة | **دمج DB PR مستقل → تطبيق وتحقق → دمج UI PR** |
| يتعذر تجهيز DB أولًا، والعلم مطفأ للجميع | أبقِ UI PR غير مدموج، أو جمّد العلم واضمن تطبيق DB قبل تفعيله. **ولا تطبّق SQL غير موجودة في `main` في أي حال** |
| العلم مفعّل لأي مؤسسة | **يُمنع** دمج UI PR حتى اكتمال DB PR وتطبيقه |

فحص العلم يحدد **نطاق الخطر** لا ترتيب النشر؛ فحالته قد تتغير بين الدمج والتطبيق، وإطفاؤه احتواء مؤقت لا بديل دائم عن هذا الترتيب:

```sql
SELECT org_id, value FROM public.org_settings WHERE key = '<flag_key>';
```

حدثت هذه الفجوة فعلًا مع Migration 148؛ التفاصيل في `docs/db/UOM_PARTIAL_RECEIPT_148_RUNBOOK.md` §3.
وحدثت مرة أخرى بوجه مقلوب مع Migration 170: دُمجت في `main` عبر PR #98 بينما ظل سجل
Production عند 169، فبقيت الثغرات الثلاث **حية بالكامل** طوال تلك النافذة حتى التطبيق
الفعلي في 2026-08-06. **الدمج يغلق الفجوة في المستودع لا في Production؛ خطوة التطبيق هي
الإصلاح نفسه لا متابعة اختيارية.** في المقابل التُزم الترتيب مع 171 (تطبيق وتحقق في
2026-08-06، ثم دمج واجهة `reports-insights` في 2026-08-08 عبر #106 وما بعده) — وهو
النموذج المتَّبع. التفاصيل في `docs/db/PERMISSION_HARDENING_170_173_CHAIN.md` §6.

## Secrets

- `SUPABASE_DB_URL`: baseline workflow + تدقيق سجل Production للقراءة فقط.
- `SONAR_TOKEN`: SonarCloud.
- E2E: staging URL وحسابات اختبار.

لا تطبع أو تحفظ كلمات المرور في الوثائق أو commits.
