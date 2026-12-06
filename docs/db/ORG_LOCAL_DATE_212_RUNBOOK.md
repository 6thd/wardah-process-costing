# Migration 212 — التاريخ المحلي للمؤسسة في حركات المخزون والقيود، وترتيب الإدخال، والرصيد في تاريخ (OPEN-208-2، هـ7)

**الحالة:** في المستودع فقط، على فرع Draft PR #346. **غير مدموجة وغير مطبّقة على أي بيئة.** الدمج والتطبيق على Staging وProduction يحتاج كل
منها تفويضًا منفصلًا من المالك.
**الملف:** `sql/migrations/212_org_local_posting_date.sql`.
**التصميم المعتمد:** [ORG_LOCAL_DATE_212_DESIGN.md](ORG_LOCAL_DATE_212_DESIGN.md) عند `e18556c5` (اعتماد المالك 2026-12-04).
**القبول:** `.github/workflows/org-local-date-212-acceptance.yml`.
**الترتيب:** بعد 211 مباشرة، وتشترطها (`M212_REQUIRES_M211`) وتثبّت بصمات 22 جسمًا قبل الاستبدال (`M212_FROZEN_<tag>_DRIFT`).

---

## 1) شروط المالك عند تفويض التنفيذ (2026-12-04) وأين تُثبت

| الشرط | التنفيذ | الإثبات |
|---|---|---|
| فصل دقة الكميات عن دقة القيم، وكشف فرق الهللة | تقرير الجاهزية: كمية مختلفة إن تجاوز الفرق 0.000001، وقيمة مختلفة إن بلغ 0.005؛ فالهللة (0.01) تُكشف دائمًا | `acceptance_212_readiness.sh`: كمية +0.00001 ← نتيجة كمية فقط؛ قيمة +0.01 ← نتيجة قيمة فقط؛ قيمة +0.004 ← لا نتيجة |
| مطابقة الطرفين حتى عند غياب أحدهما | التقرير يجمع SLE والـbins بـ`FULL JOIN`، والطرف الغائب صفر، ويسمّي الجهة (`both`/`sle_only`/`bin_only`)؛ والمطابقة مع الأستاذ العام تعرض الطرفين وإن غاب أحدهما | الجاهزية P5 وP6؛ القبول §6: «مخزون بلا قيود» و«قيود بلا مخزون» كلاهما `unbalanced` بفرق كامل |
| الحركة العاكسة كميةً وقيمةً وصنفًا ومخزنًا وعدم تكرارها | القبول §7؛ والتقرير يكشف الغياب والعكس الناقص والتكرار والعكس بلا أصل | القبول: صف عاكس واحد = −الأصل كمية وقيمة، الصنف والمخزن نفسيهما، إلغاء ثانٍ `duplicate` بلا صف جديد؛ الجاهزية P8–P11 |
| الإلغاء قبل التسوية وبعدها وبعد الإلغاء، للدالتين وللأستاذ العام | القبول §7 بتواريخ نسبية لليوم المحلي (d0، d1، اليوم) | `get_stock_balance_at_date` و`rpc_subledger_gl_reconciliation` وقيمة الأستاذ العام في كل مرحلة، بأرقام حرفية |
| مطابقة بقيود ذات قيم متوقعة مستقلة، وفرق متعمد | قيود القبول تُكتب بمبالغ حرفية من السيناريو، لا من SLE | §6: قيد 0.01 في 1 ديسمبر يجعلها `unbalanced` بفرق 0.01 ولا يمس 30 نوفمبر |
| كمية صفرية مع قيمة متبقية | `get_stock_balance_at_date`: المعدل `CASE WHEN SUM(qty)=0 THEN 0` والقيمة كما هي | §8: كمية 0، معدل 0، قيمة 1، بلا قسمة على صفر؛ والمطابقة تُظهر الفرق 1 |
| إعادة التقييم الرجعي خارج 212 وقرار محاسبي مستقل | لا يعيد 212 حساب أي قيمة مسجلة | §8 من هذه الوثيقة (OPEN-212-2) |

