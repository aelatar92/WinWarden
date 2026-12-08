# Changelog

## 1.1.4 - undo integrity, the signed-in user and a second full code review

Two independent reviews of 1.1.3 (the 2026-12-04 audit and a second full code review), merged into one release. Every
fix has a regression test (Windows PowerShell 5.1 and PowerShell 7). Risk impact: nothing here changes what a tweak
sets; it changes how exactly WinWarden undoes it, reports it, where per-user settings go and how it protects its files.

### Undo and rollback
- **Undo only reports an item as restored when every step worked.** An item with a failed step stays in effect in
  History, drift checks and *Undo all*, is listed in the result (`StillApplied`) and in the log, and a second undo
  retries only the steps that failed (steps already restored are remembered, so an Exec `Revert` never runs twice).
  A rollback that cannot restore everything ends as *RollbackIncomplete* (not *RolledBack*) and stays undoable.
  *Undo all* continues with independent sessions and stops on a session it cannot read.
- **Restores are verified.** Registry restores read the value back and fail when it differs from the snapshot.
  Service, firewall rule, firewall group, firewall rule state and DNS restores no longer hide errors; a rule or
  network adapter that no longer exists is reported as "not reverted". DNS finds the adapter by its GUID.
- **An item whose steps all ran but whose change is not in effect** (blocked by a policy or another program) is
  reported as an error, never as applied.
- **A *Revert* that falls back to catalog defaults** reports `CompletedWithErrors` and a failure count when a step
  fails, so the CLI exits with 1. **New exit code `4`**: undo finished, but some changes stay on purpose (removed apps,
  or no safe default).
- **Undo without a snapshot never weakens security:** LSA protection, Memory integrity and SMB signing are left as
  they are (their Windows default depends on the build).
- **Snapshots and sessions are written atomically.** A truncated journal line is skipped; a damaged snapshot is
  reported instead of being treated as empty. Registry text that looks like a date is kept exactly (PowerShell 7),
  and sessions are ordered in UTC.
- **Random MAC address:** state read from the WLAN service's registry value instead of localized `netsh` text; Undo
  restores each Wi-Fi adapter to its own previous state and reports an adapter that is gone.
  **Process creation auditing:** read with `auditpol /backup` (same in every Windows language); Undo restores the
  previous success and failure flags. **Hibernation:** Undo puts `HibernateEnabled` back exactly and is verified.
  **Metered Wi-Fi:** Undo restores the network that was changed, even when another one is connected now, and nothing
  is changed when the current cost cannot be read.

### Per-user settings: always the signed-in user
- **Elevating with another administrator account** (a standard user approves UAC with an admin password): per-user
  tweaks now go to the hive of the user who owns Explorer in the session, not to the administrator. The same rule is
  shared by the Privacy Cleaner and the startup manager (`Get-WinWardenSignedInUser`), and Explorer is not restarted
  from the elevated process in that case.
- **Remoting / Fleet and services (session 0):** there is no signed-in user, so per-user items are skipped with a
  clear reason (use `-User <name>` or `-AllUsers`) instead of being applied to the remoting account.
- `-User <name>` also accepts the account name when it differs from the profile folder name.

### Files and permissions
- **Data and `bin` folders get a complete new permission list** (Administrators and SYSTEM only), checked after it
  is set. Junctions are never followed or trusted.
- **The shredder refuses files that have another hard link.** The cleaner skips paths that go through a junction and
  linked browser profiles, and ignores shell folders of another user that point outside that user's profile.
- **Self-update** installs the exact bytes it verified, downloads into the protected data folder, and never installs
  an older version.
- **Network repairs stop when the network backup fails**; the backup folder is private also without admin rights.
- **A risky repair needs a restore point first**; if it cannot be created, the repair does not run (`-NoRestorePoint`
  skips this on purpose).
- **Lockdown** creates and checks every allow rule before blocking outbound traffic; if one fails, nothing is blocked.
  It also allows Delivery Optimization (Windows Update downloads) and Defender by service.
