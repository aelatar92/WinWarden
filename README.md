<div align="center">

# WinWarden

**Guard your privacy. Keep your system.**

A privacy, debloat, hardening, browser, network and maintenance toolkit for Windows 11 (and Windows 10 22H2),
with a modern GUI, a full command line, and **real, snapshot-based undo for every tweak**
([what cannot be undone](#safety-model) is marked and confirmed separately).
132 tweaks, 27 repairs and 21 tools, tested tweak by tweak in Windows Sandbox and in a Hyper-V virtual machine.

[![License: MIT](https://img.shields.io/badge/License-MIT-00E5FF.svg)](LICENSE)
![Windows 11](https://img.shields.io/badge/Windows-11%20%7C%2010%2022H2-0B111A)
![PowerShell](https://img.shields.io/badge/PowerShell-5.1%20%7C%207-39FF88)
[![Latest release](https://img.shields.io/github/v/release/aelatar92/WinWarden?color=00E5FF)](https://github.com/aelatar92/WinWarden/releases/latest)
[![Tests](https://github.com/aelatar92/WinWarden/actions/workflows/test.yml/badge.svg)](https://github.com/aelatar92/WinWarden/actions/workflows/test.yml)

**English** · [العربية](README.ar.md)

![Dashboard](docs/screenshots/dashboard.png)

</div>

---

## Contents
- [Why WinWarden](#why-winwarden)
- [Features](#features)
- [New in 1.1](#new-in-11) (up to 1.1.4)
- [Quick start](#quick-start)
- [Command line](#command-line)
- [Safety model](#safety-model)
- [Catalog](#catalog)
- [Screenshots](#screenshots)
- [Testing](#testing) ([verified results](#verified-results))
- [Building from source](#building-from-source)
- [Project layout](#project-layout)
- [FAQ](#faq)
- [Disclaimer](#disclaimer)
- [Credits and license](#credits-and-license)

## Why WinWarden
Most Windows "debloat" tools either change things you cannot easily take back, or "undo" by writing
hard-coded default values that may not match what *your* PC had. WinWarden takes a different approach:

- **Before every change it records the exact current value** (registry value and type, service start type,
  scheduled-task state, optional feature, firewall rules, DNS servers, file contents) in a session snapshot.
- **Undo puts that exact state back**, per tweak, per session, or for everything at once.
- **Nothing is applied without a preview** that shows *what changes, the current value and the new value*,
  and every Moderate/Advanced item must be acknowledged one by one.
- The same engine drives the GUI, an interactive console menu and a scriptable CLI.

## Features

| Area | What you get |
|---|---|
| **Privacy & telemetry** | Diagnostic data minimum, telemetry services/tasks, firewall blocking of the telemetry client, advertising ID, activity history, inking/typing, online speech, location, Find My Device, Edge and Office telemetry |
| **Ads & suggestions** | Start/Settings/lock-screen suggestions, silent app installs, Bing in search, search highlights, Widgets, Microsoft 365 promotions, Edge shopping/rewards |
| **AI features** | Copilot (policy and app), Recall (policy and optional feature on NPU PCs), Click to Do, AI in Edge, Paint and Notepad |
| **Browser hardening** | Firefox, Chrome and Brave enterprise policies: telemetry, Privacy Sandbox ad APIs, Gemini/AI, sponsored content, tracking protection, DoH. Shown only for installed browsers |
| **Security hardening** | Defender network protection, PUA blocking, Defender sandbox, LSA protection, WPBT, SMBv1 and PowerShell 2.0 removal, AutoPlay, process auditing |
| **Windows Update** | Security-focused deferral, no auto-restart, active hours, driver exclusion, P2P delivery off (Windows Update is never fully disabled) |
| **Interface & performance** | Taskbar, Start, File Explorer, classic context menu, dark mode, startup delay, Fast Startup, hibernation, GPU scheduling, power plan (desktop only), visual effects |
| **Apps** | Remove 55 pre-installed apps (rated Safe / Optional / Unsafe) for current or all users, install 36 common programs with winget, upgrade everything with winget, OneDrive and Edge removal |
| **Maintenance & repair** | Temporary files, Disk Cleanup (fixed categories, never Downloads or the Recycle Bin), component store (WinSxS) cleanup, DISM + SFC, Windows Update reset, restore point now, weekly cleanup task, re-apply your tweaks after a feature update |
| **Windows features** | Turn on Windows Sandbox, WSL, Hyper-V and .NET Framework 3.5 (undoable) |
| **Network** | 10 diagnostics (connectivity test with MTU and traceroute, DNS benchmark, active connections, proxy and hosts inspectors, Wi-Fi report...), 16 repairs with automatic network backup, DNS providers with DoH, random Wi-Fi MAC, LLMNR/NetBIOS/WPAD hardening, per-program internet blocker, connection-drop monitor |
| **System managers** | Services (critical services protected), startup apps and scheduled tasks, context-menu cleaner, hosts editor with optional blocklist |
| **Tools** | Privacy score, camera/microphone/location access history with revoke, startup programs, third-party scheduled tasks, system report, disk health, battery report, crash analyzer, restore points, driver backup, default-app associations export, support report |
| **Drift guard** | Detects tweaks that Windows Update or apps silently reverted, notifies you, re-applies with one click |
| **Local Group Policy sync** | Policy tweaks are also written to `Registry.pol`, so they appear in `gpedit.msc` |
| **Profiles** | Balanced, Privacy, Gaming, Work, Laptop, Minimal, plus exportable JSON configs for other PCs |
| **Live privacy monitor** | Which program talks to which server right now; telemetry, ads and analytics hosts are flagged; block a program in one click *(1.1)* |
| **Security audit** | 30 read-only checks (BitLocker, Secure Boot, TPM, HVCI, Defender, firewall, RDP/NLA, SMB, LLMNR, open ports...) with a score and one-click fixes *(1.1)* |
| **Firewall center** | Per-program allow/block, a rule manager (enable/disable any rule, undoable) and an outbound **Lockdown** mode *(1.1)* |
| **Privacy cleaner** | Browser cache/cookies/history, recent files, jump lists, Run/Explorer history, clipboard, thumbnails, error reports, DNS cache, Recycle Bin, plus a secure file shredder *(1.1)* |
| **Benchmark** | Boot time, idle CPU, memory, processes, services, startup items, tasks and background connections, before vs after *(1.1)* |
| **Fleet** | Audit, dry-run or apply a configuration on several PCs over PowerShell Remoting, with one HTML report *(1.1)* |
| **Updates** | Optional self-update from GitHub releases, verified against the published SHA-256 (off by default) *(1.1)* |

## New in 1.1

| | |
|---|---|
| ![Live monitor](docs/screenshots/live-monitor.png) | ![Security audit](docs/screenshots/security-audit.png) |
| ![Firewall center](docs/screenshots/firewall-center.png) | ![Privacy cleaner](docs/screenshots/privacy-cleaner.png) |
| ![Benchmark](docs/screenshots/benchmark.png) | ![Fleet](docs/screenshots/fleet.png) |

- **Live privacy monitor** (*Insight > Live monitor*): samples active connections every 3 seconds in its own background
  thread, maps IPs to host names through the DNS cache, and classifies them with a list of ~70 known telemetry, ad and
  analytics domains (`src/Catalog/lists/trackers.json`). Tracker hits are logged to `Logs\monitor-yyyyMMdd.jsonl`.
- **Security audit** (*Insight > Security audit*): a weighted security score. Failing checks link to catalog items, so
  *Fix* / *Fix all* goes through the normal preview, snapshot and undo. New fix items: firewall on, UAC default,
  Guest disabled, Memory integrity, RDP off, RDP requires NLA.
- **Firewall center** (*System > Firewall center*): block or allow any program, enable/disable existing rules, delete
  only WinWarden's own rules. **Lockdown** (Advanced) blocks all outbound traffic except Windows core services, Defender,
  your browsers and the programs you allow, and is undone from its snapshot. Its preview lists the VPN software and the
  running chat/meeting apps (Teams, Zoom, Slack...) it would cut off, so you can allow them first.
- **Privacy cleaner** (*Tools > Privacy cleaner*): scan first (count and size), then clean what you tick. Running browsers
  are skipped; cookies, Recycle Bin and jump lists are never pre-selected. Every clean is recorded as a session in History.
  The **shredder** overwrites files with random data, renames and deletes them (on SSDs and cloud-synced folders older
  copies may survive; full-disk encryption is the reliable protection there).
- **Benchmark** (*Insight > Benchmark*): take a measurement before and after a change (also offered in the preview
  window: *Measure performance first*) and compare them with a bar chart.
- **Fleet** (*Manage > Fleet*): runs the single-file WinWarden on other PCs. Requirements on each target: WinRM enabled
  (`Enable-PSRemoting -Force`), an administrator account, and for workgroup PCs an entry in this PC's
  `TrustedHosts`. Credentials are typed into the standard Windows prompt and never stored.
- **Updates:** *Settings > Updates* or `-CheckUpdate` / `-Update`. Nothing is contacted unless you ask or enable the
  startup check. The download must match `SHA256SUMS.txt` and parse as valid PowerShell; the old copy is kept as `.bak`.

**Since 1.1.0** (details in [CHANGELOG.md](CHANGELOG.md)):
- **1.1.1:** security and correctness fixes from a full code review: locked-down data folder, undo never runs code from a
  snapshot, a stricter shredder, both release files verified by the self-updater.
- **1.1.2:** verified in Windows Sandbox: PowerShell 7 no longer blocked, exact undo of services and hibernation,
  Lockdown lists the VPN and meeting apps it would cut off, choose which network backup to restore.
- **1.1.3:** verified in a Hyper-V virtual machine: Fleet with Drift guard no longer fails on the remote PC, Disk
  Cleanup no longer hangs, invalid input exits with code `2` and one clear line, *Remove PowerShell 2.0* is detected
  correctly on 24H2 and later.
- **1.1.4:** two code reviews merged: undo and rollback report exactly what was restored (and verify it), per-user
  changes go to the signed-in user even when another administrator approved UAC, safer data-folder permissions, the
  shredder refuses hard-linked files, the updater never downgrades, Wi-Fi status works in every Windows language, and
  damaged Group Policy files are never overwritten. Per-user policies applied with 1.0.0 are no longer silently lost
  when a tweak is applied again. Every testable tweak was verified on a real Windows 11 PC, including two restarts.

## Quick start

1. Download `WinWarden.ps1` and `WinWarden.cmd` from the [latest release](../../releases/latest) into the same folder.
   Optionally verify them against `SHA256SUMS.txt`:
   ```powershell
   Get-FileHash .\WinWarden.ps1 -Algorithm SHA256
   ```
2. Double-click **`WinWarden.cmd`**. It asks for administrator rights (UAC) and opens the GUI.
3. In the GUI:
   - The **Dashboard** shows your privacy score and what is still open.
   - Tick tweaks in any category, or pick a profile and press **Select**.
   - Press **Preview changes** to see every value before and after, confirm each warning, then **Apply**.
   - Everything you change appears in **History**, where you can undo it.

> Prefer the console? Run `WinWarden.cmd -TUI` for an interactive menu, or see the command line below.

**Requirements:** Windows 11 or Windows 10 22H2 (build 19045+), Windows PowerShell 5.1 (built in) or PowerShell 7,
administrator rights to apply changes. A restore point is created before changes when System Protection is on.

## Command line

| Command | Purpose |
|---|---|
| `WinWarden.cmd` | Open the GUI |
| `WinWarden.cmd -TUI` | Interactive console menu |
| `WinWarden.cmd -List [-Category Privacy]` | List catalog items (no admin needed) |
| `WinWarden.cmd -Audit [-Out audit.html]` | Status of every tweak and the privacy score |
| `WinWarden.cmd -Profile Balanced -DryRun` | Preview a profile without changing anything |
| `WinWarden.cmd -Profile Privacy [-Silent -AcceptRisk]` | Apply a profile |
| `WinWarden.cmd -Apply Id1,Id2` | Apply specific items |
| `WinWarden.cmd -Config my.json [-Silent]` / `-Export my.json` | Apply / save a configuration |
| `WinWarden.cmd -Revert Id1,Id2` | Revert items (newest snapshot, else the known Windows default) |
| `WinWarden.cmd -Sessions` / `-Undo -Session <id>` | List sessions / undo one session |
| `WinWarden.cmd -UndoAll` | Undo every WinWarden change, newest first |
| `WinWarden.cmd -DriftCheck [-Fix] [-Notify]` | Find (and re-apply) tweaks that were reverted |
| `WinWarden.cmd -Repair <Id>` / `-Tool <Id> [-Out r.html]` | Run a repair / a diagnostic tool |
| `WinWarden.cmd -Repair Net.RestoreBackup [-Backup Network-20261203-101500]` | Restore a network backup (the newest one unless you name another; the list is shown first) |
| `WinWarden.cmd -BlockApp <exe>` / `-UnblockApp <exe>` | Block / unblock a program's internet access |
| `WinWarden.cmd -AllowApp <exe>` | Allow a program (also while Lockdown is on) |
| `WinWarden.cmd -Monitor [-Seconds 60] [-Out m.html]` | Watch which programs contact trackers |
| `WinWarden.cmd -SecurityAudit [-Out r.html] [-Json]` | Security score with the fixes for failing checks |
| `WinWarden.cmd -Clean all\|<ids> [-DryRun]` | Remove privacy traces (scan first with `-DryRun`) |
| `WinWarden.cmd -Shred <path>` | Overwrite and delete files or a folder |
| `WinWarden.cmd -Benchmark [-Label Before]` / `-BenchmarkCompare id1,id2` | Measure / compare performance |
| `WinWarden.cmd -Fleet -Computers pc1,pc2 [-Config f.json] [-Audit\|-DryRun]` | Run on other PCs over WinRM |
| `WinWarden.cmd -CheckUpdate` / `-Update` | Check GitHub for a new version / install it (verified) |
| `WinWarden.cmd -Audit -Json` | Machine-readable audit (used by Fleet) |

Options:
- `-User <name>`, `-AllUsers` or `-DefaultProfile`: target other user hives for per-user tweaks.
- `-NoRestorePoint`: skip the System Restore point.
- `-RollbackOnError`: undo the whole session if one step fails.
- `-Silent`: no prompts. Moderate and Advanced items additionally need `-AcceptRisk`.

**Exit codes:** `0` success · `1` completed with errors · `2` blocked (preflight, risk not accepted, or invalid usage
such as an unknown profile, item or session id or a missing or damaged config file) · `3` success, restart required ·
`4` undo/revert finished but left some changes in place on purpose (not reversible, such as removed apps, or no safe
default to return to).

## Safety model

```
Preflight → Plan (dry-run) → acknowledge every warning → Restore point → Snapshot → Apply → Journal → Verify → HTML report
```

- **Preflight checks:** administrator rights, PowerShell language mode, Windows build, pending reboot, free disk space,
  System Protection of the system drive, modified Windows images, whether the PC is managed by an organisation, and a
  consistency check of the embedded catalog (its SHA-256 against the value stamped at build time: this detects a
  damaged or partly edited file, it is not a signature). A failing check blocks all changes.
- **Snapshots** are written *before* each action and flushed immediately, so even an interrupted run stays undoable.
  They contain data only (previous values), never code: the `Revert` code of `Exec` steps is taken from the catalog
  again at undo time. A step that failed is marked and never "reverted"; when the previous state could not be read,
  undo leaves the setting alone and says so.
- **Managed PCs** (domain, Microsoft Entra ID or MDM): changes that would cut off IT support or internal name
  resolution (DNS providers, disabling Remote Assistance) are skipped automatically.
- **Risk levels:**
  - **Safe:** no side effects on Microsoft services.
  - **Moderate:** a documented side effect.
  - **Advanced:** hidden unless Advanced mode is on.
- **Not reversible** (clearly marked, and confirmed separately): app removal, OneDrive and Edge removal, the privacy
  cleaner and the shredder, winget upgrades, and most repairs (a network backup is taken before the risky ones).
  *Turn the firewall on* is deliberately left on when undone.
- **Risky network repairs** first back up IP/DNS settings, Wi-Fi profiles and the firewall policy into an
  Administrators-only folder, with a one-click restore.
- **Deliberately excluded:**
  - Disabling Microsoft Defender.
  - Disabling Windows Update completely.
  - Removing the Microsoft Store.
  - Anything related to licensing or activation.

Data lives in `%ProgramData%\WinWarden`, which only Administrators and SYSTEM can read or write (the folder is
repaired automatically if another account created or changed it). Commands that run without elevation, such as
`-List`, use `%LOCALAPPDATA%\WinWarden` instead.

| Folder | Contents |
|---|---|
| `Sessions\<id>\` | Session metadata, snapshot and journal |
| `Logs\` | Structured JSONL log, score history, connection-drop log |
| `Reports\` | HTML reports |
| `Backups\` | Network backups (Administrators only), drivers, app associations |
| `bin\` | A copy of WinWarden used by scheduled tasks (`\WinWarden\` in Task Scheduler) |

## Catalog
The catalog is declarative JSON: `src/Catalog/tweaks/*.json` for tweaks, and `src/Catalog/lists/` for profiles and app lists.
Each item has an `Id`, a `Risk`, `Warnings`, build and hardware requirements, and a list of actions.

| Category | Tweaks | Repairs | Tools |
|---|---|---|---|
| Privacy & Telemetry | 20 | | |
| Ads & Suggested Content | 11 | | |
| AI Features | 9 | | |
| Apps | | 3 | |
| Windows Update | 7 | | |
| Security Hardening | 17 | | |
| Interface | 19 | | |
| Performance & System | 13 | | |
| Maintenance & Repair | 3 | 6 | |
| Windows Features | 4 | | |
| Browser Hardening | 11 | | |
| Network | 18 | 16 | 11 |
| System Tools | | 2 | 10 |
| **Total** | **132** | **27** | **21** |

Lists: 6 profiles, 55 removable apps, 36 installable programs, 69 tracker domains for the live monitor.

Action types:
- `Registry`, `Service`, `Task`, `Feature`
- `FirewallRule`, `FirewallRuleState`, `FirewallGroup`, `Dns`
- `File`, `AppxRemove`
- `Exec`: PowerShell code with `Apply`, `Revert`, `Test` and an optional `Capture` (the previous value, handed to
  `Revert` as `$Captured`). The code lives only in the catalog; snapshots never contain it.

**Adding a tweak usually needs no code:** add a JSON item, run the tests, then run the build.

```json
{
  "Id": "Privacy.AdvertisingId", "Kind": "Tweak", "Risk": "Safe", "Recommended": true,
  "Title": "Disable advertising ID",
  "Description": "Apps can no longer use your advertising ID to show personalized ads.",
  "Actions": [
    { "Type": "Registry", "Path": "HKCU:\\Software\\Microsoft\\Windows\\CurrentVersion\\AdvertisingInfo",
      "Name": "Enabled", "Value": 0, "Default": { "Value": 1 } }
  ]
}
```

## Screenshots

| | |
|---|---|
| ![Privacy](docs/screenshots/privacy.png) | ![Browsers (Advanced mode)](docs/screenshots/browsers-advanced.png) |
| ![Network repairs](docs/screenshots/network-repairs.png) | ![Services](docs/screenshots/services.png) |

Accent colour can be switched in Settings (cyan / green / magenta):

![Green accent](docs/screenshots/dashboard-green.png)

## Testing

**1. Automated tests**

146 tests. They are safe on a real PC: they write only under `HKCU:\Software\WinWarden-Test` and a temporary folder, and need no Pester.
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1
```
They cover:
- Catalog validation and every embedded `Exec` script.
- Profiles.
- Snapshot → apply → undo/revert.
- Rollback on error, drift detection and undo-all.
- `Registry.pol` round-trip, the hosts and context-menu editors, and critical-service protection.
- Tracker classification, the security audit, the cleaner and shredder (on temporary files), update-package
  hash verification, fleet command lines, benchmarks and firewall rule toggling (as administrator).
- The catalog order and hash being identical on PowerShell 5.1 and 7, Lockdown's preview warnings, and choosing a
  network backup by exact name only.
- The 1.1.3 fixes: Drift guard when WinWarden already runs from `bin\`, the Disk Cleanup categories (Downloads, the
  Recycle Bin and previous installations excluded), exit code `2` for invalid input, missing optional features.
- Negative cases: code planted in a snapshot, failed steps, junctions and relative paths given to the shredder,
  apostrophes in profile paths, a damaged settings file, `gpt.ini` merging, tricks in `SHA256SUMS.txt`, managed PCs.
- The build.

GitHub Actions runs the full suite on Windows PowerShell 5.1 **and** PowerShell 7, a PowerShell 7 build + dry run, and
PSScriptAnalyzer with `PSScriptAnalyzerSettings.psd1` (every finding fails the build except reviewed best-effort empty
`catch` blocks; each excluded rule is explained in that file). Pester is not used: the suite is self-contained.

**2. Every tweak in Windows Sandbox (apply, detect, undo)**

Applies, detects and undoes each catalog tweak one by one inside Windows Sandbox and checks that the state of every
action afterwards is exactly what it was before. It also runs the suite as administrator, a CLI end-to-end run of the
built script (Balanced profile, then `-UndoAll`) and checks the data folder permissions. Nothing runs on the host: the
inner script refuses to start outside the Sandbox. Needs the *Windows Sandbox* optional feature.
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-sandbox
```
Results: `tweaks.jsonl` (one line per tweak with its verdict), `suite.txt`, `cli.json`, `acl.txt`, `done.json`.
The Sandbox cannot exercise everything: optional Windows features (DISM is not available there), Microsoft Defender
settings (Defender does not run there), Wi-Fi items (no Wi-Fi adapter) and the browsers themselves (their policies are
tested against a registered placeholder only). The optional features and Defender items were covered in a Hyper-V VM
instead (see [Verified results](#verified-results)).

**3. The GUI in Windows Sandbox**

Drives the real GUI with UI Automation, the way a user would: opens every sidebar page (and checks the right one is
highlighted), records and closes any message box, previews and applies the Balanced profile from the Dashboard, closes
and reopens the GUI, then uses History > *Restore original state*. Audits taken with the CLI before and after must
match. Screenshots of every page and dialog are saved next to the results.
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-gui -Gui
```
Results: `gui.json` (pages, dialogs, preview text, newly applied items, differences after undo, WinWarden log
errors and warnings) and `gui-*.png`.

**4. Preview on your own PC without changing anything**
```powershell
.\WinWarden.cmd -Audit
.\WinWarden.cmd -Profile Privacy -DryRun
```

### Verified results

| Run | Environment | Result |
|---|---|---|
| Every tweak: apply, detect, undo, state compared | Windows Sandbox (Windows 11 26100) | 121 of 132 passed; not testable there: 7 optional features, 2 Defender, 2 Wi-Fi |
| Every tweak: apply, detect, undo, state compared | Hyper-V VM (Windows 11 Pro 26300, Secure Boot, vTPM), clean checkpoint per phase | 129 of 132 passed; not testable: 2 Wi-Fi (no adapter), 1 Recall feature (no NPU) |
| Every command-line option, with its real effect checked | Hyper-V VM | All passed after the 1.1.3 fixes |
| Restart in the middle | Hyper-V VM | Every tweak kept, no drift, `-UndoAll` back to the exact starting state |
| GUI with UI Automation | Windows Sandbox and Hyper-V VM | All 34 pages with no error, Balanced through Preview and Apply, History > *Restore original state* matched the audit taken before |
| Every repair, the 21 tools, Fleet over WinRM | Hyper-V VM | All passed after the 1.1.3 fixes (`winget upgrade --all` failed inside the fresh VM itself, and WinWarden reported it) |
| Every tweak: apply, detect, undo, state compared (1.1.4, `tests\Host\Invoke-HostCycle.ps1`) | Real PC: Windows 11 26H2 (26300), Wi-Fi laptop, restore point first | 114 of 114 run passed, no setting left changed (11 of them, restart-needing and Advanced, run with the owner's approval without the restart); 1 refused by this build as documented (Widgets policy); 9 not run on purpose (7 optional features, Copilot app removal, firewall on with no undo); 8 not applicable here |
| Automated suite (1.1.4) | Real PC as administrator / Windows PowerShell 5.1 and PowerShell 7 | 146 of 146 |
| Restart-needing tweaks after a real restart (1.1.4) | Real PC, restore point first | Defender sandbox, Prefer IPv4, GPU scheduling and Recall policy took effect after the restart; undo and a second restart put the PC back exactly |

All recorded runs are on Windows 11. Windows 10 22H2 is supported (build checks hide what does not apply there) but is
not part of these runs; please [report](https://github.com/aelatar92/WinWarden/issues/new/choose) anything that
behaves differently on it.


## Building from source
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File build\Build.ps1
```
`dist\WinWarden.ps1` is a single self-contained script with every source file inlined. All JSON, XAML and C# resources are
embedded as base64, and the catalog SHA-256 is stamped into it. `dist\WinWarden.cmd` launches it, and `dist\SHA256SUMS.txt`
holds the SHA-256 of both files. The self-updater checks both before installing anything. This proves a download is
complete and unchanged in transit; it does not prove who published it (the releases are not code-signed), so download
from the official repository only.

## Project layout
```
src/
  WinWarden.ps1, WinWarden.cmd     entry point and launcher
  Core/                    Common, Logging, Catalog, UserHive, StateStore, Preflight, Report, Engine, Policy (+PolicyFile.cs)
  Actions/                 Registry, System (Service/Task/Feature), Network (Firewall/DNS), Exec (+Appx), File, Dispatch
  Modules/                 Repairs, Tools, Apps, Managers, Automation, Monitor, SecurityAudit, Cleaner,
                           FirewallCenter, Update, Fleet, Benchmark
  UI/                      Cli, Tui, Gui, GuiInsight, ViewModels.cs, Xaml/ (cyber theme, main window, dialogs)
  Catalog/                 tweaks/*.json (categories), lists/ (profiles, apps, trackers)
build/Build.ps1            single-file build
tests/Test-WinWarden.ps1       automated test suite
tests/Test-*.ps1           standalone offline suites (policy files, rollback, metered Wi-Fi, network status, UI)
tests/Sandbox/             every tweak (apply/detect/undo) and the GUI, inside Windows Sandbox
tests/Host/                every tweak on a real PC (administrator, restore point first, state compared)
PSScriptAnalyzerSettings.psd1  lint rules used by CI
.github/                   CI workflow, issue forms, pull request template
docs/screenshots/
SECURITY.md, CONTRIBUTING.md, CODE_OF_CONDUCT.md, CHANGELOG.md, THIRD-PARTY-NOTICES.md
```

## FAQ

**Will this break Windows Update or Defender?**
No. WinWarden never disables either. Update items only defer or reschedule, and the Security category *strengthens* Defender.

**How do I undo everything?**
In the GUI, go to *History → Restore original state*. From the command line, run `WinWarden.cmd -UndoAll`.
App removals cannot be undone automatically; reinstall those apps from the Microsoft Store.

**Windows Update turned some settings back on.**
Enable *Maintenance → Drift guard*. It notifies you, and the Dashboard can re-apply them with one click.

**Does it phone home?**
No. WinWarden sends nothing about you anywhere. It only makes network requests for a feature you run or turn on:
- Network tools: the connectivity test (DNS lookup of www.microsoft.com, ping 1.1.1.1, Windows' own connectivity
  probe at www.msftconnecttest.com, MTU pings), the DNS benchmark, and the public IP lookup (api.ipify.org).
- Live monitor: reverse-DNS (PTR) lookups of the addresses programs connect to, to show host names (your DNS server sees them).
- Scheduled tasks you enable: *Connection monitor* pings 1.1.1.1 and 8.8.8.8 every 30 seconds; the weekly
  *Network health* check resolves a few well-known names.
- The optional hosts blocklist download (raw.githubusercontent.com).
- winget, when you install or upgrade programs.
- The update check (api.github.com), only when you press it or enable the startup check (off by default).

## Disclaimer
WinWarden changes system settings. It is provided **as is, without warranty of any kind** (see [LICENSE](LICENSE)).
Read the preview and the warnings before applying, and keep System Protection enabled so a restore point is created.
WinWarden is not affiliated with or endorsed by Microsoft. Windows, Edge, Copilot and other product names are trademarks
of their respective owners.

## Credits and license
- **Research:** the design was informed by studying three excellent MIT-licensed projects,
  [WinUtil](https://github.com/ChrisTitusTech/winutil), [Win11Debloat](https://github.com/Raphire/Win11Debloat) and
  [Sophia Script for Windows](https://github.com/farag2/Sophia-Script-for-Windows).
  See [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) for what was referenced.
- **License:** WinWarden is released under the [MIT License](LICENSE).
- **Contributing:** bug reports, tweak ideas and pull requests are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md) and
  the [Code of Conduct](CODE_OF_CONDUCT.md).
  Report security problems privately as described in [SECURITY.md](SECURITY.md).