RED: على 211 يرفض القبول (`AP212_NOT_APPLIED`)، ويجد مسبار السلوك `acceptance_212_red_probe.sql` الأخطاء الخمسة المعروفة بالضبط (رصيد 30 نوفمبر و1 ديسمبر،
ومطابقتهما، وقبول إلغاء تسوية بعد حركة مؤرخة سابقًا)، والمسبار نفسه ينجح بعد 212.

---

## 2) ما تغيّره 212

| # | الكائن | التغيير |
|---|---|---|
| 1 | `wardah_internal.org_local_now_212` / `org_local_date_212` / `org_timezone_name_212` (جديدة) | الساعة المحلية للمؤسسة: منطقة تقويم 206 النافذ، وإلا `organizations.timezone`؛ رفض `ORG_TIMEZONE_CALENDAR_MISMATCH` و`ORG_TIMEZONE_INVALID` و`ORG_TIMEZONE_ORG_MISSING`؛ بلا UTC ولا منطقة الجلسة. المنطقة الصالحة معيار واحد: الاسم بعد حذف المسافات موجود في `pg_timezone_names` (§10، R2). لا EXECUTE لأي دور عميل |
| 2 | `wardah_internal.mfg_issue_local_date_208` | يبقى عقده (التقويم مطلوب) ويأخذ اليوم من المساعد، فيرث فحص التطابق |
| 3 | trigger `zz_org_timezone_freeze_212` على `organizations` | تجميد المنطقة (`ORG_TIMEZONE_CHANGE_FROZEN`)، مع استثناء واحد: من منطقة فارغة أو غير معروفة إلى منطقة معروفة لمؤسسة بلا تقويم 206. العميل يتلقى `FROZEN` لا خطأ صلاحية |
| 4 | `stock_ledger_entries.entry_seq` + تسلسل + فهرسان + trigger إدراج وtrigger تعديل | رقم ترتيب الإدخال: يولّده الخادم عند كل إدراج (القيمة المرسلة تُتجاهل)، فريد، لا يُعدَّل (`SLE_ENTRY_SEQ_IMMUTABLE`)، والفجوات مقبولة؛ الصفوف القائمة NULL. trigger الإدراج نفسه يضع `posting_time` بالوقت المحلي |
| 5 | 19 كاتبًا (S1–S11، G1–G7) + `wardah_internal.org_posting_date_212` (جديدة) | كل رجوع إلى «اليوم» (`CURRENT_DATE`، `now()::date`) صار التاريخ المحلي للمؤسسة. التاريخ الصريح يبقى كما أرسله المستدعي، لكنه لا يتجاوز فحص المنطقة: كل كاتب يحلّ تاريخه عبر `org_posting_date_212(org, explicit)` بدل `COALESCE(explicit, helper)` (§10، R1) |
| 5ب | trigger `zz_gl_entry_org_zone_guard_212` على `gl_entries` (`BEFORE INSERT OR UPDATE OF entry_date, org_id`) | كل قيد، أيًا كان كاتبه وسواء كان تاريخه صريحًا، يُرفض لمؤسسة منطقتها غير صالحة أو مختلفة عن تقويمها؛ مقابل trigger الإدراج في `stock_ledger_entries`. `SECURITY DEFINER` ليصل كل دور كاتب إلى خطأ `ORG_TIMEZONE_*` نفسه لا خطأ صلاحية |
| 5ج | المسارات العامة `rpc_post_manual_event_journal` و`rpc_post_manual_work_center_oh` و`rpc_reverse_manual_journal_entry` (178) | الافتراض `DEFAULT CURRENT_DATE` صار `DEFAULT NULL::date` (التوقيع والمنح كما هما)، فالتاريخ المحذوف يصل الكاتب NULL فيأخذ اليوم المحلي؛ والعكس يحلّ تاريخه مرة واحدة عبر `org_posting_date_212` قبل فحص الفترة (§11، C1) |
| 6 | `rpc_cancel_stock_adjustment` | ترتيب بمفتاح الإدخال `(entry_seq IS NOT NULL, entry_seq, posting_datetime, id)`؛ حركة أُدخلت بعد التسوية، ولو بتاريخ أقدم، ترفض الإلغاء |
| 7 | `get_stock_balance_at_date` و`rpc_subledger_gl_reconciliation` (كتلة SLE فقط) | الرصيد في تاريخ = مجموع `actual_qty` و`stock_value_difference` لكل الصفوف المؤرخة في التاريخ أو قبله (الأصل الملغى وصفه العاكس معًا)، بالقيم المسجلة |

