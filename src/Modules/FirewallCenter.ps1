<#
    Modules/FirewallCenter.ps1 : firewall control center.

    - Profile status and rule counts.
    - Per-program allow/block (undoable sessions through Invoke-WinWardenAdhoc + FirewallRule).
    - Rule manager: enable/disable any rule (FirewallRuleState, undoable), delete WinWarden's own rules.
    - Lockdown mode (catalog item Net.OutboundLockdown): block all outbound traffic except allowed programs.
#>

$script:WinWardenLockdownGroup = 'WinWarden Lockdown'

function Get-WinWardenFirewallStatus {
    foreach ($p in Get-NetFirewallProfile -ErrorAction SilentlyContinue) {
        [pscustomobject]@{
            Profile = $p.Name; Enabled = [bool]$p.Enabled
            DefaultInbound = [string]$p.DefaultInboundAction; DefaultOutbound = [string]$p.DefaultOutboundAction
            LogBlocked = [string]$p.LogBlocked
        }
    }
}

function Get-WinWardenFirewallRuleMap {
    <# Rule name -> program path (one pass over all application filters is much faster than per-rule lookups). #>
    $map = @{}
    foreach ($f in Get-NetFirewallApplicationFilter -All -ErrorAction SilentlyContinue) {
        if ($f.Program -and $f.Program -ne 'Any') { $map[$f.InstanceID] = [Environment]::ExpandEnvironmentVariables($f.Program) }
    }
    return $map
}

function Get-WinWardenFirewallRules {
    <# Every rule with its program, for the rule manager. #>
    $map = Get-WinWardenFirewallRuleMap
    foreach ($r in Get-NetFirewallRule -ErrorAction SilentlyContinue) {
        [pscustomobject]@{
            Name = $r.Name; DisplayName = $r.DisplayName; Group = [string]$r.DisplayGroup; Direction = [string]$r.Direction
            Action = [string]$r.Action; Enabled = [string]$r.Enabled; Profile = [string]$r.Profile
            Program = [string]$map[$r.Name]; WinWarden = ($r.DisplayName -like 'WinWarden - *')
        }
    }
}

function Get-WinWardenFirewallApps {
    <#
        Programs known to the firewall (rules with a program) plus programs connected right now, with their
        effective outbound state: Blocked (an enabled block rule exists), Allowed (allow rule), or No rule.
    #>
    $rules = @(Get-WinWardenFirewallRules | Where-Object { $_.Program -and $_.Enabled -eq 'True' })
    $apps = @{}
    foreach ($r in $rules) {
        $k = $r.Program.ToLowerInvariant()
        if (-not $apps.ContainsKey($k)) { $apps[$k] = [pscustomobject]@{ Program = $r.Program; Name = [IO.Path]::GetFileName($r.Program); OutBlock = 0; OutAllow = 0; InAllow = 0; Connected = $false; ByWinWarden = $false } }
        $a = $apps[$k]
        if ($r.Direction -eq 'Outbound' -and $r.Action -eq 'Block') { $a.OutBlock++ }
        if ($r.Direction -eq 'Outbound' -and $r.Action -eq 'Allow') { $a.OutAllow++ }
        if ($r.Direction -eq 'Inbound' -and $r.Action -eq 'Allow') { $a.InAllow++ }
        if ($r.WinWarden) { $a.ByWinWarden = $true }
    }
    $procs = @{}; foreach ($p in Get-Process -ErrorAction SilentlyContinue) { try { if ($p.Path) { $procs[[int]$p.Id] = $p.Path } } catch { } }
    foreach ($c in Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { -not (Test-WinWardenPrivateAddress $_.RemoteAddress) }) {
        $path = $procs[[int]$c.OwningProcess]; if (-not $path) { continue }
        $k = $path.ToLowerInvariant()
        if (-not $apps.ContainsKey($k)) { $apps[$k] = [pscustomobject]@{ Program = $path; Name = [IO.Path]::GetFileName($path); OutBlock = 0; OutAllow = 0; InAllow = 0; Connected = $true; ByWinWarden = $false } }
        else { $apps[$k].Connected = $true }
    }
    foreach ($a in $apps.Values) {
        $state = if ($a.OutBlock) { 'Blocked' } elseif ($a.OutAllow) { 'Allowed' } else { 'No rule' }
        [pscustomobject]@{ Name = $a.Name; Outbound = $state; Inbound = $(if ($a.InAllow) { 'Allowed' } else { '-' }); Connected = $a.Connected; ByWinWarden = $a.ByWinWarden; Program = $a.Program }
    }
}

