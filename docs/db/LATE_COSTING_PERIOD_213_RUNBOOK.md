# Migration 213 — فترة التحميل المنفصلة عن فترة التنفيذ، والتجميد حسب السبب، وتسويات الكمية المتأخرة (المجموعة هـ)

**الحالة:** في المستودع فقط، على فرع Draft PR #347. **غير مدموجة وغير مطبّقة على أي بيئة.** الدمج والتطبيق على Staging وProduction يحتاج كل
منها تفويضًا منفصلًا من المالك.
**الملف:** `sql/migrations/213_late_costing_period.sql`.
**التصميم المعتمد:** [LATE_COSTING_PERIOD_213_DESIGN.md](LATE_COSTING_PERIOD_213_DESIGN.md) عند `1134342d` (اعتماد المالك 2026-12-05 16:09 بتوقيت
الرياض: ق1–ق7 الخيار (أ)، التعديلات م1–م6، إصلاحا المراجعة الثانية P1 وP2، تفرد المرجع على مستوى المؤسسة، وإعادة استخدام مرجع حركة مرفوضة مع
بقاء سجلها للتدقيق).
**الحاسبة المرجعية:** `docs/db/late-costing-period-213/reference_213.py` (rev=1 يُظهر عيوب `56a0c29a`، rev=2 أخضر)، وأمثلة المجموعة هـ
`docs/db/group-e-230/examples_e_230.py`.
**القبول:** `.github/workflows/late-costing-period-213-acceptance.yml`.
**الترتيب:** بعد 212 مباشرة، وتشترطها (`M213_REQUIRES_M212`) وتثبّت بصمات 12 جسمًا قبل الاستبدال (`M213_FROZEN_<tag>_DRIFT`).

---

## 1) شروط المالك عند تفويض التنفيذ (2026-12-05) وأين تُثبت

| الشرط | الإثبات |
|---|---|
| تغطية كل بنود القبول في §8 من التصميم | `acceptance_213_late_costing_period.sql` (البنود 1–7 و9–16 و18–21 في جلسة واحدة، 15 قسمًا و19 علامة `LC213_*_OK`)؛ البنود 7 و17 و19 و21 بجلستين في `acceptance_213_concurrency.sh`؛ البند 8 (RED) في `acceptance_213_red_probe.sql`؛ البند 22 في خطوتي الانحدار |
| تزامن بجلستين حقيقيتين على PostgreSQL 17 | `acceptance_213_concurrency.sh`: 11 زوجًا، كل جلسة ثانية تنتظر قفل الأولى فعلًا (يُثبت من `pg_locks`/`pg_stat_activity` بانتظار ≥ 1.5 ثانية) ثم تُقاس النتيجة بعد الالتزام: م3 بالترتيبين على أمرين (لا يتجاوز المحجوز 200 أبدًا)، P1 (اعتماد مقابل رفض، ومقابل سحب، ورفض أ مقابل اعتماد ب، بجدول §4.4.4 حرفيًا)، E1-7 (مدخل متأخر مقابل اعتماد حساب شهره، بالترتيبين، ولا حالة ثالثة)، ومرجع واحد على أمرين في اللحظة نفسها |
| مطابقة النتائج مع الحاسبة المرجعية | كل رقم في القبول من الحاسبتين حرفيًا حتى الهللة (EH1 = 10,710.00/1,265.00؛ Q-A = 13,500.00/1,250.00؛ Q-B = 10,430.00/1,245.00؛ EH4 = 520.00؛ R1 120+500=520+100؛ R3 150 ثم 200)؛ والحاسبتان تعملان في أول خطوة من الـworkflow؛ وparity محرك 209 (5,005 حسابات و3,007 سحبًا) بلا فرق بعد 213 |
| عزل المؤسسات والصلاحيات الصريحة ومنع تجاوزها | القسم 13 من القبول: مؤسسة أخرى `NOT_ORG_MEMBER`، بلا مستخدم `NOT_AUTHENTICATED`، مسؤول المؤسسة يسجّل ولا يعتمد (`MFG_LATE_EXPLICIT_GRANT_REQUIRED`)، منح منتهٍ ودور غير نشط وعضوية غير نشطة مرفوضة، `anon` بلا تنفيذ؛ المفتاح الصريح خارج توسيع القوالب؛ المعتمد لا يكون المسجّل |
| تقرير الجاهزية والـrunbook | §5 من هذه الوثيقة، و`acceptance_213_readiness.sh` |
| Draft حتى CI والمراجعة المستقلة؛ لا دمج ولا تطبيق | PR #347 يبقى Draft |

