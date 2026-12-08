# Standalone synthetic test. Load only the reader and replace its OS calls before execution.
$ErrorActionPreference = 'Stop'
$path = Join-Path $PSScriptRoot '../src/Modules/Automation.ps1'
$errors = $null; $tokens = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
if ($errors) { throw $errors[0] }
$reader = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Read-WinWardenWlanConnection' }, $true).Extent.Text
$typeLoad = '[void][Windows.Networking.Connectivity.NetworkInformation, Windows.Networking.Connectivity, ContentType = WindowsRuntime]'
$profileRead = '[Windows.Networking.Connectivity.NetworkInformation]::GetInternetConnectionProfile()'
if (-not $reader.Contains($typeLoad) -or -not $reader.Contains($profileRead)) { throw 'Update the WinRT fixture seam before running this test.' }
function netsh.exe { $script:netshCalls++; '    Profil : Profil du bureau'; '    SSID : network-not-profile'; '    Co'+[char]0xfb+'t : Fixe' }
function Test-Reading($case, $fixture, $expectedProfile, $cost, $load = '[void]0') {
    $script:netshCalls = 0
    $source = $reader.Replace($typeLoad, $load).Replace($profileRead, $fixture)
    . ([scriptblock]::Create($source))
    $actual = Read-WinWardenWlanConnection
    if ($actual.Profile -cne $expectedProfile -or $actual.Cost -cne $cost -or ($null -eq $expectedProfile -and $null -ne $actual)) {
        throw "${case}: expected [$expectedProfile/$cost], got [$($actual.Profile)/$($actual.Cost)]"
    }
    if ($script:netshCalls) { throw "${case}: unexpected netsh invocation" }
    Write-Output "PASS $case"
}
$wlan = @'
& { $p = [pscustomobject]@{ IsWlanConnectionProfile = $true; ProfileName = 'Profil du bureau' }; $p | Add-Member ScriptMethod GetConnectionCost { [pscustomobject]@{ NetworkCostType = 'Fixed' } }; $p }
'@
Test-Reading 'localized WLAN with distinct profile and SSID' $wlan 'Profil du bureau' 'Fixed'
Test-Reading 'unrestricted WLAN' ($wlan.Replace('Fixed','Unrestricted')) 'Profil du bureau' 'Unrestricted'
Test-Reading 'no internet profile' '$null' $null $null
Test-Reading 'non-WLAN internet profile' '([pscustomobject]@{ IsWlanConnectionProfile = $false })' $null $null
Test-Reading 'unavailable query' '(& { throw "unavailable" })' $null $null
Test-Reading 'unavailable WinRT projection' $wlan $null $null 'throw "No WinRT projection"'
Test-Reading 'blank profile name' ($wlan.Replace('Profil du bureau','  ')) $null $null
Test-Reading 'variable WLAN' ($wlan.Replace('Fixed','Variable')) 'Profil du bureau' 'Variable'
Test-Reading 'unknown cost' ($wlan.Replace('Fixed','Unknown')) 'Profil du bureau' $null
# Unknown profile is not proof the machine is disconnected. Refuse without writing.
$setter = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-WinWardenWlanCost' }, $true).Extent.Text
. ([scriptblock]::Create($setter))
function Get-WinWardenWlanConnection { return $null }
$script:netshCalls = 0
$reason = ''
try { Set-WinWardenWlanCost -Cost Fixed } catch { $reason = $_.Exception.Message }
if ($reason -notlike '*identify*profile*' -or $script:netshCalls) { throw "Expected safe refusal for unidentified profile; got: $reason" }
'PASS unidentified profile prevents writes'
# Undo targets the captured profile even when another network (or none) is connected now.
function netsh.exe { $script:netshCalls++; $script:netshArgs = $args -join '|'; $global:LASTEXITCODE = 0 }
$script:netshCalls = 0
Set-WinWardenWlanCost -Cost Default -ProfileName 'Profil du bureau'
if ($script:netshCalls -ne 1 -or $script:netshArgs -notmatch 'name=Profil du bureau\|cost=Default') { throw "Captured profile not targeted: $script:netshArgs" }
'PASS explicit profile is restored without reading the current connection'
Test-Reading 'failed cost lookup' ($wlan.Replace("[pscustomobject]@{ NetworkCostType = 'Fixed' }",'throw "unavailable"')) 'Profil du bureau' $null
