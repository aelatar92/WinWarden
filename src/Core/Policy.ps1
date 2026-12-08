<#
    Core/Policy.ps1 : mirrors WinWarden policy values into Local Group Policy (Registry.pol), so they are
    visible in gpedit.msc and are not left as "tattooed" values gpedit knows nothing about.

    Only machine-wide registry actions under HKLM\...\Policies\... are mirrored. Per-user (HKCU) policies are
    not: the local User policy file would apply them to every account on the PC. Entries WinWarden 1.0.0 wrote
    there are kept in step with the registry and removed only with the value (removing one makes Group Policy
    delete the value at its next refresh).
    A value that exists in the registry is written to Registry.pol; a value that no longer exists
    (after Undo/Revert) is removed from it ("Not configured").
#>

$script:WinWardenPolTypes = @{ String = 1; ExpandString = 2; Binary = 3; DWord = 4; MultiString = 7; QWord = 11 }

function Initialize-WinWardenPolicyType {
    if (-not ('WinWarden.PolFile' -as [type])) { Add-Type -TypeDefinition (Get-WinWardenResource -RelativePath 'Core/PolicyFile.cs') -Language CSharp }
}

function Test-WinWardenPolicySyncEnabled {
    if (-not (Test-WinWardenAdmin)) { return $false }
    if (-not (Test-Path (Join-Path $env:SystemRoot 'System32\gpedit.msc'))) { return $false }   # Home edition
    return [bool](Get-WinWardenSetting -Name PolicySync -Default $true)
}

function ConvertTo-WinWardenPolData {
    param([string]$Kind, $Value)
    switch ($Kind) {
        'DWord' { return [BitConverter]::GetBytes([uint32]([int64]$Value -band [int64]4294967295)) }
        'QWord' { return [BitConverter]::GetBytes([int64]$Value) }
        'Binary' { if ($Value -is [string]) { return [Convert]::FromBase64String($Value) } else { return [byte[]]@($Value) } }
        'MultiString' { return [Text.Encoding]::Unicode.GetBytes(((@($Value) | ForEach-Object { "$_`0" }) -join '') + "`0") }
        default { return [Text.Encoding]::Unicode.GetBytes("$Value`0") }
    }
}

function Get-WinWardenPolicyPath {
    param([ValidateSet('Machine', 'User')][string]$Scope)
    return (Join-Path $env:SystemRoot "System32\GroupPolicy\$Scope\Registry.pol")
}

function Merge-WinWardenCseList {
    <#
        Adds one [{CSE}{tool}] pair to a gpt.ini extension list without dropping the others (security
        settings, scripts, firewall... written by secpol, gpedit or LGPO). Group Policy expects the
        CSE GUIDs, and the tool GUIDs inside each group, in ascending order.
    #>
    param([AllowEmptyString()][string]$Existing, [Parameter(Mandatory)][string]$Cse, [Parameter(Mandatory)][string]$Tool)
    $map = [ordered]@{}
    foreach ($g in [regex]::Matches([string]$Existing, '\[([^\[\]]*)\]')) {
        $ids = @([regex]::Matches($g.Groups[1].Value, '\{[0-9A-Fa-f-]{36}\}') | ForEach-Object { $_.Value.ToUpperInvariant() })
        if (-not $ids) { continue }
        if (-not $map.Contains($ids[0])) { $map[$ids[0]] = New-Object System.Collections.Generic.List[string] }
        foreach ($t in @($ids | Select-Object -Skip 1)) { if (-not $map[$ids[0]].Contains($t)) { $map[$ids[0]].Add($t) } }
    }
    $c = $Cse.ToUpperInvariant(); $t = $Tool.ToUpperInvariant()
    if (-not $map.Contains($c)) { $map[$c] = New-Object System.Collections.Generic.List[string] }
    if (-not $map[$c].Contains($t)) { $map[$c].Add($t) }
    return (($map.Keys | Sort-Object | ForEach-Object { '[' + $_ + (($map[$_] | Sort-Object) -join '') + ']' }) -join '')
}

