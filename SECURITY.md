# Security policy

**English** · [العربية](#سياسة-الأمان)

## Supported versions

Only the latest release receives fixes. Update with `WinWarden.cmd -Update` or download it from the
[latest release](https://github.com/aelatar92/WinWarden/releases/latest).

| Version | Supported |
|---|---|
| 1.1.4 (latest) | Yes |
| 1.1.3 and older | No, please update |

## Reporting a vulnerability

Please **do not open a public issue** for a security problem. Report it privately through
[GitHub private vulnerability reporting](https://github.com/aelatar92/WinWarden/security/advisories/new)
(*Security* tab → *Report a vulnerability*).

Include the WinWarden version, the Windows build, the steps to reproduce and what an attacker gains. Do not attach
WinWarden reports, logs, sessions or network backups without removing personal data first: they can contain paths,
account names and (network backups) Wi-Fi keys.

You should get a first answer within 7 days. A fix is released as a new version, and the advisory is published
once users can update.

## Scope

In scope: privilege escalation through WinWarden or its data folder (`%ProgramData%\WinWarden`), code execution from
snapshots, configuration files or update packages, undo that silently leaves security settings weakened, and the
self-updater's verification.

Out of scope: the documented effect of a tweak you chose to apply, and findings that need an attacker who is already
an administrator on the PC.

---

<div dir="rtl">

## سياسة الأمان

### الإصدارات المدعومة

الإصلاحات تصدر لآخر إصدار فقط. حدّث الأداة بالأمر `WinWarden.cmd -Update`، أو نزّلها من
[آخر إصدار](https://github.com/aelatar92/WinWarden/releases/latest).

| الإصدار | مدعوم |
|---|---|
| 1.1.4 (الأحدث) | نعم |
| 1.1.3 وما قبله | لا، يُرجى التحديث |

### الإبلاغ عن ثغرة

من فضلك **لا تفتح Issue عامة** لأي مشكلة أمنية. أبلغ عنها بشكل خاص عبر
[الإبلاغ الخاص عن الثغرات في GitHub](https://github.com/aelatar92/WinWarden/security/advisories/new)
(تبويب *Security* ← *Report a vulnerability*).

اذكر إصدار WinWarden ورقم إصدار Windows وخطوات إعادة المشكلة وما يمكن أن يحصل عليه المهاجم. لا ترفق تقارير
WinWarden أو سجلاته أو جلساته أو نسخ الشبكة الاحتياطية قبل حذف البيانات الشخصية منها، لأنها قد تحتوي على مسارات
وأسماء حسابات، وتحتوي نسخ الشبكة على مفاتيح Wi-Fi.

ستصلك أول إجابة خلال 7 أيام. يصدر الإصلاح في إصدار جديد، ويُنشر التنبيه الأمني بعد أن يصبح التحديث متاحاً.

### النطاق

داخل النطاق: رفع الصلاحيات عبر WinWarden أو مجلد بياناته (`%ProgramData%\WinWarden`)، وتنفيذ كود من اللقطات أو ملفات
الإعداد أو حزم التحديث، والتراجع الذي يترك إعدادات الأمان أضعف دون أن يذكر ذلك، والتحقق الذي يجريه التحديث الذاتي.

خارج النطاق: الأثر الموثّق لتعديل اخترت تطبيقه، والمشكلات التي تتطلب مهاجماً لديه صلاحيات المسؤول على الجهاز بالفعل.

</div>