function Set-WinWardenAppFirewall {
    <#
        Block or allow a program's outbound traffic (undoable session), or remove WinWarden's own rules for it.
        Allow is mainly useful in Lockdown mode or to override a block.
    #>
    param([Parameter(Mandatory)][string]$Program, [Parameter(Mandatory)][ValidateSet('Block', 'Allow', 'Remove')][string]$Mode)
    $full = [Environment]::ExpandEnvironmentVariables($Program)
    $file = [IO.Path]::GetFileName($full)
    if ($Mode -eq 'Remove') {
        $map = Get-WinWardenFirewallRuleMap
        $ours = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'WinWarden - *' -and $map[$_.Name] -and $map[$_.Name] -ieq $full })
        foreach ($r in $ours) {
            try { Remove-NetFirewallRule -Name $r.Name -ErrorAction Stop }
            catch { Write-WinWardenLog -Component 'Firewall' -Level ERROR -Message "Could not remove rule '$($r.DisplayName)': $($_.Exception.Message)"; throw }
        }
        Write-WinWardenLog -Component 'Firewall' -Level OK -Message "Removed $($ours.Count) WinWarden rule(s) for $file."
        return [pscustomobject]@{ Removed = $ours.Count }
    }
    if (-not (Test-Path -LiteralPath $full)) { throw "Program not found: $full" }
    $hash = [BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($full.ToLowerInvariant()))).Replace('-', '').Substring(0, 8)
    $action = [pscustomobject]@{ Type = 'FirewallRule'; Name = "$Mode $file ($hash)"; Direction = 'Outbound'; Action = $Mode; Program = $full }
    return (Invoke-WinWardenAdhoc -Id "Custom.Firewall.$Mode.$hash" -Title "Firewall: $($Mode.ToLower()) $file" -Actions @($action) -Source 'Firewall')
}

function Set-WinWardenFirewallRuleEnabled {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][bool]$Enabled)
    $r = Get-NetFirewallRule -Name $Name -ErrorAction Stop
    $action = [pscustomobject]@{ Type = 'FirewallRuleState'; Name = $r.Name; DisplayName = $r.DisplayName; Enabled = $Enabled }
    return (Invoke-WinWardenAdhoc -Id "Custom.FirewallRule.$($r.Name)" -Title "Firewall rule '$($r.DisplayName)' -> $(if ($Enabled) { 'enabled' } else { 'disabled' })" -Actions @($action) -Source 'Firewall')
}

function Remove-WinWardenFirewallRule {
    <# Deletes a rule created by WinWarden (rules of Windows or other programs are never deleted, only disabled). #>
    param([Parameter(Mandatory)][string]$Name)
    $r = Get-NetFirewallRule -Name $Name -ErrorAction Stop
    if ($r.DisplayName -notlike 'WinWarden - *') { throw "Only WinWarden rules can be deleted. Disable '$($r.DisplayName)' instead." }
    Remove-NetFirewallRule -Name $Name
    Write-WinWardenLog -Component 'Firewall' -Level OK -Message "Deleted rule '$($r.DisplayName)'."
}

#region Lockdown -------------------------------------------------------------------------------
# Windows services (they all run in svchost.exe) that keep the PC working in Lockdown. svchost as a whole is
# NOT allowed: telemetry (DiagTrack) and similar services stay blocked. Delivery Optimization (DoSvc) is allowed:
# Windows Update and Store downloads go through it, so blocking it stopped updates. Sharing updates with other PCs
# is controlled separately (Windows Update > peer-to-peer delivery off).
$script:WinWardenLockdownServices = @(
    'Dnscache', 'Dhcp', 'NlaSvc', 'netprofm', 'iphlpsvc', 'WinHttpAutoProxySvc', 'W32Time', 'LanmanWorkstation',
    'wuauserv', 'UsoSvc', 'BITS', 'WaaSMedicSvc', 'DoSvc', 'CryptSvc', 'WpnService', 'wlidsvc', 'TokenBroker',
    'InstallService', 'ClipSVC', 'LicenseManager', 'gpsvc', 'Netlogon', 'RasMan', 'IKEEXT', 'SstpSvc', 'WlanSvc', 'dot3svc')

