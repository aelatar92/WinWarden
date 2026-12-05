# Offline check: Net.MeteredWifi refuses to apply when the cost is unknown; undo restores the captured profile.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
. (Join-Path $root 'src/Actions/Exec.ps1')
$doc = Get-Content (Join-Path $root 'src/Catalog/tweaks/100-network.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$a = @(@($doc.Items | Where-Object Id -eq 'Net.MeteredWifi')[0].Actions)[0]
function Write-WinWardenLog { }
function Set-WinWardenWlanCost { param($Cost, $ProfileName) $script:sets += , "$ProfileName=$Cost" }
function Get-WinWardenWlanConnection { $script:conn }

$script:conn = [pscustomobject]@{ Profile = 'Home'; Cost = $null }; $script:sets = @()
$st = Get-WinWardenExecState $a
if (-not $st.CaptureFailed) { throw 'Unknown cost must be a failed capture' }
$failed = $false; try { Invoke-WinWardenExecApply $a } catch { $failed = $true }
if (-not $failed -or $script:sets.Count) { throw 'Apply must refuse when the cost is unknown' }
'PASS unknown cost blocks apply'

$script:conn = [pscustomobject]@{ Profile = 'Home'; Cost = 'Unrestricted' }; $script:sets = @()
$st = Get-WinWardenExecState $a
Invoke-WinWardenExecApply $a
if (($script:sets -join ',') -ne 'Home=Fixed') { throw "Apply wrote $($script:sets -join ',')" }
$script:conn = [pscustomobject]@{ Profile = 'Cafe'; Cost = 'Unrestricted' }; $script:sets = @()
Restore-WinWardenExecState $a ($st | ConvertTo-Json -Depth 5 | ConvertFrom-Json) | Out-Null
if (($script:sets -join ',') -ne 'Home=Unrestricted') { throw "Undo wrote $($script:sets -join ',')" }
'PASS undo restores the captured profile, not the current network'

# Old snapshots stored only the cost string: undo uses the current profile.
$script:sets = @()
Restore-WinWardenExecState $a ([pscustomobject]@{ Applied = $false; Captured = 'Variable'; CaptureFailed = $false }) | Out-Null
if (($script:sets -join ',') -ne 'Cafe=Variable') { throw "Legacy undo wrote $($script:sets -join ',')" }
'PASS legacy snapshot'
