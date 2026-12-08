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
    # Running is captured so Undo can start a Manual (trigger-start) service again that the apply stopped.
    # Read-only probe: a service the SCM cannot report on is simply "not known to be running".
    $running = [string](Get-Service -Name $Action.Name -ErrorAction SilentlyContinue).Status -eq 'Running'
    return [pscustomobject]@{ Exists = $true; Start = [int]$p.Start; Delayed = $delayed; StartupType = $type; Running = $running }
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
        # The startup type (the persistent setting) is already set; a service that refuses to stop now stops at
        # the next restart, so this is a warning in the log rather than a failed step.
        try { Stop-Service -Name $Action.Name -Force -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Service' -Level WARN -Message "Service $($Action.Name) is disabled but did not stop now ($($_.Exception.Message)); it stops after a restart." }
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
    # The startup type is the setting Undo restores: verify it, so a refused change is an error, not a silent pass.
    $now = Get-WinWardenServiceState -Action $Action
    if ($now.Exists -and $now.StartupType -ne $State.StartupType) {
        throw "Service $($Action.Name): startup type is '$($now.StartupType)', expected '$($State.StartupType)' after restore."
    }
    # Automatic services start; a Manual one only if it was running before (older snapshots have no 'Running').
    if ($State.StartupType -in 'Automatic', 'AutomaticDelayed' -or ($State.Running -eq $true -and $State.StartupType -ne 'Disabled')) {
        # Starting is best effort (the service may depend on hardware or on another service), but it is logged.
        try { Start-Service -Name $Action.Name -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Service' -Level WARN -Message "Service $($Action.Name): startup type restored, but it did not start ($($_.Exception.Message))." }
    }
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
    if (-not $State.Exists) { return }
    if (-not (Get-WinWardenTaskObject -Action $Action)) {
        # Removed since the snapshot (by Windows Update or by hand): there is nothing left to restore.
        Write-WinWardenLog -Component 'Task' -Level WARN -Message "Task $($Action.TaskPath)$($Action.TaskName) no longer exists - nothing to restore."
        return 'NotReverted'
    }
    Set-WinWardenTaskState -Action $Action -State $State.State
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

$script:WinWardenFeaturesAdded = @{}   # feature name -> other features its enabling turned on (see Complete-...)

function Get-WinWardenEnabledFeatureNames {
    return @(Get-WindowsOptionalFeature -Online -ErrorAction Stop | Where-Object { $_.State.ToString() -like 'Enable*' } | ForEach-Object { $_.FeatureName })
}

function Invoke-WinWardenFeatureApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenFeatureState -Action $Action
    if (-not $s.Exists) {
        if ($Action.State -eq 'Disabled' -and -not $s.Unknown) { Write-WinWardenLog -Component 'Feature' -Message "Optional feature $($Action.FeatureName) is not part of this Windows build - nothing to remove." }
        else { Write-WinWardenLog -Component 'Feature' -Level WARN -Message "Optional feature $($Action.FeatureName) not available - skipped." }
        return
    }
    $script:WinWardenFeaturesAdded.Remove($Action.FeatureName)
    if ($s.State -eq $Action.State) { return }
    # Enabling uses -All, which also turns on the parent features it needs: note which ones, so Undo can
    # turn them off again instead of leaving them behind.
    $before = if ($Action.State -eq 'Enabled') { Get-WinWardenEnabledFeatureNames } else { $null }
    Set-WinWardenFeatureState -Name $Action.FeatureName -State $Action.State
    if ($null -ne $before) {
        $added = @(Get-WinWardenEnabledFeatureNames | Where-Object { $_ -notin $before -and $_ -ne $Action.FeatureName })
        if ($added.Count) {
            $script:WinWardenFeaturesAdded[$Action.FeatureName] = $added
            Write-WinWardenLog -Component 'Feature' -Message "Enabling $($Action.FeatureName) also enabled: $($added -join ', ')."
        }
    }
}

function Complete-WinWardenFeatureState {
    <# Adds the features enabled as dependencies to the snapshot state (see Complete-WinWardenActionState). #>
    param([Parameter(Mandatory)]$Action, $State, [string]$UserRoot)
    $added = $script:WinWardenFeaturesAdded[$Action.FeatureName]
    if (-not $added) { return $null }
    $h = [ordered]@{}; foreach ($p in $State.PSObject.Properties) { $h[$p.Name] = $p.Value }
    $h.AddedFeatures = @($added)
    return [pscustomobject]$h
}

function Restore-WinWardenFeatureState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if (-not $State.Exists) { return }
    $now = Get-WinWardenFeatureState -Action $Action
    if ($now.State -ne $State.State) { Set-WinWardenFeatureState -Name $Action.FeatureName -State $State.State }
    # Dependencies the apply turned on: off again, the named feature first (it depends on them).
    $enabled = if (@($State.AddedFeatures).Count) { Get-WinWardenEnabledFeatureNames } else { @() }
    foreach ($f in @($State.AddedFeatures)) {
        if ($f -in $enabled) { Set-WinWardenFeatureState -Name $f -State 'Disabled' }
    }
    $after = Get-WinWardenFeatureState -Action $Action
    if ($after.Exists -and $after.State -ne $State.State) { throw "Optional feature $($Action.FeatureName) is '$($after.State)', expected '$($State.State)' after restore." }
}
function Get-WinWardenFeatureDescription { param($Action) @{ Target = "Optional feature $($Action.FeatureName)"; New = $Action.State } }
function Format-WinWardenFeatureState {
    param($State)
    if ($State -and $State.Unknown) { 'unknown (needs administrator)' }
    elseif (-not $State -or -not $State.Exists) { '(not available)' }
    else { $State.State }
}
#endregion

