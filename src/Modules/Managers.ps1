<#
    Modules/Managers.ps1 : interactive system managers (Services, Startup & tasks, Context menu, Hosts).

    Every change goes through Invoke-WinWardenAdhoc, i.e. the normal snapshot engine: each change is its
    own session in History and can be undone exactly like a catalog tweak.
#>

#region Services --------------------------------------------------------------------------------
# Services whose start type WinWarden refuses to lower: changing them can leave Windows unbootable,
# without networking, without security or without a working sign-in.
$script:WinWardenCriticalServices = @(
    'RpcSs', 'RpcEptMapper', 'DcomLaunch', 'LSM', 'BrokerInfrastructure', 'SamSs', 'EventLog', 'Winmgmt', 'PlugPlay',
    'Power', 'ProfSvc', 'Schedule', 'SENS', 'SystemEventsBroker', 'UserManager', 'CoreMessagingRegistrar', 'gpsvc',
    'BFE', 'mpssvc', 'WinDefend', 'SecurityHealthService', 'wscsvc', 'CryptSvc', 'KeyIso', 'VaultSvc', 'Netlogon',
    'Dhcp', 'Dnscache', 'nsi', 'NlaSvc', 'netprofm', 'LanmanWorkstation', 'AudioSrv', 'AudioEndpointBuilder',
    'Themes', 'TrustedInstaller', 'msiserver', 'StateRepository', 'AppXSvc', 'ClipSVC', 'TokenBroker', 'wuauserv', 'WaaSMedicSvc'
)

function Get-WinWardenChangedServiceNames {
    <# Service names WinWarden currently has changed (active, not undone), from session snapshots. #>
    $names = @{}
    foreach ($s in Get-WinWardenSessions) {
        if ($s.Mode -ne 'Apply' -or $s.Status -eq 'RolledBack') { continue }
        $snap = Join-Path $s.Dir 'snapshot.json'
        if (-not (Test-Path -LiteralPath $snap)) { continue }
        foreach ($e in @(Read-WinWardenJson -Path $snap)) {
            if ($e.Type -eq 'Service' -and -not $e.Failed -and $e.ItemId -notin @($s.UndoneItems)) { $names[$e.Action.Name] = $true }
        }
    }
    return $names
}

function Test-WinWardenMicrosoftBinary {
    <# True when the service binary (or, for svchost services, its ServiceDll) is published by Microsoft. #>
    param([string]$CommandLine, [string]$ServiceName)
    $exe = if ($CommandLine -match '^\s*"([^"]+)"') { $Matches[1] } elseif ($CommandLine -match '^\s*(\S+?\.(exe|sys))') { $Matches[1] } else { ($CommandLine -split '\s+')[0] }
    $exe = [Environment]::ExpandEnvironmentVariables($exe) -replace '^\\SystemRoot', $env:SystemRoot -replace '^\\\?\?\\', ''
    if ($exe -match '(?i)\\svchost\.exe$' -and $ServiceName) {
        $dll = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName\Parameters" -ErrorAction SilentlyContinue).ServiceDll
        if ($dll) { $exe = [Environment]::ExpandEnvironmentVariables($dll) }
    }
    if ([string]::IsNullOrWhiteSpace($exe)) { return $true }   # kernel services without an image path
    if (-not (Test-Path -LiteralPath $exe)) { return ($exe -match '(?i)\\Windows\\') }
    try { return ([Diagnostics.FileVersionInfo]::GetVersionInfo($exe).CompanyName -match 'Microsoft') } catch { return $false }
}

