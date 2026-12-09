# Migration 210 — صلاحيات الفترات المحاسبية (#162)

**الحالة (2026-12-04):** في المستودع فقط على فرع Draft PR، **غير مدموجة وغير مطبّقة** على Staging أو Production. تأتي بعد 209
بالترتيب فقط، بلا اعتماد وظيفي عليها. الدمج والتطبيق على Staging وعلى Production قرارات منفصلة يحتاج كلٌّ منها تفويض المالك.

**المرجع:** ورقة القرارات `docs/db/GROUP_E_230_DECISION_PAPER.md` (اعتمدها المالك على `567b23ef`، ودُمجت عبر #343 بالـcommit
`459e1104`). هـ3 الخيار 2 يقول: لا إعادة فتح لأجل التصنيع، وتُغلق ثغرة #162 قبل أي ترحيل تصنيع. وصف 210 في جدول الترقيم: «مفتاح صريح
لتوليد الفترات وتغيير حالتها، إغلاق الكتابة المباشرة على `accounting_periods`، تدقيق». القضية #162 تسرد التصميم المطلوب.

## 1) الثغرة (قبل 210)

التعريفات من Migration 79 في Baseline cutoff 189، ولم تغيّرها أي migration حتى 209:

- `rpc_generate_fiscal_periods(integer, uuid)` و`rpc_set_period_status(text, text, uuid)` دالتان `SECURITY DEFINER` ممنوحتان
  لـ`authenticated`، ولا تفحصان إلا تحديد المؤسسة. فأي عضو نشط يستطيع إعادة فتح فترة مغلقة (عدا المقفلة نهائيًا).
- `accounting_periods` ممنوح `ALL` لـ`anon` و`authenticated` و`service_role`، تحت سياسة `ALL` تعزل المؤسسة فقط. فأي عضو يستطيع
  تحديث فترة مغلقة إلى `open`، أو حذف صفها. وعندها لا يجد `assert_period_open` صفًا، فيسمح بالقيد (fail-open بالتصميم).

## 2) ما تفعله 210

### 2.1 المفاتيح (وحدة `accounting`)

| المفتاح | الانتقال | الفحص |
|---|---|---|
| `accounting.periods.generate` | توليد الأشهر الاثني عشر لسنة | `has_permission` |
| `accounting.periods.close` | `open` ← `closed` | `has_permission` |
| `accounting.periods.reopen` | `closed` ← `open` | **منح صريح فقط** |
| `accounting.periods.permanent_close` | `open` أو `closed` ← `permanently_closed` | **منح صريح فقط** |

- `has_permission` تُبقي تجاوز Super Admin وOrg Admin القائم منذ 170–174 دون تغيير.
- **المنح الصريح** يعني دورًا نشطًا غير منتهٍ للمستدعي في تلك المؤسسة، يحمل المفتاح بعينه، مع عضوية نشطة. لا تجاوز ضمني لـOrg Admin
  ولا لـSuper Admin. لكن Org Admin يستطيع إنشاء دور بالمفتاح عبر `rpc_upsert_org_role` وتعيينه لنفسه، كما في 174 و207. فالضمان هو أن
  السلطة **صريحة ومدقَّقة** في `audit_logs`، لا أن المسؤول عاجز عنها. الدالة `wardah_internal.accounting_period_require_explicit_210` تتبع نمط `mfg_issue_require_explicit_207`،
  مغلقة أمام كل العملاء، ورسالة رفضها `ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED` (SQLSTATE `42501`).
- المفتاحان الصريحان دخلا قائمة «الاسم التام فقط» في `create_role_from_template`، فلا يمنحهما wildcard في قالب. الجسم مثبّت ببصمة
  M209 (`e3f909146094e5bf1e70005ea5bd86fe`)، والتعديل استبدالان نصيان، كما فعلت 207 و209. بصمة الجسم بعد 210:
  `22c4a6d6a3c31618270b199c2137f3e9`.
- لم تُغيَّر `wardah_is_sensitive_permission` ولا `has_permission`. نموذج الصلاحيات العام كما هو.
- تقسيم المفاتيح بين `has_permission` والمنح الصريح **قرار المالك (2026-12-04)**: التوليد والإغلاق روتينيان؛ إعادة الفتح تغيّر قوائم ربما
  سُلّمت والإقفال النهائي بلا رجعة، فيحتاجان منحًا صريحًا مدقّقًا.

### 2.2 الدالتان

