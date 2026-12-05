param([ValidateSet('All','RandomMac','Audit')][string]$Section = 'All')
# Offline regression fixtures: shadow every external command; never load the application.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'src/Actions/Exec.ps1')
function Get-Action($file, $id) {
    $doc = Get-Content (Join-Path $root "src/Catalog/tweaks/$file") -Raw -Encoding UTF8 | ConvertFrom-Json
    $items = @($doc.Items | Where-Object Id -eq $id)
    if ($items.Count -ne 1) { throw "Expected one $id" }
    $actions = @($items[0].Actions | Where-Object Type -eq Exec)
    if ($actions.Count -ne 1) { throw "Expected one Exec in $id" }
    $actions[0]
}
function Check($value, $message) { if (-not $value) { throw $message } }
function Get-NetAdapter { param([switch]$Physical) $script:adapters }
function netsh.exe {
    $global:LASTEXITCODE = 0
    if (($args -join ' ') -eq 'wlan show settings') { return $script:settings }
    if (($args[0..2] -join ' ') -ne 'wlan set randomization') { throw 'Unexpected mock netsh arguments' }
    $script:writes += ,($args -join '|')
}
if ($Section -ne 'Audit') {
$mac = Get-Action '100-network.json' 'Net.RandomMac'
$adapters = @([pscustomobject]@{ Name='Lab Wi-Fi'; NdisPhysicalMedium=9; InterfaceGuid=[guid]'cccccccc-cccc-cccc-cccc-cccccccccccc' }, [pscustomobject]@{ Name='Other'; NdisPhysicalMedium=9; InterfaceGuid=[guid]'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa' })
$settings = @('    MAC randomization enabled on interface Lab Wi-Fi','    MAC randomization disabled on interface Other')
$writes = @()
$state = Get-WinWardenExecState $mac
Check ($state.Applied -eq $false) 'Mixed adapter state must not be applied'
Invoke-WinWardenExecApply $mac
$writes = @()
$adapters[1].Name = 'Renamed'
$adapters += [pscustomobject]@{Name='New'; NdisPhysicalMedium=9; InterfaceGuid=[guid]'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb'}
Restore-WinWardenExecState $mac ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
Check (($writes -contains 'wlan|set|randomization|enabled=no|interface=Renamed') -and $writes -notcontains 'wlan|set|randomization|enabled=no|interface=Lab Wi-Fi' -and -not ($writes -match 'interface=New$')) 'Undo must restore the captured adapter by identity, not disable all current adapters'
$state = Get-WinWardenExecState $mac
Check ($state.CaptureFailed -and $null -eq $state.Applied) 'Incomplete interface report must be unknown'
$writes = @(); $failed = $false
try { Invoke-WinWardenExecApply $mac } catch { $failed = $true }
Check ($failed -and -not $writes.Count) 'Incomplete interface report must not permit partial apply'
# Removed (Not Present) adapters are not listed by netsh and must not make the state unknown.
$adapters = @([pscustomobject]@{ Name='Lab Wi-Fi'; NdisPhysicalMedium=9; InterfaceOperationalStatus=1; InterfaceGuid=[guid]'cccccccc-cccc-cccc-cccc-cccccccccccc' }, [pscustomobject]@{ Name='Old dongle'; NdisPhysicalMedium=9; InterfaceOperationalStatus=6; InterfaceGuid=[guid]'dddddddd-dddd-dddd-dddd-dddddddddddd' })
$settings = @('    MAC randomization enabled on interface Lab Wi-Fi')
Check ((Get-WinWardenExecState $mac).Applied -eq $true) 'Not Present adapter must be ignored'
'PASS RandomMac fixtures'
}

function auditpol.exe {
    $global:LASTEXITCODE = 0
    if ($args -notcontains '/subcategory:{0CCE922B-69AE-11D9-BED3-505054503030}') { throw 'Unexpected audit subcategory' }
    if ($args -contains '/get' -and $args -contains '/r') { return $script:report }
    if ($args -notcontains '/set') { throw 'Unexpected mock auditpol arguments' }
    $script:writes += ,($args -join '|')
}
if ($Section -ne 'RandomMac') {
$audit = Get-Action '50-security.json' 'Security.ProcessAuditing'
foreach ($mask in 0..3) {
    $label = @('No Auditing','Success','Failure','Success and Failure')[$mask]
    $report = @('Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value', "fixture,System,Process Creation,{0CCE922B-69AE-11D9-BED3-505054503030},$label,,$mask")
    $state = Get-WinWardenExecState $audit
    Check (-not $state.CaptureFailed -and $null -ne $state.Captured -and $state.Captured -eq $mask) "Capture must record exact audit mask $mask"
    Check ($state.Applied -eq ($mask -eq 3)) "Audit status must match both requested flags for mask $mask"
    $writes = @()
    Restore-WinWardenExecState $audit ($state | ConvertTo-Json -Depth 5 | ConvertFrom-Json)
    if ($mask -eq 3) { Check (-not $writes.Count) 'Already-applied policy must remain unchanged'; continue }
    $success = @('disable','enable')[($mask -band 1)]
    $failure = @('disable','enable')[($mask -shr 1)]
    Check ($writes.Count -eq 1 -and $writes[0] -match "/success:$success\b" -and $writes[0] -match "/failure:$failure\b") "Undo must restore both prior flags for mask $mask"
}
$report = @('Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting', 'fixture,System,Process Creation,{0CCE922B-69AE-11D9-BED3-505054503030},Failure,')
$state = Get-WinWardenExecState $audit
Check ($state.Captured -eq 2 -and -not $state.CaptureFailed) 'Report without numeric column must preserve Failure'
$report[1] = $report[1].Replace('Failure','Unknown')
$state = Get-WinWardenExecState $audit
Check ($state.CaptureFailed -and $null -eq $state.Applied) 'Unrecognized audit report must be unknown'
$writes = @(); $failed = $false
try { Invoke-WinWardenExecApply $audit } catch { $failed = $true }
Check ($failed -and -not $writes.Count) 'Unknown audit report must not permit apply'
'PASS auditpol fixtures'
}
