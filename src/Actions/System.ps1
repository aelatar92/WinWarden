<#
    Actions/System.ps1 : 'Service', 'Task' and 'Feature' action types.

      { "Type": "Service", "Name": "DiagTrack", "StartupType": "Disabled", "Stop": true }
      { "Type": "Task", "TaskPath": "\\Microsoft\\Windows\\Application Experience\\", "TaskName": "ProgramDataUpdater", "State": "Disabled" }
      { "Type": "Feature", "FeatureName": "Containers-DisposableClientVM", "State": "Enabled" }
#>

#region Service -------------------------------------------------------------------------------
# Start values: 0 Boot, 1 System, 2 Automatic, 3 Manual, 4 Disabled. DelayedAutostart=1 with Start=2.

function Get-WinWardenServiceState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($Action.Name)"
    if (-not (Test-Path -LiteralPath $key)) { return [pscustomobject]@{ Exists = $false } }
    $p = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
    $delayed = 0; if ($null -ne $p.DelayedAutostart) { $delayed = [int]$p.DelayedAutostart }
    $type = switch ([int]$p.Start) { 2 { if ($delayed -eq 1) { 'AutomaticDelayed' } else { 'Automatic' } } 3 { 'Manual' } 4 { 'Disabled' } 0 { 'Boot' } 1 { 'System' } default { 'Unknown' } }
    return [pscustomobject]@{ Exists = $true; Start = [int]$p.Start; Delayed = $delayed; StartupType = $type }
}

function Test-WinWardenServiceApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenServiceState -Action $Action
    if (-not $s.Exists) { return $null }      # not present on this system: neither applied nor not applied
    return $s.StartupType -eq $Action.StartupType
}

function Set-WinWardenServiceStartup {
    param([string]$Name, [string]$StartupType)
    $scMode = switch ($StartupType) { 'Automatic' { 'auto' } 'AutomaticDelayed' { 'delayed-auto' } 'Manual' { 'demand' } 'Disabled' { 'disabled' } default { $null } }
    if ($scMode) {
        $out = & sc.exe config $Name start= $scMode 2>&1
        if ($LASTEXITCODE -eq 0) { return }
        Write-WinWardenLog -Component 'Service' -Level DEBUG -Message "sc.exe failed for $Name ($out); falling back to registry."
    }
    # Fallback (and Boot/System types): write the registry directly. Protected services may still refuse.
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$Name"
    $start = switch ($StartupType) { 'Boot' { 0 } 'System' { 1 } 'Automatic' { 2 } 'AutomaticDelayed' { 2 } 'Manual' { 3 } 'Disabled' { 4 } default { $null } }
    if ($null -eq $start) { throw "Service $Name : unknown startup type '$StartupType' - left unchanged." }
    Set-ItemProperty -LiteralPath $key -Name Start -Value $start -Type DWord -ErrorAction Stop
    # DelayedAutostart only means something for Automatic; clear it otherwise so a restored type is exact.
    if ($StartupType -eq 'AutomaticDelayed') { Set-ItemProperty -LiteralPath $key -Name DelayedAutostart -Value 1 -Type DWord }
    else { Remove-ItemProperty -LiteralPath $key -Name DelayedAutostart -ErrorAction SilentlyContinue }
}

function Invoke-WinWardenServiceApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenServiceState -Action $Action
    if (-not $s.Exists) { Write-WinWardenLog -Component 'Service' -Level WARN -Message "Service $($Action.Name) not found - skipped."; return }
    Set-WinWardenServiceStartup -Name $Action.Name -StartupType $Action.StartupType
    if ($Action.Stop -and $Action.StartupType -eq 'Disabled') {
        Stop-Service -Name $Action.Name -Force -ErrorAction SilentlyContinue
    }
}

function Restore-WinWardenServiceState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if (-not $State.Exists) { return }
    Set-WinWardenServiceStartup -Name $Action.Name -StartupType $State.StartupType
    # sc.exe resets DelayedAutostart; some services ship with DelayedAutostart=1 while Manual (DiagTrack does).
    # Put the captured flag back so Undo restores the registry exactly as it was.
    if ($null -ne $State.Delayed -and $State.StartupType -ne 'Automatic') {
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$($Action.Name)"
        $now = (Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue).DelayedAutostart
        if ([int]$now -ne [int]$State.Delayed) {
            try { Set-ItemProperty -LiteralPath $key -Name DelayedAutostart -Value ([int]$State.Delayed) -Type DWord -ErrorAction Stop }
            catch { Write-WinWardenLog -Component 'Service' -Level DEBUG -Message "Service $($Action.Name): DelayedAutostart not restored ($($_.Exception.Message))." }
        }
    }
    if ($State.StartupType -in 'Automatic', 'AutomaticDelayed') { Start-Service -Name $Action.Name -ErrorAction SilentlyContinue }
}

