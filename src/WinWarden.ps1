<#
.SYNOPSIS
    WinWarden - privacy, debloat, hardening, network and maintenance toolkit
    for Windows 11 (and Windows 10 22H2) with snapshot-based undo.

.DESCRIPTION
    Without parameters the graphical interface opens. See -Help for the command line.
    Every change is preceded by a restore point and a snapshot of the exact previous state, so any
    session can be undone with -Undo -Session <id> or from the History page.

.EXAMPLE
    .\WinWarden.ps1 -Profile Balanced -DryRun
.EXAMPLE
    .\WinWarden.ps1 -Config .\my.json -Silent
.EXAMPLE
    .\WinWarden.ps1 -Undo -Session 20261202-101500-ab12
#>
[CmdletBinding()]
param(
    [switch]$GUI,
    [switch]$TUI,
    [switch]$Help,
    [switch]$List,
    [switch]$Audit,
    [switch]$Sessions,
    [string]$Category,
    [Alias('Profile')][string]$ProfileName,
    [string]$Config,
    [string[]]$Apply,
    [string[]]$Revert,
    [switch]$Undo,
    [string]$Session,
    [string]$Repair,
    [string]$Backup,         # -Repair Net.RestoreBackup: name of the network backup to restore (default: the newest)
    [string]$Tool,
    [string]$Out,
    [string]$Export,
    [string]$BlockApp,
    [string]$UnblockApp,
    [switch]$DryRun,
    [switch]$Silent,
    [switch]$AcceptRisk,
    [string]$User,
    [switch]$AllUsers,
    [switch]$DefaultProfile,
    [switch]$NoRestorePoint,
    [switch]$RollbackOnError,
    [switch]$ReapplyIfUpgraded,
    [switch]$UndoAll,
    [switch]$Force,          # -Undo / -Revert: restore an older snapshot even when newer sessions changed the same settings
    [switch]$DriftCheck,
    [switch]$Fix,
    [switch]$Notify,
    [switch]$Monitor,
    [int]$Seconds = 60,
    [switch]$SecurityAudit,
    [switch]$Json,
    [string[]]$Clean,
    [string[]]$Shred,
    [switch]$CheckUpdate,
    [switch]$Update,
    [switch]$Fleet,
    [string[]]$Computers,
    [switch]$Benchmark,
    [string]$Label,
    [string[]]$BenchmarkCompare,
    [string]$AllowApp,
    [switch]$NoElevate,      # internal / testing: never relaunch elevated
    [switch]$PauseAtEnd      # internal: keep the elevated console open so the user can read the result
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

#region WinWarden-LOAD  (build\Build.ps1 replaces this region with the inlined sources)
$script:WinWardenRoot = $PSScriptRoot
foreach ($f in @(
        'Core\Common.ps1', 'Core\Logging.ps1', 'Core\Catalog.ps1', 'Core\UserHive.ps1', 'Core\StateStore.ps1',
        'Core\Preflight.ps1', 'Core\Report.ps1', 'Core\Engine.ps1', 'Core\Policy.ps1',
        'Actions\Registry.ps1', 'Actions\System.ps1', 'Actions\Network.ps1', 'Actions\Exec.ps1', 'Actions\File.ps1', 'Actions\Dispatch.ps1',
        'Modules\Automation.ps1', 'Modules\Repairs.ps1', 'Modules\Tools.ps1', 'Modules\Apps.ps1', 'Modules\Managers.ps1',
        'Modules\Monitor.ps1', 'Modules\SecurityAudit.ps1', 'Modules\Cleaner.ps1', 'Modules\FirewallCenter.ps1', 'Modules\Update.ps1', 'Modules\Fleet.ps1', 'Modules\Benchmark.ps1',
        'UI\Cli.ps1', 'UI\Tui.ps1', 'UI\Gui.ps1', 'UI\GuiInsight.ps1')) {
    . (Join-Path $PSScriptRoot $f)
}
#endregion WinWarden-LOAD

function Format-WinWardenElevatedArg([string]$Value) {
    # Win32 command-line escaping (backslashes before quotes are doubled).
    $e = $Value -replace '(\\*)"', '$1$1\"'
    $e = $e -replace '(\\+)$', '$1$1'
    return '"' + $e + '"'
}

function Start-WinWardenElevated {
    <# Relaunches this script elevated with the same parameters. Returns the child's exit code (CLI) or 0 (GUI). #>
    param([hashtable]$Bound, [bool]$Wait)
    $exe = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass')
    if (-not $Wait) { $argList += '-STA' }
    $argList += @('-File', (Format-WinWardenElevatedArg $PSCommandPath))
    foreach ($k in $Bound.Keys) {
        $v = $Bound[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v.IsPresent) { $argList += "-$k" } }
        # '|' cannot appear in a file name or an id, so list items that contain commas survive the trip.
        elseif ($v -is [array]) { $argList += "-$k"; $argList += (Format-WinWardenElevatedArg ($v -join '|')) }
        else { $argList += "-$k"; $argList += (Format-WinWardenElevatedArg ([string]$v)) }
    }
    if ($Wait -and -not $Bound.ContainsKey('Silent')) { $argList += '-PauseAtEnd' }
    try {
        $p = Start-Process -FilePath $exe -ArgumentList $argList -Verb RunAs -PassThru -Wait:$Wait -ErrorAction Stop
        if ($Wait) { return $p.ExitCode }
        return 0
    } catch {
        Write-Host "WinWarden needs administrator rights: $($_.Exception.Message)" -ForegroundColor Red
        return 2
    }
}

