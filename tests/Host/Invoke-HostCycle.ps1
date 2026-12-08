<#
.SYNOPSIS
    Runs the full verification cycle (detect -> apply -> detect -> undo -> detect) for every catalog tweak on THIS
    PC, the release gate of CLAUDE.md section 5. It really changes system settings, one item at a time.

.DESCRIPTION
    Safety, in this order (each step stops the run when it fails):
      1. Refuses to run without -IUnderstandThisChangesThisPC, without elevation, or with -Out inside the repository
         (results hold machine-specific data and must never be committed).
      2. Creates a System Restore point and verifies it is listed, before anything is changed.
      3. Exports the current state (policy and Explorer registry keys, services, scheduled tasks) to -Out, so every
         value can be put back by hand even if WinWarden's own undo failed.
    Then:
      4. Runs the self-contained test suite elevated (PowerShell 5.1), which also builds and runs the single-file
         script in a temporary folder.
      5. For every Tweak that is supported here: captures the state of each action, applies it (in an isolated data
         folder: the PC's own WinWarden sessions are never read or undone), detects, undoes, detects, and compares
         the states. Explorer is not restarted (the registry state is what is checked).
      6. Exports the same state again and reports every difference with step 3.

    Not run without explicit approval (-Include): items that remove apps, change optional features, need a restart,
    cannot be undone (NoRevert) or are Advanced. They are listed as NeedsApproval.

    Results in -Out: restorepoint.json, before\*, after\*, suite.txt, tweaks.jsonl, drift.json, done.json.
#>
param(
    [Parameter(Mandatory)][string]$Out,
    [string[]]$Only,                     # test only these ids
    [string[]]$Include,                  # ids approved by the user although they are excluded by default
    [switch]$IUnderstandThisChangesThisPC
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$Out = [IO.Path]::GetFullPath($Out)
if (-not $IUnderstandThisChangesThisPC) { throw 'Refusing to run: this changes system settings on this PC. Pass -IUnderstandThisChangesThisPC.' }
if ($Out.StartsWith($repo, [StringComparison]::OrdinalIgnoreCase)) { throw "Refusing to write results inside the repository ($repo): they hold machine-specific data." }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Refusing to run: needs an elevated PowerShell.' }
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$Include = @($Include | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Start-Transcript -LiteralPath (Join-Path $Out 'transcript.txt') -Force | Out-Null
function Write-Phase([string]$Name) { Set-Content -LiteralPath (Join-Path $Out 'phase.txt') -Value "$((Get-Date).ToString('HH:mm:ss')) $Name"; Write-Host "== $Name" }
function Stop-Run([string]$Why) {
    [pscustomobject]@{ Error = $Why; Finished = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'done.json') -Encoding UTF8
    Write-Phase "stopped: $Why"; Stop-Transcript | Out-Null; exit 2
}
$t0 = Get-Date
$ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

# WinWarden runs in test mode with its own data folder: sessions, logs and backups of this run stay in -Out.
$script:WinWardenTestMode = $true
$env:WinWarden_DATA = Join-Path $Out 'data'
$src = Join-Path $repo 'src'
$script:WinWardenRoot = $src
foreach ($f in 'Core\Common.ps1', 'Core\Logging.ps1', 'Core\Catalog.ps1', 'Core\UserHive.ps1', 'Core\StateStore.ps1', 'Core\Preflight.ps1', 'Core\Report.ps1', 'Core\Engine.ps1', 'Core\Policy.ps1',
    'Actions\Registry.ps1', 'Actions\System.ps1', 'Actions\Network.ps1', 'Actions\Exec.ps1', 'Actions\File.ps1', 'Actions\Dispatch.ps1',
    'Modules\Automation.ps1', 'Modules\Repairs.ps1', 'Modules\Tools.ps1', 'Modules\Apps.ps1', 'Modules\Managers.ps1',
    'Modules\Monitor.ps1', 'Modules\SecurityAudit.ps1', 'Modules\Cleaner.ps1', 'Modules\FirewallCenter.ps1', 'Modules\Update.ps1', 'Modules\Fleet.ps1', 'Modules\Benchmark.ps1', 'UI\Cli.ps1') { . (Join-Path $src $f) }
$script:WinWardenConsole = $false

# 1) Restore point first, verified by reading the list back.
Write-Phase 'restore-point'
$desc = 'WinWarden host test - before changes ' + $t0.ToString('yyyy-MM-dd HH:mm')
if (-not (New-WinWardenRestorePoint -Description $desc)) { Stop-Run 'the restore point could not be created' }
$rp = @(); $listErr = $null
for ($try = 1; $try -le 5 -and -not $rp.Count; $try++) {
    try {
        $all = @(Get-CimInstance -Namespace root/default -ClassName SystemRestore -ErrorAction Stop)
        $rp = @($all | Where-Object { $_.Description -eq $desc } | Sort-Object SequenceNumber)
        Write-Host "restore point check $try : $($all.Count) listed, $($rp.Count) match"
    } catch { $listErr = $_.Exception.Message; Write-Host "restore point check $try failed: $listErr" }
    if (-not $rp.Count) { Start-Sleep -Seconds 3 }
}
if (-not $rp.Count) { Stop-Run "the restore point is not listed after creation ($listErr)" }
$rp[-1] | Select-Object SequenceNumber, Description, CreationTime | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'restorepoint.json') -Encoding UTF8

# 2) State before any change, for manual recovery and for the final comparison.
$keys = @('HKLM\SOFTWARE\Policies', 'HKCU\Software\Policies', 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies',
    'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies', 'HKCU\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager',
    'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced', 'HKCU\Software\Microsoft\Windows\CurrentVersion\Search',
    'HKCU\Control Panel\Mouse', 'HKCU\Control Panel\Accessibility\StickyKeys', 'HKLM\SYSTEM\CurrentControlSet\Control\Lsa',
    'HKLM\SYSTEM\CurrentControlSet\Control\DeviceGuard', 'HKLM\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters',
    'HKLM\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters',
    # Areas changed by Exec steps, whose own State (Test + Capture) does not show every side effect:
    'HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}',
    'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces', 'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip6\Parameters',
    'HKLM\SYSTEM\CurrentControlSet\Services\NetBT\Parameters', 'HKLM\SYSTEM\CurrentControlSet\Services\iphlpsvc',
    'HKLM\SYSTEM\CurrentControlSet\Control\Power', 'HKLM\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\StandardProfile',
    'HKLM\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\PublicProfile',
    'HKLM\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\DomainProfile',
    'HKLM\SOFTWARE\Microsoft\DusmSvc', 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager',
    'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree',
    'HKLM\SOFTWARE\Microsoft\Windows Defender\Windows Defender Exploit Guard', 'HKCU\Software\Classes\CLSID\{86ca1aa0-34aa-4e8b-a509-50c905bae2a2}')
function Export-State([string]$Dir) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $i = 0
    foreach ($k in $keys) {
        $i++
        # Test-Path, not 'reg.exe query': under ErrorAction Stop, Windows PowerShell turns reg.exe's "not found" on
        # stderr into a terminating error even when it is redirected.
        if (-not (Test-Path -LiteralPath ('Registry::' + ($k -replace '^HKLM\\', 'HKEY_LOCAL_MACHINE\' -replace '^HKCU\\', 'HKEY_CURRENT_USER\')))) { continue }   # not here: nothing to export
        & reg.exe export $k (Join-Path $Dir ("{0:D2}.reg" -f $i)) /y *> $null
        if ($LASTEXITCODE -ne 0) { throw "reg export $k failed (exit $LASTEXITCODE)" }
    }
    Get-CimInstance Win32_Service | Sort-Object Name | Select-Object Name, StartMode, DelayedAutoStart |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'services.json') -Encoding UTF8
    Get-ScheduledTask | Sort-Object TaskPath, TaskName | Select-Object TaskPath, TaskName, @{ n = 'State'; e = { if ([string]$_.State -eq 'Disabled') { 'Disabled' } else { 'Enabled' } } } |
        ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'tasks.json') -Encoding UTF8
    Get-NetFirewallProfile | Select-Object Name, Enabled, DefaultOutboundAction, LogBlocked | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'firewall.json') -Encoding UTF8
    Get-DnsClientServerAddress | Sort-Object InterfaceAlias, AddressFamily | Select-Object InterfaceAlias, AddressFamily, ServerAddresses | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Dir 'dns.json') -Encoding UTF8
}
Write-Phase 'export-before'
try { Export-State (Join-Path $Out 'before') } catch { Stop-Run "state export failed: $($_.Exception.Message)" }

# 3) Test suite elevated, build, read-only CLI audit.
Write-Phase 'test-suite'
$o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tests\Test-WinWarden.ps1') 2>&1
$suiteExit = $LASTEXITCODE
($o | ForEach-Object { "$_" }) + "EXIT $suiteExit" | Set-Content -LiteralPath (Join-Path $Out 'suite.txt') -Encoding UTF8
# The suite builds the single-file script into its own temp folder and runs it. The built CLI is not run here:
# elevated it would use the PC's real %ProgramData%\WinWarden (WinWarden_DATA is ignored by elevated runs).

# 4) Every tweak.
Write-Phase 'tweaks'
$ErrorActionPreference = 'Stop'   # as in WinWarden.ps1 (CLI) and the GUI job runspace
Set-Item function:script:Restart-WinWardenExplorer { Write-WinWardenLog -Component 'HostTest' -Message 'Explorer restart skipped by the host test.' }
$cat = Import-WinWardenCatalog
$targets = Get-WinWardenUserTargets -Target Current
$jsonl = Join-Path $Out 'tweaks.jsonl'
if (Test-Path $jsonl) { Remove-Item $jsonl -Force }
function Get-ApprovalReason($Item) {
    $types = @($Item.Actions.Type)
    if ($types -contains 'AppxRemove') { return 'removes apps (cannot be undone)' }
    if ($types -contains 'Feature') { return 'changes Windows optional features' }
    if ($Item.RequiresReboot) { return 'needs a restart' }
    if (@($Item.Actions | Where-Object { $_.NoRevert }).Count) { return 'cannot be undone (NoRevert)' }
    if ($Item.Risk -eq 'Advanced') { return 'Advanced risk' }
    return $null
}
function Get-ItemStates($Item) {
    $i = 0
    foreach ($a in @($Item.Actions)) {
        foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $targets) {
            $s = try { Invoke-WinWardenActionVerb -Verb State -Action $a -UserRoot $root } catch { "ERROR: $($_.Exception.Message)" }
            # Running is compared separately: services that start on demand change it on their own.
            $run = $null
            if ($a.Type -eq 'Service' -and $s -isnot [string]) { $run = $s.Running; $s = $s | Select-Object * -ExcludeProperty Running }
            [pscustomobject]@{ Index = $i; Type = $a.Type; State = ($s | ConvertTo-Json -Depth 8 -Compress); Running = $run }
        }
        $i++
    }
}
function Get-Flat {
    <# Every value under the exported keys as "key | name = value" lines, read in-process (fast enough per item). #>
    foreach ($k in $keys) {
        $root = 'Registry::' + ($k -replace '^HKLM\\', 'HKEY_LOCAL_MACHINE\' -replace '^HKCU\\', 'HKEY_CURRENT_USER\')
        if (-not (Test-Path -LiteralPath $root)) { "(missing) $k"; continue }
        foreach ($key in @(Get-Item -LiteralPath $root) + @(Get-ChildItem -LiteralPath $root -Recurse -ErrorAction SilentlyContinue)) {   # unreadable subkeys are skipped on both sides
            "KEY $($key.Name)"
            foreach ($n in $key.GetValueNames()) {
                if ($n -match '^(LeaseObtainedTime|LeaseTerminatesTime|T1|T2|DhcpIPAddress.*|DhcpSubnetMask.*|DhcpDefaultGateway|DhcpNameServer|DhcpDomain|DhcpServer)$') { continue }   # DHCP lease data changes by itself
                $v = $key.GetValue($n, $null, 'DoNotExpandEnvironmentNames')
                if ($v -is [byte[]]) { $v = [BitConverter]::ToString($v) } elseif ($v -is [array]) { $v = $v -join ';' }
                "$($key.Name) | $n = $v"
            }
        }
    }
}
function Get-Status($Item) { try { Get-WinWardenItemStatus -Item $Item -Targets $targets } catch { "ERROR: $($_.Exception.Message)" } }
$tweaks = @($cat.Items | Where-Object { $_.Kind -eq 'Tweak' -and (-not $Only -or $_.Id -in $Only) })
$n = 0
foreach ($it in $tweaks) {
    $n++
    Set-Content -LiteralPath (Join-Path $Out 'phase.txt') -Value "$((Get-Date).ToString('HH:mm:ss')) tweaks $n/$($tweaks.Count) $($it.Id)"
    $row = [ordered]@{ Id = $it.Id; Risk = $it.Risk; Types = ((@($it.Actions).Type | Select-Object -Unique) -join ','); Supported = [bool]$it.Supported; Reason = $it.UnsupportedReason
        Before = $null; ApplyStatus = $null; ApplyError = $null; AfterApply = $null; UndoStatus = $null; UndoError = $null; AfterUndo = $null
        StateRestored = $null; StateDiff = @(); RunningDiff = @(); SideEffects = @(); Seconds = 0; Verdict = $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $it.Supported) { $row.Verdict = 'NotTestable'; continue }
        $why = Get-ApprovalReason $it
        if ($why -and $it.Id -notin $Include) { $row.Verdict = 'NeedsApproval'; $row.Reason = $why; continue }
        $row.Before = Get-Status $it
        $s0 = @(Get-ItemStates $it)
        $plain = -not @(@($it.Actions).Type | Where-Object { $_ -ne 'Registry' }).Count
        $flat0 = if ($plain) { $null } else { @(Get-Flat) }
        Add-Content -LiteralPath (Join-Path $Out 'states-before.jsonl') -Value ([pscustomobject]@{ Id = $it.Id; States = $s0 } | ConvertTo-Json -Depth 6 -Compress) -Encoding UTF8
        $r = $null
        try { $r = Invoke-WinWardenApply -Id $it.Id -NoRestorePoint } catch { $row.ApplyError = $_.Exception.Message }
        if ($r) { $row.ApplyStatus = $r.Status; $row.ApplyError = (@($r.Summary.Results | Where-Object { $_.Error }).Error -join ' | ') }
        $row.AfterApply = Get-Status $it
        if ($r -and $r.SessionId) {
            try {
                $u = Undo-WinWardenSession -SessionId $r.SessionId -Force
                $row.UndoStatus = if ($u) { "$($u.Status) restored=$($u.Restored) failed=$($u.Failed) kept=$($u.NotReverted)" } else { 'nothing to undo' }
            } catch { $row.UndoError = $_.Exception.Message }
        }
        $row.AfterUndo = Get-Status $it
        $s2 = @(Get-ItemStates $it)
        $diff = @(for ($k = 0; $k -lt [Math]::Max($s0.Count, $s2.Count); $k++) {
            if ($s0[$k].State -ne $s2[$k].State) { [pscustomobject]@{ Action = $k; Type = $s0[$k].Type; Before = $s0[$k].State; After = $s2[$k].State } }
        })
        $row.RunningDiff = @(for ($k = 0; $k -lt [Math]::Min($s0.Count, $s2.Count); $k++) {
            if ($s0[$k].Type -eq 'Service' -and $s0[$k].Running -ne $s2[$k].Running) { [pscustomobject]@{ Action = $k; Before = $s0[$k].Running; After = $s2[$k].Running } }
        })
        $row.StateRestored = ($diff.Count -eq 0); $row.StateDiff = $diff
        if ($flat0) { $row.SideEffects = @(Compare-Object $flat0 @(Get-Flat) | ForEach-Object { "$(if ($_.SideIndicator -eq '<=') { 'BEFORE' } else { 'AFTER ' }) $($_.InputObject)" }) }
        $row.Verdict =
            if (-not $r) { 'ApplyFailed' }
            elseif ($row.ApplyError) { 'ApplyError' }
            elseif ($row.AfterApply -notin 'Applied') { 'NotDetectedAfterApply' }
            elseif ($row.UndoError -or $row.UndoStatus -notmatch '^Completed restored=\d+ failed=0') { 'UndoFailed' }
            elseif (-not $row.StateRestored) { 'NotRestored' }
            elseif ($row.AfterUndo -ne $row.Before) { 'StatusDiffersAfterUndo' }
            elseif (@($row.SideEffects).Count) { 'SideEffectLeft' }
            else { 'Pass' }
    } catch { $row.Verdict = 'HarnessError'; $row.ApplyError = "$($_.Exception.Message)" }
    finally {
        $row.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Add-Content -LiteralPath $jsonl -Value (([pscustomobject]$row) | ConvertTo-Json -Depth 6 -Compress) -Encoding UTF8
    }
}

