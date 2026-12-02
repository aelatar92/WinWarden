<#
    Modules/Benchmark.ps1 : before/after performance measurements.

    A measurement captures boot time, idle CPU, memory, process/service/startup/task counts, background
    connections and free disk space, and is saved to Reports\bench-<id>.json. Any two measurements can be
    compared. CPU is sampled through CIM (language independent, unlike performance counter names).
#>

$script:WinWardenBenchMetrics = [ordered]@{
    BootSeconds      = @{ Label = 'Boot time (s)'; LowerIsBetter = $true }
    CpuIdlePercent   = @{ Label = 'CPU while idle (%)'; LowerIsBetter = $true }
    MemoryUsedMB     = @{ Label = 'Memory in use (MB)'; LowerIsBetter = $true }
    Processes        = @{ Label = 'Running processes'; LowerIsBetter = $true }
    ServicesRunning  = @{ Label = 'Running services'; LowerIsBetter = $true }
    StartupItems     = @{ Label = 'Enabled startup items'; LowerIsBetter = $true }
    TasksEnabled     = @{ Label = 'Enabled scheduled tasks'; LowerIsBetter = $true }
    Connections      = @{ Label = 'Background internet connections'; LowerIsBetter = $true }
    DiskFreeGB       = @{ Label = 'Free space on system drive (GB)'; LowerIsBetter = $false }
}

function Get-WinWardenBootSeconds {
    try {
        $e = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-Diagnostics-Performance/Operational'; Id = 100 } -MaxEvents 1 -ErrorAction Stop
        $d = ([xml]$e.ToXml()).Event.EventData.Data | Where-Object { $_.Name -eq 'BootTime' } | Select-Object -First 1
        if ($d) { return [math]::Round([double]$d.'#text' / 1000, 1) }
    } catch { }
    return $null
}

function Measure-WinWardenPerformance {
    param([string]$Label = 'Measurement', [ValidateRange(2, 60)][int]$SampleSeconds = 10)
    Send-WinWardenProgress -Current 0 -Total $SampleSeconds -Text 'Sampling CPU'
    $cpu = New-Object System.Collections.Generic.List[double]
    for ($i = 1; $i -le $SampleSeconds; $i++) {
        $v = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction SilentlyContinue).PercentProcessorTime
        if ($null -ne $v) { $cpu.Add([double]$v) }
        Send-WinWardenProgress -Current $i -Total $SampleSeconds -Text "Sampling CPU ($i/$SampleSeconds s)"
        Start-Sleep -Seconds 1
    }
    $os = Get-CimInstance Win32_OperatingSystem
    $metrics = [ordered]@{
        BootSeconds     = Get-WinWardenBootSeconds
        CpuIdlePercent  = $(if ($cpu.Count) { [math]::Round(($cpu.ToArray() | Measure-Object -Average).Average, 1) } else { $null })
        MemoryUsedMB    = [int](($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1024)
        Processes       = @(Get-Process -ErrorAction SilentlyContinue).Count
        ServicesRunning = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Running' }).Count
        StartupItems    = @(Get-WinWardenStartupItems | Where-Object { $_.Enabled }).Count
        TasksEnabled    = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.State -ne 'Disabled' }).Count
        Connections     = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { -not (Test-WinWardenPrivateAddress $_.RemoteAddress) }).Count
        DiskFreeGB      = [math]::Round((Get-PSDrive -Name $env:SystemDrive.TrimEnd(':')).Free / 1GB, 1)
    }
    $m = [pscustomobject]@{ Id = New-WinWardenId; Label = $Label; Time = (Get-Date).ToString('o'); Computer = $env:COMPUTERNAME; Metrics = [pscustomobject]$metrics }
    Save-WinWardenJson -InputObject $m -Path (Join-Path (Get-WinWardenDataPath -Child Reports) "bench-$($m.Id).json")
    Write-WinWardenLog -Component 'Benchmark' -Level OK -Message "Measurement '$Label' saved ($($m.Id))."
    return $m
}

function Get-WinWardenBenchmarks {
    $dir = Get-WinWardenDataPath -Child Reports
    return @(Get-ChildItem -LiteralPath $dir -Filter 'bench-*.json' -ErrorAction SilentlyContinue | ForEach-Object { try { Read-WinWardenJson -Path $_.FullName } catch { } } | Sort-Object Time -Descending)
}

function Compare-WinWardenBenchmark {
    <# Rows: Metric, Before, After, Change, ChangePercent, Better (True/False/''). #>
    param([Parameter(Mandatory)]$Before, [Parameter(Mandatory)]$After)
    foreach ($k in $script:WinWardenBenchMetrics.Keys) {
        $b = $Before.Metrics.$k; $a = $After.Metrics.$k
        $def = $script:WinWardenBenchMetrics[$k]
        $delta = $null; $pct = $null; $better = ''
        if ($null -ne $b -and $null -ne $a) {
            $delta = [math]::Round([double]$a - [double]$b, 1)
            if ([double]$b -ne 0) { $pct = [math]::Round(100 * $delta / [double]$b, 1) }
            if ($delta -ne 0) { $better = [string](($delta -lt 0) -eq $def.LowerIsBetter) }
        }
        [pscustomobject]@{ Key = $k; Metric = $def.Label; Before = $b; After = $a; Change = $delta; ChangePercent = $pct; Better = $better }
    }
}
