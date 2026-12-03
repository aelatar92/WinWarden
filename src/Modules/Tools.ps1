<#
    Modules/Tools.ps1 : read-only 'Tool' handlers (Invoke-WinWardenTool_<Handler>) and the small
    interactive helpers that go with them (app blocker, permissions, startup items, Wi-Fi profiles).

    Every tool returns: [pscustomobject]@{ Title; Sections = @( @{Title; Rows} | @{Title; Text} ); Summary }
#>

function New-WinWardenToolResult { param([string]$Title, [object[]]$Sections, [string]$Summary) [pscustomobject]@{ Title = $Title; Sections = @($Sections | Where-Object { $_ }); Summary = $Summary } }

#region Network diagnostics ---------------------------------------------------------------------
function Invoke-WinWardenTool_NetOverview {
    param($Item)
    $rows = foreach ($a in Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Sort-Object Status, Name) {
        $cfg = try { Get-NetIPConfiguration -InterfaceIndex $a.ifIndex -ErrorAction Stop } catch { $null }   # disconnected adapters have no IP interface
        [pscustomobject]@{
            Adapter = $a.Name; Status = [string]$a.Status; Speed = $a.LinkSpeed; MAC = $a.MacAddress
            IPv4    = (@($cfg.IPv4Address.IPAddress) -join ', ')
            Gateway = (@($cfg.IPv4DefaultGateway.NextHop) -join ', ')
            DNS     = (@((Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue).ServerAddresses) -join ', ')
        }
    }
    $wifi = (netsh.exe wlan show interfaces 2>$null) -join "`n"
    $sections = @(@{ Title = 'Adapters'; Rows = @($rows) })
    if ($wifi -match 'SSID') { $sections += @{ Title = 'Wi-Fi'; Text = $wifi } }
    $up = @($rows | Where-Object { $_.Status -eq 'Up' }).Count
    New-WinWardenToolResult -Title $Item.Title -Sections $sections -Summary "$up connected adapter(s)."
}

function Invoke-WinWardenTool_ConnectivityTest {
    param($Item)
    $steps = New-Object System.Collections.Generic.List[object]
    function Add-Step($Step, $Ok, $Detail) { $steps.Add([pscustomobject]@{ Step = $Step; Result = $(if ($Ok) { 'Pass' } else { 'Fail' }); Detail = $Detail }) }
    $up = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    Add-Step 'Network adapter' ($up.Count -gt 0) $(if ($up) { ($up.Name -join ', ') } else { 'No connected adapter - check cable / Wi-Fi.' })
    $gw = (Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Sort-Object RouteMetric | Select-Object -First 1).NextHop
    $gwOk = $false; if ($gw) { $gwOk = Test-Connection -ComputerName $gw -Count 2 -Quiet -ErrorAction SilentlyContinue }
    Add-Step 'Router (gateway)' $gwOk $(if ($gw) { "$gw" } else { 'No default gateway (no IP from router?)' })
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $dns = Resolve-DnsName -Name 'www.microsoft.com' -Type A -DnsOnly -ErrorAction SilentlyContinue
    $sw.Stop()
    Add-Step 'DNS resolution' ($null -ne $dns) $(if ($dns) { "www.microsoft.com resolved in $($sw.ElapsedMilliseconds) ms" } else { 'DNS failed - try Repairs > Flush DNS or another DNS provider.' })
    $probe = '1.1.1.1'   # public host for ping, path MTU and traceroute (listed in the README network requests)
    $inet = Test-Connection -ComputerName $probe -Count 2 -Quiet -ErrorAction SilentlyContinue
    Add-Step "Internet (ping $probe)" $inet $(if ($inet) { 'Reachable' } else { 'Unreachable (ISP or firewall)' })
    # Windows' own connectivity probe (plain HTTP on purpose: captive portals intercept it).
    $webOk = $false; $hd = ''
    try { $r = Invoke-WebRequest -Uri 'http://www.msftconnecttest.com/connecttest.txt' -UseBasicParsing -TimeoutSec 8; $webOk = $r.Content -match 'Microsoft Connect Test'; $hd = "HTTP $($r.StatusCode)" } catch { $hd = $_.Exception.Message }
    Add-Step 'Web access (NCSI probe)' $webOk $hd
    # MTU: largest unfragmented ping payload + 28 bytes of headers.
    $mtu = $null
    if ($inet) {
        $lo = 1200; $hi = 1472
        while ($lo -lt $hi) {
            $mid = [int][math]::Ceiling(($lo + $hi) / 2)
            & ping.exe -n 1 -w 1500 -f -l $mid $probe | Out-Null
            if ($LASTEXITCODE -eq 0) { $lo = $mid } else { $hi = $mid - 1 }
        }
        $mtu = $lo + 28
        Add-Step 'Path MTU' ($mtu -ge 1400) "$mtu bytes$(if ($mtu -lt 1400) { ' (low: VPN/PPPoE? may cause slow sites)' })"
    }
    $trace = $null
    if ($inet) {
        $t = Test-NetConnection -ComputerName $probe -TraceRoute -Hops 15 -WarningAction SilentlyContinue -ErrorAction SilentlyContinue
        if ($t -and @($t.TraceRoute).Count) { $hops = @($t.TraceRoute); $trace = (0..($hops.Count - 1) | ForEach-Object { '{0,2}  {1}' -f ($_ + 1), $hops[$_] }) -join "`n" }
    }
    $firstFail = $steps | Where-Object { $_.Result -eq 'Fail' } | Select-Object -First 1
    $summary = if ($firstFail) { "Connection breaks at: $($firstFail.Step)" } else { 'All checks passed.' }
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Checks'; Rows = $steps.ToArray() }, $(if ($trace) { @{ Title = "Traceroute to $probe"; Text = $trace } })) -Summary $summary
}

