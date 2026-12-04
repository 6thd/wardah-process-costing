# Migration 211 — صف WIP بتاريخ المؤسسة المحلي في الصرف اليدوي، والفتح التلقائي لصف الشهر، وحدود الشهر (OPEN-208-1 وOPEN-208-3)

**الحالة:** في المستودع فقط، على فرع Draft PR #345. **غير مدموجة وغير مطبّقة على أي بيئة.** الدمج والتطبيق على Staging وProduction يحتاج كل
منها تفويضًا منفصلًا من المالك.
**الملف:** `sql/migrations/211_material_issue_local_wip_period.sql`.
**التصميم:** [MATERIAL_ISSUE_LOCAL_WIP_211_DESIGN.md](MATERIAL_ISSUE_LOCAL_WIP_211_DESIGN.md) (§6 قرارات المالك وضوابطه).
**القبول:** `.github/workflows/material-issue-local-wip-211-acceptance.yml`.
**الترتيب:** بعد 210 مباشرة. تعتمد على 206 (التقويم وقفله المشترك) و207 و208 (`mfg_issue_local_date_208`) و194/203 (حارس كتابة WIP).

---

## 1) قرارات المالك (2026-12-04)

| القرار | المعتمد |
|---|---|
| ق1 | الفتح التلقائي لصف الشهر الجاري في الصرف الآلي **واليدوي** معًا |
| ق1-ب | إنشاء الصف يشترط `manufacturing.stage_costs.create` لمن يصرف أو يعتمد |
| ق2 | كل صف `stage_wip_log` جديد شهر تقويمي كامل |
| ق3 | مؤسسة بلا تقويم 206 نافذ تُرفض، بلا رجوع إلى UTC |

**الضوابط**، وأين نُفّذت:

| الضابط | التنفيذ | الإثبات |
|---|---|---|
| الصلاحية عند إنشاء الصف فقط، لا لاستعمال صف مفتوح | `mfg_wip_open_current_211` يفحص `wardah_assert_stage_wip_editor_194(org,'create')` بعد التأكد أن لا صف يغطي اليوم | قبول 1b و1c و2c و2e |
| الفتح للمرحلة المستمرة فقط؛ أول صف صريح | يعيد NULL إن لم يكن للأمر والمرحلة صف **انتهى قبل الشهر الجاري** (`period_end < أول الشهر`)، أو كانت المرحلة غير نشطة أو لمؤسسة أخرى، فيبقى الرفض `OPEN_STAGE_WIP_LOG_NOT_FOUND`. صف لشهر لاحق وحده ليس استمرارًا | قبول 2a و2g و2h |
| الإنشاء والصرف والتدقيق في معاملة واحدة | المساعد يُستدعى داخل معاملة الصرف (اليدوي) أو الاعتماد (الآلي)، بلا معاملة مستقلة ولا dblink | قبول 2b و2f |
| اختبار تزامن يدوي/آلي عند أول حركة في الشهر | `acceptance_211_concurrency.sh`، الترتيبان | صف واحد، وصف تدقيق واحد، والحركتان على الصف نفسه، والثانية تنتظر ولا تفشل |
| تقرير جاهزية قبل التطبيق | `docs/db/material-issue-local-wip-211/readiness_211.sql` (§5) | `acceptance_211_readiness.sh` |
| لا تعديل تلقائي للبيانات، ولا منح تلقائي | 211 لا تقرأ الصفوف القائمة ولا تغيّرها، ولا تمنح شيئًا؛ ACL الدوال المستبدلة كما قبلها | لقطة «ما عدا ذلك لم يتغير» (§6) |
| تصحيح تعارض §3.1/§3.4 | قفل التقويم في مسارات الكتابة وحدها؛ الشاشة قراءة لقطة بلا قفل | وثيقة التصميم §3.1 |

---

## 2) ما تغيّره 211