function Get-WinWardenServiceList {
    $changed = Get-WinWardenChangedServiceNames
    foreach ($s in Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Sort-Object DisplayName) {
        $delayed = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$($s.Name)" -ErrorAction SilentlyContinue).DelayedAutostart -eq 1
        $start = switch ($s.StartMode) { 'Auto' { if ($delayed) { 'AutomaticDelayed' } else { 'Automatic' } } 'Manual' { 'Manual' } 'Disabled' { 'Disabled' } default { [string]$s.StartMode } }
        $path = [string]$s.PathName
        $isMs = Test-WinWardenMicrosoftBinary -CommandLine $path -ServiceName $s.Name
        [pscustomobject]@{
            Name = $s.Name; DisplayName = $s.DisplayName; StartupType = $start; State = [string]$s.State
            Publisher = $(if ($isMs) { 'Windows' } else { 'Third-party' })
            Critical = $s.Name -in $script:WinWardenCriticalServices
            ChangedByWinWarden = [bool]$changed[$s.Name]
            Description = [string]$s.Description; Path = $path
        }
    }
}

function Set-WinWardenServiceStartupManaged {
    <# Changes a service start type as an undoable WinWarden session. Critical services cannot be lowered. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][ValidateSet('Automatic', 'AutomaticDelayed', 'Manual', 'Disabled')][string]$StartupType)
    if ($Name -in $script:WinWardenCriticalServices -and $StartupType -in 'Manual', 'Disabled') {
        throw "$Name is a critical Windows service; WinWarden will not set it to $StartupType."
    }
    $svc = Get-Service -Name $Name -ErrorAction Stop
    $action = [pscustomobject]@{ Type = 'Service'; Name = $Name; StartupType = $StartupType; Stop = ($StartupType -eq 'Disabled') }
    return (Invoke-WinWardenAdhoc -Id "Custom.Service.$Name" -Title "Service '$($svc.DisplayName)' -> $StartupType" -Actions @($action) -Risk 'Moderate' -Source 'Services')
}
#endregion

