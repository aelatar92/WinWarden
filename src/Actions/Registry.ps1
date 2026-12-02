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
    }
    if ($key) { $key.Close() }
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
        if (Test-Path -LiteralPath $path) { Remove-ItemProperty -LiteralPath $path -Name $Action.Name -ErrorAction SilentlyContinue }
        return
    }
    $kind = if ($Action.Kind) { $Action.Kind } else { 'DWord' }
    Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $kind -Value $Action.Value
}

function Restore-WinWardenRegistryState {
    <# Puts the value back exactly as captured; removes keys this tool created if they are now empty. #>
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $path = $State.Path
    if ($State.ValueExists) {
        Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $State.Kind -Value $State.Value
        return
    }
    if (Test-Path -LiteralPath $path) {
        Remove-ItemProperty -LiteralPath $path -Name $Action.Name -ErrorAction SilentlyContinue
        if (-not $State.KeyExists) {
            $k = Get-WinWardenRegKey -ProviderPath $path
            if ($k -and $k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0) { $k.Close(); Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
            elseif ($k) { $k.Close() }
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