لا تغيير على: افتراضات الأعمدة (OPEN-212-1)، التواريخ غير المحاسبية، الواجهة، أي صف قائم. لا منح ولا إصلاح تلقائي.

---

## 3) شروط التطبيق (عند تفويض منفصل لكل بيئة)

1. 211 مطبّقة على البيئة الهدف ومطابقة لبصماتها.
2. تقرير الجاهزية (§5) بقراءة فقط: صفر في `ORG_TIMEZONE_INVALID` و`ORG_CALENDAR_TIMEZONE_MISMATCH` و`SLE_BIN_QTY_MISMATCH` و`SLE_BIN_VALUE_MISMATCH`
   و`SLE_CANCELLED_WITHOUT_REVERSAL` و`SLE_REVERSAL_*` و`INVENTORY_LEGACY_LEDGER_PRESENT`، أو قرار مالك مسجّل لكل نتيجة.
3. مطابقة بصمات ما قبل 212 (التصميم §6) بقراءة فقط.
4. التطبيق: `psql -v ON_ERROR_STOP=1 --single-transaction -f sql/migrations/212_org_local_posting_date.sql`. إعادة التطبيق تُرفض `M212_ALREADY_APPLIED`.
5. بعده: بصمات §4، وصفر صفوف بـ`entry_seq` غير NULL لحظة التطبيق، وتقرير الجاهزية مرة أخرى.
6. `ADD COLUMN entry_seq` بلا افتراض: قفل `ACCESS EXCLUSIVE` لحظي بلا إعادة كتابة؛ الفهرسان جزئيان على صفوف عددها صفر لحظة الإنشاء (`lock_timeout` 10 ثوانٍ).
7. PR الواجهة (التصميم §9.1) لا يُدمج قبل التطبيق والتحقق.

---

## 4) البصمات بعد 212 (`md5(prosrc)`)

```
public.get_stock_balance_at_date(uuid,uuid,date) 91e9d9bf7ff487bd78dc79c3840d2539
public.rpc_cancel_stock_adjustment(uuid,text) 91159ad4275c7bd66652ad4f7b3f553e
public.rpc_consume_material_event(uuid,uuid,uuid,jsonb) b60f2ec24e05aae8134f0d1bdca9b1a7
public.rpc_create_journal_entry(jsonb) e7b43a41768475b457580a216cd18ea7
public.rpc_create_matched_supplier_invoice_v149(jsonb) 32e7b02fbc94fb8669eda26b05d26726
public.rpc_create_stock_adjustment(jsonb) e1622ffa9285796bf6c25622863a0590
public.rpc_manual_stock_movement_v2(jsonb) 5a6dc3f12559771694369b346f9f9e2e
public.rpc_post_delivery_note(jsonb) 99b40348f1a8d2997a28b9890a65402f
public.rpc_post_event_journal(text,numeric,text,text,uuid,uuid,text,date) 405a986874cba6a54b8ad1bcb6826f9c
public.rpc_post_goods_receipt(jsonb) 12afd017a5f78de371c4396865b3fad6
public.rpc_post_manual_event_journal(text,numeric,text,text,uuid,uuid,text,date) 69bc46fa731ee6e5fd8b8286b3797f11
public.rpc_post_manual_work_center_oh(text,numeric,text,text,uuid,uuid,text,date) 37d8350b8f49b5810ddca27745d15f9c
public.rpc_post_settlement(jsonb) d4afacbfeaab01b5bcae7a66d2e1eed8
public.rpc_post_work_center_oh(text,numeric,text,text,uuid,uuid,text,date) 9b864ce1716ff1bfe07e90c727a3370a
public.rpc_return_material_issue_207(uuid,uuid,numeric,text,uuid) cc2e82558badf7eea44f8515c5adc84f
public.rpc_reverse_manual_journal_entry(uuid,text,date) 3b681dbdae15821ea9438ecd07753b5b
public.rpc_subledger_gl_reconciliation(date,uuid,text[],text[]) ebe53575df0bda1c4cb78e3aa320e9f1
public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date) 31fb0f0e73f8a750ce2bc83aaac9aaff
public.wardah_apply_stock_incoming(uuid,uuid,uuid,numeric,numeric,text,uuid,text,date,uuid) d546f42c9018c6d4e17f42188226bf27
public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date) 952a6211a8dd7c77f499c2d8128666b7
public.wardah_apply_stock_outgoing(uuid,uuid,uuid,numeric,text,uuid,text,date,uuid) 01a5b618ac2dcbfc9293c851611a13d2
public.wardah_create_posted_voucher_gl(uuid,text,uuid,text,date,text,uuid,uuid,numeric,uuid) efe979a86f2a09d2fc735189e5d63539
wardah_internal.gl_entry_org_zone_guard_212() 0e554c904eb442a902525d90b861d1c1
wardah_internal.mfg_backflush_on_approve_207(uuid,uuid) bb2f10405b95b174c90177883bd53f24
wardah_internal.mfg_issue_capture_manual_207() 55c427b135627cdb7961d09d7dc02923
wardah_internal.mfg_issue_local_date_208(uuid,timestamp with time zone) de79b8ae0da8ee25b29de2f753e04f36
wardah_internal.org_local_date_212(uuid,timestamp with time zone) 55f58283e26e0ebc8d4ef5cc6234a365
wardah_internal.org_local_now_212(uuid,timestamp with time zone) 4c8184a4d25f7334890f71698a7fac0f
wardah_internal.org_posting_date_212(uuid,date) 03735e339f870edb48e24054e64454b9
wardah_internal.org_timezone_freeze_212() 4eaca2d5dcb8eb3bd810d69185e48ae0
wardah_internal.org_timezone_name_212(text) 98d31643223aa202612581c4924be5c5
wardah_internal.sle_entry_seq_immutable_212() 01f45e9afb564fa51ed58c094b6d861d
wardah_internal.sle_entry_seq_local_time_212() 7cf623a372dcd0b3b4a95d517caf4bc6
```

