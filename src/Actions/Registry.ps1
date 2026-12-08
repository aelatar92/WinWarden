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
        { $_ -in 'Binary', 'None' } {
            # Snapshots store REG_BINARY / REG_NONE data as base64 (see Get-WinWardenRegistryStateAt).
            # The leading comma keeps the byte[] whole: returned bare, PowerShell unrolls it into object[],
            # which New-ItemProperty rejects for REG_NONE.
            if ($Value -is [string]) { return ,([Convert]::FromBase64String($Value)) }
            if ($null -eq $Value) { return ,([byte[]]@()) }
            return ,([byte[]]@($Value))
        }
        'MultiString' { return [string[]]@($Value) }
        default { return [string]$Value }
    }
}

function Get-WinWardenRegistryState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    return (Get-WinWardenRegistryStateAt -ProviderPath $path -Name $Action.Name)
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
    # Stop: with the caller's preference at Continue (GUI jobs, scripts) a refused write was only a warning on
    # the error stream and the step was recorded as done.
    if (-not (Test-Path -LiteralPath $ProviderPath)) { New-Item -Path $ProviderPath -Force -ErrorAction Stop | Out-Null }
    New-ItemProperty -LiteralPath $ProviderPath -Name $Name -PropertyType $Kind -Value (ConvertTo-WinWardenRegValue -Value $Value -Kind $Kind) -Force -ErrorAction Stop | Out-Null
}

function Invoke-WinWardenRegistryApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    if ($Action.Delete) {
        Remove-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name
        return
    }
    $kind = if ($Action.Kind) { $Action.Kind } else { 'DWord' }
    Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $kind -Value $Action.Value
    # Read back: a registry filter (security software, a protected policy key) can refuse a write without an error.
    if (-not (Test-WinWardenRegistryApplied -Action $Action -UserRoot $UserRoot)) {
        throw "Registry value $path\$($Action.Name) was written but does not read back as $($Action.Value) (blocked by another program or policy?)."
    }
}

function Remove-WinWardenRegistryValue {
    <# Deletes one value if it exists. A missing key or value is already the wanted result; any other failure throws. #>
    param([string]$ProviderPath, [string]$Name)
    $k = Get-WinWardenRegKey -ProviderPath $ProviderPath
    if (-not $k) { return }
    $has = $k.GetValueNames() -contains $Name
    $k.Close()
    if ($has) { Remove-ItemProperty -LiteralPath $ProviderPath -Name $Name -ErrorAction Stop }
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
        Errors are not hidden: a value that cannot be written or removed fails the step, and the value is read back
        afterwards, so Undo never reports a restore that did not happen (protected keys, a hive that is not loaded).
    #>
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    # The path is computed again from the action and the (re-resolved) user root: the root recorded at apply
    # time can name a hive that is no longer mounted, or another mount point of the same user.
    $path = ConvertTo-WinWardenRegistryPath -Path $Action.Path -UserRoot $UserRoot
    # Another user's hive that is not loaded: writing there would fail or create nothing, and was reported as restored.
    if ($path -match '^Registry::HKEY_USERS\\([^\\]+)\\' -and -not (Test-Path -LiteralPath "Registry::HKEY_USERS\$($Matches[1])")) {
        throw "The registry of user hive '$($Matches[1])' is not loaded, so $($Action.Name) could not be restored."
    }
    if ($State.ValueExists) {
        if ($State.Kind -eq 'Unknown') { throw "Registry value $path\$($Action.Name) had a value type PowerShell cannot write back; it was left as is." }
        Set-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name -Kind $State.Kind -Value (Get-WinWardenRegistryStateValue -State $State)
    } else {
        Remove-WinWardenRegistryValue -ProviderPath $path -Name $Action.Name
        if (-not $State.KeyExists) { Remove-WinWardenEmptyRegistryKeys -ProviderPath $path -Depth $(if ($State.MissingDepth) { [int]$State.MissingDepth } else { 1 }) }
    }
    if (-not (Test-WinWardenRegistryStateEqual -Expected $State -Actual (Get-WinWardenRegistryStateAt -ProviderPath $path -Name $Action.Name))) {
        throw "Registry value $path\$($Action.Name) was not restored (expected $(Format-WinWardenRegistryState $State))."
    }
}

