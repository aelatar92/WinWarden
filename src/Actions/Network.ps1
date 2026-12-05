<#
    Actions/Network.ps1 : 'FirewallRule', 'FirewallGroup' and 'Dns' action types.

      { "Type": "FirewallRule", "Name": "Block-Telemetry-Host", "Direction": "Outbound",
        "Program": "%SystemRoot%\\System32\\CompatTelRunner.exe" }            -> creates "WinWarden - <Name>"
      { "Type": "FirewallGroup", "Group": "DiagTrack", "Action": "Block", "Enabled": true }
      { "Type": "Dns", "Provider": "Cloudflare", "IPv4": ["1.1.1.1","1.0.0.1"], "IPv6": [...],
        "DohTemplate": "https://cloudflare-dns.com/dns-query" }
#>

#region FirewallRule ---------------------------------------------------------------------------
function Get-WinWardenFirewallRuleName { param($Action) "WinWarden - $($Action.Name)" }

function Get-WinWardenFirewallRuleState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $r = Get-NetFirewallRule -DisplayName (Get-WinWardenFirewallRuleName $Action) -ErrorAction SilentlyContinue
    return [pscustomobject]@{ Exists = $null -ne $r }
}
function Test-WinWardenFirewallRuleApplied { param([Parameter(Mandatory)]$Action, [string]$UserRoot) (Get-WinWardenFirewallRuleState -Action $Action).Exists }

function Invoke-WinWardenFirewallRuleApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    if ((Get-WinWardenFirewallRuleState -Action $Action).Exists) { return }
    $p = @{
        DisplayName = Get-WinWardenFirewallRuleName $Action
        Group       = 'WinWarden'
        Direction   = $(if ($Action.Direction) { $Action.Direction } else { 'Outbound' })
        Action      = $(if ($Action.Action) { $Action.Action } else { 'Block' })
        Profile     = 'Any'
        Enabled     = 'True'
        ErrorAction = 'Stop'
    }
    if ($Action.Program) { $p.Program = [Environment]::ExpandEnvironmentVariables($Action.Program) }
    if ($Action.RemoteAddress) { $p.RemoteAddress = @($Action.RemoteAddress) }
    if ($Action.Service) { $p.Service = $Action.Service }
    if ($Action.Protocol) { $p.Protocol = $Action.Protocol }
    if ($Action.RemotePort) { $p.RemotePort = @($Action.RemotePort) }
    New-NetFirewallRule @p | Out-Null
}

function Restore-WinWardenFirewallRuleState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if ($State.Exists) { return }
    $r = @(Get-NetFirewallRule -DisplayName (Get-WinWardenFirewallRuleName $Action) -ErrorAction SilentlyContinue)
    if ($r.Count) { $r | Remove-NetFirewallRule -ErrorAction Stop }
}
function Get-WinWardenFirewallRuleDescription {
    param($Action)
    $act = if ($Action.Action) { ([string]$Action.Action).ToLowerInvariant() } else { 'block' }
    @{ Target = "Firewall rule '$(Get-WinWardenFirewallRuleName $Action)'"; New = "present ($act)" }
}
function Format-WinWardenFirewallRuleState { param($State) if ($State.Exists) { 'present' } else { '(absent)' } }
#endregion

#region FirewallGroup --------------------------------------------------------------------------
function Get-WinWardenFirewallGroupState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $rules = @(Get-NetFirewallRule -Group $Action.Group -ErrorAction SilentlyContinue)
    return [pscustomobject]@{
        Exists = $rules.Count -gt 0
        Rules  = @($rules | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Enabled = [string]$_.Enabled; Action = [string]$_.Action } })
    }
}

function Test-WinWardenFirewallGroupApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenFirewallGroupState -Action $Action
    if (-not $s.Exists) { return $null }
    $enabled = if ($null -ne $Action.Enabled) { [string][bool]$Action.Enabled } else { 'True' }
    return (@($s.Rules | Where-Object { $_.Action -ne $Action.Action -or $_.Enabled -ne $enabled }).Count -eq 0)
}

function Invoke-WinWardenFirewallGroupApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $rules = Get-NetFirewallRule -Group $Action.Group -ErrorAction SilentlyContinue
    if (-not $rules) { Write-WinWardenLog -Component 'Firewall' -Level WARN -Message "Firewall group '$($Action.Group)' not found - skipped."; return }
    $enabled = if ($null -ne $Action.Enabled -and -not $Action.Enabled) { 'False' } else { 'True' }
    $rules | Set-NetFirewallRule -Enabled $enabled -Action $Action.Action -ErrorAction Stop
}

function Restore-WinWardenFirewallGroupState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $missing = @()
    foreach ($r in @($State.Rules)) {
        if (-not (Get-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue)) { $missing += $r.Name; continue }
        Set-NetFirewallRule -Name $r.Name -Enabled $r.Enabled -Action $r.Action -ErrorAction Stop
    }
    if ($missing.Count) {
        Write-WinWardenLog -Component 'Firewall' -Level WARN -Message "Firewall group '$($Action.Group)': $($missing.Count) rule(s) no longer exist and were not restored."
        return 'NotReverted'
    }
}
function Get-WinWardenFirewallGroupDescription { param($Action) @{ Target = "Firewall group '$($Action.Group)'"; New = "$($Action.Action)" } }
function Format-WinWardenFirewallGroupState {
    param($State)
    if (-not $State.Exists) { return '(no rules)' }
    return (@($State.Rules | Select-Object -ExpandProperty Action -Unique) -join '/')
}
#endregion

#region Dns ------------------------------------------------------------------------------------
function Get-WinWardenDnsAdapters {
    <# Physical adapters that are up. Virtual switches/VPNs are left alone on purpose. #>
    return @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
}

function Get-WinWardenStaticDns {
    <# Reads the statically configured servers (empty = DHCP) for one adapter and family. #>
    param([string]$InterfaceGuid, [ValidateSet('v4', 'v6')][string]$Family)
    $svc = if ($Family -eq 'v4') { 'Tcpip' } else { 'Tcpip6' }
    $p = Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\$svc\Parameters\Interfaces\$InterfaceGuid" -ErrorAction SilentlyContinue
    if (-not $p -or [string]::IsNullOrWhiteSpace($p.NameServer)) { return @() }
    return @($p.NameServer -split '[,\s]+' | Where-Object { $_ })
}

function Get-WinWardenDnsState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $adapters = foreach ($a in Get-WinWardenDnsAdapters) {
        [pscustomobject]@{
            Alias = $a.Name; Index = $a.ifIndex; Guid = $a.InterfaceGuid
            V4    = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v4)
            V6    = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v6)
        }
    }
    $doh = @()
    if (Get-Command Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue) {
        $doh = @(Get-DnsClientDohServerAddress -ErrorAction SilentlyContinue | ForEach-Object { $_.ServerAddress })
    }
    return [pscustomobject]@{ Adapters = @($adapters); DohServers = $doh }
}

function Test-WinWardenDnsApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenDnsState -Action $Action
    if (@($s.Adapters).Count -eq 0) { return $null }
    foreach ($a in $s.Adapters) {
        if ((@($a.V4) -join ',') -ne (@($Action.IPv4) -join ',')) { return $false }
    }
    return $true
}

function Invoke-WinWardenDnsApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $adapters = Get-WinWardenDnsAdapters
    if (-not $adapters) { Write-WinWardenLog -Component 'DNS' -Level WARN -Message 'No connected physical adapter - DNS not changed.'; return }
    # Register DoH templates first so Windows can upgrade the new servers to encrypted DNS (Win11).
    if ($Action.DohTemplate -and (Get-Command Add-DnsClientDohServerAddress -ErrorAction SilentlyContinue)) {
        foreach ($ip in @($Action.IPv4) + @($Action.IPv6)) {
            if (-not $ip) { continue }
            if (-not (Get-DnsClientDohServerAddress -ServerAddress $ip -ErrorAction SilentlyContinue)) {
                Add-DnsClientDohServerAddress -ServerAddress $ip -DohTemplate $Action.DohTemplate -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction SilentlyContinue | Out-Null
            }
        }
    }
    foreach ($a in $adapters) {
        $servers = @($Action.IPv4) + @($Action.IPv6) | Where-Object { $_ }
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $servers -ErrorAction Stop
        Write-WinWardenLog -Component 'DNS' -Message "DNS of '$($a.Name)' set to $($servers -join ', ')"
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
}

