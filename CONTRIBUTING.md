# Contributing to WinWarden

**English** · [العربية](#المساهمة-في-winwarden)

Thank you for helping. Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).
WinWarden changes real Windows settings, so every change is held to one rule: **it must be
previewable, verifiable and exactly undoable**.

## Reporting a bug or asking for a feature

Use the [issue forms](https://github.com/aelatar92/WinWarden/issues/new/choose). For security problems, follow
[SECURITY.md](SECURITY.md) instead.

## Adding or changing a tweak

Most tweaks need no code: add a JSON item to `src/Catalog/tweaks/*.json` (see *Catalog* in the [README](README.md)).
Every item must have:

- a **Risk** (`Safe`, `Moderate` or `Advanced`) and **Warnings** for every side effect;
- a detection that changes nothing, an apply that can run twice safely, and an exact undo (registry values are
  snapshotted automatically; `Exec` steps need a `Capture` of the previous state);
- a source: link the official Microsoft documentation (or the vendor's) in the pull request;
- build or hardware limits (`MinBuild`, `Requires`) where it does not apply everywhere.

Never add anything that disables Microsoft Defender or Windows Update completely, removes the Microsoft Store, or
touches licensing or activation.

## Before opening a pull request

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1
pwsh       -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1
```

Both must pass, and PSScriptAnalyzer must report nothing with `PSScriptAnalyzerSettings.psd1`. GitHub Actions runs
the same checks. For a new or changed tweak, also run the apply/detect/undo cycle for it in Windows Sandbox
(`tests\Sandbox\Start-SandboxTest.ps1`) or, after creating a restore point, with `tests\Host\Invoke-HostCycle.ps1`.

Code, comments, log messages and commit messages are in English. User documentation is kept in English and Arabic
(`README.md`, `README.ar.md`). Record user-visible changes in `CHANGELOG.md`.

Never commit reports, logs, sessions or backups: they contain personal paths, account names and Wi-Fi keys.

---

<div dir="rtl">

## المساهمة في WinWarden

شكراً على مساعدتك. كل المشاركين يلتزمون بـ[قواعد السلوك](CODE_OF_CONDUCT.md).
WinWarden يغيّر إعدادات Windows حقيقية، لذلك كل تعديل يخضع لقاعدة واحدة: **يجب أن تكون
معاينته ممكنة، ونتيجته قابلة للتحقق، والتراجع عنه دقيقاً**.

### الإبلاغ عن مشكلة أو طلب ميزة

استخدم [نماذج الـIssues](https://github.com/aelatar92/WinWarden/issues/new/choose). للمشكلات الأمنية اتبع
[SECURITY.md](SECURITY.md) بدلاً من ذلك.

### إضافة تعديل أو تغييره

أغلب التعديلات لا تحتاج كوداً: أضف عنصر JSON في `src/Catalog/tweaks/*.json` (انظر قسم *الكتالوج* في
[README.ar.md](README.ar.md)). كل عنصر يجب أن يحتوي على:

- **مستوى خطورة** (`Safe` أو `Moderate` أو `Advanced`) و**تحذيرات** لكل أثر جانبي؛
- فحص لا يغيّر شيئاً، وتطبيق آمن عند تكراره، وتراجع دقيق (قيم الريجستري تُحفظ تلقائياً، وخطوات `Exec` تحتاج
  `Capture` للحالة السابقة)؛
- مصدر: ضع رابط وثائق Microsoft الرسمية (أو الشركة المصنعة) في الـPull Request؛
- حدود الإصدار أو العتاد (`MinBuild` و`Requires`) إذا لم يكن التعديل مناسباً لكل الأجهزة.

لا يُقبل أي شيء يعطّل Microsoft Defender أو Windows Update بالكامل، أو يحذف Microsoft Store، أو يمس الترخيص أو التفعيل.

### قبل فتح Pull Request

شغّل الاختبارات على Windows PowerShell 5.1 وعلى PowerShell 7 (الأوامر في القسم الإنجليزي أعلاه)، ويجب أن تنجح
الاثنتان، وأن لا يُظهر PSScriptAnalyzer أي ملاحظة مع `PSScriptAnalyzerSettings.psd1`. GitHub Actions يجري الفحوص
نفسها. لأي تعديل جديد أو متغيّر شغّل أيضاً دورة التطبيق والفحص والتراجع له داخل Windows Sandbox
(`tests\Sandbox\Start-SandboxTest.ps1`)، أو بعد إنشاء نقطة استعادة باستخدام `tests\Host\Invoke-HostCycle.ps1`.

الكود والتعليقات ورسائل السجل ورسائل الـcommit بالإنجليزية. توثيق المستخدم بالإنجليزية والعربية (`README.md`
و`README.ar.md`). سجّل كل تغيير يلاحظه المستخدم في `CHANGELOG.md`.

لا ترفع أبداً التقارير أو السجلات أو الجلسات أو النسخ الاحتياطية، لأنها تحتوي على مسارات شخصية وأسماء حسابات ومفاتيح Wi-Fi.

</div>