function Update-WinWardenGptIni {
    <#
        Bumps the GPT version (low word = machine, high word = user) and registers the registry CSE.
        Every other line and extension already in gpt.ini is kept.
    #>
    param([bool]$Machine, [bool]$User)
    $file = Join-Path $env:SystemRoot 'System32\GroupPolicy\gpt.ini'
    if ($script:WinWardenGptIniPath) { $file = $script:WinWardenGptIniPath }   # tests
    $lines = New-Object System.Collections.Generic.List[string]
    if (Test-Path -LiteralPath $file) { foreach ($l in Get-Content -LiteralPath $file) { $lines.Add($l) } }
    if (-not ($lines | Where-Object { $_ -match '^\s*\[General\]\s*$' })) { $lines.Insert(0, '[General]') }
    $get = { param($name) $lines | Where-Object { $_ -match "^\s*$name\s*=" } | Select-Object -First 1 }
    $set = {
        param($name, $value)
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^\s*$name\s*=") { $lines[$i] = "$name=$value"; return } }
        $at = 0; for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^\s*\[General\]\s*$') { $at = $i + 1; break } }
        $lines.Insert($at, "$name=$value")
    }
    $ver = 0L
    $v = & $get 'Version'; if ($v -match '=\s*(\d+)') { $ver = [int64]$Matches[1] }
    $m = $ver -band 0xFFFF; $u = ($ver -shr 16) -band 0xFFFF
    if ($Machine) { $m = ($m + 1) -band 0xFFFF }
    if ($User) { $u = ($u + 1) -band 0xFFFF }
    & $set 'Version' (($u -shl 16) -bor $m)
    $cse = '{35378EAC-683F-11D2-A89A-00C04FBBCFA2}'
    if ($Machine) {
        $old = [string](& $get 'gPCMachineExtensionNames'); $old = if ($old -match '=(.*)$') { $Matches[1] } else { '' }
        & $set 'gPCMachineExtensionNames' (Merge-WinWardenCseList -Existing $old -Cse $cse -Tool '{D02B1F72-3407-48AE-BA88-E8213C6761F1}')
    }
    if ($User) {
        $old = [string](& $get 'gPCUserExtensionNames'); $old = if ($old -match '=(.*)$') { $Matches[1] } else { '' }
        & $set 'gPCUserExtensionNames' (Merge-WinWardenCseList -Existing $old -Cse $cse -Tool '{D02B1F73-3407-48AE-BA88-E8213C6761F1}')
    }
    Set-Content -LiteralPath $file -Value $lines.ToArray() -Encoding ASCII
}

function Test-WinWardenPolEntryEqual {
    param($A, $B)
    if ($A.Type -ne $B.Type) { return $false }
    $x = [byte[]]@($A.Data); $y = [byte[]]@($B.Data)
    if ($x.Length -ne $y.Length) { return $false }
    for ($i = 0; $i -lt $x.Length; $i++) { if ($x[$i] -ne $y[$i]) { return $false } }
    return $true
}