- **Registry.pol (Local Group Policy):** a damaged file is never overwritten, only the touched values change, the
  file is replaced in one step, and with policy sync turned off an entry that no longer matches the registry is
  still removed (otherwise the next Group Policy refresh would put an undone value back).

### Verified on a real PC
`tests\Host\Invoke-HostCycle.ps1` (restore point first, isolated WinWarden data folder) ran detect, apply, detect,
undo and detect for every tweak on a Windows 11 26H2 (26300) Wi-Fi laptop: 114 of 114 run passed and the before/after
export of registry, services, tasks, firewall, DNS and the local Group Policy file was identical (the 11 items that
need a restart or are Advanced were run in a separate approved pass, applied and undone without the restart). Not run
on purpose: 9 (7 optional features, Copilot app removal, firewall on, which has no undo). Not applicable there: 8. *Disable Widgets*
was refused by that Windows build (as its warning says) and changed nothing. The first run found two problems, fixed
here: Metered Wi-Fi undo stored an explicit "Unrestricted" where Windows had no choice stored (the data usage value is
now captured and put back exactly); Network adapter power saving was offered on PCs where no adapter has the option
(now hidden there). Also fixed after review: undo of 1.1.3 sessions for MAC randomization and process auditing would
have failed forever (it now does what 1.1.3 did, and logs it).

### Per-user policies written by 1.0.0 are no longer lost (found with the restart test)
WinWarden 1.0.0 also wrote per-user policy values (`HKCU\Software\Policies`) into the local *User* Group Policy
file. 1.1.1 to 1.1.3 removed those entries whenever a tweak was applied again, and Group Policy deletes a value
whose entry disappears at its next refresh: the tweak was reported as applied but was silently undone (seen on a
real PC: Tailored experiences, Office telemetry, Bing search suggestions, Copilot and Click to Do, applied with 1.0.0,
lost after a 1.1.3 apply). Such a legacy entry now follows the registry and is removed only when the value is gone
(Undo/Revert); nothing new is ever added to the User file. Verified against real Group Policy with a probe value
(the entry, the value after `gpupdate /target:user /force`, and both after Undo). Tweaks already lost this way show
up in *Drift check*; apply them again once.

### Accuracy and interface
- **Wi-Fi status works in every Windows language**, also on PowerShell 7.
- **Security audit: SMB signing** reads the effective client and server settings (Windows 11 24H2).
- *Open logs folder* opens the folder in use. In the text menu, `0`, text or a very large number no longer runs the
  last repair or leaves the menu.
