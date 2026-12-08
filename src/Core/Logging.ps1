<#
    Core/Logging.ps1 : structured logging (JSON Lines) + console output + GUI event forwarding.

    Every log record is written to %ProgramData%\WinWarden\Logs\WinWarden-yyyyMMdd.jsonl.
    When $global:WinWardenSync (a synchronized hashtable with a ConcurrentQueue 'Queue') exists,
    records are also pushed to it so the GUI thread can display them live.
#>

$script:WinWardenLogFile = $null
$script:WinWardenLogDir = $null       # set by Initialize-WinWardenLog; the file name follows the date (rollover)
$script:WinWardenLogDay = $null
$script:WinWardenConsole = $true      # CLI shows records on screen; GUI/background runs set this to $false
$script:WinWardenLogErrors = 0
$script:WinWardenLogWarnings = 0

function Initialize-WinWardenLog {
    param([string]$Directory)
    if (-not $Directory) { $Directory = Get-WinWardenDataPath -Child Logs }
    $script:WinWardenLogDir = $Directory
    $script:WinWardenLogDay = (Get-Date).ToString('yyyyMMdd')
    $script:WinWardenLogFile = Join-Path $Directory ('WinWarden-{0}.jsonl' -f $script:WinWardenLogDay)
    return $script:WinWardenLogFile
}

function Send-WinWardenEvent {
    <# Pushes an event object to the GUI queue when running under the GUI. #>
    # The parameter is not called $Event: that is an automatic variable in PowerShell event handlers.
    param([Parameter(Mandatory)][Alias('Event')][hashtable]$Data)
    if ($global:WinWardenSync -and $global:WinWardenSync.Queue) { $global:WinWardenSync.Queue.Enqueue([pscustomobject]$Data) }
}

function Write-WinWardenLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('DEBUG', 'INFO', 'OK', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [string]$Component = 'Core',
        [string]$SessionId,
        [hashtable]$Data
    )
    if ($Level -eq 'ERROR') { $script:WinWardenLogErrors++ }
    if ($Level -eq 'WARN') { $script:WinWardenLogWarnings++ }
    $record = [ordered]@{
        Time      = (Get-Date).ToString('o')
        Level     = $Level
        Component = $Component
        Message   = $Message
    }
    if ($SessionId) { $record.Session = $SessionId }
    if ($Data) { $record.Data = $Data }

    if (-not $script:WinWardenLogFile) { try { Initialize-WinWardenLog | Out-Null } catch { } }
    # Long runs (GUI, scheduled automation) cross midnight: the record goes to that day's file.
    elseif ($script:WinWardenLogDir -and $script:WinWardenLogDay -ne (Get-Date).ToString('yyyyMMdd')) {
        try { Initialize-WinWardenLog -Directory $script:WinWardenLogDir | Out-Null } catch { }
    }
    if ($script:WinWardenLogFile) {
        try {
            $line = ($record | ConvertTo-Json -Depth 6 -Compress)
            [IO.File]::AppendAllText($script:WinWardenLogFile, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
        } catch { }   # logging must never break the operation it describes
    }

    if ($script:WinWardenConsole -and $Level -ne 'DEBUG') {
        $color = switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
        Write-Host ("[{0}] {1,-5} {2}" -f (Get-Date).ToString('HH:mm:ss'), $Level, $Message) -ForegroundColor $color
    }
    Send-WinWardenEvent -Data @{ Type = 'Log'; Level = $Level; Component = $Component; Message = $Message; Time = (Get-Date).ToString('HH:mm:ss') }
}

function Get-WinWardenLogTail {
    <# Returns the last N records of today's log (used by the GUI Logs page). #>
    param([int]$Count = 300)
    if (-not $script:WinWardenLogFile) { Initialize-WinWardenLog | Out-Null }
    if (-not (Test-Path -LiteralPath $script:WinWardenLogFile)) { return @() }
    $lines = Get-Content -LiteralPath $script:WinWardenLogFile -Tail $Count -Encoding UTF8
    foreach ($l in $lines) { try { $l | ConvertFrom-Json } catch { } }
}