function Sync-WinWardenPolicyFiles {
    <#
        Entries: objects with .Action (catalog action) and .UserRoot (snapshot entries fit as-is).
        Writes the current registry state of every touched policy value into Registry.pol.

        With policy sync turned off (setting, or not elevated), it still runs in removal-only mode when it can
        write the file: an entry left from when sync was on, that no longer matches the registry, is removed.
        Otherwise the next Group Policy refresh would put an undone value back.
        Files and gpt.ini are written only when an entry really changed.
    #>
    param([object[]]$Entries)
    $enabled = Test-WinWardenPolicySyncEnabled
    if (-not $enabled -and -not ((Test-WinWardenAdmin) -and (Test-Path -LiteralPath (Get-WinWardenPolicyPath 'Machine')))) { return }
    $touched = @($Entries | Where-Object { $_.Action.Type -eq 'Registry' -and -not $_.UserRoot -and $_.Action.Path -match '\\Policies\\' -and $_.Action.Path -match '^(HKLM|HKCU):' })
    if (-not $touched) { return }
    try {
        Initialize-WinWardenPolicyType
        $changed = @{ Machine = $false; User = $false }
        foreach ($scope in 'Machine', 'User') {
            $prefix = if ($scope -eq 'Machine') { 'HKLM:\*' } else { 'HKCU:\*' }
            $actions = @($touched | Where-Object { $_.Action.Path -like $prefix })
            if (!$actions.Count) { continue }
            try {
                $upserts = New-Object 'System.Collections.Generic.List[WinWarden.PolEntry]'
                $removals = New-Object 'System.Collections.Generic.List[WinWarden.PolEntry]'
                # Removal-only mode (sync off) and the User file (legacy entries only) compare with what the file holds now.
                $existing = if ($enabled -and $scope -eq 'Machine') { @() } else { @([WinWarden.PolFile]::Read((Get-WinWardenPolicyPath $scope))) }
                foreach ($t in $actions) {
                    $a = $t.Action
                    $pe = New-Object WinWarden.PolEntry
                    $pe.Key = $a.Path.Substring(6).TrimEnd('\'); $pe.ValueName = $a.Name
                    $old = @($existing | Where-Object { $_.Key -eq $pe.Key -and ($_.ValueName -eq $pe.ValueName -or $_.ValueName -eq "**del.$($pe.ValueName)") })
                    # The User file applies to every account, so nothing is ever added to it. Entries written there by
                    # WinWarden 1.0.0 are not simply removed either: Group Policy deletes a value whose entry disappears
                    # at its next refresh, which would silently undo the tweak just applied. A legacy entry follows the
                    # registry instead, and is removed only when the value is gone (Undo/Revert).
                    if ($scope -eq 'User' -and -not $old.Count) { continue }
                    $state = Get-WinWardenRegistryState -Action $a
                    if ($null -eq $state -or $null -eq $state.ValueExists) { throw 'Missing registry state' }
                    if (!$state.ValueExists) { $removals.Add($pe); continue }
                    if (!$script:WinWardenPolTypes.ContainsKey($state.Kind)) { throw "Unsupported policy kind: $($state.Kind)" }
                    $pe.Type = $script:WinWardenPolTypes[$state.Kind]
                    $pe.Data = ConvertTo-WinWardenPolData -Kind $state.Kind -Value $state.Value
                    if ($scope -eq 'User') {
                        if (-not ($old.Count -eq 1 -and $old[0].ValueName -eq $pe.ValueName -and (Test-WinWardenPolEntryEqual -A $old[0] -B $pe))) { $upserts.Add($pe) }
                        continue
                    }
                    if (-not $enabled) {
                        # Sync is off: add nothing; an entry that no longer matches the registry is removed, one that
                        # still matches stays as it is.
                        if ($old.Count -and -not ($old.Count -eq 1 -and $old[0].ValueName -eq $pe.ValueName -and (Test-WinWardenPolEntryEqual -A $old[0] -B $pe))) { $removals.Add($pe) }
                        continue
                    }
                    $upserts.Add($pe)
                }
                $changed[$scope] = [WinWarden.PolFile]::Update((Get-WinWardenPolicyPath $scope), $upserts, $removals)
            } catch {
                Write-WinWardenLog -Component 'Policy' -Level WARN -Message "Could not update $scope Registry.pol: $($_.Exception.Message)"
            }
        }
        if (!$changed.Machine -and !$changed.User) { return }
        Update-WinWardenGptIni -Machine $changed.Machine -User $changed.User
        $what = if ($enabled) { "updated ($($touched.Count) value(s)); visible in gpedit.msc" } else { 'cleaned of entries that no longer match the registry (policy sync is off)' }
        Write-WinWardenLog -Component 'Policy' -Message "Local Group Policy $what."
    } catch {
        Write-WinWardenLog -Component 'Policy' -Level WARN -Message "Could not update Registry.pol: $($_.Exception.Message)"
    }
}