RED: على 212 يرفض القبول (`LC213_NOT_APPLIED`)، ويجد المسبار سبع نتائج بالضبط: الحالة 1 (ديسمبر بلا العمالة المتأخرة 10,430.00 بدل 10,710.00،
وإعادة حساب نوفمبر مرفوضة `STAGE_COST_LATE_PERIOD_UNDECIDED`)، الحالة 2 (الصرف الآلي على صف ديسمبر، وحساب نوفمبر مرفوض)، الحالة 4 (السجل المتأخر
يُعتمد بلا تسوية، وحساب نوفمبر مرفوض)، وP2 (`rpc_record_stage_move_209` مفتوحة للعميل). والمسبار نفسه أخضر بعد 213. نصفا RED للبندين 19 و21 قواعد
تصميم `56a0c29a` الذي لا SQL له، فتُظهرهما الحاسبة بـ`rev=1`.

---

## 2) ما تغيّره 213

| # | الكائن | التغيير |
|---|---|---|
| 1 | `mfg_production_records_206` و`mfg_production_inputs_206` | ثلاثة أعمدة nullable: `costing_period_start`، `costing_period_basis` (`execution`/`routed_cost`/`reconciled_qty`)، `late_qty_reconciliation_id`؛ قيد فحص؛ trigger `*_costing_once_213` يكتبها مرة واحدة مع الاعتماد (`submitted → approved`) ولا يغيّرها أحد بعد ذلك ولو المالك (`MFG_COSTING_PERIOD_IMMUTABLE`)، ولا اعتماد بلاها (`MFG_COSTING_PERIOD_MISSING`). الصفوف القائمة NULL (لا backfill، ق1) |
| 2 | `rpc_transition_production_entry_206` | الاعتماد يحدد فترة التحميل تحت قفل الأمر (`mfg_costing_place_213`)؛ الرفض والسحب يحرّران التسوية المعتمدة غير المستهلكة (P1) |
| 3 | `mfg_production_immutable_206` | الأعمدة الثلاثة تنضم إلى قائمة أعمدة سير العمل (تتغير مع الانتقال فقط) |
| 4 | `mfg_late_qty_reconciliations_213` (جديد) + RPC التسجيل والقرار | التسوية بمصدر وهدف مثبّتين وسلسلة مصادر، سقف تراكمي تحت القفل، حالات `recorded/approved/rejected/withdrawn/released`، append-only بحارس |
| 5 | `mfg_backflush_on_approve_207` | الصرف الآلي على صف WIP فترة التحميل (الشهر الحالي كما في 211؛ شهر سابق: صفه المفتوح، وإلا `MFG_LATE_QTY_WIP_ROW_CLOSED`/`MISSING`) |
| 6 | `mfg_sc_gather_209` و`mfg_sc_issue_period_209` | القراءة بـ`COALESCE(costing_period_start, execution_period_start)`؛ الصف القديم المتأخر `STAGE_COST_LATE_LEGACY_ENTRY` بدل `UNDECIDED`؛ ثابت دفاعي `STAGE_COST_COSTING_PERIOD_INVARIANT` |
| 7 | `mfg_stage_moves_209` + `rpc_record_stage_move_213` (جديدة) | مدخل واحد للحركات العادية والمتأخرة بمرجع إلزامي فريد في المؤسسة بين غير المرفوضة (فهرس فريد على `(org_id, wardah_internal.mfg_move_ref_key_213(source_ref))` للحركات غير المرفوضة، والمفتاح نفسه في فحص التكرار وإعادة الفحص عند الاعتماد، §9)؛ التشابه تحذير بتأكيد موثق؛ `rpc_record_stage_move_209` مسحوبة من العملاء، وtrigger يرفض أي إدراج بلا مرجع |
| 8 | `rpc_decide_stage_move_209` و`rpc_decide_stage_period_count_209` | اعتماد حركة أو عدّ في فترة مجمّدة `MFG_LATE_QTY_PERIOD_FROZEN`؛ الحركة على أمر منتهٍ تُدرج في سجل الآثار |
| 9 | `mfg_closed_order_late_effects_213` (جديد) + `rpc_list_closed_order_late_effects_213` | كل اعتماد على أمر `done` يكتب صف أثر `open` في المعاملة نفسها؛ التسوية محجوزة لمسار 215 (دور مالك + GUC)، فلا يُسوّى شيء في 213 |
| 10 | `permissions` + `create_role_from_template` | `manufacturing.late_quantity.record` (`has_permission`) و`manufacturing.late_quantity.approve` (منح صريح فقط، خارج توسيع القوالب) |