`CREATE OR REPLACE` يحفظ لكل دالة توقيعها وشكل نتيجتها والمالك والـACL ورسائل أخطائها القائمة: `TENANT_MISSING` و`PERIODS_TABLE_MISSING`
و`INVALID_YEAR` و`INVALID_STATUS` و`PERIOD_NOT_FOUND` و`PERIOD_LOCKED`. الجسمان السابقان مثبّتان في الـpreflight ببصمتيهما
(`997f388e…` و`9ee29818…`). ما أُضيف:

1. `wardah_assert_org_member` بعد تحديد المؤسسة. مسار الـclaim (`p_tenant` فارغ) يحلّ إلى مؤسسة المستدعي أصلًا عبر
   `get_current_tenant_id`، فهذا الفحص دفاع إضافي.
2. **صلاحية الحالة الهدف تُفحص قبل قراءة الفترة**، فالمرفوض لا يعرف أكثر مما يقرأ أصلًا. الطلب الذي لا يغيّر شيئًا (الحالة الحالية هي
   الهدف) يحتاج الصلاحية نفسها، ثم يعيد `changed:false` بلا تدقيق. **الاستثناء:** فترة `permanently_closed` تُرفض بـ`PERIOD_LOCKED` لأي حالة
   هدف، بما فيها `permanently_closed` نفسها، فلا يعود تكرار الإقفال النهائي `changed:false`.
3. قفل صف الفترة (`FOR UPDATE`) قبل المقارنة والتحديث. إقفال نهائي وإعادة فتح متزامنان لا يسبق أحدهما الآخر دون أن يراه (§4).
4. صف في `audit_logs` لكل تغيير فعلي:
   - `accounting.period.generate`: `entity_id` هو السنة، و`new_data.period_codes` هي الفترات المنشأة. لا صف إن لم يُنشأ شيء.
   - `accounting.period.status_change`: `entity_id` هو معرّف الفترة، و`old_data`/`new_data` تحملان الحالة، و`metadata.permission_key`
     المفتاح المستخدم.
5. **التوليد لا يحجب فترة غير مفتوحة** (المراجعة المستقلة): `assert_period_open` يأخذ الفترة المغطية الأحدث بدءًا، والقيد الفريد
   الوحيد هو `(org_id, period_code)`. فلو أُغلقت سنة `FY2035` (نوع `year`) ثم وُلّدت أشهر 2035 مفتوحة، لحجبت الأشهر السنة المغلقة، وفُتح
   القيد فيها بمفتاح التوليد وحده. الآن يتخطى التوليد الرمز الموجود كما كان، ويرفض الشهر الجديد الذي يتقاطع مع فترة غير مفتوحة بـ
   `ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN` (`23P01`)، ولا يكتب شيئًا.
6. استُبدل SQL الديناميكي (`format('%I', v_col)`) بـSQL ثابت على `org_id`، والـpreflight يشترط `wardah_periods_org_col() = 'org_id'`.

`permanently_closed` لا يعود: الدالة ترفض بـ`PERIOD_LOCKED` تحت القفل، وحارس الجدول يرفض حتى كتابة المالك (§2.4).

**فروق سلوك مقصودة للمستدعي:**
- من لا يحمل منحًا ويطلب إعادة فتح فترة مقفلة نهائيًا يتلقى `ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED` بدل `PERIOD_LOCKED`، لأن الصلاحية
  تُفحص قبل قراءة الفترة.
- `p_status` الفارغ يُرفض الآن بـ`INVALID_STATUS`. قبل 210 كان يفشل بخطأ قيد NOT NULL.
- عضو قيمة `is_active` في عضويته `NULL` كان يُحلّ عبر `get_current_tenant_id` (`COALESCE(is_active, TRUE)`)، والآن يُرفض بـ`NOT_ORG_MEMBER`،
  اتساقًا مع تعريف العضوية النشطة `is_active IS TRUE`.
- عضوية المستدعي في دالة المنح الصريح دفاع إضافي: من فقد عضويته يُرفض قبلها بـ`TENANT_MISSING`.

### 2.3 الكتابة المباشرة

- `anon` يفقد كل امتياز على `accounting_periods`، بما فيه القراءة.
- `authenticated` و`service_role` يبقى لهما `SELECT` فقط. سُحب منهما `INSERT` و`UPDATE` و`DELETE` و`TRUNCATE` و`REFERENCES` و`TRIGGER`.
- الدالتان (المالك `postgres`) هما مسار الكتابة الوحيد للعملاء.
- سياسة `accounting_periods_org_isolation` باقية كما هي، وتعزل القراءة حسب المؤسسة. لم تُحذف أي سياسة.
- لا يكتب أي Edge Function أو مسار في الواجهة على الجدول مباشرة. `src/services/accounting/periods-service.ts` يستدعي الدوال الثلاث فقط.