function Get-WinWardenLockdownAllowList {
    <# Programs allowed out in Lockdown: Windows core + detected browsers + the user's own list (Settings). Services: see above. #>
    $core = @("$env:SystemRoot\System32\lsass.exe", 'System',
        "$env:SystemRoot\System32\SearchProtocolHost.exe", "$env:SystemRoot\System32\backgroundTaskHost.exe",
        "$env:ProgramFiles\Windows Defender\MsMpEng.exe")
    # Defender runs from a versioned folder under ProgramData; take the real path from its service.
    $def = (Get-CimInstance Win32_Service -Filter "Name='WinDefend'" -ErrorAction SilentlyContinue).PathName
    if ($def -match '^"?([^"]+\.exe)') { $core += $Matches[1] }
    # Per-user installs register in the HKCU of the person signed in, not of an elevating administrator.
    $hkcu = (Get-WinWardenCleanUser).Hkcu
    $browsers = foreach ($exe in 'msedge.exe', 'chrome.exe', 'firefox.exe', 'brave.exe') {
        foreach ($h in 'HKLM:', $hkcu) { $p = (Get-ItemProperty "$h\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$exe" -ErrorAction SilentlyContinue).'(default)'; if ($p) { $p.Trim('"') } }
    }
    $user = @(Get-WinWardenSetting -Name LockdownAllow -Default @())
    return @(@($core) + @($browsers) + @($user) | Where-Object { $_ } | Select-Object -Unique)
}

function Add-WinWardenLockdownAllow {
    <# Adds a program to the Lockdown allow list; if Lockdown is active, the allow rule is created now. #>
    param([Parameter(Mandatory)][string]$Program)
    $list = @(Get-WinWardenSetting -Name LockdownAllow -Default @()) + $Program | Select-Object -Unique
    Set-WinWardenSetting -Name LockdownAllow -Value @($list)
    if (Test-WinWardenLockdown) { New-WinWardenLockdownRule -Program $Program }
}

function New-WinWardenLockdownRule {
    <# One allow rule per program (named after the file plus a hash of the full path, so two Update.exe never share a rule) or service. #>
    param([string]$Program, [string]$Service, [switch]$AnyProgram)
    if ($Service) {
        $name = "WinWarden - Lockdown allow service $Service"
    } else {
        $hash = [BitConverter]::ToString([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($Program.ToLowerInvariant()))).Replace('-', '').Substring(0, 8)
        $name = "WinWarden - Lockdown allow $([IO.Path]::GetFileName($Program)) ($hash)"
    }
    # Read-only probe: "no rule with this name" is the normal answer.
    if (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue) { return }
    $p = @{ DisplayName = $name; Group = $script:WinWardenLockdownGroup; Direction = 'Outbound'; Action = 'Allow'; Profile = 'Any'; ErrorAction = 'Stop' }
    if ($Service) { if (-not $AnyProgram) { $p.Program = "$env:SystemRoot\System32\svchost.exe" }; $p.Service = $Service }
    elseif ($Program -eq 'System') { $p.Program = 'System' }
    elseif (Test-Path -LiteralPath $Program -PathType Container) { return }
    else { $p.Program = $Program }
    try { New-NetFirewallRule @p | Out-Null }
    catch {
        Write-WinWardenLog -Component 'Firewall' -Level ERROR -Message "Could not create the Lockdown allow rule '$name': $($_.Exception.Message)"
        throw
    }
}

# VPN clients and chat/meeting apps that Lockdown cuts off unless they are on the allow list. Detection only
# feeds the preview warnings; nothing is allowed automatically.
$script:WinWardenLockdownVpn = 'VPN|TAP-Windows|WireGuard|Wintun|OpenVPN|NordLynx|Tailscale|ZeroTier|AnyConnect|GlobalProtect|PANGP|Fortinet|FortiClient|Juniper|Pulse Secure|SonicWall|Check Point|ProtonVPN|ExpressVPN|Mullvad|Surfshark'
$script:WinWardenLockdownApps = [ordered]@{ 'ms-teams' = 'Microsoft Teams'; 'Teams' = 'Microsoft Teams (classic)'; 'Zoom' = 'Zoom'; 'slack' = 'Slack'; 'Discord' = 'Discord'
    'Skype' = 'Skype'; 'WhatsApp' = 'WhatsApp'; 'Telegram' = 'Telegram'; 'Signal' = 'Signal'; 'webexmta' = 'Webex'; 'CiscoCollabHost' = 'Webex'; 'OUTLOOK' = 'Outlook'; 'olk' = 'Outlook (new)' }

