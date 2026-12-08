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
    $name = Get-WinWardenFirewallRuleName $Action
    if (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue) { Remove-NetFirewallRule -DisplayName $name -ErrorAction Stop }
    if (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue) { throw "Firewall rule '$name' is still present after restore." }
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
    $errors = New-Object System.Collections.Generic.List[string]; $gone = 0
    foreach ($r in @($State.Rules)) {
        # A rule removed since the snapshot (Windows Update, another tool) cannot be restored; every other rule is.
        if (-not (Get-NetFirewallRule -Name $r.Name -ErrorAction SilentlyContinue)) { $gone++; continue }
        try { Set-NetFirewallRule -Name $r.Name -Enabled $r.Enabled -Action $r.Action -ErrorAction Stop }
        catch { $errors.Add("$($r.Name): $($_.Exception.Message)") }
    }
    if ($errors.Count) { throw "Firewall group '$($Action.Group)': $($errors.Count) rule(s) not restored - $($errors -join '; ')" }
    if ($gone) {
        Write-WinWardenLog -Component 'Firewall' -Level WARN -Message "Firewall group '$($Action.Group)': $gone rule(s) no longer exist and were not restored."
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
function Get-WinWardenWifiAdapters {
    <# Physical Wi-Fi adapters present on this PC (NdisPhysicalMedium 9 = native 802.11; removed ones are skipped). #>
    return @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq 9 -and [string]$_.Status -ne 'Not Present' })
}

function Test-WinWardenRandomMac {
    <#
        Random hardware address state of one Wi-Fi interface, read from the WLAN service's per-interface
        registry value RandomMacState (first byte 1 = on). This is what 'netsh wlan show settings' reports, without
        parsing its localized text. Not documented by Microsoft: missing value = off (the Windows default).
    #>
    param([Parameter(Mandatory)][string]$InterfaceGuid)
    $v = (Get-ItemProperty -LiteralPath "HKLM:\SOFTWARE\Microsoft\WlanSvc\Interfaces\$InterfaceGuid" -Name RandomMacState -ErrorAction SilentlyContinue).RandomMacState
    return ($null -ne $v -and @($v).Count -gt 0 -and [int]@($v)[0] -eq 1)
}