function Remove-WinWardenEmptyRegistryKeys {
    <#
        Removes the key at ProviderPath and up to Depth-1 of its parents, as long as each is empty: these are the
        keys the apply created (MissingDepth in the snapshot). Stops at the first key that holds anything.
    #>
    param([string]$ProviderPath, [int]$Depth = 1)
    $p = $ProviderPath
    for ($i = 0; $i -lt $Depth; $i++) {
        $k = Get-WinWardenRegKey -ProviderPath $p
        if (-not $k) { $p = Split-Path -Path $p -Parent; continue }
        $empty = $k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0
        $k.Close()
        if (-not $empty) { return }
        # Cosmetic: an empty key left behind changes no setting, so a failure here is only logged.
        try { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
        catch { Write-WinWardenLog -Component 'Registry' -Level DEBUG -Message "Empty key $p not removed: $($_.Exception.Message)"; return }
        $p = Split-Path -Path $p -Parent
        if (-not $p -or -not $p.Contains('\')) { return }   # never a hive root
    }
}

function Get-WinWardenRegistryStateAt {
    <#
        Same shape as Get-WinWardenRegistryState, for an already resolved provider path. When the key is missing,
        MissingDepth counts how many path levels do not exist yet, so a restore removes exactly the keys the
        apply created and no more.
    #>
    param([string]$ProviderPath, [string]$Name)
    $key = Get-WinWardenRegKey -ProviderPath $ProviderPath
    $state = [ordered]@{ Path = $ProviderPath; KeyExists = $null -ne $key; ValueExists = $false; Kind = $null; Value = $null }
    if (-not $key) {
        $depth = 1; $parent = Split-Path -Path $ProviderPath -Parent
        while ($parent -and $parent.Contains('\') -and -not (Test-Path -LiteralPath $parent)) { $depth++; $parent = Split-Path -Path $parent -Parent }
        $state.MissingDepth = $depth
    }
    if ($key -and ($key.GetValueNames() -contains $Name)) {
        $kind = $key.GetValueKind($Name).ToString()
        $raw = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        if ($kind -in 'Binary', 'None') { $raw = if ($null -eq $raw) { '' } else { [Convert]::ToBase64String([byte[]]$raw) } }
        if ($kind -eq 'DWord') { $raw = [uint32]([BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$raw), 0)) }
        $state.ValueExists = $true; $state.Kind = $kind; $state.Value = $raw
        # Text is also kept base64-encoded: PowerShell 7 reads ISO-date-like JSON strings back as DateTime, which
        # would change e.g. '2026-12-05T10:00:00Z' into a culture-formatted date on undo.
        if ($kind -in 'String', 'ExpandString') { $state.Text64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$raw)) }
        if ($kind -eq 'MultiString') { $state.Multi64 = @(@($raw) | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes([string]$_)) }) }
    }
    if ($key) { $key.Close() }
    return [pscustomobject]$state
}

function Get-WinWardenRegistryStateValue {
    <# The captured value, decoded from Text64 / Multi64 when present (see Get-WinWardenRegistryStateAt). #>
    param($State)
    if ($State.PSObject.Properties['Text64'] -and $null -ne $State.Text64) {
        return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$State.Text64))
    }
    if ($State.PSObject.Properties['Multi64'] -and $null -ne $State.Multi64) {
        return , [string[]]@(@($State.Multi64) | ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$_)) })
    }
    return $State.Value
}

function Test-WinWardenRegistryStateEqual {
    <# True when two captured registry states hold the same value (key existence is not compared). #>
    param($Expected, $Actual)
    if ([bool]$Expected.ValueExists -ne [bool]$Actual.ValueExists) { return $false }
    if (-not $Expected.ValueExists) { return $true }
    if ([string]$Expected.Kind -ne [string]$Actual.Kind) { return $false }
    $ev = Get-WinWardenRegistryStateValue -State $Expected
    $av = Get-WinWardenRegistryStateValue -State $Actual
    switch ([string]$Expected.Kind) {
        'DWord' { return ([uint32]([int64]$ev -band [int64]4294967295)) -eq [uint32]$av }
        'QWord' { return ([int64]$ev) -eq ([int64]$av) }
        'MultiString' { return ((@($ev) -join "`n") -ceq (@($av) -join "`n")) }
        default { return ([string]$ev) -ceq ([string]$av) }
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
        # "Keep": the Windows default depends on the build or install (HVCI, SMB signing): no value is safe to
        # assume, and a wrong one would weaken security. Revert without a snapshot leaves the value as it is.
        if ($Action.Default.Keep) { return $null }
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