لا تغيير على: أي صف قائم، الواجهة، القيود، `stage_costs`، أي منح لأي دور.

---

## 3) قرارات التنفيذ (داخل حدود التصميم المعتمد)

1. **ترتيب المشغّلات:** trigger الثبات في 213 مسمّى ليسبق trigger الثبات في 206 (مشغّلات BEFORE تعمل بترتيب الاسم)، فتغيير فترة التحميل يُرفض برمزه
   هو `MFG_COSTING_PERIOD_IMMUTABLE` لا برمز 206 العام.
2. **العمود المولَّد `units`** في جدول التسويات يظهر NULL داخل `NEW` في مشغّل BEFORE؛ حارس الجدول يستثنيه من كل مقارنة (اكتُشف أثناء القبول: اعتماد
   التسوية كان يُرفض `IMMUTABLE`).
3. **مدخل العدّ (`input_kind = 'count'`)** لا يقرؤه 209، ويتبع توجيه ساعات العمل نفسه (أول شهر غير مجمّد) فلا يعلق خلف شهر مجمّد.
4. **تصحيح 207 (X2):** سلسلة التصحيح تبقى في فترة تحميل الأصل؛ إن كانت مجمّدة ← `MFG_LATE_CORRECTION_PERIOD_FROZEN` (ق6)؛ وتصحيح سجل مسوّى لا يتجاوز
   وحدات التسوية (`MFG_LATE_RECONCILIATION_CAP_EXCEEDED: correction`).
5. **لا مقارنة طوابع زمنية لصفوف 213:** قاعدة 209 «اعتُمد بعد اعتماد الحساب» تبقى للصفوف القديمة فقط؛ صفوف 213 تُحمى بالتحديد تحت القفل وبوابة
   البصمة، والثابت الوحيد الإضافي هو أن الصرف الآلي على صف فترة التحميل.
6. **دور تسوية الآثار في 215:** `wardah_mfg_completion_215` مع GUC `wardah.mfg_closed_effect_settle_215` باسم الصف (نمط 169/202). 213 لا تنشئ الدور.
7. **رموز جديدة:** `MFG_LATE_*` (التسويات والصلاحيات والفترات)، `MFG_MOVE_SOURCE_REF_REQUIRED/DUPLICATE`، `MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED`،
   `MFG_COSTING_PERIOD_*`، `MFG_CLOSED_ORDER_EFFECT_*`، `STAGE_COST_LATE_LEGACY_ENTRY`، `STAGE_COST_COSTING_PERIOD_INVARIANT`.

---

## 4) البصمات (`md5(prosrc)`)

