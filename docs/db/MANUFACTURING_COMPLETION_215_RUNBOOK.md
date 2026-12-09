# Migration 215 — إكمال محاسبة التصنيع (#230): Runbook

**الملف:** `sql/migrations/215_manufacturing_completion.sql` (بعد 214 بالترتيب فقط).
**التصميم:** [`MANUFACTURING_COMPLETION_215_DESIGN.md`](MANUFACTURING_COMPLETION_215_DESIGN.md)، معتمد نهائيًا من المالك عند `58f8a33`
(2026-12-07 18:25Z) بقراراته س1–س8 وضوابط المراجعات الأربع.
**الحاسبة المرجعية:** [`manufacturing-completion-215/reference_215.py`](manufacturing-completion-215/reference_215.py) (257 فحصًا، 27 RED).
**الحالة:** في المستودع فقط على فرع Draft PR #353؛ **غير مدموجة وغير مطبّقة** على أي بيئة. لا تفعيل مالي.

## 1) ما تفعله 215 وما لا تفعله

- **الترحيل:** وحدة الترحيل حساب 209 معتمد واحد (`rpc_post_stage_cost_215`) أو كل حسابات أمر في فترة (`rpc_post_mo_period_215`).
  مصادر الحساب مرحّلة قبله (`MFG_POSTING_SOURCE_NOT_POSTED`). القيد غير المخزني بتاريخ نهاية فترة التحميل أو أول تاريخ مفتوح (د1–د3)،
  واستلام التام بتاريخ حركته (اليوم المحلي للمؤسسة). التحويل بين المراحل لا يكتب سطرًا في الدفتر (ك4).
- **دفتر WIP لكل (أمر، مرحلة):** `mfg_wip_stage_ledger_215`، والتحويل يُعترف به عند ترحيل حساب المرحلة **المستقبِلة** (§4.10a).
  هوية WIP لكل مرحلة تُفحص في نهاية كل معاملة ترحيل وإكمال (`MFG_WIP_STAGE_RECON_MISMATCH`).
- **استلام التام:** `on_period_costing` عند ترحيل حساب المرحلة الأخيرة، و`on_completion` استلام واحد عند الإكمال من كل الحسابات.
  المطابقة الثلاثية (§4.3.1): المعتمد (من الحسابات المصدرية نفسها) = المستند = حركة SLE الوحيدة، وحقول الحركة = المستند.
- **الإكمال:** `done` فقط عبر `rpc_complete_manufacturing_order_215`؛ مسارات done الأخرى (§4.7.1) مغلقة بحارس صف وحارس TRUNCATE وفحص مؤجل عند COMMIT،
  كلها `ENABLE ALWAYS` (§4.7.1). الإلغاء بعد أي ترحيل مرفوض.
- **`stage_costs`:** صف تزايدي لكل حساب مرحّل (ك8)؛ الكتابة المباشرة مغلقة للعملاء، والصف المرحّل غير قابل للتعديل أو الحذف أو TRUNCATE.
- **سياسة استلام التام (ك5):** قواعد على مسودة سياسة 205 (`rpc_set_mfg_fg_receipt_rules_215`) تنسخ إلى الإصدار عند اعتماده، وتثبيت لكل أمر
  عند حدث 204، وتثبيت لاحق صريح للأوامر الأقدم (`rpc_pin_mo_fg_receipt_policy_215`). `immediate_provisional` مرفوض حتى 217.
- **قراءة المعتمِد للقواعد (المراجعة 6):** `rpc_get_mfg_fg_receipt_rules_215(org, draft)` لقرّاء سياسة التكلفة ومعتمديها (حارس
  `rpc_get_mfg_cost_policy_205` نفسه): المراجعة، وبصمة الاعتماد (`payload_hash`)، والقواعد كما أُرفقت، و`rules_in_fingerprint`، ثم بعد الاعتماد
  الإصدار وقواعده المنسوخة. كلها من الصف نفسه في لقطة واحدة.