function Restore-WinWardenDnsState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $missing = @()
    $all = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue)
    foreach ($a in @($State.Adapters)) {
        # Found by its GUID: the interface index can change (driver update, adapter replaced).
        $ad = if ($a.Guid) { @($all | Where-Object { [string]$_.InterfaceGuid -eq [string]$a.Guid })[0] } else { @($all | Where-Object { $_.ifIndex -eq $a.Index })[0] }
        if (-not $ad) { $missing += [string]$a.Alias; continue }
        # Reset both families first, then put back the servers that were set: a family that was on DHCP returns to DHCP.
        Set-DnsClientServerAddress -InterfaceIndex $ad.ifIndex -ResetServerAddresses -ErrorAction Stop
        $servers = @(@($a.V4) + @($a.V6) | Where-Object { $_ })
        if ($servers.Count) { Set-DnsClientServerAddress -InterfaceIndex $ad.ifIndex -ServerAddresses $servers -ErrorAction Stop }
    }
    # Remove DoH registrations this tool added (those that did not exist before).
    if ($Action.DohTemplate -and (Get-Command Remove-DnsClientDohServerAddress -ErrorAction SilentlyContinue)) {
        foreach ($ip in @($Action.IPv4) + @($Action.IPv6)) {
            if ($ip -and $ip -notin @($State.DohServers)) { Remove-DnsClientDohServerAddress -ServerAddress $ip -ErrorAction SilentlyContinue }
        }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    if ($missing.Count) {
        Write-WinWardenLog -Component 'DNS' -Level WARN -Message "DNS not restored for adapter(s) that no longer exist: $($missing -join ', ')."
        return 'NotReverted'
    }
}

function Get-WinWardenDnsDescription { param($Action) @{ Target = 'DNS servers (connected adapters)'; New = "$($Action.Provider): $(@($Action.IPv4) -join ', ')" } }
function Format-WinWardenDnsState {
    param($State)
    $parts = foreach ($a in @($State.Adapters)) { if (@($a.V4).Count) { "$($a.Alias): $(@($a.V4) -join ',')" } else { "$($a.Alias): DHCP" } }
    if (-not $parts) { return '(no adapter)' }
    return ($parts -join '; ')
}
#endregion

#region FirewallRuleState -----------------------------------------------------------------------
# { "Type": "FirewallRuleState", "Name": "<rule internal name>", "Enabled": false }  - enable/disable an existing rule.
function Get-WinWardenFirewallRuleStateState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $r = Get-NetFirewallRule -Name $Action.Name -ErrorAction SilentlyContinue
    if (-not $r) { return [pscustomobject]@{ Exists = $false } }
    return [pscustomobject]@{ Exists = $true; Enabled = ([string]$r.Enabled -eq 'True') }
}
function Test-WinWardenFirewallRuleStateApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenFirewallRuleStateState -Action $Action
    if (-not $s.Exists) { return $null }
    return ($s.Enabled -eq [bool]$Action.Enabled)
}
function Invoke-WinWardenFirewallRuleStateApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    Set-NetFirewallRule -Name $Action.Name -Enabled $(if ($Action.Enabled) { 'True' } else { 'False' }) -ErrorAction Stop
}
function Restore-WinWardenFirewallRuleStateState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if (-not $State.Exists) { return }
    if (-not (Get-NetFirewallRule -Name $Action.Name -ErrorAction SilentlyContinue)) {
        Write-WinWardenLog -Component 'Firewall' -Level WARN -Message "Firewall rule '$($Action.DisplayName)' no longer exists and was not restored."
        return 'NotReverted'
    }
    Set-NetFirewallRule -Name $Action.Name -Enabled $(if ($State.Enabled) { 'True' } else { 'False' }) -ErrorAction Stop
}
function Get-WinWardenFirewallRuleStateDescription { param($Action) @{ Target = "Firewall rule '$($Action.DisplayName)'"; New = $(if ($Action.Enabled) { 'enabled' } else { 'disabled' }) } }
function Format-WinWardenFirewallRuleStateState { param($State) if (-not $State.Exists) { '(absent)' } elseif ($State.Enabled) { 'enabled' } else { 'disabled' } }
#endregion
