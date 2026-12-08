param([ValidateSet('All','RandomMac','Audit')][string]$Section = 'All')
# Offline regression fixtures: shadow every external command; never load the application.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'src/Actions/Exec.ps1')
$wlanKey = 'HKCU:\Software\WinWarden-Test\WlanSvc'
# Only the helpers the catalog code calls, taken from the sources (the files themselves are not loaded).
foreach ($src in @(@{ File = 'src/Actions/Network.ps1'; Names = 'Get-WinWardenWifiAdapters', 'Test-WinWardenRandomMac' }, @{ File = 'src/Core/Common.ps1'; Names = @('Get-WinWardenAuditSetting') })) {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $src.File), [ref]$null, [ref]$null)
    foreach ($n in $src.Names) {
        $fn = $ast.Find({ param($x) $x -is [Management.Automation.Language.FunctionDefinitionAst] -and $x.Name -eq $n }, $true)
        if (-not $fn) { throw "Function $n not found in $($src.File)" }
        # The WLAN service's key is replaced by a test key, so the fixtures never read or write the real one.
        . ([scriptblock]::Create($fn.Extent.Text.Replace('HKLM:\SOFTWARE\Microsoft\WlanSvc\Interfaces', $wlanKey)))
    }
}
function Write-WinWardenLog { param($Component, $Level, $Message) $script:logs += , $Message }
function Get-Action($file, $id) {
    $doc = Get-Content (Join-Path $root "src/Catalog/tweaks/$file") -Raw -Encoding UTF8 | ConvertFrom-Json
    $items = @($doc.Items | Where-Object Id -eq $id)
    if ($items.Count -ne 1) { throw "Expected one $id" }
    $actions = @($items[0].Actions | Where-Object Type -eq Exec)
    if ($actions.Count -ne 1) { throw "Expected one Exec in $id" }
    $actions[0]
}
function Check($value, $message) { if (-not $value) { throw $message } }

if ($Section -ne 'Audit') {
    # Adapters and the WLAN service's per-interface RandomMacState value (first byte 1 = on).
    function Get-NetAdapter { param([switch]$Physical) $script:adapters }
    function Set-MacState {
        # Writes the fixture state as RandomMacState values under the test key (first byte 1 = on).
        Remove-Item -LiteralPath $wlanKey -Recurse -Force -ErrorAction SilentlyContinue
        foreach ($g in @($script:mac.Keys)) {
            New-Item -Path "$wlanKey\$g" -Force | Out-Null
            New-ItemProperty -LiteralPath "$wlanKey\$g" -Name RandomMacState -PropertyType Binary -Value ([byte[]]@($script:mac[$g], 0, 0, 0)) -Force | Out-Null
        }
    }
    function netsh.exe {
        $global:LASTEXITCODE = 0
        if (($args[0..2] -join ' ') -ne 'wlan set randomization') { throw 'Unexpected mock netsh arguments' }
        $script:writes += , ($args -join '|')
        $on = if ($args[3] -eq 'enabled=yes') { 1 } else { 0 }
        $name = ($args[4] -replace '^interface=', '').Trim('"')
        $a = @($script:adapters | Where-Object Name -eq $name)[0]
        $script:mac[[string]$a.InterfaceGuid] = $on
        Set-MacState
    }
    $g1 = '{CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC}'; $g2 = '{AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA}'; $g3 = '{BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB}'
    $act = Get-Action '100-network.json' 'Net.RandomMac'
    $adapters = @([pscustomobject]@{ Name = 'Lab Wi-Fi'; NdisPhysicalMedium = 9; Status = 'Up'; InterfaceGuid = $g1 },
        [pscustomobject]@{ Name = 'Other'; NdisPhysicalMedium = 9; Status = 'Disconnected'; InterfaceGuid = $g2 })
    $mac = @{ $g1 = 1 }   # Other has no value: off (the Windows default)
    Set-MacState
    $writes = @(); $logs = @()
    $state = Get-WinWardenExecState $act
    Check ($state.Applied -eq $false) 'Mixed adapter state must not be applied'
    Check (-not $state.CaptureFailed -and @($state.Captured).Count -eq 2) 'Capture must record every adapter'
    Invoke-WinWardenExecApply $act
    Check ((Test-WinWardenExecApplied -Action $act) -eq $true) 'Apply must turn randomization on for every adapter'
    # Undo restores by identity: Other was renamed, a new adapter appeared and must not be touched.
    $writes = @()
    $adapters[1].Name = 'Renamed'
    $adapters += [pscustomobject]@{ Name = 'New'; NdisPhysicalMedium = 9; Status = 'Up'; InterfaceGuid = $g3 }
    $mac[$g3] = 1
    Set-MacState
    Restore-WinWardenExecState $act ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    Check ($writes -contains 'wlan|set|randomization|enabled=no|interface=Renamed') 'Renamed adapter not restored to off'
    Check ($writes -contains 'wlan|set|randomization|enabled=yes|interface=Lab Wi-Fi') 'Lab adapter not restored to on'
    Check (-not ($writes -match 'interface=New$')) 'An adapter added after the change was touched'
    Check ($mac[$g2] -eq 0 -and $mac[$g1] -eq 1 -and $mac[$g3] -eq 1) 'State after undo'
    # A captured adapter that is gone is reported, not silently skipped.
    $logs = @(); $writes = @()
    $adapters = @($adapters | Where-Object InterfaceGuid -ne $g2)
    Restore-WinWardenExecState $act ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    Check (@($logs | Where-Object { $_ -match 'no longer present' }).Count -eq 1) 'Missing adapter not reported'
    # Sessions from 1.1.3 have no per-adapter state: undo does what 1.1.3 did (off on every adapter) and says so.
    $writes = @(); $logs = @()
    Restore-WinWardenExecState $act ([pscustomobject]@{ Applied = $false; Captured = $null }) | Out-Null
    Check (@($writes).Count -eq @($adapters).Count -and -not ($writes -match 'enabled=yes')) 'Legacy undo must turn randomization off on every adapter'
    Check (@($logs | Where-Object { $_ -match '1\.1\.3' }).Count -eq 1) 'Legacy undo not logged'
    # A damaged snapshot is never guessed.
    $failed = $false; try { Restore-WinWardenExecState $act ([pscustomobject]@{ Applied = $false; Captured = @([pscustomobject]@{ Guid = $g1 }) }) } catch { $failed = $true }
    Check $failed 'Undo with an invalid adapter snapshot must fail visibly'
    # Removed (Not Present) adapters are ignored; no adapter at all is unknown and blocks apply.
    $adapters = @([pscustomobject]@{ Name = 'Lab Wi-Fi'; NdisPhysicalMedium = 9; Status = 'Up'; InterfaceGuid = $g1 },
        [pscustomobject]@{ Name = 'Old dongle'; NdisPhysicalMedium = 9; Status = 'Not Present'; InterfaceGuid = '{DDDDDDDD-DDDD-DDDD-DDDD-DDDDDDDDDDDD}' })
    $mac = @{ $g1 = 1 }
    Set-MacState
    Check ((Test-WinWardenExecApplied -Action $act) -eq $true) 'Not Present adapter must be ignored'
    $adapters = @()
    Check ($null -eq (Test-WinWardenExecApplied -Action $act)) 'No adapter must be unknown'
    $writes = @(); $failed = $false
    try { Invoke-WinWardenExecApply $act } catch { $failed = $true }
    Check ($failed -and -not $writes.Count) 'Apply without an adapter must fail and change nothing'
    Remove-Item -LiteralPath $wlanKey -Recurse -Force -ErrorAction SilentlyContinue
    'PASS RandomMac fixtures'
}

