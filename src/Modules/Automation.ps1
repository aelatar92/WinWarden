<#
    Modules/Automation.ps1 : scheduled tasks, network backup and small helpers used by catalog items.

    Scheduled tasks live in Task Scheduler under \WinWarden\ and run as the signed-in user with highest
    privileges (so per-user settings land in the right hive). Scripts they run are copied to
    %ProgramData%\WinWarden\bin, which is restricted to Administrators and SYSTEM.
#>

function Get-WinWardenBinPath {
    <# Scripts that scheduled tasks run elevated. Re-locked whenever it is not (Protect-WinWardenFolder: Core\Common.ps1). #>
    $bin = Join-Path (Get-WinWardenDataPath) 'bin'
    # A link here would make scheduled tasks run scripts from wherever it points.
    if (Test-WinWardenReparsePoint -Path $bin) { Remove-WinWardenTreeNoFollow -Path $bin }
    if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Path $bin -Force | Out-Null }
    if ((Test-WinWardenAdmin) -and -not (Test-WinWardenFolderLocked -Path $bin)) { Protect-WinWardenFolder -Path $bin }
    return $bin
}

function Install-WinWardenBin {
    <# Copies WinWarden itself to the bin folder so scheduled tasks keep working if the download folder is deleted. #>
    $bin = Get-WinWardenBinPath
    $dest = Join-Path $bin 'WinWarden.ps1'
    $compiled = $script:WinWardenCompiledPath -and (Test-Path -LiteralPath $script:WinWardenCompiledPath)
    # Already running from the bin folder (Fleet deploys there, or the user started that copy): it cannot be copied
    # onto itself, and it must not be deleted below either.
    $source = if ($compiled) { $script:WinWardenCompiledPath } else { $script:WinWardenRoot }
    if (Test-WinWardenSamePath -Path $source -Other $(if ($compiled) { $dest } else { $bin })) { return $dest }
    # Delete first: overwriting a file keeps its owner, and with it that owner's rights to the file.
    foreach ($old in Get-ChildItem -LiteralPath $bin -Force -ErrorAction SilentlyContinue) {
        if (-not (Test-WinWardenTrustedItem -Path $old.FullName)) { try { Remove-WinWardenTreeNoFollow -Path $old.FullName } catch { } }
    }
    if ($compiled) {
        Copy-Item -LiteralPath $script:WinWardenCompiledPath -Destination $dest -Force
    } else {
        Copy-Item -Path (Join-Path $script:WinWardenRoot '*') -Destination $bin -Recurse -Force
    }
    return $dest
}

function Get-WinWardenTaskUserId {
    <#
        DOMAIN\user of the person signed in to this session. Tasks that run at sign-in belong to that person,
        not to an administrator account the process was elevated with, and never to the account of a service
        or remoting session (nobody signed in: refused).
    #>
    $u = Get-WinWardenSignedInUser
    if (-not $u.Interactive) { throw 'Nobody is signed in to this session, so there is no user to run the task for.' }
    try { return ([Security.Principal.SecurityIdentifier]$u.Sid).Translate([Security.Principal.NTAccount]).Value }
    catch { throw "The account of $($u.UserName) could not be resolved: $($_.Exception.Message)" }
}

function New-WinWardenTaskPrincipal {
    $user = Get-WinWardenTaskUserId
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
    <#
        Tweak ids applied successfully in an Apply session and not undone since (newest state wins).
        Items that failed, or never ran because the session was cancelled, are not active: drift checks and
        re-apply after upgrades must not apply something the user stopped or that did not work.
    #>
    $active = New-Object System.Collections.Generic.HashSet[string]
    foreach ($s in (Get-WinWardenSessions | Sort-Object { ConvertTo-WinWardenUtcTime $_.Created })) {
        if ($s.Mode -eq 'Apply' -and $s.Status -ne 'RolledBack') {
            $done = if ($s.Summary -and $null -ne $s.Summary.Results) { @(@($s.Summary.Results) | Where-Object { $_.Result -eq 'OK' } | ForEach-Object { $_.Id }) } else { @() }
            foreach ($i in @($s.Items)) {
                if ($i -in @($s.UndoneItems)) { [void]$active.Remove($i) }
                elseif ($i -in $done) { [void]$active.Add($i) }
            }
        }
        if ($s.Mode -eq 'Revert') {
            # Items whose revert failed are still in effect.
            $notReverted = if ($s.Summary -and $s.Summary.PSObject.Properties['FailedItems']) { @($s.Summary.FailedItems) } else { @() }
            foreach ($i in @($s.Items)) { if ($i -notin $notReverted) { [void]$active.Remove($i) } }
        }
    }
    return [string[]]@($active | ForEach-Object { $_ })
}