---

## 5) تقرير الجاهزية

`docs/db/org-local-date-212/readiness_212.sql`، للقراءة فقط، يعمل على 211 و212. سطر لكل نتيجة: `finding|org_id|subject|detail`.

| النتيجة | الشرط |
|---|---|
| `ORG_TIMEZONE_INVALID`، `ORG_CALENDAR_TIMEZONE_MISMATCH` | صفر قبل التطبيق؛ وإلا تُرفض كل كتابات المؤسسة بعده |
| `SLE_BIN_QTY_MISMATCH` (> 0.000001)، `SLE_BIN_VALUE_MISMATCH` (≥ 0.005) | صفر أو قرار مالك؛ الجهة في `side` |
| `SLE_CANCELLED_WITHOUT_REVERSAL`، `SLE_REVERSAL_MISMATCH`، `SLE_REVERSAL_DUPLICATE`، `SLE_REVERSAL_WITHOUT_ORIGINAL` | صفر أو قرار مالك |
| `INVENTORY_LEGACY_LEDGER_PRESENT` | إن وُجد `public.inventory_ledger` فالمطابقة تقرأه قبل SLE، فلا يظهر أثر 212 فيها؛ قرار قبل التطبيق |
| `ORG_NEGATIVE_OFFSET`، `ORG_TIMEZONE_HAS_DST`، `SLE_SAME_INSTANT_TIES`، `SLE_BACKDATED_AFTER_LATER`، `SLE_CREATED_AT_NULL`، `SLE_LATE_UTC_WINDOW`، `GL_DEFAULT_DATED_ROWS` | معلوماتية، تُرفق بسجل التطبيق؛ `SLE_BACKDATED_AFTER_LATER` تعني أن أرصدة تواريخ سابقة **تتغير** بعد 212 تصحيحًا |

---

## 6) ملاحظات تشغيلية

1. **إدراج مباشر من `service_role` في `stock_ledger_entries`** يُرفض بعد 212 (trigger الإدراج `SECURITY INVOKER` ويحتاج `wardah_internal`). كل الكتّاب
   الخمسة الذين يدرجون في الجدول `SECURITY DEFINER` بمالك `postgres`، فلا يتأثرون. أي مسار تشغيلي خارجها يُرفض مغلقًا، وهذا مقصود (OPEN-212-1).
