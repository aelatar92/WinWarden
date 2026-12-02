<#
    Core/Preflight.ps1 : checks that run before any change is made.

    Each check returns { Name; Level = Pass|Warn|Fail; Message }.
    'Fail' blocks changes; 'Warn' is shown to the user but does not block.
#>

function Test-WinWardenPendingReboot {
    $keys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending',
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    )
    foreach ($k in $keys) { if (Test-Path $k) { return $true } }
    return $false
}

function Invoke-WinWardenPreflight {
    param([switch]$ForChanges)
    $info = Get-WinWardenSystemInfo
    $r = New-Object System.Collections.Generic.List[object]
    function Add-Check($Name, $Level, $Message) { $r.Add([pscustomobject]@{ Name = $Name; Level = $Level; Message = $Message }) }

    # Administrator
    if ($info.IsAdmin) { Add-Check 'Administrator' 'Pass' 'Running elevated.' }
    elseif ($ForChanges) { Add-Check 'Administrator' 'Fail' 'Administrator rights are required to change system settings.' }
    else { Add-Check 'Administrator' 'Warn' 'Not elevated: some states cannot be read.' }

    # Language mode (AppLocker / WDAC constrained mode breaks Add-Type and many cmdlets)
    if ($ExecutionContext.SessionState.LanguageMode -eq 'FullLanguage') { Add-Check 'Language mode' 'Pass' 'FullLanguage' }
    else { Add-Check 'Language mode' 'Fail' "PowerShell runs in $($ExecutionContext.SessionState.LanguageMode) mode (AppLocker/WDAC policy)." }

    # Windows version
    if ($info.Build -ge 19045) { Add-Check 'Windows version' 'Pass' "$($info.ProductName) $($info.DisplayVer) (build $($info.Build).$($info.UBR))" }
    else { Add-Check 'Windows version' 'Fail' "Build $($info.Build) is not supported (minimum: Windows 10 22H2, build 19045)." }

    # Pending reboot: changes may be overwritten by servicing that is waiting for a restart
    if (Test-WinWardenPendingReboot) { Add-Check 'Pending reboot' 'Warn' 'Windows is waiting for a restart (updates). Restart first for best results.' }
    else { Add-Check 'Pending reboot' 'Pass' 'None.' }

    # Free space for restore point and logs
    try {
        $free = [math]::Round((Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction Stop).Free / 1GB, 1)
        if ($free -lt 2) { Add-Check 'Disk space' 'Warn' "Only $free GB free on $env:SystemDrive - restore point may fail." }
        else { Add-Check 'Disk space' 'Pass' "$free GB free on $env:SystemDrive." }
    } catch { Add-Check 'Disk space' 'Warn' 'Could not read free space.' }

    # System Protection (restore points)
    try {
        $sr = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore' -ErrorAction Stop
        $disabledByPolicy = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore' -ErrorAction SilentlyContinue).DisableSR -eq 1
        if ($disabledByPolicy) { Add-Check 'System Protection' 'Warn' 'System Restore is disabled by policy - no restore point will be created.' }
        elseif ($sr.RPSessionInterval -eq 0) { Add-Check 'System Protection' 'Warn' 'System Protection looks off; WinWarden will try to enable it for the system drive.' }
        else { Add-Check 'System Protection' 'Pass' 'Enabled.' }
    } catch { Add-Check 'System Protection' 'Warn' 'State unknown.' }

    # Modified Windows images / other aggressive tweakers (informational: we still work, but warn)
    $markers = @{
        'Atlas OS'      = 'HKLM:\SOFTWARE\AtlasOS'
        'ReviOS'        = 'HKLM:\SOFTWARE\Revision'
        'Ghost Spectre' = 'HKLM:\SOFTWARE\GhostSpectre'
    }
    $found = @($markers.Keys | Where-Object { Test-Path $markers[$_] })
    if ($found) { Add-Check 'Modified Windows' 'Warn' "Detected: $($found -join ', '). Some items may behave differently or already be applied." }
    else { Add-Check 'Modified Windows' 'Pass' 'No modified image detected.' }

    # Catalog integrity (compiled build only: the expected hash is stamped by Build.ps1)
    if ($script:WinWardenCatalogHashExpected) {
        $actual = Get-WinWardenCatalogHash
        if ($actual -eq $script:WinWardenCatalogHashExpected) { Add-Check 'Catalog integrity' 'Pass' 'Catalog hash verified.' }
        else { Add-Check 'Catalog integrity' 'Fail' 'Catalog hash mismatch - the embedded catalog was modified.' }
    } else { Add-Check 'Catalog integrity' 'Pass' 'Development mode (source catalog).' }

    foreach ($c in $r) {
        $lvl = switch ($c.Level) { 'Fail' { 'ERROR' } 'Warn' { 'WARN' } default { 'DEBUG' } }
        Write-WinWardenLog -Component 'Preflight' -Level $lvl -Message "$($c.Name): $($c.Message)"
    }
    return $r.ToArray()
}

function Test-WinWardenPreflightPassed { param($Results) return (@($Results | Where-Object { $_.Level -eq 'Fail' }).Count -eq 0) }
