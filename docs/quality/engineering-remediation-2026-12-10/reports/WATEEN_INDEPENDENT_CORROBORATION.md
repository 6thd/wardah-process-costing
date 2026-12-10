# تقرير تحقق مستقل وداعم لـ PR #360

**المشروع:** `6thd/wardah-process-costing`
**الـSHA المثبت للتحقق:** `9a58439897c29c0818687c77b06131813eda08f7`
**رأس الـPR (فرع الوثائق):** `2618430aded54685ec3e7b1754a632a15913481b`
**الـPR:** https://github.com/6thd/wardah-process-costing/pull/360 (Draft، 7 ملفات، 931 سطراً مضافاً، صفر محذوف، صفر كود)
**تاريخ التحقق:** 10 ديسمبر 2026

**حدود هذا التقرير:** قراءة فقط. لم يُعدَّل أي كود، ولم يُشغَّل أي اختبار أو migration، ولم يُتصل بـProduction أو Staging، ولم يُعدَّل أي من تقارير Muse الأصلية (تبقى سجلاً تاريخياً كما هي). كل حكم هنا مبني على نص المستودع عند الـSHA أعلاه، وعلى واجهة GitHub العامة لحالة القضايا. كل ما لم أستطع إثباته مذكور صراحة في القسم 11 بوصفه **غير متحقق**، ولم أستنتجه.

---

## 0) الخلاصة التنفيذية

1. الـPR وثائقي بحت. لا يمكن أن يكسر شيئاً عند الدمج، والسؤال الذي يجيب عنه هذا التقرير هو: هل ادعاءات مراجعة Muse صحيحة؟
2. **الادعاءات الجوهرية صحيحة. لم أجد ادعاءً كاذباً واحداً** في الملفات السبعة.
3. أعدت حساب الأرقام الأساسية فطلعت مطابقة، وأعدت حساب البصمات الثمانية فطلعت مطابقة بايت ببايت.
4. أرقام Muse صحيحة، ومنها 39 و53 (القسمان 4 و5). ما أضيفه توسيع في الطبيعة والنطاق لا تصحيح رقم: من الـ39 سبعة عشر بوابة لا ترى ترحيلاً ولا baseline، وبوابة 170 من بينها؛ وإصلاح I1 يجب أن يغطي 72 ملفاً لا 53. التصحيح الوحيد الذي يخص Muse فعلاً هو W1: ادعاء fail-open مبالغ فيه.
5. أهم إضافة عملية هنا: الحد الحقيقي للهوية موجود في قاعدة البيانات (`get_current_tenant_id` وسياسات RLS)، وهذا ينقل قراءة I1 و I2 من «خطر أمني بين مؤسسات» إلى «عيب صحة وسلوك» مع بقاء الإصلاح مطلوباً.

| الحكم | العدد |
|---|---|
| يصح كما هو | 22 |
| يصح مع تصحيح في التفاصيل | 9 |
| لا يصح | 0 |
| غير متحقق (يتطلب تشغيلاً أو بيئة) | 6 |

---

## 1) منهجية التحقق

نُفِّذ كل ما يلي على نسخة مستنسخة من المستودع العام، بعد `git checkout` للـSHA المثبت، وبعد التأكد أن `base` الـPR هو نفس الـSHA.

1. **البصمات:** `sha256sum` على الأصول الثمانية التي ذكرها التقرير، ومقارنة الحجم بالبايت وعدد الأسطر.
2. **عدّ الشيفرة:** برنامج Python يمرّ على `src` ويعدّ ملفات الشيفرة (`.ts/.tsx/.js/.jsx`) مع فصل ملفات الاختبار (`__tests__`، `.test.`، `.spec.`)، والكتابات المباشرة بتعبير نمطي يطابق `from(...)` متبوعة بـ`insert/update/delete/upsert` عبر أسطر متعددة، واستدعاءات `.rpc(...)`، و`from().select()`.
3. **تحليل الوصول (Reachability):** بناء رسم استيراد من `src/main.tsx` مع حل alias `@/` والامتدادات و`index.*`، ثم رسم ثانٍ من ملفات الاختبار، لتصنيف الملفات إلى: مشغّل، يصل إليه الاختبار فقط، غير موصول.
4. **تحليل Workflows:** قراءة YAML لكل ملفات `.github/workflows` (لا بحث نصي)، ثم محاكاة مطابقة مسارين افتراضيين: `sql/migrations/999_probe.sql` و`sql/baseline/000_..._20991231_000000.sql` بقواعد glob الخاصة بـGitHub. السؤال: هل يعمل هذا الـworkflow لو تغيّر ترحيل لاحق؟
5. **قراءة SQL:** الـbaseline (`000_schema_baseline_20260905_184634.sql`) وكل migrations من 190 إلى 215، لسياسات RLS ودوال الهوية وبوابات الترحيل، إضافة إلى ترويسات عقود المعاملات في M206–M215.
6. **واجهة GitHub العامة:** حالة القضايا `#171 #354 #357 #358 #222 #230 #260`، وحالة PR `#359` وPR `#353`، وعدد القضايا المفتوحة غير الـPR.

**ما لم يُنفَّذ:** لا تشغيل لقاعدة PostgreSQL، لا acceptance، لا `npm ci`، لا بناء، لا فتح لأي بيئة مستضافة. لذلك كل ما يخص السلوك التشغيلي مصنّف «غير متحقق» في القسم 11.

---

## 2) البصمات المحسوبة فعلياً

| الأصل | SHA-256 المحسوب | ما ذكره التقرير | المطابقة |
|---|---|---|---|
| `sql/baseline/000_schema_baseline_20260905_184634.sql` | `1cc39743fcac56bf3d4d3676dfd064389f9fdad2a3aa468d3f8a9dd12fb5e699` | نفسه | مطابق |
| `sql/baseline/001_system_reference_data_20260905_184634.sql` | `1c9fd1a60d049aff1f1e7ad6549404bd6f4b7ba7fcb12ee7fd89c89533b94bfe` | نفسه | مطابق |
| `scripts/ci/fresh-db/resolve_baseline_pair.sh` | `56cc961af96c88e6bb11ffedfe64852e955d486961394bd801ea2dbe3ef7e742` | نفسه | مطابق |
| `scripts/ci/fresh-db/build_apply_order.py` | `d34b1cb4e743e9e7470c88262e48f93a50120a7436635f42982286097a94b5ff` | نفسه | مطابق |
| `scripts/ci/fresh-db/run_chain.sh` | `0d3f99fc4dc347267f285f6856f6702157f7fcb6917b4cf5ed5dd95ea0df6ada` | نفسه | مطابق |
| `scripts/ci/fresh-db/supabase_shim.sql` | `e156c31588ed736745099587e9e709fc13dba64c1a52f188afbef13589ad1b78` | نفسه | مطابق |
| `.github/workflows/ci-cd.yml` | `304b12a7e4b1ae8081c8dc7231c45ffcaf983f2abbbb2b1cddf9d858cfe586cc` | نفسه | مطابق |
| `.github/workflows/migration-governance.yml` | `18e3adb7e435bb2db9a63a13bb4790699176fc4566529184b7f80b8abce1c1fc` | نفسه | مطابق |