- **مخزن التام (ك7):** `rpc_set_mo_fg_warehouse_215`؛ مقفل بعد أول استلام.
- **الجاهزية والقراءة:** `rpc_mfg_completion_readiness_215` و`rpc_get_mo_completion_215` (قراءة فقط، بلا إصلاح).
- **المطابقة:** قسم WIP في `inventory_gl_recon_p2_214` صار: مادة السجلات حتى D + صفوف دفتر المراحل حتى D (تعديل مرتكز، بقية الجسم حرفي).

**لا تفعله:** لا تفتح أي مؤسسة على p2 (الترحيل يُرفض `MFG_POSTING_REQUIRES_INVENTORY_CUTOVER` قبل القطع)، ولا تتجاوز بوابات M214 وت10-ب وق9،
ولا تستبدل `rpc_subledger_gl_reconciliation` ولا `rpc_create_journal_entry`، ولا backfill للأوامر المنتهية قبلها، ولا 217 (المؤقت) ولا 219.

## 2) الكائنات

| النوع | الأسماء |
|---|---|
| جداول (`wardah_internal`) | `mfg_wip_account_pin_215`، `mfg_idempotency_keys_215`، `mfg_stage_cost_postings_215`، `mfg_fg_receipts_215`، `mfg_fg_receipt_sources_215`، `mfg_fg_receipt_rules_215`، `mfg_fg_receipt_draft_rules_215`، `mo_fg_receipt_pins_215`، `mfg_completions_215`، `mfg_wip_stage_ledger_215`، `mfg_completion_txn_markers_215`، `mfg_legacy_done_orders_215` — كلها append-only (`ENABLE ALWAYS`) عدا الماركرات |
| أعمدة إضافية | `manufacturing_orders.fg_warehouse_id`؛ `stage_costs.(stage_id, period_start, calc_id, posting_id, incremental_cost, abnormal_cost, period_variance_cost, ending_wip_cost, transferred_out_cost)` |
| فهارس | `stage_costs_calc_215` (فريد على `calc_id`)، `stage_costs_legacy_stage_215` (القيد التاريخي جزئيًا على `calc_id IS NULL`)، `stock_ledger_entries_fg_receipt_215` (حركة واحدة لكل مستند) |
| RPCs لـ`authenticated` فقط | التسعة في §1 (التاسعة `rpc_get_mfg_fg_receipt_rules_215`، المراجعة 6) |
| مفاتيح | `manufacturing.costing.post` (منح صريح فقط، خارج توسيع القوالب)، `manufacturing.orders.complete` |
| دور | `wardah_mfg_completion_215` (NOLOGIN) يملك دالة تسوية آثار 213 وحدها |
| عقد 214 | CHECK سجل `inventory_gl_system_entries_214.source` موسّع بـ`mfg_stage_posting` و`mfg_fg_receipt` (بتعريف القيد الحرفي) |

## 3) اختيارات تنفيذ موثقة (ضمن التصميم، للمراجعة المستقلة)

1. **قواعد الاستلام على المسودة:** جدول جانبي للمسودة + trigger على إدراج الإصدار (`zz_mfg_cost_policy_versions_fg_rules_215`) يعيد التحقق وينسخ؛
   لم تُستبدل دوال 205. الأمر الذي ثُبّت قبل 215 يحتاج التثبيت اللاحق (`late_pin`، بمفتاح `manufacturing.cost_policy.approve` وسبب).
