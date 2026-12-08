<#
.SYNOPSIS
    Runs INSIDE Windows Sandbox only: applies, detects and undoes every catalog tweak, one at a time, and
    checks that each one puts the machine back exactly as it was. Also runs the full test suite elevated,
    a CLI end-to-end run of the built script, and checks the data folder permissions.

.DESCRIPTION
    Started by tests\Sandbox\Start-SandboxTest.ps1 through the .wsb LogonCommand. It refuses to run anywhere
    else: it really changes system settings.

    For every Tweak item:
      1. Detect (status) and capture the state of every action (Get-...State).
      2. Apply it (Invoke-WinWardenApply, no restore point: the Sandbox has no System Restore).
      3. Detect again: it should be Applied.
      4. Undo the session (Undo-WinWardenSession).
      5. Detect again and capture the state again: it must equal step 1.

    Results: <Out>\tweaks.jsonl (one line per item, written as it goes), <Out>\*.txt / *.json, <Out>\done.json.
#>
param(
    [string]$Repo = 'C:\WWsrc',
    [string]$Out = 'C:\WWout',
    [string[]]$Only,            # optional: test only these ids
    [switch]$NoShutdown         # keep the Sandbox open at the end
)
$ErrorActionPreference = 'Stop'
if ($env:USERNAME -ne 'WDAGUtilityAccount' -or -not (Test-Path 'C:\Users\WDAGUtilityAccount')) {
    throw 'Refusing to run: this script changes system settings and only runs inside Windows Sandbox.'
}
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })   # -File passes a list as one string
Start-Transcript -LiteralPath (Join-Path $Out 'transcript.txt') -Force | Out-Null
function Write-Phase([string]$Name) { Set-Content -LiteralPath (Join-Path $Out 'phase.txt') -Value "$((Get-Date).ToString('HH:mm:ss')) $Name"; Write-Host "== $Name" }
$t0 = Get-Date

# Work on a writable copy (the repo is mapped read-only).
Write-Phase 'copy'
$work = 'C:\WW'
& robocopy.exe $Repo $work /E /XD .git dist /NFL /NDL /NJH /NJS /NP | Out-Null
$ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$os = Get-CimInstance Win32_OperatingSystem
[pscustomobject]@{
    Started = $t0.ToString('o'); User = $env:USERNAME; IsAdmin = $isAdmin
    OS = $os.Caption; Build = $os.BuildNumber; Version = $os.Version; PSVersion = "$($PSVersionTable.PSVersion)"
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'env.json')
if (-not $isAdmin) { Set-Content (Join-Path $Out 'done.json') '{"Error":"not elevated"}'; Stop-Transcript | Out-Null; return }

# 1) Full test suite, elevated (covers the administrator-only tests).
Write-Phase 'test-suite'
$o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'tests\Test-WinWarden.ps1') 2>&1
$suiteExit = $LASTEXITCODE
($o | ForEach-Object { "$_" }) + "EXIT $suiteExit" | Set-Content -LiteralPath (Join-Path $Out 'suite.txt') -Encoding UTF8

# 2) Build the single-file script and run the CLI end to end (Balanced profile: apply, audit, undo all).
Write-Phase 'build'
$o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'build\Build.ps1') 2>&1
$buildExit = $LASTEXITCODE
$dist = Join-Path $work 'dist\WinWarden.ps1'
function Invoke-Cli([string[]]$Arguments) {
    $o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $dist @Arguments 2>&1
    return [pscustomobject]@{ Args = ($Arguments -join ' '); Exit = $LASTEXITCODE; Output = (($o | ForEach-Object { "$_" }) -join "`n") }
}
function Get-AuditMap {
    $r = Invoke-Cli @('-Audit', '-Json')
    $line = $r.Output -split "`n" | Where-Object { $_ -match '^\s*\{.*"Items"' } | Select-Object -Last 1
    if (-not $line) { throw "-Audit -Json gave no JSON (exit $($r.Exit)): $($r.Output)" }
    $m = @{}; foreach ($i in @(($line | ConvertFrom-Json).Items)) { $m[$i.Id] = $i.Status }
    return $m
}
Write-Phase 'cli'
$cli = New-Object System.Collections.Generic.List[object]
$cli.Add([pscustomobject]@{ Args = 'build'; Exit = $buildExit; Output = (($o | ForEach-Object { "$_" }) -join "`n") })
$audit0 = $null; $audit1 = $null; $audit2 = $null
try {
    $audit0 = Get-AuditMap
    $cli.Add((Invoke-Cli @('-Profile', 'Balanced', '-Silent', '-NoRestorePoint')))
    $audit1 = Get-AuditMap
    $cli.Add((Invoke-Cli @('-UndoAll', '-Silent')))
    $audit2 = Get-AuditMap
} catch { $cli.Add([pscustomobject]@{ Args = 'audit'; Exit = -1; Output = "$($_.Exception.Message)" }) }
$changedAfterUndo = @()
if ($audit0 -and $audit2) { $changedAfterUndo = @($audit0.Keys | Where-Object { $audit0[$_] -ne $audit2[$_] } | ForEach-Object { [pscustomobject]@{ Id = $_; Before = $audit0[$_]; AfterUndo = $audit2[$_] } }) }
$appliedByProfile = if ($audit0 -and $audit1) { @($audit1.Keys | Where-Object { $audit1[$_] -eq 'Applied' -and $audit0[$_] -ne 'Applied' }).Count } else { $null }
[pscustomobject]@{ Runs = $cli.ToArray(); NewlyAppliedByBalanced = $appliedByProfile; DifferentAfterUndoAll = $changedAfterUndo } |
    ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $Out 'cli.json') -Encoding UTF8