function Get-WinWardenServiceDescription { param($Action) @{ Target = "Service $($Action.Name)"; New = "$($Action.StartupType)" } }
function Format-WinWardenServiceState { param($State) if (-not $State -or -not $State.Exists) { '(not installed)' } else { $State.StartupType } }
#endregion

#region Task ----------------------------------------------------------------------------------
function Get-WinWardenTaskObject {
    param($Action)
    $path = if ($Action.TaskPath) { $Action.TaskPath } else { '\' }
    return (Get-ScheduledTask -TaskPath $path -TaskName $Action.TaskName -ErrorAction SilentlyContinue)
}

function Get-WinWardenTaskState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $t = Get-WinWardenTaskObject -Action $Action
    if (-not $t) { return [pscustomobject]@{ Exists = $false } }
    return [pscustomobject]@{ Exists = $true; State = $(if ($t.State -eq 'Disabled') { 'Disabled' } else { 'Enabled' }) }
}

function Test-WinWardenTaskApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenTaskState -Action $Action
    if (-not $s.Exists) { return $null }
    return $s.State -eq $Action.State
}

function Set-WinWardenTaskState {
    param($Action, [string]$State)
    $t = Get-WinWardenTaskObject -Action $Action
    if (-not $t) { Write-WinWardenLog -Component 'Task' -Level WARN -Message "Task $($Action.TaskPath)$($Action.TaskName) not found - skipped."; return }
    if ($State -eq 'Disabled') { $t | Disable-ScheduledTask -ErrorAction Stop | Out-Null }
    else { $t | Enable-ScheduledTask -ErrorAction Stop | Out-Null }
}

function Invoke-WinWardenTaskApply { param([Parameter(Mandatory)]$Action, [string]$UserRoot) Set-WinWardenTaskState -Action $Action -State $Action.State }
function Restore-WinWardenTaskState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if ($State.Exists) { Set-WinWardenTaskState -Action $Action -State $State.State }
}
function Get-WinWardenTaskDescription { param($Action) @{ Target = "Task $($Action.TaskPath)$($Action.TaskName)"; New = $Action.State } }
function Format-WinWardenTaskState { param($State) if (-not $State -or -not $State.Exists) { '(not present)' } else { $State.State } }
#endregion

#region Feature -------------------------------------------------------------------------------
function Get-WinWardenFeatureState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    # The DISM API needs elevation; without it the state is unknown rather than an error.
    if (-not (Test-WinWardenAdmin)) { return [pscustomobject]@{ Exists = $false; Unknown = $true } }
    $f = Get-WindowsOptionalFeature -Online -FeatureName $Action.FeatureName -ErrorAction SilentlyContinue
    if (-not $f) { return [pscustomobject]@{ Exists = $false } }
    $state = if ($f.State.ToString() -like 'Enable*') { 'Enabled' } else { 'Disabled' }
    return [pscustomobject]@{ Exists = $true; State = $state }
}

function Test-WinWardenFeatureApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenFeatureState -Action $Action
    # A feature this Windows build no longer has (PowerShell 2.0 on 24H2+) is as removed as it gets: a "Disabled"
    # target is met. Unknown (not elevated) stays unknown, and an "Enabled" target cannot be met.
    if (-not $s.Exists) { if ($Action.State -eq 'Disabled' -and -not $s.Unknown) { return $true } else { return $null } }
    return $s.State -eq $Action.State
}

function Set-WinWardenFeatureState {
    param($Name, $State)
    if ($State -eq 'Enabled') { Enable-WindowsOptionalFeature -Online -FeatureName $Name -All -NoRestart -ErrorAction Stop | Out-Null }
    else { Disable-WindowsOptionalFeature -Online -FeatureName $Name -NoRestart -ErrorAction Stop | Out-Null }
}

function Invoke-WinWardenFeatureApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenFeatureState -Action $Action
    if (-not $s.Exists) {
        if ($Action.State -eq 'Disabled' -and -not $s.Unknown) { Write-WinWardenLog -Component 'Feature' -Message "Optional feature $($Action.FeatureName) is not part of this Windows build - nothing to remove." }
        else { Write-WinWardenLog -Component 'Feature' -Level WARN -Message "Optional feature $($Action.FeatureName) not available - skipped." }
        return
    }
    if ($s.State -ne $Action.State) { Set-WinWardenFeatureState -Name $Action.FeatureName -State $Action.State }
}

function Restore-WinWardenFeatureState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if ($State.Exists) {
        $now = Get-WinWardenFeatureState -Action $Action
        if ($now.State -ne $State.State) { Set-WinWardenFeatureState -Name $Action.FeatureName -State $State.State }
    }
}
function Get-WinWardenFeatureDescription { param($Action) @{ Target = "Optional feature $($Action.FeatureName)"; New = $Action.State } }
function Format-WinWardenFeatureState {
    param($State)
    if ($State -and $State.Unknown) { 'unknown (needs administrator)' }
    elseif (-not $State -or -not $State.Exists) { '(not available)' }
    else { $State.State }
}
#endregion