2. **مصادر الاستلام:** جدول `mfg_fg_receipt_sources_215` بمفتاح أساسي على `calc_id`، فلا يدخل حساب في استلامين.
3. **ترتيب أسباب رفض الإكمال:** صف WIP مفتوح (`MFG_COMPLETE_WIP_ROW_OPEN`) يُبلَّغ قبل `MFG_COMPLETE_WIP_VALUE_REMAINS`.
4. **قيد `stage_costs` الفريد التاريخي** `(org_id, manufacturing_order_id, stage_number)` استُبدل بفهرس جزئي بالشرط نفسه على الصفوف القديمة
   (`calc_id IS NULL`)، لأن ك8 يكتب صفًا لكل حساب. نتيجة ذلك أن `public.upsert_stage_cost_core(...)` القديمة (التي تستعمل
   `ON CONFLICT (org_id, manufacturing_order_id, stage_number)`) كانت ستفشل بـ`42P10`. **قرار المالك (المراجعة 5):** أُوقفت صراحةً برفض
   مسمّى `STAGE_COSTS_LEGACY_UPSERT_RETIRED_215` (`0A000`) عبر `CREATE OR REPLACE` بالتوقيع والنتيجة والامتيازات نفسها (postgres
   وservice_role فقط)، بعد تثبيت بصمة جسمها من 120 في preflight (`M215_FROZEN_UPSERT_STAGE_COST_CORE_DRIFT`). المستهلكون المحصورون: الغلاف
   `public.upsert_stage_cost` (من 120، EXECUTE لـauthenticated، يتحقق من العضوية ثم يفوّض للنواة، فيرفض الآن بالاسم نفسه)؛ لا دالة أخرى
   في القاعدة؛ في الواجهة `process-costing-service.upsertStageCost` يرمي `StageCostingUnavailableError` قبل أي نداء، و`upsertStageCostRecord`
   في المستودع يكتب `stage_costs` مباشرة وهي كتابة أغلقتها 215 للعملاء. على 397befc كان الغلاف يفشل أصلًا قبل الكتابة
   (`42702 column reference "costing_method" is ambiguous`). صفوف `stage_costs` التي كتبتها لا تُمس.
10. **المراجعة 5 — P1-1:** `rpc_set_mfg_fg_receipt_rules_215` ترفع رقم مراجعة المسودة +1 وتغيّر بصمتها إلى
    `md5([payload, expected_latest_version_no, rules])` (`mfg_fg_draft_hash_215`؛ حارس 205 يقبل +1 مع بصمة متغيرة بالضبط)، فاعتماد القراءة
    السابقة للقواعد يُرفض `COST_POLICY_DRAFT_REVISION_CONFLICT`. trigger `zz_mfg_cost_policy_drafts_fg_hash_215` يبقي القواعد في البصمة بعد
    أي تعديل 205 لاحق، وtrigger الإصدار يرفض قواعد خارج البصمة المعتمدة `MFG_FG_POLICY_RULES_NOT_IN_APPROVED_REVISION`. لم تُستبدل دوال 205.
11. **المراجعة 5 — P1-2:** الإكمال يرفض `MFG_COMPLETE_UNCOSTED_ENTRY: <النوع> <المرحلة> <الشهر>` إن وُجد مدخل معتمد بلا حساب مرحّل لـ(مرحلته،
    فترة تحميله): سجل إنتاج، مدخل عمالة أو ماكينة (مدخل `count` لا يقرؤه 209)، حركة مرحلة (المرحلتان)، عدّ فترة
    (`mfg_uncosted_entries_215`). فترة التحميل هي ما كتبته 213 عند الاعتماد (والصف القديم بلا فترة: شهر التنفيذ). يجري تحت قفل الأمر نفسه الذي
    تأخذه اعتمادات 206/209/213، فالتزامن مرتّب بالاتجاهين.
12. **المراجعة 5 — P2:** كل إصدار سياسة تكلفة يُنشأ بعد 215 يُرفض بلا قواعد (`MFG_FG_POLICY_COMPANY_DEFAULT_REQUIRED`، والتحقق يشترط قاعدة
    شركة واحدة). الاستثناء التاريخي محصور في جدول `mfg_fg_historical_versions_215` الذي يُملأ مرة واحدة عند التطبيق بكل الإصدارات القائمة، ثم
    يُغلق (لا إدراج ولا تعديل ولا حذف ولا TRUNCATE). أمر مثبت على إصدار بلا قواعد ليس تاريخيًا يُرفض عند حدث التثبيت وفي التثبيت اللاحق
    (`MFG_FG_POLICY_VERSION_WITHOUT_RULES`)؛ والتثبيت اللاحق بخيار صريح للإصدارات التاريخية وحدها. مسار 204 المباشر
    (`rpc_create_mfg_cost_policy_version`) يُرفض بالقاعدة نفسها لأنه لا يحمل قواعد.
