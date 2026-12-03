# Migration 209 — محرك تكلفة المراحل (المتوسط المرجّح، #260)

**الحالة (2026-12-03):** في المستودع فقط على فرع Draft PR، **غير مدموجة وغير مطبّقة** على Staging أو Production أو أي مشروع
Supabase مستضاف. تشترط 208 (وبالتالي 207 و206 و205). الدمج والتطبيق على Staging وعلى Production قرارات منفصلة تحتاج تفويض المالك
كلٌّ على حدة.

- **التصميم المعتمد:** `docs/db/STAGE_COST_ENGINE_208_DESIGN.md` (اعتمده المالك عند `f3b13b95`، ودُمج عبر #340 في `05e80392`).
- **العقد والأرقام:** `docs/db/STAGE_COSTING_260_CONTRACT.md` و`docs/db/stage-cost-208/reference_208.py` (يلفّ
  `docs/db/stage-costing-260/reference_calculator.py`).
- **الترقيم:** التصميم يبقى باسم «208»؛ ملف SQL يأخذ 209 بقرار المالك (2026-12-03) لأن 208 هي إصلاح توقيت 207 (#341).

## 1) النطاق

ينفّذ 209 قرارات المالك د1–د4 وR1–R6 وC7 كما في التصميم:

| القرار | التنفيذ في 209 |
|---|---|
| د1 = 2 | `scrap_factor` لا يدخل التكلفة أبدًا؛ مرحلة لها قاعدة تالف وسطر لقطة بـ`scrap_factor > 0` تأخذ التحذير غير الحاجز `STAGE_COST_LOSS_BOUNDARY_REVIEW`. |
| د2 = 1 | التالف العادي = النسبة × الوحدات السليمة التي تجاوزت نقطة الفحص (التام + WIP آخر المدة المتجاوز لها). |
| د3 = 1 | المسودة تُحفظ دائمًا؛ الاعتماد يُرفض بـ`STAGE_COST_SCRAP_POLICY_UNSET` حين يوجد تالف ولا قاعدة على أي مستوى. قاعدة 0% قاعدة صريحة. |
| د4 = 2 | فئة تكلفتها غير صفرية ووحداتها المكافئة صفر تصير **فرق فترة معلّقًا** يحتاج حساب `MFG_PERIOD_VARIANCE` مربوطًا وتصنيفًا بسبب واعتمادًا صريحًا. **لا قبول آلي** ولا عتبة: 0.01 ريال يبقى معلّقًا كـ500. التكلفة السالبة تُرفض (`STAGE_COST_NEGATIVE_COST`) ولا تتحول إلى فرق. |
| C7 | المسودة تُحفظ مع فرق صرف غير مصنّف؛ الاعتماد يحتاج كل مفاتيح 207 للمرحلة مصنّفة **عند نهاية فترة الحساب** (المتوقع والصافي التراكميان حتى نهايتها). التصنيف يربط المفتاح والفترة والزوج المراجَع (تصنيف 207 بلا فترة يربط المفتاح والزوج). |
| R1 | قاعدة تالف واحدة، النافذة عند نهاية الفترة بتقويم المؤسسة؛ يُحفظ معرّفها ونسختها. |
| R2 | عدّ نهاية فترة مؤرخ لكل (أمر، مرحلة، فترة) يعتمده غير مسجّله؛ الصفر عدّ، والغياب يرفض المسودة (`STAGE_COST_PERIOD_COUNT_MISSING`). |
| R3 | سجلات بدء صريحة (إلى أول مرحلة) وتحويل (بين المراحل)، كلٌّ يعتمده غير مسجّله؛ التحويل يسحب من طبقات المخرجات التامة الأقدم أولًا، والباقي يبقى محتجزًا في طبقته. |
| R4 | معتمد فرق الفترة ومعتمد الحساب ليسا من صاغه؛ يجوز لشخص واحد حمل المفتاحين وكل اعتماد صفّ مستقل. |
| R5 | قائمة أسباب تصنيف فروق الفترة لكل مؤسسة، **فارغة عند التطبيق**؛ التصنيف والاعتماد خطوتان منفصلتان. |
| R6 | 209 يقرأ `stage_wip_log` (مطابقة المواد وحدود الفترة) ولا يكتبه، ولا يكتب `stage_costs`. |

**خارج النطاق (يبقى مستقلًا، مغلقًا أو غير مبني):** المجموعة هـ (اختيار فترة الإدخال المتأخر) — أي حساب يحتاجها يُرفض بـ
`STAGE_COST_LATE_PERIOD_UNDECIDED`؛ بوابة #230 (الترحيل وGL والإتمام)؛ FIFO (`STAGE_COST_FIFO_UNSUPPORTED`)؛ قيمة الخردة؛
OPEN-208-1..3. لا GL، لا حركة مخزون، لا كتابة على `stage_wip_log` أو `stage_costs`.

## 2) الكائنات وتسمية `_209`

أسماء الكائنات تحمل اللاحقة `_209` (رقم الـmigration) كما في 204–208؛ أسماء التصميم «`_208`» تقابلها واحدًا لواحد
(`rpc_calculate_stage_cost_208` ← `rpc_calculate_stage_cost_209`، وهكذا).

**جداول خاصة (14) في `wardah_internal`**، بلا منح للعملاء، append-only عبر triggers (`STAGE_COST_HISTORY_IMMUTABLE`) إلا انتقالات
الحالة الموثقة: `mfg_scrap_rules_209`، `mfg_stage_period_counts_209`، `mfg_stage_moves_209`، `mfg_stage_cost_calcs_209`،
`mfg_stage_cost_calc_sources_209`، `mfg_stage_cost_lines_209`، `mfg_stage_cost_layers_209`، `mfg_stage_transfer_lines_209`،
`mfg_issue_period_classifications_209`، `mfg_stage_period_variances_209`، `mfg_stage_period_variance_reasons_209`،
`mfg_stage_period_variance_classifications_209`، `mfg_stage_period_variance_approvals_209`، `mfg_stage_cost_calc_requests_209`
(سجل طلبات الحساب بمفتاح منع التكرار، §3أ).

**RPC عامة (12)**، `SECURITY DEFINER`، `EXECUTE` لـ`authenticated` فقط (مسحوبة من `PUBLIC` و`anon` و`service_role`):

| RPC | الحارس |
|---|---|
| `rpc_set_scrap_rule_209` | `manufacturing_settings_can_update_201` |
| `rpc_record_stage_period_count_209` / `rpc_decide_stage_period_count_209` | `manufacturing.stage_counts.record` / `.approve` (غير المسجّل) |
| `rpc_record_stage_move_209` / `rpc_decide_stage_move_209` | `manufacturing.stage_moves.record` / `.approve` (غير المسجّل) |
| `rpc_calculate_stage_cost_209` | `manufacturing.costing.calculate` |
| `rpc_approve_stage_cost_209` | `manufacturing.costing.approve` (غير الصائغ) |
| `rpc_add_stage_period_variance_reason_209` | `manufacturing_settings_can_update_201` |
| `rpc_classify_stage_period_variance_209` | `manufacturing.period_variances.classify` — **منح صريح فقط** |
| `rpc_approve_stage_period_variance_209` | `manufacturing.period_variances.approve` — **منح صريح فقط**، غير الصائغ |
| `rpc_classify_issue_variance_period_209` | `manufacturing.material_variances.classify` (منح صريح، حارس 207) |
| `rpc_get_stage_cost_209` | `manufacturing.orders.read` |

**مفاتيح جديدة (8):** `manufacturing.costing.calculate/approve`، `manufacturing.period_variances.classify/approve`،
`manufacturing.stage_counts.record/approve`، `manufacturing.stage_moves.record/approve`. مفتاحا فروق الفترة لا يمرّان بتجاوز Org Admin
أو Super Admin، ويُضافان إلى قائمة الأسماء التامة في `create_role_from_template` فلا يصلان إلى دور عبر توسيع wildcard.

**الاستبدال الوحيد:** `CREATE OR REPLACE` على `public.create_role_from_template` بعد تثبيت جسم 207 في preflight
(`md5(prosrc) = 3cba26961507de125836636957364f79`)؛ البصمة بعد 209 `e3f909146094e5bf1e70005ea5bd86fe`. لا تتغير أي دالة أو
جدول أو trigger أو منح من 204–208 (يثبته snapshot القبول، §4).

**ترتيب الأقفال:** قفل تقويم 206 المشترك ← قفل الأمر الاستشاري (206) ← صف الأمر `FOR UPDATE` ← صف `stage_wip_log` ← صفوف 209 /
مفاتيح 207. هو ترتيب ج4 الموثّق نفسه، ممتدًا.

**الحراسة:** `M209_ALREADY_APPLIED`، `M209_REQUIRES_M208`، `M209_PERMISSION_KEYS_PRESENT`، `M209_FROZEN_M207_TEMPLATE_DRIFT`،
`M209_REQUIRES_M204_METHOD_CHECK`؛ وpostflight يتحقق من المنح والمالك وغياب أي بذرة.

## 3) ترتيب بوابات الاعتماد

1. الحالة `calculated` وغير `stale`؛ المعتمد غير الصائغ (`STAGE_COST_SELF_APPROVAL_DENIED`).
2. مصادر المرحلة السابقة معتمدة وغير مستبدلة (`STAGE_COST_SOURCE_NOT_APPROVED` / `STAGE_COST_DEPENDENCY_STALE`)، ومدخلات الحساب نفسه لم
   تتغير، ثم **كل مصدر مباشر أو غير مباشر ما زالت مدخلاته الحية تطابق بصمته** (`STAGE_COST_SOURCE_INPUTS_CHANGED: source … (period …)`،
   أو رمز رفض فترة المصدر إن صار حسابها مرفوضًا، مثل `STAGE_COST_LATE_PERIOD_UNDECIDED`). أُضيف بعد المراجعة المستقلة (§3أ).
3. قاعدة تالف عند وجود تالف (`STAGE_COST_SCRAP_POLICY_UNSET`).
4. C7 عند نهاية الفترة (`STAGE_COST_ISSUE_VARIANCE_UNCLASSIFIED` / `STAGE_COST_ISSUE_VARIANCE_PAIR_CHANGED`).
5. كل فرق فترة مصنّف ومعتمد بالمبلغ نفسه وحسابه مربوط (`STAGE_COST_PERIOD_VARIANCE_UNCLASSIFIED` / `_NOT_APPROVED` /
   `_AMOUNT_CHANGED` / `STAGE_COST_VARIANCE_ACCOUNT_UNMAPPED`).

## 3أ) تصحيحات المراجعة المستقلة (2026-12-03)

- **P1 — مصدر معتمد تغيّرت مدخلاته:** كان الاعتماد يفحص حالة المصدر فقط. تصحيح عدّ نوفمبر واعتماد العدّ البديل لا يعيد حساب نوفمبر،
  فيبقى «معتمدًا» ويُبنى ديسمبر على رصيد آخر المدة القديم. صارت البوابة تجمع مدخلات كل مصدر مباشر وغير مباشر حيًا
  (`mfg_sc_ancestors_209` ثم `mfg_sc_gather_209`) وترفض عند اختلاف البصمة. المصدر المرحّل يخضع للفحص نفسه: إن تغيّرت مدخلاته
  يبقى التابع مرفوضًا (مغلقًا) حتى يحدد #230 والمجموعة هـ طريق العكس.
- **P2 — مفتاح منع التكرار عند ثبات الحساب:** كان المحرك يعيد `unchanged=true` دون تسجيل المفتاح، فإعادة استخدامه بعد تغيّر المدخلات
  كانت تحسب من جديد. كل طلب حساب يُسجَّل الآن في `mfg_stage_cost_calc_requests_209` مربوطًا بالنسخة التي أعادها (`created_new`
  يميز الإنشاء من الثبات)، والإعادة تعيد تلك النسخة دائمًا.
- الاختباران يفشلان على جسم 209 السابق ويمرّان بعد التصحيح (تحقق محلي على PostgreSQL 17).

## 4) القبول (Fresh DB على PostgreSQL 17)

Workflow: `.github/workflows/stage-cost-engine-209-acceptance.yml`. كل الخطوات على قاعدة جديدة داخل CI؛ **لا يلمس أي بيئة مستضافة**.

| الخطوة | الملف | ما تثبته |
|---|---|---|
| RED على 208 | `acceptance_209_stage_cost_engine.sql` | يفشل بـ`SC209_TABLE_COUNT` قبل 209. |
| التطبيق وإعادة التطبيق | `209_stage_cost_engine.sql` | معاملة واحدة يملكها المشغّل؛ إعادة التطبيق `M209_ALREADY_APPLIED`. |
| ثبات 204–208 | `acceptance_209_unchanged_snapshot.sql` | لقطة الدوال والـtriggers والمنح والسياسات قبل 209 وبعدها متطابقة حرفيًا (عدا كائنات `_209` و`create_role_from_template` ببصمتها الجديدة). |
| المطابقة حتى الهللة | `gen_209_parity_cases.py` + `acceptance_209_parity.sql` | كل استدعاء للحاسبة المرجعية في أمثلتها (E1–E10، A1–A4، A3c، T1، M1–M3b)، ومضاداتها (CX1–CX3)، و5,000 مرحلة عشوائية (بذرة 260)، و3,000 سحب تحويل (بذرة 2601): المخرجات، توزيع المكوّنات، طبقة التام، الوحدات المكافئة ووحدات التالف ككسور تامة، وكل رمز رفض. 8,030 حالة: 5,005 مرحلة، 3,007 سحب، 18 رفضًا، **0 فروق**. |
| القبول الوظيفي | `acceptance_209_stage_cost_engine.sql` (+ `acceptance_209_fixtures.sql`) | انظر الجدول التالي. |
| التزامن | `acceptance_209_concurrency.sh` | جلستان حقيقيتان؛ الثانية تنتظر القفل (≥1.5 ث) ولا جمود. |
| الانحدار | 206 (قبول + تزامن)، 207 (قبول + تزامن + backfill عبر 207→208→209)، 208، و11 حزمة قائمة | بلا تغيير. |

**ربط الحالات بالاختبارات (القبول الوظيفي):**

| الحالة | القسم / الوسم | الأرقام المثبتة |
|---|---|---|
| الكتالوج والمنح والقالب | `SC209_CATALOG_OK`، `SC209_TEMPLATE_OK` | 14 جدولًا خاصًا، 12 RPC لـ`authenticated` فقط، لا بذرة، المفتاحان الصريحان خارج wildcard. |
| E1 / A2، R2، R4 | `SC209_E1_A2_OK` | المحوّل 1,244,444، WIP 255,556؛ مواد 800,000/0/200,000؛ عمالة 177,778/0/22,222؛ أوفرهيد ماكينة 266,666/0/33,334. صلاحيات، فصل مسؤوليات، عزل مستأجر، idempotency، C7 عند نهاية الفترة، اعتمادية قديمة، إعادة حساب. |
| مراجعة P1 (مصدر تغيّرت مدخلاته) | `SC209_SOURCE_INPUTS_CHANGED_OK` | الأمر S1: نوفمبر معتمد، ديسمبر معتمد، يناير مسودة؛ عدّ نوفمبر البديل (تحويل 50% ← 40%) يُعتمد دون إعادة حساب نوفمبر ← بوابة ديسمبر ويناير (غير مباشر) `SOURCE_INPUTS_CHANGED` تسمّي نوفمبر، واعتماد يناير مرفوض؛ إعادة حساب نوفمبر تجعلهما stale، ثم تُعتمد السلسلة وتكلفة ديسمبر تتبع التصحيح. |
| مراجعة P2 (المفتاح عند ثبات الحساب) | داخل `SC209_E1_A2_OK` | مفتاح جديد يجد المدخلات ثابتة يُسجَّل مربوطًا بالنسخة 1؛ إعادته بعد تغيّر المدخلات تعيد النسخة 1 (`replayed`) ولا تنشئ نسخة. |
| T1 (R3) | `SC209_T1_OK` | تحويل 640 من 800: 995,555 (640,000 / 142,222 / 213,333)، والمحتجز 248,889؛ وحدات غير متوازنة؛ سحب زائد مرفوض. |
| M1 / M2 / M2b / M2c (د1، د2، د3، R1) | `SC209_M1_M2_OK` | M1: 1,253,351 / غير عادي 57,343 / WIP 45,306؛ M2b: 1,228,776 / 81,918 / 45,306؛ قواعد حسب المستوى ولقطة عند نهاية الفترة؛ `SCRAP_POLICY_UNSET`؛ تحذير `LOSS_BOUNDARY_REVIEW`. |
| A1 / M3 / M3b / A4 (د4، R2، R4، R5) | `SC209_D4_OK` | M3 فرق 50,000؛ M3b فرق 4,000 وWIP 30,000؛ A1 فرق هللة واحدة يبقى معلّقًا؛ تصنيف ثم اعتماد بخطوتين؛ حساب غير مربوط؛ عدّ مفقود؛ تكلفة سالبة مرفوضة (A4). |
| A3 / A3b / A3c (C7) | `SC209_A3_OK` | التصنيف عند نهاية كل فترة في الاتجاهين، وربط الزوج (A3c). |
| دفتر العقد §10 والمجموعة هـ | `SC209_LEDGER_GROUP_E_OK` | `DOWNSTREAM_POSTED`، `ALREADY_POSTED`، `LATE_PERIOD_UNDECIDED` بعد الاعتماد وبعد الإغلاق. |
| القراءة | `SC209_READ_OK` | خمس نسخ لحساب E بحالاتها. |
| R6 والتاريخ | `SC209_R6_HISTORY_OK` | لا كتابة على `stage_wip_log` أو `stage_costs`؛ التاريخ append-only (ومنه سجل الطلبات). |

**التزامن:**

| الحالة | ما يثبته |
|---|---|
| K1a / K1b | اعتماد الحساب ↔ اعتماد سجل إنتاج على الأمر نفسه، بالترتيبين؛ إعادة الحساب بعد الاعتماد ترفض `LATE_PERIOD_UNDECIDED`. |
| K2a / K2b | تصنيف الفترة (C7) ↔ اعتماد سجل على المفتاح نفسه، بالترتيبين. |
| K3a | مستلمان على طبقة واحدة: لا سحب زائد. |
| K4 | اعتماد فرق الفترة ↔ اعتماد الحساب. |

## 5) فروق موثّقة عن نص التصميم

- **E8 (إدخال يُعتمد بعد اعتماد الحساب):** صار رفضًا `STAGE_COST_LATE_PERIOD_UNDECIDED` لأن اختيار الفترة للإدخال المتأخر من
  المجموعة هـ غير المحسومة؛ يُغلق مغلقًا حتى قرار المالك.
- **`STAGE_COST_SOURCE_SUPERSEDED`:** معرّف ومحروس، لكنه غير قابل للوصول عبر RPC اليوم (المصدر المعتمد لا يُستبدل إلا بعد عكس لم يُبنَ
  في #230).
- **المواد السالبة في WIP:** قيد `stage_wip_log_cost_material_check` يمنعها في الجدول، فاختبار A4 يغطي التكلفة السالبة بمسارين:
  حركة صرف بلا تحديث WIP (`STAGE_COST_MATERIAL_MISMATCH`) واستدعاء الحساب الداخلي بعمالة سالبة (`STAGE_COST_NEGATIVE_COST`).
- **الترحيل:** لا مسار ترحيل في 209 (#230)؛ اختبارات `ALREADY_POSTED` و`DOWNSTREAM_POSTED` تحاكي الحالة `posted` بصلاحية المالك داخل
  معاملة الاختبار.

## 6) التطبيق (عند التفويض فقط)

لا يُطبَّق 209 قبل دمجه في `main` (repository-first)، ولا على Production قبل Staging المتطابق مع `main`. الترتيب: 205 ← 206 ← 207 ←
208 ← 209، كلٌّ مرة واحدة بمعاملة يملكها المشغّل (`psql --single-transaction`، الملف بلا BEGIN/COMMIT). قبل التطبيق: preflight
البصمات أعلاه، وتأكيد غياب المفاتيح الثمانية. بعده: postflight الملف، و`SELECT` على المنح، وعدّ الجداول الأربعة عشر فارغة، وثبات
بصمات 204–208.

تبقى المجموعة هـ وبوابة #230 وOPEN-208-1..3 قرارات مستقلة؛ تطبيق 209 لا يفتح كتابة تشغيلية ولا يرفع أي إيقاف قائم.