الأحجام أيضاً مطابقة: baseline = 1,307,568 بايت و36,339 سطراً، والمرجعي = 107,246 بايت و315 سطراً. أي أن التقرير لم يقدّم أرقاماً تقديرية أو منقولة عن مصدر آخر.

**أرقام أعدت حسابها وطلعت مطابقة:** 857 ملف كود في `src`؛ 249 كتابة مباشرة موزعة insert 111 وupdate 93 وdelete 27 وupsert 18؛ `GRANT ALL` في baseline 10,264؛ 72 workflow و66 منها على PR؛ 138 من 153 استخدام Action غير مثبت بـSHA؛ 6 حزم فيها install scripts؛ 45 قضية مفتوحة غير PR؛ `js/` في الجذر 11 ملفاً و2,622 سطراً؛ 62 ملفاً في `scripts/.archived-legacy/`؛ 6 ملفات `dist` ملتزمة داخل `src`.

---

## 3) جدول الادعاءات: الحكم والدليل

الرموز: **يص** = يصح كما هو. **يص+** = يصح مع تصحيح في التفاصيل. **لا** = لا يصح. **؟** = غير متحقق.

### 3.1 الهوية والحدود الأمنية

| # | الادعاء | الحكم | الدليل | ملاحظة |
|---|---|---|---|---|
| I1 | مصدرا هوية متنافسان: `AuthContext` مقابل `getTenantId()` | يص+ | `AuthContext.tsx:35-37,88-101,287-298`؛ `lib/supabase.ts:545-566` | الرقم 53 صحيح بمعنى المشغّل، التفصيل في القسم 5 |
| I1 | `.single()` يفشل عند تعدد العضويات فيرجع null | يص | `lib/supabase.ts:552-559` | سلوك PostgREST مع صفوف متعددة |
| I2 | `ORG_ID` ثابت `…0001` مع fallback في كتابات تصنيعية | يص | `public/config.json:6`؛ `supabase-service.ts:803,843,1003,1130,1166` | الـfallback حيّ فعلاً لأن `tenantId` يأتي من `getTenantId()` |
| I2 | تعارض مع توثيق «لا يعود إلى UUID ثابت» | يص | `lib/supabase.ts:588-595` | التعارض بين التوثيق وكود الخدمة |
| I3 | `security.js` يفضّل `user_metadata` و`security.ts` لا يصدّر `getCurrentTenantId` | يص | `core/security.js:26-38`؛ `core/security.ts:1-70`؛ عدّ التصدير في `.ts` = صفر | |
| I3 | Vite يحل `.js` قبل `.ts` بلا `resolve.extensions` | يص | `vite.config.ts:6-11` | المستهلك الوحيد يستورد بلا امتداد مع `@ts-ignore`: `SupabaseInventoryValuationRepository.ts:13` |
| I3 | `events.js` هو المشغّل و`events.ts` للاختبارات | يص | `stage-costing-actions.js:6` ← `stage-costing-panel.tsx:20` | |
| I4 | عميل واحد مشغّل، وعملاء وإعدادات مكررة، وحالتا مصادقة | يص | `lib/supabase.ts:188-203`؛ `core/supabaseClient.js:39`؛ `lib/config.ts:37-49` (يطبع الإعدادات)؛ `store/auth-store.ts:52-82`؛ `header.tsx:22` | |
| I4 | تراجع صامت لاستعلام بلا فلتر مؤسسة في تقارير المبيعات | يص | `sales-reports-service.ts:86-90` | اسم الدالة نفسه: `executeQueryWithTenantFallback` |

### 3.2 حدود الكتابة

| # | الادعاء | الحكم | الدليل | ملاحظة |
|---|---|---|---|---|
| W1 | فاتورة مبيعات: رأس ثم سطور ثم قيد، بلا ذرّية ولا idempotency، وترقيم قابل للتصادم | يص | `enhanced-sales-service.ts:569-671`؛ الترقيم `:211-235`؛ الاستدعاء `SalesInvoiceForm.tsx:204` | |
| W1 | «فحص مخزون/ائتمان fail-open عند الخطأ» | **يص+** | فحص المخزون `:339-360` يرمي الخطأ؛ فحص الائتمان `:275-330` fail-open افتراضي وقابل للضبط | التصحيح في القسم 6 |
| W1 | غياب حسابات GL تخطٍّ صامت | يص | `enhanced-sales-service.ts:697-701` | القيد نفسه يُنشأ عبر RPC سيرفري: `journal-service.ts:143-155` |
| W2 | حفظ المسودة: تحديث بلا شرط حالة أو نسخة، حذف بنود، إعادة إدخال، `ADJ-Date.now` | يص | `stockAdjustmentSave.ts:26-45,47-52,73-90,101-106` | |
| W2 | الإلغاء من الواجهة بتحديث مباشر بفلتر `id` فقط | يص | `inventory/index.tsx:1297-1308` | لا فلتر org ولا حالة |
| W3 | BOM: تحديث رأس بلا حارس حالة ثم حذف وإعادة إدراج سطور | يص | `bomService.ts:253-290,296-313` | |
| W4 | عضويات ودعوات مباشرة من العميل، و`auth.admin` من المتصفح | يص | `org-admin-service.ts:250-262` (RPC) مقابل `:283-295` (تحديث مباشر)؛ `super-admin-service.ts:281-300` | مسار `auth.admin` لا يعمل بمفتاح anon، فالـfallback هو ما يحدث فعلاً |
| W5 | بوابة RBAC: ثلاثة جداول فقط، و`.ts/.tsx` فقط، وتعمل في CI | يص | `check-rbac-direct-writes.mjs:8-9,128-136`؛ `ci-cd.yml:62-63` | فيها self-test داخلي |
| W6 | تكاليف مباشرة بلا ذرّية: إدراج ثم تحديث إجمالي بلا فحص خطأ | يص | `supabase-service.ts:366-402` | |
### 3.3 الدورة التصنيعية والمحاسبية