if ($Section -ne 'RandomMac') {
    # auditpol /backup writes a CSV (same columns in every Windows language); /set changes the policy.
    function auditpol.exe {
        $global:LASTEXITCODE = 0
        if ($args -contains '/backup') {
            $file = ($args | Where-Object { $_ -like '/file:*' }) -replace '^/file:', ''
            Set-Content -LiteralPath $file -Value $script:backup -Encoding Unicode
            return
        }
        if ($args -notcontains '/subcategory:{0CCE922B-69AE-11D9-BED3-505054503030}' -or $args -notcontains '/set') { throw "Unexpected mock auditpol arguments: $args" }
        $script:writes += , ($args -join '|')
    }
    $head = 'Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value'
    $audit = Get-Action '50-security.json' 'Security.ProcessAuditing'
    foreach ($mask in 0..3) {
        # The text column is localized; only the GUID and the number are read.
        $backup = @($head, "PC,System,Création du processus,{0CCE922B-69AE-11D9-BED3-505054503030},texte localisé,,$mask")
        $state = Get-WinWardenExecState $audit
        Check (-not $state.CaptureFailed -and $state.Captured -eq $mask) "Capture must record exact audit mask $mask"
        Check ($state.Applied -eq ($mask -eq 3)) "Audit status must match both requested flags for mask $mask"
        $writes = @()
        Restore-WinWardenExecState $audit ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
        if ($mask -eq 3) { Check (-not $writes.Count) 'Already-applied policy must remain unchanged'; continue }
        $success = @('disable', 'enable')[($mask -band 1)]
        $failure = @('disable', 'enable')[($mask -shr 1)]
        Check ($writes.Count -eq 1 -and $writes[0] -match "/success:$success\b" -and $writes[0] -match "/failure:$failure\b") "Undo must restore both prior flags for mask $mask"
    }
    # Sessions from 1.1.3 captured nothing: undo turns auditing off (what 1.1.3 did, the Windows default) and says so.
    $writes = @(); $logs = @()
    Restore-WinWardenExecState $audit ([pscustomobject]@{ Applied = $false; Captured = $null }) | Out-Null
    Check ($writes.Count -eq 1 -and $writes[0] -match '/success:disable' -and $writes[0] -match '/failure:disable') 'Legacy audit undo'
    Check (@($logs | Where-Object { $_ -match '1\.1\.3' }).Count -eq 1) 'Legacy audit undo not logged'
    $failed = $false; try { Restore-WinWardenExecState $audit ([pscustomobject]@{ Applied = $false; Captured = 'x' }) } catch { $failed = $true }
    Check $failed 'An invalid captured audit value must fail visibly'
    # Subcategory missing from the backup: not audited.
    $backup = @($head)
    Check ((Get-WinWardenExecState $audit).Captured -eq 0) 'Missing subcategory must read as not audited'
    # auditpol fails: the capture fails, so Undo leaves the policy alone instead of guessing.
    function auditpol.exe { $global:LASTEXITCODE = 5; 'Access is denied.' }
    $state = Get-WinWardenExecState $audit
    Check ($state.CaptureFailed) 'A failed auditpol read must be a failed capture'
    $writes = @()
    $r = @(Restore-WinWardenExecState $audit ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json))
    Check (-not $writes.Count -and $r -contains 'NotReverted') 'Undo after a failed capture must change nothing and say so'
    $failed = $false; try { Invoke-WinWardenExecApply $audit } catch { $failed = $true }
    Check $failed 'A failed auditpol write must fail the step'
    'PASS auditpol fixtures'
}
