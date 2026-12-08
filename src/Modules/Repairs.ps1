<#
    Modules/Repairs.ps1 : handlers for 'Repair' catalog items (Invoke-WinWardenRepair_<Handler>).

    Repairs are one-shot operations. They are journaled by Invoke-WinWardenRepair, and the risky network
    ones get an automatic network backup first (catalog flag "BackupNetwork": true).
    Each handler throws on failure and returns a short text summary on success.
#>

function Invoke-WinWardenNative {
    <# Runs a native command, logs its output, throws on a non-zero exit code (unless allowed). #>
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$Arguments = @(), [int[]]$AllowedExitCodes = @(0))
    Write-WinWardenLog -Component 'Repair' -Message "> $FilePath $($Arguments -join ' ')"
    $out = & $FilePath @Arguments 2>&1 | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() }
    $code = $LASTEXITCODE
    foreach ($l in @($out | Select-Object -Last 15)) { Write-WinWardenLog -Component 'Repair' -Level DEBUG -Message ($l -replace "`0", '') }
    if ($code -notin $AllowedExitCodes) { throw "$FilePath exited with code $code" }
    return (@($out) -join "`n") -replace "`0", ''
}

function Assert-WinWardenRepairUser {
    <#
        Per-user repairs work on the signed-in user's settings. Nobody signed in (session 0, remoting) means there is
        no user to repair; -NoOtherAccount refuses an elevated run under another administrator account, for repairs
        that start the user's own programs (never started on behalf of another user).
    #>
    param([switch]$NoOtherAccount)
    $u = Get-WinWardenSignedInUser
    if (-not $u.Interactive) { throw 'This repair changes the signed-in user''s settings, and nobody is signed in to this session.' }
    if ($NoOtherAccount -and $u.Other) { throw "This repair must run in $($u.UserName)'s own account: WinWarden is running as another administrator." }
    return $u
}