### 2.4 حارس الجدول (يسري على المالك أيضًا)

الدالة `wardah_internal.accounting_periods_guard_210()` تعمل على trigger صفّي `BEFORE UPDATE OR DELETE` وعلى trigger
`BEFORE TRUNCATE`:

| الكتابة | النتيجة |
|---|---|
| أي تغيير في حالة فترة `permanently_closed`، أو مؤسستها أو رمزها أو تواريخها أو نوعها أو سنتها | `PERIOD_LOCKED` |
| تغيير مؤسسة فترة `closed` أو تواريخها | `ACCOUNTING_PERIOD_CLOSED_BOUNDS_IMMUTABLE` |
| حذف فترة ليست `open` | `ACCOUNTING_PERIOD_DELETE_DENIED` |
| إدراج فترة `open`، أو نقلها بتغيير مؤسستها أو تواريخها، بحيث تتقاطع مع فترة غير مفتوحة | `ACCOUNTING_PERIOD_OVERLAPS_NON_OPEN` |
| `TRUNCATE` | `ACCOUNTING_PERIOD_TRUNCATE_DENIED` |

ما يبقى مسموحًا للمالك: إعادة تسمية الفترة، وإعادة فتح فترة `closed` (تستخدمها suites قديمة مثل 166 كـfixture)، وتعديل فترة `open`
أو حذفها. أي صيانة غير ذلك تكون migration مراجَعة.

## 3) ما لم يتغير عمدًا

- `rpc_list_periods`: قراءة فقط. لا مفتاح قراءة للفترات؛ تبقى القراءة بعضوية المؤسسة كما في #162.
- `assert_period_open`: يبقى fail-open إن لم توجد فترة تغطي التاريخ، فلا يتغير سلوك القيود القائمة. مسار ترحيل التصنيع يرفض غياب
  الفترة بنفسه (`MFG_ACCOUNTING_PERIOD_UNDEFINED`، 215).
- `wardah_periods_org_col`، و`has_permission` ودوال 170–176، و`gl_entries` وحراسه، وكل كائنات 204–209.
- لا تغيير على أي صف فترة قائم، ولا backfill.
- حارس إغلاق الفترة التي فيها استلامات مؤقتة بلا تسوية تضيفه 218 (كانت 217 قبل قرار ب5 في تصميم ت10-ب) فوق دالة 210، بـ`CREATE OR REPLACE` مثبّت ببصمة 210 (الورقة، ك5-5
  البند 4). بصمة `rpc_set_period_status` بعد 210: `b91a658fcfd139f7234923761c0ca32e`، وبصمة `rpc_generate_fiscal_periods`:
  `f202465a767a379c4b0ba6bbe5c124e8`.
- **تداخل قائم:** الحارس يمنع تداخلًا جديدًا يفتح ما أُغلق. لكن إغلاق فترة كبيرة (سنة) بينما أشهرها مفتوحة لا يغلق تلك الأشهر، وهذا سلوك
  `assert_period_open` منذ 79، ولم تغيّره 210. قبل التطبيق، استعلم للقراءة فقط عن التداخلات القائمة (§5).
  **متطلب إقفال لاحق (توصية المالك في مراجعة 2026-12-04، خارج نطاق 210):** لا يُسمح بالإقفال النهائي لسنة مالية حتى تُقفل جميع فتراتها
  الفرعية، مع تقرير جاهزية يبيّن الأشهر المفتوحة والتسويات المعلقة. يحتاج قرارًا محاسبيًا مستقلًا قبل الإطلاق، ويُسجَّل ضمن متطلبات الإقفال
  المحاسبي اللاحقة (مع حارس 218 فوق دالة 210).
