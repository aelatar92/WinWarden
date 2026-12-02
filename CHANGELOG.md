# Changelog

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