| # | الادعاء | الحكم | الدليل | ملاحظة |
|---|---|---|---|---|
| C1 | الواجهة تنادي إتماماً أوقفه M214، والبديل بلا مستدعٍ | يص | `updateStatus.ts:56`؛ `214:1156-1164` (`LEGACY_COMPLETION_RETIRED_214`)؛ `215:1428`؛ صفر استدعاء لأي RPC بلاحقة `_206.._215` في `src` خارج `database.generated.ts` | الأثر: زر الإتمام يرجع الخطأ |
| C2 | الترحيل إلى GL محظور بنيوياً و`t10-b` غير موجودة | يص | `214:2553-2592` (`CUTOVER_WRITERS_NOT_CONVERTED` ثم `CUTOVER_EXECUTION_NOT_IN_214`)؛ `215:770-772`؛ آخر migration = 215 من 243 | البوابة نفسها مبنية صح: `FOR SHARE` و`INVENTORY_GL_GATE_NOT_HELD` |
| C3 | حدود المحرك: رفض yield، FIFO غير مدعوم، لا إعادة فتح | يص+ | `206:697-702` (التنفيذ)؛ `209:38-39`؛ `215:23` | إحالة التقرير إلى `206:5-6` هي سطر القرار لا التنفيذ |
| C4 | مسارا backflush، والقديم موصول والـDB متقاعد | يص | `mesService.ts:604-616`؛ `useMES.ts:451`؛ `190:251-285` (`BACKFLUSH_RETIRED_PENDING_CANONICAL_REIMPLEMENTATION`) | الأثر: زر backflush يرجع الخطأ |
| C5 | ازدواج هالك محتمل يمنعه تحذير فقط (D1=2) | يص | `206:678-684`؛ `209:11-12` (`STAGE_COST_LOSS_BOUNDARY_REVIEW`) | |
| C6 | README يدّعي جاهزية تناقض الكود | يص | `README.md:48,174` مقابل C1 وC2 | |

### 3.4 البنية والاعتماديات والاختبار

| # | الادعاء | الحكم | الدليل | ملاحظة |
|---|---|---|---|---|
| A1 | طبقات للاختبارات فقط | يص | تحليلي: `application` صفر مشغّل، `infrastructure` صفر، `domain` استيراد نوعي واحد | |
| A2 | 95 ملفاً ميتاً، منها `InitializeDatabase` و`src/migrations/*` و`dist` ملتزم | يص | عدّي: 95 ملفاً غير موصول؛ `initializationSteps.ts:10,18,60,77`؛ 6 ملفات في `proxy-service/dist` | 11,030 سطراً عندي مقابل 11,553 (طريقة عد مختلفة) |
| D1 | اعتماديات غير مستخدمة | يص | صفر استيراد لـ`@supabase/auth-helpers-react` و`@radix-ui/react-icons` و`particles.js` و`i18next-browser-languagedetector` و`jscpd` و`@types/jest` | |
| D2 | شبحية ومواضع خاطئة وازدواج وظيفي | يص | `zod` في `scripts/env/validate-env.ts:8` وغير معلن؛ `tsx/ts-node` في `package.json:13,20-21` وغير معلنين؛ eslint `^8.57.1` مع flat config؛ Node 24 في CI بلا `engines` | |
| D3 | xlsx: مخاطرة مقبولة ومراجعة متأخرة | يص | `package.json:72`؛ `SECURITY.md:19-47,69-70` | آخر مراجعة 2025-01-16، التالية 2025-04-16 |
| T1 | بوابات قبول بمسارات ضيقة فلا تعمل عند ترحيل لاحق | يص | 39 من 66 لا تعمل عند ترحيل جديد، و17 لا تعمل عند ترحيل ولا baseline | المنهجية في القسم 4 |
| T2 | E2E ليلي بلا بوابة PR، وتخطٍّ ذاتي، وتغطية غير مفروضة | يص | `e2e-nightly.yml:3-11`؛ `process-costing.spec.ts:48,135`؛ `org-isolation.spec.ts:141,173`؛ `vitest.config.ts:11,30-36`؛ `ci-cd.yml:92` | |
| FRESH-01 | M206–M215 تُطبَّق في السلسلة العامة بلا معاملة، والسلسلة تكمل بعد الفشل | يص | `run_chain.sh:38` و`:28-53`؛ ترويسات runner-owned في 206:38، 207:27، 208:39، 209:43، 210:48، 211:48، 212:69، 213:50، 214:55، 215:45 | أقوى ملاحظة، وأرخص تجربة لإثباتها |
| REG-215-01 | `p2_patch` وتعطيل ثلاثة triggers في بعض مسارات الانحدار | يص | `acceptance_215_regression_exceptions.sh:30-46,47-65,73-92`؛ `manufacturing-completion-215-acceptance.yml:251-293` | |
| AUD-171-01 | إدراج `audit_logs` من العميل ممكن، والمسار المباشر كامن | يص+ | `baseline:29326`؛ `AuditLogger.ts:158-161`؛ القضية #171 مفتوحة | التقرير ترك السياسة محجوبة، وأنا أثبتها، القسم 9 |
| HANDOFF-ENV-01 | `PGHOST=localhost` وحده ليس عزلاً | يص | `run_chain.sh:40` يستدعي `psql` بلا `-h` فيرث البيئة | |
| بند 1.4 | خريطة كتّاب T10-b: خمسة غير محوّلين وخطوطهم | يص | `191:1207,1398,1478,1898,2070`؛ عدّ `inventory_gl_gate` و`gl_amount` في M191 = صفر | |
| بند 5.1 | الزوج المعتمد والبصمات وcutoff 189 | يص | البصمات في القسم 2؛ `sql/baseline/README.md` يسمّي الزوج | |
| بند 5.2 | 26 ملفاً بلا فجوة من 190 إلى 215 | يص | 243 migration إجمالاً، والحد الأقصى 215 | |
| بند 1.1 | لا lifecycle scripts ولا `pull_request_target` | يص | `package.json` بلا preinstall/postinstall/prepare؛ صفر `pull_request_target` في 72 workflow | |

---

## 4) تصحيح T1: منهجية العد

التقرير قال: «66 من 72 workflow على PR لكن 39 مقيدة بـpaths ضيقة». الرقم 39 صحيح، لكن التعليل يحتاج تفصيلاً، لأن «مقيدة بمسارات» ليست المشكلة، المشكلة هي **هل تشمل التغييرات اللاحقة**.

**الطريقة:** لكل workflow يملك `pull_request`، قرأت قائمة `paths` من YAML، وحوّلت كل نمط إلى تعبير مطابقة، ثم اختبرت نمطين افتراضيين: `sql/migrations/999_probe.sql` و`sql/baseline/000_..._20991231_000000.sql`. السؤال: لو أضفت ترحيلاً جديداً اليوم، هل يعمل هذا الـworkflow؟

**النتيجة:**

| التصنيف | العدد |
|---|---|
| workflows تعمل على PR | 66 |
| بلا فلتر مسارات (تعمل دائماً): `ci-cd.yml` و`sonarqube.yml` | 2 |
| مقيدة بمسارات | 64 |
| تعمل فعلاً عند ترحيل جديد | 27 |
| **لا تعمل عند ترحيل جديد** | **39** |
| لا تعمل عند ترحيل ولا عند baseline | 17 |

