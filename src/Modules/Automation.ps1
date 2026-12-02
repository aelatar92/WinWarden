<#
    Modules/Automation.ps1 : scheduled tasks, network backup and small helpers used by catalog items.

    Scheduled tasks live in Task Scheduler under \WinWarden\ and run as the signed-in user with highest
    privileges (so per-user settings land in the right hive). Scripts they run are copied to
    %ProgramData%\WinWarden\bin, which is restricted to Administrators and SYSTEM.
#>

function Protect-WinWardenFolder {
    <# Removes inherited permissions: only Administrators and SYSTEM may read/write. #>
    param([Parameter(Mandatory)][string]$Path)
    & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' 2>&1 | Out-Null
}

function Get-WinWardenBinPath {
    $bin = Join-Path (Get-WinWardenDataPath) 'bin'
    if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Path $bin -Force | Out-Null; Protect-WinWardenFolder -Path $bin }
    return $bin
}

function Install-WinWardenBin {
    <# Copies WinWarden itself to the bin folder so scheduled tasks keep working if the download folder is deleted. #>
    $bin = Get-WinWardenBinPath
    if ($script:WinWardenCompiledPath -and (Test-Path -LiteralPath $script:WinWardenCompiledPath)) {
        Copy-Item -LiteralPath $script:WinWardenCompiledPath -Destination (Join-Path $bin 'WinWarden.ps1') -Force
    } else {
        Copy-Item -Path (Join-Path $script:WinWardenRoot '*') -Destination $bin -Recurse -Force
    }
    return (Join-Path $bin 'WinWarden.ps1')
}

function New-WinWardenTaskPrincipal {
    $user = "$env:USERDOMAIN\$env:USERNAME"
    return (New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest)
}