# 3) Data folder permissions after elevated runs.
Write-Phase 'acl'
$data = Join-Path $env:ProgramData 'WinWarden'
(& icacls.exe $data 2>&1 | ForEach-Object { "$_" }) + '' + (& icacls.exe (Join-Path $data 'Sessions') 2>&1 | ForEach-Object { "$_" }) |
    Set-Content -LiteralPath (Join-Path $Out 'acl.txt') -Encoding UTF8

# 4) Every tweak: detect -> apply -> detect -> undo -> detect, with a state comparison.
Write-Phase 'tweaks'
$script:WinWardenRoot = Join-Path $work 'src'
foreach ($f in 'Core\Common.ps1', 'Core\Logging.ps1', 'Core\Catalog.ps1', 'Core\UserHive.ps1', 'Core\StateStore.ps1', 'Core\Preflight.ps1', 'Core\Report.ps1', 'Core\Engine.ps1', 'Core\Policy.ps1',
    'Actions\Registry.ps1', 'Actions\System.ps1', 'Actions\Network.ps1', 'Actions\Exec.ps1', 'Actions\File.ps1', 'Actions\Dispatch.ps1',
    'Modules\Automation.ps1', 'Modules\Repairs.ps1', 'Modules\Tools.ps1', 'Modules\Apps.ps1', 'Modules\Managers.ps1',
    'Modules\Monitor.ps1', 'Modules\SecurityAudit.ps1', 'Modules\Cleaner.ps1', 'Modules\FirewallCenter.ps1', 'Modules\Update.ps1', 'Modules\Fleet.ps1', 'Modules\Benchmark.ps1', 'UI\Cli.ps1') { . (Join-Path $script:WinWardenRoot $f) }
$script:WinWardenConsole = $false
$ErrorActionPreference = 'Continue'
# The Sandbox has no Chrome/Firefox/Brave: register their App Paths (here only) so the browser policy tweaks are
# offered and their registry policies can be applied, detected and undone. The browsers themselves are not tested.
foreach ($exe in 'chrome.exe', 'firefox.exe', 'brave.exe') {
    $k = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe"
    if (-not (Test-Path $k)) { New-Item $k -Force | Out-Null; Set-ItemProperty $k -Name '(default)' -Value "C:\FakeBrowser\$exe" }
}
$cat = Import-WinWardenCatalog
# The Sandbox reports a battery (it is seen as a laptop): test the desktop-only items anyway.
foreach ($i in @($cat.Items | Where-Object { -not $_.Supported -and $_.UnsupportedReason -like 'Not recommended on laptops*' })) { $i.Supported = $true }
$targets = Get-WinWardenUserTargets -Target Current
$jsonl = Join-Path $Out 'tweaks.jsonl'
if (Test-Path $jsonl) { Remove-Item $jsonl -Force }

function Get-ItemStates($Item) {
    $i = 0
    foreach ($a in @($Item.Actions)) {
        foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $targets) {
            $s = try { Invoke-WinWardenActionVerb -Verb State -Action $a -UserRoot $root } catch { "ERROR: $($_.Exception.Message)" }
            [pscustomobject]@{ Index = $i; Type = $a.Type; State = ($s | ConvertTo-Json -Depth 8 -Compress) }
        }
        $i++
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
        StateRestored = $null; StateDiff = @(); Seconds = 0; Verdict = $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not $it.Supported) { $row.Verdict = 'NotTestable'; continue }
        $row.Before = Get-Status $it
        $s0 = @(Get-ItemStates $it)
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
        $row.StateRestored = ($diff.Count -eq 0); $row.StateDiff = $diff
        $row.Verdict =
            if (-not $r) { 'ApplyFailed' }
            elseif ($row.ApplyError) { 'ApplyError' }
            elseif ($row.AfterApply -notin 'Applied') { 'NotDetectedAfterApply' }
            elseif ($row.UndoError -or $row.UndoStatus -notmatch '^Completed') { 'UndoFailed' }
            elseif (-not $row.StateRestored) { 'NotRestored' }
            elseif ($row.AfterUndo -ne $row.Before) { 'StatusDiffersAfterUndo' }
            else { 'Pass' }
    } catch { $row.Verdict = 'HarnessError'; $row.ApplyError = "$($_.Exception.Message)" }
    finally {
        $row.Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
        Add-Content -LiteralPath $jsonl -Value (([pscustomobject]$row) | ConvertTo-Json -Depth 6 -Compress) -Encoding UTF8
    }
}

$rows = @(Get-Content -LiteralPath $jsonl -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json })
[pscustomobject]@{
    Finished = (Get-Date).ToString('o'); Minutes = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
    SuiteExit = $suiteExit; BuildExit = $buildExit
    Tweaks = $rows.Count; Verdicts = ($rows | Group-Object Verdict | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Out 'done.json') -Encoding UTF8
Write-Phase 'done'
Stop-Transcript | Out-Null
if (-not $NoShutdown) { & shutdown.exe /s /t 15 /c 'WinWarden sandbox test finished' }