#region Startup & tasks ------------------------------------------------------------------------
function Get-WinWardenStartupApprovedPath {
    param([string]$Location)
    switch -Wildcard ($Location) {
        'HKCU Run' { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        'HKLM Run' { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        'HKLM Run (32-bit)' { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
        'Startup folder (user)' { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
        default { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
    }
}

function Set-WinWardenStartupItemManaged {
    <# Enables/disables a startup entry like Task Manager does (StartupApproved), as an undoable session. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Location, [Parameter(Mandatory)][bool]$Enabled)
    $bytes = New-Object byte[] 12
    $bytes[0] = if ($Enabled) { 2 } else { 3 }
    if (-not $Enabled) { [BitConverter]::GetBytes((Get-Date).ToFileTime()).CopyTo($bytes, 4) }
    $action = [pscustomobject]@{ Type = 'Registry'; Path = (Get-WinWardenStartupApprovedPath $Location); Name = $Name; Kind = 'Binary'; Value = [Convert]::ToBase64String($bytes) }
    return (Invoke-WinWardenAdhoc -Id "Custom.Startup.$Name" -Title "Startup '$Name' -> $(if ($Enabled) { 'enabled' } else { 'disabled' })" -Actions @($action) -Source 'Startup')
}

function Get-WinWardenTaskList {
    <# Scheduled tasks; -ThirdPartyOnly hides Microsoft's own tasks. #>
    param([switch]$ThirdPartyOnly)
    foreach ($t in Get-ScheduledTask -ErrorAction SilentlyContinue) {
        $ms = $t.TaskPath -like '\Microsoft\*'
        if ($ThirdPartyOnly -and $ms) { continue }
        $acts = @($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join ' | '
        $flag = ''
        if ($acts -match $script:WinWardenSuspiciousCommand) { $flag = 'Suspicious command' }
        elseif ($acts -match '\\Temp\\|\\AppData\\|\\Users\\Public\\') { $flag = 'Runs from user/temp folder' }
        [pscustomobject]@{ TaskPath = $t.TaskPath; TaskName = $t.TaskName; State = [string]$t.State; Author = [string]$t.Author; Action = $acts; Flag = $flag; Microsoft = $ms }
    }
}

function Set-WinWardenTaskStateManaged {
    param([Parameter(Mandatory)][string]$TaskPath, [Parameter(Mandatory)][string]$TaskName, [Parameter(Mandatory)][ValidateSet('Enabled', 'Disabled')][string]$State)
    $action = [pscustomobject]@{ Type = 'Task'; TaskPath = $TaskPath; TaskName = $TaskName; State = $State }
    return (Invoke-WinWardenAdhoc -Id "Custom.Task.$TaskPath$TaskName" -Title "Task '$TaskName' -> $State" -Actions @($action) -Source 'Tasks')
}
#endregion

#region Context menu ---------------------------------------------------------------------------
$script:WinWardenMenuRoots = @(
    @{ Scope = 'Files'; Key = '*' }, @{ Scope = 'All objects'; Key = 'AllFilesystemObjects' }, @{ Scope = 'Folders'; Key = 'Directory' },
    @{ Scope = 'Folder background'; Key = 'Directory\Background' }, @{ Scope = 'Drives'; Key = 'Drive' }, @{ Scope = 'Folders (shell)'; Key = 'Folder' }
)
$script:WinWardenBlockedPath = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Shell Extensions\Blocked'

function Get-WinWardenClassesPath {
    <# Where a HKCR key really lives: per-user classes win over machine classes. #>
    param([string]$RelKey)
    if (Test-Path -LiteralPath "Registry::HKEY_CURRENT_USER\Software\Classes\$RelKey") { return "HKCU:\Software\Classes\$RelKey" }
    return "HKLM:\SOFTWARE\Classes\$RelKey"
}

function Get-WinWardenContextMenuEntries {
    $blocked = Get-ItemProperty $script:WinWardenBlockedPath -ErrorAction SilentlyContinue
    foreach ($r in $script:WinWardenMenuRoots) {
        # Classic shell verbs
        foreach ($k in Get-ChildItem -LiteralPath "Registry::HKEY_CLASSES_ROOT\$($r.Key)\shell" -ErrorAction SilentlyContinue) {
            $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
            $label = @($p.MUIVerb, $p.'(default)', $k.PSChildName) | Where-Object { $_ -and $_ -notlike '@*' } | Select-Object -First 1
            $cmd = (Get-ItemProperty -LiteralPath (Join-Path $k.PSPath 'command') -ErrorAction SilentlyContinue).'(default)'
            $rel = "$($r.Key)\shell\$($k.PSChildName)"
            [pscustomobject]@{
                Scope = $r.Scope; Type = 'Verb'; Name = [string]$label; Key = $k.PSChildName; Target = [string]$cmd
                Windows = ([string]$cmd -match '(?i)%SystemRoot%|\\Windows\\' -or -not $cmd)
                Hidden = $null -ne $p.PSObject.Properties['LegacyDisable']; RegPath = (Get-WinWardenClassesPath $rel); Clsid = $null
            }
        }
        # Shell extension handlers (COM)
        foreach ($k in Get-ChildItem -LiteralPath "Registry::HKEY_CLASSES_ROOT\$($r.Key)\shellex\ContextMenuHandlers" -ErrorAction SilentlyContinue) {
            $clsid = (Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue).'(default)'
            if (-not $clsid -and $k.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') { $clsid = $k.PSChildName }
            if (-not $clsid -or $clsid -notmatch '^\{[0-9A-Fa-f-]{36}\}$') { continue }
            $cls = Get-ItemProperty -LiteralPath "Registry::HKEY_CLASSES_ROOT\CLSID\$clsid" -ErrorAction SilentlyContinue
            $dll = (Get-ItemProperty -LiteralPath "Registry::HKEY_CLASSES_ROOT\CLSID\$clsid\InprocServer32" -ErrorAction SilentlyContinue).'(default)'
            [pscustomobject]@{
                Scope = $r.Scope; Type = 'Extension'; Name = $(if ($cls.'(default)') { [string]$cls.'(default)' } else { $k.PSChildName }); Key = $k.PSChildName
                Target = [string]$dll; Windows = ([string]$dll -match '(?i)%SystemRoot%|\\Windows\\(System32|SysWOW64)\\')
                Hidden = ($blocked -and $null -ne $blocked.PSObject.Properties[$clsid]); RegPath = $null; Clsid = $clsid
            }
        }
    }
}

function Set-WinWardenContextMenuEntry {
    <# Hides/shows a context-menu verb (LegacyDisable) or blocks/unblocks a shell extension, as an undoable session. #>
    param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][bool]$Hidden)
    if ($Entry.Type -eq 'Verb') {
        $action = if ($Hidden) { [pscustomobject]@{ Type = 'Registry'; Path = $Entry.RegPath; Name = 'LegacyDisable'; Kind = 'String'; Value = '' } }
                  else { [pscustomobject]@{ Type = 'Registry'; Path = $Entry.RegPath; Name = 'LegacyDisable'; Delete = $true } }
        $id = "Custom.Menu.$($Entry.RegPath)"
    } else {
        $action = if ($Hidden) { [pscustomobject]@{ Type = 'Registry'; Path = $script:WinWardenBlockedPath; Name = $Entry.Clsid; Kind = 'String'; Value = [string]$Entry.Name } }
                  else { [pscustomobject]@{ Type = 'Registry'; Path = $script:WinWardenBlockedPath; Name = $Entry.Clsid; Delete = $true } }
        $id = "Custom.Menu.$($Entry.Clsid)"
    }
    $null = Register-WinWardenAdhocItem -Id $id -Title "Context menu '$($Entry.Name)' -> $(if ($Hidden) { 'hidden' } else { 'shown' })" -Actions @($action)
    $script:WinWardenCatalog.ById[$id] | Add-Member -NotePropertyName RestartExplorer -NotePropertyValue ($Entry.Type -eq 'Extension') -Force
    return (Invoke-WinWardenApply -Id $id -ProfileName 'Context menu' -NoRestorePoint)
}
#endregion

#region Hosts ----------------------------------------------------------------------------------
$script:WinWardenHostsPath = '%SystemRoot%\System32\drivers\etc\hosts'
$script:WinWardenBlockBegin = '# >>> WinWarden BLOCKLIST BEGIN'
$script:WinWardenBlockEnd = '# <<< WinWarden BLOCKLIST END'

function Get-WinWardenHostsText { [IO.File]::ReadAllText([Environment]::ExpandEnvironmentVariables($script:WinWardenHostsPath)) }

function Test-WinWardenHostsText {
    <# Returns a list of problems (line number + text). Empty = valid. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $n = 0
    foreach ($l in ($Text -split "`r?`n")) {
        $n++
        $t = ($l -replace '#.*$', '').Trim()
        if (-not $t) { continue }
        $parts = $t -split '\s+'
        $ip = $null
        if (-not [Net.IPAddress]::TryParse($parts[0], [ref]$ip)) { "Line ${n}: '$($parts[0])' is not an IP address"; continue }
        if ($parts.Count -lt 2) { "Line ${n}: missing host name"; continue }
        foreach ($h in $parts[1..($parts.Count - 1)]) { if ($h -notmatch '^[A-Za-z0-9_.-]+$') { "Line ${n}: invalid host name '$h'" } }
    }
}

function Remove-WinWardenHostsBlocklist {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $pattern = '(?s)\r?\n?' + [regex]::Escape($script:WinWardenBlockBegin) + '.*?' + [regex]::Escape($script:WinWardenBlockEnd) + '\r?\n?'
    return ([regex]::Replace($Text, $pattern, "`r`n")).TrimEnd() + "`r`n"
}

function Get-WinWardenHostsBlocklist {
    <#
        Downloads a blocklist (default: StevenBlack unified hosts, ads + malware) and returns the new hosts
        text with the list between WinWarden markers. Nothing is written - the caller previews and saves.
    #>
    param([string]$Url = 'https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts', [AllowEmptyString()][string]$CurrentText, [string]$Content)
    if ($null -eq $CurrentText) { $CurrentText = Get-WinWardenHostsText }
    $raw = $Content
    if (-not $raw) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $raw = (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60).Content
    }
    if ($raw.Length -gt $script:WinWardenHostsMaxBytes) { throw "The downloaded list is too large ($([math]::Round($raw.Length / 1MB)) MB) - not used." }
    $sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($raw))).Replace('-', '')
    $base = Remove-WinWardenHostsBlocklist -Text $CurrentText
    # Host names the user's own hosts lines already map, so the list cannot override them.
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in ($base -split "`r?`n")) { $t = ($l -replace '#.*$', '').Trim(); if ($t) { foreach ($h in @($t -split '\s+' | Select-Object -Skip 1)) { [void]$seen.Add($h) } } }
    $entries = New-Object System.Collections.Generic.List[string]
    $protected = 0
    foreach ($l in ($raw -split "`r?`n")) {
        # Only "0.0.0.0 host" lines: a list can block names, never redirect them to another address.
        if ($l -notmatch '^\s*0\.0\.0\.0\s+([A-Za-z0-9_.-]+)\s*(#.*)?$' -or $Matches[1] -eq '0.0.0.0') { continue }
        $h = $Matches[1].TrimEnd('.')
        if (Test-WinWardenProtectedHost -HostName $h) { $protected++; continue }
        if ($seen.Add($h)) { $entries.Add("0.0.0.0 $h") }
    }
    if ($entries.Count -lt 100) { throw "The downloaded list looks wrong ($($entries.Count) entries) - not used." }
    if ($entries.Count -gt $script:WinWardenHostsMaxEntries) { throw "The downloaded list has $($entries.Count) entries (limit $script:WinWardenHostsMaxEntries): a hosts file that large slows down every name lookup - not used." }
    if ($protected) { Write-WinWardenLog -Component 'Hosts' -Level WARN -Message "$protected entr(y/ies) for Windows Update, Defender or sign-in hosts were left out of the blocklist." }
    $block = @($script:WinWardenBlockBegin, "# Source: $Url", "# SHA-256 of the downloaded list: $sha",
        "# Added: $((Get-Date).ToString('yyyy-MM-dd HH:mm')) - $($entries.Count) blocked domains") + $entries.ToArray() + @($script:WinWardenBlockEnd)
    return [pscustomobject]@{ Text = $base + ($block -join "`r`n") + "`r`n"; Count = $entries.Count; Protected = $protected; Sha256 = $sha }
}

# A blocklist never blocks these (Windows Update, Defender and SmartScreen, Microsoft sign-in, certificate checks).
$script:WinWardenProtectedHostSuffixes = @(
    'windowsupdate.com', 'update.microsoft.com', 'delivery.mp.microsoft.com', 'download.windowsupdate.com', 'download.microsoft.com',
    'wdcp.microsoft.com', 'wdcpalt.microsoft.com', 'wd.microsoft.com', 'smartscreen.microsoft.com', 'smartscreen-prod.microsoft.com',
    'checkappexec.microsoft.com', 'urs.microsoft.com', 'login.microsoftonline.com', 'login.live.com', 'login.windows.net',
    'crl.microsoft.com', 'ocsp.msocsp.com', 'msftconnecttest.com', 'msftncsi.com', 'ctldl.windowsupdate.com')
$script:WinWardenHostsMaxEntries = 400000
$script:WinWardenHostsMaxBytes = 40MB

function Test-WinWardenProtectedHost {
    param([Parameter(Mandatory)][string]$HostName)
    foreach ($s in $script:WinWardenProtectedHostSuffixes) { if ($HostName -ieq $s -or $HostName.EndsWith(".$s", [StringComparison]::OrdinalIgnoreCase)) { return $true } }
    return $false
}

function Save-WinWardenHostsText {
    <# Writes the hosts file as an undoable session (previous content kept in the snapshot). #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [string]$Title = 'Hosts file edited')
    $problems = @(Test-WinWardenHostsText -Text $Text)
    if ($problems) { throw ("The hosts file has errors:`n" + (($problems | Select-Object -First 10) -join "`n")) }
    $action = [pscustomobject]@{ Type = 'File'; Path = $script:WinWardenHostsPath; Content = $Text }
    return (Invoke-WinWardenAdhoc -Id 'Custom.Hosts' -Title $Title -Actions @($action) -Risk 'Moderate' -Source 'Hosts')
}
#endregion