function New-WinWardenPowerShellAction {
    param([Parameter(Mandatory)][string]$File, [string]$Arguments = '')
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    return (New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$File`" $Arguments")
}

#region Maintenance task -------------------------------------------------------------------------
function Register-WinWardenMaintenanceTask {
    param([string]$Name = 'Weekly Cleanup')
    $script = Join-Path (Get-WinWardenBinPath) 'WeeklyCleanup.ps1'
    @'
# WinWarden weekly cleanup: removes temp files older than one day. Files in use are skipped.
$limit = (Get-Date).AddDays(-1)
foreach ($dir in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp'))) {
    Get-ChildItem -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { -not $_.PSIsContainer -and $_.LastWriteTime -lt $limit } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}
'@ | Set-Content -LiteralPath $script -Encoding UTF8
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '12:00'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -Action (New-WinWardenPowerShellAction -File $script) -Trigger $trigger `
        -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description 'WinWarden: weekly temp file cleanup' -Force | Out-Null
}
#endregion

#region Re-apply after Windows upgrades ---------------------------------------------------------
function Get-WinWardenActiveItems {
    <# Tweak ids applied in any Apply session and not undone since (newest state wins). #>
    $active = New-Object System.Collections.Generic.HashSet[string]
    foreach ($s in (Get-WinWardenSessions | Sort-Object Created)) {
        if ($s.Mode -eq 'Apply' -and $s.Status -ne 'RolledBack') {
            foreach ($i in @($s.Items)) { if ($i -notin @($s.UndoneItems)) { [void]$active.Add($i) } else { [void]$active.Remove($i) } }
        }
        if ($s.Mode -eq 'Revert') { foreach ($i in @($s.Items)) { [void]$active.Remove($i) } }
    }
    return [string[]]@($active | ForEach-Object { $_ })
}

function Register-WinWardenReapplyTask {
    $entry = Install-WinWardenBin
    New-Item -Path 'HKLM:\SOFTWARE\WinWarden' -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\WinWarden' -Name LastBuild -Value ([int](Get-WinWardenSystemInfo).Build) -Type DWord
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
    $trigger.Delay = 'PT2M'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Reapply after upgrade' -Action (New-WinWardenPowerShellAction -File $entry -Arguments '-ReapplyIfUpgraded') `
        -Trigger $trigger -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description 'WinWarden: re-apply active tweaks after a Windows upgrade' -Force | Out-Null
}

function Unregister-WinWardenReapplyTask {
    Unregister-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Reapply after upgrade' -Confirm:$false -ErrorAction SilentlyContinue
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\WinWarden' -Name LastBuild -ErrorAction SilentlyContinue
}

function Invoke-WinWardenReapplyIfUpgraded {
    <# Called by the scheduled task. Does nothing unless the Windows build number increased. #>
    $last = (Get-ItemProperty 'HKLM:\SOFTWARE\WinWarden' -ErrorAction SilentlyContinue).LastBuild
    $now = (Get-WinWardenSystemInfo).Build
    if ($last -and $now -le [int]$last) { Write-WinWardenLog -Component 'Reapply' -Level DEBUG -Message "Build unchanged ($now)."; return 0 }
    Write-WinWardenLog -Component 'Reapply' -Message "Windows build changed $last -> ${now}: checking active tweaks."
    $ids = @(Get-WinWardenActiveItems | Where-Object { (Import-WinWardenCatalog).ById.ContainsKey($_) })
    $todo = @(Invoke-WinWardenAudit -Id $ids | Where-Object { $_.Kind -eq 'Tweak' -and $_.Status -in 'NotApplied', 'Partial' } | ForEach-Object { $_.Id })
    $code = 0
    if ($todo.Count) {
        $r = Invoke-WinWardenApply -Id $todo -ProfileName 'Reapply after upgrade'
        if ($r.Status -ne 'Completed') { $code = 1 }
    } else { Write-WinWardenLog -Component 'Reapply' -Level OK -Message 'All active tweaks survived the upgrade.' }
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\WinWarden' -Name LastBuild -Value ([int]$now) -Type DWord
    return $code
}
#endregion

#region Network monitor tasks -------------------------------------------------------------------
$script:WinWardenMonitorScripts = @{
    'Connection Monitor' = @'
# WinWarden connection drop monitor: checks every 30 s, logs outages to connection-drops.csv
$log = Join-Path $env:ProgramData 'WinWarden\Logs\connection-drops.csv'
if (-not (Test-Path $log)) { 'Start,End,DurationSeconds,Reason' | Set-Content $log -Encoding UTF8 }
$down = $null; $reason = ''
while ($true) {
    $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1).NextHop
    $online = (Test-Connection -ComputerName 1.1.1.1 -Count 1 -Quiet -ErrorAction SilentlyContinue) -or (Test-Connection -ComputerName 8.8.8.8 -Count 1 -Quiet -ErrorAction SilentlyContinue)
    if (-not $online -and -not $down) {
        $down = Get-Date
        $reason = if (-not $gw) { 'No gateway (local network down)' } elseif (-not (Test-Connection -ComputerName $gw -Count 1 -Quiet -ErrorAction SilentlyContinue)) { 'Router unreachable' } else { 'Internet (ISP) unreachable' }
    }
    elseif ($online -and $down) {
        $end = Get-Date
        '{0},{1},{2},{3}' -f $down.ToString('s'), $end.ToString('s'), [int]($end - $down).TotalSeconds, $reason | Add-Content $log -Encoding UTF8
        $down = $null
    }
    Start-Sleep -Seconds 30
}
'@
    'Network Health' = @'
# WinWarden weekly network health check
$issues = @()
$t = Measure-Command { $ok = Resolve-DnsName www.microsoft.com -DnsOnly -ErrorAction SilentlyContinue }
if (-not $ok) { $issues += 'DNS resolution failed' } elseif ($t.TotalMilliseconds -gt 300) { $issues += "DNS is slow ($([int]$t.TotalMilliseconds) ms)" }
$is = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
if ($is.ProxyEnable -eq 1 -or $is.AutoConfigURL) { $issues += "A proxy is configured: $($is.ProxyServer)$($is.AutoConfigURL)" }
$hosts = Get-Content (Join-Path $env:SystemRoot 'System32\drivers\etc\hosts') -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*\d' -and $_ -notmatch '^\s*(127\.0\.0\.1|0\.0\.0\.0|::1)\s' }
if ($hosts) { $issues += "Hosts file redirects $(@($hosts).Count) name(s)" }
$line = '{0} {1}' -f (Get-Date).ToString('s'), $(if ($issues) { 'ISSUES: ' + ($issues -join '; ') } else { 'OK' })
Add-Content (Join-Path $env:ProgramData 'WinWarden\Logs\network-health.log') $line -Encoding UTF8
if ($issues) {
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $nodes = $xml.GetElementsByTagName('text')
        $nodes.Item(0).AppendChild($xml.CreateTextNode('WinWarden network health')) | Out-Null
        $nodes.Item(1).AppendChild($xml.CreateTextNode(($issues -join '. '))) | Out-Null
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch { }
}
'@
}