| # | الكائن | قبل | بعد |
|---|---|---|---|
| 1 | `public.rpc_consume_material_event` (الصرف اليدوي، جسم 194) | يختار الصف بـ`CURRENT_DATE`، ويرفض إن لم يجده | قفل التقويم المشترك أولًا، ثم الصف بالتاريخ المحلي؛ إن لم يجده يستدعي الفتح التلقائي (`'manual'`) |
| 2 | `wardah_internal.mfg_issue_capture_manual_207` (trigger الالتقاط) | يسجّل الصف الذي يحوي `CURRENT_DATE` | الصف الذي يحوي التاريخ المحلي، أي الصف الذي حمّله الصرف نفسه |
| 3 | `public.rpc_get_material_issue_context` (شاشة الصرف، جسم 195) | مراحل لها صف مفتوح واحد يحوي `CURRENT_DATE` | بالتاريخ المحلي، ومعها المراحل المؤهلة للفتح التلقائي بحقل `opens_period: true`. لا قفل تقويم |
| 4 | `public.rpc_manage_material_issue_setup` فرع `open_stage_wip` (جسم 198) | الحدود تحوي `CURRENT_DATE` | قفل التقويم بعد فحص الهوية، والحدود تحوي التاريخ المحلي، وتكون شهرًا كاملًا (§3.7 من التصميم) |
| 5 | `wardah_internal.mfg_issue_lock_wip_207` (الصرف الآلي، جسم 208) | يرفض إن لم يجد صفًا للتاريخ المحلي | يستدعي الفتح التلقائي (`'automatic'`) لمسار `p_need_current` وحده؛ مسار الأصول (العكس والمرتجع) حرفيًا كما هو |
| 6 | جديد: `wardah_internal.mfg_wip_open_current_211(org, mo, stage, path)` | — | الفتح التلقائي (§3) |
| 7 | جديد: `wardah_internal.stage_wip_month_bounds_211()` و trigger `zz_stage_wip_month_bounds_211` (`BEFORE INSERT` على `stage_wip_log`) | — | كل صف جديد شهر كامل، وإلا `MFG_WIP_PERIOD_NOT_CALENDAR_MONTH` (22023). `SECURITY INVOKER`، لا يقرأ أي جدول |

**لا يتغير:** وسيط `posting_date` في الصرف اليدوي يبقى `CURRENT_DATE` حتى 212 (OPEN-208-2)، والـpostflight يثبت أنه الظهور الوحيد. لا جدول ولا
عمود ولا منح جديد. حارس 194/203 وبصمته. أي صف `stage_wip_log` قائم. لا GL ولا حركة مخزون جديدة.

**رموز الرفض الجديدة:**

| الرمز | SQLSTATE | متى |
|---|---|---|
| `MFG_WIP_PERIOD_NOT_CALENDAR_MONTH` | 22023 | إدراج صف ليس شهرًا تقويميًا كاملًا، من أي مسار |
| `MFG_WIP_PERIOD_CLOSED` | 55000 | الفتح التلقائي وجد صفًا مغلقًا يغطي يومًا من الشهر الجاري (هـ2: الإغلاق يجمّد الفترة) |

ورموز قائمة تظهر في مسارات جديدة: `MFG_PERIOD_CALENDAR_NOT_IN_FORCE` (الشاشة والصرف اليدوي و`open_stage_wip` بلا تقويم)،
و`WIP_CREATE_PERMISSION_DENIED` (فتح تلقائي بلا مفتاح الإنشاء).

---

## 3) الفتح التلقائي `mfg_wip_open_current_211`

`plpgsql VOLATILE`، `SET search_path = ''`، ليست `SECURITY DEFINER` (تعمل بهوية المستدعي، وهو مالك الدالة العامة)، وEXECUTE مسحوب من `PUBLIC`
و`anon` و`authenticated` و`service_role`. الخطوات بالترتيب:

1. `path` ∈ {`manual`, `automatic`}.
2. قفل صف الأمر `FOR UPDATE` (المستدعي أخذه أصلًا؛ القفل هنا يجعل المساعد آمنًا وحده).
3. التاريخ المحلي من `mfg_issue_local_date_208`، وحدود شهره.
4. صف مفتوح يغطي اليوم؟ يُعاد كما هو، **بلا فحص صلاحية**.
5. صف مغلق يتداخل مع الشهر؟ `MFG_WIP_PERIOD_CLOSED`.
6. لا صف للأمر والمرحلة **انتهى قبل الشهر الجاري** (مفتوحًا كان أو مغلقًا)، أو المرحلة غير نشطة أو لمؤسسة أخرى؟ يُعاد NULL، فيرفض المستدعي
   بـ`OPEN_STAGE_WIP_LOG_NOT_FOUND` القائم. صف لشهر لاحق وحده لا يجعل المرحلة مستمرة (ملاحظة المراجعة P1). الشاشة تطبّق الشرط نفسه
   على `opens_period`.
7. `wardah_assert_stage_wip_editor_194(org, 'create')`.
8. إدراج صف الشهر (`created_by = auth.uid()`)، فيمر بحارس 194 (تداخل الصفوف المفتوحة) وبـtrigger حدود الشهر.
9. صف `audit_logs`: الإجراء `manufacturing.stage_wip.auto_open`، الكيان `stage_wip_log`، و`new_data` {mo_id, stage_id, period_start,
   period_end, local_date}، و`metadata` {migration 211, path, permission_key}.