function Invoke-WinWardenTool_DnsBenchmark {
    param($Item)
    $current = @(Get-WinWardenDnsAdapters | ForEach-Object { (Get-DnsClientServerAddress -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses } | Select-Object -Unique)
    $servers = [ordered]@{}
    foreach ($c in $current) { $servers["Current ($c)"] = $c }
    $servers['Cloudflare'] = '1.1.1.1'; $servers['Quad9'] = '9.9.9.9'; $servers['Google'] = '8.8.8.8'; $servers['AdGuard'] = '94.140.14.14'
    $names = 'www.wikipedia.org', 'www.github.com', 'www.bbc.co.uk', 'www.amazon.com', 'www.reddit.com'
    $rows = foreach ($k in $servers.Keys) {
        $times = @(); $fail = 0
        foreach ($n in $names) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $ok = Resolve-DnsName -Name $n -Server $servers[$k] -Type A -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction SilentlyContinue
            $sw.Stop()
            if ($ok) { $times += $sw.ElapsedMilliseconds } else { $fail++ }
        }
        [pscustomobject]@{ Provider = $k; Server = $servers[$k]; AverageMs = $(if ($times) { [int](($times | Measure-Object -Average).Average) } else { $null }); Failures = $fail }
    }
    $best = $rows | Where-Object { $_.Failures -eq 0 -and $_.AverageMs } | Sort-Object AverageMs | Select-Object -First 1
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Results (uncached lookups, 5 domains)'; Rows = @($rows | Sort-Object { if ($_.AverageMs) { $_.AverageMs } else { 99999 } }) }) `
        -Summary $(if ($best) { "Fastest: $($best.Provider) ($($best.AverageMs) ms)." } else { 'No DNS server answered.' })
}

function Invoke-WinWardenTool_WifiReport {
    param($Item)
    $out = (netsh.exe wlan show wlanreport 2>&1) -join "`n"
    $file = Join-Path $env:ProgramData 'Microsoft\Windows\WlanReport\wlan-report-latest.html'
    if (-not (Test-Path $file)) { throw "WLAN report was not generated (no Wi-Fi adapter?). $out" }
    [pscustomobject]@{ Title = $Item.Title; Sections = @(@{ Title = 'Report'; Text = "Report generated:`n$file" }); Summary = 'Report generated.'; OpenFile = $file }
}