2. **تقريب الكتّاب:** `stock_value` و`stock_value_difference` يُقرَّبان كلٌّ على حدة إلى أربع خانات، فقد يختلف تغيّر `stock_value` عن
   `stock_value_difference` بوحدة في الخانة الأخيرة (0.0001) في صف صرف. ظهر في اختبار التزامن (صف واحد من 102). مجموع الصفوف قد يبتعد عن
   `bins.stock_value` بهذا المقدار مع كثرة الصرف؛ إن بلغ نصف هللة ظهر في الجاهزية `SLE_BIN_VALUE_MISMATCH`. سلوك سابق لـ212 لا تغيّره؛ حجمه
   مقيس في §10 (OPEN-212-3).
3. **`get_stock_balance_at_date`** بقيت `SECURITY INVOKER` بلا مرشّح مؤسسة كما كانت (RLS يحكمها)، ولا تعيد صفًا إن لم يوجد صف مؤرخ في التاريخ أو قبله.
4. **افتراض `p_as_of_date` في المطابقة** ما زال `CURRENT_DATE` (UTC) حين لا يرسل المستدعي تاريخًا؛ الواجهة ترسله صراحةً. يُضم إلى OPEN-212-1.
5. **ترتيب الإدخال للصفوف التاريخية** (NULL) يبقى `posting_datetime` ثم `id`، وكل صف جديد يأتي بعدها.

---

## 7) أثر 212 على حزم القبول السابقة (موثّق، ومثبت في CI)

| الحزمة | النتيجة بعد 212 | السبب |
|---|---|---|
| 144–148، 166–168 (العقود الحالية)، 170–174، 176، 178، 180، 183–185، 191 (المطابقة)، 195، 200، 201، 205، 209، 210، المرجعيتان، حارس DEFINER، تزامن 211 وجاهزيتها | تنجح كاملة | — |
| 204 و206 | تنجحان كاملتين مع تعطيل trigger التجميد وحده | تغيّران `organizations.timezone` لاختبار قواعدهما؛ 212 تجمّدها عمدًا |
| 207 و208 | كما في workflow 211: 207 تنجح مع تعطيل trigger حدود الشهر، و208 تتوقف عند `PR208_1C_MANUAL_ROW` وحده | سبب 211 نفسه |
| 211 | تتوقف عند آخر فحص فقط: `AP211_5_CURRENT_DATE` للصرف اليدوي | الفحص يعدّ `CURRENT_DATE` واحدًا في جسم الصرف، و212 تستبدله بالتاريخ المحلي عمدًا |

حزم 149 و153 و166–169 (دورات السندات) و175 و179 و181 و186–190 تحتاج إعداداتها الخاصة وتعمل في workflows مستقلة؛ ما يبني منها السلسلة كاملة سيشمل 212.

---

## 8) OPEN-212-2: إعادة التقييم الرجعي — قرار محاسبي مستقل

**المسألة:** صرف سُجّل بمتوسط التكلفة وقت إدخاله؛ ثم أُدخل استلام مؤرخ قبله بتكلفة مختلفة. 212 تحفظ القيمة المسجلة: الرصيد في تاريخ = مجموع القيم
المسجلة، فيطابق الأستاذ العام. لو أُعيد التقييم بترتيب التاريخ لتغيّرت تكلفة الصرف.

**المثال (المؤسسة B في القبول):** 30 نوفمبر استلام 100 × 10، 1 ديسمبر صرف 20، ثم استلام متأخر 5 × 16 مؤرخ 30 نوفمبر. المسجّل: صرف بـ200، ورصيد 1 ديسمبر
85 بقيمة 880. بترتيب التاريخ: متوسط 30 نوفمبر 1080 ÷ 105، فالصرف ≈ 205.71، والرصيد ≈ 874.29، بفرق ≈ 5.71 بين المخزون والمصروف.

**الخيارات للقرار لاحقًا:** (أ) إبقاء القيمة المسجلة دائمًا (الوضع بعد 212)؛ (ب) إعادة تقييم بقيد تسوية في الفترة الحالية دون مس القيود المرحّلة؛
(ج) reposting كامل يعيد حساب الصفوف والقيود اللاحقة (يمس فترات مرحّلة، ويتعارض مع إقفال الفترات 210). لا شيء منها في 212، ولا يُبدأ إلا بقرار وتصميم مستقلين.