#region Apps ------------------------------------------------------------------------------------
function Invoke-WinWardenRepair_RemoveOneDrive {
    param($Item)
    # OneDrive is installed per user: its uninstaller must run as that user, never for them from another account.
    Assert-WinWardenRepairUser -NoOtherAccount | Out-Null
    # Read-only probe / best effort: OneDrive not running is fine; a process that will not stop makes the uninstaller fail loudly.
    Get-Process OneDrive -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    $uninst = (Get-ItemProperty -LiteralPath (Get-WinWardenUserRegistryPath -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\OneDriveSetup.exe') -ErrorAction SilentlyContinue).UninstallString
    if ($uninst -and $uninst -match '^"?([^"]+\.exe)"?\s*(.*)$') {
        Invoke-WinWardenNative -FilePath $Matches[1] -Arguments ($Matches[2] -split '\s+' | Where-Object { $_ }) | Out-Null
    } else {
        $setup = @("$env:SystemRoot\System32\OneDriveSetup.exe", "$env:SystemRoot\SysWOW64\OneDriveSetup.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
        if (-not $setup) { throw 'OneDrive is not installed (no uninstaller found).' }
        Invoke-WinWardenNative -FilePath $setup -Arguments '/uninstall' | Out-Null
    }
    # Stop the installer from running for new users.
    try {
        $root = Mount-WinWardenHive -Name 'Default' -DatFile (Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT')
        $run = "Registry::$root\Software\Microsoft\Windows\CurrentVersion\Run"
        if ($null -ne (Get-ItemProperty -LiteralPath $run -Name 'OneDriveSetup' -ErrorAction SilentlyContinue)) {   # read-only probe
            Remove-ItemProperty -LiteralPath $run -Name 'OneDriveSetup' -ErrorAction Stop
        }
    } finally { Dismount-WinWardenHives }
    return 'OneDrive uninstalled. Your OneDrive folder and its local files were kept.'
}

function Invoke-WinWardenRepair_RemoveEdge {
    param($Item)
    $setup = Get-ChildItem "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\*\Installer\setup.exe" -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending | Select-Object -First 1
    if (-not $setup) { throw 'Microsoft Edge (browser) is not installed.' }
    # Edge only allows a system-level uninstall when this policy is set, and checks for the legacy
    # Edge stub; a temporary empty stub unlocks the official uninstaller (same approach as WinUtil).
    New-Item 'HKLM:\SOFTWARE\Microsoft\EdgeUpdateDev' -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\EdgeUpdateDev' -Name AllowUninstall -Value 1 -Type DWord
    $stubDir = Join-Path $env:SystemRoot 'SystemApps\Microsoft.MicrosoftEdge_8wekyb3d8bbwe'
    $stub = Join-Path $stubDir 'MicrosoftEdge.exe'
    $createdStub = $false; $createdDir = $false
    if (-not (Test-Path $stub)) {
        if (-not (Test-Path $stubDir)) { New-Item -ItemType Directory -Path $stubDir -Force | Out-Null; $createdDir = $true }
        New-Item -ItemType File -Path $stub -Force | Out-Null; $createdStub = $true
    }
    try {
        Get-Process msedge -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
        # No --delete-profile: bookmarks, passwords and history stay in %LOCALAPPDATA%\Microsoft\Edge\User Data
        # (the Privacy cleaner can remove history and cookies; another browser can import the rest).
        Invoke-WinWardenNative -FilePath $setup.FullName -Arguments '--uninstall', '--system-level', '--force-uninstall' -AllowedExitCodes 0, 19 | Out-Null
    } finally {
        if ($createdStub) { Remove-Item $stub -Force -ErrorAction SilentlyContinue }
        if ($createdDir) { Remove-Item $stubDir -Recurse -Force -ErrorAction SilentlyContinue }
        # The unlock is only needed while the uninstaller runs.
        Remove-ItemProperty 'HKLM:\SOFTWARE\Microsoft\EdgeUpdateDev' -Name AllowUninstall -ErrorAction SilentlyContinue
    }
    # Ask Edge Update not to reinstall the browser.
    New-Item 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate' -Force -ErrorAction SilentlyContinue | Out-Null
    Set-ItemProperty 'HKLM:\SOFTWARE\Microsoft\EdgeUpdate' -Name DoNotUpdateToEdgeWithChromium -Value 1 -Type DWord
    if (Test-Path "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe") { throw 'The Edge uninstaller ran but msedge.exe is still present.' }
    return 'Microsoft Edge removed. WebView2 runtime kept.'
}

function Invoke-WinWardenRepair_WingetUpgradeAll {
    param($Item)
    if (-not (Get-Command winget.exe -ErrorAction SilentlyContinue)) { throw 'winget is not available. Install "App Installer" from the Microsoft Store.' }
    $out = Invoke-WinWardenNative -FilePath 'winget.exe' -Arguments 'upgrade', '--all', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity' -AllowedExitCodes 0, -1978335189
    # The full list of what was upgraded is kept (the log only holds the last lines).
    $file = Join-Path (Get-WinWardenDataPath -Child Reports) ('winget-upgrade-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.txt')
    Set-Content -LiteralPath $file -Value $out -Encoding UTF8
    return "$(@($out -split "`n" | Select-Object -Last 3) -join "`n")`nFull output: $file"
}
#endregion

#region Maintenance -----------------------------------------------------------------------------
function Invoke-WinWardenRepair_CleanTemp {
    param($Item)
    $limit = (Get-Date).AddDays(-1); $freed = 0L; $count = 0
    foreach ($dir in @($env:TEMP, (Join-Path $env:SystemRoot 'Temp')) | Select-Object -Unique) {
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -Force -File -ErrorAction SilentlyContinue) {
            if ($f.LastWriteTime -ge $limit) { continue }
            $len = $f.Length
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $freed += $len; $count++ } catch { }
        }
        Get-ChildItem -LiteralPath $dir -Recurse -Force -Directory -ErrorAction SilentlyContinue | Sort-Object FullName -Descending |
            Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) } | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    return "Removed $count file(s), freed $([math]::Round($freed / 1MB, 1)) MB."
}

$script:WinWardenCleanupSlot = 6543   # cleanmgr /sagerun slot: value StateFlags6543 under each VolumeCaches handler
$script:WinWardenCleanupHandlers = @(  # never Downloads, Recycle Bin or Previous Installations
    'Thumbnail Cache', 'Windows Error Reporting Files', 'Delivery Optimization Files', 'Temporary Setup Files',
    'Setup Log Files', 'Windows Upgrade Log Files', 'Old ChkDsk Files', 'System error memory dump files',
    'System error minidump files', 'D3D Shader Cache', 'Diagnostic Data Viewer database files', 'Temporary Sync Files')

function Invoke-WinWardenRepair_DiskCleanup {
    # /VERYLOWDISK (used before 1.1.3) ends with a "space freed" dialog that waits for a click; started hidden it
    # hung until the 30-minute timeout. /sagerun runs the categories ticked under our slot and closes by itself.
    param($Item)
    $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    $flag = 'StateFlags{0:D4}' -f $script:WinWardenCleanupSlot
    $prev = [ordered]@{}
    try {
        foreach ($n in $script:WinWardenCleanupHandlers) {
            $k = Join-Path $root $n
            if (-not (Test-Path -LiteralPath $k)) { continue }
            $prev[$k] = (Get-ItemProperty -LiteralPath $k -Name $flag -ErrorAction SilentlyContinue).$flag
            Set-ItemProperty -LiteralPath $k -Name $flag -Value 2 -Type DWord
        }
        if (-not $prev.Count) { throw 'No Disk Cleanup categories were found on this PC.' }
        Write-WinWardenLog -Component 'Repair' -Message "> cleanmgr.exe /sagerun:$($script:WinWardenCleanupSlot) ($($prev.Count) categories)"
        $p = Start-Process -FilePath 'cleanmgr.exe' -ArgumentList "/sagerun:$($script:WinWardenCleanupSlot)" -PassThru -WindowStyle Hidden
        $null = $p.Handle   # Windows PowerShell 5.1 loses the exit state without a cached handle
        if (-not $p.WaitForExit(1800000)) { throw 'Disk Cleanup did not finish within 30 minutes; it keeps running in the background (cleanmgr.exe).' }
    } finally {
        # Put back whatever the slot held before (normally nothing), so no StateFlags value is left behind.
        foreach ($k in $prev.Keys) {
            if ($null -eq $prev[$k]) { Remove-ItemProperty -LiteralPath $k -Name $flag -ErrorAction SilentlyContinue }
            else { Set-ItemProperty -LiteralPath $k -Name $flag -Value $prev[$k] -Type DWord -ErrorAction SilentlyContinue }
        }
    }
    return "Disk Cleanup finished ($($prev.Count) categories)."
}

function Invoke-WinWardenRepair_ComponentCleanup {
    param($Item)
    return (Invoke-WinWardenNative -FilePath 'dism.exe' -Arguments '/Online', '/Cleanup-Image', '/StartComponentCleanup', '/NoRestart')
}

function Invoke-WinWardenRepair_SystemRepair {
    param($Item)
    $a = Invoke-WinWardenNative -FilePath 'dism.exe' -Arguments '/Online', '/Cleanup-Image', '/RestoreHealth', '/NoRestart'
    # sfc writes UTF-16; exit code 0 = no violations, 1 = repaired; anything else is reported by the caller.
    $b = Invoke-WinWardenNative -FilePath 'sfc.exe' -Arguments '/scannow' -AllowedExitCodes 0, 1
    return "$a`n$b"
}

function Invoke-WinWardenRepair_ResetWindowsUpdate {
    param($Item)
    $services = 'wuauserv', 'bits', 'cryptsvc', 'msiserver', 'UsoSvc'
    foreach ($s in $services) { Stop-Service -Name $s -Force -ErrorAction SilentlyContinue }
    $stamp = (Get-Date).ToString('yyyyMMddHHmmss')
    $renamed = @()
    try {
        foreach ($p in @("$env:SystemRoot\SoftwareDistribution", "$env:SystemRoot\System32\catroot2")) {
            if (Test-Path $p) {
                $new = (Split-Path $p -Leaf) + ".bak-$stamp"
                Rename-Item -LiteralPath $p -NewName $new -ErrorAction Stop
                $renamed += [pscustomobject]@{ Old = $p; New = Join-Path (Split-Path $p -Parent) $new }
            }
        }
    } catch {
        # Put back what was already renamed so Windows Update keeps its history if the second rename fails.
        foreach ($r in $renamed) { if (-not (Test-Path $r.Old)) { Rename-Item -LiteralPath $r.New -NewName (Split-Path $r.Old -Leaf) -ErrorAction SilentlyContinue } }
        throw "Could not rename the update caches (a file is in use): $($_.Exception.Message)"
    } finally {
        # Services always come back, whether the renames worked or not.
        foreach ($s in $services) { Start-Service -Name $s -ErrorAction SilentlyContinue }
    }
    return "Update caches renamed with suffix .bak-$stamp (delete them later to free space)."
}

function Invoke-WinWardenRepair_CreateRestorePoint {
    param($Item)
    if (-not (New-WinWardenRestorePoint -Description 'WinWarden manual restore point')) { throw 'Restore point could not be created (see log).' }
    return 'Restore point created.'
}
#endregion

#region Network repairs -------------------------------------------------------------------------
function Invoke-WinWardenRepair_FlushDns {
    param($Item)
    Clear-DnsClientCache
    return 'DNS cache cleared.'
}

function Invoke-WinWardenRepair_RenewIp {
    param($Item)
    Invoke-WinWardenNative -FilePath 'ipconfig.exe' -Arguments '/release' -AllowedExitCodes 0, 1 | Out-Null
    Invoke-WinWardenNative -FilePath 'ipconfig.exe' -Arguments '/renew' -AllowedExitCodes 0, 1 | Out-Null
    Clear-DnsClientCache
    return 'DHCP leases released and renewed.'
}

function Invoke-WinWardenRepair_ClearNetCaches {
    param($Item)
    Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'interface', 'ip', 'delete', 'arpcache' | Out-Null
    Invoke-WinWardenNative -FilePath 'nbtstat.exe' -Arguments '-R' -AllowedExitCodes 0, 1 | Out-Null
    return 'ARP and NetBIOS caches cleared.'
}

function Invoke-WinWardenRepair_RestartAdapters {
    param($Item)
    $up = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' })
    if (-not $up) { throw 'No connected physical adapter.' }
    $up | Restart-NetAdapter -Confirm:$false
    return "Restarted: $(($up.Name) -join ', ')"
}

function Invoke-WinWardenRepair_RestartNetServices {
    param($Item)
    foreach ($s in 'Dhcp', 'NlaSvc', 'WlanSvc') {
        if (Get-Service -Name $s -ErrorAction SilentlyContinue) { Restart-Service -Name $s -Force -ErrorAction SilentlyContinue }
    }
    return 'Network services restarted.'
}

function Invoke-WinWardenRepair_ResetProxy {
    param($Item)
    Assert-WinWardenRepairUser | Out-Null
    $k = Get-WinWardenUserRegistryPath -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    # Not undoable: the old proxy values are written to the log so they can be set again by hand.
    $old = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue   # read-only probe
    if ($old) { Write-WinWardenLog -Component 'Repair' -Message "Proxy before reset: ProxyEnable=$($old.ProxyEnable) ProxyServer=$($old.ProxyServer) AutoConfigURL=$($old.AutoConfigURL)" }
    Set-ItemProperty -LiteralPath $k -Name ProxyEnable -Value 0 -Type DWord -ErrorAction Stop
    foreach ($n in 'ProxyServer', 'AutoConfigURL') {
        if ($old -and $null -ne $old.$n) { Remove-ItemProperty -LiteralPath $k -Name $n -ErrorAction Stop }
    }
    Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'winhttp', 'reset', 'proxy' | Out-Null
    return 'User and system proxy reset to direct connection.'
}

function Invoke-WinWardenRepair_FixNcsi {
    param($Item)
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Services\NlaSvc\Parameters\Internet'
    $vals = @{
        EnableActiveProbing = 1; ActiveWebProbeHost = 'www.msftconnecttest.com'; ActiveWebProbePath = 'connecttest.txt'
        ActiveWebProbeContent = 'Microsoft Connect Test'; ActiveDnsProbeHost = 'dns.msftncsi.com'; ActiveDnsProbeContent = '131.107.255.255'
        ActiveWebProbeHostV6 = 'ipv6.msftconnecttest.com'; ActiveDnsProbeHostV6 = 'dns.msftncsi.com'; ActiveDnsProbeContentV6 = 'fd3e:4f5a:5b81::1'
    }
    foreach ($n in $vals.Keys) {
        $type = if ($vals[$n] -is [int]) { 'DWord' } else { 'String' }
        Set-ItemProperty -Path $k -Name $n -Value $vals[$n] -Type $type -ErrorAction Stop
    }
    $pol = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\NetworkConnectivityStatusIndicator'
    if ($null -ne (Get-ItemProperty -Path $pol -Name NoActiveProbe -ErrorAction SilentlyContinue)) {   # read-only probe
        Remove-ItemProperty -Path $pol -Name NoActiveProbe -ErrorAction Stop
    }
    # The settings are already written; a service that does not restart picks them up at the next start.
    try { Restart-Service NlaSvc -Force -ErrorAction Stop }
    catch { Write-WinWardenLog -Component 'Repair' -Level WARN -Message "Network Location Awareness did not restart ($($_.Exception.Message)); the fix applies after a restart." }
    return 'Connectivity check settings restored.'
}

function Invoke-WinWardenRepair_FixDiscovery {
    param($Item)
    foreach ($s in 'FDResPub', 'fdPHost', 'SSDPSRV', 'upnphost') {
        if (Get-Service $s -ErrorAction SilentlyContinue) {   # read-only probe: absent on some editions
            $was = (Get-WinWardenServiceState -Action ([pscustomobject]@{ Name = $s })).StartupType
            Write-WinWardenLog -Component 'Repair' -Message "Service $s startup type before the change: $was"
            Set-Service -Name $s -StartupType $(if ($s -eq 'FDResPub') { 'Automatic' } else { 'Manual' }) -ErrorAction Stop
            try { Start-Service -Name $s -ErrorAction Stop }
            catch { Write-WinWardenLog -Component 'Repair' -Level WARN -Message "Service $s did not start: $($_.Exception.Message)" }
        }
    }
    # '@FirewallAPI.dll,-32752' is the language-independent id of the "Network Discovery" rule group.
    Get-NetFirewallRule -Group '@FirewallAPI.dll,-32752' -ErrorAction Stop | Where-Object { $_.Profile -match 'Private' } | Enable-NetFirewallRule -ErrorAction Stop
    return 'Network discovery enabled for private networks.'
}

function Invoke-WinWardenRepair_TimeSync {
    param($Item)
    Set-Service w32time -StartupType Manual -ErrorAction Stop
    Start-Service w32time -ErrorAction Stop
    # Keep a record of the configuration being replaced (w32tm /query output, written to the log).
    try { Write-WinWardenLog -Component 'Repair' -Message ("Windows Time configuration before the change:`n" + ((& w32tm.exe /query /configuration 2>&1 | Select-Object -First 60) -join "`n")) } catch { }
    if ((Get-WinWardenEnvironment).PartOfDomain) {
        # Domain members must follow the domain hierarchy (Kerberos breaks with a 5-minute clock skew).
        Invoke-WinWardenNative -FilePath 'w32tm.exe' -Arguments '/config', '/syncfromflags:domhier', '/update' | Out-Null
    } else {
        Invoke-WinWardenNative -FilePath 'w32tm.exe' -Arguments '/config', '/manualpeerlist:pool.ntp.org,0x8 time.windows.com,0x8', '/syncfromflags:manual', '/update' | Out-Null
    }
    Restart-Service w32time -Force
    return (Invoke-WinWardenNative -FilePath 'w32tm.exe' -Arguments '/resync', '/force' -AllowedExitCodes 0, 1)
}

function Invoke-WinWardenRepair_DnsAutomatic {
    param($Item)
    $up = @(Get-WinWardenDnsAdapters)
    foreach ($a in $up) { Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ResetServerAddresses }
    Clear-DnsClientCache
    return "DNS reset to automatic on: $(($up.Name) -join ', ')"
}

function Invoke-WinWardenRepair_WinsockReset { param($Item) Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'winsock', 'reset' }

function Invoke-WinWardenRepair_TcpIpReset {
    param($Item)
    $a = Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'int', 'ip', 'reset' -AllowedExitCodes 0, 1
    $b = Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'int', 'ipv6', 'reset' -AllowedExitCodes 0, 1
    return "$a`n$b"
}

function Invoke-WinWardenRepair_FirewallReset { param($Item) Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'advfirewall', 'reset' }

function Invoke-WinWardenRepair_RemoveGhostAdapters {
    param($Item)
    $ghosts = @(Get-PnpDevice -Class Net -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Unknown' })
    if ($ghosts) { Write-WinWardenLog -Component 'Repair' -Message "Disconnected adapters to remove: $(($ghosts | ForEach-Object { $_.FriendlyName }) -join '; ')" }
    foreach ($g in $ghosts) {
        Invoke-WinWardenNative -FilePath 'pnputil.exe' -Arguments '/remove-device', $g.InstanceId -AllowedExitCodes 0, 3010 | Out-Null
        Write-WinWardenLog -Component 'Repair' -Message "Removed ghost adapter: $($g.FriendlyName)"
    }
    return "Removed $($ghosts.Count) ghost adapter(s)."
}

function Invoke-WinWardenRepair_RestoreNetworkBackup {
    <# Options.Backup = name of the backup to restore (Network-yyyyMMdd-HHmmss); the newest one otherwise. #>
    param($Item, [hashtable]$Options)
    $all = @(Get-WinWardenNetworkBackups)
    if (-not $all.Count) { throw 'No network backup found.' }
    if ($Options -and $Options.Backup) {
        $pick = @($all | Where-Object { $_.Name -eq [string]$Options.Backup })   # exact name only: never a path
        if (-not $pick.Count) { throw "Network backup '$($Options.Backup)' not found. Available: $(($all.Name) -join ', ')" }
    } else { $pick = @($all[0]) }
    $dir = Get-Item -LiteralPath $pick[0].Path
    $cfg = Read-WinWardenJson -Path (Join-Path $dir.FullName 'network.json')
    # Every step is tried; failures are collected and reported together, never dropped.
    $errors = New-Object System.Collections.Generic.List[string]
    $step = { param($What, [scriptblock]$Do) try { & $Do } catch { $errors.Add("$What : $($_.Exception.Message)"); Write-WinWardenLog -Component 'Repair' -Level ERROR -Message "$What : $($_.Exception.Message)" } }
    foreach ($a in @($cfg.Adapters)) {
        $now = Get-NetAdapter -Physical | Where-Object { $_.InterfaceGuid -eq $a.Guid -or $_.MacAddress -eq $a.Mac } | Select-Object -First 1
        if (-not $now) { Write-WinWardenLog -Component 'Repair' -Level WARN -Message "Adapter '$($a.Name)' not present - skipped."; continue }
        $idx = $now.ifIndex
        if ($a.Dhcp -eq 'Disabled' -and @($a.StaticIPv4).Count) {
            & $step "Static IPv4 on '$($a.Name)'" {
                Set-NetIPInterface -InterfaceIndex $idx -Dhcp Disabled -ErrorAction Stop
                # Read-only probe: an adapter without IPv4 addresses has nothing to remove.
                $cur = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue)
                if ($cur.Count) { $cur | Remove-NetIPAddress -Confirm:$false -ErrorAction Stop }
                $gw = @($a.Gateway) | Select-Object -First 1
                foreach ($ip in @($a.StaticIPv4)) {
                    $p = @{ InterfaceIndex = $idx; IPAddress = $ip.IPAddress; PrefixLength = $ip.PrefixLength; ErrorAction = 'Stop' }
                    if ($gw) { $p.DefaultGateway = $gw; $gw = $null }
                    New-NetIPAddress @p | Out-Null
                }
            }
        }
        elseif ($a.Dhcp -eq 'Enabled') {
            # The adapter used DHCP when the backup was taken: drop static addresses set since then.
            $ipif = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue   # read-only probe
            if ($ipif -and $ipif.Dhcp -eq 'Disabled') {
                & $step "DHCP on '$($a.Name)'" {
                    $cur = @(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue)   # read-only probe
                    if ($cur.Count) { $cur | Remove-NetIPAddress -Confirm:$false -ErrorAction Stop }
                    $routes = @(Get-NetRoute -InterfaceIndex $idx -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)   # read-only probe
                    if ($routes.Count) { $routes | Remove-NetRoute -Confirm:$false -ErrorAction Stop }
                    Set-NetIPInterface -InterfaceIndex $idx -Dhcp Enabled -ErrorAction Stop
                }
            }
        }
        # DnsV4/DnsV6 only hold static servers: none means the adapter got DNS automatically (DHCP).
        $dns = @(@($a.DnsV4) + @($a.DnsV6) | Where-Object { $_ })
        & $step "DNS on '$($a.Name)'" {
            if ($dns.Count) { Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $dns -ErrorAction Stop }
            else { Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction Stop }
        }
    }
    # Each Wi-Fi profile goes back with the scope it had: all users, or only the user running the restore.
    # Backups made before 1.1.2 did not record the scope; those profiles are added for all users as before.
    # Backups from 1.1.4 on hold DPAPI-encrypted files (.xml.dpapi); each is decrypted only for the import.
    $allUser = if ($cfg.PSObject.Properties['AllUserWifiProfiles']) { @($cfg.AllUserWifiProfiles) } else { $null }
    $wifiFiles = @(Get-ChildItem -LiteralPath (Join-Path $dir.FullName 'wifi') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '\.xml(\.dpapi)?$' })   # no folder = no profiles
    foreach ($x in $wifiFiles) {
        $clear = $null
        & $step "Wi-Fi profile $($x.Name)" {
            $file = $x.FullName
            if ($x.Name -like '*.dpapi') { $clear = Unprotect-WinWardenWifiFile -Path $x.FullName; $file = $clear }
            try {
                $scope = 'all'
                if ($null -ne $allUser) {
                    $name = try { [string]([xml](Get-Content -LiteralPath $file -Raw -Encoding UTF8)).WLANProfile.name } catch { '' }
                    if ($name -and $name -notin $allUser) { $scope = 'current' }
                }
                $out = & netsh.exe wlan add profile filename="$file" user=$scope 2>&1
                if ($LASTEXITCODE -ne 0) { throw "netsh exit code $LASTEXITCODE : $((@($out) | Select-Object -Last 1))" }
                Write-WinWardenLog -Component 'Repair' -Level DEBUG -Message "Wi-Fi profile $($x.Name) restored (user=$scope)."
            } finally {
                if ($clear -and (Test-Path -LiteralPath $clear)) { Remove-Item -LiteralPath $clear -Force -ErrorAction Stop }
            }
        }
    }
    $fw = Join-Path $dir.FullName 'firewall.wfw'
    if (Test-Path $fw) { & $step 'Firewall policy' { Invoke-WinWardenNative -FilePath 'netsh.exe' -Arguments 'advfirewall', 'import', $fw | Out-Null } }
    if ($errors.Count) { throw "Restored from $($dir.Name) with $($errors.Count) error(s): $($errors -join ' | ')" }
    return "Restored network settings from $($dir.Name)."
}

function Invoke-WinWardenRepair_FullNetworkReset { param($Item) Invoke-WinWardenNative -FilePath 'netcfg.exe' -Arguments '-d' }
#endregion

#region Backup ----------------------------------------------------------------------------------
function Invoke-WinWardenRepair_DriverBackup {
    param($Item)
    $dest = Join-Path (Get-WinWardenDataPath -Child Backups) ('Drivers-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    $d = @(Export-WindowsDriver -Online -Destination $dest -ErrorAction Stop)
    return "Exported $($d.Count) driver(s) to $dest"
}

function Invoke-WinWardenRepair_ExportAssociations {
    param($Item)
    $file = Join-Path (Get-WinWardenDataPath -Child Backups) ('AppAssociations-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.xml')
    Invoke-WinWardenNative -FilePath 'dism.exe' -Arguments '/Online', "/Export-DefaultAppAssociations:$file" | Out-Null
    return "Saved to $file"
}
#endregion