- The catalog loader rejects a registry value outside `\Policies\` without a `Default` (use `"Keep": true` when no
  value is safe).

## 1.1.3 - verified in a Hyper-V virtual machine

Everything the Sandbox cannot cover was run in a Hyper-V VM (Windows 11 Pro 26300, Secure Boot, vTPM), each phase
from a clean checkpoint: every tweak applied, detected and undone (129 of 132 passed after the fixes below, including
the optional-feature and Defender items; the other 3 need Wi-Fi or an NPU), every command-line option with its real effect checked, a graceful
restart in the middle (all tweaks kept, no drift, `-UndoAll` back to the exact starting state), the GUI on all 34
pages, every repair, and Fleet over WinRM. The fixes below come from that run.

### Fixes
- **Fleet: *Drift guard* always failed on the remote PC.** It copies WinWarden to `%ProgramData%\WinWarden\bin`, which
  is where Fleet runs it from, so the copy failed with "Cannot overwrite the item with itself" and every remote
  apply of the Balanced profile ended with one failed item and exit code 1. The copy is now skipped when WinWarden
  already runs from that folder.
- **Disk Cleanup hung for 30 minutes.** `cleanmgr /VERYLOWDISK` ends with a dialog that waits for a click, and it was
  started hidden. It now runs `cleanmgr /sagerun` with the categories the description lists (thumbnails, error
  reports, Delivery Optimization cache, setup/upgrade logs, memory dumps, shader cache); Downloads, the Recycle Bin
  and previous Windows installations are never cleaned, and the `StateFlags` values it sets are removed afterwards.
- **Invalid input exits with code 2**, as documented, with one plain error line: an unknown profile or item id, and a
  missing, damaged or empty config file used to print "Unhandled error" with a stack trace and exit with 1.
- **Remove PowerShell 2.0** showed "Unknown" on Windows builds that no longer ship the feature (24H2 and later) and
  was offered again in every profile. A missing optional feature now counts as removed for a "Disabled" target.

## 1.1.2 - verified in Windows Sandbox

Every catalog tweak was applied, detected and undone one by one in Windows Sandbox (Windows 11 26100, Windows
PowerShell 5.1), with the state of each action compared before and after; the fixes below come from that run, from
PSScriptAnalyzer and from the items left open by the 1.1.1 review.

Final Sandbox run: 121 of 132 tweaks passed (applied, detected as applied, undone, state identical to before). Not
covered there: 7 optional-feature items (DISM does not work in the Sandbox), the 2 Set-MpPreference Defender items
(Defender does not run there) and 2 Wi-Fi items (no Wi-Fi adapter). The suite passed as administrator (78 tests),
and the built script applied the Balanced profile (48 items, 0 failed) and `-UndoAll` brought every item back to its
previous status.

The GUI was then driven in the Sandbox with UI Automation: all 34 sidebar pages opened (each checked against the
highlighted entry) with no error message and no ERROR in WinWarden's log; *Preview Balanced profile* showed 48 items
and 125 changes, *Apply now* applied 48 items (score 15 -> 98, restart banner shown); after closing and reopening the
GUI, History > *Restore original state* undid the session and a CLI audit matched the one taken before the test
exactly. The GUI exited cleanly (code 0) both times.

### Fixes
- **PowerShell 7: changes were blocked.** The catalog hash depended on the culture sort order of the .NET runtime
  (`10-privacy.json` and `100-network.json` sort differently on Windows PowerShell 5.1 and PowerShell 7), so a build
  made with one failed Preflight's integrity check, which blocks every change, when run with the other. Resources are
  now listed and embedded in ordinal order; a test computes the hash of the built file on both editions.
- **Undo of services is exact.** `sc.exe` clears `DelayedAutostart`; services that ship with `DelayedAutostart=1`
  while Manual or Disabled (DiagTrack, WSearch) came back with 0. The captured value is now written back.
- **Undo of *Disable hibernation*** no longer fails on PCs where hibernation cannot be switched on again (virtual
  machines): the previous `HibernateEnabled` value is captured and written back, with a warning.
- **Defender settings** (*network protection*, *PUA*) are skipped with a clear reason when Microsoft Defender is not
  the active antivirus, instead of failing with error `0x800106ba`. *Set the current Wi-Fi as metered* is only offered
  on PCs with a Wi-Fi adapter.
- **Dashboard hint after Balanced.** With Balanced applied, the hint still said "'Preview Balanced profile' is a safe
  start" although the item left (*Disable telemetry services*, moderate risk) is not in Balanced. It now names the
  profile that covers what is left (Privacy), or the category pages when no profile does.
- **Security audit, antivirus checks** no longer guess "another antivirus is active" or show raw errors such as
  `0x800106ba` when Microsoft Defender is not running: they name the other antivirus registered with Windows Security
  Center, or say that Defender is not running and none is registered.
- A damaged `settings.json` that cannot be moved aside is reported as such (the log said it was saved when it was not).
- The firewall status page no longer reads every firewall rule for nothing; *Install apps* logs the end of winget's
  output when an install fails; failures to unload user hives or to save the score history are logged.

### Open items from the 1.1.1 review
- **Lockdown** preview lists the VPN software (adapters and services) and the running chat/meeting apps (Teams, Zoom,
  Slack, Discord...) it would cut off, as warnings to acknowledge. Nothing is allowed automatically.
- **Network backups:** `-Repair Net.RestoreBackup -Backup <name>` restores a chosen backup (the list is shown first;
  the newest is still the default, and the GUI says which one it restores). Names are matched exactly, never as paths.
- **Wi-Fi profiles** are restored with the scope they had (all users or one user) instead of always for all users.
  Backups now record it; older backups are restored as before.

### Tests and tooling
- `tests/Sandbox/`: runs the suite as administrator, every tweak (apply, detect, undo, state comparison), a CLI
  end-to-end run of the built script and a data-folder permission check inside Windows Sandbox. The script refuses to
  run outside the Sandbox.
- `tests/Sandbox/Start-SandboxTest.ps1 -Gui`: drives the GUI in Windows Sandbox (every page with a screenshot, every
  message box recorded, Balanced through Preview and Apply, History > Restore original state, CLI audits before and
  after compared).
- PSScriptAnalyzer: `PSScriptAnalyzerSettings.psd1` documents the excluded rules; CI now fails on any other finding
  (the two errors, hard-coded host names in the connectivity test, and the real warnings were fixed). The 1.1.1 CI
  analyzer job had been failing quietly because it was marked "continue on error".
- CI runs the full suite on PowerShell 7 too, and uses `actions/checkout@v5`.
- 4 new tests (77 in total).

## 1.1.1 - security and correctness fixes

From a full code review of 1.1.0. Upgrade recommended.

### Security
- **Data folder locked down.** `%ProgramData%\WinWarden` is now owned by Administrators and readable/writable only by
  Administrators and SYSTEM. Before, any standard user could add files and folders there (fake sessions, files in
  `bin\`, which scheduled tasks run elevated). On the first elevated start the folder is repaired and anything a
  standard user planted is deleted. Runs without elevation now use `%LOCALAPPDATA%\WinWarden` and never create the
  shared folder. `WinWarden_DATA` is ignored by elevated runs (tests only).
- **Undo never runs code from a snapshot file.** Snapshots keep data only; the code of `Exec` steps is looked up in
  the catalog again by item id. Sessions whose files are not owned by Administrators/SYSTEM are ignored. Ad-hoc
  changes can no longer contain `Exec` steps.
- **Shredder:** paths are resolved once (relative to the PowerShell location, as the shredder uses them) and the
  same absolute path is checked and deleted. Refused now: other users' profiles, `Users\Public`, `Users\Default`,
  `ProgramData` application folders and `ProgramData\Microsoft`, known profile folders, and any path that goes
  through a junction or symbolic link. Folders are shredded without ever following a link inside them.
- **Self-update:** `SHA256SUMS.txt` now lists `WinWarden.cmd` too and both files are verified; file names must match
  exactly (a line for `WinWarden.ps1.bak` no longer counts). Pre-release tags (`1.2.0-beta`) are understood.
  The README states plainly that this verifies integrity, not authenticity (releases are not signed).
- **Fleet:** the remote `bin` folder is locked like the local one, files are deleted before copying (an overwritten
  file keeps its owner) and their SHA-256 is checked on the remote PC before anything runs. Progress counts the
  de-duplicated computer list.
- **Lockdown** no longer allows `svchost.exe` as a whole (which let DiagTrack and other telemetry services out):
  only a list of core network/update/sign-in services is allowed. Allow rules carry a hash of the full path, so two
  programs with the same file name no longer share a rule.

### Undo and revert
- `Exec` steps can store the previous value (`Capture`) and their `Revert` puts it back: Defender network protection
  and PUA (including Audit mode), NetBIOS per adapter, firewall logging, Lockdown (outbound action per profile),
  metered Wi-Fi and the Ultimate Performance plan (previous plan re-activated, the added plan deleted).
- A step whose Apply failed is marked in the snapshot and is never "reverted".
- When the state before a change could not be read, Undo leaves it alone and says so instead of guessing.
- `Security.FirewallOn` is reported as "left in place" on Undo (on purpose) instead of "restored"; Revert messages
  report what actually happened.
- Undoing an older session that newer sessions changed the same settings in is refused unless confirmed (GUI) or
  `-Force` (CLI). *Undo all* still goes newest first.
- Drift checks and re-apply after Windows upgrades only consider items that were applied successfully.
- `-Revert` accepts ad-hoc ids (`Custom.*`) that only exist in a snapshot.
- Services: unknown start types are reported instead of written as empty; `DelayedAutostart` is cleared when the
  restored type is not "Automatic (delayed)". Optional features show "unknown (needs administrator)" in previews.

### Managed PCs and risk ratings
- New detection of domain-joined, Microsoft Entra ID-joined and MDM-enrolled PCs (Preflight shows it). On those PCs
  DNS provider changes and *Disable Remote Assistance* are skipped (new `"Requires": ["Unmanaged"]`).
- `Security.RemoteAssistance` is no longer recommended (it is part of no profile by default) and warns about IT support.
- *Fix time synchronization* follows the domain hierarchy on domain PCs and logs the configuration it replaces.
- *Flush DNS* only flushes; releasing/renewing DHCP is a separate Moderate repair (*Renew IP address*) with warnings.
- *Fix network discovery* is Moderate and warns about SSDP/UPnP; *Remove ghost adapters* takes a network backup first
  and logs the adapters it removes.
- Security audit: the Remote Desktop check passes when RDP is protected by NLA and its fix only adds NLA, so
  *Fix all* never switches Remote Desktop off. Disabled accounts are not counted as administrators. The score shows
  how many checks it is based on. Minimum password length is read with `secedit` (any Windows language).

### Repairs, policies, cleaner
- *Reset Windows Update* always restarts the services, and puts the first folder back if the second rename fails.
- *Disk Cleanup* reports a timeout instead of "finished"; *winget upgrade all* saves its full output to `Reports`.
- *Uninstall Edge* no longer deletes the Edge profile, removes the temporary `AllowUninstall` value and the stub folder.
- *Restore network settings backup* also restores DHCP and automatic DNS; network backups keep the 5 newest only.
- Restore points: the administrator's own `SystemRestorePointCreationFrequency` is put back instead of deleted.
- Local Group Policy: `gpt.ini` is merged (other tools' extensions and lines are kept) instead of rewritten, and
  per-user policies are no longer written to the machine-wide User policy file (which applied them to every account).
- Cleaner: works for the user at the keyboard when another administrator approved the elevation, and profile paths
  with an apostrophe no longer break it (paths are passed as data, not pasted into code).
- Hosts blocklist: Windows Update, Defender and sign-in hosts are never blocked, duplicates and names you already
  mapped are skipped, size is capped, and the SHA-256 of the downloaded list is recorded.

### Parsing and CLI
- Wi-Fi profiles and the metered-network state are read from XML / WinRT, the same in every Windows language.
- Hosts inspector flags lines without a host name; one shared suspicious-command rule (`iexplore.exe` no longer
  matches `iex`); WinWarden's own tasks are counted apart.
- *Program internet blocker* and the Firewall center use the same undoable rules; unblocking matches the exact path
  or rule name only (unblocking `code.exe` no longer removed the `vscode.exe` rule).
- Relative paths (`-Config`, `-Out`, `-Export`, `-Shred`...) are made absolute before the elevated relaunch, and list
  arguments keep commas inside paths.
- A damaged `settings.json` is kept as `settings.corrupt-*.json` instead of being overwritten with defaults.
- Firewall rule previews show the real action (allow/block).

### Tests and docs
- 24 new tests, mostly negative ones (planted snapshot code, failed steps, junctions, relative paths, apostrophes,
  damaged settings, gpt.ini merge, hash list tricks, managed PCs). GitHub Actions workflow on Windows PowerShell 5.1
  and PowerShell 7, with PSScriptAnalyzer (report only).
- README: accurate wording for undo coverage and the catalog/update hashes, the full list of network requests.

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