**قبل 213** (يتحقق منها preflight، وأي اختلاف يوقف التطبيق): الأجسام الاثنا عشر في رأس الـmigration (`M213_FROZEN_<tag>_DRIFT`).

**بعد 213** (الدوال الجديدة والمستبدلة والمثبّتة بلا تغيير؛ يتحقق منها الـworkflow؛ محدَّثة بعد إصلاحات المراجعة الثالثة §9):

| الدالة | md5 |
|---|---|
| `public.create_role_from_template(uuid,uuid,character varying,uuid)` | `2a879b3e5aba8a3b232dd2324e414f7c` |
| `public.rpc_decide_late_qty_reconciliation_213(uuid,uuid,text,text)` | `4ec9a67bbd94cae24e09f97a3a40938c` |
| `public.rpc_decide_stage_move_209(uuid,uuid,text,text)` | `2cff05691529c586c401b177e1a48bef` |
| `public.rpc_decide_stage_period_count_209(uuid,uuid,text,text)` | `94ded4951d5b2bedf46263b3940b9bff` |
| `public.rpc_list_closed_order_late_effects_213(uuid,text)` | `b5932b5890c5acbaf559bc839a699a9d` |
| `public.rpc_record_late_qty_reconciliation_213(uuid,uuid,text,uuid)` | `947bdd56896626d3324075b39e38b0c7` |
| `public.rpc_record_stage_move_209(uuid,uuid,text,uuid,uuid,date,numeric,date,text,uuid)` | `1f28d3908cb32f577f2ab65fd6286f74` |
| `public.rpc_record_stage_move_213(uuid,uuid,text,uuid,uuid,date,numeric,date,text,text,text,uuid)` | `28080617f20c1324702069cc4b02e80c` |
| `public.rpc_transition_production_entry_206(uuid,text,uuid,text,text)` | `4ae3448264254a873450f39a9f23984d` |
| `wardah_internal.mfg_backflush_on_approve_207(uuid,uuid)` | `a5c0635e16c919aa1486d499d9ab0b59` |
| `wardah_internal.mfg_closed_effect_guard_213()` | `f53d8ef7bd4e5ed015bcd614ac22180b` |
| `wardah_internal.mfg_costing_freeze_213(uuid,uuid,date)` | `59ea12fe1e7b19f36e10b5b7543a1983` |
| `wardah_internal.mfg_costing_frozen_213(uuid,uuid,date)` | `0b149b3e392436c3919282292ccde250` |
| `wardah_internal.mfg_costing_period_for_cost_213(uuid,uuid,uuid,date)` | `76637ff1f36e7f33ce5b183921177418` |
| `wardah_internal.mfg_costing_period_once_213()` | `4058c410a948d59cc3483666c0de049b` |
| `wardah_internal.mfg_costing_place_213(uuid,text,uuid)` | `883686dd04465aeb2fa13c83550d8a7c` |
| `wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)` | `b42cc3e8363125d86a20e4175b33e83f` |
| `wardah_internal.mfg_issue_lock_wip_period_213(uuid,uuid,uuid,date,uuid[])` | `c9414564ad655f289592b74a99c7fd25` |
| `wardah_internal.mfg_late_recon_chain_213(uuid,uuid,date,date)` | `811179326ead4b4d484af1d1a552cfce` |
| `wardah_internal.mfg_late_recon_check_cap_213(uuid,uuid,uuid,jsonb,numeric)` | `9b8c5e898eb1455f1e0bfe3ea19cb84a` |
| `wardah_internal.mfg_late_recon_check_pinned_213(uuid,wardah_internal.mfg_late_qty_reconciliations_213)` | `716d70bf648636f4a873b17655030293` |
| `wardah_internal.mfg_late_recon_guard_213()` | `0749f895c7033106d4784654127dc69b` |
| `wardah_internal.mfg_late_release_213(uuid,uuid,text)` | `7a2e6b05a5ccd79eeb87a7d6b13d4ec0` |
| `wardah_internal.mfg_late_require_213(uuid,text)` | `6e870dcb185a02100c70a3f17cb4c324` |
| `wardah_internal.mfg_late_require_explicit_213(uuid,text)` | `3ed5eecae4976d219f20f67ed21ae927` |
| `wardah_internal.mfg_move_ref_key_213(text)` | `9a2cc359a286831cd8108cd7b3dc431d` |
| `wardah_internal.mfg_move_source_ref_213()` | `d3d4af2dbadc87b9ac54b41e2017b70f` |
| `wardah_internal.mfg_production_immutable_206()` | `ac78c5491f6d6c9c9c8e24f1b82399c7` |
| `wardah_internal.mfg_qty_finite_213(numeric)` | `1cee76fc0a4f7e12978e1d775cb46ddf` |
| `wardah_internal.mfg_qty_finite_guard_213()` | `c9de0d29ed8593d9f932667c1dcddd35` |
| `wardah_internal.mfg_sc_gates_209(uuid,boolean)` | `a7d8228f925cadf8c43de4ac4ef49ba0` |
| `wardah_internal.mfg_sc_gather_209(uuid,uuid,uuid,date,boolean,jsonb)` | `a20a8758e88049655b31412491098f87` |
| `wardah_internal.mfg_sc_issue_period_209(uuid,uuid,uuid,date)` | `e57711f522e3391a24c0905bae9b6671` |
| `wardah_internal.mfg_text_norm_213(text)` | `e2fcb9a4aa968faa0f61db72ceaf5ed9` |

