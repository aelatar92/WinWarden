<#
    Actions/File.ps1 : the 'File' action type - replaces a whole text file and can put it back.
    Used by the hosts editor:  { "Type": "File", "Path": "%SystemRoot%\\System32\\drivers\\etc\\hosts", "Content": "..." }
    The previous content is stored (base64) in the snapshot, so Undo restores it byte for byte.
#>

function Resolve-WinWardenFilePath { param($Action) [Environment]::ExpandEnvironmentVariables([string]$Action.Path) }

function Get-WinWardenFileState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $p = Resolve-WinWardenFilePath $Action
    if (-not (Test-Path -LiteralPath $p)) { return [pscustomobject]@{ Exists = $false } }
    return [pscustomobject]@{ Exists = $true; Content = [Convert]::ToBase64String([IO.File]::ReadAllBytes($p)) }
}

function Test-WinWardenFileApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $p = Resolve-WinWardenFilePath $Action
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    return (([IO.File]::ReadAllText($p) -replace "`r`n", "`n") -eq ([string]$Action.Content -replace "`r`n", "`n"))
}

function Invoke-WinWardenFileApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $p = Resolve-WinWardenFilePath $Action
    $text = ([string]$Action.Content -replace "`r?`n", "`r`n")
    [IO.File]::WriteAllText($p, $text, (New-Object Text.UTF8Encoding($false)))
    if ($p -like '*\drivers\etc\hosts') { Clear-DnsClientCache -ErrorAction SilentlyContinue }
}

function Restore-WinWardenFileState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $p = Resolve-WinWardenFilePath $Action
    if ($State.Exists) { [IO.File]::WriteAllBytes($p, [Convert]::FromBase64String($State.Content)) }
    elseif (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    if ($p -like '*\drivers\etc\hosts') { Clear-DnsClientCache -ErrorAction SilentlyContinue }
}

function Get-WinWardenFileDescription { param($Action) @{ Target = "File $($Action.Path)"; New = "$(([string]$Action.Content -split "`n").Count) line(s)" } }
function Format-WinWardenFileState {
    param($State)
    if (-not $State.Exists) { return '(missing)' }
    $n = ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($State.Content)) -split "`n").Count
    return "$n line(s)"
}