الـ17 التي لا ترى الترحيلات ولا الـbaseline: `tenant-isolation-170`، `gl-posting-integrity-184`، `voucher-write-closure-169-red-proof`، `ai-usage-daily-171`، `has-permission-172`، `has-permission-173`، `sensitive-permission-174`، `rbac-consumer-175`، `rbac-direct-write-176`، `journal-rbac-178`، `gl-idempotency-179`، `legacy-journal-approval-180`، `m191-performance-characterization`، `rbac-mutation-inventory`، `reports-insights-edge-function`، `reports-insights-isolation-e2e`، `scanner-v2-contract-proof`، `scanner-v2-runtime-proof`.

**ثلاث نتائج يجب أن تُسجَّل معاً:**

1. **بوابة 170 لا تعمل عند أي ترحيل لاحق.** مساراتها: ملف القبول الخاص بها، و`sql/migrations/170_....sql` نفسه، وملف الـworkflow. أي ترحيل 191 أو 215 يكسر عزلها لن يشغّلها. هذا أخطر من الرقم المجمل.
2. **بوابة 184 تعمل على baseline فقط، لا على migrations.** مساراتها تضم `sql/baseline/**` ولا تضم `sql/migrations/**`.
3. بوابتا 209 و215 تعملان عند أي ترحيل جديد، وهذا يفسر لماذا الأخيرة هي التي انتبهت لتغييرات M206–M215.

**تصحيح ذاتي:** في تقريري الأول قلت إن «39» تحت التقدير لأن 64 من 66 مقيدة بمسارات. كان ذلك خلطاً بين «مقيدة بمسار» و«لا تشمل الترحيلات اللاحقة». التقرير الأصلي دقيق، والرقم 39 هو التعبير الصحيح عن الفجوة التشغيلية.

---

## 5) تصحيح I1: منهجية عد مستهلكي الهوية

**الطريقة:** بحث نصي في `src` عن أي ذكر لعائلة الهوية (`getTenantId`, `getEffectiveTenantId`, `resolveOrgId`, `resolveOrgIdWithFallback`, `getCurrentTenantId`) مع استثناء ملفات الاختبار، ثم تصنيف كل ملف بتحليل الوصول من `src/main.tsx`.

**النتيجة:**

| التصنيف | العدد |
|---|---|
| ملفات غير اختبارية تذكر عائلة الهوية | 72 |
| **يصلها Runtime فعلاً من `main.tsx`** | **53** |
| يصلها الاختبار فقط | 13 |
| غير موصولة أصلاً (ميتة) | 6 |
| مواقع استدعاء الدوال الأربع في `src` بلا اختبارات | 184 |

الـ13 للاختبار فقط: `core/supabase.ts`، `core/supabaseClient.js`، `lib/tenant-client.ts`، `lib/tenant-validator.ts`، `test/setup.ts`، `SupabaseInventoryValuationRepository.ts`، `SupabaseAccountingRepository.ts`، `proxy-service/routes/gemini-proxy.routes.ts`، و`bomAlternativeService` و`bomRoutingService` و`bomTreeService` و`bomCostingService`، و`hr/alert-service.ts`.

الـ6 غير الموصولة: `core/security.js`، `migrations/data-migration-runner.ts`، `migrations/validators/tenant-data-validator.ts`، `migrations/validators/inventory-validator.ts`، `lib/audit/AuditLogger.ts`، `hooks/useSmartRealtime.ts`.

**ماذا يعني ذلك:** رقم 53 في التقرير صحيح إذا كان المقصود «مستهلكو Runtime». وهو تعريفه الأصح، لأن الملفات الثلاثة عشر الباقية لا تُنفَّذ في التطبيق المنشور، والستة الميتة لا تُنفَّذ إطلاقاً. لكن أي إصلاح لـI1 يجب أن يشمل الـ72 وليس الـ53 فقط، لأن أي ملف من الثلاثة عشر أو الستة قد يُوصَل لاحقاً ويحمل نفس العيب. وهنا تكمن خطورة `core/security.js`: هو من الستة الميتة اليوم، لكنه هو من سيفوز على `security.ts` لحظة أي استيراد مستقبلي.

---

## 6) تصحيح W1: المخزون fail-closed والائتمان fail-open قابل للضبط

التقرير قال: «فحص مخزون/ائتمان قراءةً (fail-open عند الخطأ)». هذا لا يصح كما هو، والتصحيح يغيّر درجة الخطورة:

**فحص المخزون، `enhanced-sales-service.ts:339-360`:** يقرأ `products.stock_quantity`، وإذا فشل الاستعلام **يرمي الخطأ** (`throw error` في `:359`)، فيسقط إنشاء الفاتورة بالكامل. أي أنه **fail-closed**، لا fail-open.

**فحص الائتمان، `:275-330`:** عند فشل الاستعلام يعود افتراضياً بـ`allowed` صحيحاً، أي **fail-open**. لكنه قابل للضبط: تعليق P4-B4 في `:311-325` يقرأ `FEATURES.credit_check_fail_closed` من `/config.json`، وإذا كان `true` يرمي خطأً ويوقف العملية.

**ما يبقى صحيحاً في W1 بعد التصحيح، وهو الجوهر:**

1. الفحصان قراءةً لا حجزاً، فلا قفل ولا ضمان بين الفحص والكتابة. تزامن فاتورتين على آخر كمية يمرّ بكلتيهما.
2. رأس الفاتورة يُدرَج ثم السطور تُدرَج في نداء ثانٍ، بلا معاملة. فشل السطور يترك رأساً بلا سطور.
3. لا idempotency: إعادة الإرسال تُنشئ فاتورة ثانية.
4. الترقيم يُقرأ من آخر فاتورة ثم يُزاد، وعند أي خطأ يسقط إلى `SI-${Date.now()}`، والتصادم ممكن.
5. الإجماليات تأتي من النموذج، لا من حساب خادمي.
6. غياب حسابات GL (`:697-701`) يعني فاتورة بلا قيد وبلا تحذير للمستخدم.

**التوصية للسجل:** يُسجَّل W1 بصيغته المصححة: «الائتمان fail-open افتراضياً وقابل للضبط، والمخزون fail-closed، والذرّية وidempotency والترقيم والإجماليات هي الفجوة الحقيقية». هكذا لا يستطيع أحد دحض W1 بحجة أن فحص المخزون ليس fail-open.

---

## 7) مصفوفة مصادر هوية المؤسسة

أربعة مصادر تتنافس اليوم، ولا واحد منها يعرف عن الآخر:

| المصدر | الملف والسطر | من أين يقرأ | من يستخدمه | سلوكه عند الفشل | الأثر |
|---|---|---|---|---|---|
| `AuthContext.currentOrgId` | `contexts/AuthContext.tsx:35-37,88-101` | `localStorage['current_org_id']`، وإلا أول عضوية نشطة | الواجهة والصلاحيات: 20 ملفاً و152 ذكراً، منها `usePermissions.ts:108,170,201` | null بلا fallback | اختيار المستخدم يعيش في المتصفح فقط |
| `setCurrentOrgId` | `AuthContext.tsx:287-298` | يتحقق من العضوية المحمّلة قبل القبول | منتقي المؤسسة `organization-selector.tsx:144-146` | يرفض ويطبع خطأً | ثم `window.location.reload()` |
| `getTenantId()` | `lib/supabase.ts:545-566` | `user_organizations` حيث `is_active` بـ`.single()` | 53 ملفاً مشغّلاً مالياً وتصنيعياً وHR | null عند تعدد العضويات أو أي خطأ | لا يعرف الاختيار، ولا يستطيع الاختيار |
| `getEffectiveTenantId` / `resolveOrgId` / `resolveOrgIdWithFallback` | `lib/supabase.ts:570-598` | تمرير إلى `getTenantId()`؛ الأخيرة ترمي بدل إرجاع null | خدمات المحاسبة والمبيعات | `resolveOrgIdWithFallback` تفشل مغلقة | لا تعود إلى UUID ثابت فعلاً |
| `get_current_tenant_id()` | baseline:3055، وأُعيد تعريفه في `121:124-152` | أولاً JWT claim (`tenant_id` أو `org_id` أو `app_metadata.org_id`) إن كان المستخدم عضواً، وإلا **أقدم عضوية نشطة** | كل سياسات RLS عبر `wardah_org_id()` | NULL عند تعذّر كل شيء | لا يعرف اختيار الواجهة إطلاقاً |
| `config.ORG_ID` الثابت | `public/config.json:6` | ملف ثابت `…0001` | `supabase-service.ts:803,843,1003,1130,1166` و`useWorkCenters.ts:19` و`infrastructure/di/container.ts:127` | يكتب ويقرأ على `…0001` بصمت | fallback عند فشل `getTenantId()` |

**كيف تتركّب هذه الطبقات عملياً:**

1. المستخدم يختار مؤسسة B في الواجهة، فيُحفظ الاختيار في المتصفح ويُعاد تحميل الصفحة.
2. الخدمات تنادي `getTenantId()`. لمستخدم بعضويتين نشطتين، `.single()` يفشل، فترجع null.
3. الخدمة تسقط إلى `config.ORG_ID` = `…0001`، فتقرأ أو تكتب على `…0001`.
4. قاعدة البيانات لا تعرف شيئاً عن الخطوات السابقة. `wardah_org_id()` ترجع مؤسسة الجلسة أو أقدم عضوية، وسياسة RLS على `stage_wip_log` و`standard_costs` هي `WITH CHECK (org_id = wardah_org_id())` (baseline:31933 و31946).
5. النتيجة: كتابة على `…0001` تُقبل فقط إذا كانت `…0001` هي مؤسسة المستخدم في القاعدة. غير ذلك تُرفض. فإن كانت `…0001` هي مؤسسته الفعلية، والواجهة تعرض مؤسسة أخرى، فالكتابة تقع في المؤسسة الخطأ لكنها مصرّحة له. وإن لم تكن، فالكتابة تُرفض ويظهر خطأ غير مفهوم.

**الخلاصة التي يجب أن تُسجَّل:** I1 و I2 عيب صحة وسلوك بالأساس، وليسا ثغرة عبور مؤسسات مفتوحة، لأن الحد الحقيقي في قاعدة البيانات لا يثق باختيار العميل. ويبقى الإصلاح مطلوباً لسببين: أن المستخدم متعدد المؤسسات يحصل على بيانات مؤسسة غير التي اختارها أو على رفض، وأن الكتابة بالـ`ORG_ID` الثابت تصبح كتابة في المؤسسة الخطأ لحظة أن تكون `…0001` ضمن عضوياته.

---

## 8) مفاتيح React Query المرتبطة بالمؤسسة

**المسح:** 176 مفتاح `queryKey` في `src/hooks` و`src/features/manufacturing` و`src/features/inventory` (بلا اختبارات). منها 30 فقط يضم متغير مؤسسة، و146 لا يضمه. الرقم لا يعني 146 عيباً، لأن أغلبها مفاتيح لا علاقة لها بالمؤسسة (معرّف أمر، معرّف منتج)، لكنه يعني أن العزل بالمفتاح ليس قاعدة مطبقة، بل حالة فردية.

**الحالة التي طلبتها، `useWorkCenters`:** ثلاثة عيوب متراكبة.

1. **المفتاح ثابت:** `queryKey: ['work-centers']` في `hooks/useWorkCenters.ts:13`، بلا `org_id`. الاستعلام نفسه يفلتر بـ`config.ORG_ID` الثابت (`:19`)، فالنتيجة لا تتغير أبداً مع تغيير المؤسسة.
2. **مفتاح واحد لموكّلين مختلفين:** يوجد Hookان بنفس الاسم وبنفس المفتاح:
   - `hooks/useWorkCenters.ts:11`، يستعلم `work_centers` بفلتر `config.ORG_ID` الثابت.
   - `hooks/manufacturing/useMES.ts:573`، يستدعي `mesService.getWorkCenters()`، وهو يفلتر بـ`getEffectiveTenantId()` (مؤسسة الجلسة) في `mesService.ts:894-902`.
   أي أن الشاشتين قد تتقاسمان نفس مدخل الكاش مع بيانات مختلفة: أول من يُركَّب يحدد نتيجة الآخر. وهذا خلل حقيقي، لا مجرد مفتاح ناقص.
3. **أين يُستخدم كل منهما:** الثابت في `stage-costing-panel.tsx:753` و`features/manufacturing/index.tsx:677`، والثاني في `efficiency/EfficiencyDashboard.tsx:186`. فشاشتان تصنيعيتان أساسيتان تقرآن مراكز عمل مؤسسة `…0001` حرفياً.

**ما يخفف الأثر جزئياً:** تبديل المؤسسة يمرّ عبر `setCurrentOrgId` ثم `window.location.reload()` (`organization-selector.tsx:144-146`)، فالكاش يُسقط بالكامل عند التبديل. أي أن مشكلة «بيانات مؤسسة سابقة تبقى في الشاشة» غير قائمة عند التبديل الفعلي. المشكلة الباقية هي أن الفلتر الثابت يعطي قائمة فارغة أو خاطئة بعد التحميل.

**أمثلة على النمط الصحيح في نفس المستودع:** `useBOM.ts:15` يستخدم `['boms', orgId]`، و`useRouting.ts:30` يستخدم `routingKeys.list(orgId)`، و`use-product-uoms.ts:15` و`use-uom-engine-enabled.ts:21` و`costPolicy205QueryKey(org)` كلها تضم المؤسسة. فالإصلاح ليس ابتكاراً، بل تعميم لنمط موجود.