`rpc_record_stage_move_209` و`mfg_issue_lock_wip_207` و`mfg_sc_gates_209` بأجسامها قبل 213 حرفيًا؛ الأولى تغيّر منحها فقط.

---

## 5) تقرير الجاهزية

`docs/db/late-costing-period-213/readiness_213.sql`، للقراءة فقط، يعمل على 212 و213 (أقسام 213 بـ`\if`). سطر لكل نتيجة: `finding|org_id|subject|detail`.
لا بند مانعًا (شرط التطبيق 2 في التصميم §11)؛ كل نتيجة تُرفق بسجل التطبيق وقرارها للمالك.

| النتيجة | المعنى |
|---|---|
| `LATE_LEGACY_ENTRY` | صف معتمد قبل 213 متأخر بتعريف 209: حساب فترته يُرفض `STAGE_COST_LATE_LEGACY_ENTRY` حتى قرار (ق1) |
| `FROZEN_PERIOD` | مفتاح وشهر حسابه معتمد أو مرحّل: ما ستعدّه 213 مجمّدًا |
| `SUBMITTED_IN_FROZEN_PERIOD` | سجل سيحتاج تسوية، أو مدخل سيُوجَّه لأول شهر غير مجمّد |
| `CLOSED_LOG_WITH_SUBMITTED` | صف WIP مغلق لشهر فيه سجلات معلقة: الصرف الآلي سيُرفض `WIP_ROW_CLOSED` |
| `AFTER_CLOSE_APPROVED` | اعتماد على أمر منتهٍ قبل 213: لا يُكتب له صف أثر (ق1) |
| `MOVE_WITHOUT_REFERENCE` | حركة 209 بلا مرجع: تبقى كما هي، خارج فحص التكرار وداخل فحص التشابه |
| `ACCOUNTING_PERIOD_MISSING` | شهر بلا فترة محاسبية (م4): 213 تقبله، والرفض في 214/215 عند أول ترحيل |
| `NO_LATE_QTY_APPROVER` (بعد 213) | لا أحد يحمل `late_quantity.approve` بمنح صريح نشط (شرط التطبيق 3) |
| `QUANTITY_NOT_FINITE` | سجل أو مدخل 206، أو حركة أو عدّ 209، يحمل NaN أو Infinity أو -Infinity (§9، P1): بعد 213 لا يُكتب مثله، والقائم يُرفض اعتماده `MFG_QUANTITY_NOT_FINITE`؛ يُصحَّح صراحة (رفض وإعادة تسجيل) لا في مكانه |
| `RECONCILIATION_PENDING`، `RECONCILIATION_TARGET_FROZEN`، `CLOSED_ORDER_EFFECT_OPEN` (بعد 213) | تسويات معلقة؛ تسوية معتمدة صار هدفها مجمّدًا (سجلها سيُرفض `TARGET_STALE`)؛ آثار تنتظر 215 |