function Get-WinWardenAdapterPowerDevices {
    <#
        The "Allow the computer to turn off this device to save power" option (Device Manager > Power Management) of
        each physical network adapter: the WMI class MSPower_DeviceEnable in root\wmi (GUID_POWER_DEVICE_ENABLE, see
        Microsoft Learn "WMI and the Power Management Tab"). Its InstanceName is the device instance ID plus "_<n>".
        Returns objects { InstanceName, Adapter, Enable, Cim }. Needs administrator rights (throws otherwise).
        Disable-NetAdapterPowerManagement does NOT change this option: it turns off wake and offload features.
    #>
    # Read-only probe: an adapter without a device ID (some virtual ones) simply has no power option to list.
    $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.PnPDeviceID -and [string]$_.Status -ne 'Not Present' })
    if (-not $nics.Count) { return @() }
    $out = foreach ($d in @(Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable -ErrorAction Stop)) {
        $nic = $nics | Where-Object { ([string]$d.InstanceName).StartsWith([string]$_.PnPDeviceID + '_', [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
        if ($nic) { [pscustomobject]@{ InstanceName = [string]$d.InstanceName; Adapter = [string]$nic.Name; Enable = [bool]$d.Enable; Cim = $d } }
    }
    return @($out)
}

function Set-WinWardenAdapterPowerSaving {
    <#
        -Enable:$false turns the option off on every adapter where it is on. -Enable:$true -Previous <captured> turns it
        on again only where it was on before. Each change is read back; a refused one throws.
        Sessions from WinWarden 1.1.3 and older captured adapter names and used Disable-NetAdapterPowerManagement:
        those adapters get Enable-NetAdapterPowerManagement back (best effort, logged).
    #>
    param([Parameter(Mandatory)][bool]$Enable, $Previous)
    $devs = @(Get-WinWardenAdapterPowerDevices)
    if ($Enable) {
        $want = @($Previous | Where-Object { $_ } | ForEach-Object { [string]$_ })
        $targets = @($devs | Where-Object { $_.InstanceName -in $want })
        $legacy = @($want | Where-Object { $_ -notin @($devs.InstanceName) -and $_ -notmatch '\\' })
        foreach ($n in $legacy) {
            # Read-only probe: an adapter that was removed since is reported below, not an error.
            if (-not (Get-NetAdapter -Name $n -ErrorAction SilentlyContinue)) { Write-WinWardenLog -Component 'Undo' -Level WARN -Message "Adapter '$n' no longer exists - its power settings were not restored."; continue }
            Enable-NetAdapterPowerManagement -Name $n -ErrorAction Stop
            Write-WinWardenLog -Component 'Undo' -Level WARN -Message "Adapter '$n': power features re-enabled with Enable-NetAdapterPowerManagement (session from an older WinWarden version; settings that were off before are now on)."
        }
    } else {
        # Many Modern Standby PCs do not offer this option for their network adapters at all (no MSPower_DeviceEnable
        # instance): say so instead of reporting a change that did not happen.
        if (-not $devs.Count) { throw 'No network adapter on this PC offers "Allow the computer to turn off this device to save power"; nothing to change.' }
        $targets = @($devs | Where-Object { $_.Enable })
    }
    foreach ($d in $targets) {
        if ($d.Enable -eq $Enable) { continue }
        Set-CimInstance -InputObject $d.Cim -Property @{ Enable = $Enable } -ErrorAction Stop
        $now = Get-CimInstance -Namespace root/wmi -ClassName MSPower_DeviceEnable -ErrorAction Stop | Where-Object { $_.InstanceName -eq $d.InstanceName }
        if (-not $now -or [bool]$now.Enable -ne $Enable) { throw "Adapter '$($d.Adapter)': the power saving option did not change (still $(-not $Enable))." }
        Write-WinWardenLog -Component 'Network' -Message "Adapter '$($d.Adapter)': 'Allow the computer to turn off this device' = $Enable"
    }
}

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

function Get-WinWardenNameServerKey {
    param([string]$InterfaceGuid, [ValidateSet('v4', 'v6')][string]$Family)
    $svc = if ($Family -eq 'v4') { 'Tcpip' } else { 'Tcpip6' }
    return "HKLM:\SYSTEM\CurrentControlSet\Services\$svc\Parameters\Interfaces\$InterfaceGuid"
}

function Test-WinWardenNameServerValue {
    <# True when the adapter's NameServer value exists (even empty). Read-only. #>
    param([string]$InterfaceGuid, [ValidateSet('v4', 'v6')][string]$Family)
    $k = Get-Item -LiteralPath (Get-WinWardenNameServerKey -InterfaceGuid $InterfaceGuid -Family $Family) -ErrorAction SilentlyContinue   # no key: no value
    return [bool]($k -and $k.GetValueNames() -contains 'NameServer')
}

function Get-WinWardenDnsState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $adapters = foreach ($a in Get-WinWardenDnsAdapters) {
        [pscustomobject]@{
            Alias = $a.Name; Index = $a.ifIndex; Guid = $a.InterfaceGuid
            V4    = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v4)
            V6    = @(Get-WinWardenStaticDns -InterfaceGuid $a.InterfaceGuid -Family v6)
            # Whether the NameServer values exist at all: a reset writes an empty one where there was none.
            V4Exists = Test-WinWardenNameServerValue -InterfaceGuid $a.InterfaceGuid -Family v4
            V6Exists = Test-WinWardenNameServerValue -InterfaceGuid $a.InterfaceGuid -Family v6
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
    $want6 = @(@($Action.IPv6) | Where-Object { $_ })
    foreach ($a in $s.Adapters) {
        if ((@($a.V4) -join ',') -ne (@($Action.IPv4) -join ',')) { return $false }
        if ($want6.Count -and (@($a.V6) -join ',') -ne ($want6 -join ',')) {
            # An adapter with IPv6 unbound keeps no IPv6 DNS list; that is not a missed apply.
            # Read-only probe: if the binding cannot be read, the adapter is treated as IPv6-capable.
            $b6 = Get-NetAdapterBinding -InterfaceAlias $a.Alias -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue
            if (@($a.V6).Count -or -not $b6 -or $b6.Enabled) { return $false }
        }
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
            # Read-only probe: "not found" is the normal answer for a server Windows does not know yet.
            if (-not (Get-DnsClientDohServerAddress -ServerAddress $ip -ErrorAction SilentlyContinue)) {
                try { Add-DnsClientDohServerAddress -ServerAddress $ip -DohTemplate $Action.DohTemplate -AllowFallbackToUdp $true -AutoUpgrade $true -ErrorAction Stop | Out-Null }
                catch {
                    Write-WinWardenLog -Component 'DNS' -Level ERROR -Message "Could not register the DoH template for $ip : $($_.Exception.Message)"
                    throw
                }
            }
        }
    }
    foreach ($a in $adapters) {
        $servers = @($Action.IPv4) + @($Action.IPv6) | Where-Object { $_ }
        Set-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ServerAddresses $servers -ErrorAction Stop
        Write-WinWardenLog -Component 'DNS' -Message "DNS of '$($a.Name)' set to $($servers -join ', ')"
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue   # cache flush only: stale entries expire by themselves if it fails
}

function Restore-WinWardenDnsState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $errors = New-Object System.Collections.Generic.List[string]; $missing = 0
    # Hidden adapters too (a VPN or a disabled NIC keeps its DNS setting).
    $all = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue)
    foreach ($a in @($State.Adapters)) {
        $servers = @(@($a.V4) + @($a.V6) | Where-Object { $_ })
        # ifIndex can change (driver reinstall, adapter re-plugged): find the adapter by its GUID first.
        $nic = if ($a.Guid) { @($all | Where-Object { [string]$_.InterfaceGuid -eq [string]$a.Guid })[0] } else { @($all | Where-Object { $_.ifIndex -eq $a.Index })[0] }
        if (-not $nic) {
            $missing++
            Write-WinWardenLog -Component 'DNS' -Level WARN -Message "Adapter '$($a.Alias)' no longer exists - its DNS servers were not restored."
            continue
        }
        try {
            # Reset both families first, then put back the servers that were set: a family that was on DHCP returns to DHCP.
            Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ResetServerAddresses -ErrorAction Stop
            if ($servers.Count) { Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ServerAddresses $servers -ErrorAction Stop }
            # The reset leaves an empty NameServer value; remove it where none existed before (snapshots from
            # 1.1.4 on record this; older ones do not, and the empty value means the same: servers from DHCP).
            foreach ($fam in 'v4', 'v6') {
                $existed = $a.PSObject.Properties["$($fam.ToUpper())Exists"]
                if (-not $existed -or $existed.Value -ne $false -or @($a.($fam.ToUpper())).Count) { continue }
                $key = Get-WinWardenNameServerKey -InterfaceGuid $nic.InterfaceGuid -Family $fam
                if ((Test-WinWardenNameServerValue -InterfaceGuid $nic.InterfaceGuid -Family $fam) -and -not (Get-WinWardenStaticDns -InterfaceGuid $nic.InterfaceGuid -Family $fam).Count) {
                    Remove-ItemProperty -LiteralPath $key -Name NameServer -ErrorAction Stop
                }
            }
        } catch { $errors.Add("$($a.Alias): $($_.Exception.Message)") }
    }
    # Remove DoH registrations this tool added (those that did not exist before).
    if ($Action.DohTemplate -and (Get-Command Remove-DnsClientDohServerAddress -ErrorAction SilentlyContinue)) {
        foreach ($ip in @($Action.IPv4) + @($Action.IPv6)) {
            if (-not $ip -or $ip -in @($State.DohServers)) { continue }
            if (-not (Get-DnsClientDohServerAddress -ServerAddress $ip -ErrorAction SilentlyContinue)) { continue }
            try { Remove-DnsClientDohServerAddress -ServerAddress $ip -ErrorAction Stop }
            catch { $errors.Add("DoH $ip : $($_.Exception.Message)") }
        }
    }
    Clear-DnsClientCache -ErrorAction SilentlyContinue   # cache flush only: stale entries expire by themselves if it fails
    if ($errors.Count) { throw "DNS not fully restored - $($errors -join '; ')" }
    if ($missing) { return 'NotReverted' }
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