**التوصية للسجل:** بند مستقل بجانب I1: «توحيد Hook واحد لمراكز العمل، مفتاح يضم المؤسسة، وحذف فلتر `config.ORG_ID` من مسار القراءة». ويفضَّل أن يكون قبل أي عمل على ربط المراحل بمراكز العمل، لأن ربط المرحلة بمركز عمل غير موجود في القائمة سيفشل.

---

## 9) القضية #171: فصل ثلاث طبقات

طلبك الفصل بين ثلاثة أشياء، وهذا الفصل بالأدلة:

**الطبقة الأولى: ضعف سياسة الـbaseline، وهو مثبت نصياً.**
في `sql/baseline/000_schema_baseline_20260905_184634.sql:29326`:

`CREATE POLICY audit_logs_ins_m ON public.audit_logs FOR INSERT TO authenticated WITH CHECK (((user_id = auth.uid()) OR ((org_id = public.auth_org_id()) OR public.is_super_admin()) OR public.is_super_admin()));`

معنى ذلك أن أي مستخدم مسجّل يستطيع إدراج صف تدقيق في مؤسسته، وليس فقط صفاً باسمه. لا يوجد قيد على الحقول الأخرى، ولا شيء يثبت أن الصف نتج عن حدث سيرفري.

**الطبقة الثانية: تاريخ السياسة بعد M215، وفيه مفاجأة.**
- اسم السياسة `audit_logs_ins_m` **لا يظهر في أي ملف migration** (صفر نتيجة في `sql/migrations/*.sql`)، فهو موجود في الـbaseline فقط. أي أن أحداً أنشأه أو أعاد تسميته خارج سلسلة الترحيلات (لوحة Supabase مثلاً)، فالتاريخ المرقّم لا يفسّره.
- محاولة تضييقه موجودة في `104_p1_anon_grants_token_hash.sql:25-28`: `DROP POLICY audit_insert` ثم `CREATE POLICY audit_insert ... WITH CHECK (user_id = auth.uid())`، وهي أضيق من سياسة الـbaseline. لكن هذه السياسة **غير موجودة في الـbaseline** (صفر نتيجة لـ`audit_insert`)، ومعها ضاعت سياسة `41_multi_tenant_rls_policies.sql:284-285`. أي أن التضييق الذي أُدخل في 104 لم يبق في اللقطة اللاحقة (cutoff 189). النتيجة العملية: البيئة المبنية من الـbaseline تحصل على السياسة الواسعة.
- منح الجدول: `GRANT ALL ON TABLE public.audit_logs TO anon` (baseline:34947)، ولا يوجد `REVOKE` له في أي migration. RLS بلا سياسة لـanon يمنع فعلياً، لكن المنح نفسه قائم.
- كتابات M214 وM215 في `audit_logs` كلها من دوال `SECURITY DEFINER` سيرفرية (214:1638,1691,1995 و215:1296,1633,1944,2086,2286,2341)، وهي السلوك الصحيح المطلوب. لا علاقة لها بالفجوة.

**الطبقة الثالثة: الحالة الفعلية للبيئات المنشورة، وهي غير متحققة.**
لم أتصل بـProduction ولا Staging. لا أعرف هل سياسة `audit_logs_ins_m` مطبقة هناك، ولا هل أُضيفت سياسة أضيق بعد cutoff 189 خارج الترحيلات. ما أعرفه أن أي بيئة تُبنى من المستودع كما هو تحصل على السياسة الواسعة.

**الخلاصة للسجل:** AUD-171-01 يصح، لكن صياغته الأدق: «سياسة الإدراج الواسعة موجودة في اللقطة المرجعية وفي أي بناء من المستودع، وتضييق 104 غير حاضر فيها، والمسار المباشر في `AuditLogger.ts:158-161` كامن غير موصول. حالة البيئات المنشورة غير متحققة». وبهذا لا يستطيع أحد دحضه بحجة أن المسار كامن، ولا يستطيع أحد تأكيد أنه مغلق في الإنتاج.

---

## 10) C1 و C4 و FRESH-01 و T10-b: الأدلة، وحدود ما تثبته

القاعدة الحاكمة لهذا القسم: **سلامة التصميم النظري ليست إثباتاً تشغيلياً.** كل ما يلي يثبت أن الكود يقول كذا، ولا يثبت أن أي شيء نُفِّذ أو نجح على قاعدة.

### 10.1 C1: مسار الإتمام في الواجهة ميت

- `src/services/manufacturing/updateStatus.ts:56` ينادي `supabase.rpc('rpc_complete_manufacturing_order', { p_payload: payload })`.
- `sql/migrations/214_material_issue_gl_posting.sql:1156-1164` يستبدل جسم الدالة بجسم يرفع `LEGACY_COMPLETION_RETIRED_214` برمز `0A000`.
- البديل `rpc_complete_manufacturing_order_215` مُعرَّف في `215:1428`، وبفحص كل `src` (بلا `database.generated.ts`) لا يوجد له ولا لأي RPC بلاحقة `_206 _207 _209 _211 _213 _214 _215` أي مستدعٍ: النتيجة صفر.
- `src/services/process-costing-service.ts:65-83` يرمي `StageCostingUnavailableError` في `applyLaborTime` و`applyOverhead` و`upsertStageCost`.
- المسار موصول من `supabase-service.ts:348` إلى `updateManufacturingOrderStatus` المصدر من `services/manufacturing/index.ts:7`.

**ما يثبته:** زر الإتمام في الواجهة لا يمكن أن ينجح، وسيرجع رسالة `LEGACY_COMPLETION_RETIRED_214`. هذه نتيجة قابلة للاختبار اليدوي في دقيقة.
**ما لا يثبته:** لا يثبت أن أحداً جرّبه فعلاً، ولا أن نسخة الواجهة المنشورة مطابقة لهذا الـSHA.

### 10.2 C4: مسارا backflush، والقديم موصول

- `src/services/manufacturing/mesService.ts:604-616` ينادي `.rpc('backflush_materials', ...)`.
- `src/hooks/manufacturing/useMES.ts:451` يوصّل `mesService.backflushMaterials` في mutation.
- `sql/migrations/190_material_consumption_authorization_boundary.sql:251-285` يستبدل جسم `backflush_materials` بجسم يتحقق من العضوية والصلاحية ثم يرفع `BACKFLUSH_RETIRED_PENDING_CANONICAL_REIMPLEMENTATION` ويشير إلى #234.
- المسار الجديد (M207) يعمل داخل معاملة اعتماد الإنتاج ويُدار في 214 ككاتب محوَّل (`214` يعدّل `wardah_internal.mfg_backflush_on_approve_207`).

