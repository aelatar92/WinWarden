<#
    Core/Policy.ps1 : mirrors WinWarden policy values into Local Group Policy (Registry.pol), so they are
    visible in gpedit.msc and are not left as "tattooed" values gpedit knows nothing about.

    Only machine-wide registry actions under HKLM\...\Policies\... are mirrored. Per-user (HKCU) policies are
    not: the local User policy file would apply them to every account on the PC.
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
        $files = @{}
        foreach ($scope in 'Machine', 'User') {
            $list = New-Object 'System.Collections.Generic.List[WinWarden.PolEntry]'
            foreach ($e in [WinWarden.PolFile]::Read((Get-WinWardenPolicyPath $scope))) { $list.Add($e) }
            $files[$scope] = @{ List = $list; Changed = $false }
        }
        foreach ($t in $touched) {
            $a = $t.Action
            $scope = if ($a.Path -like 'HKLM:*') { 'Machine' } else { 'User' }
            $key = ($a.Path -replace '^(HKLM|HKCU):\\', '').TrimEnd('\')
            $list = $files[$scope].List
            $old = New-Object System.Collections.Generic.List[object]
            for ($i = $list.Count - 1; $i -ge 0; $i--) {
                if ($list[$i].Key -eq $key -and ($list[$i].ValueName -eq $a.Name -or $list[$i].ValueName -eq "**del.$($a.Name)")) { $old.Add($list[$i]); $list.RemoveAt($i) }
            }
            # The local User policy file applies to EVERY account on the PC, so per-user values are never
            # added to it (they stay in this user's registry only). Entries older versions put there are removed.
            if ($scope -eq 'User') { if ($old.Count) { $files[$scope].Changed = $true }; continue }
            $state = Get-WinWardenRegistryState -Action $a
            $pe = $null
            if ($state.ValueExists -and $script:WinWardenPolTypes.ContainsKey($state.Kind)) {
                $pe = New-Object WinWarden.PolEntry
                $pe.Key = $key; $pe.ValueName = $a.Name; $pe.Type = $script:WinWardenPolTypes[$state.Kind]
                $pe.Data = ConvertTo-WinWardenPolData -Kind $state.Kind -Value $state.Value
            }
            $same = $old.Count -eq 1 -and $pe -and $old[0].ValueName -eq $a.Name -and (Test-WinWardenPolEntryEqual -A $old[0] -B $pe)
            if ($same) { $list.Add($old[0]); continue }                       # already right: no write
            if (-not $enabled) {
                # Removal-only: keep nothing new; an old entry that still matches the registry stays as it was.
                if ($old.Count -eq 0) { continue }
                $files[$scope].Changed = $true; continue
            }
            if ($pe) { $list.Add($pe) }
            if ($pe -or $old.Count) { $files[$scope].Changed = $true }
        }
        $any = $files.Machine.Changed -or $files.User.Changed
        foreach ($scope in 'Machine', 'User') {
            if ($files[$scope].Changed) { [WinWarden.PolFile]::Write((Get-WinWardenPolicyPath $scope), $files[$scope].List) }
        }
        if ($any) {
            Update-WinWardenGptIni -Machine $files.Machine.Changed -User $files.User.Changed
            $what = if ($enabled) { "updated ($($touched.Count) value(s)); visible in gpedit.msc" } else { 'cleaned of entries that no longer match the registry (policy sync is off)' }
            Write-WinWardenLog -Component 'Policy' -Message "Local Group Policy $what."
        }
    } catch {
        Write-WinWardenLog -Component 'Policy' -Level WARN -Message "Could not update Registry.pol: $($_.Exception.Message)"
    }
}
