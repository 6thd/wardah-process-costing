# تصميم M212 — التاريخ المحلي للمؤسسة في حركات المخزون والقيود (OPEN-208-2، هـ7)

**الحالة:** تصميم للمراجعة فقط. لا يوجد ملف SQL، ولا تطبيق على أي بيئة. التنفيذ يحتاج اعتماد المالك للقرارات في §8 ثم تفويضًا مستقلًا.
**الأساس:** `main@b6565551` (بعد دمج 211 عبر #345). الجرد في §3 مأخوذ من Fresh DB مبنية حتى 211، والبصمات في §6 بصمات Fresh DB؛
تُطابَق مع Production بقراءة فقط قبل كتابة الـSQL.
**القرار الحاكم:** هـ7 في `docs/db/GROUP_E_230_DECISION_PAPER.md` (الخيار 1، معتمد): التاريخ المحلي للمؤسسة لكل التواريخ التجارية، من مساعد واحد
ومصدر منطقة زمنية واحد، وبلا رجوع إلى UTC.

---

## 1) المشكلة

جلسات Supabase تعمل بـ`TimeZone = UTC`، فكل `CURRENT_DATE` و`CURRENT_TIME` و`now()::date` في الكتّاب تعطي يوم UTC. بعد 211 صار صف WIP يُختار
بالتاريخ المحلي في الصرفين اليدوي والآلي، وبقي تاريخ الحركة نفسها بـUTC.

**المثال (مؤسسة بالرياض، UTC+3):** صرف مواد عند 00:15 يوم 1 ديسمبر بالتوقيت المحلي = 30 نوفمبر 21:15 UTC.

| الحقل | اليوم (بعد 211) | بعد 212 |
|---|---|---|
| صف WIP | ديسمبر | ديسمبر |
| `stock_ledger_entries.posting_date` | 30 نوفمبر | 1 ديسمبر |
| `stock_ledger_entries.posting_time` | 21:15 | 00:15 |
| `entry_date` لقيد يُنشأ بلا تاريخ صريح | 30 نوفمبر | 1 ديسمبر |
| `assert_period_open` إن أُغلق نوفمبر صباح 1 ديسمبر | `PERIOD_CLOSED` | تمر في ديسمبر |

الأثر نفسه يصيب الاستلام والتسليم والتسوية والحركة اليدوية والقيود، لا التصنيع وحده: كل حركة بين 00:00 و03:00 بتوقيت الرياض تقع في اليوم
السابق، وفي الشهر السابق عند حدّ الشهر.

## 2) النطاق

**داخل 212:**

1. مساعد واحد للوقت المحلي بمصدرين وحارس تطابق المنطقتين (هـ7).
2. حارس عند المصدر يمنع تغيير منطقة المؤسسة بما يخالف تقويم 206 النافذ.
3. `posting_date` **و`posting_time`** المحليان في كل كاتب لـ`stock_ledger_entries` (§4.3؛ الوقت إضافة لازمة شرحها في §4.3).
4. قيمة «اليوم» الافتراضية المحلية في كل كاتب مستندات وقيود يستبدل التاريخ الغائب بـ`CURRENT_DATE`.
5. تقرير جاهزية للقراءة فقط قبل التطبيق، واختبار قبول E7 لكل كاتب.

**خارج 212:** انظر §9. باختصار: لا تعديل للتاريخ الصريح الذي يرسله المستخدم، ولا backfill للتاريخ، ولا قيد مواد (214)، ولا تعديل للواجهة في
هذا الـPR.

## 3) الجرد

### 3.1 كتّاب `stock_ledger_entries`

الإدراج المباشر في SLE يقع في ثلاث دوال فقط؛ كل ما عداها يمر عبر `wardah_apply_stock_incoming/outgoing`.

| # | الكاتب | مصدر `posting_date` اليوم | التغيير في 212 |
|---|---|---|---|
| S1 | `wardah_apply_stock_incoming` (نسختان: 9 و10 وسائط) | `COALESCE(p_posting_date, CURRENT_DATE)` | الافتراض = التاريخ المحلي؛ `posting_time` محلي صريح |
| S2 | `wardah_apply_stock_outgoing` (نسختان: 8 و9 وسائط) | `COALESCE(p_posting_date, CURRENT_DATE)` | كذلك |
| S3 | `rpc_cancel_stock_adjustment` (إدراج مباشر للحركة العاكسة) | `CURRENT_DATE` | المحلي؛ `posting_time` محلي |
| S4 | `rpc_consume_material_event` (الصرف اليدوي M192/194/211) | يمرر `CURRENT_DATE` | يمرر التاريخ المحلي (من القراءة نفسها التي تختار صف WIP) |
| S5 | `wardah_internal.mfg_backflush_on_approve_207` (صرف آلي وعكس) | يمرر `CURRENT_DATE` مرتين، ويكتبه في `posting_date` للحركة 207 مرتين | المحلي في الأربعة |
| S6 | `rpc_return_material_issue_207` (مرتجع) | `CURRENT_DATE` للحركة وللسجل | المحلي |
| S7 | `wardah_internal.mfg_issue_capture_manual_207` (trigger الالتقاط) | `COALESCE(NEW.consumption_date, now())::date` بمنطقة الجلسة | `consumption_date` يُحوَّل بمنطقة المؤسسة لا الجلسة |
| S8 | `rpc_manual_stock_movement_v2` | يمرر `CURRENT_DATE` | المحلي |
| S9 | `rpc_post_goods_receipt` | `receipt_date` من الطلب، وإلا `CURRENT_DATE` | الافتراض المحلي؛ الصريح كما هو |
| S10 | `rpc_post_delivery_note` | `delivery_date` من الطلب، وإلا `CURRENT_DATE` | كذلك |
| S11 | `rpc_create_stock_adjustment` ← `rpc_submit_stock_adjustment` | `adjustment_date`/`posting_date` من الطلب، وإلا `CURRENT_DATE` عند الإنشاء؛ الاعتماد يستعمل المخزَّن | الافتراض المحلي عند الإنشاء؛ `rpc_submit_stock_adjustment` بلا تغيير |

لا يوجد كاتب SLE آخر في المخطط (البحث شمل كل الدوال في `public` و`wardah_internal`). الـtriggers على SLE (187، UoM) لا تكتب تواريخ.

### 3.2 كتّاب القيود (`gl_entries.entry_date`)

| # | الكاتب | مصدر `entry_date` اليوم | التغيير في 212 |
|---|---|---|---|
| G1 | `rpc_create_journal_entry(jsonb)` (المسار القانوني) | `entry_date` من الطلب، وإلا `CURRENT_DATE` | الافتراض المحلي |
| G2 | `wardah_create_posted_voucher_gl` (سندات القبض والصرف) | `coalesce(p_entry_date, current_date)` في خمسة مواضع | الافتراض المحلي، محسوبًا مرة واحدة |
| G3 | `rpc_post_event_journal` | `COALESCE(p_jv_date, CURRENT_DATE)` | الافتراض المحلي |
| G4 | `rpc_post_work_center_oh` | `COALESCE(p_jv_date, CURRENT_DATE)` | الافتراض المحلي |
| G5 | `rpc_post_settlement` (نهاية الخدمة) | `entry_date` من الطلب، وإلا `CURRENT_DATE` | الافتراض المحلي |
| G6 | `rpc_cancel_stock_adjustment` (قيد الإلغاء) | `CURRENT_DATE` | تاريخ الحركة العاكسة نفسه (ك2: قيد المخزون بتاريخ SLE) |
| G7 | `rpc_create_matched_supplier_invoice_v149` | `invoice_date` من الطلب، وإلا `CURRENT_DATE` | الافتراض المحلي |

بلا تغيير لأنها لا تخترع تاريخًا: `rpc_submit_stock_adjustment` (تاريخ المستند)، `rpc_reverse_manual_journal_entry` (تاريخ العكس إلزامي)،
`rpc_post_manual_journal_entry`، `rpc_create_manual_journal_entry`، `rpc_post_payroll_run` (آخر يوم في شهر الرواتب)، ومساري ترحيل السندات 169
(يمرران تاريخ المستند إلى G2).

### 3.3 القيم الافتراضية للأعمدة

ثمانية أعمدة تاريخ افتراضها `CURRENT_DATE` (UTC): `gl_entries.entry_date`، `stock_adjustments.posting_date`، `goods_receipts.receipt_date`،
`delivery_notes.delivery_date`، `customer_collections.collection_date`، `supplier_payments.payment_date`، `sales_invoices.invoice_date`،
`supplier_invoices.invoice_date`؛ و`stock_ledger_entries.posting_time` افتراضه `CURRENT_TIME`. الافتراض لا يعرف `org_id` فلا يمكن جعله محليًا،
ولا يميز trigger بين «غائب» و«صريح يساوي اليوم». القرار في §8 (ق3).

### 3.4 الواجهة

37 ملفًا في `src` (خارج الاختبارات) تحسب تاريخ النموذج الافتراضي بـ`new Date().toISOString().split('T')[0]`، وهو يوم UTC، منها نماذج الاستلام والتسوية والتحويل
وسندات القبض والصرف وعكس القيد (`GoodsReceiptController.ts`، `stockAdjustmentHelpers.ts`، `StockTransfer.tsx`، `CustomerReceipts.tsx`،
`SupplierPayments.tsx`، `journal-service.ts`). هذه ترسل تاريخًا **صريحًا**، فلا يصلحها 212. إصلاحها PR واجهة لاحق (DB-first بحسب CLAUDE.md)
يأخذ «اليوم» من منطقة المؤسسة، لا من منطقة المتصفح ولا UTC.

## 4) التصميم

### 4.1 المساعد الموحّد

```text
wardah_internal.org_local_now_212(p_org uuid, p_at timestamptz) RETURNS timestamp   -- بلا منطقة
wardah_internal.org_local_date_212(p_org uuid, p_at timestamptz) RETURNS date       -- (org_local_now_212(...))::date
```

1. إن كان لـ`p_org` نسخة تقويم 206 نافذة عند `p_at` (`mfg_period_calendar_at_206`): المنطقة = منطقة النسخة.
2. وإلا: `organizations.timezone`.
3. المنطقة يجب أن تكون في `pg_timezone_names`، وإلا `ORG_TIMEZONE_INVALID` (SQLSTATE `22023`). **لا رجوع إلى UTC** (هـ7).
4. إن وُجدت نسخة تقويم نافذة ومنطقتها ≠ `organizations.timezone`: `ORG_TIMEZONE_CALENDAR_MISMATCH` (`55000`). هذا الحارس الدفاعي؛ الحارس
   الأساسي عند المصدر (§4.2).
5. المؤسسة غير موجودة: `ORG_TIMEZONE_ORG_MISSING`.

الدالة `STABLE`، `SECURITY INVOKER`، `search_path = ''`، بلا منح للعملاء (يستدعيها كتّاب `SECURITY DEFINER` فقط). `p_at` يأتي دائمًا من `now()`
في الكاتب، فتأخذ كل حركات المعاملة الواحدة اللحظة نفسها.

**علاقته بمساعد 208:** `mfg_issue_local_date_208` يبقى بعقده (يرفض بلا تقويم، قرار ق3 في 211)، لأن صف WIP مشتق من تقويم 206. يُستبدل جسمه
ببصمة ليضيف فحص التطابق (البند 4) فقط، فلا يختلف «اليوم» بين اختيار صف WIP وتاريخ الحركة. القرار في §8 (ق4).

### 4.2 الحارس عند المصدر

trigger جديد `BEFORE UPDATE OF timezone ON public.organizations`: إن كانت للمؤسسة أي نسخة تقويم 206، وكانت المنطقة الجديدة تخالف منطقة النسخة
النافذة الآن أو أي نسخة لاحقة، يُرفض التغيير بـ`ORG_TIMEZONE_LOCKED_BY_CALENDAR`. trigger لا `CREATE OR REPLACE` على
`update_organization_profile`، لأنه يغطي كل مسارات التعديل (RPC الملف، والكتابة المباشرة إن بقيت منحة UPDATE)، ولا يمس دالة لا تخص 212.

تغيير منطقة مؤسسة لها تقويم يصبح عملية مقصودة: نسخة تقويم جديدة بالمنطقة الجديدة وتاريخ سريان، ثم تعديل المؤسسة. مسار موحّد لهذه العملية خارج
212 (§9).

### 4.3 `posting_time` المحلي (إضافة على نص هـ7)

`stock_ledger_entries.posting_datetime` عمود مولَّد = `posting_date + posting_time`، و`posting_time` افتراضه `CURRENT_TIME` (UTC). لو صار التاريخ
محليًا وبقي الوقت UTC لانقلب الترتيب داخل اليوم الواحد:

| الحركة | المحلي | `posting_date` | `posting_time` (UTC) | `posting_datetime` |
|---|---|---|---|---|
| أ | 1 ديسمبر 00:15 | 1 ديسمبر | 21:15 | 1 ديسمبر 21:15 |
| ب | 1 ديسمبر 20:00 | 1 ديسمبر | 17:00 | 1 ديسمبر 17:00 |

«ب» أحدث فعلًا وتظهر أقدم. هذا الترتيب تستعمله `rpc_cancel_stock_adjustment` (رفض الإلغاء عند وجود حركة لاحقة)، و`rpc_subledger_gl_reconciliation`
(81، ثم 183؛ آخر `qty_after_transaction` لكل صنف ومخزن). لذلك يكتب كل إدراج في SLE (S1–S3) `posting_time` صراحةً =
`org_local_now_212(org, now())::time`. لا يُغيَّر افتراض العمود (§3.3).

للمستند المؤرخ بتاريخ سابق (استلام بتاريخ 20 نوفمبر يُدخل في 1 ديسمبر) يبقى السلوك الحالي: التاريخ الصريح ووقت الإدخال، والوقت الآن محلي.

### 4.4 الحدّ بين الاصطلاحين في السجل التاريخي

الصفوف قبل 212 تبقى UTC (تاريخًا ووقتًا)، ولا backfill (القاعدة الذهبية). لمنطقة موجبة الإزاحة كالرياض، القيم بعد 212 = UTC + 3 ساعات، فلا تنعكس
أي حركة لاحقة لتصبح أقدم من سابقة عبر لحظة التطبيق؛ وتظهر فجوة 3 ساعات مرة واحدة في `posting_datetime`. لمنطقة سالبة الإزاحة ينعكس الترتيب
داخل نافذة الإزاحة بعد التطبيق، لذلك يكشفها تقرير الجاهزية (§5) ويشترط التطبيق عدم وجودها أو قرارًا صريحًا.

### 4.5 الكتّاب

كل كاتب في §3.1 و§3.2 يحسب `v_local := wardah_internal.org_local_now_212(v_org, now())` **مرة واحدة** قبل أول كتابة، ويستعمل `v_local::date`
بدل `CURRENT_DATE` و`v_local::time` لـ`posting_time`. المسارات التي تأخذ قفل التقويم 206 اليوم (211) تبقى بترتيب أقفالها؛ المساعد قراءة فقط
ولا يأخذ قفلًا.

`assert_period_open` والحارس `trg_gl_entries_period_guard` بلا تغيير؛ يتلقيان تاريخًا محليًا صحيحًا.

## 5) تقرير الجاهزية (قراءة فقط، قبل التطبيق)

ملف `docs/db/org-local-date-212/readiness_212.sql` بنمط 211، يُشغَّل على 211 قبل التطبيق، ولا يكتب ولا يمنح:

| الفحص | المعنى | شرط التطبيق |
|---|---|---|
| `ORG_TIMEZONE_INVALID` | مؤسسة `timezone` فيها NULL أو فارغ أو غير موجود في `pg_timezone_names` | صفر؛ وإلا تُرفض كل كتابات مخزونها وقيودها بعد 212 |
| `ORG_CALENDAR_TIMEZONE_MISMATCH` | نسخة تقويم 206 نافذة أو لاحقة تخالف منطقة المؤسسة | صفر |
| `ORG_NEGATIVE_OFFSET` | منطقة إزاحتها الحالية سالبة (§4.4) | صفر أو قرار مالك |
| `SLE_LATE_UTC_WINDOW` | عدد صفوف SLE التاريخية الواقعة في نافذة «اليوم التالي محليًا» لكل مؤسسة وشهر | معلوماتي فقط؛ لا تصحيح |
| `GL_DEFAULT_DATED_ROWS` | قيود `entry_date` فيها = يوم UTC لـ`created_at` ويختلف عن اليوم المحلي | معلوماتي فقط |

## 6) البصمات والاستبدال

كل `CREATE OR REPLACE` يشترط بصمة `md5(prosrc)` الحالية ويقف مغلقًا عند الاختلاف، ويُعاد تثبيت المالك والمنح كما هي، وتُثبَّت البصمات بعد 212
في الـrunbook. بصمات ما قبل 212 (Fresh DB حتى 211):

| الدالة | البصمة قبل 212 |
|---|---|
| `wardah_apply_stock_incoming` (9) | `a3e6268c27d4069147335c37315c1d1d` |
| `wardah_apply_stock_incoming` (10) | `1a6d9f573266cf7c54c54041adddb5e4` |
| `wardah_apply_stock_outgoing` (8) | `8a26b1af651951203e57f4232dbbf74e` |
| `wardah_apply_stock_outgoing` (9) | `2f5e86d40b332a0faf49a9b4761af683` |
| `rpc_cancel_stock_adjustment` | `a0f15a98ae2827830ddc24f271546847` |
| `rpc_consume_material_event` (بصمة 211) | `47d1565e25308507c2634c9677956f8e` |
| `mfg_backflush_on_approve_207` | `99de3c5b04934ab97c943bdfff90d0a7` |
| `rpc_return_material_issue_207` | `8b8c8e585a6a7a9e7d61fea0de2aa970` |
| `mfg_issue_capture_manual_207` (بصمة 211) | `f7018d7f868e7a9478e7445683110af2` |
| `rpc_manual_stock_movement_v2` | `249996c7446cb4a2e209e77e30951458` |
| `rpc_post_goods_receipt` | `b736483c01da88f45f5b7cd62107c1ff` |
| `rpc_post_delivery_note` | `75e018cdcfe6925de627dac44107175d` |
| `rpc_create_stock_adjustment` | `b7b9e2c3623ad4ea053e19576e30f4e2` |
| `rpc_create_journal_entry(jsonb)` | `9850606ba8212a9a04cd8b2c0ac2c482` |
| `wardah_create_posted_voucher_gl` | `4d4b5ae839b5a89c3e8ca362b1d31a1c` |
| `rpc_post_event_journal` | `73444c7a60aad147ae2aab3170f1aeb7` |
| `rpc_post_work_center_oh` | `19f07f06765875480c409c606407fb0a` |
| `rpc_post_settlement` | `33e4f6c7e35995d36c1fd0688d121d03` |
| `rpc_create_matched_supplier_invoice_v149` | `fbd11d2df6b381b2eba2df1f9ae3c136` |
| `mfg_issue_local_date_208` (إن اعتُمد ق4) | `358274a98bde744d17619c6c1648a692` |

20 دالة (19 بدون ق4). **تنبيه سلاسل العقود:** `rpc_create_journal_entry` يحمل عقد 179 (idempotency وإغلاق المنح)، وG2 عقد 169، و`rpc_consume_material_event`
اتحاد 192/194/211، والمساعدان S1/S2 عقد 191 (قفل المخزون). الاستبدال يمس سطور التاريخ وحدها، وتثبت مقارنة الجسم قبل وبعد (diff نصي في
القبول) أن لا سطر آخر تغيّر.

## 7) القبول (E7 موسّعًا)

مؤسسة R بالرياض لها تقويم 206، ومؤسسة T بالرياض بلا تقويم، ومؤسسة X منطقتها غير صالحة. اللحظات: 20:45 و20:59:59.999999 و21:00 و21:15 UTC يوم
30 نوفمبر.

1. **لكل كاتب في §3.1 و§3.2 (S1–S11، G1–G7):** المسار بلا تاريخ صريح يكتب 30 نوفمبر عند أول لحظتين و1 ديسمبر عند الأخيرتين؛ و`posting_time` =
   الوقت المحلي. للصرف: `posting_date` وصف WIP وتاريخ سجل 207 متطابقة.
2. **منطقة الجلسة لا تغيّر النتيجة:** التكرار تحت `SET TimeZone` = `UTC` و`America/New_York` و`Asia/Tokyo`.
3. **التاريخ الصريح لا يتغير:** استلام بتاريخ 20 نوفمبر يبقى 20 نوفمبر.
4. **بلا تقويم:** T تأخذ منطقتها من `organizations.timezone` في كتّاب المخزون والقيود؛ والصرف لـT يبقى مرفوضًا `MFG_PERIOD_CALENDAR_NOT_IN_FORCE` (211).
5. **منطقة غير صالحة:** كل كاتب لـX يُرفض `ORG_TIMEZONE_INVALID`، وصفر صفوف.
6. **التطابق:** تعديل منطقة R يُرفض `ORG_TIMEZONE_LOCKED_BY_CALENDAR`؛ وتعطيل الـtrigger مؤقتًا داخل القبول ثم الكتابة تُرفض
   `ORG_TIMEZONE_CALENDAR_MISMATCH` في المساعد.
7. **الترتيب:** حركتا §4.3 (أ، ب) لكاتبين مختلفين على الصنف نفسه: `posting_datetime(ب) > posting_datetime(أ)`؛ وإلغاء تسوية سابقة لـ«ب» يُرفض لوجود
   حركة لاحقة؛ والتسوية بين الدفتر الفرعي والعام تأخذ رصيد «ب».
8. **الفترة:** نوفمبر مغلق، وحركة وقيد عند 21:15 UTC يمران في ديسمبر؛ وعند 20:45 UTC يُرفضان `PERIOD_CLOSED`.
9. **حدّ الاصطلاحين:** صف SLE تاريخي (UTC) يبقى بلا تغيير، وأول حركة بعد 212 أحدث منه في `posting_datetime`.
10. **البصمات:** قبل 212 كما في §6، وبعده كما في الـrunbook؛ وإعادة التطبيق تُرفض.
11. **الانحدار:** مجموعات القبول الموجودة لـ153 و166–169 و178 و179 و183–187 و190 و191 و195 و200 و203 و205–211، مع استثناءات 207/208 الموثقة في
    runbook 211 §7.

## 8) قرارات مطلوبة من المالك

| # | السؤال | التوصية | البديل |
|---|---|---|---|
| ق1 | منع تغيير منطقة مؤسسة لها تقويم 206 عند المصدر | **trigger على `organizations`** يرفض المخالفة (§4.2) | فحص المساعد وحده، فتتوقف كتابات المؤسسة كلها بعد تغيير خاطئ بدل رفضه لحظة التعديل |
| ق2 | `posting_time` محلي مع `posting_date` | **نعم** (§4.3)؛ بدونه ينقلب ترتيب `posting_datetime` | التاريخ وحده كنص هـ7، مع قبول الانقلاب |
| ق3 | افتراضات الأعمدة الثمانية | **تبقى في 212**، لأن الكتّاب القانونيين يمررون التاريخ صراحة بعد 212، والكتابة المباشرة مسار يُغلق لا يُصلح؛ ويُدرج الإغلاق في متابعة | trigger `BEFORE INSERT` يملأ NULL محليًا مع جعل الافتراض NULL؛ يغيّر عقد ثمانية جداول |
| ق4 | فحص التطابق في `mfg_issue_local_date_208` أيضًا | **نعم**، استبدال ببصمة يضيف الفحص فقط | تركه، فيعتمد الصرف على حارس المصدر وحده |
| ق5 | مؤسسة بلا منطقة صالحة | **رفض** (نص هـ7)، وتقرير الجاهزية صفر قبل التطبيق | الرجوع إلى `Asia/Riyadh` (افتراض العمود)؛ يخالف هـ7 |

## 9) خارج النطاق

- التاريخ الصريح الذي يرسله المستخدم أو الواجهة لا يُعدَّل ولا يُعاد تفسيره.
- إصلاح أيام UTC في نماذج الواجهة (§3.4): PR واجهة بعد تطبيق 212.
- قيد المواد عند كل صرف وقيد اللحاق (214، ك3).
- backfill لتواريخ SLE أو القيود التاريخية؛ التقرير معلوماتي.
- مسار موحّد لتغيير منطقة مؤسسة لها تقويم (نسخة تقويم + تعديل المؤسسة في معاملة واحدة).
- تواريخ غير محاسبية بـ`CURRENT_DATE`: `payroll_runs.run_date`، و`termination_date` في التسوية، ومقارنة الاستحقاق في إعادة سند الصرف إلى مسودة،
  و`posting_date` في تقارير التقادم.
- صيانة صفوف WIP في 196–198 وما حسمته 211.

## 10) شروط التطبيق (لاحقًا، بتفويض مستقل)

1. 211 مطبّقة على البيئة الهدف (212 تشترطها ترتيبًا وبصمةً).
2. تقرير الجاهزية: `ORG_TIMEZONE_INVALID` و`ORG_CALENDAR_TIMEZONE_MISMATCH` صفر، و`ORG_NEGATIVE_OFFSET` صفر أو بقرار.
3. مطابقة بصمات §6 على البيئة الهدف بقراءة فقط.
4. PR الواجهة (§3.4) لا يُدمج قبل تطبيق 212 والتحقق منه.