13. **المراجعة 6 — قراءة المعتمِد:** 205 لا تعرض القواعد ولا البصمة (جداولها في `wardah_internal`)، فكان المعتمِد يعتمد مراجعةً لا يرى قواعدها.
    الـRPC الجديدة تعيد المراجعة والبصمة والقواعد معًا؛ والمعتمِد يمرّر المراجعة نفسها إلى `rpc_approve_mfg_cost_policy_draft_205`، فأي قواعد تُرفق
    بعد قراءته ترفع المراجعة وتُرفض موافقته (`COST_POLICY_DRAFT_REVISION_CONFLICT`). بعد الاعتماد تعيد قواعد الإصدار من
    `mfg_fg_receipt_rules_215` لتُطابق بما قُرئ.
14. **المراجعة 6 — عقد إعادة إنشاء المسودة:** إرفاق القواعد يغيّر `payload_hash`، و205 كانت تقارن الطلب بـ`payload_hash` فترفض إعادة الطلب الأصلي
    بعد القواعد (`COST_POLICY_IDEMPOTENCY_CONFLICT`). العقد الآن (`CREATE OR REPLACE` على `rpc_create_mfg_cost_policy_draft_205` ببصمة
    `1a800462…` في preflight، والتغيير في المقارنة وحدها):
    - **إعادة** = المفتاح نفسه + المنشئ نفسه + مسودة إصدار + محتوى الطلب (payload، رقم آخر إصدار متوقع) = محتوى المسودة نفسه، يُقارن بـ
      `md5([payload, expected])` المحسوب من المسودة لا بـ`payload_hash`. تعيد المسودة نفسها بحالتها ومراجعتها الحاليتين (`replayed: true`،
      و`fg_receipt_rules_attached`)، بلا مسودة جديدة ولا سطر تدقيق، والقواعد والبصمة كما هي. تسري قبل الاعتماد وبعده.
    - **تعارض** (`COST_POLICY_IDEMPOTENCY_CONFLICT`) = محتوى مختلف، أو منشئ آخر، أو محتوى أصلي بعد تعديل 205 غيّر payload (عقد 205 كما هو).
    - القواعد ليست جزءًا من طلب الإنشاء، فلا تجعل الإعادة تعارضًا، والإعادة لا تغيّرها. بلا قواعد المقارنة مطابقة لـ205 حرفيًا.
5. **الفحص المؤجل للإكمال** يُصفّ فقط لصف يصبح `done` (`WHEN (normalize_mo_status(NEW.status) IS NOT DISTINCT FROM 'done')`)؛ القاعدة
   نفسها (الدالة تعيد قراءة الصف عند COMMIT) بلا حدث مؤجل لكل تحديث أمر عادي (كان يمنع `ALTER TABLE` لاحقًا في المعاملة نفسها).
6. **كاتب SLE الاستلام يأخذ بوابة 214 بنفسه** (قابلة لإعادة الدخول)، فيعدّه تقرير القطع 214 كاتبًا محوّلًا؛ ويثبت ذلك postflight
   (`M215_POSTFLIGHT_UNCONVERTED_WRITER`).
7. **الامتيازات** صريحة لكل دالة (`REVOKE`/`GRANT` بلا كتلة DO)، فيتحقق منها `check_definer_guards.py`.
8. **trigger أوامر العمل → حالة الأمر** غير مربوط في السلسلة (والدالة `update_mo_status_from_work_orders` تفشل `42702`)؛ القبول يثبت عدم
   ربطه، وأي ربط لاحق يمر عبر حارس 215.
9. **قسم المطابقة القديم** في `rpc_subledger_gl_reconciliation` (الأوامر المفتوحة من `stage_costs.total_cost`) يعرض الإجمالي التراكمي
   (21,000.00 في مثال المالك) غير متوازن، بينما طريقة p2 (`method = p2`) متوازنة. لم يُغيَّر (عقد 214)؛ المرجع هو قسم p2.

## 4) البصمات

