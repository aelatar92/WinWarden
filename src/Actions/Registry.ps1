<#
    Actions/Registry.ps1 : the 'Registry' action type.

    Catalog form:
      { "Type": "Registry", "Path": "HKCU:\\Software\\...", "Name": "Enabled", "Kind": "DWord", "Value": 0 }
      { "Type": "Registry", "Path": "HKLM:\\...", "Name": "X", "Delete": true }
      Optional "Default": { "Value": 1 } | { "Delete": true }  - fallback used by Revert when no snapshot exists.

    Every function receives -UserRoot so HKCU actions can target other users' hives.
#>

function Get-WinWardenRegKey {
    param([string]$ProviderPath)
    return (Get-Item -LiteralPath $ProviderPath -ErrorAction SilentlyContinue)
}

function ConvertTo-WinWardenRegValue {
    <# Converts catalog/snapshot values to what New-ItemProperty expects for each kind. #>
    param($Value, [string]$Kind)
    switch ($Kind) {
        'DWord' {
            $n = [int64]$Value
            if ($n -gt [int32]::MaxValue) { return [BitConverter]::ToInt32([BitConverter]::GetBytes([uint32]$n), 0) }
            return [int32]$n
        }
        'QWord' { return [int64]$Value }
        'Binary' {
            if ($Value -is [string]) { return [Convert]::FromBase64String($Value) }
            return [byte[]]@($Value)
        }
        'MultiString' { return [string[]]@($Value) }
        default { return [string]$Value }
    }
}

function Get-WinWardenRegistryState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    $key = Get-WinWardenRegKey -ProviderPath $path
    $state = [ordered]@{ Path = $path; KeyExists = $null -ne $key; ValueExists = $false; Kind = $null; Value = $null }
    if ($key -and ($key.GetValueNames() -contains $Action.Name)) {
        $kind = $key.GetValueKind($Action.Name).ToString()
        $raw = $key.GetValue($Action.Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($kind -eq 'Binary') { $raw = [Convert]::ToBase64String([byte[]]$raw) }
        if ($kind -eq 'DWord') { $raw = [uint32]([BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$raw), 0)) }
        $state.ValueExists = $true; $state.Kind = $kind; $state.Value = $raw
        # Text is also kept base64-encoded: PowerShell 7 reads ISO-date-like JSON strings back as DateTime, which
        # would change e.g. '2026-12-05T10:00:00Z' into a culture-formatted date on undo.
        if ($kind -in 'String', 'ExpandString') { $state.Text64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$raw)) }
        if ($kind -eq 'MultiString') { $state.Multi64 = @(@($raw) | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$_)) }) }
    }
    if ($key) { $key.Close() }
    else {
        # How many keys of the path are missing: undo removes the empty ones this change created, not only the last.
        $depth = 0; $p = $path
        while ($depth -lt 32 -and -not (Test-Path -LiteralPath $p)) {
            $depth++
            $i = $p.LastIndexOf('\')
            if ($i -le 'Registry::'.Length) { break }
            $p = $p.Substring(0, $i)
        }
        $state.MissingDepth = $depth
    }
    return [pscustomobject]$state
}

function Test-WinWardenRegistryApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $s = Get-WinWardenRegistryState -Action $Action -UserRoot $UserRoot
    if ($Action.Delete) { return -not $s.ValueExists }
    if (-not $s.ValueExists) { return $false }
    $kind = if ($Action.Kind) { $Action.Kind } else { 'DWord' }
    switch ($kind) {
        'DWord' { return ([uint32]$s.Value) -eq ([uint32]([int64]$Action.Value -band [int64]4294967295)) }
        'QWord' { return ([int64]$s.Value) -eq ([int64]$Action.Value) }
        'MultiString' { return ((@($s.Value) -join "`n") -eq (@($Action.Value) -join "`n")) }
        default { return ([string]$s.Value) -eq ([string]$Action.Value) }
    }
}

function Set-WinWardenRegistryValue {
    <# Low-level write used by apply and restore. Creates missing keys without touching existing ones. #>
    param([string]$ProviderPath, [string]$Name, [string]$Kind, $Value)
    if (-not (Test-Path -LiteralPath $ProviderPath)) { New-Item -Path $ProviderPath -Force | Out-Null }
    New-ItemProperty -LiteralPath $ProviderPath -Name $Name -PropertyType $Kind -Value (ConvertTo-WinWardenRegValue -Value $Value -Kind $Kind) -Force | Out-Null
}