**التزامن:** ترتيب الأقفال قفل التقويم المشترك ← (في اليدوي قفل الحدث) ← صف الأمر. الجلسة الثانية تنتظر على صف الأمر، ثم ترى بعد COMMIT الأولى
الصف الذي أنشأته فتستعمله. أُثبت بالترتيبين في `acceptance_211_concurrency.sh` (انتظرت الثانية نحو ثانيتين في كل حالة، بلا خطأ ولا deadlock).

---

## 4) البصمات بعد 211 (`md5(prosrc)`)

| الدالة | قبل 211 (مصدر) | بعد 211 |
|---|---|---|
| `public.rpc_consume_material_event(uuid,uuid,uuid,jsonb)` | `949a7f880695a4d6b6cd78dde3ed1adc` (194) | `47d1565e25308507c2634c9677956f8e` |
| `public.rpc_manage_material_issue_setup(uuid,uuid,jsonb,uuid)` | `b2576a5e9cf4dbab07be959434add8ab` (198) | `c37eaccbde28ed65ab1907d0b2370173` |
| `public.rpc_get_material_issue_context(uuid)` | `2e5ee450d81f7bbb62e0a88fd18bc591` (195) | `9e7e5375638a009aa481feb7e7e6bc2d` |
| `wardah_internal.mfg_issue_capture_manual_207()` | `537b4930c4f5e4004e03056cfedd1653` (207) | `f7018d7f868e7a9478e7445683110af2` |
| `wardah_internal.mfg_issue_lock_wip_207(uuid,uuid,uuid,uuid[],boolean)` | `e804379d3dc32a6b6eccd82c72aa6437` (208) | `b42cc3e8363125d86a20e4175b33e83f` |
| `wardah_internal.mfg_wip_open_current_211(uuid,uuid,uuid,text)` | — | `a5114014ae1e0d2617a9cf49b8f01e6f` |
| `wardah_internal.stage_wip_month_bounds_211()` | — | `783f8c30a38b9ad7f58005c7f825472c` |

الـpreflight يرفض أي بصمة «قبل» مختلفة (`M211_FROZEN_<name>_DRIFT`) ويرفض إعادة التطبيق (`M211_ALREADY_APPLIED`)، ويشترط 210
(`M211_REQUIRES_M210`). وقبول CI يثبت عمود «بعد». **أي `CREATE OR REPLACE` لاحق على هذه الدوال يبدأ من بصمات «بعد» هنا.**

---

## 5) تقرير الجاهزية (قبل التطبيق، للقراءة فقط)

`docs/db/material-issue-local-wip-211/readiness_211.sql` — يعمل قبل 211 وبعدها، داخل جلسة للقراءة فقط:

```bash
psql -X -At -F '|' -v ON_ERROR_STOP=1 -c 'SET default_transaction_read_only = on' \
  -f docs/db/material-issue-local-wip-211/readiness_211.sql
```

| الفحص | المعنى | ماذا يحدث بعد 211 إن لم يُعالج |
|---|---|---|
| `ORG_WITHOUT_CALENDAR` | مؤسسة لها نشاط تصنيع (أمر غير منتهٍ أو صف WIP مفتوح) بلا تقويم 206 نافذ | الشاشة والصرف اليدوي والصرف الآلي والفتح التلقائي و`open_stage_wip` ترفض (ق3). **استثناء موثّق:** الإدراج المباشر من العميل لصف بحدود شهر كامل لا يُرفض، لأن trigger حدود الشهر يقرأ الصف وحده؛ لكنه لا يمكّن المؤسسة من أي صرف (قبول 4b) |
| `LOG_NOT_CALENDAR_MONTH` | صف بحدود ليست شهرًا كاملًا | يبقى كما هو ويقبل الصرف ما دام مفتوحًا؛ 209 ترفض حسابه |
| `OPEN_LOGS_OVERLAP` | صفان مفتوحان متداخلان للأمر والمرحلة | الصرف في يوم يغطيانه يُرفض (`AMBIGUOUS_OPEN_STAGE_WIP_LOG`) |
| `USER_LACKS_OPEN_PERMISSION` | عضو نشط يحمل الصرف أو اعتماد الإنتاج بلا `manufacturing.stage_costs.create` (يُقيَّم كما تقيّم `has_permission`) | أول صرف له في شهر بلا صف يُرفض (`WIP_CREATE_PERMISSION_DENIED`) حتى يصرف من يحمل المفتاح أو يُفتح الصف |