#region Main
$bound = @{}; foreach ($k in $PSBoundParameters.Keys) { $bound[$k] = $PSBoundParameters[$k] }
# Relative paths are made absolute here, against the folder the command was typed in: an elevated
# relaunch (Start-Process -Verb RunAs) starts in System32, where they would point somewhere else.
$abs = { param($p) if ([string]::IsNullOrWhiteSpace($p)) { $p } else { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) } }
foreach ($k in 'Config', 'Out', 'Export', 'BlockApp', 'AllowApp') { if ($bound.ContainsKey($k)) { $bound[$k] = & $abs $bound[$k] } }
if ($bound.ContainsKey('UnblockApp') -and $bound['UnblockApp'] -match '[\\/:]') { $bound['UnblockApp'] = & $abs $bound['UnblockApp'] }
if ($bound.ContainsKey('Shred')) { $bound['Shred'] = [string[]]@(Split-WinWardenListArg -Values $bound['Shred'] -Paths | ForEach-Object { & $abs $_ }) }
$P = @{}; foreach ($k in $bound.Keys) { $v = $bound[$k]; if ($v -is [System.Management.Automation.SwitchParameter]) { $P[$k] = $v.IsPresent } else { $P[$k] = $v } }

$cliKeys = @($P.Keys | Where-Object { $_ -notin 'GUI', 'NoElevate', 'PauseAtEnd', 'Verbose', 'Debug', 'ErrorAction' })
$wantGui = $GUI -or (-not $TUI -and $cliKeys.Count -eq 0)
$exitCode = 0
try {
    Initialize-WinWardenLog | Out-Null
    try { Import-WinWardenCatalog | Out-Null }
    catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 2 }

    $needsAdmin = -not ($List -or $Help -or $CheckUpdate -or ($Audit -and $Json -and $NoElevate))
    if ($needsAdmin -and -not (Test-WinWardenAdmin) -and -not $NoElevate) {
        $exitCode = Start-WinWardenElevated -Bound $bound -Wait (-not $wantGui)
        exit $exitCode
    }

    if ($wantGui) {
        if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
            $exitCode = Start-WinWardenElevated -Bound $bound -Wait $false   # same rights, but started with -STA
            exit $exitCode
        }
        $script:WinWardenConsole = $false
        Write-WinWardenLog -Component 'Main' -Message "WinWarden $script:WinWardenVersion GUI started."
        Start-WinWardenGui
    }
    elseif ($TUI) {
        Write-WinWardenLog -Component 'Main' -Level DEBUG -Message 'TUI started.'
        $exitCode = Start-WinWardenTui
    }
    else {
        Write-WinWardenLog -Component 'Main' -Level DEBUG -Message "CLI: $($cliKeys -join ', ')"
        $exitCode = Invoke-WinWardenCli -P $P
    }
}
catch {
    $usage = Get-WinWardenUsageError -Exception $_.Exception
    if ($usage) {
        # Something the user typed (unknown id/profile, bad config file): one plain line, exit code 2.
        Write-WinWardenLog -Component 'Main' -Level ERROR -Message $usage.Message
        $exitCode = 2
    } else {
        Write-WinWardenLog -Component 'Main' -Level ERROR -Message "Unhandled error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage)"
        if (-not $wantGui) { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
        $exitCode = 1
    }
}
finally {
    try { Dismount-WinWardenHives } catch { Write-WinWardenLog -Component 'Main' -Level WARN -Message "Could not unload user registry hives: $($_.Exception.Message)" }
    if ($PauseAtEnd) { Read-Host "`nFinished (exit code $exitCode). Press Enter to close" | Out-Null }
}
exit ([int]$exitCode)
#endregion Main
