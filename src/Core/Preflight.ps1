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
    # Files Windows will replace at the next start (updates, installers). Read-only probe: unreadable = none.
    $pfro = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    if (@($pfro | Where-Object { $_ }).Count) { return $true }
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

    # System Protection (restore points) for the system drive.
    $disabledByPolicy = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\SystemRestore' -ErrorAction SilentlyContinue).DisableSR -eq 1
    $sp = Test-WinWardenSystemProtection
    if ($disabledByPolicy) { Add-Check 'System Protection' 'Warn' 'System Restore is disabled by policy - no restore point will be created.' }
    elseif ($sp -eq $true) { Add-Check 'System Protection' 'Pass' "Enabled for $env:SystemDrive." }
    elseif ($sp -eq $false) { Add-Check 'System Protection' 'Warn' "System Protection is off for $env:SystemDrive; WinWarden will try to enable it." }
    else { Add-Check 'System Protection' 'Warn' 'State unknown.' }

    # Managed PC (domain / Entra ID / MDM): some items are skipped automatically.
    $envInfo = Get-WinWardenEnvironment
    if ($envInfo.Managed) { Add-Check 'Managed PC' 'Warn' "Managed by an organisation ($($envInfo.Reason)). DNS changes and Remote Assistance removal are skipped; check other changes with your IT team." }
    else { Add-Check 'Managed PC' 'Pass' 'Not joined to a domain, Entra ID or MDM.' }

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
        if ($actual -eq $script:WinWardenCatalogHashExpected) { Add-Check 'Catalog integrity' 'Pass' 'Embedded catalog matches the build (consistency check).' }
        else { Add-Check 'Catalog integrity' 'Fail' 'The embedded catalog does not match the build - the file is damaged or was edited. Download it again.' }
    } else { Add-Check 'Catalog integrity' 'Pass' 'Development mode (source catalog).' }

    foreach ($c in $r) {
        $lvl = switch ($c.Level) { 'Fail' { 'ERROR' } 'Warn' { 'WARN' } default { 'DEBUG' } }
        Write-WinWardenLog -Component 'Preflight' -Level $lvl -Message "$($c.Name): $($c.Message)"
    }
    return $r.ToArray()
}

function Test-WinWardenPreflightPassed { param($Results) return (@($Results | Where-Object { $_.Level -eq 'Fail' }).Count -eq 0) }

function Test-WinWardenSystemProtection {
    <#
        $true / $false: whether System Protection is on for the system drive; $null when unknown.
        The volume list lives under SPP\Clients in the value named after the System Restore client GUID:
        each entry is '<volume GUID path>:<...>'; the system volume's GUID path comes from Win32_Volume.
    #>
    try {
        $vol = Get-CimInstance Win32_Volume -Filter "DriveLetter='$env:SystemDrive'" -ErrorAction Stop | Select-Object -First 1
        $clients = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients' -ErrorAction Stop
        $list = @($clients.'{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}')
        if (-not $vol -or -not $vol.DeviceID) { return $null }
        $id = [regex]::Match($vol.DeviceID, '\{[0-9a-fA-F-]{36}\}').Value
        if (-not $id) { return $null }
        return [bool](@($list | Where-Object { $_ -and $_ -like "*$id*" }).Count)
    } catch {
        # No SPP\Clients value at all means protection was never turned on for any drive.
        if ($_.Exception -is [System.Management.Automation.PSArgumentException] -or $_.CategoryInfo.Category -eq 'ObjectNotFound') { return $false }
        return $null
    }
}