function Remove-WinWardenTask {
    <# Stops and deletes one WinWarden scheduled task; a task that is not there is already the wanted result. #>
    param([Parameter(Mandatory)][string]$Name)
    # Read-only probe: "not found" is the normal answer when the task was never registered or is already gone.
    $t = Get-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -ErrorAction SilentlyContinue
    if (-not $t) { return }
    if ($t.State -eq 'Running') {
        try { Stop-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Automation' -Level WARN -Message "Task '$Name' did not stop: $($_.Exception.Message)" }
    }
    Unregister-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -Confirm:$false -ErrorAction Stop
    if (Get-ScheduledTask -TaskPath '\WinWarden\' -TaskName $Name -ErrorAction SilentlyContinue) { throw "Scheduled task '$Name' is still registered." }
    Remove-WinWardenTaskFolder
}

function Remove-WinWardenTaskFolder {
    <# Deletes the \WinWarden\ task folder once its last task is gone (Register-ScheduledTask created it). #>
    $svc = New-Object -ComObject Schedule.Service
    $svc.Connect()
    $folder = try { $svc.GetFolder('\WinWarden') } catch { $null }   # not there: nothing to delete
    if (-not $folder) { return }
    if ($folder.GetTasks(1).Count -gt 0 -or $folder.GetFolders(0).Count -gt 0) { return }   # 1 = include hidden tasks
    try { $svc.GetFolder('\').DeleteFolder('WinWarden', 0) }
    catch { Write-WinWardenLog -Component 'Automation' -Level WARN -Message "The empty task folder \WinWarden\ could not be deleted: $($_.Exception.Message)" }
}

function Register-WinWardenReapplyTask {
    $entry = Install-WinWardenBin
    if (-not (Test-Path 'HKLM:\SOFTWARE\WinWarden')) { New-Item -Path 'HKLM:\SOFTWARE\WinWarden' -Force -ErrorAction Stop | Out-Null }
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\WinWarden' -Name LastBuild -Value ([int](Get-WinWardenSystemInfo).Build) -Type DWord -ErrorAction Stop
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User (Get-WinWardenTaskUserId)
    $trigger.Delay = 'PT2M'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 1)
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Reapply after upgrade' -Action (New-WinWardenPowerShellAction -File $entry -Arguments '-ReapplyIfUpgraded') `
        -Trigger $trigger -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description 'WinWarden: re-apply active tweaks after a Windows upgrade' -Force | Out-Null
}

function Unregister-WinWardenReapplyTask {
    Remove-WinWardenTask -Name 'Reapply after upgrade'
    # The key only holds LastBuild for this task: remove it too, so no WinWarden key is left behind.
    $k = 'HKLM:\SOFTWARE\WinWarden'
    if (Test-Path $k) {
        if ($null -ne (Get-ItemProperty -Path $k -Name LastBuild -ErrorAction SilentlyContinue)) { Remove-ItemProperty -Path $k -Name LastBuild -ErrorAction Stop }   # read-only probe first
        $key = Get-Item -Path $k
        if ($key.ValueCount -eq 0 -and $key.SubKeyCount -eq 0) { Remove-Item -Path $k -Force -ErrorAction Stop }
    }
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
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User (Get-WinWardenTaskUserId)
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
    Remove-WinWardenTask -Name $Name
}
#endregion

#region Network helpers -------------------------------------------------------------------------

function Get-WinWardenAllUserWifiProfileNames {
    <#
        Names of the Wi-Fi profiles available to all users. Windows keeps those as XML files under
        ProgramData\Microsoft\Wlansvc\Profiles\Interfaces (readable by administrators); a profile exported by
        'netsh wlan export' that is not there belongs to one user only. Read from the files, so it does not depend
        on the language of netsh's output.
    #>
    $root = Join-Path $env:ProgramData 'Microsoft\Wlansvc\Profiles\Interfaces'
    $names = foreach ($f in Get-ChildItem -LiteralPath $root -Recurse -Filter *.xml -File -ErrorAction SilentlyContinue) {
        try { $x = [xml](Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8); [string]$x.WLANProfile.name } catch { $null }
    }
    return @($names | Where-Object { $_ } | Select-Object -Unique)
}

function Get-WinWardenNetworkBackups {
    <# Network backups, newest first: Name (Network-yyyyMMdd-HHmmss), Created, Adapters, WifiProfiles. #>
    $root = Get-WinWardenDataPath -Child Backups
    foreach ($d in Get-ChildItem -LiteralPath $root -Directory -Filter 'Network-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending) {
        if ($d.Name -notmatch '^Network-\d{8}-\d{6}$') { continue }
        $cfg = try { Read-WinWardenJson -Path (Join-Path $d.FullName 'network.json') } catch { $null }
        [pscustomobject]@{
            Name = $d.Name; Path = $d.FullName
            Created = $(if ($cfg) { [string]$cfg.Created } else { '' })
            Adapters = $(if ($cfg) { @($cfg.Adapters).Count } else { 0 })
            WifiProfiles = @(Get-ChildItem -LiteralPath (Join-Path $d.FullName 'wifi') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.xml(\.dpapi)?$' }).Count
        }
    }
}

$script:WinWardenWifiEntropy = [Text.Encoding]::UTF8.GetBytes('WinWarden Wi-Fi backup v1')

function Protect-WinWardenWifiExport {
    <#
        'netsh wlan export key=clear' writes each Wi-Fi key in clear text. Each file is encrypted with DPAPI
        (LocalMachine scope: any administrator of THIS PC can restore it, a copy on another PC is unreadable)
        to <name>.xml.dpapi, and the clear file is overwritten and deleted.
    #>
    param([Parameter(Mandatory)][string]$Folder)
    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue   # already loaded in PowerShell 7
    foreach ($f in Get-ChildItem -LiteralPath $Folder -Filter *.xml -File) {
        $bytes = [IO.File]::ReadAllBytes($f.FullName)
        $enc = [Security.Cryptography.ProtectedData]::Protect($bytes, $script:WinWardenWifiEntropy, [Security.Cryptography.DataProtectionScope]::LocalMachine)
        [IO.File]::WriteAllBytes("$($f.FullName).dpapi", $enc)
        [IO.File]::WriteAllBytes($f.FullName, (New-Object byte[] $bytes.Length))
        Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Unprotect-WinWardenWifiFile {
    <# Decrypts one <name>.xml.dpapi to a clear .xml next to it and returns its path; the caller deletes it. #>
    param([Parameter(Mandatory)][string]$Path)
    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue   # already loaded in PowerShell 7
    $clear = $Path -replace '\.dpapi$', ''
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($Path), $script:WinWardenWifiEntropy, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    [IO.File]::WriteAllBytes($clear, $bytes)
    [Array]::Clear($bytes, 0, $bytes.Length)
    return $clear
}

function Backup-WinWardenNetworkConfig {
    <#
        Saves IP/DNS configuration, Wi-Fi profiles (with keys) and firewall policy before risky repairs.
        The folder is ACL-restricted to Administrators/SYSTEM because Wi-Fi keys are stored in clear text.
    #>
    $dir = Join-Path (Get-WinWardenDataPath -Child Backups) ('Network-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    if (Test-WinWardenAdmin) { Protect-WinWardenFolder -Path $dir }
    else {
        # Not elevated (data in %LOCALAPPDATA%): still private to this account, since Wi-Fi keys are stored in clear text.
        Set-Acl -LiteralPath $dir -AclObject (New-WinWardenLockedAcl -Sid @([Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18', 'S-1-5-32-544')) -ErrorAction Stop
    }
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
    Save-WinWardenJson -InputObject @{ Created = (Get-Date).ToString('o'); Adapters = @($adapters); AllUserWifiProfiles = @(Get-WinWardenAllUserWifiProfileNames) } -Path (Join-Path $dir 'network.json')
    $wifi = Join-Path $dir 'wifi'; New-Item -ItemType Directory -Path $wifi -Force | Out-Null
    # The repair runs only with a complete backup: a failed export used to be ignored.
    $fail = $null
    $o = & { $ErrorActionPreference = 'Continue'; & netsh.exe wlan export profile key=clear folder="$wifi" 2>&1 }
    $wlanOn = (Get-Service -Name WlanSvc -ErrorAction SilentlyContinue).Status -eq 'Running'
    if ($LASTEXITCODE -ne 0 -and $wlanOn) { $fail = "the Wi-Fi profiles could not be exported ($((@($o) -join ' ').Trim()))" }
    $fw = Join-Path $dir 'firewall.wfw'
    $o = & { $ErrorActionPreference = 'Continue'; & netsh.exe advfirewall export "$fw" 2>&1 }
    if (-not $fail -and ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $fw))) { $fail = "the firewall policy could not be exported ($((@($o) -join ' ').Trim()))" }
    if ($fail) {
        try { Remove-WinWardenTreeNoFollow -Path $dir } catch { }
        throw "Network backup failed, so nothing was changed: $fail."
    }
    Write-WinWardenLog -Component 'Backup' -Level OK -Message "Network configuration backed up to $dir"
    # Keep the 5 newest backups: older ones hold Wi-Fi keys that are no longer needed.
    Get-ChildItem (Split-Path $dir -Parent) -Directory -Filter 'Network-*' -ErrorAction SilentlyContinue | Sort-Object Name -Descending |
        Select-Object -Skip 5 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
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
    $t2 = New-ScheduledTaskTrigger -AtLogOn -User (Get-WinWardenTaskUserId); $t2.Delay = 'PT5M'
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    Register-ScheduledTask -TaskPath '\WinWarden\' -TaskName 'Drift Guard' -Action (New-WinWardenPowerShellAction -File $entry -Arguments '-DriftCheck -Notify -Silent') `
        -Trigger @($t1, $t2) -Principal (New-WinWardenTaskPrincipal) -Settings $settings -Description 'WinWarden: detect privacy tweaks reverted by Windows' -Force | Out-Null
}

function Unregister-WinWardenDriftTask { Remove-WinWardenTask -Name 'Drift Guard' }
#endregion

#region State helpers for catalog Exec items (Capture -> Revert puts back the previous value) -----------
function Read-WinWardenWlanConnection {
    <# Read the internet connection's Wi-Fi profile via WinRT. When unavailable, never guess a profile from an SSID. #>
    try {
        [void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]
        $p = [Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()
        if (-not $p -or -not $p.IsWlanConnectionProfile) { return $null }
        $name = [string]$p.ProfileName
        if ([string]::IsNullOrWhiteSpace($name)) { return $null }
    } catch { return $null }

    # An unknown cost is not evidence that the connection is unmetered.
    $cost = $null
    try {
        $type = [string]$p.GetConnectionCost().NetworkCostType
        if ($type -in 'Fixed', 'Variable', 'Unrestricted') { $cost = $type }
    } catch { }
    return [pscustomobject]@{ Profile = $name; Cost = $cost }
}

function Get-WinWardenWlanConnection {
    <#
        Profile name and cost of the current Wi-Fi connection, or $null when they cannot be identified.
        WinRT gives the same answer in every Windows language. PowerShell 7 has no WinRT projection, so there
        the same read-only query runs in Windows PowerShell 5.1 (instead of parsing localized netsh text).
    #>
    if ($PSVersionTable.PSEdition -ne 'Core') { return (Read-WinWardenWlanConnection) }
    $body = ${function:Read-WinWardenWlanConnection}.ToString()
    $script = "function Read-WinWardenWlanConnection {`n$body`n}`n`$r = Read-WinWardenWlanConnection; if (`$r) { `$r | ConvertTo-Json -Compress }"
    try {
        $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
        $json = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc 2>$null
        $code = $LASTEXITCODE; $global:LASTEXITCODE = 0
        if ($code -ne 0 -or -not $json) { return $null }
        $r = ($json -join '') | ConvertFrom-Json
        if (-not $r -or [string]::IsNullOrWhiteSpace([string]$r.Profile)) { return $null }
        $cost = if ([string]$r.Cost -in 'Fixed', 'Variable', 'Unrestricted') { [string]$r.Cost } else { $null }
        return [pscustomobject]@{ Profile = [string]$r.Profile; Cost = $cost }
    } catch { $global:LASTEXITCODE = 0; return $null }
}

function Get-WinWardenWlanUserCost {
    <#
        The cost choice the data usage service stores for one Wi-Fi profile, per adapter:
        HKLM\SOFTWARE\Microsoft\DusmSvc\Profiles\{adapter}\<profile>, value UserCost. 'netsh ... cost=' writes it, so
        Undo puts it back exactly. Returns { Adapter; KeyExists; Exists; Value } for every adapter key. Read-only.
    #>
    param([Parameter(Mandatory)][string]$ProfileName)
    $root = 'HKLM:\SOFTWARE\Microsoft\DusmSvc\Profiles'
    # Read-only probe: no data usage service key means no stored choice.
    foreach ($ad in @(Get-ChildItem -LiteralPath $root -ErrorAction SilentlyContinue)) {
        $k = Get-Item -LiteralPath (Join-Path $ad.PSPath $ProfileName) -ErrorAction SilentlyContinue
        $has = $k -and ($k.GetValueNames() -contains 'UserCost')
        [pscustomobject]@{ Adapter = $ad.PSChildName; KeyExists = [bool]$k; Exists = [bool]$has; Value = $(if ($has) { [int]$k.GetValue('UserCost') } else { $null }) }
    }
}

function Restore-WinWardenWlanUserCost {
    <#
        Puts UserCost of one Wi-Fi profile back as captured by Get-WinWardenWlanUserCost: the value where it existed,
        removed where it did not (with the profile key when netsh created it and it is empty again). Verified.
    #>
    param([Parameter(Mandatory)][string]$ProfileName, [AllowEmptyCollection()][object[]]$Captured)
    $root = 'HKLM:\SOFTWARE\Microsoft\DusmSvc\Profiles'
    $before = @{}; foreach ($c in @($Captured)) { if ($c -and $c.Adapter) { $before[[string]$c.Adapter] = $c } }
    foreach ($now in @(Get-WinWardenWlanUserCost -ProfileName $ProfileName)) {
        $key = Join-Path (Join-Path $root $now.Adapter) $ProfileName
        $was = $before[[string]$now.Adapter]
        if ($was -and $was.Exists) {
            if (-not $now.Exists -or [int]$now.Value -ne [int]$was.Value) { Set-ItemProperty -LiteralPath $key -Name UserCost -Value ([int]$was.Value) -Type DWord -ErrorAction Stop }
            continue
        }
        if ($now.Exists) { Remove-ItemProperty -LiteralPath $key -Name UserCost -ErrorAction Stop }
        if (-not ($was -and $was.KeyExists)) {
            $k = Get-Item -LiteralPath $key -ErrorAction SilentlyContinue   # read-only probe: gone already is fine
            if ($k -and $k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0) { Remove-Item -LiteralPath $key -Force -ErrorAction Stop }
        }
    }
    foreach ($after in @(Get-WinWardenWlanUserCost -ProfileName $ProfileName)) {
        $was = $before[[string]$after.Adapter]
        $want = if ($was -and $was.Exists) { [int]$was.Value } else { $null }
        $have = if ($after.Exists) { [int]$after.Value } else { $null }
        if ($want -ne $have) { throw "The data usage setting of Wi-Fi '$ProfileName' is '$have' after undo, expected '$want'." }
    }
}

function Set-WinWardenWlanCost {
    <# -ProfileName: the profile captured before a change (Undo restores that network, not whichever is connected now). #>
    param([Parameter(Mandatory)][ValidateSet('Default', 'Unrestricted', 'Fixed', 'Variable')][string]$Cost, [string]$ProfileName)
    if (-not $ProfileName) {
        $c = Get-WinWardenWlanConnection
        if (-not $c) { throw 'Could not identify the active Wi-Fi profile; nothing was changed.' }
        $ProfileName = $c.Profile
    }
    # Continue inside: under Stop, Windows PowerShell 5.1 turns netsh's stderr into an error before the exit code is read.
    $out = & { $ErrorActionPreference = 'Continue'; & netsh.exe wlan set profileparameter name="$ProfileName" cost=$Cost 2>&1 }
    if ($LASTEXITCODE -ne 0) { throw "netsh could not change the Wi-Fi profile '$ProfileName': $out" }
}

function Get-WinWardenFirewallProfileValues {
    <# @{ Domain = ...; Private = ...; Public = ... } for one Get-NetFirewallProfile property. #>
    param([Parameter(Mandatory)][string]$Property)
    $h = [ordered]@{}
    foreach ($p in Get-NetFirewallProfile -ErrorAction Stop) { $h[[string]$p.Name] = [string]$p.$Property }
    return [pscustomobject]$h
}

function Set-WinWardenFirewallProfileValues {
    <# Puts back values captured by Get-WinWardenFirewallProfileValues; profiles missing from -Previous get -Default. #>
    param([Parameter(Mandatory)][string]$Property, $Previous, [Parameter(Mandatory)][string]$Default)
    foreach ($name in 'Domain', 'Private', 'Public') {
        $v = if ($Previous -and $Previous.$name) { [string]$Previous.$name } else { $Default }
        $arg = @{ Name = $name; ErrorAction = 'Stop' }; $arg[$Property] = $v
        Set-NetFirewallProfile @arg
    }
}

function Get-WinWardenFirewallLoggingState {
    <# What Net.FirewallLogging changes, per profile: LogBlocked and the log size. #>
    return [pscustomobject]@{
        LogBlocked = Get-WinWardenFirewallProfileValues -Property LogBlocked
        LogMaxSizeKilobytes = Get-WinWardenFirewallProfileValues -Property LogMaxSizeKilobytes
    }
}

function Restore-WinWardenFirewallLogging {
    <#
        Puts LogBlocked and the log size back per profile, then reads them back. Snapshots from WinWarden 1.1.3 and
        older hold only LogBlocked (the size then goes back to 4096 KB, the Windows default).
    #>
    param($Captured)
    $isNew = $Captured -and $Captured.PSObject.Properties['LogMaxSizeKilobytes']
    $blocked = if ($isNew) { $Captured.LogBlocked } else { $Captured }
    $size = if ($isNew) { $Captured.LogMaxSizeKilobytes } else { $null }
    foreach ($name in 'Domain', 'Private', 'Public') {
        $lb = if ($blocked -and $blocked.$name) { [string]$blocked.$name } else { 'False' }
        $kb = if ($size -and $size.$name) { [uint64]$size.$name } else { [uint64]4096 }
        Set-NetFirewallProfile -Name $name -LogBlocked $lb -LogMaxSizeKilobytes $kb -ErrorAction Stop
        $now = Get-NetFirewallProfile -Name $name -ErrorAction Stop
        if ([string]$now.LogBlocked -ne $lb -or [uint64]$now.LogMaxSizeKilobytes -ne $kb) {
            throw "Firewall profile $name logging is LogBlocked=$($now.LogBlocked), size=$($now.LogMaxSizeKilobytes) KB after undo; expected $lb, $kb KB."
        }
    }
}

function Get-WinWardenReservedStorageState {
    <# Reserved storage state plus the registry value Set-WindowsReservedStorageState leaves behind (MiscPolicyInfo). #>
    $k = Get-Item -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager' -ErrorAction Stop
    return [pscustomobject]@{
        State          = [string](Get-WindowsReservedStorageState -ErrorAction Stop).ReservedStorageState
        MiscPolicyInfo = $(if ($k.GetValueNames() -contains 'MiscPolicyInfo') { [int]$k.GetValue('MiscPolicyInfo') } else { $null })
    }
}

function Restore-WinWardenReservedStorage {
    <#
        Turns reserved storage on again, then puts MiscPolicyInfo back as it was (Set-WindowsReservedStorageState
        writes it; it did not exist before on a default install). Verified by reading both back.
    #>
    param($Captured)
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\ReserveManager'
    Set-WindowsReservedStorageState -State Enabled -ErrorAction Stop
    if ($Captured -and $Captured.PSObject.Properties['MiscPolicyInfo']) {
        $k = Get-Item -LiteralPath $key -ErrorAction Stop
        if ($null -eq $Captured.MiscPolicyInfo) {
            if ($k.GetValueNames() -contains 'MiscPolicyInfo') { Remove-ItemProperty -LiteralPath $key -Name MiscPolicyInfo -ErrorAction Stop }
        } else {
            Set-ItemProperty -LiteralPath $key -Name MiscPolicyInfo -Value ([int]$Captured.MiscPolicyInfo) -Type DWord -ErrorAction Stop
        }
    }
    $now = Get-WinWardenReservedStorageState
    if ($now.State -ne 'Enabled') { throw "Reserved storage is '$($now.State)' after undo, expected Enabled." }
    if ($Captured -and $Captured.PSObject.Properties['MiscPolicyInfo'] -and $now.MiscPolicyInfo -ne $Captured.MiscPolicyInfo) {
        throw "MiscPolicyInfo is '$($now.MiscPolicyInfo)' after undo, expected '$($Captured.MiscPolicyInfo)'."
    }
}

function Get-WinWardenNetbiosOptions {
    <# NetbiosOptions per network interface (missing value = 0, "use DHCP setting"). #>
    $h = [ordered]@{}
    foreach ($k in Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces' -ErrorAction Stop) {
        $v = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).NetbiosOptions
        $h[$k.PSChildName] = if ($null -eq $v) { 0 } else { [int]$v }
    }
    return [pscustomobject]$h
}

function Restore-WinWardenNetbiosOptions {
    param($Previous)
    foreach ($k in Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Services\NetBT\Parameters\Interfaces' -ErrorAction Stop) {
        $v = if ($Previous -and $null -ne $Previous.($k.PSChildName)) { [int]$Previous.($k.PSChildName) } else { 0 }
        Set-ItemProperty -LiteralPath $k.PSPath -Name NetbiosOptions -Value $v -Type DWord -ErrorAction Stop
    }
}

$script:WinWardenGuidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
function Get-WinWardenActivePowerScheme { return [regex]::Match(((powercfg.exe /getactivescheme) -join ' '), $script:WinWardenGuidPattern).Value.ToLowerInvariant() }

function Enable-WinWardenUltimatePlan {
    <# Creates the Ultimate Performance plan once (its GUID is remembered) and activates it. #>
    $key = 'HKLM:\SOFTWARE\WinWarden'
    $g = (Get-ItemProperty $key -ErrorAction SilentlyContinue).UltimatePlan
    if (-not $g -or -not ((powercfg.exe /list) -match [regex]::Escape($g))) {
        $o = powercfg.exe /duplicatescheme e9a42b02-d5df-448d-aa00-03f14749eb61
        $g = [regex]::Match(($o -join ' '), $script:WinWardenGuidPattern).Value
        if (-not $g) { throw 'Could not create the power plan.' }
        New-Item -Path $key -Force | Out-Null
        Set-ItemProperty -Path $key -Name UltimatePlan -Value $g
    }
    powercfg.exe /setactive $g
}

function Test-WinWardenUltimatePlan {
    $g = (Get-ItemProperty 'HKLM:\SOFTWARE\WinWarden' -ErrorAction SilentlyContinue).UltimatePlan
    if (-not $g) { return $false }
    return ((Get-WinWardenActivePowerScheme) -eq $g.ToLowerInvariant())
}

function Disable-WinWardenUltimatePlan {
    <# Re-activates the previous plan (Balanced when unknown) and deletes the plan WinWarden created. #>
    param([string]$Previous)
    $key = 'HKLM:\SOFTWARE\WinWarden'
    $g = (Get-ItemProperty $key -ErrorAction SilentlyContinue).UltimatePlan
    $target = if ($Previous -and $Previous -match "^$script:WinWardenGuidPattern$" -and $Previous -ne $g -and ((powercfg.exe /list) -match [regex]::Escape($Previous))) { $Previous } else { '381b4222-f694-41f0-9685-ff5bb260df2e' }
    powercfg.exe /setactive $target
    if ($g) {
        powercfg.exe /delete $g | Out-Null
        Remove-ItemProperty -Path $key -Name UltimatePlan -ErrorAction SilentlyContinue
    }
}
#endregion
