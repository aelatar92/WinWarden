<#
    Core/Policy.ps1 : mirrors WinWarden policy values into Local Group Policy (Registry.pol), so they are
    visible in gpedit.msc and are not left as "tattooed" values gpedit knows nothing about.

    Only registry actions under ...\Policies\... are mirrored, for the machine and the current user.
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

function Update-WinWardenGptIni {
    <# Bumps the GPT version (low word = machine, high word = user) and registers the registry CSE. #>
    param([bool]$Machine, [bool]$User)
    $file = Join-Path $env:SystemRoot 'System32\GroupPolicy\gpt.ini'
    $ver = 0
    $lines = @()
    if (Test-Path $file) { $lines = @(Get-Content $file); $v = $lines | Where-Object { $_ -match '^Version=(\d+)' } | Select-Object -First 1; if ($v -match '(\d+)$') { $ver = [int64]$Matches[1] } }
    $m = $ver -band 0xFFFF; $u = ($ver -shr 16) -band 0xFFFF
    if ($Machine) { $m = ($m + 1) -band 0xFFFF }
    if ($User) { $u = ($u + 1) -band 0xFFFF }
    $new = ($u -shl 16) -bor $m
    $out = @(
        '[General]',
        'gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}]',
        'gPCUserExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F73-3407-48AE-BA88-E8213C6761F1}]',
        "Version=$new"
    )
    Set-Content -LiteralPath $file -Value $out -Encoding ASCII
}

function Sync-WinWardenPolicyFiles {
    <#
        Entries: objects with .Action (catalog action) and .UserRoot (snapshot entries fit as-is).
        Writes the current registry state of every touched policy value into Registry.pol.
    #>
    param([object[]]$Entries)
    if (-not (Test-WinWardenPolicySyncEnabled)) { return }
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
            for ($i = $list.Count - 1; $i -ge 0; $i--) {
                if ($list[$i].Key -eq $key -and ($list[$i].ValueName -eq $a.Name -or $list[$i].ValueName -eq "**del.$($a.Name)")) { $list.RemoveAt($i) }
            }
            $state = Get-WinWardenRegistryState -Action $a
            if ($state.ValueExists -and $script:WinWardenPolTypes.ContainsKey($state.Kind)) {
                $pe = New-Object WinWarden.PolEntry
                $pe.Key = $key; $pe.ValueName = $a.Name; $pe.Type = $script:WinWardenPolTypes[$state.Kind]
                $pe.Data = ConvertTo-WinWardenPolData -Kind $state.Kind -Value $state.Value
                $list.Add($pe)
            }
            $files[$scope].Changed = $true
        }
        foreach ($scope in 'Machine', 'User') {
            if ($files[$scope].Changed) { [WinWarden.PolFile]::Write((Get-WinWardenPolicyPath $scope), $files[$scope].List) }
        }
        Update-WinWardenGptIni -Machine $files.Machine.Changed -User $files.User.Changed
        Write-WinWardenLog -Component 'Policy' -Message "Local Group Policy updated ($($touched.Count) value(s)); visible in gpedit.msc."
    } catch {
        Write-WinWardenLog -Component 'Policy' -Level WARN -Message "Could not update Registry.pol: $($_.Exception.Message)"
    }
}