function Get-WinWardenLockdownImpact {
    <# Extra preview warnings for Net.OutboundLockdown: VPN software and running chat/meeting apps that would go offline. #>
    $allowed = @(Get-WinWardenLockdownAllowList | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension([string]$_) })
    $vpn = @()
    $vpn += @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceDescription -match $script:WinWardenLockdownVpn -or $_.Name -match $script:WinWardenLockdownVpn } |
        ForEach-Object { "$($_.Name) (adapter: $($_.InterfaceDescription))" })
    $vpn += @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $script:WinWardenLockdownVpn -and $_.Name -notin 'RasMan', 'IKEEXT', 'SstpSvc', 'RemoteAccess', 'RasAuto' } |
        ForEach-Object { "$($_.DisplayName) (service)" })
    $apps = @(foreach ($p in Get-Process -ErrorAction SilentlyContinue) {
        if ($script:WinWardenLockdownApps.Contains($p.ProcessName) -and $p.ProcessName -notin $allowed) { $script:WinWardenLockdownApps[$p.ProcessName] }
    }) | Select-Object -Unique
    $w = @()
    if ($vpn) { $w += "VPN software found on this PC would lose its connection: $((@($vpn) | Select-Object -Unique -First 6) -join '; '). Add its program in Firewall center > Lockdown allow list before applying." }
    if ($apps) { $w += "Running apps that would go offline: $($apps -join ', '). Add them to the Lockdown allow list if you need them." }
    return $w
}

function Enable-WinWardenLockdown {
    <#
        The allow rules protect the user: without them, Block cuts DNS, DHCP and Windows Update. So every rule
        is created and checked first; if one is missing, the rules made so far are removed and outbound
        traffic is NOT blocked.
    #>
    try {
        foreach ($prog in Get-WinWardenLockdownAllowList) { New-WinWardenLockdownRule -Program $prog }
        # Read-only probe: services that do not exist on this edition are simply not allowed.
        foreach ($svc in $script:WinWardenLockdownServices) { if (Get-Service -Name $svc -ErrorAction SilentlyContinue) { New-WinWardenLockdownRule -Service $svc } }
        # Defender by its service, not only its path: MsMpEng.exe moves to a new versioned folder with every platform
        # update, and a path rule would stop signature updates until Lockdown is applied again.
        if (Get-Service -Name WinDefend -ErrorAction SilentlyContinue) { New-WinWardenLockdownRule -Service 'WinDefend' -AnyProgram }
        foreach ($core in 'Dnscache', 'Dhcp') {
            if (-not (Get-NetFirewallRule -DisplayName "WinWarden - Lockdown allow service $core" -ErrorAction SilentlyContinue)) { throw "The allow rule for the $core service is missing." }
        }
    } catch {
        Write-WinWardenLog -Component 'Firewall' -Level ERROR -Message "Lockdown not enabled - the allow rules could not be created: $($_.Exception.Message)"
        try { Get-NetFirewallRule -Group $script:WinWardenLockdownGroup -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Firewall' -Level WARN -Message "Some Lockdown allow rules were left in place: $($_.Exception.Message)" }
        throw
    }
    Set-NetFirewallProfile -All -DefaultOutboundAction Block -ErrorAction Stop
    Write-WinWardenLog -Component 'Firewall' -Level WARN -Message 'Lockdown ON: outbound traffic is blocked except for allowed programs and core Windows services. VPN clients and chat apps must be added to the allow list.'
}

function Disable-WinWardenLockdown {
    <# -Previous: DefaultOutboundAction per profile from before Lockdown (Get-WinWardenFirewallProfileValues). #>
    param($Previous)
    Set-WinWardenFirewallProfileValues -Property DefaultOutboundAction -Previous $Previous -Default NotConfigured
    # Read-only probe for the group (none = nothing to remove); removal itself stops on errors.
    $rules = @(Get-NetFirewallRule -Group $script:WinWardenLockdownGroup -ErrorAction SilentlyContinue)
    if ($rules.Count) {
        try { $rules | Remove-NetFirewallRule -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Firewall' -Level ERROR -Message "Lockdown allow rules not removed: $($_.Exception.Message)"; throw }
    }
    Write-WinWardenLog -Component 'Firewall' -Level OK -Message "Lockdown OFF: outbound behaviour restored$(if ($Previous) { ' to what each profile had before' } else { ' to the Windows default' })."
}

function Test-WinWardenLockdown {
    return (@(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object { [string]$_.DefaultOutboundAction -ne 'Block' }).Count -eq 0)
}
#endregion