#region Hibernation (Perf.Hibernation) -------------------------------------------------------------
# HibernateEnabled is written by 'powercfg /hibernate'. When it is missing, Windows uses HibernateEnabledDefault,
# which differs between devices (it is 0 on some Modern Standby PCs), so both are read.
$script:WinWardenPowerKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Power'

function Get-WinWardenHibernateSetting {
    <# Raw HibernateEnabled ($null when the value does not exist). Read-only. #>
    $k = Get-Item -LiteralPath $script:WinWardenPowerKey -ErrorAction Stop
    if ($k.GetValueNames() -notcontains 'HibernateEnabled') { return $null }
    return [int]$k.GetValue('HibernateEnabled')
}

function Test-WinWardenHibernationOff {
    <# True when hibernation is off, from HibernateEnabled or, when it is missing, from HibernateEnabledDefault. #>
    $v = Get-WinWardenHibernateSetting
    if ($null -eq $v) {
        $d = (Get-Item -LiteralPath $script:WinWardenPowerKey -ErrorAction Stop).GetValue('HibernateEnabledDefault')
        if ($null -eq $d) { return $null }   # neither value: unknown, so Undo will not guess
        $v = [int]$d
    }
    return ($v -eq 0)
}

function Restore-WinWardenHibernation {
    <#
        Undo of 'powercfg /hibernate off'. Turns hibernation on again (only called when it was on before, see
        Restore-WinWardenExecState) and then puts HibernateEnabled back exactly as captured: removed when it did not
        exist, so HibernateEnabledDefault decides again. Verified by reading the value back.
    #>
    param($Captured)
    # Neither value existed before: whether hibernation was on cannot be known, so nothing is guessed.
    if ($null -eq $Captured -and $null -eq (Get-Item -LiteralPath $script:WinWardenPowerKey -ErrorAction Stop).GetValue('HibernateEnabledDefault')) {
        throw 'Hibernation was not restored: neither HibernateEnabled nor HibernateEnabledDefault existed before, so the previous state is unknown. Run "powercfg /hibernate on" to turn it on.'
    }
    # Continue inside: under Stop, Windows PowerShell 5.1 turns powercfg's stderr into a terminating error and the
    # setting below would not be put back. The exit code is checked instead.
    $o = & { $ErrorActionPreference = 'Continue'; & powercfg.exe /hibernate on 2>&1 }
    if ($LASTEXITCODE -ne 0) {
        # powercfg refuses on some PCs (no firmware support, VMs): the setting is still put back below.
        Write-WinWardenLog -Component 'Undo' -Level WARN -Message ("powercfg /hibernate on failed (exit $LASTEXITCODE): " + (@($o) -join ' ') + ' The previous HibernateEnabled setting is put back, but this PC cannot use hibernation right now.')
        $global:LASTEXITCODE = 0
    }
    if ($null -eq $Captured) {
        if ($null -ne (Get-WinWardenHibernateSetting)) { Remove-ItemProperty -LiteralPath $script:WinWardenPowerKey -Name HibernateEnabled -ErrorAction Stop }
    } else {
        Set-ItemProperty -LiteralPath $script:WinWardenPowerKey -Name HibernateEnabled -Value ([int]$Captured) -Type DWord -ErrorAction Stop
    }
    $now = Get-WinWardenHibernateSetting
    if ($now -ne $Captured) { throw "HibernateEnabled is '$now' after undo, expected '$(if ($null -eq $Captured) { '(missing)' } else { $Captured })'." }
}
#endregion