`scripts/ci/fresh-db/acceptance_215_fingerprints.sql` → `acceptance_215_fingerprints.expected` (148 سطرًا): كل دالة `_215` (38)، وكل دوال
209 و213 و214، والناشر المسجّل المشترك، و`rpc_subledger_gl_reconciliation` (`5427c7dd…`)، و`rpc_create_journal_entry`، والإكمال القديم،
و`upsert_stage_cost_core` (151 سطرًا بعد المراجعة 5: +3 دوال `_215`؛ 153 بعد المراجعة 6: +`rpc_get_mfg_fg_receipt_rules_215` و
`rpc_create_mfg_cost_policy_draft_205`). الـworkflow يثبت أن ثلاثة أجسام فقط من قبل 215 تغيّرت:
`wardah_internal.inventory_gl_recon_p2_214(uuid,date)` و`public.upsert_stage_cost_core(...)` (من `c3db48c8…` إلى الرفض المسمّى) و
`public.rpc_create_mfg_cost_policy_draft_205(...)` (من `1a800462…`، مقارنة الإعادة، المراجعة 6).

## 5) الجاهزية (`rpc_mfg_completion_readiness_215`)

بنود مانعة: لا قطع 214، خرائط ناقصة أو WIP متباعد، تغيّر حساب WIP المثبت، حراس الإكمال غير مفعلة ALWAYS، أمر `done` بلا إكمال (غير مسجل
قبل 215)، مخزن تام أو تثبيت سياسة ناقص، إصدار سياسة بلا قواعد، فترة محاسبية غير معرّفة، عدم تطابق WIP المراحل أو مطابقة غير مفسّرة.
معلومات: حسابات معتمدة غير مرحّلة، آثار 213 مفتوحة (تكلفة / كمية منفصلتان)، أوامر منتهية قبل 215، صفوف `stage_costs` قديمة.

## 6) الاختبارات (PostgreSQL 17 في CI؛ محليًا PG16)

| الملف | المحتوى | النتيجة المحلية |
|---|---|---|
| `acceptance_215_completion.sql` | كتالوج وامتيازات؛ W1–W7 (13,500 = 11,800 + 1,400 + 300، لا عدّ مزدوج)؛ N1–N5؛ A1–A7؛ R؛ M؛ D؛ C (`on_completion`)؛ مسارات done؛ الجاهزية | 306 فحوص |
| `acceptance_215_fg_receipt_match.sql` | SQL-T1..T5، U1..U3، U2b على السياستين بحقن الأعطال داخل probe يُتراجع دائمًا، مع مقارنة البصمة والأجسام والفهرس؛ RED للجسمين المرفوضين (79/21 يمر و81 وحدة في bin) | 209 فحوص |
| `acceptance_215_sessions.sh` | جلسات حقيقية: K1/K1s ترحيل الحساب نفسه، K2/K2s إكمال/إكمال، K3/K3r ترحيل/إكمال بالترتيبين؛ K4/K4r اعتماد عمالة ديسمبر/إكمال بالترتيبين (K4: الإكمال ينتظر ثم `MFG_COMPLETE_UNCOSTED_ENTRY`؛ K4r: العمالة تنتظر ثم تُرفض أو تُسجل أثرًا متأخرًا مفتوحًا، لا تضيع)؛ COMMIT فعلي: C1 done بلا إكمال، C2 (U2b) `INVENTORY_GL_POSTING_MISSING`، C3 TRUNCATE، C4 مطابقة متوازنة | OK |
| `acceptance_215_review5.sql` | المراجعة 5: D1–D4 (P1-1)، L0–L5 (P1-2، منها عمالة ديسمبر 500.00)، E1–E4 (P2)، S1–S4 (upsert القديمة)؛ كل حالة في معاملة فرعية يُتراجع عنها | 18 حالة؛ على 397befc يفشل 13 منها (خطوة CI «RED on 397befc») |
| `acceptance_215_review6.sql` | المراجعة 6: V1 قراءة المعتمِد لقواعد الشركة والفئة والصنف بالمراجعة والبصمة ثم الاعتماد ومطابقة قواعد الإصدار، V2 قراءة قبل القواعد ثم رفض اعتمادها، V3 من يقرأ (عضو عادي مرفوض، حامل مفتاح الاعتماد وحده يقرأ، مسؤول مؤسسة أخرى لا يجد المسودة)؛ P1–P5 عقد الإعادة | 8 حالات؛ على 4097223 يفشل 5 منها (V1–V3، P1، P4؛ خطوة CI «RED on 4097223») |
| `acceptance_215_parity.py` | أرقام الحاسبة = الأرقام المثبتة في القبول (10 أرقام حتى الهللة) | OK |
| `acceptance_215_regression_exceptions.sh` | §7 | OK محليًا عدا فرق ترتيب نصي في 209 (collation `C.UTF-8` محليًا) |