**ما يثبته:** الواجهة تنادي دالة متقاعدة عمداً، فالمسار القديم لا يكتب شيئاً اليوم، لكنه موجود ومخاطره لو أُعيد إحياؤه معروفة.
**ما لا يثبته:** لا يثبت أن لا يوجد مسار ثالث يستهلك المواد، ولا سلوك RLS في بيئة حقيقية.

### 10.3 FRESH-01: أقوى ملاحظة في التقرير

- `scripts/ci/fresh-db/run_chain.sh:36-38`: `TXN=(--single-transaction)` فقط للنمط `19[5-9]_*.sql|20[0-5]_*.sql`.
- السلسلة `:28-53` تسجّل FAIL وتكمل إلى الملف التالي؛ والملف الغائب يسجّل FAIL ويكمل (`:29-34`).
- تقرير السلسلة يبدأ كل الملفات `NOT_RUN` (`:23`) ثم تُستبدل بالنتيجة، وكود الخروج سليم (`:66`) ويفحصه CI.
- كل M206–M215 تعلن عقد معاملة بيد الـrunner: `206:38-39`، `207:27`، `208:39`، `209:43`، `210:48`، `211:48`، `212:69`، `213:50`، `214:55`، `215:45`. وكلها تبدأ بـ`SET LOCAL lock_timeout`، وهو لا يعمل خارج معاملة.
- M191 وM192 وM193 وM194 تبدأ بـ`BEGIN/COMMIT` داخلياً، فهي لا تتأثر.
- تعليق `211:82-85` يوثّق المفارقة بنفسه: جدول مؤقت غير `ON COMMIT DROP` لأن السلسلة تطبق الملف عبارةً عبارة.

**ما يثبته:** السلسلة العامة تطبق 206–215 في autocommit خلافاً لعقودها، وفشل منتصف أي ملف يترك آثاراً جزئية ملتزمة، ثم تكمل السلسلة على مخطط مكسور وقد تُنتج PASS مضللة.
**ما لا يثبته:** لا يثبت أن فشلاً وقع فعلاً، ولا أن CI فشل يوماً. هي فجوة ضمانة، لا حادثة.
**أرخص إثبات تجريبي:** على قاعدة فاضية، انسخ M209 وأدخل فيه عبارة تفشل في منتصفه، ثم شغّل السلسلة. المتوقع بعد الإصلاح: لا كائنات جزئية، والملفات التالية `NOT_RUN`. والمتوقع اليوم: كائنات جزئية والملفات التالية تعمل.

### 10.4 T10-b: ما هو ناقص بالضبط

**البنية الموجودة والمتحققة نصياً:**
- بوابة لكل مؤسسة تُؤخذ `FOR SHARE` كأول قفل، والـcutover يأخذها `FOR UPDATE` (`214:16-27` و`:452-475` و`:564-580`).
- بعد الـcutover، أي كاتب SLE بلا بوابة في نفس المعاملة يُرفض بـ`INVENTORY_GL_GATE_NOT_HELD`.
- trigger على SLE في وضع `p2` يمنع الكتابة بلا بوابة ويحسب `gl_amount = round(after,2) - round(before,2)`.
- جسم الـcutover نفسه غير موجود: `rpc_execute_inventory_gl_cutover_214` يرفع `CUTOVER_WRITERS_NOT_CONVERTED` ثم `CUTOVER_EXECUTION_NOT_IN_214` (`214:2553-2592`)، و`215:770-772` يرفض `MFG_POSTING_REQUIRES_INVENTORY_CUTOVER`. آخر migration في المستودع هو 215.

**الكتّاب الخمسة غير المحوّلين (M191، بلا بوابة ولا `gl_amount`، وعدد إشارات البوابة في الملف كله = صفر):**

| الكاتب | السطر | موصول في الواجهة | الملاحظة |
|---|---|---|---|
| `rpc_manual_stock_movement_v2` | `191:1398` | كامن عبر v1/hook | `gen_random_uuid` لكل استدعاء، و`CURRENT_DATE`، بلا قيد |
| `rpc_cancel_stock_adjustment` | `191:1207` | نعم، لكن الواجهة تلغي مباشرة متجاوزةً إياه | عكس قانوني قائم |
| `rpc_post_goods_receipt` | `191:1478` | نعم، `purchasing-service.ts:288` | قيد `GR_RECEIPT`، خطر ازدواج |
| `rpc_post_delivery_note` | `191:1898` | نعم، `enhanced-sales-service.ts:924` | قيد `COGS_DELIVERY`، COGS تراكمي |
| `rpc_submit_stock_adjustment` | `191:2070` | نعم، `stockAdjustmentSubmit.ts:77` | قيد قانوني قائم، خطر ازدواج |

**ما يثبته:** لا يمكن تفعيل الترحيل إلى GL قبل تحويل هؤلاء الخمسة وكتابة جسم الـcutover. هذه ليست ملاحظة رأي، بل شرط مكتوب في الدالة نفسها.
**ما لا يثبته:** لا يثبت أن ترتيب التحويل المقترح صحيح عملياً، ولا أن الأقفال لا تتعارض، ولا أن المطابقات تُنتج صفراً. كلها تحتاج تشغيلاً في بيئة معزولة.

---

## 11) ما لم أتحقق منه (مصنّف غير متحقق)

| البند | السبب | ما يلزم لإغلاقه |
|---|---|---|
| حالة Production وStaging: سجل الترحيلات المطبقة، المنح، السياسات، الـcutover، نسخة الواجهة المنشورة | لم أتصل بأي بيئة، بقرار النطاق | قراءة مصرّح بها من مالك البيئة |
| نتائج قبول M206–M215 وM170 وM184، وparity 209/215، ومطابقة WIP الفرعي/الرقابي | لم يُشغَّل أي شيء | تشغيل في بيئة معزولة بحسب حزمة التسليم في القسم 5 من تقرير Muse |
| سلوك RLS الفعلي عند تعارض I1 وI2 | قرأت السياسات نصاً، لا سلوكها | سيناريوهات مؤسستين A/B ببيانات اصطناعية |
| Required Checks وBranch Protection | إعدادات المستودع غير قابلة للقراءة بالصلاحيات الحالية، ولا CODEOWNERS في المستودع | فحص إعدادات المستودع |
| هل مؤسسة الإنتاج هي فعلاً `00000000-0000-0000-0000-000000000001` | يحتاج استعلاماً على قاعدة | `select id, name from organizations;` |
| سجلات تشغيل CI التاريخية (نجاح/فشل فعلي) | لم أُنزّل أي سجل | قراءة سجل التشغيلات في GitHub Actions |
| بيئة Muse نفسها وسبب حالة BLOCKED | خارج ما أستطيع فحصه | بيان من مالك العملية |