---

## 9) ما لا تفعله 212

- لا تطبيق على Staging أو Production، ولا تحقق مستضاف.
- لا backfill لـ`entry_seq` أو لتواريخ تاريخية، ولا تصحيح لنتائج الجاهزية.
- لا تغيير على الواجهة (التصميم §9.1) ولا على افتراضات الأعمدة (OPEN-212-1) ولا مسار تغيير المنطقة (§9.3).
- اختبار الكتّاب سلوكيًا (تاريخ محلي فعلي في الصف) يشمل S1 وS2 وS3 وS11 وG1. التاريخ الصريح مختبر سلوكيًا في كل كتّاب القيود (G1–G5 وG7
  والإدراج المباشر): رفض للمنطقة غير الصالحة والمختلفة، وحفظ التاريخ للمنطقة الصالحة (§10). مسارات الصرف (S4–S7) تعمل بعد 212 في حزمة 211 دون أن تفحص
  `posting_date`؛ وبقيتها وبقية الكتّاب (S8–S10، G2–G7) مثبتة بالفحص البنيوي في
  postflight (لا `CURRENT_DATE` ولا `now()::date` متبقٍ، ونداء المساعد موجود، وACL وSECURITY كما قبلها). اختبار فترة مغلقة على حد اليوم (التصميم §7
  بند 8) مثبت على مستوى المساعد بلحظات ثابتة لا على مستوى الكاتب.

---

## 10) المراجعة المستقلة على `46be15eb` (2026-12-05)

قُبلت الشروط المحاسبية السابقة، وطُلب قبل التحويل إلى Ready ثلاثة أمور. كل خلل مثبت باختبار يفشل على 212 كما كانت عند `46be15eb` وينجح بعد
الإصلاح: `scripts/ci/fresh-db/acceptance_212_review_guards.sql` (القبول في الـworkflow) وإضافات `acceptance_212_readiness.sh`.

### R1 — التاريخ الصريح لا يتجاوز حارس المنطقة

**الخلل:** كل كاتب قيود كان يحلّ تاريخه بـ`COALESCE(explicit, org_local_date_212(...))`، و`COALESCE` لا يقيّم الطرف الثاني حين يصل تاريخ، فيُكتب القيد
لمؤسسة منطقتها غير صالحة أو مختلفة عن تقويم 206. على `46be15eb`: 24 قيدًا كُتبت في الاختبار (G1–G5 والإدراج المباشر × أربع مؤسسات)، وG7 تجاوز
التاريخ إلى `AP_VENDOR_REQUIRED`.

**الإصلاح:** `wardah_internal.org_posting_date_212(org, explicit)` يفحص المنطقة دائمًا ثم يعيد التاريخ الصريح أو اليوم المحلي، ويستعمله كل كاتب في §2
بند 5 (كتّاب المخزون أيضًا؛ والـpostflight يرفض أي `COALESCE(…, org_local_date_212(…))` متبقٍ). وtrigger `zz_gl_entry_org_zone_guard_212` على
`gl_entries` يغطي كل كاتب قيود آخر (كل مسارات القيود تمر بـ`rpc_create_journal_entry` أو `wardah_create_posted_voucher_gl`، والإدراج المباشر).

**الاختبار:** لكل من G1 وG2 وG3 وG4 وG5 وG7 والإدراج المباشر، بتاريخ صريح 2026-11-15: رفض `ORG_TIMEZONE_INVALID` لمنطقة غير معروفة وفارغة وPOSIX،
و`ORG_TIMEZONE_CALENDAR_MISMATCH` لتقويم مختلف، وصفر قيود لها؛ وللمنطقة الصالحة (وللاسم نفسه بمسافات) يبقى `entry_date` = 2026-11-15 في كل كاتب، وG7
يتجاوز التاريخ إلى فحص المورد. G6 (إلغاء التسوية) بلا تاريخ صريح.

**أثر تشغيلي:** بعد 212 يُرفض كل قيد جديد، وكل تعديل لتاريخ قيد، لمؤسسة منطقتها غير صالحة، من أي مسار. شرط الجاهزية صفر `ORG_TIMEZONE_INVALID` قائم.

### R2 — معيار واحد لصلاحية المنطقة

