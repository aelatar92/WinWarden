<div dir="rtl">

<div align="center">

# WinWarden

**احرس خصوصيتك، وحافظ على نظامك.**

أداة متكاملة لخصوصية Windows 11 (وWindows 10 22H2) وتنظيفه وتقويته وحماية المتصفحات وصيانة الشبكة،
بواجهة رسومية حديثة وسطر أوامر كامل، مع **تراجع حقيقي عن كل تعديل** يعتمد على لقطة الحالة الفعلية لجهازك
(وما لا يمكن عكسه معلَّم بوضوح ويحتاج تأكيداً منفصلاً، انظر [آلية الأمان](#آلية-الأمان)).

[![License: MIT](https://img.shields.io/badge/License-MIT-00E5FF.svg)](LICENSE)
![Windows 11](https://img.shields.io/badge/Windows-11%20%7C%2010%2022H2-0B111A)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-39FF88)
[![Tests](https://github.com/aelatar92/WinWarden/actions/workflows/test.yml/badge.svg)](https://github.com/aelatar92/WinWarden/actions/workflows/test.yml)

[English](README.md) · **العربية**

![لوحة التحكم](docs/screenshots/dashboard.png)

</div>

---

## المحتويات
- [لماذا WinWarden؟](#لماذا-winwarden)
- [المزايا](#المزايا)
- [الجديد في 1.1](#الجديد-في-11)
- [التشغيل السريع](#التشغيل-السريع)
- [سطر الأوامر](#سطر-الأوامر)
- [آلية الأمان](#آلية-الأمان)
- [الكتالوج](#الكتالوج)
- [صور الواجهة](#صور-الواجهة)
- [الاختبار](#الاختبار)
- [البناء من المصدر](#البناء-من-المصدر)
- [هيكل المشروع](#هيكل-المشروع)
- [أسئلة شائعة](#أسئلة-شائعة)
- [إخلاء المسؤولية](#إخلاء-المسؤولية)
- [الشكر والترخيص](#الشكر-والترخيص)

## لماذا WinWarden؟
معظم أدوات "تنظيف Windows" تغيّر أشياء يصعب الرجوع عنها، أو تتراجع بكتابة قيم افتراضية ثابتة قد لا تطابق ما كان على *جهازك أنت*.
أما WinWarden فتعمل بطريقة مختلفة:

- **قبل كل تعديل تحفظ القيمة الحالية بالضبط** في لقطة خاصة بالجلسة، سواء كانت:
  - قيمة في الريجستري ونوعها.
  - نوع تشغيل خدمة.
  - حالة مهمة مجدولة أو ميزة اختيارية.
  - قواعد الجدار الناري أو خوادم DNS أو محتوى ملف.
- **التراجع يعيد تلك الحالة حرفياً**: لعنصر واحد، أو لجلسة كاملة، أو لكل شيء دفعة واحدة.
- **لا يُطبَّق أي شيء بدون معاينة** تعرض ما سيتغيّر والقيمة الحالية والقيمة الجديدة، ويجب تأكيد كل تحذير لعناصر Moderate وAdvanced واحداً واحداً.
- **المحرك نفسه يشغّل كل الواجهات:** الواجهة الرسومية، والقائمة التفاعلية في الطرفية، وسطر الأوامر القابل للأتمتة.

## المزايا

| القسم | ماذا تقدّم |
|---|---|
| **الخصوصية والتتبّع** | بيانات تشخيص بالحد الأدنى، خدمات ومهام القياس عن بُعد، حظر عميل القياس في الجدار الناري، معرّف الإعلانات، سجل النشاط، الكتابة والحبر، التعرّف على الصوت أونلاين، الموقع، Find My Device، قياس Edge وOffice |
| **الإعلانات والاقتراحات** | اقتراحات Start والإعدادات وشاشة القفل، التثبيت الصامت للتطبيقات، Bing في البحث، Search highlights، Widgets، إعلانات Microsoft 365، التسوّق والمكافآت في Edge |
| **الذكاء الاصطناعي** | Copilot (سياسة وتطبيق)، Recall (سياسة، وإزالة الميزة على أجهزة NPU)، Click to Do، الذكاء الاصطناعي في Edge وPaint وNotepad |
| **تقوية المتصفحات** | سياسات Firefox وChrome وBrave: القياس، Privacy Sandbox، Gemini والذكاء الاصطناعي، المحتوى الممول، الحماية من التتبع، DoH. تظهر فقط للمتصفحات المثبتة |
| **تقوية الأمان** | حماية الشبكة في Defender، حظر البرامج غير المرغوبة، Defender sandbox، حماية LSA، WPBT، إزالة SMBv1 وPowerShell 2.0، AutoPlay، تدقيق العمليات |
| **Windows Update** | تأجيل يركّز على الأمان، منع إعادة التشغيل التلقائي، ساعات النشاط، استثناء التعريفات، إيقاف المشاركة P2P. التحديثات **لا تُعطَّل كلياً أبداً** |
| **الواجهة والأداء** | شريط المهام، Start، مستكشف الملفات، قائمة الزر الأيمن الكلاسيكية، الوضع الداكن، تأخير بدء التشغيل، Fast Startup، السبات، جدولة GPU، خطة الطاقة (للحواسيب المكتبية فقط)، المؤثرات البصرية |
| **التطبيقات** | إزالة التطبيقات المثبتة مسبقاً (مصنّفة آمن / اختياري / غير آمن) للمستخدم الحالي أو للجميع، تثبيت برامج عبر winget، إزالة OneDrive وEdge |
| **الشبكة** | 10 أدوات تشخيص (اختبار اتصال مع MTU وTraceroute، مقارنة DNS، الاتصالات النشطة، فحص Proxy وhosts، تقرير Wi-Fi...)، 16 إصلاحاً مع نسخة احتياطية تلقائية للشبكة، مزوّدو DNS مع DoH، عنوان MAC عشوائي للواي فاي، تقوية LLMNR وNetBIOS وWPAD، منع برنامج من الإنترنت، مراقبة انقطاع الاتصال |
| **إدارة النظام** | الخدمات (الخدمات الحرجة محمية)، برامج بدء التشغيل والمهام المجدولة، منظف قائمة الزر الأيمن، محرر ملف hosts مع قائمة حظر اختيارية |
| **الأدوات** | درجة الخصوصية، سجل وصول التطبيقات للكاميرا والميكروفون والموقع مع إمكانية سحب الإذن، صحة العتاد والأقراص، تقرير البطارية، محلل الأعطال، نسخ احتياطي للتعريفات، تقرير الدعم |
| **مراقبة الانتكاس (Drift Guard)** | تكتشف التعديلات التي أعادها Windows Update أو برامج أخرى، وتُشعرك، وتعيد تطبيقها بنقرة |
| **مزامنة السياسات مع gpedit** | تُكتب السياسات أيضاً في `Registry.pol` فتظهر في `gpedit.msc` |
| **ملفات التعريف** | Balanced وPrivacy وGaming وWork وLaptop وMinimal، مع ملفات إعدادات JSON قابلة للتصدير لأجهزة أخرى |
| **مراقب الخصوصية الحي** | أي برنامج يتصل بأي خادم الآن، مع تمييز خوادم القياس والإعلانات والتحليلات، وحظر البرنامج بنقرة *(1.1)* |
| **مدقق الأمان** | 30 فحصاً للقراءة فقط (BitLocker وSecure Boot وTPM وHVCI وDefender والجدار الناري وRDP/NLA وSMB وLLMNR والمنافذ المفتوحة...) مع درجة أمان وإصلاح بنقرة *(1.1)* |
| **مركز الجدار الناري** | سماح/حظر لكل برنامج، مدير قواعد (تفعيل/تعطيل أي قاعدة مع إمكانية التراجع)، ووضع **الإغلاق** للاتصالات الصادرة *(1.1)*؛ معاينته تعرض برامج VPN وتطبيقات المحادثة والاجتماعات الشغّالة (Teams وZoom وSlack...) التي سيقطعها، لتسمح لها أولاً *(1.1.2)* |
| **منظف آثار الخصوصية** | كاش وكوكيز وسجل المتصفحات، الملفات الأخيرة، Jump Lists، سجل Run والمستكشف، الحافظة، الصور المصغرة، تقارير الأخطاء، كاش DNS، سلة المحذوفات، مع أداة حذف آمن للملفات *(1.1)* |
| **قياس الأداء** | زمن الإقلاع، المعالج في الخمول، الذاكرة، العمليات، الخدمات، برامج بدء التشغيل، المهام والاتصالات الخلفية، قبل وبعد *(1.1)* |
| **إدارة عدة أجهزة** | فحص أو معاينة أو تطبيق ملف إعدادات على عدة أجهزة عبر PowerShell Remoting مع تقرير HTML موحد *(1.1)* |
| **التحديث التلقائي** | تحديث ذاتي اختياري من إصدارات GitHub مع التحقق من بصمة SHA-256 (مغلق افتراضياً) *(1.1)* |

## الجديد في 1.1

| | |
|---|---|
| ![المراقب الحي](docs/screenshots/live-monitor.png) | ![مدقق الأمان](docs/screenshots/security-audit.png) |
| ![مركز الجدار الناري](docs/screenshots/firewall-center.png) | ![منظف الآثار](docs/screenshots/privacy-cleaner.png) |
| ![قياس الأداء](docs/screenshots/benchmark.png) | ![إدارة عدة أجهزة](docs/screenshots/fleet.png) |

- **مراقب الخصوصية الحي** (*Insight ← Live monitor*): يقرأ الاتصالات النشطة كل 3 ثوانٍ في خيط منفصل، ويربط عناوين IP
  بأسماء الخوادم من كاش DNS، ويصنّفها حسب قائمة بنحو 70 نطاقاً معروفاً للقياس والإعلانات والتحليلات
  (`src/Catalog/lists/trackers.json`). الاتصالات بالمتتبعات تُسجَّل في `Logs\monitor-yyyyMMdd.jsonl`.
- **مدقق الأمان** (*Insight ← Security audit*): درجة أمان موزونة. كل فحص فاشل مرتبط بعنصر في الكتالوج، فيمر
  *Fix* و*Fix all* عبر المعاينة واللقطة والتراجع المعتادة. عناصر إصلاح جديدة: تشغيل الجدار الناري، إعادة UAC للافتراضي،
  تعطيل حساب Guest، Memory integrity، تعطيل RDP، فرض NLA على RDP.
- **مركز الجدار الناري** (*System ← Firewall center*): حظر أو سماح لأي برنامج، تفعيل/تعطيل القواعد الموجودة، وحذف قواعد
  WinWarden فقط. **وضع الإغلاق** (Advanced) يمنع كل الاتصالات الصادرة ما عدا خدمات Windows الأساسية وDefender
  والمتصفحات والبرامج التي تسمح بها، ويُعكس من اللقطة.
- **منظف آثار الخصوصية** (*Tools ← Privacy cleaner*): افحص أولاً (العدد والحجم) ثم امسح ما تختاره. المتصفح المفتوح
  يُتخطّى، والكوكيز وسلة المحذوفات وJump Lists لا تُختار تلقائياً أبداً، وكل عملية مسح تُسجَّل كجلسة في History.
  **الحذف الآمن** يكتب بيانات عشوائية فوق الملف ثم يعيد تسميته ويحذفه (على أقراص SSD والمجلدات المتزامنة مع السحابة
  قد تبقى نسخ قديمة؛ التشفير الكامل للقرص هو الحماية المضمونة هناك).
- **قياس الأداء** (*Insight ← Benchmark*): خذ قياساً قبل التغيير وآخر بعده (الخيار موجود أيضاً في نافذة المعاينة:
  *Measure performance first*) وقارن بينهما برسم أعمدة.
- **إدارة عدة أجهزة** (*Manage ← Fleet*): يشغّل نسخة WinWarden المجمّعة على أجهزة أخرى. المطلوب على كل جهاز: تفعيل WinRM
  (`Enable-PSRemoting -Force`)، وحساب مسؤول، وللأجهزة خارج الدومين إضافتها إلى `TrustedHosts` على جهازك.
  بيانات الدخول تُكتب في نافذة Windows القياسية ولا تُحفظ أبداً.
- **التحديث:** من *Settings ← Updates* أو `-CheckUpdate` / `-Update`. لا يحدث أي اتصال إلا إذا طلبته أو فعّلت الفحص عند
  الفتح. الملف المنزّل يجب أن يطابق `SHA256SUMS.txt` وأن يكون كود PowerShell سليماً، وتُحفظ النسخة القديمة باسم `.bak`.

## التشغيل السريع

1. حمّل الملفين `WinWarden.ps1` و`WinWarden.cmd` من [آخر إصدار](../../releases/latest) وضعهما في مجلد واحد.
   وللتأكد من سلامة الملف قارنه بالبصمة الموجودة في `SHA256SUMS.txt`:
   <div dir="ltr">

   ```powershell
   Get-FileHash .\WinWarden.ps1 -Algorithm SHA256
   ```
   </div>
2. انقر نقراً مزدوجاً على **`WinWarden.cmd`**. سيطلب صلاحية المسؤول (UAC) ثم يفتح الواجهة الرسومية.
3. داخل الواجهة:
   - **لوحة التحكم** تعرض درجة خصوصيتك وما تبقّى من تعديلات.
   - حدّد التعديلات من أي قسم، أو اختر ملف تعريف (Profile) واضغط **Select**.
   - اضغط **Preview changes** لترى كل قيمة قبل التغيير وبعده، وأكّد التحذيرات، ثم اضغط **Apply**.
   - كل ما تغيّره يظهر في صفحة **History**، ويمكنك التراجع عنه منها.

> تفضّل الطرفية؟ شغّل `WinWarden.cmd -TUI` لقائمة تفاعلية، أو استخدم سطر الأوامر في القسم التالي.

**المتطلبات:**
- Windows 11، أو Windows 10 22H2 (الإصدار 19045 فما فوق).
- Windows PowerShell 5.1 (مدمج في Windows) أو PowerShell 7.
- صلاحية المسؤول لتطبيق التعديلات.
- تُنشأ نقطة استعادة قبل التغييرات إذا كانت ميزة System Protection مفعّلة.

## سطر الأوامر

<div dir="ltr">

| Command | Purpose |
|---|---|
| `WinWarden.cmd` | Open the GUI |
| `WinWarden.cmd -TUI` | Interactive console menu |
| `WinWarden.cmd -List [-Category Privacy]` | List catalog items |
| `WinWarden.cmd -Audit [-Out audit.html]` | Status of every tweak + privacy score |
| `WinWarden.cmd -Profile Balanced -DryRun` | Preview a profile |
| `WinWarden.cmd -Profile Privacy [-Silent -AcceptRisk]` | Apply a profile |
| `WinWarden.cmd -Apply Id1,Id2` | Apply specific items |
| `WinWarden.cmd -Config my.json [-Silent]` / `-Export my.json` | Apply / save a configuration |
| `WinWarden.cmd -Revert Id1,Id2` | Revert items |
| `WinWarden.cmd -Sessions` / `-Undo -Session <id>` | List / undo sessions |
| `WinWarden.cmd -UndoAll` | Undo every WinWarden change |
| `WinWarden.cmd -DriftCheck [-Fix] [-Notify]` | Find (and re-apply) reverted tweaks |
| `WinWarden.cmd -Repair <Id>` / `-Tool <Id> [-Out r.html]` | Run a repair / tool |
| `WinWarden.cmd -Repair Net.RestoreBackup [-Backup Network-20261203-101500]` | Restore a network backup (newest unless you name one) |
| `WinWarden.cmd -BlockApp <exe>` / `-UnblockApp <exe>` | Block / unblock a program's internet access |
| `WinWarden.cmd -AllowApp <exe>` | Allow a program (also in Lockdown) |
| `WinWarden.cmd -Monitor [-Seconds 60] [-Out m.html]` | Live tracker monitor |
| `WinWarden.cmd -SecurityAudit [-Out r.html] [-Json]` | Security score + fixes |
| `WinWarden.cmd -Clean all\|<ids> [-DryRun]` | Remove privacy traces |
| `WinWarden.cmd -Shred <path>` | Secure delete |
| `WinWarden.cmd -Benchmark [-Label Before]` / `-BenchmarkCompare id1,id2` | Measure / compare performance |
| `WinWarden.cmd -Fleet -Computers pc1,pc2 [-Config f.json] [-Audit\|-DryRun]` | Run on other PCs (WinRM) |
| `WinWarden.cmd -CheckUpdate` / `-Update` | Check for / install a verified update |

</div>

| الأمر | الوظيفة |
|---|---|
| بدون معاملات | فتح الواجهة الرسومية |
| `-TUI` | قائمة تفاعلية في الطرفية |
| `-List` | عرض عناصر الكتالوج (لا يحتاج صلاحية مسؤول) |
| `-Audit` | حالة كل تعديل ودرجة الخصوصية |
| `-Profile <اسم> -DryRun` | معاينة ملف تعريف بدون أي تغيير |
| `-Apply` / `-Config` / `-Export` | تطبيق عناصر محددة / تطبيق ملف إعدادات / حفظ اختيارك في ملف |
| `-Revert` | عكس عناصر (من آخر لقطة، وإلا فالقيمة الافتراضية المعروفة لـ Windows) |
| `-Undo -Session <id>` / `-UndoAll` | التراجع عن جلسة واحدة / عن كل التغييرات |
| `-DriftCheck [-Fix]` | اكتشاف التعديلات التي أعادها Windows (ومع `-Fix` إعادة تطبيقها) |
| `-User` / `-AllUsers` / `-DefaultProfile` | تطبيق التعديلات الخاصة بالمستخدم على مستخدم آخر، أو على الجميع، أو على المستخدمين الجدد |
| `-NoRestorePoint` / `-RollbackOnError` | تخطّي نقطة الاستعادة / التراجع عن الجلسة كلها عند فشل أي خطوة |
| `-Silent [-AcceptRisk]` | بدون أسئلة. عناصر Moderate وAdvanced تُرفض ما لم تضف `-AcceptRisk` |
| `-Monitor` / `-SecurityAudit` | مراقبة الاتصالات بالمتتبعات / فحص الأمان مع الإصلاحات المقترحة |
| `-Clean` / `-Shred` | مسح آثار الخصوصية (ابدأ بـ `-DryRun`) / الحذف الآمن لملف أو مجلد |
| `-Benchmark` / `-BenchmarkCompare` | قياس الأداء / مقارنة قياسين |
| `-Fleet -Computers` | التشغيل على أجهزة أخرى عبر WinRM |
| `-CheckUpdate` / `-Update` | فحص وجود إصدار جديد / تثبيته بعد التحقق من البصمة |

**رموز الخروج:**
- `0`: نجاح.
- `1`: اكتمل مع أخطاء.
- `2`: مُنع (فحص مسبق أو استخدام خاطئ أو مخاطرة غير مقبولة).
- `3`: نجاح ويحتاج إعادة تشغيل.

## آلية الأمان

<div dir="ltr">

```
Preflight → Plan (dry-run) → acknowledge every warning → Restore point → Snapshot → Apply → Journal → Verify → HTML report
```
</div>

- **الفحوص المسبقة:** صلاحية المسؤول، وضع اللغة في PowerShell، إصدار Windows، وجود إعادة تشغيل معلّقة، المساحة الحرة، حالة System Protection لقرص النظام، اكتشاف نسخ Windows معدّلة، هل الجهاز تديره مؤسسة، وفحص اتساق الكتالوج المضمّن (بصمته مقارنة بالقيمة المسجلة وقت البناء: يكشف الملف التالف أو المعدّل جزئياً، وليس توقيعاً رقمياً). إذا فشل أي فحص يُمنع كل تغيير.
- **اللقطة** تُكتب *قبل* كل إجراء وتُحفظ فوراً، فحتى لو انقطع التشغيل تبقى الجلسة قابلة للتراجع.
  اللقطة فيها بيانات فقط (القيم السابقة) ولا تحتوي أي كود: كود `Revert` لخطوات `Exec` يؤخذ من الكتالوج وقت التراجع. الخطوة التي فشلت تُعلَّم ولا يُنفَّذ لها تراجع، وإذا لم تُقرأ الحالة السابقة يترك التراجع الإعداد كما هو ويذكر ذلك.
- **الأجهزة التي تديرها مؤسسة** (دومين، أو Microsoft Entra ID، أو MDM): التعديلات التي قد تقطع الدعم الفني أو أسماء الشبكة الداخلية (تغيير مزوّد DNS، تعطيل Remote Assistance) تُتخطى تلقائياً.
- **مستويات الخطورة:**
  - **Safe:** بلا آثار على خدمات مايكروسوفت.
  - **Moderate:** له أثر جانبي موثّق في تحذيراته.
  - **Advanced:** مخفي إلا في الوضع المتقدم.
- **ما لا يمكن عكسه تلقائياً** (معلَّم بوضوح ويحتاج تأكيداً منفصلاً): إزالة التطبيقات، وOneDrive، وEdge، ومنظف الآثار، والحذف الآمن، وتحديثات winget، ومعظم الإصلاحات (مع نسخة احتياطية للشبكة قبل الخطرة منها). وعند التراجع عن *تشغيل الجدار الناري* يبقى الجدار الناري شغالاً عمداً.
- **إصلاحات الشبكة الخطرة** تحفظ أولاً نسخة احتياطية من إعدادات IP وDNS وملفات Wi-Fi والجدار الناري في مجلد لا يصل إليه إلا المسؤول، مع زر استرجاع.
- **مستبعد عمداً:**
  - تعطيل Defender.
  - تعطيل Windows Update كلياً.
  - إزالة المتجر.
  - أي شيء يخص الترخيص أو التفعيل.

**البيانات محفوظة في `%ProgramData%\WinWarden`**، ولا يقرأ هذا المجلد أو يكتب فيه إلا Administrators وSYSTEM (ويُصلَح تلقائياً لو أنشأه أو عدّله حساب آخر). الأوامر التي تعمل بدون صلاحية مسؤول مثل `-List` تستخدم `%LOCALAPPDATA%\WinWarden`.

| المجلد | المحتوى |
|---|---|
| `Sessions\<id>\` | بيانات الجلسة واللقطة والسجل |
| `Logs\` | سجل منظّم بصيغة JSONL، وتاريخ درجة الخصوصية، وسجل انقطاعات الاتصال |
| `Reports\` | تقارير HTML |
| `Backups\` | نسخ الشبكة (للمسؤول فقط)، والتعريفات، وارتباطات الملفات |
| `bin\` | نسخة من الأداة تستخدمها المهام المجدولة |

## الكتالوج
الكتالوج ملفات JSON تصريحية:
- `src/Catalog/tweaks/*.json`: التعديلات، مقسّمة حسب الأقسام.
- `src/Catalog/lists/`: ملفات التعريف وقوائم التطبيقات.

لكل عنصر معرّف (`Id`)، ومستوى خطورة، وتحذيرات، ومتطلبات إصدار وعتاد، وقائمة إجراءات.

**أنواع الإجراءات:**
- `Registry` و`Service` و`Task` و`Feature`.
- `FirewallRule` و`FirewallRuleState` و`FirewallGroup` و`Dns`.
- `File` و`AppxRemove`.
- `Exec`: كود PowerShell فيه `Apply` و`Revert` و`Test`، و`Capture` اختياري (القيمة السابقة، تصل إلى `Revert` باسم `$Captured`). الكود موجود في الكتالوج فقط، ولا يُحفظ في اللقطات أبداً.

**إضافة تعديل جديد لا تحتاج كوداً غالباً:** أضف عنصراً في ملف JSON، ثم شغّل الاختبارات، ثم البناء.

## صور الواجهة

| | |
|---|---|
| ![الخصوصية](docs/screenshots/privacy.png) | ![المتصفحات في الوضع المتقدم](docs/screenshots/browsers-advanced.png) |
| ![إصلاحات الشبكة](docs/screenshots/network-repairs.png) | ![الخدمات](docs/screenshots/services.png) |

يمكن تغيير اللون المميز من الإعدادات (سماوي / أخضر / أرجواني):

![اللون الأخضر](docs/screenshots/dashboard-green.png)

## الاختبار

**1. الاختبارات الآلية**

آمنة على جهازك الحقيقي، فهي تكتب فقط في `HKCU:\Software\WinWarden-Test` وفي مجلد مؤقت، ولا تحتاج Pester.
<div dir="ltr">

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1
```
</div>

تغطي:
- سلامة الكتالوج وكل الأكواد المضمّنة فيه.
- ملفات التعريف.
- دورة اللقطة ثم التطبيق ثم التراجع.
- التراجع التلقائي عند الفشل، واكتشاف الانتكاس، والتراجع عن كل شيء.
- ملف `Registry.pol`، ومحرر hosts وقائمة الزر الأيمن، وحماية الخدمات الحرجة.
- تصنيف المتتبعات، ومدقق الأمان، والمنظف والحذف الآمن (على ملفات مؤقتة)، والتحقق من بصمة حزمة التحديث،
  وأوامر Fleet، وقياس الأداء، وتفعيل/تعطيل قواعد الجدار الناري (بصلاحية مسؤول).
- ترتيب ملفات الكتالوج وبصمته متطابقان على PowerShell 5.1 و7، وتحذيرات وضع الإغلاق، واختيار نسخة الشبكة الاحتياطية بالاسم فقط.
- حالات سلبية: كود مزروع في لقطة، خطوات فاشلة، junctions ومسارات نسبية للحذف الآمن، علامة `'` في مسار الملف الشخصي، ملف إعدادات تالف، دمج `gpt.ini`، حيل في `SHA256SUMS.txt`، والأجهزة التي تديرها مؤسسة.
- عملية البناء.

GitHub Actions يشغّل الاختبارات كاملة على Windows PowerShell 5.1 **و**PowerShell 7، والبناء مع تشغيل تجريبي على PowerShell 7، وPSScriptAnalyzer بالإعدادات في `PSScriptAnalyzerSettings.psd1` (أي ملاحظة توقف البناء ما عدا كتل `catch` الفارغة المراجَعة، وكل قاعدة مستبعدة مشروح سببها في الملف). لا يُستخدم Pester، فالاختبارات مستقلة بذاتها.

**2. كل تعديل داخل Windows Sandbox (تطبيق، فحص، تراجع)**

يطبّق كل تعديل في الكتالوج واحداً واحداً داخل Windows Sandbox، ويفحص حالته، ثم يتراجع عنه، ويتأكد أن حالة كل إجراء رجعت كما كانت تماماً. ويشغّل أيضاً الاختبارات بصلاحية مسؤول، وتشغيلاً كاملاً للأمر من الملف المبني (ملف Balanced ثم `-UndoAll`)، ويفحص صلاحيات مجلد البيانات. لا يُشغَّل شيء على جهازك: السكربت الداخلي يرفض العمل خارج الـ Sandbox. يحتاج ميزة *Windows Sandbox*.
<div dir="ltr">

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-sandbox
```
</div>

النتائج: `tweaks.jsonl` (سطر لكل تعديل مع حكمه)، و`suite.txt`، و`cli.json`، و`acl.txt`، و`done.json`. ما لا يمكن اختباره داخل الـ Sandbox: ميزات Windows الاختيارية (DISM غير متاح هناك)، وإعدادات Microsoft Defender (لا يعمل هناك)، وعناصر Wi-Fi (لا يوجد كارت Wi-Fi)، والمتصفحات نفسها (سياساتها تُختبر مع تسجيل وهمي للمتصفح فقط).

**3. الواجهة الرسومية داخل Windows Sandbox**

يتحكم في الواجهة الحقيقية عن طريق UI Automation كما يفعل المستخدم: يفتح كل صفحة في القائمة الجانبية (ويتأكد أن الصفحة الصحيحة هي المحددة)، ويسجّل أي رسالة تظهر ثم يغلقها، ويعاين ملف Balanced ويطبّقه من لوحة التحكم، ثم يغلق الواجهة ويفتحها من جديد، ويستخدم History ثم *Restore original state*. يجب أن يتطابق الفحص بالأمر قبل الاختبار وبعده. تُحفظ صورة لكل صفحة ولكل رسالة بجانب النتائج.
<div dir="ltr">

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-gui -Gui
```
</div>

النتائج: `gui.json` (الصفحات، والرسائل، ونص المعاينة، والعناصر التي طُبّقت، والفروق بعد التراجع، وأخطاء وتحذيرات سجل WinWarden)، وصور `gui-*.png`.

**4. معاينة على جهازك بدون أي تغيير**
<div dir="ltr">

```powershell
.\WinWarden.cmd -Audit
.\WinWarden.cmd -Profile Privacy -DryRun
```
</div>


## البناء من المصدر
<div dir="ltr">

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File build\Build.ps1
```
</div>

يُنتج البناء:
- `dist\WinWarden.ps1`: ملف واحد مستقل يضم كل الكود، وكل ملفات JSON وXAML وC# مضمّنة فيه، مع بصمة الكتالوج.
- `dist\WinWarden.cmd`: لتشغيله.
- `dist\SHA256SUMS.txt`: بصمة الملفين. التحديث الذاتي يتحقق من الاثنين قبل التثبيت. هذا يثبت أن التنزيل كامل ولم يتغير في الطريق، لكنه لا يثبت من نشره (الإصدارات غير موقّعة رقمياً)، فنزّل من المستودع الرسمي فقط.

## هيكل المشروع
<div dir="ltr">

```
src/
  WinWarden.ps1, WinWarden.cmd     entry point and launcher
  Core/                    Common, Logging, Catalog, UserHive, StateStore, Preflight, Report, Engine, Policy
  Actions/                 Registry, System, Network, Exec, File, Dispatch
  Modules/                 Repairs, Tools, Apps, Managers, Automation, Monitor, SecurityAudit, Cleaner,
                           FirewallCenter, Update, Fleet, Benchmark
  UI/                      Cli, Tui, Gui, GuiInsight, ViewModels.cs, Xaml/
  Catalog/                 tweaks/*.json, lists/ (profiles, apps, trackers)
build/Build.ps1
tests/Test-WinWarden.ps1       automated test suite
tests/Sandbox/             every tweak (apply/detect/undo) and the GUI, inside Windows Sandbox
PSScriptAnalyzerSettings.psd1  lint rules used by CI
docs/screenshots/
```
</div>

## أسئلة شائعة

**هل ستعطّل الأداة Windows Update أو Defender؟**
لا. لا تعطّل WinWarden أياً منهما. عناصر التحديثات تؤجّل أو تنظّم المواعيد فقط، وقسم الأمان *يقوّي* Defender.

**كيف أتراجع عن كل شيء؟**
من الواجهة: *History ← Restore original state*. ومن سطر الأوامر: `WinWarden.cmd -UndoAll`.
إزالة التطبيقات وحدها لا تُعكس تلقائياً، فأعد تثبيتها من Microsoft Store.

**أعاد Windows Update بعض الإعدادات بعد التحديث.**
فعّل *Maintenance ← Drift guard*، فتُشعرك الأداة، ويمكنك إعادة التطبيق من لوحة التحكم بنقرة.

**هل تتصل الأداة بالإنترنت من تلقاء نفسها؟**
لا، ولا ترسل أي بيانات عنك. لا تتصل إلا لميزة تشغّلها أو تفعّلها أنت:
- أدوات الشبكة: اختبار الاتصال (استعلام DNS عن www.microsoft.com، وping إلى 1.1.1.1، وفحص الاتصال الخاص بـ Windows على www.msftconnecttest.com، وpings لقياس MTU)، ومقارنة DNS، ومعرفة عنوان IP العام (api.ipify.org).
- المراقب الحي: استعلامات DNS عكسية (PTR) لعناوين الخوادم لعرض أسمائها (خادم DNS عندك يراها).
- المهام المجدولة التي تفعّلها: *Connection monitor* يرسل ping إلى 1.1.1.1 و8.8.8.8 كل 30 ثانية، وفحص *Network health* الأسبوعي يستعلم عن بعض الأسماء المعروفة.
- تنزيل قائمة حظر hosts الاختيارية (raw.githubusercontent.com).
- winget، عند تثبيت البرامج أو تحديثها.
- فحص التحديثات (api.github.com)، فقط عندما تضغط الزر أو تفعّل خيار الفحص عند الفتح (مغلق افتراضياً).

## إخلاء المسؤولية
WinWarden تغيّر إعدادات النظام، وتُقدَّم **كما هي دون أي ضمان** (راجع [LICENSE](LICENSE)).
اقرأ المعاينة والتحذيرات قبل التطبيق، وأبقِ System Protection مفعّلة حتى تُنشأ نقطة استعادة.
WinWarden غير تابعة لمايكروسوفت ولا معتمدة منها. أسماء Windows وEdge وCopilot وغيرها علامات تجارية لأصحابها.

## الشكر والترخيص
- **مصادر البحث:** استفاد تصميم الأداة من دراسة ثلاثة مشاريع ممتازة مرخّصة بـ MIT:
  [WinUtil](https://github.com/ChrisTitusTech/winutil) و[Win11Debloat](https://github.com/Raphire/Win11Debloat) و
  [Sophia Script for Windows](https://github.com/farag2/Sophia-Script-for-Windows).
  تفاصيل ما استُفيد منه في [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
- **الترخيص:** WinWarden منشورة بترخيص [MIT](LICENSE).

</div>