`acceptance_213_readiness.sh` يبني صفوف التاريخ (`acceptance_213_history.sql`) على قاعدة حتى 212 ويتحقق من كل نتيجة بعددها، قبل 213 وبعدها، بقراءة فقط.

---

## 6) شروط التطبيق (عند تفويض منفصل لكل بيئة)

1. 205–212 مطبّقة بالترتيب ومطابقة لبصماتها.
2. تقرير الجاهزية (§5) بقراءة فقط، مرفق.
3. التطبيق: `psql -v ON_ERROR_STOP=1 --single-transaction -f sql/migrations/213_late_costing_period.sql`. إعادة التطبيق تُرفض `M213_ALREADY_APPLIED`.
4. بعده: بصمات §4، وصفر صفوف قائمة بأعمدة 213 غير NULL، وتقرير الجاهزية مرة أخرى.
5. منح `manufacturing.late_quantity.approve` لدور صريح قبل أول حاجة لتسوية (لا منح تلقائي)، ومنح `late_quantity.record` لمن يسجّلها.
6. `ADD COLUMN` بلا افتراض على ثلاثة جداول (قفل لحظي بلا إعادة كتابة)؛ الفهرس الفريد للمرجع جزئي على صفوف عددها صفر لحظة الإنشاء (`lock_timeout` 10 ثوانٍ).
7. أي واجهة لحركات 209 أو للتسويات تُدمج بعد التطبيق والتحقق (DB-first).

---

## 7) أثر 213 على حزم القبول السابقة (موثّق، ومثبت في CI)

| الحزمة | النتيجة بعد 213 | السبب |
|---|---|---|
| 144–148، 166–168، 170–174، 176، 178، 180، 183–185، 191، 195، 200، 201، 205، 210، 212 (القبول والمراجعتان)، المرجعيتان، حارس DEFINER؛ تزامن 206 و210 و211 و212؛ جاهزية 211 و212؛ parity 209 | تنجح كاملة دون تعديل | — |
| 204 | تنجح كاملة مع تعطيل trigger تجميد المنطقة (212) | كما في workflow 212 |
| 206 | تنجح كاملة مع تعطيل trigger التجميد، ونسخ المالك لسجل أو مدخل معتمد تُكتب بأعمدة 213 فارغة | الحزمة تنسخ صفًا معتمدًا وتعيد تأريخ تنفيذه؛ 213 لا تقبل صفًا يُدرج بفترة تحميل (تُكتب عند الاعتماد فقط) |
| 207، 208، 211 | كما تحت 212: 207 تنجح مع تعطيل trigger حدود الشهر، و208 تتوقف عند `PR208_1C_MANUAL_ROW`، و211 عند `AP211_5_CURRENT_DATE` | أسباب 211 و212 نفسها |
| 209 (القبول) | تنجح كاملة بثلاثة انحرافات مقصودة فقط: (P2) إعادة منح `rpc_record_stage_move_209` وتعطيل trigger المرجع لأن الحزمة تسجّل حركاتها بها؛ (ق4) إعادة جسم `rpc_decide_stage_period_count_209` إلى ما قبل 213 (md5 `da26a892…`) لأن الحزمة تصحح عدّ أشهر معتمدة، وهو ما ترفضه 213 عمدًا؛ (ق1) `STAGE_COST_LATE_PERIOD_UNDECIDED` يُقرأ `STAGE_COST_LATE_LEGACY_ENTRY` في حالتيها المتأخرتين | قرار التصميم: الشهر المجمّد لا يُعدَّل عدّه؛ والصف القديم المتأخر لا يُحمَّل آليًا |
| 209 (التزامن) | تنجح كاملة مع انحراف P2، وK1b: اعتماد الحساب أولًا ثم اعتماد السجل المتأخر ← `MFG_LATE_QTY_RECONCILIATION_REQUIRED` والسجل يبقى `submitted` | هـ1-ب: الكمية المتأخرة في شهر مجمّد لا تدخل إلا بتسوية |
| تزامن 207 | يتوقف عند `MFG_WIP_PERIOD_NOT_CALENDAR_MONTH` على 212 أيضًا | سابق لـ213 (trigger حدود الشهر في 211)؛ لا تشغّله workflows 211/212 |