**فروق عدّ لا أعتبرها تصحيحاً ولا خطأً:** 325 اختباراً مقابل 326، و`.select` 480 مقابل 481، و`SECURITY DEFINER` 534 مقابل 536، و`console.*` 768 مقابل 827، و215 ملف `vi.mock` مقابل 210، و926 مدخل lockfile مقابل 925، و11,030 سطراً ميتاً مقابل 11,553. كلها ناتجة عن اختلاف تعريف العد (ملفات مقابل أسطر، تضمين الاختبارات أو استثناؤها، احتساب التعليقات)، ولا تغيّر أي حكم في هذا التقرير.

---

## 12) ملحق: أوامر التحقق القابلة لإعادة التنفيذ

كل ما يلي نُفِّذ فعلاً في هذا التحقق، ويمكن إعادته حرفياً.

**أ. تثبيت الـSHA والتحقق من البصمات**

```bash
git clone https://github.com/6thd/wardah-process-costing && cd wardah-process-costing
git checkout 9a58439897c29c0818687c77b06131813eda08f7
sha256sum sql/baseline/000_schema_baseline_20260905_184634.sql \
          sql/baseline/001_system_reference_data_20260905_184634.sql \
          scripts/ci/fresh-db/resolve_baseline_pair.sh \
          scripts/ci/fresh-db/build_apply_order.py \
          scripts/ci/fresh-db/run_chain.sh \
          scripts/ci/fresh-db/supabase_shim.sql \
          .github/workflows/ci-cd.yml \
          .github/workflows/migration-governance.yml
```

**ب. عدّ الكتابات المباشرة (يعطي 249 = 111/93/27/18)**

```bash
python3 - <<'PY'
import os,re
wr=re.compile(r"\.from\(\s*[^)]*\)\s*\.\s*(insert|update|delete|upsert)\s*\(",re.S)
c={};t=0
for dp,_,fn in os.walk('src'):
    for f in fn:
        if not f.endswith(('.ts','.tsx','.js','.jsx')): continue
        p=os.path.join(dp,f)
        if '__tests__' in p or '.test.' in p or '.spec.' in p: continue
        for m in wr.finditer(open(p,encoding='utf-8',errors='ignore').read()):
            c[m.group(1)]=c.get(m.group(1),0)+1; t+=1
print(t,c)
PY
```

**ج. سؤال الـworkflows: هل تعمل عند ترحيل جديد؟**

```bash
python3 - <<'PY'
import yaml,glob,re
def to_re(p):
    out='';i=0
    while i<len(p):
        if p[i:i+2]=='**': out+='.*';i+=2;continue
        if p[i]=='*': out+='[^/]*';i+=1;continue
        out+=re.escape(p[i]);i+=1
    return '^'+out+'$'
probe='sql/migrations/999_probe.sql'; base='sql/baseline/000_schema_baseline_20991231_000000.sql'
for f in sorted(glob.glob('.github/workflows/*.yml')):
    d=yaml.safe_load(open(f,encoding='utf-8')); on=d.get(True) or d.get('on')
    if not isinstance(on,dict) or on.get('pull_request') is None: continue
    pr=on['pull_request']; paths=pr.get('paths') if isinstance(pr,dict) else None
    if not paths: print('UNFILTERED',f); continue
    rs=[re.compile(to_re(x)) for x in paths]
    if not any(r.match(probe) for r in rs):
        print('NO-NEW-MIGRATION', f.split('/')[-1], 'baseline:', any(r.match(base) for r in rs))
PY
```

**د. عقد المعاملة في M206–M215**

```bash
for f in 206 207 208 209 210 211 212 213 214 215; do
  grep -n -m2 "runner-owned" sql/migrations/${f}_*.sql
done
sed -n '28,53p' scripts/ci/fresh-db/run_chain.sh
```

**هـ. خمسة فحوص سريعة بيدك**

1. اضغط «إتمام أمر تصنيع» في الواجهة: المتوقع `LEGACY_COMPLETION_RETIRED_214`.
2. اضغط backflush من شاشة MES: المتوقع `BACKFLUSH_RETIRED_PENDING_CANONICAL_REIMPLEMENTATION`.
3. شغّل `node scripts/ci/check-rbac-direct-writes.mjs` (يمر)، ثم أضف في أي ملف `.ts`: `const T='roles'; await supabase.from(T).insert({})`. المتوقع ألا يمسكها الماسح.
4. ابحث في `src` عن `config.ORG_ID`: خمسة مواضع كتابة/قراءة تصنيعية، وأحدها فلتر مراكز العمل.
5. في قاعدة الاختبار: `select id, name from organizations;`، وتأكد هل `…0001` هي مؤسسة الإنتاج.

---

## 13) الخلاصة النهائية

مراجعة Muse عند الـSHA `9a584398` صحيحة في ادعاءاتها الجوهرية، وأرقامها وبصماتها قابلة لإعادة الإنتاج، ولا يوجد ادعاء كاذب واحد وجدته: أرقامها صحيحة، ومنها 39 و53. ما أضيفه إلى السجل توسيع في الطبيعة والنطاق لا تصحيح رقم: من الـ39 سبعة عشر بوابة لا ترى ترحيلاً ولا baseline، وبوابة 170 من بينها؛ وإصلاح I1 يجب أن يغطي 72 ملفاً لا 53. التصحيح الوحيد الذي يخص Muse فعلاً هو W1، ويجب أن يُصاغ بأن الائتمان هو fail-open القابل للضبط والمخزون fail-closed.

وأقوى ما أضيفه إلى السجل: أن حدّ الهوية الحقيقي في قاعدة البيانات (`get_current_tenant_id` وسياسات RLS) لا يثق باختيار العميل، فـI1 وI2 عيب صحة وسلوك قبل أن يكونا ثغرة عبور. وأن `useWorkCenters` يجمع ثلاثة عيوب في وقت واحد، أحدها مفتاح كاش واحد لموكّلين مختلفين. وأن سياسة إدراج `audit_logs` الواسعة موجودة في اللقطة المرجعية فقط ولا يفسّرها أي migration، وتضييق 104 غير حاضر فيها.

كل ما سبق لا يغيّر حكماً على جاهزية المنتج: الدورة التصنيعية غير موصولة من الواجهة، والترحيل إلى GL محظور بنيوياً، والسلسلة العامة تبني 206–215 بلا المعاملة التي تطلبها. هذه ثلاثة أسباب مستقلة تكفي وحدها لقول NO-GO على الدورة الكاملة، بلا حاجة إلى أي ادعاء إضافي.

*هذا التقرير دليل تحقق مستقل يُضاف إلى PR #360. تقارير Muse الأصلية لم تُمسّ، ولم يُعدَّل أي كود، ولم يُشغَّل شيء على Production أو Staging.*