**كل صف في التقرير قرار للمالك.** 211 لا تصلح بيانات ولا تمنح صلاحيات، ولا يفعل التقرير ذلك. معالجة أي صف (إنشاء تقويم، إغلاق صف أو تعديله،
منح دور) معاملة تشغيلية مستقلة موثقة بقرار صريح.

---

## 6) شروط التطبيق (عند تفويض منفصل لكل بيئة)

1. **الترتيب:** 205 حتى 210 موجودة مرة واحدة في السجل الحي للبيئة المستهدفة وتحققها ناجح، ثم 211. **Staging أولًا** بعد أن يطابق `main`، ولا
   Production قبل نجاح Staging. لا تطبيق قبل دمج الملف في `main` (repository-first).
2. **تقرير الجاهزية** (§5) على البيئة المستهدفة، ومراجعة كل صف مع المالك. أي معالجة قرار منفصل؛ لا تعديل تلقائي ولا منح تلقائي.
3. **بصمات «قبل»** (§4) على البيئة المستهدفة، للقراءة فقط. أي اختلاف يوقف التطبيق (والـpreflight يوقفه أيضًا).
4. **التطبيق:** الملف كما هو في `main` في معاملة واحدة، بالاسم القانوني `211_material_issue_local_wip_period`.
5. **postflight للقراءة فقط:**
   - الاسم في السجل مرة واحدة.
   - بصمات «بعد» السبع (§4).
   - المالك وACL و`SECURITY DEFINER` و`proconfig` للدوال الخمس المستبدلة كما قبلها (الـmigration تتحقق من ذلك داخلها أيضًا).
   - الدالتان الداخليتان والـlock/capture غير قابلة للتنفيذ لـ`anon` و`authenticated` و`service_role`.
   - الـtriggers `zz_stage_wip_month_bounds_211` و`zz_guard_stage_wip_write_194` و`zz_mfg_issue_capture_manual_207` مفعّلة.
   - عدد صفوف `stage_wip_log` وحالاتها، وعدد صفوف `audit_logs` بالإجراء `manufacturing.stage_wip.auto_open` (صفر)، كما قبل التطبيق.
6. **بعد التطبيق والتحقق فقط:** تحديث §6 من دليل 208 (OPEN-208-1 وOPEN-208-3 مغلقتان)، وسجل التطبيق، وملاحظة CLAUDE.md.

---

## 7) أثر 211 على حزم القبول السابقة (موثّق، ومثبت في CI)

| الحزمة | بعد 211 | السبب |
|---|---|---|
| 166–184، RBAC، `definer_guard_contract`، 195، 201، 203، 205، 206، 209، 210 | تنجح كما هي | — |
| `acceptance_207_material_backflush.sql` | تنجح كاملة **مع تعطيل `zz_stage_wip_month_bounds_211` وحده** في قاعدة الاختبار | fixtures الحزمة تُدرج صفوفًا بحدود ثلاثة أيام، وهو ما ترفضه 211 الآن عمدًا (ق2) |
| `acceptance_208_material_issue_local_period.sql` | مع تعطيل الـtrigger نفسه، تتوقف **تمامًا** عند `PR208_1C_MANUAL_ROW` | ذلك الفحص أثبت أن الصرف اليدوي ما زال يختار صف تاريخ UTC قبل 211، وهذا ما تغيّره 211 عمدًا (OPEN-208-1)؛ وfixtures الحزمة تُدرج صفوفًا بيوم واحد |
| `acceptance_190_material_consumption_auth.sql` | تفشل منذ 210 (قبل 211) | تاريخي، خارج نطاق 211 |

الـworkflow يفرض هذه الاستثناءات بالضبط: 207 يجب أن تنجح، و208 يجب أن تفشل بخطأ واحد هو `PR208_1C_MANUAL_ROW`. أي فشل آخر يُسقط البوابة.

---

## 8) ما لا تفعله 211

- لا تنقل `posting_date` إلى التاريخ المحلي، ولا تضيف الرجوع إلى `organizations.timezone` (212، OPEN-208-2).
- لا تفتح أول صف لمرحلة في أمر، ولا شهرًا سابقًا أو لاحقًا، ولا شهرًا فيه صف مغلق.
- لا تغيّر صفوف WIP القائمة غير الشهرية ولا تغلقها.
- لا تمنح `manufacturing.stage_costs.create` لأحد.
- لا تغيّر مسار المرتجع والعكس: يرد إلى الصف الأصلي، ويرفض المغلق (`MFG_ISSUE_ORIGINAL_WIP_CLOSED`).