كل ذلك في `acceptance_213_regression_exceptions.sh`، وكل انحراف يُتحقق منه آليًا (عدد الأسطر المستبدلة، وبصمة الجسم المعاد، ونقطة التوقف الوحيدة).

**ملاحظة للمتابعة:** تصحيح عدّ شهر معتمد (العدّ الخاطئ الثابت بعد اعتماد الحساب) صار مرفوضًا بعد 213؛ المعالجة قرار فرعي مفتوح في ورقة القرارات
(التصميم §10)، وليست جزءًا من 213.

---

## 8) ما لا تفعله 213

- لا تطبيق على Staging أو Production، ولا تحقق مستضاف.
- لا backfill لفترات التحميل أو للمراجع، ولا معالجة آلية للصفوف القديمة المتأخرة (ق1)، ولا صفوف آثار للماضي.
- لا قيود ولا ترحيل: قيد المواد (214)، وترحيل الحسابات والإكمال وتسوية الآثار ورفض غياب الفترة المحاسبية (214/215، م4).
- لا واجهة (شاشة التسويات وعرض فترة التحميل بعد التطبيق، DB-first).
- **قبل 214:** قرار OPEN-212-3 (فروق التقريب بين أربع خانات في SLE وخانتين في القيود) — شرط المالك.

---

## 9) المراجعة الثالثة (المالك، 2026-12-05): P1 وP2

وافق المالك على استثناء حزمة 209 الموثّق في §7 داخل قاعدة الاختبار المعزولة، وطلب قبل التحويل إلى Ready إصلاح ملاحظتين. الإصلاح داخل ملف 213 نفسه
(غير مدموج وغير مطبّق)، إضافي، بلا تعديل لأي صف قائم.

**P1 — الكميات غير المنتهية.** في PostgreSQL تقارن `NaN` أكبر من كل رقم، و`Infinity` أكبر من أي حد، فكانت `x > 0` و`x >= 0` تقبلهما (و`-Infinity`
مرفوضة أصلًا بهذه الشروط، وتُختبر حتى تبقى مرفوضة).
- `wardah_internal.mfg_qty_finite_213(numeric)` (IMMUTABLE) معيار واحد.
- trigger `*_finite_213` (`BEFORE INSERT OR UPDATE OF` أعمدة الكمية) على سجلات 206 (`good_quantity`، `spoiled_quantity`) ومدخلاتها (`quantity`) وحركات 209
  (`units`) وعدّها (`units`، `material_pct`، `conversion_pct`): يرفض `MFG_QUANTITY_NOT_FINITE` على كل مسار، RPC أو كتابة المالك.
- قيد CHECK على `good_units` و`spoiled_units` في جدول التسويات.
- رفض صريح في نقاط القرار لصف كُتب قبل 213: تسجيل التسوية، وتحديد فترة التحميل عند اعتماد السجل أو المدخل (`mfg_costing_place_213`)، واعتماد الحركة
  والعدّ (الجسمان المستبدلان في 213). والقائم منها يظهر في تقرير الجاهزية `QUANTITY_NOT_FINITE` (§5).
