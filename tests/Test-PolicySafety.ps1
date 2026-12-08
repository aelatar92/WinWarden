# Standalone, file fixtures only. No registry or Group Policy provider access.
$ErrorActionPreference = 'Stop'
$base = if ($env:TMPDIR) { $env:TMPDIR } else { [IO.Path]::GetTempPath() }
$root = Join-Path $base ('ww-pol-' + [guid]::NewGuid())
[void][IO.Directory]::CreateDirectory($root)
try {
    Add-Type -Path (Join-Path $PSScriptRoot '../src/Core/PolicyFile.cs')
    $path = Join-Path $root 'Registry.pol'
    [byte[]]$header = 80,82,101,103,1,0,0,0
    function Record([string]$key,[string]$name,[int]$type,[byte[]]$data) {
        $u = [Text.Encoding]::Unicode
        return $u.GetBytes("[$key`0;$name`0;") + [BitConverter]::GetBytes($type) + $u.GetBytes(';') + [BitConverter]::GetBytes($data.Length) + $u.GetBytes(';') + $data + $u.GetBytes(']')
    }
    $target = Record 'Software\Policies\Example' 'Target' 4 @(1,0,0,0)
    $bad = [ordered]@{ Short = @(80); Version = @(80,82,101,103,2,0,0,0); Signature = @(1,2,3,4,1,0,0,0); Tail = $header + $target + 93; Truncated = $header + $target[0..($target.Length-2)]; Unterminated = $header + @(91,0,65,0) }
    $oversized = [byte[]]$target.Clone(); [Array]::Copy([BitConverter]::GetBytes([int]::MaxValue),0,$oversized,$oversized.Length-12,4)
    $bad['Oversized'] = $header + $oversized
    $negative = [byte[]]$target.Clone(); [Array]::Copy([BitConverter]::GetBytes(-1),0,$negative,$negative.Length-12,4)
    $bad['NegativeSize'] = $header + $negative
    if ([WinWarden.PolFile]::Read($path).Count -ne 0) { throw 'Missing policy not empty' }
    [IO.File]::WriteAllBytes($path,[byte[]]@())
    if ([WinWarden.PolFile]::Read($path).Count -ne 0) { throw '0-byte policy not empty' }
    [IO.File]::WriteAllBytes($path,$header)
    if ([WinWarden.PolFile]::Read($path).Count -ne 0) { throw 'Header-only policy not empty' }
    foreach ($case in $bad.Keys) {
        [IO.File]::WriteAllBytes($path,$bad[$case]); $refused = $false
        try { $null = [WinWarden.PolFile]::Read($path) } catch { $refused = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
        if (!$refused) { throw "Malformed $case fixture was not refused as invalid data" }
    }
    $key = 'Software\Policies\Example'
    $edit = New-Object WinWarden.PolEntry
    $edit.Key = $key; $edit.ValueName = 'Target'; $edit.Type = 4; $edit.Data = [byte[]]@(8,0,0,0)
    $up = [WinWarden.PolEntry[]]@($edit); $none = [WinWarden.PolEntry[]]@()
    function Assert-Bytes($expected) {
        if ([Convert]::ToBase64String($expected) -cne [Convert]::ToBase64String([IO.File]::ReadAllBytes($path))) { throw 'Unexpected fixture bytes' }
        if (@([IO.Directory]::GetFiles($root)).Count -ne 1) { throw 'Staging file leaked' }
    }
    foreach ($case in $bad.Keys) {
        [IO.File]::WriteAllBytes($path,$bad[$case])
        foreach ($operation in 'Write','Update') {
            $refused = $false
            try {
                if ($operation -eq 'Write') { [WinWarden.PolFile]::Write($path,$up) }
                else { $null = [WinWarden.PolFile]::Update($path,$up,$none) }
            } catch { $refused = $_.Exception.GetBaseException() -is [IO.InvalidDataException] }
            if (!$refused) { throw "$operation failed to refuse $case" }
            Assert-Bytes $bad[$case]
        }
    }
    $other = Record 'Other' 'Target' 93 @(0,93,255)
    $marker = Record $key.ToLowerInvariant() '**del.TARGET' 1 @(0,0)
    $keep = Record $key 'TargetSuffix' 3 @(59)
    [IO.File]::WriteAllBytes($path, ($header + $other + $target + $keep + $marker + $target))
    $expected = $header + $other + (Record $key 'Target' 4 @(8,0,0,0)) + $keep
    if (![WinWarden.PolFile]::Update($path,$up,$none)) { throw 'Update not reported' }; Assert-Bytes $expected
    if ([WinWarden.PolFile]::Update($path,$up,$none)) { throw 'No-op reported as change' }; Assert-Bytes $expected
    # Readers that deny delete sharing must prevent replacement, without a truncate fallback.
    $locked = [IO.File]::Open($path,'Open','Read','Read'); $refused = $false
    try { try { $null = [WinWarden.PolFile]::Update($path,$none,$up) } catch { $refused = $_.Exception.GetBaseException() -is [IO.IOException] } }
    finally { $locked.Dispose() }
    if (!$refused) { throw 'Expected replacement to fail on locked fixture' }; Assert-Bytes $expected
    if (![WinWarden.PolFile]::Update($path,$none,$up)) { throw 'Removal not reported' }; Assert-Bytes ($header + $other + $keep)
    [IO.File]::Delete($path)
    if ([WinWarden.PolFile]::Update($path,$none,$up) -or [IO.File]::Exists($path)) { throw 'Absent removal created file' }
    if (![WinWarden.PolFile]::Update($path,$up,$none)) { throw 'Creation not reported' }; Assert-Bytes ($header + (Record $key 'Target' 4 @(8,0,0,0)))
    # Exercise the sync entry point with all machine-dependent inputs replaced.
    . (Join-Path $PSScriptRoot '../src/Core/Policy.ps1')
    function Test-WinWardenPolicySyncEnabled { $true }
    function Get-WinWardenPolicyPath($Scope) { Join-Path $root "$Scope.pol" }
    function Get-WinWardenRegistryState($Action) { @{ValueExists=$true; Kind='DWord'; Value=8} }
    function Write-WinWardenLog($Component,$Level,$Message) { if ($Level -eq 'WARN') { $script:warningCount++ } }
    function Update-WinWardenGptIni([bool]$Machine,[bool]$User) { $script:gptCalls.Add("$Machine/$User") }
    $script:warningCount = 0; $script:gptCalls = New-Object 'System.Collections.Generic.List[string]'
    $machine = @{ Action = @{Type='Registry'; Path="HKLM:\$key"; Name='Target'} }
    $user = @{ Action = @{Type='Registry'; Path="HKCU:\$key"; Name='Target'} }
    $m = Get-WinWardenPolicyPath Machine; $u = Get-WinWardenPolicyPath User
    [IO.File]::WriteAllBytes($u,$bad.Version)
    Sync-WinWardenPolicyFiles @($machine)
    Sync-WinWardenPolicyFiles @($machine)
    if (($gptCalls -join ',') -ne 'True/False' -or $warningCount -ne 0) { throw 'Machine-only sync touched unrelated scope or bumped twice' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($m)) -cne [Convert]::ToBase64String([IO.File]::ReadAllBytes($path))) { throw 'Sync wrote incorrect machine record' }
    Sync-WinWardenPolicyFiles @($user)
    if ($warningCount -ne 1 -or $gptCalls.Count -ne 1) { throw 'Corruption did not warn or bumped GPT' }
    # A legacy User record (WinWarden 1.0.0) follows the registry: removing it would make Group Policy delete the
    # value just applied at its next refresh (seen on a real PC).
    [IO.File]::WriteAllBytes($u,($header + $target + $keep)); Sync-WinWardenPolicyFiles @($user)
    if (($gptCalls -join ',') -ne 'True/False,False/True' -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($u)) -cne [Convert]::ToBase64String($header + (Record $key 'Target' 4 @(8,0,0,0)) + $keep)) { throw 'Legacy User record not kept in step with the registry' }
    Sync-WinWardenPolicyFiles @($user)
    if ($gptCalls.Count -ne 2) { throw 'Unchanged legacy User record bumped gpt.ini' }
    # Without a legacy record nothing is ever added to the User file.
    [IO.File]::WriteAllBytes($u,($header + $keep)); Sync-WinWardenPolicyFiles @($user)
    if ($gptCalls.Count -ne 2 -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($u)) -cne [Convert]::ToBase64String($header + $keep)) { throw 'User sync added a record' }
    # The value is gone (Undo/Revert): the legacy record goes too.
    function Get-WinWardenRegistryState($Action) { @{ValueExists=$false} }
    [IO.File]::WriteAllBytes($u,($header + $target + $keep)); Sync-WinWardenPolicyFiles @($user)
    if (($gptCalls -join ',') -ne 'True/False,False/True,False/True' -or [Convert]::ToBase64String([IO.File]::ReadAllBytes($u)) -cne [Convert]::ToBase64String($header + $keep)) { throw 'User sync did not remove only the targeted legacy record' }
    "PASS: $($bad.Count) malformed fixtures, staged writes, targeted updates and offline sync ($($PSVersionTable.PSVersion))"
} finally { [IO.Directory]::Delete($root,$true) }