# 5) State after the run, compared with the state before it.
Write-Phase 'export-after'
$ErrorActionPreference = 'Stop'
Export-State (Join-Path $Out 'after')
$drift = foreach ($f in Get-ChildItem (Join-Path $Out 'before') -File) {
    $b = Get-Content -LiteralPath $f.FullName; $aPath = Join-Path (Join-Path $Out 'after') $f.Name
    if (-not (Test-Path $aPath)) { [pscustomobject]@{ File = $f.Name; Change = 'missing after the run' }; continue }
    foreach ($d in @(Compare-Object $b (Get-Content -LiteralPath $aPath))) { [pscustomobject]@{ File = $f.Name; Side = $(if ($d.SideIndicator -eq '<=') { 'before' } else { 'after' }); Line = [string]$d.InputObject } }
}
ConvertTo-Json -InputObject @($drift) -Depth 4 | Set-Content -LiteralPath (Join-Path $Out 'drift.json') -Encoding UTF8

$rows = @(Get-Content -LiteralPath $jsonl -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json })
[pscustomobject]@{
    Finished = (Get-Date).ToString('o'); Minutes = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
    RestorePoint = $rp[-1].SequenceNumber; SuiteExit = $suiteExit
    Tweaks = $rows.Count; Verdicts = ($rows | Group-Object Verdict | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
    DriftLines = @($drift).Count
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'done.json') -Encoding UTF8
Write-Phase 'done'
Stop-Transcript | Out-Null