function Register-WinWardenMonitorTask {
    param([Parameter(Mandatory)][ValidateSet('Connection Monitor', 'Network Health')][string]$Name)
    $file = Join-Path (Get-WinWardenBinPath) (($Name -replace ' ', '') + '.ps1')
    $script:WinWardenMonitorScripts[$Name] | Set-Content -LiteralPath $file -Encoding UTF8
    if ($Name -eq 'Connection Monitor') {
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    } else {
        $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday -At '10:00'
        $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    }
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -Action (New-WinWardenPowerShellAction -File $file) -Trigger $trigger `
        -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description "WinWarden: $Name" -Force | Out-Null
    if ($Name -eq 'Connection Monitor') { Start-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -ErrorAction SilentlyContinue }
}

function Unregister-WinWardenMonitorTask {
    param([Parameter(Mandatory)][string]$Name)
    Stop-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -Confirm:$false -ErrorAction SilentlyContinue
}
#endregion

#region Network helpers -------------------------------------------------------------------------
function Get-WinWardenCurrentSsid {
    $line = (netsh.exe wlan show interfaces) | Where-Object { $_ -match '^\s+SSID\s+:\s+(.+)$' } | Select-Object -First 1
    if ($line -match '^\s+SSID\s+:\s+(.+)$') { return $Matches[1].Trim() }
    return $null
}

function Backup-WinWardenNetworkConfig {
    <#
        Saves IP/DNS configuration, Wi-Fi profiles (with keys) and firewall policy before risky repairs.
        The folder is ACL-restricted to Administrators/SYSTEM because Wi-Fi keys are stored in clear text.
    #>
    $dir = Join-Path (Get-WinWardenDataPath -Child Backups) ('Network-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Protect-WinWardenFolder -Path $dir
    $adapters = foreach ($a in Get-NetAdapter -Physical -ErrorAction SilentlyContinue) {
        $ipif = Get-NetIPInterface -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        $static = @()
        if ($ipif -and $ipif.Dhcp -eq 'Disabled') {
            $static = @(Get-NetIPAddress -InterfaceIndex $a.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object IPAddress, PrefixLength)
        }
        [pscustomobject]@{
            Name = $a.Name; Guid = $a.InterfaceGuid; Mac = $a.MacAddress
            Dhcp = $(if ($ipif) { [string]$ipif.Dhcp } else { 'Enabled' })
            StaticIPv4 = $static
            Gateway = @(Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | ForEach-Object { $_.NextHop })
            DnsV4 = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v4)
            DnsV6 = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v6)
        }
    }
    Save-WinWardenJson -InputObject @{ Created = (Get-Date).ToString('o'); Adapters = @($adapters) } -Path (Join-Path $dir 'network.json')
    $wifi = Join-Path $dir 'wifi'; New-Item -ItemType Directory -Path $wifi -Force | Out-Null
    & netsh.exe wlan export profile key=clear folder="$wifi" 2>&1 | Out-Null
    & netsh.exe advfirewall export (Join-Path $dir 'firewall.wfw') 2>&1 | Out-Null
    Write-WinWardenLog -Component 'Backup' -Level OK -Message "Network configuration backed up to $dir"
    return $dir
}
#endregion

#region Notifications and drift guard ------------------------------------------------------
function Show-WinWardenToast {
    <# Windows toast notification (best effort; silently does nothing where WinRT is unavailable). #>
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Text)
    try {
        [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
        $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
        $nodes = $xml.GetElementsByTagName('text')
        [void]$nodes.Item(0).AppendChild($xml.CreateTextNode($Title))
        [void]$nodes.Item(1).AppendChild($xml.CreateTextNode($Text))
        $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch { Write-WinWardenLog -Component 'Toast' -Level DEBUG -Message "Toast not shown: $($_.Exception.Message)" }
}

function Register-WinWardenDriftTask {
    <# Daily + at sign-in: detect tweaks that were reverted and notify. Re-applying stays the user's decision. #>
    $entry = Install-WinWardenBin
    $t1 = New-ScheduledTaskTrigger -Daily -At '11:00'
    $t2 = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"; $t2.Delay = 'PT5M'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Drift Guard' -Action (New-WinWardenPowerShellAction -File $entry -Arguments '-DriftCheck -Notify -Silent') `
        -Trigger @($t1, $t2) -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description 'WinWarden: detect privacy tweaks reverted by Windows' -Force | Out-Null
}

function Unregister-WinWardenDriftTask { Unregister-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Drift Guard' -Confirm:$false -ErrorAction SilentlyContinue }
#endregion
