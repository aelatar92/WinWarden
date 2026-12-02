# Changelog

## 1.1.0

### New
- **Live privacy monitor:** active connections per program, mapped to host names and classified against a list of
  known telemetry, advertising and analytics domains. Runs in its own background thread; block a program in one click;
  HTML export; tracker hits logged to `Logs\monitor-*.jsonl`. CLI: `-Monitor [-Seconds 60]`.
- **Security audit:** 30 read-only checks with a weighted score. Failing checks link to catalog fixes that go through
  the normal preview and undo. New items: `Security.FirewallOn`, `Security.UacDefault`, `Security.GuestDisabled`,
  `Security.MemoryIntegrity`, `Security.RdpDisable`, `Security.RdpNla`. CLI: `-SecurityAudit [-Out] [-Json]`.
- **Firewall center:** per-program allow/block, a rule manager with undoable enable/disable (new `FirewallRuleState`
  action), and an Advanced outbound **Lockdown** mode (`Net.OutboundLockdown`). CLI: `-AllowApp`.
- **Privacy cleaner:** 21 targets (Edge/Chrome/Brave/Firefox data, recent files, jump lists, Run/Explorer history,
  clipboard, thumbnails, error reports, DNS cache, Recycle Bin) with a scan before cleaning; recorded in History.
  **Secure shredder** for files and folders. CLI: `-Clean all|<ids> [-DryRun]`, `-Shred <path>`.
- **Benchmark:** before/after measurements with a comparison chart; optional measurement from the preview window.
  CLI: `-Benchmark [-Label]`, `-BenchmarkCompare id1,id2`.
- **Fleet:** audit, dry-run or apply a configuration on several PCs over PowerShell Remoting, with an HTML report.
  CLI: `-Fleet -Computers a,b [-Config f.json] [-Audit|-DryRun]`.
- **Self-update** from GitHub releases with SHA-256 and syntax verification (never automatic unless enabled).
  CLI: `-CheckUpdate`, `-Update`.
- `-Audit -Json` for machine-readable results.

### GUI
- New sidebar sections **INSIGHT** (Live monitor, Security audit, Benchmark) and **MANAGE** (Fleet), plus
  *Firewall center* under SYSTEM and *Privacy cleaner* under TOOLS.
- Update banner and an *Updates* card in Settings.

### Tests
- 14 new tests (49 in total).


## 1.0.0 - first release

### Core
- 170+ item declarative catalog in 12 categories:
  - Privacy & telemetry, ads & suggestions, AI features, browser hardening, security, Windows Update.
  - Interface, performance, apps, Windows features, network, maintenance and tools.
- Snapshot-based undo: the exact previous value of every changed setting is recorded before it is changed, so any
  tweak, session, or everything at once can be undone.
- Safety: preflight checks, System Restore points, dry-run previews, per-warning acknowledgement, rollback on error,
  structured JSONL logs and HTML reports.
- Profiles (Balanced, Privacy, Gaming, Work, Laptop, Minimal) and portable JSON configurations.
- Per-user targeting: another user, all users, or the Default profile.
- Local Group Policy sync: policy tweaks are mirrored into `Registry.pol`, so they are visible in gpedit.msc.

### Interfaces
- **GUI**:
  - Cyber theme with a switchable accent colour.
  - Privacy-score gauge and 90-day history.
  - *Selected* review page, status filters and keyboard shortcuts.
- **TUI** console menu, and a **CLI** with silent/config modes and documented exit codes.

### Features
- **Drift guard**: detects tweaks reverted by Windows Update or other software, notifies, and re-applies with one click.
- **System managers**: services (critical services protected), startup apps and scheduled tasks, context-menu cleaner,
  hosts editor with an optional blocklist.
- **Network**: diagnostics, repairs with automatic backup, DNS providers with DoH, random Wi-Fi MAC address,
  per-program internet blocker, connection monitor.
- **Tools**: app permission history, hardware and disk health, crash analyzer, driver backup, support report.

### Distribution
- Single-file build with an embedded, hash-verified catalog.
- 35 automated tests.