RED على 214: ملفا القبول يرفضان `MC215_NOT_APPLIED`. إعادة التطبيق: `M215_ALREADY_APPLIED`.
الحزم السابقة (144–213 و214 كاملة وتزامن 210/211/212/214) تمر دون تغيير على 215، عدا ما في §7. محليًا يفشل 185 (`MAINTAIN` غير موجود في
PG16) و195 (`auth_org_id`) على 214 و215 معًا — فرق بيئة لا أثر 215.

## 7) الاستثناء الموثق

حزم سابقة تحاكي خطوات صارت 215 تملكها حصرًا، فترفضها 215 عمدًا:
- حزمة 206 (البند 2 «الأمر أُغلق») وسكربت تزامن 206 (الترتيب 4) وما بعدهما تغلق أمرًا بتحديث مباشر `status = 'done'` (ن4،
  `MFG_DONE_REQUIRES_COMPLETION_215`).
- حزمة 209 تضع حسابًا في `posted` مباشرة (تحاكي الترحيل اللاحق)، و215 لا تقبل `posted` إلا مع صف ترحيلها (`MFG_POSTED_REQUIRES_POSTING_215`).

يشغّل `acceptance_215_regression_exceptions.sh` سكربت استثناءات 214 كما هو، ثم تزامن 206، على نسخة عُطّلت فيها هذه الثلاثة وحدها:
`zz_manufacturing_orders_done_guard_215`، `zz_manufacturing_orders_done_commit_215`، `zz_mfg_stage_cost_calcs_209_posted_requires_215`؛
كل كائنات 215 الأخرى مفعلة.

**المراجعة 5 (P2):** الحزم السابقة لـ215 تعتمد إصدارات سياسة بلا قواعد استلام، وهو ما ترفضه 215 الآن عمدًا لكل إصدار جديد: حزم 205 و213
(والمراجعة 3) و214 (صرف المواد، الحسابات الجديدة، الحسابات القابلة للترحيل، تقرير القطع، مراجعة إقفال التقريب، Backflush GL)، وسكربتا
تزامن 211 و214 وجلسات 214. تجري دون تغيير على نسخة أعيد فيها سطر الرفض الوحيد في دالتي trigger الإصدار وحدث التثبيت إلى سلوك 397befc
(`p2_patch`: استبدال جسم لا تعطيل trigger، لأن حزمة 213 تعيد تفعيل كل triggers المستخدم على الجدولين). وتُطبّق الرقعة كذلك على نسخة
استثناءات 214 أعلاه.

**قرار المالك (2026-12-09):** الاستثناء مقبول مؤقتًا على قواعد الاختبار المعزولة فقط. **متابعة مسجلة:** إزالته بتحديث fixtures تلك الحزم
لترفق قاعدة الشركة بكل مسودة إصدار (`rpc_set_mfg_fg_receipt_rules_215`) قبل الاعتماد، ثم حذف `p2_patch` من السكربت — Issue #354.

## 8) قبل أي تطبيق (غير مفوّض)

لا دمج ولا Staging ولا Production دون تفويض منفصل. قبل أي تطبيق: سطر 214 في السجل والبصمات على البيئة الهدف، ثم سطر 215 مرة واحدة،
ثم postflight 215 (مدمج في الملف) وبصمات §4. التفعيل المالي يبقى ممنوعًا حتى القطع 214 وت10-ب وق9.