function Invoke-WinWardenTool_ActiveConnections {
    param($Item)
    $procs = @{}; Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $procs[[int]$_.Id] = $_.ProcessName }
    $est = foreach ($c in Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $_.RemoteAddress -notmatch '^(127\.|::1)' }) {
        [pscustomobject]@{ Process = $procs[[int]$c.OwningProcess]; PID = $c.OwningProcess; Remote = "$($c.RemoteAddress):$($c.RemotePort)"; Local = "$($c.LocalAddress):$($c.LocalPort)" }
    }
    $listen = foreach ($c in Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalAddress -notmatch '^(127\.|::1)' }) {
        [pscustomobject]@{ Process = $procs[[int]$c.OwningProcess]; PID = $c.OwningProcess; Port = $c.LocalPort; Address = $c.LocalAddress }
    }
    New-WinWardenToolResult -Title $Item.Title -Sections @(
        @{ Title = 'Established connections'; Rows = @($est | Sort-Object Process) },
        @{ Title = 'Listening on the network (reachable from other devices if the firewall allows)'; Rows = @($listen | Sort-Object Port -Unique) }
    ) -Summary "$(@($est).Count) connection(s), $(@($listen).Count) listening port(s)."
}

function Invoke-WinWardenTool_ProxyInspector {
    param($Item)
    $is = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    $rows = @(
        [pscustomobject]@{ Setting = 'User proxy enabled'; Value = [bool]$is.ProxyEnable; Note = $(if ($is.ProxyEnable) { 'Traffic goes through a proxy' } else { '' }) },
        [pscustomobject]@{ Setting = 'User proxy server'; Value = $is.ProxyServer; Note = '' },
        [pscustomobject]@{ Setting = 'Auto-config script (PAC)'; Value = $is.AutoConfigURL; Note = $(if ($is.AutoConfigURL) { 'Check you recognise this URL' } else { '' }) },
        [pscustomobject]@{ Setting = 'Auto-detect (WPAD)'; Value = $(if ($null -eq $is.AutoDetect) { 'default (on)' } else { [bool]$is.AutoDetect }); Note = '' },
        [pscustomobject]@{ Setting = 'HTTP_PROXY / HTTPS_PROXY'; Value = "$env:HTTP_PROXY $env:HTTPS_PROXY".Trim(); Note = '' }
    )
    $winhttp = (netsh.exe winhttp show proxy) -join "`n"
    $suspicious = ($is.ProxyEnable -eq 1) -or $is.AutoConfigURL -or ($winhttp -notmatch 'Direct access')
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'User (WinINet)'; Rows = $rows }, @{ Title = 'System (WinHTTP)'; Text = $winhttp }) `
        -Summary $(if ($suspicious) { 'A proxy is configured - verify it is expected (Repairs > Reset proxy).' } else { 'Direct connection, no proxy.' })
}

function Invoke-WinWardenTool_HostsInspector {
    param($Item)
    $file = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $sensitive = 'microsoft|windows|google|apple|amazon|paypal|bank|facebook|github|update|defender|avast|kaspersky|eset|norton|mcafee|bitdefender'
    $rows = foreach ($l in Get-Content $file -ErrorAction SilentlyContinue) {
        $t = ($l -replace '#.*$', '').Trim()
        if (-not $t) { continue }
        $parts = @($t -split '\s+')
        $ip = $parts[0]
        if ($parts.Count -lt 2) { [pscustomobject]@{ Host = '(none)'; Address = $ip; Assessment = 'INVALID: address without a host name' }; continue }
        foreach ($h in $parts[1..($parts.Count - 1)]) {
            $blocking = $ip -in '0.0.0.0', '127.0.0.1', '::1', '::'
            $flag = if (-not $blocking -and $h -match $sensitive) { 'SUSPICIOUS: redirects a well-known site' } elseif ($blocking -and $h -match 'update|defender|avast|kaspersky|eset|norton|mcafee|bitdefender') { 'WARNING: blocks a security/update host' } elseif ($blocking) { 'block' } else { 'redirect' }
            [pscustomobject]@{ Host = $h; Address = $ip; Assessment = $flag }
        }
    }
    $bad = @($rows | Where-Object { $_.Assessment -match 'SUSPICIOUS|WARNING|INVALID' }).Count
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = "Active entries in $file"; Rows = @($rows) }) -Summary $(if (-not $rows) { 'Hosts file has no active entries (default).' } elseif ($bad) { "$bad suspicious entr(y/ies) found." } else { "$(@($rows).Count) entr(y/ies), none suspicious." })
}

function Get-WinWardenWifiProfiles {
    <#
        Saved Wi-Fi profiles, read from netsh's XML export: the XML is the same in every Windows language,
        unlike the text of 'netsh wlan show'. The export has no clear-text keys and is deleted right away.
    #>
    $tmp = Join-Path $env:TEMP ('ww-wlan-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        & netsh.exe wlan export profile folder="$tmp" 2>&1 | Out-Null
        foreach ($f in Get-ChildItem -LiteralPath $tmp -Filter *.xml -ErrorAction SilentlyContinue) {
            try { [xml]$x = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 } catch { continue }
            $p = $x.WLANProfile
            if (-not $p) { continue }
            $auth = [string]$p.MSM.security.authEncryption.authentication
            [pscustomobject]@{
                Name           = [string]$p.name
                Authentication = $(if ($auth) { $auth } else { 'unknown' })
                AutoConnect    = $(if ($p.connectionMode) { [string]$p.connectionMode } else { 'unknown' })
            }
        }
    } finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
function Remove-WinWardenWifiProfile { param([Parameter(Mandatory)][string]$Name) & netsh.exe wlan delete profile name="$Name" | Out-Null; Write-WinWardenLog -Component 'WiFi' -Level OK -Message "Deleted Wi-Fi profile '$Name'." }

function Invoke-WinWardenTool_WifiProfiles {
    param($Item)
    $p = @(Get-WinWardenWifiProfiles)
    $weak = @($p | Where-Object { $_.Authentication -match 'Open|WEP' }).Count
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Saved networks'; Rows = $p }) -Summary "$($p.Count) saved network(s)$(if ($weak) { ", $weak open/WEP (insecure)" })."
}

function Invoke-WinWardenTool_PublicIp {
    param($Item)
    $r = Invoke-RestMethod -Uri 'https://api.ipify.org?format=json' -TimeoutSec 10
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Public IP'; Text = $r.ip }) -Summary "Public IP: $($r.ip)"
}

function Invoke-WinWardenTool_NetworkHealthReport {
    param($Item)
    $parts = foreach ($h in 'NetOverview', 'ConnectivityTest', 'ProxyInspector', 'HostsInspector', 'DnsBenchmark') {
        $res = & "Invoke-WinWardenTool_$h" -Item ([pscustomobject]@{ Title = $h })
        foreach ($s in $res.Sections) { @{ Title = "$h - $($s.Title)"; Rows = $s.Rows; Text = $s.Text } }
        @{ Title = "$h - summary"; Text = $res.Summary }
    }
    $file = Join-Path (Get-WinWardenDataPath -Child Reports) ('NetworkHealth-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.html')
    ConvertTo-WinWardenHtml -Title 'WinWarden network health report' -Sections @($parts) | Set-Content -LiteralPath $file -Encoding UTF8
    [pscustomobject]@{ Title = $Item.Title; Sections = @($parts); Summary = "Report saved to $file"; OpenFile = $file }
}

function Get-WinWardenAppBlocks {
    <#
        WinWarden's outbound block rules for programs: the Firewall center ones ("WinWarden - Block <file> (<hash>)",
        undoable) and the older "WinWarden - Block app <file>" rules. Program = exact path from the rule's filter.
    #>
    $map = Get-WinWardenFirewallRuleMap
    foreach ($r in Get-NetFirewallRule -Group 'WinWarden' -Direction Outbound -Action Block -ErrorAction SilentlyContinue) {
        if ($r.DisplayName -notlike 'WinWarden - Block *' -or -not $map[$r.Name]) { continue }
        [pscustomobject]@{ Name = $r.Name; Rule = $r.DisplayName; Program = $map[$r.Name]; Enabled = [string]$r.Enabled }
    }
}
function Add-WinWardenAppBlock {
    <# Blocks a program from the internet (outbound). Same rule and undoable session as the Firewall center. #>
    param([Parameter(Mandatory)][string]$Program)
    $full = (Resolve-Path -LiteralPath $Program -ErrorAction Stop).ProviderPath
    return (Set-WinWardenAppFirewall -Program $full -Mode Block)
}
function Remove-WinWardenAppBlock {
    <# Removes the block rules of exactly this program (full path) or this rule name. Never matches by partial name. #>
    param([Parameter(Mandatory)][string]$ProgramOrRule)
    $full = try { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ProgramOrRule) } catch { $ProgramOrRule }
    $rules = @(Get-WinWardenAppBlocks | Where-Object { $_.Rule -eq $ProgramOrRule -or $_.Program -ieq $full -or $_.Program -ieq $ProgramOrRule })
    if (-not $rules) { throw "No WinWarden block rule for '$ProgramOrRule'. Use the program's full path or the exact rule name (see -Tool Tools.AppBlocker)." }
    foreach ($r in $rules) { Remove-NetFirewallRule -Name $r.Name; Write-WinWardenLog -Component 'Firewall' -Level OK -Message "Unblocked $($r.Program) (rule '$($r.Rule)')" }
}
function Invoke-WinWardenTool_AppBlocker {
    param($Item)
    $rows = foreach ($r in Get-WinWardenAppBlocks) { [pscustomobject]@{ Rule = $r.Rule; Program = $r.Program; Enabled = $r.Enabled } }
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Blocked programs'; Rows = @($rows) }) -Summary "$(@($rows).Count) program(s) blocked."
}
#endregion

#region Privacy tools ---------------------------------------------------------------------------
function Invoke-WinWardenTool_PrivacyScore {
    param($Item)
    $audit = @(Invoke-WinWardenAudit)
    $score = Get-WinWardenPrivacyScore -Audit $audit
    $open = @($audit | Where-Object { $_.Kind -eq 'Tweak' -and $_.Recommended -and $_.Category -in 'Privacy', 'Ads', 'AI', 'Security', 'Network', 'Browsers' -and $_.Status -in 'NotApplied', 'Partial' } |
        Select-Object Category, Title, Risk, Status, Id)
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = "Score: $score / 100"; Text = "Based on $(@($audit | Where-Object { $_.Recommended -and $_.Kind -eq 'Tweak' }).Count) recommended tweaks." }, @{ Title = 'Still open (apply these to raise the score)'; Rows = $open }) -Summary "Privacy score: $score / 100"
}

function ConvertFrom-WinWardenFileTime { param($Value) if ($Value -and [int64]$Value -gt 0) { try { [DateTime]::FromFileTime([int64]$Value).ToString('yyyy-MM-dd HH:mm') } catch { '' } } else { '' } }

function Get-WinWardenAppPermissions {
    <# Reads the capability consent store for camera, microphone and location. #>
    $base = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\CapabilityAccessManager\ConsentStore'
    foreach ($cap in 'webcam', 'microphone', 'location') {
        $root = Join-Path $base $cap
        if (-not (Test-Path $root)) { continue }
        $keys = @(Get-ChildItem $root -ErrorAction SilentlyContinue | Where-Object { $_.PSChildName -ne 'NonPackaged' })
        $keys += @(Get-ChildItem (Join-Path $root 'NonPackaged') -ErrorAction SilentlyContinue)
        foreach ($k in $keys) {
            $p = Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue
            [pscustomobject]@{
                Capability = $cap
                App        = ($k.PSChildName -replace '#', '\') -replace '_[a-z0-9]{13}$', ''
                Access     = $p.Value
                LastUsed   = ConvertFrom-WinWardenFileTime $p.LastUsedTimeStop
                InUse      = ($p.LastUsedTimeStart -and (-not $p.LastUsedTimeStop -or [int64]$p.LastUsedTimeStop -eq 0))
                Key        = $k.PSPath
            }
        }
    }
}
function Set-WinWardenAppPermission {
    param([Parameter(Mandatory)][string]$Key, [ValidateSet('Allow', 'Deny')][string]$Value = 'Deny')
    Set-ItemProperty -LiteralPath $Key -Name Value -Value $Value -Type String
    Write-WinWardenLog -Component 'Permissions' -Level OK -Message "Set $Value for $Key"
}
function Invoke-WinWardenTool_AppPermissions {
    param($Item)
    $rows = @(Get-WinWardenAppPermissions | Sort-Object Capability, LastUsed -Descending | Select-Object Capability, App, Access, LastUsed, InUse)
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Apps with access history'; Rows = $rows }) -Summary "$(@($rows | Where-Object { $_.LastUsed }).Count) app(s) used a sensitive device."
}

$script:WinWardenStartupLocations = @(
    @{ Name = 'HKCU Run'; Key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
    @{ Name = 'HKLM Run'; Key = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run'; Approved = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' },
    @{ Name = 'HKLM Run (32-bit)'; Key = 'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'; Approved = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
)
function Get-WinWardenStartupItems {
    foreach ($loc in $script:WinWardenStartupLocations) {
        $p = Get-ItemProperty $loc.Key -ErrorAction SilentlyContinue
        if (-not $p) { continue }
        foreach ($prop in $p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) {
            $ap = (Get-ItemProperty $loc.Approved -ErrorAction SilentlyContinue).($prop.Name)
            [pscustomobject]@{ Name = $prop.Name; Command = [string]$prop.Value; Location = $loc.Name; Enabled = -not ($ap -and ($ap[0] -band 1)) }
        }
    }
    foreach ($f in @([Environment]::GetFolderPath('Startup'), [Environment]::GetFolderPath('CommonStartup'))) {
        $approved = if ($f -like "$env:APPDATA*") { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' } else { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
        foreach ($i in Get-ChildItem $f -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'desktop.ini' }) {
            $ap = (Get-ItemProperty $approved -ErrorAction SilentlyContinue).($i.Name)
            [pscustomobject]@{ Name = $i.Name; Command = $i.FullName; Location = $(if ($f -like "$env:APPDATA*") { 'Startup folder (user)' } else { 'Startup folder (all users)' }); Enabled = -not ($ap -and ($ap[0] -band 1)) }
        }
    }
}
function Set-WinWardenStartupItem {
    <# Enables/disables a startup entry the same way Task Manager does (StartupApproved), fully reversible. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Location, [Parameter(Mandatory)][bool]$Enabled)
    $approved = switch -Wildcard ($Location) {
        'HKCU Run' { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        'HKLM Run' { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run' }
        'HKLM Run (32-bit)' { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run32' }
        'Startup folder (user)' { 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
        default { 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder' }
    }
    if (-not (Test-Path $approved)) { New-Item -Path $approved -Force | Out-Null }
    $bytes = New-Object byte[] 12
    $bytes[0] = if ($Enabled) { 2 } else { 3 }
    if (-not $Enabled) { [BitConverter]::GetBytes((Get-Date).ToFileTime()).CopyTo($bytes, 4) }
    New-ItemProperty -Path $approved -Name $Name -PropertyType Binary -Value $bytes -Force | Out-Null
    Write-WinWardenLog -Component 'Startup' -Level OK -Message "$(if ($Enabled) { 'Enabled' } else { 'Disabled' }) startup item '$Name' ($Location)."
}
function Invoke-WinWardenTool_StartupItems {
    param($Item)
    $rows = @(Get-WinWardenStartupItems)
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Startup entries'; Rows = $rows }) -Summary "$(@($rows | Where-Object Enabled).Count) of $($rows.Count) startup item(s) enabled."
}

function Invoke-WinWardenTool_ThirdPartyTasks {
    param($Item)
    $rows = foreach ($t in Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' }) {
        $acts = @($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join ' | '
        $flag = ''
        if ($acts -match '\\Temp\\|\\AppData\\|\\Users\\Public\\|ProgramData\\[^\\]+\.(exe|ps1|vbs|js)') { $flag = 'Runs from a user/temp folder' }
        if ($acts -match $script:WinWardenSuspiciousCommand) { $flag = 'SUSPICIOUS: obfuscated or script-host command' }
        if ($t.TaskPath -like '\WinWarden\*') { $flag = 'WinWarden task' }
        [pscustomobject]@{ Task = "$($t.TaskPath)$($t.TaskName)"; State = [string]$t.State; Author = $t.Author; Action = $acts; Flag = $flag }
    }
    $sus = @($rows | Where-Object { $_.Flag -like 'SUSPICIOUS*' }).Count
    $own = @($rows | Where-Object { $_.Flag -eq 'WinWarden task' }).Count
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Non-Microsoft scheduled tasks'; Rows = @($rows | Sort-Object Flag -Descending) }) -Summary "$(@($rows).Count - $own) task(s) from other programs$(if ($sus) { ", $sus suspicious" })$(if ($own) { " (plus $own of WinWarden's own)" })."
}
#endregion

#region Hardware --------------------------------------------------------------------------------
function Invoke-WinWardenTool_SystemReport {
    param($Item)
    $i = Get-WinWardenSystemInfo
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $bb = Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue
    $gpu = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) -join ', '
    $tpm = try { $t = Get-Tpm -ErrorAction Stop; "Present: $($t.TpmPresent), Ready: $($t.TpmReady)" } catch { 'Unknown (requires admin)' }
    $sb = try { if (Confirm-SecureBootUEFI -ErrorAction Stop) { 'On' } else { 'Off' } } catch { 'Not supported (legacy BIOS) or unknown' }
    $rows = @(
        [pscustomobject]@{ Item = 'Windows'; Value = "$($i.ProductName) $($i.DisplayVer) (build $($i.Build).$($i.UBR)), $($i.Edition)" }
        [pscustomobject]@{ Item = 'Computer'; Value = "$($cs.Manufacturer) $($cs.Model)" }
        [pscustomobject]@{ Item = 'Motherboard'; Value = "$($bb.Manufacturer) $($bb.Product)" }
        [pscustomobject]@{ Item = 'BIOS'; Value = "$($bios.SMBIOSBIOSVersion) ($($bios.ReleaseDate))" }
        [pscustomobject]@{ Item = 'CPU'; Value = "$($cpu.Name) - $($cpu.NumberOfCores) cores / $($cpu.NumberOfLogicalProcessors) threads" }
        [pscustomobject]@{ Item = 'Memory'; Value = "$([math]::Round($cs.TotalPhysicalMemory / 1GB, 1)) GB" }
        [pscustomobject]@{ Item = 'GPU'; Value = $gpu }
        [pscustomobject]@{ Item = 'TPM'; Value = $tpm }
        [pscustomobject]@{ Item = 'Secure Boot'; Value = $sb }
        [pscustomobject]@{ Item = 'Form factor'; Value = $(if ($i.IsLaptop) { 'Laptop' } else { 'Desktop' }) }
        [pscustomobject]@{ Item = 'NPU'; Value = $(if ($i.HasNpu) { 'Present' } else { 'Not detected' }) }
    )
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'System'; Rows = $rows }) -Summary "$($cs.Manufacturer) $($cs.Model)"
}

function Invoke-WinWardenTool_DiskHealth {
    param($Item)
    $rows = foreach ($d in Get-PhysicalDisk -ErrorAction SilentlyContinue) {
        $rc = $d | Get-StorageReliabilityCounter -ErrorAction SilentlyContinue
        [pscustomobject]@{
            Disk = $d.FriendlyName; Type = [string]$d.MediaType; Bus = [string]$d.BusType; SizeGB = [math]::Round($d.Size / 1GB)
            Health = [string]$d.HealthStatus; WearPercent = $rc.Wear; TemperatureC = $rc.Temperature
            ReadErrors = $rc.ReadErrorsUncorrected; WriteErrors = $rc.WriteErrorsUncorrected; PowerOnHours = $rc.PowerOnHours
        }
    }
    $trim = (fsutil.exe behavior query DisableDeleteNotify) -join "`n"
    $bad = @($rows | Where-Object { $_.Health -ne 'Healthy' }).Count
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'Physical disks'; Rows = @($rows) }, @{ Title = 'TRIM (DisableDeleteNotify = 0 means TRIM is on)'; Text = $trim }) `
        -Summary $(if ($bad) { "$bad disk(s) NOT healthy - back up your data." } else { 'All disks report Healthy.' })
}

function Invoke-WinWardenTool_BatteryReport {
    param($Item)
    $dir = Get-WinWardenDataPath -Child Reports
    $xml = Join-Path $dir 'battery-report.xml'; $html = Join-Path $dir 'battery-report.html'
    & powercfg.exe /batteryreport /xml /output $xml | Out-Null
    & powercfg.exe /batteryreport /output $html | Out-Null
    [xml]$x = Get-Content $xml -Raw
    $rows = foreach ($b in $x.BatteryReport.Batteries.Battery) {
        $design = [double]$b.DesignCapacity; $full = [double]$b.FullChargeCapacity
        [pscustomobject]@{ Battery = $b.Id; Manufacturer = $b.Manufacturer; DesignmWh = $design; FullChargemWh = $full; HealthPercent = $(if ($design) { [int](100 * $full / $design) } else { $null }); Cycles = $b.CycleCount }
    }
    [pscustomobject]@{ Title = $Item.Title; Sections = @(@{ Title = 'Batteries'; Rows = @($rows) }); Summary = "Battery health: $(@($rows | ForEach-Object { "$($_.HealthPercent)%" }) -join ', ')"; OpenFile = $html }
}

function Invoke-WinWardenTool_CrashAnalyzer {
    param($Item)
    $since = (Get-Date).AddDays(-30)
    $bsod = foreach ($e in Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1001; ProviderName = 'Microsoft-Windows-WER-SystemErrorReporting'; StartTime = $since } -ErrorAction SilentlyContinue) {
        $code = if ($e.Message -match '0x[0-9a-fA-F]{8}') { $Matches[0] } else { '' }
        [pscustomobject]@{ Time = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm'); StopCode = $code; Detail = ($e.Message -split "`n")[0] }
    }
    $power = foreach ($e in Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 41; ProviderName = 'Microsoft-Windows-Kernel-Power'; StartTime = $since } -ErrorAction SilentlyContinue) {
        [pscustomobject]@{ Time = $e.TimeCreated.ToString('yyyy-MM-dd HH:mm'); Event = 'Unexpected shutdown / power loss (Kernel-Power 41)' }
    }
    $apps = Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000; StartTime = $since } -ErrorAction SilentlyContinue |
        ForEach-Object { if ($_.Message -match '(?m)^Faulting application name: ([^,]+)') { $Matches[1] } else { ($_.Properties[0].Value) } } |
        Group-Object | Sort-Object Count -Descending | Select-Object -First 15 @{ n = 'Application'; e = { $_.Name } }, Count
    $dumps = Get-ChildItem (Join-Path $env:SystemRoot 'Minidump') -Filter *.dmp -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object Name, @{ n = 'Time'; e = { $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm') } }
    New-WinWardenToolResult -Title $Item.Title -Sections @(
        @{ Title = 'Blue screens (last 30 days)'; Rows = @($bsod) },
        @{ Title = 'Unexpected shutdowns'; Rows = @($power) },
        @{ Title = 'Most crashing applications'; Rows = @($apps) },
        @{ Title = 'Minidump files'; Rows = @($dumps) }
    ) -Summary "$(@($bsod).Count) blue screen(s), $(@($power).Count) unexpected shutdown(s) in 30 days."
}
#endregion

#region Backup / support ------------------------------------------------------------------------
function Invoke-WinWardenTool_RestorePoints {
    param($Item)
    $rows = foreach ($r in Get-WinWardenRestorePoints) {
        [pscustomobject]@{ Sequence = $r.SequenceNumber; Created = ([Management.ManagementDateTimeConverter]::ToDateTime($r.CreationTime)).ToString('yyyy-MM-dd HH:mm'); Description = $r.Description }
    }
    New-WinWardenToolResult -Title $Item.Title -Sections @(@{ Title = 'System Restore points'; Rows = @($rows) }) -Summary "$(@($rows).Count) restore point(s). Use rstrui.exe to restore one."
}

function Invoke-WinWardenTool_EnvironmentReport {
    param($Item)
    $sys = Invoke-WinWardenTool_SystemReport -Item ([pscustomobject]@{ Title = 'System' })
    $pre = Invoke-WinWardenPreflight
    $audit = @(Invoke-WinWardenAudit | Where-Object { $_.Kind -eq 'Tweak' })
    $applied = @($audit | Where-Object { $_.Status -in 'Applied', 'Partial' } | Select-Object Category, Title, Status)
    $errors = @(Get-WinWardenLogTail -Count 2000 | Where-Object { $_.Level -in 'ERROR', 'WARN' } | Select-Object -Last 50 Time, Level, Component, Message)
    $sessions = @(Get-WinWardenSessions | Select-Object -First 15 Id, Mode, Status, Profile, Created)
    $file = Join-Path (Get-WinWardenDataPath -Child Reports) ('Support-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.html')
    $sections = @($sys.Sections) + @(@{ Title = 'Preflight'; Rows = @($pre) }, @{ Title = 'Applied tweaks'; Rows = $applied }, @{ Title = 'Recent sessions'; Rows = $sessions }, @{ Title = 'Recent warnings and errors'; Rows = $errors })
    ConvertTo-WinWardenHtml -Title 'WinWarden support report' -Sections $sections | Set-Content -LiteralPath $file -Encoding UTF8
    [pscustomobject]@{ Title = $Item.Title; Sections = $sections; Summary = "Saved to $file (contains no passwords or personal files)."; OpenFile = $file }
}
#endregion
