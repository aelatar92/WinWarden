<#
    Modules/Monitor.ps1 : live privacy monitor.

    Samples the TCP connection table, maps remote IPs to host names (DNS client cache first, reverse DNS as a
    fallback, both cached), and classifies hosts against Catalog/lists/trackers.json
    (Telemetry / Ads / Analytics / Content). Read-only: nothing on the system is changed.
#>

$script:WinWardenTrackers = $null
$script:WinWardenPtrCache = @{}

function Get-WinWardenTrackerList {
    if (-not $script:WinWardenTrackers) {
        $script:WinWardenTrackers = @((Get-WinWardenResource -RelativePath 'Catalog/lists/trackers.json' | ConvertFrom-Json).Trackers |
            Sort-Object { $_.Domain.Length } -Descending)
    }
    return $script:WinWardenTrackers
}

function Get-WinWardenTrackerMatch {
    <# Returns the tracker entry for a host name (exact or sub-domain match), or $null. #>
    param([string]$HostName)
    if ([string]::IsNullOrWhiteSpace($HostName)) { return $null }
    $h = $HostName.TrimEnd('.').ToLowerInvariant()
    foreach ($t in Get-WinWardenTrackerList) {
        $d = $t.Domain.ToLowerInvariant()
        if ($h -eq $d -or $h.EndsWith('.' + $d)) { return $t }
    }
    return $null
}

function Test-WinWardenPrivateAddress {
    param([string]$Address)
    return ($Address -match '^(10\.|127\.|169\.254\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|0\.0\.0\.0|::1$|fe80:|fc|fd)' -or $Address -eq '::')
}

function Get-WinWardenDnsMap {
    <# IP -> host name from the DNS client cache (what programs actually looked up). #>
    $map = @{}
    foreach ($r in Get-DnsClientCache -ErrorAction SilentlyContinue) {
        if ($r.Type -in 1, 28 -and $r.Data) {
            $name = if ($r.Entry) { $r.Entry } else { $r.Name }
            if (-not $map.ContainsKey([string]$r.Data)) { $map[[string]$r.Data] = [string]$name }
        }
    }
    return $map
}

function Resolve-WinWardenHost {
    <# Host for an IP: DNS cache map, then a cached reverse lookup (quick timeout). #>
    param([string]$Address, [hashtable]$DnsMap, [switch]$NoReverse)
    if ($DnsMap -and $DnsMap.ContainsKey($Address)) { return $DnsMap[$Address] }
    if ($script:WinWardenPtrCache.ContainsKey($Address)) { return $script:WinWardenPtrCache[$Address] }
    if ($NoReverse) { return '' }
    $name = ''
    try {
        $r = Resolve-DnsName -Name $Address -Type PTR -QuickTimeout -DnsOnly -ErrorAction Stop | Where-Object { $_.NameHost } | Select-Object -First 1
        if ($r) { $name = [string]$r.NameHost }
    } catch { }
    $script:WinWardenPtrCache[$Address] = $name
    return $name
}

function Get-WinWardenConnectionSample {
    <# One snapshot of outbound internet connections with process, host and tracker classification. #>
    param([switch]$NoReverse)
    $procs = @{}
    foreach ($p in Get-Process -ErrorAction SilentlyContinue) { $procs[[int]$p.Id] = $p }
    $dns = Get-WinWardenDnsMap
    $conns = Get-NetTCPConnection -State Established, SynSent -ErrorAction SilentlyContinue | Where-Object { -not (Test-WinWardenPrivateAddress $_.RemoteAddress) }
    foreach ($c in $conns) {
        $p = $procs[[int]$c.OwningProcess]
        $path = ''; try { if ($p) { $path = [string]$p.Path } } catch { }
        $hostName = Resolve-WinWardenHost -Address $c.RemoteAddress -DnsMap $dns -NoReverse:$NoReverse
        $t = Get-WinWardenTrackerMatch -HostName $hostName
        [pscustomobject]@{
            Process  = $(if ($p) { $p.ProcessName } else { "PID $($c.OwningProcess)" })
            PID      = [int]$c.OwningProcess
            Path     = $path
            Remote   = [string]$c.RemoteAddress
            Port     = [int]$c.RemotePort
            Host     = $hostName
            Category = $(if ($t) { $t.Category } else { '' })
            Owner    = $(if ($t) { $t.Owner } else { '' })
        }
    }
}

function Update-WinWardenMonitorState {
    <#
        Merges a sample into a state table keyed by process+host+port. New tracker hits are appended to
        Logs\monitor-yyyyMMdd.jsonl. Returns the rows that are new in this sample.
    #>
    param([Parameter(Mandatory)][hashtable]$State, [object[]]$Sample)
    $now = Get-Date
    $new = New-Object System.Collections.Generic.List[object]
    foreach ($s in @($Sample)) {
        $hostKey = if ($s.Host) { $s.Host } else { $s.Remote }
        $key = "$($s.Process)|$hostKey|$($s.Port)"
        if ($State.ContainsKey($key)) {
            $e = $State[$key]; $e.LastSeen = $now; $e.Hits++
        } else {
            $e = [pscustomobject]@{ Process = $s.Process; Path = $s.Path; Host = $hostKey; Remote = $s.Remote; Port = $s.Port
                Category = $s.Category; Owner = $s.Owner; FirstSeen = $now; LastSeen = $now; Hits = 1 }
            $State[$key] = $e
            $new.Add($e)
            if ($s.Category) {
                $line = ([pscustomobject]@{ Time = $now.ToString('o'); Process = $s.Process; Path = $s.Path; Host = $hostKey; Port = $s.Port; Category = $s.Category; Owner = $s.Owner } | ConvertTo-Json -Compress)
                try { [IO.File]::AppendAllText((Join-Path (Get-WinWardenDataPath -Child Logs) ("monitor-{0}.jsonl" -f $now.ToString('yyyyMMdd'))), $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false))) } catch { }
            }
        }
    }
    return $new.ToArray()
}

function Invoke-WinWardenMonitor {
    <# CLI: watch for -Seconds and print each new tracker connection as it appears. Returns the aggregated table. #>
    param([int]$Seconds = 60, [int]$IntervalSeconds = 3, [switch]$All)
    $state = @{}
    $end = (Get-Date).AddSeconds($Seconds)
    Write-Host "Watching connections for $Seconds s (Ctrl+C to stop)..." -ForegroundColor Cyan
    do {
        foreach ($n in Update-WinWardenMonitorState -State $state -Sample @(Get-WinWardenConnectionSample)) {
            if ($n.Category -or $All) {
                $color = if ($n.Category) { 'Yellow' } else { 'Gray' }
                Write-Host ("[{0}] {1,-22} -> {2}:{3} {4}" -f $n.FirstSeen.ToString('HH:mm:ss'), $n.Process, $n.Host, $n.Port, $(if ($n.Category) { "[$($n.Category) - $($n.Owner)]" })) -ForegroundColor $color
            }
        }
        Start-Sleep -Seconds $IntervalSeconds
    } while ((Get-Date) -lt $end)
    return @($state.Values | Sort-Object @{ e = { [bool]$_.Category }; Descending = $true }, Hits -Descending)
}