**المعيار:** `NULLIF(btrim(timezone), '')` اسم في `pg_catalog.pg_timezone_names` — وهو ما يقوله التصميم §4.1 وما تفعله 204 و206 عند كتابة منطقة.
موضعه الواحد في 212 `wardah_internal.org_timezone_name_212`، ويكرره حرفيًا trigger التجميد (لا يقرأ `wardah_internal` قبل رفض العميل) وتقرير الجاهزية
(يعمل قبل 212).

**الخلل:** المساعد كان يتحقق بالاستعمال (`AT TIME ZONE`)، فيقبل صيغ POSIX (`UTC+3` تعني ثلاث ساعات **غرب** UTC، و`<+03>-3`) وتهجئة أخرى
(`asia/riyadh`)، وهي خارج القائمة المعتمدة؛ وكان التجميد يقارن الاسم دون حذف المسافات فلا يجمّد `' Asia/Riyadh '` الصالحة؛ والجاهزية تعدّها غير صالحة
بينما المساعد يقبلها.

**الاختبار:** على `46be15eb` قبل المساعد والكاتب الصيغ الثلاث، وسُمح بتغيير المنطقة المبطّنة، وأبلغت الجاهزية عن المبطّنة. بعد الإصلاح: رفض
`ORG_TIMEZONE_INVALID` في المساعد وكاتب المخزون، وتجميد المبطّنة، وتقويم 206 يرفض الصيغ نفسها، ومسار الاستثناء من صيغة غير صالحة إلى منطقة معتمدة
قائم؛ والجاهزية تبلغ عن `UTC+3` و`asia/riyadh` ولا تبلغ عن المبطّنة.

**الكلفة:** فحص `pg_timezone_names` يمسح القائمة (487 اسمًا) في كل نداء، نحو 7 ملّي ثانية على PostgreSQL 17. حركة المخزون تستدعي المساعد مرتين (التاريخ
وtrigger الإدراج)، فاختبار التزامن (102 صف) صار نحو 1.9 ثانية بعد 1.0. مقبول لحجم الحركات الحالي؛ إن احتيج تسريع فبقرار منفصل.

### R3 — OPEN-212-3: تراكم فروق التقريب (متابعة مستقلة، لا إصلاح في 212)

`scripts/ci/fresh-db/acceptance_212_rounding_stress.sql` يمرّر حركات عبر الكتّاب الحقيقيين ويقيس، ويفشل إن تجاوز الحد (فرق الصف ≤ 0.0001، والتراكم ≤
0.0001 × عدد الصرف):

| السيناريو | الحركات | صفوف فيها فرق | التراكم: آخر `stock_value` − مجموع الفروق | أول حركة يبلغ فيها 0.005 / 0.01 | مجموع الفروق − مجموعها مقرّبة لخانتين |
|---|---|---|---|---|---|
| A: معدلات بالأسباع وكميات بالأثلاث | 2,001 (1,000 صرف) | 0 | 0.0000 | لا / لا | 0.2150 (أقصى 0.2571؛ يبلغ 0.01 عند الحركة 27) |
| B: معدل ثابت 10.1235 وصرف n + 0.5 (كل صرف نصف وحدة في الخانة الرابعة) | 1,001 (500 صرف) | 250 | 0.0250 | 199 / 399 | −0.5250 (أقصى 0.5267؛ يبلغ 0.01 عند الحركة 17) |

**القراءة:**
1. فرق `stock_value` عن مجموع `stock_value_difference` لا ينشأ إلا حين تقع كلفة الصرف على نصف وحدة تمامًا في الخانة الخامسة (تقريب كل منهما بعيدًا عن
   الصفر في اتجاه مختلف). نادر مع معدلات غير منتهية، ويبلغ 0.0001 لنصف حالات التعادل. في B بلغ نصف هللة بعد 199 حركة، فيظهر في الجاهزية
   `SLE_BIN_VALUE_MISMATCH`، ويختلف الرصيد في تاريخ (مجموع) عن `bins.stock_value` بالمقدار نفسه.