function Invoke-WinWardenRegistryApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    if ($Action.Delete) {
        if (Test-WinWardenRegistryValueExists -ProviderPath $path -Name $Action.Name) { Remove-ItemProperty -LiteralPath $path -Name $Action.Name -ErrorAction Stop }
        return
    }
    $kind = if ($Action.Kind) { $Action.Kind } else { 'DWord' }
    Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $kind -Value $Action.Value
}

function Test-WinWardenRegistryValueExists {
    param([string]$ProviderPath, [string]$Name)
    $k = Get-WinWardenRegKey -ProviderPath $ProviderPath
    if (-not $k) { return $false }
    try { return ($k.GetValueNames() -contains $Name) } finally { $k.Close() }
}

function Restore-WinWardenRegistryState {
    <#
        Puts the value back exactly as captured; removes the keys this change created if they are empty again.
        Errors are not hidden: a value that cannot be written or removed fails the step, so the item stays in History.
    #>
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $path = [string]$State.Path
    # Another user's hive that is not loaded: writing there would fail or create nothing, and was reported as restored.
    if ($path -match '^Registry::HKEY_USERS\\([^\\]+)\\' -and -not (Test-Path -LiteralPath "Registry::HKEY_USERS\$($Matches[1])")) {
        throw "The registry of user hive '$($Matches[1])' is not loaded, so $($Action.Name) could not be restored."
    }
    if ($State.ValueExists) {
        $value = $State.Value
        if ($State.PSObject.Properties['Text64'] -and $null -ne $State.Text64) {
            $value = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$State.Text64))
        } elseif ($State.PSObject.Properties['Multi64'] -and $null -ne $State.Multi64) {
            $value = [string[]]@(@($State.Multi64) | ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$_)) })
        }
        Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $State.Kind -Value $value
        return
    }
    if (-not (Test-Path -LiteralPath $path)) { return }
    if (Test-WinWardenRegistryValueExists -ProviderPath $path -Name $Action.Name) { Remove-ItemProperty -LiteralPath $path -Name $Action.Name -ErrorAction Stop }
    if (-not $State.KeyExists) {
        $levels = if ($State.PSObject.Properties['MissingDepth'] -and [int]$State.MissingDepth -gt 0) { [int]$State.MissingDepth } else { 1 }
        $cur = $path
        for ($i = 0; $i -lt $levels; $i++) {
            $k = Get-WinWardenRegKey -ProviderPath $cur
            if (-not $k) { break }
            $empty = $k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0
            $k.Close()
            if (-not $empty) { break }
            Remove-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
            $cut = $cur.LastIndexOf('\')
            if ($cut -le 'Registry::'.Length) { break }
            $cur = $cur.Substring(0, $cut)
        }
    }
}

function Get-WinWardenRegistryDefaultState {
    <#
        Fallback state used by 'Revert' when no snapshot exists.
        Uses the catalog 'Default' when present; values under \Policies\ default to "not set".
    #>
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    if ($Action.Default) {
        if ($Action.Default.Delete) { return [pscustomobject]@{ Path = $path; KeyExists = $true; ValueExists = $false } }
        $kind = if ($Action.Kind) { $Action.Kind } else { 'DWord' }
        return [pscustomobject]@{ Path = $path; KeyExists = $true; ValueExists = $true; Kind = $kind; Value = $Action.Default.Value }
    }
    if ($Action.Path -match '\\Policies\\') { return [pscustomobject]@{ Path = $path; KeyExists = $true; ValueExists = $false } }
    return $null
}

function Get-WinWardenRegistryDescription {
    param([Parameter(Mandatory)]$Action)
    $target = "$($Action.Path)\$($Action.Name)"
    $new = if ($Action.Delete) { '(removed)' } else { "$($Action.Value) [$(if ($Action.Kind) { $Action.Kind } else { 'DWord' })]" }
    return @{ Target = $target; New = $new }
}

function Format-WinWardenRegistryState {
    param($State)
    if (-not $State) { return '?' }
    if (-not $State.ValueExists) { return '(not set)' }
    return "$($State.Value) [$($State.Kind)]"
}