- لم تُضف قيود CHECK على جداول 206/209 القائمة؛ الـtrigger يغطي كل كتابة جديدة دون فحص الصفوف القائمة أو إعادة كتابتها.

**P2 — المحارف البيضاء وتوحيد التطبيع.** `btrim()` يزيل المسافة ASCII وحدها، فكان المرجع أو التأكيد أو السبب المكوّن من tab أو سطر جديد أو مسافة
غير منكسرة أو مسافة ideographic يمرّ، وكان مرجعان يختلفان بهذه المحارف مرجعين مختلفين.
- `wardah_internal.mfg_text_norm_213(text)` (IMMUTABLE): يزيل من الطرفين مجموعة Unicode White_Space كاملة مع U+180E وU+200B–U+200D وU+2060 وU+FEFF، بنقاط
  ترميز صريحة لا `[[:space:]]` (فلا يتغير الناتج بإعدادات locale)، ويعيد NULL إن لم يبقَ شيء. المحارف الداخلية تبقى كما كُتبت (`RV 117` ≠ `RV-117`).
- `wardah_internal.mfg_move_ref_key_213(text)` = `upper(mfg_text_norm_213(x))`: **مفتاح واحد** يستدعيه الفهرس الفريد
  `mfg_stage_moves_209_source_ref_213 (org_id, mfg_move_ref_key_213(source_ref))` وفحص التكرار في `rpc_record_stage_move_213` وإعادة الفحص عند اعتماد الحركة.
- trigger المرجع يخزّن المرجع والتأكيد مطبّعين على كل مسار، ويرفض الأبيض وحده (`MFG_MOVE_SOURCE_REF_REQUIRED`، `MFG_MOVE_SIMILAR_CONFIRMATION_REQUIRED`).
- السبب في تسجيل التسوية ورفضها، و`settlement_ref` لآثار الأوامر المنتهية، وملاحظة الحركة: بالدالة نفسها، وقيود الجداول تشترط القيمة المطبّعة.
- postflight يتحقق من سلوك الدوال الثلاث ومن أن الفهرس مبني على دالة المفتاح.

**الإثبات (RED/GREEN).** `scripts/ci/fresh-db/acceptance_213_review3.sql` يستخدم ما يوجد في نسختي 213 فقط، ويشغّله الـworkflow:
- GREEN على 213 الحالية: `LATE_COSTING_PERIOD_213_REVIEW3_OK`.
- RED على 213 كما رُوجعت (`14b23b9e`؛ الملف مطابق في `252518dd`): 53 فرقًا بالضبط، 14 في P1 و39 في P2، وكل الضوابط (القيم المنتهية والنص الصالح) تنجح على النسختين.
- **المراجعة الرابعة (المالك، 2026-12-05):** قيد `reason` في جدول التسويات كان `reason = mfg_text_norm_213(reason)`، فالسبب الأبيض وحده يعطي `x = NULL`
  (NULL، فيمرّ CHECK). صار `reason IS NOT DISTINCT FROM mfg_text_norm_213(reason)` مع بقاء `NOT NULL`، والنمط نفسه في قيد `similar_confirmation`
  على الحركات. اختبار كتابة المالك المباشرة (أربعة أشكال بيضاء) يجد على `cf75543b` هذه الفروق الأربعة وحدها، وأخضر الآن.

إعادة تشغيل كل حزم 213 والانحدار بعد الإصلاح على PostgreSQL 17 محليًا: القبول (19 بندًا)، التزامن (11 زوجًا)، probe 212/213، لقطة «لا شيء آخر تغيّر» (فرق
فارغ)، الجاهزية (مع صف NaN قبل 213 يُرفض اعتماده بعدها)، 32 حزمة سابقة وتزامن 206/210/211/212 وجاهزية 211/212، parity 209 (5,005 حسابًا، صفر فروق)،
والاستثناءات الموثقة (§7).