2. الأكبر أثرًا: القيود بخانتين (`gl_entry_lines` بدقة `numeric(18,2)`) والسجل الفرعي بأربع. لو قُيِّدت كل حركة بخانتين لابتعد الأستاذ العام عن مجموع
   القيم المسجلة هللة بعد عشرات الحركات، فتظهر المطابقة `unbalanced` (حدها 0.01) دون خطأ في أي منهما. سابق لـ212 (المطابقة قبلها قرأت آخر
   `stock_value` بأربع خانات أيضًا)، لكن 212 تجعل الرقم مجموعًا فيظهر بوضوح.
3. **القرار المطلوب لاحقًا (OPEN-212-3):** (أ) تقريب الكتّاب: حساب `stock_value` من السابق زائد الفرق المقرّب بدل تقريبهما منفصلين؛ (ب) دقة الأستاذ
   العام مقابل السجل الفرعي: تقريب `stock_value_difference` لخانتين عند الكتابة، أو قيد فرق تقريب دوري، أو حد مطابقة يراعي عدد الحركات. لا شيء منها
   في 212.
4. **ورقة القرار:** [ROUNDING_POLICY_212_3_DECISION_PAPER.md](ROUNDING_POLICY_212_3_DECISION_PAPER.md) (مسودة للمراجعة، 2026-12-05)، وحاسبتها
   `rounding-212-3/reference_212_3.py` تعيد إنتاج هذا الجدول حرفيًا.

---

## 11) المراجعة الرسمية (Codex) على `08f4187d` (2026-12-05)

### C1 — المسارات العامة إلى كتّاب القيود تفترض يوم UTC

**الخلل:** المحوّلان العامّان `rpc_post_manual_event_journal` و`rpc_post_manual_work_center_oh` (178) يعرّفان `p_jv_date DEFAULT CURRENT_DATE`
ويمرّرانه إلى G3/G4، فيصل الكاتب تاريخًا «صريحًا» هو يوم UTC، ويحفظه `org_posting_date_212` كما هو. والفحص نفسه كشف ثالثًا لم تذكره الملاحظة:
`rpc_reverse_manual_journal_entry` يعرّف `p_reversal_date DEFAULT CURRENT_DATE` ويفحص به الفترة ثم يمرّره إلى G1 (التصميم §3.2 وصفه خطأً بأن «تاريخ
العكس إلزامي»). عند 00:15 بتوقيت الرياض يُؤرَّخ القيد في اليوم (والشهر) السابق، وقد يُرفض `PERIOD_CLOSED`. بحثٌ في كل دوال `public` و`wardah_internal` عن
افتراض تاريخ بـ`CURRENT_DATE`/`now()` لم يجد كاتب قيود أو مخزون آخر (الباقي قراءات وتقارير، والدوال التاريخية المسحوبة من العملاء).

**الإصلاح (§4b في الـmigration):** الافتراض في الثلاثة صار `DEFAULT NULL::date` بتعديل نصي لتعريف الدالة نفسه (التوقيع، المالك، المنح، `SECURITY DEFINER`
وsearch_path كما هي؛ بصمات ما قبل 212 مثبتة في الـpreflight)، والعكس يحلّ تاريخه مرة واحدة `p_reversal_date := org_posting_date_212(org, p_reversal_date)`
قبل `assert_period_open`. الـpostflight يرفض أي افتراض `CURRENT_DATE` في الثلاثة.

**الاختبار:** `scripts/ci/fresh-db/acceptance_212_public_date_defaults.sql` بمؤسستين يختلف يومهما المحلي عن يوم UTC في ساعات متكاملة
(`Pacific/Kiritimati` من 10:00 UTC، و`Etc/GMT+12` قبل 12:00 UTC)، فكل تشغيل يمرّ بيوم غير UTC: كل مسار بلا تاريخ يكتب اليوم المحلي، وبتاريخ صريح يحفظه،
ولا توقيع يفترض `CURRENT_DATE`. على `08f4187d` يفشل في ستة فحوص (ثلاثة مسارات بلا تاريخ وثلاثة توقيعات)، وينجح بعد الإصلاح؛ الخطوتان في الـworkflow.

**خارج النطاق (ملاحظة):** القراءات `rpc_subledger_gl_reconciliation` و`rpc_get_trial_balance` ما زال افتراض «حتى تاريخ» فيها يوم UTC؛ لا تكتب شيئًا،
والواجهة ترسل التاريخ، ويُعالج مع مسار الواجهة (OPEN-212-1) إن لزم.