- **فصل المهام في الإقفال النهائي** (#162 البند 6): الإقفال النهائي هنا خطوة واحدة بمنح صريح مدقَّق. قاعدة الشخصين (طالب ومعتمِد) لم تُبنَ،
  لأن المالك لم يقرّها سياسةً. تُضاف لاحقًا إن قرّرها.
- `scripts/ci/security/rbac-mutation-classification-rules.json` يصف Production، فيبقى `verified_gap` حتى تُطبَّق 210 ويُتحقَّق منها.

## 4) القبول (Fresh DB على PostgreSQL 17)

الـworkflow: `.github/workflows/accounting-period-rbac-210-acceptance.yml`.

| الخطوة | الملف | العلامة |
|---|---|---|
| RED على 209 | `acceptance_210_accounting_period_rbac.sql` | يفشل بـ`AP210_PERMISSION_KEYS` |
| تطبيق، ثم رفض إعادة التطبيق | `210_accounting_period_rbac.sql` | `M210_ALREADY_APPLIED` |
| لا تغيير خارج 210 | `acceptance_210_unchanged_snapshot.sql` | `diff` فارغ، مع ثلاث فترات مبذورة بالحالات الثلاث قبل اللقطة |
| القبول | `acceptance_210_accounting_period_rbac.sql` | `ACCOUNTING_PERIOD_RBAC_210_ACCEPTANCE_OK` |
| التزامن | `acceptance_210_concurrency.sh` | `ACCOUNTING_PERIOD_RBAC_210_CONCURRENCY_OK` |
| الانحدار | 166/167/168 (العقود الحالية)، 170، 172–174، 176، 178، 183، 184، ميزان المراجعة (`rpc_contract=enforced`)، `reference_rbac`، `definer_guard_contract`، 201، 205–209 | كلها خضراء |

مصفوفة القبول (مطابقة لـ#162 ولاختبارَي E3 (ج) و(د)):

- **التوليد:** يُرفض لغير المصادَق، وللعضو، وللمُغلِق، ولعضوية غير نشطة، ولمؤسسة أخرى. السنة غير الصالحة تُرفض. ينجح لحامل المفتاح
  ولـOrg Admin ولـSuper Admin. التكرار بلا أثر ولا تدقيق. مسار الـclaim يولّد في مؤسسة المستدعي وحدها.
- **الإغلاق:** يُرفض للعضو وللمولِّد ولمُعيد الفتح ولمؤسسة أخرى. ينجح لحامل المفتاح ولـOrg Admin ولـSuper Admin. الإغلاق المكرر
  `changed:false` بلا تدقيق.
- **إعادة الفتح (ج):** تُرفض لـOrg Admin بلا منح، ولـSuper Admin بلا منح، وللمُغلِق، ولحامل الإقفال النهائي وحده، ولدور منتهٍ، ولدور
  غير نشط، ولعضوية غير نشطة، ولحامل المفتاح في مؤسسة أخرى. تنجح لحامل المنح، ولـOrg Admin الذي يحمل دورًا صريحًا. سحب المفتاح من
  الدور، أو سحب الدور من المستخدم، يسري فورًا.
- **الكتابة المباشرة (ج):** `UPDATE` و`DELETE` و`INSERT` و`TRUNCATE` تُرفض بـ`42501` للعضو ولـOrg Admin ولحامل إعادة الفتح ولـ`anon`
  ولـ`service_role`. `anon` لا يقرأ. العضو يقرأ فترات مؤسسته.
- **الإقفال النهائي (د):** يُرفض لـOrg Admin ولـSuper Admin وللمُغلِق وللعضو. ينجح من `closed` ومن `open` لحامل المنح. بعده تُرفض كل
  محاولة (إقفال مكرر، إعادة فتح، إغلاق) بـ`PERIOD_LOCKED`. كتابة المالك ترتطم بالحارس. `assert_period_open` ما زال يرفض القيد في
  الفترات المغلقة والمقفلة نهائيًا، ويقبله في المفتوحة.
- **التداخل:** سنة مغلقة `FY2035`، ثم توليد 2035 من Org Admin ومن حامل المفتاح يُرفض بلا أشهر مكتوبة. إدراج المالك شهرًا مفتوحًا داخلها
  يُرفض، ونقل شهر مفتوح إليها يُرفض. `assert_period_open` يبقى يرفض القيد فيها. إعادة توليد سنة كل أشهرها مغلقة تبقى بلا أثر. إدراج فترة
  مغلقة فوق أشهر مفتوحة مسموح.
- **مسار الـclaim:** claim يسمّي مؤسسة لا ينتمي إليها المستدعي يُتجاهل، فيُولَّد في مؤسسته هو.
- **التدقيق:** صف لكل تغيير فعلي (2 توليد و8 تغييرات حالة)، وصفر للرفض وللطلبات التي لا تغيّر شيئًا. المستخدم والمفتاح والحالة السابقة
  صحيحة.
- **القوالب:** قالب `accounting.%` يمنح `generate` و`close` فقط. قالب بالاسمين التامين يمنح `reopen` و`permanent_close`.
- **التزامن:** P1: إقفال نهائي ثم إعادة فتح، فتنتظر الثانية ثم تُرفض بـ`PERIOD_LOCKED`. P2: إعادة فتح ثم إقفال نهائي، فينتظر الثاني ثم
  ينجح من `open`، والتدقيق بالترتيب `closed>open` ثم `open>permanently_closed`. P3: إغلاقان، فالثاني `changed:false`. لا deadlock.

suites قديمة تفشل على 209 وعلى 210 بالنتيجة نفسها، لأنها مكتوبة لنقطة سابقة في السلسلة: `acceptance_166_voucher_reset`،
و`_167_voucher_allocation_hardening`، و`_168_voucher_atomic_lifecycle`، و`_169`، و`_175`، و`_179`. لم تُضف إلى الـworkflow، ولا
علاقة لها بـ210.

## 5) التطبيق (عند التفويض فقط)

1. **شرط تشغيلي قبل التطبيق، أو بعده مباشرة** (على نمط 174 §6): بعد 210 لا يستطيع أحد إعادة فتح فترة أو إقفالها نهائيًا حتى يُنشئ
   مسؤول المؤسسة دورًا بالمفتاح الصريح ويعيّنه. التوليد والإغلاق يبقيان لـOrg Admin. هذا ليس lockout للدفتر، فالقيد في الفترات المفتوحة
   لا يتأثر. لكن من يحتاج إعادة الفتح يحتاج الدور:
   - أنشئ دورًا (مثل «Financial Controller» القائم منذ 174) يحمل `accounting.periods.reopen`، وعند الحاجة
     `accounting.periods.permanent_close`، عبر `rpc_upsert_org_role` بعد التطبيق، لأن المفتاحين لا يوجدان قبله.
   - عيّنه عبر `rpc_replace_user_roles`.
   - تحقق باستدعاء `wardah_internal.accounting_period_require_explicit_210` بوصفه المالك تحت هوية المستخدم، أو بتغيير تجريبي داخل
     معاملة تُلغى.
   - هذه بيانات خاصة بالمؤسسة، فمكانها معاملة تشغيلية موثقة، لا migration ولا Baseline.
2. استعلام للقراءة فقط عن التداخلات القائمة بين فترة مفتوحة وأخرى غير مفتوحة، فكلٌّ منها اليوم قد يحجب إغلاقًا:
   ```sql
   SELECT o.org_id, o.period_code AS open_code, c.period_code AS non_open_code, c.status
   FROM public.accounting_periods o JOIN public.accounting_periods c
     ON c.org_id = o.org_id AND c.id <> o.id AND c.status <> 'open'
    AND c.start_date <= o.end_date AND c.end_date >= o.start_date
   WHERE o.status = 'open' ORDER BY 1, 2;
   ```
   أي صف قرار بيانات للمالك قبل التطبيق، لا تعديل تلقائي. 210 لا تغيّر الصفوف القائمة، ويمنع حارسها فقط تداخلًا جديدًا.
3. Staging أولًا، بعد أن يطابق `main`. الترتيب: 205…209 ثم 210. نفّذ فقط ما ينقص السجل الحي.
4. `psql --single-transaction -f sql/migrations/210_accounting_period_rbac.sql`. الاسم في السجل: `210_accounting_period_rbac`.
5. postflight للقراءة فقط:
   - المفاتيح الأربعة موجودة.
   - امتيازات `accounting_periods`: `SELECT` فقط لـ`authenticated` و`service_role`، ولا شيء لـ`anon`.
   - الـtriggerان مفعّلان.
   - البصمات الثلاث بعد 210 كما في §2.1 و§3.
   - عدد صفوف `accounting_periods` وحالاتها كما قبل التطبيق.
   - صفر صفوف تدقيق جديدة.
6. قبل نشر أي واجهة تستدعي الدالتين، تحقق أن من يستخدمونها يحملون المفاتيح المناسبة. صفحة الفترات القائمة ستعرض
   `ACCOUNTING_PERIOD_PERMISSION_DENIED` أو `ACCOUNTING_PERIOD_EXPLICIT_GRANT_REQUIRED` لمن لا يحملها.

لا تطبيق على Staging أو Production ضمن هذا الـPR.
