<#
.SYNOPSIS
    Self-contained test suite for WinWarden (no Pester needed). Safe to run on a real PC:
    it only writes under HKCU:\Software\WinWarden-Test and a temporary data folder.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-WinWarden.ps1 -SkipBuild
#>
param([switch]$SkipBuild)
$ErrorActionPreference = 'Stop'
$script:WinWardenTestMode = $true   # lets the test data folder (WinWarden_DATA) be used even when elevated
$repo = Split-Path -Parent $PSScriptRoot
$src = Join-Path $repo 'src'
$env:WinWarden_DATA = Join-Path $env:TEMP ('WinWarden-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 6))

$script:WinWardenRoot = $src
foreach ($f in 'Core\Common.ps1', 'Core\Logging.ps1', 'Core\Catalog.ps1', 'Core\UserHive.ps1', 'Core\StateStore.ps1', 'Core\Preflight.ps1', 'Core\Report.ps1', 'Core\Engine.ps1', 'Core\Policy.ps1',
    'Actions\Registry.ps1', 'Actions\System.ps1', 'Actions\Network.ps1', 'Actions\Exec.ps1', 'Actions\File.ps1', 'Actions\Dispatch.ps1',
    'Modules\Automation.ps1', 'Modules\Repairs.ps1', 'Modules\Tools.ps1', 'Modules\Apps.ps1', 'Modules\Managers.ps1',
    'Modules\Monitor.ps1', 'Modules\SecurityAudit.ps1', 'Modules\Cleaner.ps1', 'Modules\FirewallCenter.ps1', 'Modules\Update.ps1', 'Modules\Fleet.ps1', 'Modules\Benchmark.ps1', 'UI\Cli.ps1') { . (Join-Path $src $f) }
$script:WinWardenConsole = $false

$script:Pass = 0; $script:Fail = 0
function Test-Case {
    param([string]$Name, [scriptblock]$Body)
    try { & $Body; $script:Pass++; Write-Host "  PASS  $Name" -ForegroundColor Green }
    catch { $script:Fail++; Write-Host "  FAIL  $Name`n        $($_.Exception.Message)" -ForegroundColor Red }
}
function Assert-True { param($Condition, [string]$Message = 'Assertion failed') if (-not $Condition) { throw $Message } }
function Assert-Equal { param($Expected, $Actual, [string]$What = 'value') if ("$Expected" -ne "$Actual") { throw "$What : expected '$Expected' but got '$Actual'" } }

$testKey = 'HKCU:\Software\WinWarden-Test'
Remove-Item $testKey -Recurse -Force -ErrorAction SilentlyContinue

Write-Host "`nCatalog" -ForegroundColor Cyan
$cat = $null
Test-Case 'catalog loads and validates' { $script:cat = Import-WinWardenCatalog -Force; Assert-True ($script:cat.Items.Count -gt 100) "only $($script:cat.Items.Count) items" }
$cat = Import-WinWardenCatalog
Test-Case 'every Repair/Tool handler exists' {
    $missing = @($cat.Items | Where-Object { $_.Handler -and -not (Get-Command "Invoke-WinWarden$($_.Kind)_$($_.Handler)" -ErrorAction SilentlyContinue) } | ForEach-Object { $_.Id })
    Assert-True ($missing.Count -eq 0) "missing handlers: $($missing -join ', ')"
}
Test-Case 'every Exec action parses (Apply/Revert/Test)' {
    foreach ($i in $cat.Items) {
        foreach ($a in @($i.Actions | Where-Object { $_.Type -eq 'Exec' })) {
            foreach ($p in 'Apply', 'Revert', 'Test') {
                if (-not $a.$p) { continue }
                $t = $null; $e = $null
                [void][Management.Automation.Language.Parser]::ParseInput($a.$p, [ref]$t, [ref]$e)
                if ($e) { throw "$($i.Id).$p : $($e[0].Message)" }
            }
        }
    }
}
Test-Case 'every Moderate/Advanced tweak explains its risk' {
    $bad = @($cat.Items | Where-Object { $_.Kind -eq 'Tweak' -and $_.Risk -ne 'Safe' -and -not $_.Warnings } | ForEach-Object { $_.Id })
    Assert-True ($bad.Count -eq 0) "no Warnings on: $($bad -join ', ')"
}
Test-Case 'conflict references point to real ids' {
    foreach ($i in $cat.Items) { foreach ($c in @($i.Conflicts)) { if ($c) { Assert-True $cat.ById.ContainsKey($c) "$($i.Id) -> unknown $c" } } }
}
Test-Case 'every profile resolves without conflicts' {
    foreach ($p in $cat.Profiles) {
        $ids = Resolve-WinWardenProfile -Name $p.Name
        Assert-True (@($ids).Count -gt 0) "profile $($p.Name) is empty"
        $plan = New-WinWardenPlan -Id $ids
        Assert-True ($plan.Errors.Count -eq 0) "profile $($p.Name): $($plan.Errors -join '; ')"
    }
}
Test-Case 'Balanced profile contains only Safe items' {
    $risky = @(Get-WinWardenItem -Id (Resolve-WinWardenProfile -Name Balanced) | Where-Object { $_.Risk -ne 'Safe' })
    Assert-True ($risky.Count -eq 0) "non-safe items: $(($risky.Id) -join ', ')"
}
Test-Case 'catalog resources are listed in ordinal order (same hash on PowerShell 5.1 and 7)' {
    $l = @(Get-WinWardenResourceList -Prefix 'Catalog/tweaks/')
    [string[]]$o = $l.Clone(); [Array]::Sort($o, [StringComparer]::Ordinal)
    Assert-Equal ($o -join '|') ($l -join '|') 'resource order'
    Assert-True ([array]::IndexOf($l, 'Catalog/tweaks/10-privacy.json') -lt [array]::IndexOf($l, 'Catalog/tweaks/100-network.json')) '10- before 100-'
}
Test-Case 'invalid catalog item is rejected' {
    $errs = Test-WinWardenCatalogItem -Item ([pscustomobject]@{ Id = 'X'; Title = 'x'; Description = 'x'; Kind = 'Tweak'; Risk = 'Wild'; Actions = @() }) -Source 'test'
    Assert-True ($errs.Count -ge 2) 'expected Risk and Actions errors'
}

Write-Host "`nRegistry action (snapshot / apply / restore)" -ForegroundColor Cyan
Test-Case 'new value: apply then restore removes value and the created key' {
    $a = [pscustomobject]@{ Type = 'Registry'; Path = "$testKey\New"; Name = 'Flag'; Value = 1 }
    $s = Invoke-WinWardenActionVerb -Verb State -Action $a
    Assert-True (-not $s.KeyExists) 'key should not exist yet'
    Invoke-WinWardenActionVerb -Verb Apply -Action $a
    Assert-True (Invoke-WinWardenActionVerb -Verb Test -Action $a) 'should be applied'
    Invoke-WinWardenActionVerb -Verb Restore -Action $a -State $s
    Assert-True (-not (Test-Path "$testKey\New")) 'created key should be removed'
}
Test-Case 'existing value of another type is restored exactly' {
    New-Item $testKey -Force | Out-Null
    New-ItemProperty $testKey -Name Mode -PropertyType String -Value 'original' -Force | Out-Null
    $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Mode'; Kind = 'DWord'; Value = 0 }
    $s = Invoke-WinWardenActionVerb -Verb State -Action $a
    Invoke-WinWardenActionVerb -Verb Apply -Action $a
    Assert-Equal 'DWord' ((Get-Item $testKey).GetValueKind('Mode')) 'kind after apply'
    Invoke-WinWardenActionVerb -Verb Restore -Action ($a) -State ($s | ConvertTo-Json | ConvertFrom-Json)
    Assert-Equal 'String' ((Get-Item $testKey).GetValueKind('Mode')) 'kind after restore'
    Assert-Equal 'original' ((Get-ItemProperty $testKey).Mode) 'value after restore'
}
Test-Case 'DWord above 0x7FFFFFFF round-trips' {
    $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Big'; Kind = 'DWord'; Value = 4294967295 }
    Invoke-WinWardenActionVerb -Verb Apply -Action $a
    Assert-True (Invoke-WinWardenActionVerb -Verb Test -Action $a) 'big DWord should test as applied'
}
Test-Case 'Delete action removes value and Test reports applied' {
    New-ItemProperty $testKey -Name Gone -PropertyType DWord -Value 5 -Force | Out-Null
    $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Gone'; Delete = $true }
    $s = Invoke-WinWardenActionVerb -Verb State -Action $a
    Invoke-WinWardenActionVerb -Verb Apply -Action $a
    Assert-True (Invoke-WinWardenActionVerb -Verb Test -Action $a) 'deleted'
    Invoke-WinWardenActionVerb -Verb Restore -Action $a -State $s
    Assert-Equal 5 ((Get-ItemProperty $testKey).Gone) 'restored value'
}
Test-Case 'policy values default to "not set" when no snapshot exists' {
    $d = Get-WinWardenActionDefaultState -Action ([pscustomobject]@{ Type = 'Registry'; Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\X'; Name = 'Y'; Value = 1 })
    Assert-True ($d -and -not $d.ValueExists) 'expected a delete default'
}

Write-Host "`nSessions (apply / undo / revert)" -ForegroundColor Cyan
# A synthetic catalog item that only touches the HKCU test key.
$testItem = [pscustomobject]@{
    Id = 'Test.Item'; Title = 'Test item'; Description = 'test'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'
    Supported = $true; UnsupportedReason = $null; Reversible = $true
    Actions = @(
        [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'A'; Value = 1 },
        [pscustomobject]@{ Type = 'Registry'; Path = "$testKey\Sub"; Name = 'B'; Kind = 'String'; Value = 'on' },
        [pscustomobject]@{ Type = 'Exec'; Apply = "New-ItemProperty '$testKey' -Name C -Value 7 -PropertyType DWord -Force | Out-Null"; Revert = "Remove-ItemProperty '$testKey' -Name C"; Test = "(Get-ItemProperty '$testKey' -ErrorAction SilentlyContinue).C -eq 7" }
    )
}
$cat.ById['Test.Item'] = $testItem
New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null

Test-Case 'dry-run plan changes nothing' {
    $before = (Get-ItemProperty $testKey).A
    $plan = New-WinWardenPlan -Id 'Test.Item'
    Assert-Equal 3 $plan.Steps.Count 'steps'
    Assert-Equal $before ((Get-ItemProperty $testKey).A) 'value after plan'
}
$script:sid = $null
Test-Case 'apply creates a session with snapshot, journal and report' {
    $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    Assert-Equal 'Completed' $r.Status 'status'
    $script:sid = $r.SessionId
    $s = Get-WinWardenSession -Id $r.SessionId
    Assert-Equal 3 $s.Snapshot.Count 'snapshot entries'
    Assert-True (Test-Path $r.Report) 'report missing'
    Assert-Equal 'Applied' (Get-WinWardenItemStatus -Item $testItem) 'status after apply'
}
Test-Case 'undo restores the exact previous state' {
    $u = Undo-WinWardenSession -SessionId $script:sid
    Assert-Equal 0 $u.Failed 'failed restores'
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'A restored to 9'
    Assert-True (-not (Test-Path "$testKey\Sub")) 'Sub key removed'
    Assert-True ($null -eq (Get-ItemProperty $testKey).C) 'Exec reverted'
    Assert-Equal 'NotApplied' (Get-WinWardenItemStatus -Item $testItem) 'status after undo'
}
Test-Case 'undoing twice does nothing' { Assert-True ($null -eq (Undo-WinWardenSession -SessionId $script:sid)) 'second undo should be empty' }
Test-Case 'revert uses the newest snapshot' {
    $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    Invoke-WinWardenRevert -Id 'Test.Item' | Out-Null
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'A restored'
    Assert-True ('Test.Item' -in @((Get-WinWardenSession -Id $r.SessionId).Meta.UndoneItems)) 'marked undone'
}
Test-Case 'rollback-on-error undoes earlier steps' {
    $bad = [pscustomobject]@{ Id = 'Test.Bad'; Title = 'Bad'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Exec'; Apply = 'throw "boom"'; Revert = '$null' }) }
    $cat.ById['Test.Bad'] = $bad
    $r = Invoke-WinWardenApply -Id 'Test.Item', 'Test.Bad' -NoRestorePoint -RollbackOnError
    Assert-Equal 'RolledBack' $r.Status 'status'
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'A rolled back'
}

Write-Host "`n1.1.4: undo integrity and the signed-in user" -ForegroundColor Cyan
function Invoke-WithOverride {
    <# Runs $Body with function $Name replaced by $With, and always puts the original back
       (assigning ${function:X} replaces the script-level function, it does not shadow it). #>
    param([string]$Name, [scriptblock]$With, [scriptblock]$Body)
    # A cmdlet (no function of that name yet) is shadowed by the function and the function is removed afterwards.
    $fn = Get-Item "function:$Name" -ErrorAction SilentlyContinue
    $orig = if ($fn) { $fn.ScriptBlock } else { $null }
    try { Set-Item "function:script:$Name" $With; & $Body }
    finally { if ($orig) { Set-Item "function:script:$Name" $orig } else { Remove-Item "function:script:$Name" -ErrorAction SilentlyContinue } }
}
Test-Case 'a failed restore keeps the item active, and a second undo retries it' {
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    $u = Invoke-WithOverride 'Restore-WinWardenRegistryState' { param($Action, $State, $UserRoot) throw 'simulated restore failure' } { Undo-WinWardenSession -SessionId $r.SessionId }
    Assert-True ($u.Failed -gt 0) 'failure not reported'
    Assert-Equal 'CompletedWithErrors' $u.Status 'undo status'
    Assert-True ('Test.Item' -in @($u.StillApplied)) 'item not listed as still in effect'
    Assert-True ('Test.Item' -notin @((Get-WinWardenSession -Id $r.SessionId).Meta.UndoneItems)) 'failed item was marked undone'
    Assert-True (@(Get-WinWardenUndoAllPlan | Where-Object { $_.Id -eq $r.SessionId }).Count -eq 1) 'session dropped from Undo all'
    $u2 = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 0 $u2.Failed 'retry failed'
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'A restored on retry'
    Assert-True ('Test.Item' -in @((Get-WinWardenSession -Id $r.SessionId).Meta.UndoneItems)) 'not marked undone after a good retry'
}
Test-Case 'a registry restore that does not stick is an error, not a silent pass' {
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    # Simulates a write the system refuses quietly: the read-back check must catch it.
    $u = Invoke-WithOverride 'Set-WinWardenRegistryValue' { param($ProviderPath, $Name, $Kind, $Value) } { Undo-WinWardenSession -SessionId $r.SessionId }
    Assert-True ($u.Failed -gt 0) 'unverified restore reported as success'
    Assert-Equal 1 ((Get-ItemProperty $testKey).A) 'value should still be the applied one'
    $null = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'restored on retry'
}
Test-Case 'registry state comparison is exact per kind' {
    $s = { param($k, $v) [pscustomobject]@{ ValueExists = $true; Kind = $k; Value = $v } }
    Assert-True (Test-WinWardenRegistryStateEqual (& $s 'DWord' 4294967295) (& $s 'DWord' ([uint32]4294967295))) 'DWord max'
    Assert-True (-not (Test-WinWardenRegistryStateEqual (& $s 'DWord' 1) (& $s 'DWord' 0))) 'DWord differs'
    Assert-True (-not (Test-WinWardenRegistryStateEqual (& $s 'String' 'On') (& $s 'String' 'on'))) 'string case'
    Assert-True (-not (Test-WinWardenRegistryStateEqual (& $s 'String' '1') (& $s 'DWord' 1))) 'kind differs'
    Assert-True (Test-WinWardenRegistryStateEqual ([pscustomobject]@{ ValueExists = $false }) ([pscustomobject]@{ ValueExists = $false; KeyExists = $true })) 'both absent'
    Assert-True (-not (Test-WinWardenRegistryStateEqual ([pscustomobject]@{ ValueExists = $false }) (& $s 'DWord' 0))) 'absent vs present'
}
Test-Case 'rollback that cannot restore is RollbackIncomplete and stays in Undo all' {
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $r = Invoke-WithOverride 'Restore-WinWardenRegistryState' { param($Action, $State, $UserRoot) throw 'simulated restore failure' } { Invoke-WinWardenApply -Id 'Test.Item', 'Test.Bad' -NoRestorePoint -RollbackOnError }
    Assert-Equal 'RollbackIncomplete' $r.Status 'status'
    Assert-True (@(Get-WinWardenUndoAllPlan | Where-Object { $_.Id -eq $r.SessionId }).Count -eq 1) 'hidden from Undo all'
    $null = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'restored by a later undo'
}
Test-Case 'elevated with another account: per-user changes go to the signed-in user''s hive' {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $saved = $script:WinWardenSignedInUser
    try {
        # Pretend the signed-in user is someone else; their hive is our own (loaded at HKEY_USERS\<sid>), so the
        # test can see where the engine writes without a second account.
        $script:WinWardenSignedInUser = [pscustomobject]@{ Sid = $me; UserName = 'someone'; Profile = $env:USERPROFILE; Local = $env:LOCALAPPDATA; Roaming = $env:APPDATA; Hkcu = "Registry::HKEY_USERS\$me"; Other = $true; Interactive = $true }
        $t = @(Get-WinWardenUserTargets -Target Current)
        Assert-Equal "HKEY_USERS\$me" $t[0].Root 'target root'
        Assert-Equal "Registry::HKEY_USERS\$me\Software\X" (Get-WinWardenUserRegistryPath -Path 'HKCU:\Software\X') 'user registry path'
        $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
        $roots = @((Get-WinWardenSession -Id $r.SessionId).Snapshot | Where-Object { $_.Type -eq 'Registry' } | ForEach-Object { $_.UserRoot } | Select-Object -Unique)
        Assert-Equal "HKEY_USERS\$me" ($roots -join ',') 'snapshot user root'
        Assert-Equal 1 ((Get-ItemProperty $testKey).A) 'applied in the user hive'
        $u = Undo-WinWardenSession -SessionId $r.SessionId
        Assert-Equal 0 $u.Failed 'undo failed'
        Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'restored'
    } finally { $script:WinWardenSignedInUser = $saved }
}
Test-Case 'no signed-in user (Remoting / Fleet): per-user items are skipped, never written to the admin hive' {
    $saved = $script:WinWardenSignedInUser
    try {
        $script:WinWardenSignedInUser = [pscustomobject]@{ Sid = 'S-1-5-18'; UserName = 'remote'; Hkcu = 'HKCU:'; Other = $false; Interactive = $false }
        $plan = New-WinWardenPlan -Id 'Test.Item'
        Assert-Equal 0 @($plan.Items).Count 'planned items'
        Assert-True (@($plan.Skipped | Where-Object { $_.Id -eq 'Test.Item' -and $_.Reason -match 'signed in' }).Count -eq 1) 'skip reason'
        $machine = [pscustomobject]@{ Type = 'Registry'; Path = 'HKLM:\SOFTWARE\WinWarden-Test'; Name = 'X'; Value = 1 }
        Assert-Equal 1 @(Get-WinWardenActionRoots -Action $machine -Targets (Get-WinWardenUserTargets -Target Current)).Count 'machine-wide action still runs'
    } finally { $script:WinWardenSignedInUser = $saved }
}
Test-Case 'registry undo removes exactly the keys the apply created' {
    New-Item "$testKey\Keep" -Force | Out-Null
    $a = [pscustomobject]@{ Type = 'Registry'; Path = "$testKey\Keep\New1\New2"; Name = 'V'; Value = 1 }
    $s = Get-WinWardenRegistryState -Action $a | ConvertTo-Json | ConvertFrom-Json
    Assert-Equal 2 $s.MissingDepth 'missing levels'
    Invoke-WinWardenRegistryApply -Action $a
    Restore-WinWardenRegistryState -Action $a -State $s
    Assert-True (-not (Test-Path "$testKey\Keep\New1")) 'created parent key left behind'
    Assert-True (Test-Path "$testKey\Keep") 'pre-existing key removed'
    Remove-Item "$testKey\Keep" -Recurse -Force
}
Test-Case 'REG_NONE and REG_BINARY values survive a snapshot and come back' {
    New-Item $testKey -Force | Out-Null
    New-ItemProperty $testKey -Name N -PropertyType None -Value ([byte[]](7, 8)) -Force | Out-Null
    New-ItemProperty $testKey -Name B -PropertyType Binary -Value ([byte[]](1, 2, 3)) -Force | Out-Null
    foreach ($n in 'N', 'B') {
        $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = $n; Value = 5 }
        $s = Get-WinWardenRegistryState -Action $a | ConvertTo-Json | ConvertFrom-Json
        Invoke-WinWardenRegistryApply -Action $a
        Restore-WinWardenRegistryState -Action $a -State $s
    }
    $k = Get-Item $testKey
    Assert-Equal 'None' $k.GetValueKind('N') 'N kind'; Assert-Equal '7,8' ($k.GetValue('N') -join ',') 'N data'
    Assert-Equal 'Binary' $k.GetValueKind('B') 'B kind'; Assert-Equal '1,2,3' ($k.GetValue('B') -join ',') 'B data'
}
Test-Case 'registry restore writes where the action points now, not the stale path in the snapshot' {
    New-Item $testKey -Force | Out-Null
    $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'R'; Value = 2 }
    $stale = [pscustomobject]@{ Path = 'Registry::HKEY_USERS\WinWarden_Gone\Software\X'; KeyExists = $true; ValueExists = $true; Kind = 'DWord'; Value = 4 }
    Restore-WinWardenRegistryState -Action $a -State $stale
    Assert-Equal 4 ((Get-ItemProperty $testKey).R) 'value restored at the action path'
}
Test-Case 'a Default marked Keep gives no fallback (never a weaker security value)' {
    $a = [pscustomobject]@{ Type = 'Registry'; Path = 'HKLM:\SYSTEM\X'; Name = 'Enabled'; Value = 1; Default = [pscustomobject]@{ Keep = $true } }
    Assert-True ($null -eq (Get-WinWardenRegistryDefaultState -Action $a)) 'Keep produced a default'
}
Test-Case 'catalog validation enforces Warnings and registry Defaults' {
    $reg = { param($d) $x = [pscustomobject]@{ Type = 'Registry'; Path = 'HKLM:\SOFTWARE\X'; Name = 'V'; Value = 1 }; if ($d) { $x | Add-Member -NotePropertyName Default -NotePropertyValue $d }; $x }
    $item = { param($w, $a) [pscustomobject]@{ Id = 'T.X'; Title = 't'; Description = 'd'; Kind = 'Tweak'; Risk = 'Safe'; Warnings = $w; Actions = @($a) } }
    # The validator returns its list with a leading comma: unroll it through the pipeline before counting.
    $check = { param($i) @(Test-WinWardenCatalogItem -Item $i | ForEach-Object { $_ }) }
    Assert-True (@(& $check (& $item @() (& $reg ([pscustomobject]@{ Value = 0 })))) -match 'Warnings').Count -eq 1 'missing Warnings accepted'
    Assert-True (@(& $check (& $item @('w') (& $reg $null))) -match 'needs a Default').Count -eq 1 'missing Default accepted'
    Assert-Equal 0 @(& $check (& $item @('w') (& $reg ([pscustomobject]@{ Value = 0 })))).Count 'Default Value 0 rejected'
    Assert-True (@(& $check (& $item @('w') (& $reg ([pscustomobject]@{ Value = 0; Delete = $true })))) -match 'exactly one').Count -eq 1 'two defaults accepted'
    $bad = & $item @('w') (& $reg ([pscustomobject]@{ Keep = $true })); $bad | Add-Member -NotePropertyName Requires -NotePropertyValue @('Pro')
    Assert-True (@(& $check $bad) -match 'unknown Requires').Count -eq 1 'unknown Requires accepted'
}
Test-Case 'enabling a feature records the dependencies it turned on, and undo turns them off' {
    $script:ff = [System.Collections.Generic.List[string]]@('A'); $script:fset = [System.Collections.Generic.List[string]]::new()
    $a = [pscustomobject]@{ Type = 'Feature'; FeatureName = 'Main'; State = 'Enabled' }
    Invoke-WithOverride 'Get-WinWardenEnabledFeatureNames' { @($script:ff) } {
        Invoke-WithOverride 'Get-WinWardenFeatureState' { param($Action) [pscustomobject]@{ Exists = $true; State = $(if ($Action.FeatureName -in $script:ff) { 'Enabled' } else { 'Disabled' }) } } {
            Invoke-WithOverride 'Set-WinWardenFeatureState' { param($Name, $State) $script:fset.Add("$Name=$State"); if ($State -eq 'Enabled') { $script:ff.Add($Name); $script:ff.Add('Dep') } else { [void]$script:ff.Remove($Name) } } {
                $before = Get-WinWardenFeatureState -Action $a
                Invoke-WinWardenFeatureApply -Action $a
                $done = Complete-WinWardenActionState -Action $a -State $before
                Assert-Equal 'Dep' (@($done.AddedFeatures) -join ',') 'added features recorded'
                Restore-WinWardenFeatureState -Action $a -State ($done | ConvertTo-Json | ConvertFrom-Json)
                Assert-True ('Dep' -notin $script:ff) 'dependency left enabled'
                Assert-True ('Main' -notin $script:ff) 'feature left enabled'
            }
        }
    }
}
Test-Case 'app removal that fails is an error, and its undo is reported as not reverted' {
    $script:threw = $false
    Invoke-WithOverride 'Get-WinWardenAppxInstalled' { param($Names) [pscustomobject]@{ Name = 'Fake.App'; PackageFullName = 'Fake.App_1'; NonRemovable = $false } } {
        Invoke-WithOverride 'Invoke-WinWardenAppx' { param($Script) throw 'access denied' } {
            try { Invoke-WinWardenAppxRemoveApply -Action ([pscustomobject]@{ Type = 'AppxRemove'; Packages = @('Fake.App') }) } catch { $script:threw = $true }
        }
    }
    Assert-True $script:threw 'failed removal reported as success'
    # The app is gone now (the query is replaced: without elevation Get-AppxPackage -AllUsers is refused).
    $res = Invoke-WithOverride 'Get-WinWardenAppxInstalled' { param($Names) @() } { Restore-WinWardenAppxRemoveState -Action ([pscustomobject]@{ Packages = @('Fake.App') }) -State ([pscustomobject]@{ Installed = @('Fake.App') }) }
    Assert-Equal 'NotReverted' $res 'undo result'
}
Test-Case 'Lockdown never blocks outbound traffic when an allow rule could not be created' {
    $script:blocked = $false
    Invoke-WithOverride 'New-WinWardenLockdownRule' { param($Program, $Service) throw 'rule failed' } {
        Invoke-WithOverride 'Set-NetFirewallProfile' { $script:blocked = $true } {
            Invoke-WithOverride 'Get-NetFirewallRule' { @() } {
                $threw = $false; try { Enable-WinWardenLockdown } catch { $threw = $true }
                Assert-True $threw 'no error reported'
            }
        }
    }
    Assert-True (-not $script:blocked) 'outbound traffic was blocked without allow rules'
}
Test-Case 'a risky repair does not run when its restore point fails' {
    $script:ran = $false
    $id = @($cat.Items | Where-Object { $_.Kind -eq 'Repair' -and $_.Risk -ne 'Safe' -and -not $_.NoRestorePoint -and $_.Handler -ne 'CreateRestorePoint' -and $_.Supported } | Select-Object -First 1)[0]
    Invoke-WithOverride 'New-WinWardenRestorePoint' { param($Description) $false } {
        Invoke-WithOverride 'Backup-WinWardenNetworkConfig' { 'backup' } {
            Invoke-WithOverride "Invoke-WinWardenRepair_$($id.Handler)" { param($Item, $Options) $script:ran = $true } {
                $r = Invoke-WinWardenRepair -Id $id.Id
                Assert-Equal 'Failed' $r.Status 'status'
                Assert-True ($r.Error -match 'restore point') 'reason'
            }
        }
    }
    Assert-True (-not $script:ran) "$($id.Id) ran without its restore point"
}
Test-Case 'per-user repairs refuse when nobody is signed in or another account runs them' {
    $saved = $script:WinWardenSignedInUser
    try {
        $script:WinWardenSignedInUser = [pscustomobject]@{ Sid = 'S-1-5-18'; UserName = 'svc'; Other = $false; Interactive = $false }
        $t = $false; try { Assert-WinWardenRepairUser } catch { $t = $true }; Assert-True $t 'session 0 accepted'
        $script:WinWardenSignedInUser = [pscustomobject]@{ Sid = 'S-1-5-21-1-2-3-1001'; UserName = 'someone'; Other = $true; Interactive = $true }
        $t = $false; try { Assert-WinWardenRepairUser -NoOtherAccount } catch { $t = $true }; Assert-True $t 'other account accepted'
        $t = $false; try { Get-WinWardenTaskUserId } catch { $t = $true }; Assert-True $t 'unknown SID gave a task user'
    } finally { $script:WinWardenSignedInUser = $saved }
}
Test-Case 'Fleet uses the target''s ProgramData and a config name that cannot replace the script' {
    $a = Get-WinWardenFleetArguments -Mode Apply -ConfigName 'fleet-config-WinWarden.ps1' -BinPath 'D:\PD\WinWarden\bin'
    Assert-True ($a -contains 'D:\PD\WinWarden\bin\WinWarden.ps1') 'script path'
    Assert-True ($a -contains 'D:\PD\WinWarden\bin\fleet-config-WinWarden.ps1') 'config path'
}
Test-Case 'Wi-Fi backups are encrypted on disk and decrypt back' {
    $d = Join-Path $env:WinWarden_DATA 'wifi'; New-Item -ItemType Directory $d -Force | Out-Null
    $xml = '<WLANProfile><name>T</name><keyMaterial>secret</keyMaterial></WLANProfile>'
    Set-Content -LiteralPath "$d\T.xml" -Value $xml -Encoding UTF8
    Protect-WinWardenWifiExport -Folder $d
    Assert-True (-not (Test-Path "$d\T.xml")) 'clear-text file left'
    Assert-True ([IO.File]::ReadAllText("$d\T.xml.dpapi") -notmatch 'secret') 'key readable on disk'
    $c = Unprotect-WinWardenWifiFile -Path "$d\T.xml.dpapi"
    Assert-True ((Get-Content -LiteralPath $c -Raw) -match 'secret') 'round-trip'
    Remove-Item $d -Recurse -Force
}
Test-Case 'the log follows the date in long runs' {
    $d = Join-Path $env:WinWarden_DATA 'logroll'; New-Item -ItemType Directory $d -Force | Out-Null
    $savedFile = $script:WinWardenLogFile; $savedDir = $script:WinWardenLogDir; $savedDay = $script:WinWardenLogDay
    try {
        Initialize-WinWardenLog -Directory $d | Out-Null
        $script:WinWardenLogDay = '19990101'; $script:WinWardenLogFile = Join-Path $d 'WinWarden-19990101.jsonl'
        Write-WinWardenLog -Message 'after midnight'
        Assert-True (Test-Path (Join-Path $d ('WinWarden-{0}.jsonl' -f (Get-Date).ToString('yyyyMMdd')))) 'record went to the old day'
    } finally { $script:WinWardenLogFile = $savedFile; $script:WinWardenLogDir = $savedDir; $script:WinWardenLogDay = $savedDay }
}
Test-Case 'every source file is loaded in the same order by the app, the tests and the Sandbox harness' {
    $rx = "'((?:Core|Actions|Modules|UI)\\[A-Za-z]+\.ps1)'"
    $app = @([regex]::Matches((Get-Content (Join-Path $src 'WinWarden.ps1') -Raw), $rx) | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notin 'UI\Tui.ps1', 'UI\Gui.ps1', 'UI\GuiInsight.ps1' })
    $test = @([regex]::Matches((Get-Content $PSCommandPath -TotalCount 22 | Out-String), $rx) | ForEach-Object { $_.Groups[1].Value })
    $sbox = @([regex]::Matches((Get-Content (Join-Path $PSScriptRoot 'Sandbox\Invoke-InSandbox.ps1') -Raw), $rx) | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    Assert-Equal ($app -join ',') ($test -join ',') 'tests'
    Assert-Equal ($app -join ',') ($sbox -join ',') 'Sandbox harness'
    $files = @(Get-ChildItem $src -Recurse -Filter *.ps1 | Where-Object { $_.Name -ne 'WinWarden.ps1' } | ForEach-Object { $_.FullName.Substring($src.Length + 1) })
    $notLoaded = @($files | Where-Object { $_ -notin $app -and $_ -notin 'UI\Tui.ps1', 'UI\Gui.ps1', 'UI\GuiInsight.ps1' })
    Assert-Equal '' ($notLoaded -join ',') 'source files nobody loads'
}
Test-Case 'config export / import round-trip' {
    $file = Join-Path $env:WinWarden_DATA 'cfg.json'
    Export-WinWardenConfig -Id 'Privacy.AdvertisingId', 'Ads.BingSearch' -Path $file
    $c = Import-WinWardenConfig -Path $file
    Assert-Equal 2 @($c.Items).Count 'items'
}
Test-Case 'HTML report escapes content' {
    $h = ConvertTo-WinWardenHtml -Title '<x>' -Sections @(@{ Title = 'T'; Rows = @([pscustomobject]@{ A = '<script>' }) })
    Assert-True ($h -notmatch '<script>') 'unescaped content'
}
Test-Case 'Appx helpers never query with an empty name' { Assert-Equal 0 @(Get-WinWardenAppxInstalled -Names @('', ' ', '*')).Count 'results' }

Write-Host "`nv2: policy files, ad-hoc changes, drift, undo-all, managers" -ForegroundColor Cyan
Test-Case 'Registry.pol write/read round-trip' {
    Initialize-WinWardenPolicyType
    $pol = Join-Path $env:WinWarden_DATA 'test.pol'
    $e1 = New-Object WinWarden.PolEntry; $e1.Key = 'Software\Policies\Test'; $e1.ValueName = 'A'; $e1.Type = 4; $e1.Data = ConvertTo-WinWardenPolData -Kind DWord -Value 1
    $e2 = New-Object WinWarden.PolEntry; $e2.Key = 'Software\Policies\Test'; $e2.ValueName = 'S'; $e2.Type = 1; $e2.Data = ConvertTo-WinWardenPolData -Kind String -Value 'hello'
    [WinWarden.PolFile]::Write($pol, [WinWarden.PolEntry[]]@($e1, $e2))
    $back = [WinWarden.PolFile]::Read($pol)
    Assert-Equal 2 $back.Count 'entries'
    Assert-Equal 1 ([BitConverter]::ToUInt32($back[0].Data, 0)) 'DWord data'
    Assert-Equal 'hello' ([Text.Encoding]::Unicode.GetString($back[1].Data).TrimEnd([char]0)) 'string data'
    Assert-Equal 'PReg' ([Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($pol), 0, 4)) 'signature'
}
Test-Case 'ad-hoc change is a normal undoable session' {
    New-ItemProperty $testKey -Name Adhoc -PropertyType DWord -Value 3 -Force | Out-Null
    $r = Invoke-WinWardenAdhoc -Id 'Custom.Test' -Title 'Adhoc test' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Adhoc'; Value = 8 })
    Assert-Equal 8 ((Get-ItemProperty $testKey).Adhoc) 'applied'
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
    Assert-Equal 3 ((Get-ItemProperty $testKey).Adhoc) 'restored'
}
Test-Case 'File action restores previous content byte for byte' {
    $file = Join-Path $env:WinWarden_DATA 'hosts-copy.txt'
    [IO.File]::WriteAllText($file, "127.0.0.1 a.test`r`n")
    $r = Invoke-WinWardenAdhoc -Id 'Custom.File' -Title 'File test' -Actions @([pscustomobject]@{ Type = 'File'; Path = $file; Content = "0.0.0.0 b.test`n" })
    Assert-True ((Get-Content $file -Raw) -match 'b\.test') 'new content'
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
    Assert-Equal "127.0.0.1 a.test`r`n" ([IO.File]::ReadAllText($file)) 'original content'
}
Test-Case 'drift detection finds a reverted tweak' {
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $r = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    Assert-Equal 0 @(Get-WinWardenDrift | Where-Object { $_.Id -eq 'Test.Item' }).Count 'no drift right after apply'
    Set-ItemProperty $testKey -Name A -Value 9          # simulate Windows Update resetting the value
    Assert-Equal 1 @(Get-WinWardenDrift | Where-Object { $_.Id -eq 'Test.Item' }).Count 'drift detected'
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
}
Test-Case 'undo-all restores the state from before the first session' {
    New-ItemProperty $testKey -Name A -PropertyType DWord -Value 9 -Force | Out-Null
    $null = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    $null = Invoke-WinWardenAdhoc -Id 'Custom.Test2' -Title 'second' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'A'; Value = 77 })
    Assert-Equal 77 ((Get-ItemProperty $testKey).A) 'after both sessions'
    $res = @(Undo-WinWardenAll)
    Assert-True ($res.Count -ge 2) "expected 2+ undone sessions, got $($res.Count)"
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'original value'
    Assert-Equal 0 @(Get-WinWardenUndoAllPlan).Count 'nothing left to undo'
}
Test-Case 'context-menu verb hide is reversible' {
    $verbKey = "$testKey\shell\Foo"; New-Item $verbKey -Force | Out-Null
    $r = Set-WinWardenContextMenuEntry -Entry ([pscustomobject]@{ Type = 'Verb'; Name = 'Foo'; RegPath = $verbKey }) -Hidden $true
    Assert-True ($null -ne (Get-ItemProperty $verbKey).PSObject.Properties['LegacyDisable']) 'LegacyDisable set'
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
    Assert-True ($null -eq (Get-ItemProperty $verbKey).PSObject.Properties['LegacyDisable']) 'LegacyDisable removed'
}
Test-Case 'critical services cannot be disabled' {
    $failed = $false
    try { Set-WinWardenServiceStartupManaged -Name 'RpcSs' -StartupType Disabled | Out-Null } catch { $failed = $_.Exception.Message -match 'critical' }
    Assert-True $failed 'RpcSs must be refused'
}
Test-Case 'hosts validation and blocklist markers' {
    Assert-Equal 0 @(Test-WinWardenHostsText -Text "# comment`n127.0.0.1 localhost`n0.0.0.0 ads.example.com").Count 'valid text'
    Assert-True (@(Test-WinWardenHostsText -Text "not-an-ip example.com").Count -eq 1) 'invalid IP flagged'
    $t = "127.0.0.1 a`r`n$($script:WinWardenBlockBegin)`r`n0.0.0.0 x.test`r`n$($script:WinWardenBlockEnd)`r`n"
    Assert-True ((Remove-WinWardenHostsBlocklist -Text $t) -notmatch 'x\.test') 'blocklist removed'
}
Test-Case 'score history is recorded on full audits' {
    $null = Invoke-WinWardenAudit
    Assert-True (@(Get-WinWardenScoreHistory).Count -ge 1) 'no score point'
}
Write-Host "`nPrivacy monitor" -ForegroundColor Cyan
Test-Case 'tracker list classifies hosts by suffix, not substring' {
    Assert-Equal 'Telemetry' (Get-WinWardenTrackerMatch -HostName 'v10.events.data.microsoft.com').Category 'telemetry host'
    Assert-Equal 'Ads' (Get-WinWardenTrackerMatch -HostName 'securepubads.g.doubleclick.net.').Category 'ads host'
    Assert-True ($null -eq (Get-WinWardenTrackerMatch -HostName 'notdoubleclick.net')) 'substring must not match'
    Assert-True ($null -eq (Get-WinWardenTrackerMatch -HostName 'www.example.org')) 'unknown host matched'
}
Test-Case 'private addresses are recognised' {
    foreach ($a in '10.1.2.3', '192.168.0.5', '172.20.1.1', '127.0.0.1', '::1', 'fe80::1') { Assert-True (Test-WinWardenPrivateAddress $a) "$a not private" }
    foreach ($a in '8.8.8.8', '172.32.0.1', '2606:4700::1111') { Assert-True (-not (Test-WinWardenPrivateAddress $a)) "$a treated as private" }
}
Test-Case 'monitor state counts repeat connections and returns only new rows' {
    $st = @{}
    $s = [pscustomobject]@{ Process = 'demo'; PID = 1; Path = 'C:\demo.exe'; Remote = '203.0.113.9'; Port = 443; Host = 'x.doubleclick.net'; Category = 'Ads'; Owner = 'Google' }
    Assert-Equal 1 @(Update-WinWardenMonitorState -State $st -Sample @($s)).Count 'new rows (1st)'
    Assert-Equal 0 @(Update-WinWardenMonitorState -State $st -Sample @($s)).Count 'new rows (2nd)'
    Assert-Equal 2 $st['demo|x.doubleclick.net|443'].Hits 'hits'
}
Test-Case 'a live connection sample can be taken' { $null = @(Get-WinWardenConnectionSample -NoReverse) }

Write-Host "`nSecurity audit" -ForegroundColor Cyan
Test-Case 'every check returns a valid status and fixes point to real items' {
    $a = Invoke-WinWardenSecurityAudit
    Assert-True ($a.Checks.Count -ge 25) "only $($a.Checks.Count) checks"
    Assert-True ($a.Score -ge 0 -and $a.Score -le 100) "score $($a.Score)"
    foreach ($c in $a.Checks) {
        Assert-True ($c.Status -in 'Pass', 'Fail', 'Unknown') "$($c.Id): status '$($c.Status)'"
        Assert-True ($c.Severity -in 'High', 'Medium', 'Low') "$($c.Id): severity '$($c.Severity)'"
        if ($c.Fix) { Assert-True $cat.ById.ContainsKey($c.Fix) "$($c.Id): unknown fix $($c.Fix)" }
    }
    Assert-Equal $a.Checks.Count ($a.Passed + $a.Failed + $a.Unknown) 'status totals'
}

Write-Host "`nCleaner and shredder" -ForegroundColor Cyan
$tmpClean = Join-Path $env:WinWarden_DATA 'clean-test'
Test-Case 'clean targets have unique ids and unknown ids are rejected' {
    $ids = @(Get-WinWardenCleanTargets | ForEach-Object { $_.Id })
    Assert-Equal $ids.Count @($ids | Select-Object -Unique).Count 'unique ids'
    $threw = $false; try { Invoke-WinWardenClean -Id 'No.Such.Target' -DryRun } catch { $threw = $true }
    Assert-True $threw 'unknown target accepted'
}
Test-Case 'measure then clear empties a folder but keeps it' {
    New-Item -ItemType Directory -Path (Join-Path $tmpClean 'sub') -Force | Out-Null
    foreach ($n in 'a.tmp', 'b.tmp', 'sub\c.tmp') { [IO.File]::WriteAllBytes((Join-Path $tmpClean $n), (New-Object byte[] 2048)) }
    $t = [pscustomobject]@{ Id = 'Test.Folder'; Group = 'Test'; Name = 'Test folder'; Process = $null; Paths = { @($tmpClean) }.GetNewClosure(); Registry = $null; Custom = $null; Note = '' }
    $m = Measure-WinWardenCleanTarget -Target $t
    Assert-Equal 3 $m.Items 'items measured'
    $r = Clear-WinWardenPaths -Paths @($tmpClean)
    Assert-Equal 3 $r.Removed 'removed'
    Assert-True (Test-Path $tmpClean) 'folder itself was deleted'
    Assert-Equal 0 @(Get-ChildItem $tmpClean -Recurse -File).Count 'files left'
}
Test-Case 'shredder refuses system and profile roots' {
    foreach ($p in "$env:SystemDrive\", $env:SystemRoot, $env:USERPROFILE, $env:ProgramFiles) { Assert-True (-not (Test-WinWardenShredAllowed -Path $p)) "allowed: $p" }
    Assert-True (Test-WinWardenShredAllowed -Path (Join-Path $env:TEMP 'x.txt')) 'temp file refused'
}
Test-Case 'shredder overwrites and deletes a file' {
    $f = Join-Path $env:WinWarden_DATA 'secret.txt'; Set-Content $f ('top secret ' * 500)
    $r = Remove-WinWardenSecureFile -Path $f -Passes 2
    Assert-Equal 1 $r.Shredded 'shredded'
    Assert-True (-not (Test-Path $f)) 'file still exists'
    Assert-Equal 0 @(Get-ChildItem $env:WinWarden_DATA -Filter '*.tmp' -File).Count 'renamed leftovers'
}

Write-Host "`nUpdate, fleet, benchmark" -ForegroundColor Cyan
Test-Case 'version comparison' {
    Assert-Equal -1 (Compare-WinWardenVersion -A '1.1.0' -B 'v1.2.0') '1.1.0 < 1.2.0'
    Assert-Equal 0 (Compare-WinWardenVersion -A 'v1.1.0' -B '1.1.0') 'equal'
    Assert-Equal 1 (Compare-WinWardenVersion -A '1.10.0' -B '1.9.3') '1.10 > 1.9'
}
Test-Case 'update package must match its SHA-256 and be a WinWarden build' {
    $d = Join-Path $env:WinWarden_DATA 'upd'; New-Item -ItemType Directory $d -Force | Out-Null
    $ps1 = Join-Path $d 'WinWarden.ps1'
    Set-Content $ps1 "`$script:WinWardenCatalogHashExpected = 'X'`n'ok'"
    Set-Content (Join-Path $d 'SHA256SUMS.txt') "$((Get-FileHash $ps1 -Algorithm SHA256).Hash)  WinWarden.ps1"
    $null = Test-WinWardenUpdatePackage -Folder $d
    Add-Content $ps1 "'tampered'"
    $threw = $false; try { Test-WinWardenUpdatePackage -Folder $d } catch { $threw = $_.Exception.Message -match 'mismatch' }
    Assert-True $threw 'tampered package accepted'
}
Test-Case 'fleet builds the right remote command line' {
    $a = Get-WinWardenFleetArguments -Mode Audit
    Assert-True (($a -contains '-Audit') -and ($a -contains '-Json') -and ($a -contains '-Silent')) 'audit args'
    $a = Get-WinWardenFleetArguments -Mode Apply -ConfigName 'office.json'
    Assert-True (($a -contains 'C:\ProgramData\WinWarden\bin\office.json') -and ($a -notcontains '-AcceptRisk')) 'apply args'
    Assert-True ((Get-WinWardenFleetArguments -Mode Apply -ConfigName 'x.json' -AcceptRisk) -contains '-AcceptRisk') 'accept risk'
    $threw = $false; try { Get-WinWardenFleetArguments -Mode DryRun } catch { $threw = $true }
    Assert-True $threw 'dry run without config accepted'
}
Test-Case 'benchmark measures, saves and compares' {
    $m = Measure-WinWardenPerformance -Label 'Test' -SampleSeconds 2
    Assert-True ($m.Metrics.Processes -gt 0 -and $m.Metrics.MemoryUsedMB -gt 0) 'empty metrics'
    Assert-True (@(Get-WinWardenBenchmarks | Where-Object Id -eq $m.Id).Count -eq 1) 'not saved'
    $after = [pscustomobject]@{ Metrics = [pscustomobject]@{ Processes = $m.Metrics.Processes - 10; DiskFreeGB = $m.Metrics.DiskFreeGB - 1 } }
    $rows = @(Compare-WinWardenBenchmark -Before $m -After $after)
    Assert-Equal 'True' ($rows | Where-Object Key -eq 'Processes').Better 'fewer processes is better'
    Assert-Equal 'False' ($rows | Where-Object Key -eq 'DiskFreeGB').Better 'less free space is worse'
}

Write-Host "`nFirewall center" -ForegroundColor Cyan
Test-Case 'lockdown keeps core networking services but not svchost as a whole' {
    $l = @(Get-WinWardenLockdownAllowList)
    Assert-True ($l -notcontains "$env:SystemRoot\System32\svchost.exe") 'svchost allowed wholesale (DiagTrack would get out)'
    foreach ($s in 'Dnscache', 'Dhcp', 'NlaSvc', 'wuauserv') { Assert-True ($script:WinWardenLockdownServices -contains $s) "$s missing" }
    Assert-True ($script:WinWardenLockdownServices -notcontains 'DiagTrack') 'telemetry service allowed'
}
if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Test-Case 'FirewallRuleState toggle is undoable' {
        $n = 'WinWarden-Test-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        New-NetFirewallRule -Name $n -DisplayName $n -Direction Outbound -Action Block -Program 'C:\nonexistent\x.exe' -Enabled False | Out-Null
        try {
            $r = Set-WinWardenFirewallRuleEnabled -Name $n -Enabled $true
            Assert-Equal 'True' (Get-NetFirewallRule -Name $n).Enabled 'enabled'
            Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
            Assert-Equal 'False' (Get-NetFirewallRule -Name $n).Enabled 'restored'
        } finally { Remove-NetFirewallRule -Name $n -ErrorAction SilentlyContinue }
    }
} else { Write-Host '  SKIP  FirewallRuleState toggle (needs administrator)' -ForegroundColor DarkGray }
Write-Host "`n1.1.1: review fixes (negative tests)" -ForegroundColor Cyan
$execItem = [pscustomobject]@{ Id = 'Test.Exec'; Title = 'Exec test'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
    Actions = @([pscustomobject]@{ Type = 'Exec'; Label = 'exec test'
            Apply = "Set-ItemProperty -Path '$testKey' -Name E -Value 1 -Type DWord"
            Capture = "(Get-ItemProperty -Path '$testKey' -ErrorAction SilentlyContinue).E"
            Revert = "if (`$null -eq `$Captured) { Remove-ItemProperty -Path '$testKey' -Name E -ErrorAction SilentlyContinue } else { Set-ItemProperty -Path '$testKey' -Name E -Value `$Captured -Type DWord }"
            Test = "(Get-ItemProperty -Path '$testKey' -ErrorAction SilentlyContinue).E -eq 1" }) }
$cat.ById['Test.Exec'] = $execItem
Test-Case 'snapshots hold no Exec code, and code planted in a snapshot is never run' {
    New-Item $testKey -Force | Out-Null
    Set-ItemProperty $testKey -Name E -Value 5 -Type DWord
    $r = Invoke-WinWardenApply -Id 'Test.Exec' -NoRestorePoint
    $snapFile = Join-Path (Get-WinWardenSession -Id $r.SessionId).Dir 'snapshot.json'
    $raw = [IO.File]::ReadAllText($snapFile)
    Assert-True ($raw -notmatch 'Set-ItemProperty|Remove-ItemProperty') 'code stored in snapshot.json'
    $snap = @(Read-WinWardenJson -Path $snapFile)
    Assert-Equal 5 $snap[0].State.Captured 'captured previous value'
    # Plant code the way an attacker would, then undo: only the catalog's Revert may run.
    $snap[0].Action | Add-Member -NotePropertyName Revert -NotePropertyValue "Set-ItemProperty -Path '$testKey' -Name Planted -Value 1" -Force
    Save-WinWardenJson -InputObject $snap -Path $snapFile -Depth 15
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
    Assert-True ($null -eq (Get-ItemProperty $testKey).Planted) 'code from the snapshot was executed'
    Assert-Equal 5 ((Get-ItemProperty $testKey).E) 'previous value (Capture) not restored'
}
Test-Case 'a failed Exec step is not reverted on undo' {
    $bad = [pscustomobject]@{ Id = 'Test.ExecFail'; Title = 'x'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Exec'; Apply = 'throw "boom"'; Revert = "Set-ItemProperty -Path '$testKey' -Name RevertRan -Value 1"; Test = '$false' }) }
    $cat.ById['Test.ExecFail'] = $bad
    $r = Invoke-WinWardenApply -Id 'Test.ExecFail' -NoRestorePoint
    Assert-True (@((Get-WinWardenSession -Id $r.SessionId).Snapshot)[0].Failed) 'failed step not marked'
    Undo-WinWardenSession -SessionId $r.SessionId | Out-Null
    Assert-True ($null -eq (Get-ItemProperty $testKey).RevertRan) 'Revert ran for a change that never happened'
}
Test-Case 'Exec with an unknown previous state is left alone (not reverted)' {
    $unk = [pscustomobject]@{ Type = 'Exec'; Apply = '1'; Revert = "Set-ItemProperty -Path '$testKey' -Name Guess -Value 1"; Test = 'throw "cannot read"' }
    $res = @(Restore-WinWardenExecState -Action $unk -State ([pscustomobject]@{ Applied = $null }))
    Assert-True ($res -contains 'NotReverted') 'not reported as NotReverted'
    Assert-True ($null -eq (Get-ItemProperty $testKey).Guess) 'Revert ran on a guess'
}
Test-Case 'ad-hoc changes cannot carry code' {
    $threw = $false
    try { Invoke-WinWardenAdhoc -Id 'Custom.Code' -Title 'x' -Actions @([pscustomobject]@{ Type = 'Exec'; Apply = '1'; Revert = '1' }) } catch { $threw = $true }
    Assert-True $threw 'Exec accepted in an ad-hoc change'
}
Test-Case 'undoing an older session that newer ones touched needs -Force' {
    Set-ItemProperty $testKey -Name K -Value 1 -Type DWord
    $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'K'; Value = 2 }
    $old = Invoke-WinWardenAdhoc -Id 'Custom.K1' -Title 'k1' -Actions @($a)
    Start-Sleep -Milliseconds 20
    $new = Invoke-WinWardenAdhoc -Id 'Custom.K2' -Title 'k2' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'K'; Value = 3 })
    Assert-Equal $new.SessionId (@(Get-WinWardenUndoConflicts -SessionId $old.SessionId)[0].SessionId) 'conflict not found'
    $threw = $false; try { Undo-WinWardenSession -SessionId $old.SessionId | Out-Null } catch { $threw = $true }
    Assert-True $threw 'older session undone over a newer one without -Force'
    Assert-Equal 3 ((Get-ItemProperty $testKey).K) 'value changed by the refused undo'
    Undo-WinWardenAll | Out-Null
    Assert-Equal 1 ((Get-ItemProperty $testKey).K) 'undo all (newest first) did not restore the original'
}
Test-Case 'failed items are not counted as active (drift / re-apply)' {
    $null = Invoke-WinWardenApply -Id 'Test.ExecFail' -NoRestorePoint
    Assert-True ('Test.ExecFail' -notin @(Get-WinWardenActiveItems)) 'failed item reported active'
}
Test-Case 'session ids cannot point outside the sessions folder' {
    $threw = $false; try { Get-WinWardenSession -Id '..\..\Windows' | Out-Null } catch { $threw = $true }
    Assert-True $threw 'path accepted as a session id'
}

Test-Case 'shredder resolves relative paths like PowerShell does (not the process folder)' {
    $old = [Environment]::CurrentDirectory
    Push-Location $env:SystemRoot
    try {
        [Environment]::CurrentDirectory = $env:TEMP
        Assert-True (-not (Test-WinWardenShredAllowed -Path 'System32')) 'relative System32 allowed'
        Assert-Equal (Join-Path $env:SystemRoot 'System32') (Resolve-WinWardenShredPath -Path 'System32') 'resolved path'
    } finally { Pop-Location; [Environment]::CurrentDirectory = $old }
}
Test-Case 'shredder refuses shared folders, other profiles and links' {
    $users = Split-Path -Parent $env:USERPROFILE
    foreach ($p in (Join-Path $users 'Public'), (Join-Path $users 'Public\Documents\x.txt'), (Join-Path $users 'Default'), (Join-Path $env:ProgramData 'Microsoft\Crypto'), (Join-Path $env:USERPROFILE 'Documents'), 'HKLM:\SOFTWARE') {
        Assert-True (-not (Test-WinWardenShredAllowed -Path $p)) "allowed: $p"
    }
    $j = Join-Path $env:WinWarden_DATA 'junction'
    New-Item -ItemType Junction -Path $j -Target $env:SystemRoot | Out-Null
    try {
        Assert-True (-not (Test-WinWardenShredAllowed -Path $j)) 'junction allowed'
        Assert-True (-not (Test-WinWardenShredAllowed -Path (Join-Path $j 'System32\x.dll'))) 'path through a junction allowed'
    } finally { [IO.Directory]::Delete($j, $false) }
}
Test-Case 'shredding a folder never follows a junction inside it' {
    $d = Join-Path $env:WinWarden_DATA 'shred-dir'; $victim = Join-Path $env:WinWarden_DATA 'victim'
    New-Item -ItemType Directory -Path $d, $victim -Force | Out-Null
    Set-Content (Join-Path $victim 'keep.txt') 'keep'; Set-Content (Join-Path $d 'a.txt') 'secret'
    New-Item -ItemType Junction -Path (Join-Path $d 'link') -Target $victim | Out-Null
    $r = Remove-WinWardenSecureFile -Path $d
    Assert-Equal 1 $r.Shredded 'files shredded'
    Assert-True (-not (Test-Path $d)) 'folder left behind'
    Assert-True (Test-Path (Join-Path $victim 'keep.txt')) 'file behind the junction was destroyed'
}
Test-Case "cleaner targets work with an apostrophe in the profile path" {
    $u = [pscustomobject]@{ Local = "C:\Users\O'Brien\AppData\Local"; Roaming = "C:\Users\O'Brien\AppData\Roaming"; Hkcu = 'HKCU:' }
    $t = @(Get-WinWardenCleanTargets -User $u)
    Assert-True ($t.Count -ge 20) 'targets missing'
    $jl = @(Get-WinWardenTargetPaths -Target ($t | Where-Object Id -eq 'Win.JumpLists'))
    Assert-Equal "C:\Users\O'Brien\AppData\Roaming\Microsoft\Windows\Recent\AutomaticDestinations" $jl[0] 'path'
}
Test-Case 'a damaged settings.json is kept aside, not overwritten' {
    $f = Join-Path (Get-WinWardenDataPath) 'settings.json'
    [IO.File]::WriteAllText($f, '{ "LockdownAllow": [ "C:\\a.exe" ')
    Set-WinWardenSetting -Name 'X' -Value 1
    $kept = @(Get-ChildItem (Get-WinWardenDataPath) -Filter 'settings.corrupt-*.json')
    Assert-True ($kept.Count -ge 1) 'damaged file was not kept'
    Assert-True ([IO.File]::ReadAllText($kept[0].FullName) -match 'LockdownAllow') 'kept file content'
    Remove-Item $f, $kept.FullName -Force
}
Test-Case 'gpt.ini keeps the extensions and lines of other tools' {
    $script:WinWardenGptIniPath = Join-Path $env:WinWarden_DATA 'gpt.ini'
    try {
        Set-Content $script:WinWardenGptIniPath @('[General]', 'displayName=Local', 'gPCMachineExtensionNames=[{827D319E-6EAC-11D2-A4EA-00C04F79F83A}{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}]', 'Version=65537') -Encoding ASCII
        Update-WinWardenGptIni -Machine $true -User $false
        $t = Get-Content $script:WinWardenGptIniPath
        Assert-True ($t -contains 'displayName=Local') 'other line dropped'
        $m = ($t | Where-Object { $_ -like 'gPCMachineExtensionNames=*' })
        Assert-Equal 'gPCMachineExtensionNames=[{35378EAC-683F-11D2-A89A-00C04FBBCFA2}{D02B1F72-3407-48AE-BA88-E8213C6761F1}][{827D319E-6EAC-11D2-A4EA-00C04F79F83A}{803E14A0-B4FB-11D0-A0D0-00A0C90F574B}]' $m 'merged list'
        Assert-True ($t -contains 'Version=65538') 'machine version not bumped'
    } finally { $script:WinWardenGptIniPath = $null }
}
Test-Case 'versions with a pre-release suffix compare' {
    Assert-Equal -1 (Compare-WinWardenVersion -A '1.1.1' -B 'v1.2.0-beta.1') 'pre-release newer'
    # A pre-release is older than its release, so a beta user is offered the final version.
    Assert-Equal -1 (Compare-WinWardenVersion -A 'v1.2.0-rc1' -B '1.2.0') 'pre-release before release'
    Assert-Equal 1 (Compare-WinWardenVersion -A '1.2.0' -B 'v1.2.0-rc1') 'release after pre-release'
    Assert-Equal 0 (Compare-WinWardenVersion -A 'v1.2.0' -B '1.2.0') 'same version'
    Assert-Equal -1 (Compare-WinWardenVersion -A '1.2.0-beta.1' -B '1.2.0-beta.2') 'two pre-releases'
}
Test-Case 'update hash list matches exact file names, and the launcher is verified too' {
    $d = Join-Path $env:WinWarden_DATA 'upd2'; New-Item -ItemType Directory $d -Force | Out-Null
    $ps1 = Join-Path $d 'WinWarden.ps1'; $cmd = Join-Path $d 'WinWarden.cmd'
    Set-Content $ps1 "`$script:WinWardenCatalogHashExpected = 'X'"; Set-Content $cmd '@echo off'
    $h = (Get-FileHash $ps1 -Algorithm SHA256).Hash
    Set-Content (Join-Path $d 'SHA256SUMS.txt') @("$h  WinWarden.ps1.bak", "$('0' * 64)  WinWarden.ps1")
    $threw = $false; try { Test-WinWardenUpdatePackage -Folder $d } catch { $threw = $true }
    Assert-True $threw 'hash of WinWarden.ps1.bak accepted for WinWarden.ps1'
    Set-Content (Join-Path $d 'SHA256SUMS.txt') @("$h  WinWarden.ps1", "$('0' * 64)  WinWarden.cmd")
    $threw = $false; try { Test-WinWardenUpdatePackage -Folder $d } catch { $threw = $_.Exception.Message -match 'WinWarden.cmd' }
    Assert-True $threw 'tampered WinWarden.cmd accepted'
}
Test-Case 'list arguments survive commas in paths and the elevated relaunch' {
    Assert-Equal 'a|b' ((Split-WinWardenListArg -Values 'a|b') -join '|') 'pipe list'
    Assert-Equal 'x|y' ((Split-WinWardenListArg -Values 'x,y') -join '|') 'comma list'
    $f = Join-Path $env:WinWarden_DATA 'a,b.txt'; Set-Content $f 'x'
    Assert-Equal $f ((Split-WinWardenListArg -Values $f -Paths) -join '|') 'existing path split at its comma'
}
Test-Case 'suspicious-command check uses whole words' {
    Assert-True ('"C:\Program Files\Internet Explorer\iexplore.exe"' -notmatch $script:WinWardenSuspiciousCommand) 'iexplore flagged'
    Assert-True ('powershell -enc AAAA' -match $script:WinWardenSuspiciousCommand) '-enc not flagged'
    Assert-True ('powershell -c "iex (irm x)"' -match $script:WinWardenSuspiciousCommand) 'iex not flagged'
}
Test-Case 'hosts blocklist: block-only lines, protected hosts kept, no duplicates' {
    $lines = @('127.0.0.1 localhost', '1.2.3.4 evil-redirect.test', '0.0.0.0 ads.test', '0.0.0.0 ads.test', '0.0.0.0 download.windowsupdate.com', '0.0.0.0 mine.test')
    $lines += 1..150 | ForEach-Object { "0.0.0.0 t$_.test" }
    $r = Get-WinWardenHostsBlocklist -CurrentText "127.0.0.1 mine.test`r`n" -Content ($lines -join "`n")
    Assert-True ($r.Text -notmatch 'evil-redirect') 'redirect line taken over'
    Assert-True ($r.Text -notmatch '0\.0\.0\.0 download\.windowsupdate\.com') 'Windows Update blocked'
    Assert-Equal 1 ([regex]::Matches($r.Text, '0\.0\.0\.0 ads\.test').Count) 'duplicate kept'
    Assert-True ($r.Text -notmatch '0\.0\.0\.0 mine\.test') "user's own entry overridden"
    Assert-Equal 1 $r.Protected 'protected count'
}
Test-Case 'Wi-Fi profile list never fails (XML export, any language)' { $null = @(Get-WinWardenWifiProfiles) }
Test-Case 'items that would disrupt a managed PC are skipped there' {
    $saved = $script:WinWardenEnvironment
    try {
        $script:WinWardenEnvironment = [pscustomobject]@{ PartOfDomain = $true; Domain = 'corp.test'; EntraJoined = $false; MdmEnrolled = $false; Managed = $true; Reason = 'domain corp.test' }
        foreach ($id in 'Net.Dns.Quad9', 'Net.Dns.Cloudflare', 'Security.RemoteAssistance') { Assert-True ($null -ne (Test-WinWardenBuildSupported -Item $cat.ById[$id])) "$id offered on a domain PC" }
        $script:WinWardenEnvironment = [pscustomobject]@{ PartOfDomain = $false; EntraJoined = $false; MdmEnrolled = $false; Managed = $false; Reason = '' }
        Assert-True ($null -eq (Test-WinWardenBuildSupported -Item $cat.ById['Net.Dns.Quad9'])) 'DNS refused on a personal PC'
    } finally { $script:WinWardenEnvironment = $saved }
}
Test-Case 'the security audit never proposes switching Remote Desktop off' {
    $rdp = (Get-WinWardenSecurityChecks | Where-Object { $_.Id -eq 'RDP' })
    Assert-Equal 'Security.RdpNla' $rdp.Fix 'RDP fix'
    Assert-True (-not $cat.ById['Security.RemoteAssistance'].Recommended) 'Remote Assistance removal still recommended'
}
Test-Case 'firewall rule preview shows the real action' { Assert-Equal 'present (allow)' (Get-WinWardenFirewallRuleDescription -Action ([pscustomobject]@{ Name = 'x'; Action = 'Allow' })).New 'allow rule' }
Test-Case 'test data folder is used and not locked down' {
    Assert-Equal $env:WinWarden_DATA (Get-WinWardenDataRoot) 'data root'
    Assert-True (Test-WinWardenSessionTrusted -Dir $env:WinWarden_DATA) 'test sessions rejected'
}
Test-Case 'a folder that inherits permissions is not considered locked' { Assert-True (-not (Test-WinWardenFolderLocked -Path $env:WinWarden_DATA)) 'temp folder reported locked' }

Write-Host "`n1.1.2" -ForegroundColor Cyan
Test-Case 'Lockdown preview lists detected VPN/chat apps without changing the catalog item' {
    $orig = @($cat.ById['Net.OutboundLockdown'].Warnings).Count
    function Get-WinWardenLockdownImpact { 'TEST: VPN found' }
    try {
        $plan = New-WinWardenPlan -Id 'Net.OutboundLockdown'
        $risky = @($plan.Risky | Where-Object Id -eq 'Net.OutboundLockdown')[0]
        Assert-True (@($risky.Warnings) -contains 'TEST: VPN found') 'detected app not in the warnings to acknowledge'
        Assert-Equal $orig @($cat.ById['Net.OutboundLockdown'].Warnings).Count 'catalog item was modified'
    } finally { Remove-Item Function:\Get-WinWardenLockdownImpact }
    $null = @(Get-WinWardenLockdownImpact)   # the real detection runs without error
}
Test-Case 'network backups: listed newest first, chosen by exact name only' {
    $root = Get-WinWardenDataPath -Child Backups
    foreach ($n in 'Network-20260101-100000', 'Network-20261203-090000', 'Network-bad') {
        $d = Join-Path $root $n; New-Item -ItemType Directory $d -Force | Out-Null
        Save-WinWardenJson -InputObject @{ Created = 'x'; Adapters = @(); AllUserWifiProfiles = @('Home') } -Path (Join-Path $d 'network.json')
    }
    $l = @(Get-WinWardenNetworkBackups)
    Assert-Equal 'Network-20261203-090000|Network-20260101-100000' (($l.Name) -join '|') 'list'
    foreach ($bad in 'Network-19990101-000000', '..\..\Windows', 'Network-bad') {
        $threw = $false
        try { Invoke-WinWardenRepair_RestoreNetworkBackup -Item $null -Options @{ Backup = $bad } } catch { $threw = $_.Exception.Message -match 'not found' }
        Assert-True $threw "backup '$bad' accepted"
    }
    $null = @(Get-WinWardenAllUserWifiProfileNames)
}

Write-Host "`n1.1.3: fixes from the Hyper-V VM test" -ForegroundColor Cyan
Test-Case 'Test-WinWardenSamePath: case, slashes and relative parts do not matter' {
    Assert-True (Test-WinWardenSamePath 'C:\ProgramData\WinWarden\bin\WinWarden.ps1' 'c:/programdata/winwarden/BIN/./WinWarden.ps1') 'same file not detected'
    Assert-True (Test-WinWardenSamePath 'C:\ProgramData\WinWarden\bin\' 'C:\ProgramData\WinWarden\bin') 'trailing slash'
    Assert-True (-not (Test-WinWardenSamePath 'C:\a\WinWarden.ps1' 'C:\b\WinWarden.ps1')) 'different files reported as same'
    Assert-True (-not (Test-WinWardenSamePath '' 'C:\a')) 'empty path'
}
Test-Case 'Install-WinWardenBin keeps the copy it runs from (Fleet runs WinWarden from the bin folder)' {
    $bin = Get-WinWardenBinPath
    $self = Join-Path $bin 'WinWarden.ps1'
    Set-Content -LiteralPath $self -Value '# running copy' -Encoding UTF8
    $saved = $script:WinWardenCompiledPath
    try {
        $script:WinWardenCompiledPath = $self
        Assert-Equal $self (Install-WinWardenBin) 'returned path'
        Assert-True (Test-Path -LiteralPath $self) 'running copy deleted'
        Assert-Equal '# running copy' ((Get-Content -LiteralPath $self -Raw).Trim()) 'running copy changed'
        # A copy started from somewhere else still replaces it.
        $other = Join-Path $env:WinWarden_DATA 'elsewhere\WinWarden.ps1'
        New-Item -ItemType Directory -Force -Path (Split-Path $other) | Out-Null
        Set-Content -LiteralPath $other -Value '# new version' -Encoding UTF8
        $script:WinWardenCompiledPath = $other
        Install-WinWardenBin | Out-Null
        Assert-Equal '# new version' ((Get-Content -LiteralPath $self -Raw).Trim()) 'bin copy not updated'
    } finally { $script:WinWardenCompiledPath = $saved }
}
Test-Case 'usage errors: unknown id, unknown profile, missing or damaged config are marked as usage errors' {
    $cases = @(
        { Get-WinWardenItem -Id 'Does.Not.Exist' }
        { Resolve-WinWardenProfile -Name 'NoSuchProfile' }
        { Import-WinWardenConfig -Path (Join-Path $env:WinWarden_DATA 'missing.json') }
        { $f = Join-Path $env:WinWarden_DATA 'bad.json'; Set-Content -LiteralPath $f -Value '{ not json'; Import-WinWardenConfig -Path $f }
        { $f = Join-Path $env:WinWarden_DATA 'noitems.json'; Set-Content -LiteralPath $f -Value '{ "Options": {} }'; Import-WinWardenConfig -Path $f }
    )
    foreach ($c in $cases) {
        $caught = $null
        try { & $c | Out-Null } catch { $caught = $_ }
        Assert-True $caught "no error for: $c"
        Assert-True (Get-WinWardenUsageError -Exception $caught.Exception) "not a usage error: $($caught.Exception.Message)"
    }
    Assert-True ($null -eq (Get-WinWardenUsageError -Exception (New-Object InvalidOperationException 'x'))) 'ordinary error taken for a usage error'
}
Test-Case 'Feature action: a missing feature meets a Disabled target, not an Enabled one; unknown stays unknown' {
    ${function:Get-WinWardenFeatureState} = { param($Action) [pscustomobject]@{ Exists = $false } }
    Assert-Equal $true (Test-WinWardenFeatureApplied -Action ([pscustomobject]@{ Type = 'Feature'; FeatureName = 'Gone'; State = 'Disabled' })) 'Disabled target'
    Assert-True ($null -eq (Test-WinWardenFeatureApplied -Action ([pscustomobject]@{ Type = 'Feature'; FeatureName = 'Gone'; State = 'Enabled' }))) 'Enabled target'
    ${function:Get-WinWardenFeatureState} = { param($Action) [pscustomobject]@{ Exists = $false; Unknown = $true } }
    Assert-True ($null -eq (Test-WinWardenFeatureApplied -Action ([pscustomobject]@{ Type = 'Feature'; FeatureName = 'Gone'; State = 'Disabled' }))) 'not elevated must stay unknown'
}
Test-Case 'Disk Cleanup uses /sagerun (no blocking dialog) and never cleans Downloads, Recycle Bin or old Windows' {
    $def = (Get-Command Invoke-WinWardenRepair_DiskCleanup).Definition
    Assert-True ($def -match 'ArgumentList "/sagerun:') 'not run with /sagerun'
    Assert-True ($def -notmatch 'ArgumentList "[^"]*VERYLOWDISK') 'still uses /VERYLOWDISK'
    foreach ($h in 'DownloadsFolder', 'Recycle Bin', 'Previous Installations', 'Update Cleanup') {
        Assert-True ($h -notin $script:WinWardenCleanupHandlers) "$h must not be cleaned"
    }
}

Write-Host "`n1.1.4: undo, rollback and storage correctness" -ForegroundColor Cyan
Test-Case 'an item whose restore fails stays in effect and can be undone again' {
    New-Item $testKey -Force | Out-Null; Set-ItemProperty $testKey -Name U1 -Value 1 -Type DWord
    $r = Invoke-WinWardenAdhoc -Id 'Custom.U1' -Title 'u1' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'U1'; Value = 2 })
    function Restore-WinWardenRegistryState { throw 'simulated restore failure' }
    try { $u = Undo-WinWardenSession -SessionId $r.SessionId } finally { Remove-Item Function:\Restore-WinWardenRegistryState }
    Assert-Equal 1 $u.Failed 'failed count'
    Assert-True ('Custom.U1' -notin @((Get-WinWardenSession -Id $r.SessionId).Meta.UndoneItems)) 'item marked undone although its restore failed'
    Assert-Equal 1 @(Get-WinWardenUndoAllPlan | Where-Object { $_.Id -eq $r.SessionId }).Count 'session dropped from Undo all'
    Assert-Equal 1 (Get-WinWardenUndoExitCode -Results @($u)) 'exit code'
    $u2 = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 0 $u2.Failed 'retry failed'
    Assert-Equal 1 ((Get-ItemProperty $testKey).U1) 'value after retry'
}
Test-Case 'a rollback that fails is RollbackIncomplete, keeps the item active and stays undoable' {
    Set-ItemProperty $testKey -Name A -Value 9 -Type DWord
    function Restore-WinWardenRegistryState { throw 'simulated restore failure' }
    try { $r = Invoke-WinWardenApply -Id 'Test.Item', 'Test.Bad' -NoRestorePoint -RollbackOnError } finally { Remove-Item Function:\Restore-WinWardenRegistryState }
    Assert-Equal 'RollbackIncomplete' $r.Status 'status'
    $m = (Get-WinWardenSession -Id $r.SessionId).Meta
    Assert-True ('Test.Item' -notin @($m.UndoneItems)) 'Test.Item marked undone'
    Assert-True ('Test.Item' -in @(Get-WinWardenActiveItems)) 'Test.Item not reported active'
    $u = Undo-WinWardenSession -SessionId $r.SessionId -Force
    Assert-Equal 0 $u.Failed 'undo after the failed rollback'
    Assert-Equal 9 ((Get-ItemProperty $testKey).A) 'A after undo'
}
Test-Case 'a failure before the first snapshot rolls back cleanly (no exception, no Running session)' {
    function Get-WinWardenBoomDescription { @{ Target = 'boom'; New = 'x' } }
    function Format-WinWardenBoomState { 'x' }
    $cat.ById['Test.Boom'] = [pscustomobject]@{ Id = 'Test.Boom'; Title = 'Boom'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Boom' }) }
    $r = Invoke-WinWardenApply -Id 'Test.Boom' -NoRestorePoint -RollbackOnError
    Assert-Equal 'RolledBack' $r.Status 'status'
    Assert-Equal 'RolledBack' (Get-WinWardenSession -Id $r.SessionId).Meta.Status 'stored status'
}
Test-Case 'Undo all continues past a failed session but skips older sessions on the same settings' {
    $null = Undo-WinWardenAll
    Set-ItemProperty $testKey -Name V -Value 1 -Type DWord; Set-ItemProperty $testKey -Name W -Value 1 -Type DWord
    $indep = Invoke-WinWardenAdhoc -Id 'Custom.W1' -Title 'w1' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'W'; Value = 2 })
    Start-Sleep -Milliseconds 20
    $old = Invoke-WinWardenAdhoc -Id 'Custom.V1' -Title 'v1' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'V'; Value = 2 })
    Start-Sleep -Milliseconds 20
    $new = Invoke-WinWardenAdhoc -Id 'Custom.V2' -Title 'v2' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'V'; Value = 3 })
    $orig = ${function:Restore-WinWardenRegistryState}
    function Restore-WinWardenRegistryState { param($Action, $State, $UserRoot) if ($Action.Name -eq 'V') { throw 'simulated' }; & $orig -Action $Action -State $State -UserRoot $UserRoot }
    try { $res = @(Undo-WinWardenAll) } finally { Remove-Item Function:\Restore-WinWardenRegistryState }
    Assert-Equal 'CompletedWithErrors' ($res | Where-Object Session -eq $new.SessionId).Status 'newest session'
    Assert-Equal 'Skipped' ($res | Where-Object Session -eq $old.SessionId).Status 'older session on the same value'
    Assert-Equal 'Completed' ($res | Where-Object Session -eq $indep.SessionId).Status 'independent session'
    Assert-Equal 1 ((Get-ItemProperty $testKey).W) 'independent session not undone'
    Assert-Equal 3 ((Get-ItemProperty $testKey).V) 'value changed although its newest session failed'
    Assert-Equal 1 (Get-WinWardenUndoExitCode -Results $res) 'exit code'
    $null = Undo-WinWardenAll
    Assert-Equal 1 ((Get-ItemProperty $testKey).V) 'original value after the second Undo all'
    Assert-Equal 0 @(Get-WinWardenUndoAllPlan).Count 'nothing left'
}
Test-Case 'a journal line cut off by a crash does not block undo' {
    Set-ItemProperty $testKey -Name J -Value 1 -Type DWord
    $r = Invoke-WinWardenAdhoc -Id 'Custom.J' -Title 'j' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'J'; Value = 2 })
    [IO.File]::AppendAllText((Join-Path (Get-WinWardenSession -Id $r.SessionId).Dir 'journal.jsonl'), '{"ItemId":"Custom.J","Resu')
    $null = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 1 ((Get-ItemProperty $testKey).J) 'value after undo'
}
Test-Case 'a damaged snapshot is an error, not an empty snapshot' {
    $r = Invoke-WinWardenAdhoc -Id 'Custom.Dmg' -Title 'dmg' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Dmg'; Value = 1 })
    [IO.File]::WriteAllText((Join-Path (Get-WinWardenSession -Id $r.SessionId).Dir 'snapshot.json'), '[{"ItemId":"Custom.Dmg","Sta')
    $threw = $false; try { Undo-WinWardenSession -SessionId $r.SessionId | Out-Null } catch { $threw = $_.Exception.Message -match 'damaged' }
    Assert-True $threw 'damaged snapshot not reported'
    Assert-True ('Custom.Dmg' -notin @((Get-WinWardenSessions | Where-Object Id -eq $r.SessionId).UndoneItems)) 'marked undone'
    Remove-Item -LiteralPath (Get-WinWardenSessions | Where-Object Id -eq $r.SessionId).Dir -Recurse -Force
    Remove-ItemProperty $testKey -Name Dmg -ErrorAction SilentlyContinue
}
Test-Case 'JSON files are replaced in one step (no temporary file left, empty arrays kept)' {
    $f = Join-Path $env:WinWarden_DATA 'atomic.json'
    Save-WinWardenJson -InputObject @{ A = 1 } -Path $f
    Save-WinWardenJson -InputObject @{ A = 2 } -Path $f
    Assert-Equal 2 (Read-WinWardenJson -Path $f).A 'content'
    Assert-Equal 0 @(Get-ChildItem $env:WinWarden_DATA -Filter 'atomic.json.tmp-*').Count 'temporary file left'
    Save-WinWardenJson -InputObject @() -Path $f
    Assert-Equal '[]' ([IO.File]::ReadAllText($f).Trim()) 'empty array'
    # The swap really happens in one step (it used to fall back to an in-place copy on every call).
    $fi = Get-Item -LiteralPath $f; $fi.IsReadOnly = $true
    try {
        $threw = $false; try { Save-WinWardenJson -InputObject @{ A = 3 } -Path $f } catch { $threw = $true }
        Assert-True $threw 'a failed replace was hidden'
        Assert-Equal '[]' ([IO.File]::ReadAllText($f).Trim()) 'original changed by a failed save'
        Assert-Equal 0 @(Get-ChildItem $env:WinWarden_DATA -Filter 'atomic.json.tmp-*').Count 'temporary file left after a failed save'
    } finally { $fi.IsReadOnly = $false }
}
Test-Case 'an empty or cut-off snapshot.json is reported as damaged, also by -Revert' {
    $r = Invoke-WinWardenAdhoc -Id 'Custom.Zero' -Title 'zero' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'Zero'; Value = 1 })
    $snap = Join-Path (Get-WinWardenSession -Id $r.SessionId).Dir 'snapshot.json'
    foreach ($content in '', "  `r`n") {
        [IO.File]::WriteAllText($snap, $content)
        $threw = $false; try { Get-WinWardenSession -Id $r.SessionId | Out-Null } catch { $threw = $_.Exception.Message -match 'damaged' }
        Assert-True $threw "snapshot '$content' read as empty"
        $threw = $false; try { Find-WinWardenSnapshotForItem -ItemId 'Custom.Zero' | Out-Null } catch { $threw = $true }
        Assert-True $threw 'revert lookup skipped the damaged newest snapshot'
    }
    Remove-Item -LiteralPath (Split-Path $snap) -Recurse -Force
    Remove-ItemProperty $testKey -Name Zero -ErrorAction SilentlyContinue
}
Test-Case 'an ISO-date-like REG_SZ survives snapshot, JSON and undo unchanged (PowerShell 7)' {
    New-ItemProperty $testKey -Name D -PropertyType String -Value '2026-12-05T10:00:00Z' -Force | Out-Null
    New-ItemProperty $testKey -Name DM -PropertyType MultiString -Value @('2026-01-01T00:00:00Z', '') -Force | Out-Null
    foreach ($n in 'D', 'DM') {
        $a = [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = $n; Kind = 'String'; Value = 'x' }
        $before = (Get-ItemProperty $testKey).$n
        $f = Join-Path $env:WinWarden_DATA "date-$n.json"
        Save-WinWardenJson -InputObject (Invoke-WinWardenActionVerb -Verb State -Action $a) -Path $f
        Invoke-WinWardenActionVerb -Verb Apply -Action $a
        Invoke-WinWardenActionVerb -Verb Restore -Action $a -State (Read-WinWardenJson -Path $f)
        Assert-Equal (@($before) -join '|') (@((Get-ItemProperty $testKey).$n) -join '|') "value $n after undo"
    }
    Assert-Equal 'MultiString' ((Get-Item $testKey).GetValueKind('DM')) 'kind'
}
Test-Case 'undo removes every empty key the change created, not only the last one' {
    $a = [pscustomobject]@{ Type = 'Registry'; Path = "$testKey\P1\P2\P3"; Name = 'X'; Value = 1 }
    $s = Invoke-WinWardenActionVerb -Verb State -Action $a
    Invoke-WinWardenActionVerb -Verb Apply -Action $a
    Invoke-WinWardenActionVerb -Verb Restore -Action $a -State ($s | ConvertTo-Json | ConvertFrom-Json)
    Assert-True (-not (Test-Path "$testKey\P1")) 'parent key left behind'
    Assert-True (Test-Path $testKey) 'pre-existing key removed'
}
Test-Case 'restoring into a user hive that is not loaded fails instead of reporting success' {
    $a = [pscustomobject]@{ Type = 'Registry'; Path = 'HKCU:\Software\X'; Name = 'Y'; Value = 1 }
    $st = [pscustomobject]@{ Path = 'Registry::HKEY_USERS\WinWarden_NotLoaded\Software\X'; KeyExists = $false; ValueExists = $false }
    $threw = $false; try { Restore-WinWardenRegistryState -Action $a -State $st -UserRoot 'HKEY_USERS\WinWarden_NotLoaded' } catch { $threw = $true }
    Assert-True $threw 'restore into an unloaded hive reported as done'
}
Test-Case 'Exec: a change that is only partly in place is still reverted (no silent skip)' {
    Remove-ItemProperty $testKey -Name MX -ErrorAction SilentlyContinue
    $mx = [pscustomobject]@{ Type = 'Exec'; Apply = '1'; Revert = "Set-ItemProperty -Path '$testKey' -Name MX -Value 1"; Test = '$true; $false' }
    $r = @(Restore-WinWardenExecState -Action $mx -State ([pscustomobject]@{ Applied = $false; Captured = $null }))
    Assert-True ($r -notcontains 'NotReverted') 'reported as left in place'
    Assert-Equal 1 ((Get-ItemProperty $testKey).MX) 'Revert skipped for a mixed state'
}
Test-Case 'a retried undo does not run steps the first attempt already restored' {
    $cat.ById['Test.Once'] = [pscustomobject]@{ Id = 'Test.Once'; Title = 'x'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Exec'; Label = 'once'; Apply = "Set-ItemProperty -Path '$testKey' -Name ON -Value 1"; Revert = "Remove-ItemProperty -Path '$testKey' -Name ON"; Test = "(Get-ItemProperty -Path '$testKey' -ErrorAction SilentlyContinue).ON -eq 1" },
            [pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'OR'; Value = 2 }) }
    Set-ItemProperty $testKey -Name OR -Value 1 -Type DWord; Remove-ItemProperty $testKey -Name ON -ErrorAction SilentlyContinue
    $r = Invoke-WinWardenApply -Id 'Test.Once' -NoRestorePoint
    function Restore-WinWardenRegistryState { throw 'simulated' }
    try { $u = Undo-WinWardenSession -SessionId $r.SessionId } finally { Remove-Item Function:\Restore-WinWardenRegistryState }
    Assert-Equal 1 $u.Failed 'first attempt'
    $u2 = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 0 $u2.Failed 'second attempt re-ran the Exec Revert (which can only run once)'
    Assert-Equal 1 ((Get-ItemProperty $testKey).OR) 'registry value'
}
Test-Case 'Exec: a failed Capture leaves the setting alone on undo' {
    $cf = [pscustomobject]@{ Type = 'Exec'; Label = 'cf'; Apply = '1'; Capture = 'throw "cannot read"'; Revert = "Set-ItemProperty -Path '$testKey' -Name CF -Value 1"; Test = '$false' }
    $st = Invoke-WinWardenActionVerb -Verb State -Action $cf
    Assert-True $st.CaptureFailed 'capture failure not recorded'
    Assert-True (@(Restore-WinWardenExecState -Action $cf -State $st) -contains 'NotReverted') 'not reported as left in place'
    Assert-True ($null -eq (Get-ItemProperty $testKey).CF) 'Revert ran on a guessed value'
}
Test-Case 'Exec: a command error inside Apply fails the step (GUI and CLI alike)' {
    $x = [pscustomobject]@{ Type = 'Exec'; Apply = "Get-Item -LiteralPath '$testKey\NoSuchKey'; 'reached'" }
    $threw = $false; try { Invoke-WinWardenExecApply -Action $x } catch { $threw = $true }
    Assert-True $threw 'error inside Apply ignored'
}
Test-Case 'Exec: stderr from a native program does not fail a step on PowerShell 5.1, even under Stop' {
    $ErrorActionPreference = 'Stop'   # what the CLI uses
    $n = [pscustomobject]@{ Type = 'Exec'; Apply = "cmd.exe /c 'echo warning 1>&2' | Out-Null; `$o = cmd.exe /c 'echo w2 1>&2' 2>&1" }
    Invoke-WinWardenExecApply -Action $n
    $bad = [pscustomobject]@{ Type = 'Exec'; Apply = "cmd.exe /c 'exit 5'" }
    $threw = $false; try { Invoke-WinWardenExecApply -Action $bad } catch { $threw = $_.Exception.Message -match 'code 5' }
    Assert-True $threw 'native exit code ignored'
}
Test-Case 'Exec: a Test with several results is applied only when all are true' {
    Assert-Equal 'False' (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Test = '$true; $false' })) 'mixed'
    Assert-Equal 'True' (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Test = '$true; $true' })) 'all true'
    Assert-Equal 'False' (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Test = 'Write-Output 1; $false' })) 'stray output'
}
Test-Case 'Exec undo finds the Revert by label, so reordered catalog actions never run the wrong one' {
    $cat.ById['Test.Lbl'] = [pscustomobject]@{ Id = 'Test.Lbl'; Title = 'x'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Exec'; Label = 'first'; Apply = '1'; Revert = '1' }, [pscustomobject]@{ Type = 'Exec'; Label = 'second'; Apply = '1'; Revert = '2' }) }
    Assert-Equal 'second' (Get-WinWardenCatalogExecAction -ItemId 'Test.Lbl' -Index 0 -Label 'second').Label 'moved action'
    Assert-True ($null -eq (Get-WinWardenCatalogExecAction -ItemId 'Test.Lbl' -Index 0 -Label 'renamed')) 'unknown label matched by position'
    Assert-Equal 'second' (Get-WinWardenCatalogExecAction -ItemId 'Test.Lbl' -Index 1).Label 'old snapshot without a label'
}
Test-Case 'sessions sort by the real time across a daylight-saving change' {
    $root = Get-WinWardenDataPath -Child Sessions
    $mk = { param($id, $created) $d = Join-Path $root $id; New-Item -ItemType Directory $d -Force | Out-Null; Save-WinWardenJson -InputObject @{ Id = $id; Mode = 'Undo'; Created = $created; Items = @(); UndoneItems = @() } -Path (Join-Path $d 'session.json') }
    & $mk '20261025-023000-aaa1' '2026-10-25T02:30:00.0000000+03:00'   # 23:30 UTC
    & $mk '20261025-021000-aaa2' '2026-10-25T02:10:00.0000000+02:00'   # 00:10 UTC, later
    try {
        $order = @(Get-WinWardenSessions | Where-Object { $_.Id -like '20261025-*' } | ForEach-Object { $_.Id })
        Assert-Equal '20261025-021000-aaa2|20261025-023000-aaa1' ($order -join '|') 'order'
    } finally { foreach ($i in '20261025-023000-aaa1', '20261025-021000-aaa2') { Remove-Item (Join-Path $root $i) -Recurse -Force } }
}
Test-Case 'Revert without a snapshot reports what it left unchanged (exit code 4), Task defaults are not guessed' {
    $cat.ById['Test.NoDef'] = [pscustomobject]@{ Id = 'Test.NoDef'; Title = 'x'; Description = 'x'; Kind = 'Tweak'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Reversible = $true
        Actions = @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'NoDef'; Value = 1 }) }
    $res = @(Invoke-WinWardenRevert -Id 'Test.NoDef')
    Assert-Equal 1 $res[0].NotReverted 'left unchanged'
    Assert-Equal 4 (Get-WinWardenUndoExitCode -Results $res) 'exit code'
    Assert-True ($null -eq (Get-WinWardenActionDefaultState -Action ([pscustomobject]@{ Type = 'Task'; TaskPath = '\x\'; TaskName = 'y'; State = 'Disabled' }))) 'task default guessed'
    Assert-Equal 'Enabled' (Get-WinWardenActionDefaultState -Action ([pscustomobject]@{ Type = 'Task'; State = 'Disabled'; Default = 'Enabled' })).State 'documented task default'
}
Test-Case 'unknown session id and a non-repair id are usage errors (exit code 2)' {
    foreach ($c in @({ Get-WinWardenSession -Id '20260101-000000-abcd' }, { Invoke-WinWardenRepair -Id 'Privacy.AdvertisingId' })) {
        $caught = $null; try { & $c | Out-Null } catch { $caught = $_ }
        Assert-True ($caught -and (Get-WinWardenUsageError -Exception $caught.Exception)) "not a usage error: $c"
    }
}

Write-Host "`n1.1.4: permissions, links, update and backup" -ForegroundColor Cyan
Test-Case 'the lock replaces the whole DACL (an Everyone entry added earlier does not survive)' {
    $d = Join-Path $env:WinWarden_DATA 'acl-test'; New-Item -ItemType Directory $d -Force | Out-Null
    & icacls.exe $d /grant '*S-1-1-0:(OI)(CI)M' /Q | Out-Null
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    Set-Acl -LiteralPath $d -AclObject (New-WinWardenLockedAcl -Sid @($me, 'S-1-5-18', 'S-1-5-32-544'))
    $a = Get-Acl -LiteralPath $d
    $sids = @($a.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Select-Object -Unique)
    Assert-True $a.AreAccessRulesProtected 'inheritance still on'
    Assert-True ('S-1-1-0' -notin $sids) 'Everyone entry survived'
    Assert-Equal 3 $sids.Count 'entries'
    & icacls.exe $d /reset /Q | Out-Null
}
Test-Case 'a junction is never locked, trusted or followed when removed' {
    $victim = Join-Path $env:WinWarden_DATA 'acl-victim'; New-Item -ItemType Directory $victim -Force | Out-Null; Set-Content (Join-Path $victim 'keep.txt') 'keep'
    $j = Join-Path $env:WinWarden_DATA 'acl-junction'; New-Item -ItemType Junction -Path $j -Target $victim | Out-Null
    $threw = $false; try { Protect-WinWardenFolder -Path $j } catch { $threw = $_.Exception.Message -match 'junction' }
    Assert-True $threw 'junction locked'
    Assert-True (-not (Test-WinWardenFolderLocked -Path $j)) 'junction reported locked'
    $tree = Join-Path $env:WinWarden_DATA 'acl-tree'; New-Item -ItemType Directory $tree -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $tree 'link') -Target $victim | Out-Null
    Remove-WinWardenTreeNoFollow -Path $tree; Remove-WinWardenTreeNoFollow -Path $j
    Assert-True (-not (Test-Path $tree)) 'tree left'
    Assert-True (Test-Path (Join-Path $victim 'keep.txt')) 'file behind the junction deleted'
}
Test-Case 'shredder never overwrites a file that has another hard link' {
    $keep = Join-Path $env:WinWarden_DATA 'hl-keep'; $shred = Join-Path $env:WinWarden_DATA 'hl-shred'
    New-Item -ItemType Directory $keep, $shred -Force | Out-Null
    Set-Content (Join-Path $keep 'important.txt') 'IMPORTANT DATA'
    New-Item -ItemType HardLink -Path (Join-Path $shred 'link.txt') -Target (Join-Path $keep 'important.txt') | Out-Null
    Set-Content (Join-Path $shred 'own.txt') 'mine'
    $r = Remove-WinWardenSecureFile -Path $shred
    Assert-Equal 1 $r.Shredded 'own file shredded'
    Assert-True (@($r.Failed) -match 'hard link') 'hard link not reported'
    Assert-Equal 'IMPORTANT DATA' ((Get-Content (Join-Path $keep 'important.txt') -Raw).Trim()) 'linked file damaged'
}
Test-Case 'cleaner skips paths that go through a junction at any level' {
    $victim = Join-Path $env:WinWarden_DATA 'cl-victim'; New-Item -ItemType Directory (Join-Path $victim 'Cache') -Force | Out-Null
    Set-Content (Join-Path $victim 'Cache\data.bin') 'x'
    $ud = Join-Path $env:WinWarden_DATA 'cl-userdata'; New-Item -ItemType Directory $ud -Force | Out-Null
    New-Item -ItemType Junction -Path (Join-Path $ud 'Default') -Target $victim | Out-Null
    Assert-Equal 0 @(Get-WinWardenChromiumProfiles -UserData $ud).Count 'linked profile listed'
    $via = Join-Path $ud 'Default\Cache'
    Assert-True (Test-WinWardenPathThroughLink -Path $via) 'link on the way not seen'
    Assert-Equal 0 @(Get-WinWardenPathFiles -Paths @($via)).Count 'files behind the link listed'
    $null = Clear-WinWardenPaths -Paths @($via)
    Assert-True (Test-Path (Join-Path $victim 'Cache\data.bin')) 'file behind the junction deleted'
    [IO.Directory]::Delete((Join-Path $ud 'Default'), $false)
}
Test-Case "another user's shell folders are only used inside that user's profile" {
    Assert-Equal 'C:\Users\Bob\AppData\Local' (Resolve-WinWardenUserFolder -Value 'C:\Users\Bob\AppData\Local' -ProfilePath 'C:\Users\Bob' -Default 'X') 'own folder'
    Assert-Equal 'X' (Resolve-WinWardenUserFolder -Value 'C:\Users\Admin\AppData\Local' -ProfilePath 'C:\Users\Bob' -Default 'X') 'other profile'
    Assert-Equal 'X' (Resolve-WinWardenUserFolder -Value 'C:\Users\Bob\..\Admin' -ProfilePath 'C:\Users\Bob' -Default 'X') 'dot-dot'
}
Test-Case 'update: verified bytes are returned (installed without reading the download again)' {
    $d = Join-Path $env:WinWarden_DATA 'upd3'; New-Item -ItemType Directory $d -Force | Out-Null
    $ps1 = Join-Path $d 'WinWarden.ps1'; Set-Content $ps1 "`$script:WinWardenCatalogHashExpected = 'X'"
    Set-Content (Join-Path $d 'SHA256SUMS.txt') "$((Get-FileHash $ps1 -Algorithm SHA256).Hash)  WinWarden.ps1"
    $pkg = Test-WinWardenUpdatePackage -Folder $d
    Assert-Equal (Get-FileHash $ps1 -Algorithm SHA256).Hash $pkg.Hash 'hash'
    Assert-Equal (Get-FileHash $ps1 -Algorithm SHA256).Hash (Get-WinWardenSha256 -Bytes $pkg.Script) 'bytes'
}
Test-Case 'update never installs an older release, not even with -Force' {
    $saved = $script:WinWardenCompiledPath
    $f = Join-Path $env:WinWarden_DATA 'old-ww.ps1'; Set-Content $f '# current'
    function Test-WinWardenUpdate { [pscustomobject]@{ Current = '1.1.4'; Latest = '1.1.0'; Available = $false; Url = 'x'; Release = $null } }
    try {
        $script:WinWardenCompiledPath = $f
        $threw = $false; try { Update-WinWarden -Force | Out-Null } catch { $threw = $_.Exception.Message -match 'older' }
        Assert-True $threw 'downgrade accepted'
        Assert-Equal '# current' ((Get-Content $f -Raw).Trim()) 'file changed'
    } finally { $script:WinWardenCompiledPath = $saved; Remove-Item Function:\Test-WinWardenUpdate }
}
Test-Case 'a failed network backup stops the repair and closes the session as Failed' {
    function netsh.exe { $global:LASTEXITCODE = 1; 'simulated failure' }
    function Invoke-WinWardenRepair_TestNoop { param($Item) $script:noopRan = $true; 'ran' }
    $cat.ById['Test.NetRepair'] = [pscustomobject]@{ Id = 'Test.NetRepair'; Title = 'x'; Description = 'x'; Kind = 'Repair'; Risk = 'Safe'; Category = 'Test'; Group = 'G'; Supported = $true; Handler = 'TestNoop'; BackupNetwork = $true }
    $script:noopRan = $false
    try { $r = Invoke-WinWardenRepair -Id 'Test.NetRepair' } finally { Remove-Item Function:\netsh.exe }
    Assert-Equal 'Failed' $r.Status 'status'
    Assert-True (-not $script:noopRan) 'repair ran without a backup'
    Assert-Equal 'Failed' (Get-WinWardenSessions | Where-Object Id -eq $r.SessionId).Status 'stored status'
}
Test-Case 'Revert without a snapshot never switches LSA protection or memory integrity off' {
    foreach ($id in 'Security.LsaProtection', 'Security.MemoryIntegrity') {
        foreach ($a in @($cat.ById[$id].Actions)) { Assert-True ($null -eq (Get-WinWardenActionDefaultState -Action $a)) "$id has a fallback default" }
    }
    # SMB signing: Windows 11 24H2 requires it by default, so no fallback value is safe (Default Keep).
    foreach ($a in @($cat.ById['Net.SmbSigning'].Actions)) { Assert-True ($null -eq (Get-WinWardenActionDefaultState -Action $a)) 'SMB signing has a fallback default' }
}
Test-Case 'Fleet refuses a config named like the deployed script; Lockdown keeps Windows Update downloads' {
    $pcs = @('pc-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    $threw = $false; try { Invoke-WinWardenFleet -ComputerName $pcs -Mode Apply -ConfigPath 'C:\x\WinWarden.ps1' } catch { $threw = [bool](Get-WinWardenUsageError -Exception $_.Exception) }
    Assert-True $threw 'config named WinWarden.ps1 accepted'
    Assert-True ($script:WinWardenLockdownServices -contains 'DoSvc') 'Delivery Optimization blocked'
}

Write-Host "`n1.1.4: findings of the host test cycle" -ForegroundColor Cyan
Test-Case 'a refused registry write fails the step even when the caller uses ErrorAction Continue' {
    $k = "$testKey\Denied"; New-Item $k -Force | Out-Null
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $rule = New-Object Security.AccessControl.RegistryAccessRule($me, 'SetValue', 'Deny')
    # The ACL is changed through a handle opened for permissions only: Set-Acl asks for write access, which the
    # deny rule itself refuses, so it could not take the rule away again.
    $setAcl = { param([bool]$Add)
        $rk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\WinWarden-Test\Denied', [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, [Security.AccessControl.RegistryRights]'ChangePermissions, ReadPermissions')
        $acl = $rk.GetAccessControl()
        if ($Add) { $acl.AddAccessRule($rule) } else { [void]$acl.RemoveAccessRuleAll($rule) }
        $rk.SetAccessControl($acl); $rk.Close()
    }
    & $setAcl $true
    try {
        & { $ErrorActionPreference = 'Continue'; try { Invoke-WinWardenRegistryApply -Action ([pscustomobject]@{ Path = $k; Name = 'V'; Value = 1 }) 2>$null } catch { $script:threwDenied = $true } }
        Assert-True $script:threwDenied 'a write refused by the ACL was reported as done'
    } finally { & $setAcl $false; $script:threwDenied = $false }
}
Test-Case 'a registry write that does not read back fails the step' {
    Invoke-WithOverride 'Test-WinWardenRegistryApplied' { param($Action, $UserRoot) $false } {
        try { Invoke-WinWardenRegistryApply -Action ([pscustomobject]@{ Path = $testKey; Name = 'RB'; Value = 1 }) } catch { $script:threwRb = $true }
    }
    Assert-True $script:threwRb 'a value that does not read back was reported as done'
    $script:threwRb = $false
}
Test-Case 'an item that is not in effect after a clean apply is an error, not OK' {
    $r = Invoke-WithOverride 'Get-WinWardenItemStatus' { param($Item, $Targets) 'NotApplied' } {
        Invoke-WinWardenAdhoc -Id 'Custom.NotInEffect' -Title 'not in effect' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'NIE'; Value = 5 })
    }
    Assert-Equal 'CompletedWithErrors' $r.Status 'session status'
    Assert-Equal 'Error' (@($r.Summary.Results)[0].Result) 'item result'
    $u = Undo-WinWardenSession -SessionId $r.SessionId
    Assert-Equal 0 $u.Failed 'undo of the partial change'
    Assert-True ($null -eq (Get-ItemProperty $testKey -Name NIE -ErrorAction SilentlyContinue)) 'value left behind'
}
Test-Case 'GUI job runspace stops on errors like the CLI' {
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $src 'UI\Gui.ps1'), [ref]$null, [ref]$null)
    $fn = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-WinWardenJobRunspace' }, $true)
    . ([scriptblock]::Create($fn.Extent.Text))
    $savedG = $script:G; $script:G = @{}
    try {
        $rs = Get-WinWardenJobRunspace
        $ps = [PowerShell]::Create(); $ps.Runspace = $rs
        $eap = $ps.AddScript('$ErrorActionPreference').Invoke()
        Assert-Equal 'Stop' "$eap" 'ErrorActionPreference in the job runspace'
        $ps.Dispose(); $rs.Close()
    } finally { $script:G = $savedG; Remove-Item function:Get-WinWardenJobRunspace -ErrorAction SilentlyContinue }
}
Test-Case 'hibernation: detection uses the default when HibernateEnabled is missing, undo puts the value back as it was' {
    $saved = $script:WinWardenPowerKey; $script:WinWardenPowerKey = "$testKey\Power"
    New-Item $script:WinWardenPowerKey -Force | Out-Null
    try {
        Set-ItemProperty $script:WinWardenPowerKey -Name HibernateEnabledDefault -Value 1 -Type DWord
        Assert-Equal 'False' (Test-WinWardenHibernationOff) 'default 1, value missing: on'
        Set-ItemProperty $script:WinWardenPowerKey -Name HibernateEnabledDefault -Value 0 -Type DWord
        Assert-Equal 'True' (Test-WinWardenHibernationOff) 'default 0, value missing: off'
        Set-ItemProperty $script:WinWardenPowerKey -Name HibernateEnabled -Value 0 -Type DWord   # as after 'powercfg /hibernate off'
        Invoke-WithOverride 'powercfg.exe' { $global:LASTEXITCODE = 0 } {
            Restore-WinWardenHibernation -Captured $null
            Assert-True ($null -eq (Get-WinWardenHibernateSetting)) 'HibernateEnabled not removed'
            Set-ItemProperty $script:WinWardenPowerKey -Name HibernateEnabled -Value 0 -Type DWord
            Restore-WinWardenHibernation -Captured 1
            Assert-Equal 1 (Get-WinWardenHibernateSetting) 'captured value not put back'
            Remove-ItemProperty $script:WinWardenPowerKey -Name HibernateEnabledDefault
            $threw = $false; try { Restore-WinWardenHibernation -Captured $null } catch { $threw = $true }
            Assert-True $threw 'restored without knowing the previous state'
        }
    } finally { $script:WinWardenPowerKey = $saved; Remove-Item "$testKey\Power" -Recurse -Force -ErrorAction SilentlyContinue }
}
Test-Case 'firewall logging undo puts back the log size too (and old snapshots get the Windows default)' {
    $script:fwSet = @()
    $state = @{ Domain = @{ LogBlocked = 'True'; LogMaxSizeKilobytes = 16384 }; Private = @{ LogBlocked = 'True'; LogMaxSizeKilobytes = 16384 }; Public = @{ LogBlocked = 'True'; LogMaxSizeKilobytes = 16384 } }
    $script:fwState = $state
    Invoke-WithOverride 'Set-NetFirewallProfile' { param($Name, $LogBlocked, $LogMaxSizeKilobytes) $script:fwState[$Name] = @{ LogBlocked = $LogBlocked; LogMaxSizeKilobytes = $LogMaxSizeKilobytes } } {
        Invoke-WithOverride 'Get-NetFirewallProfile' { param($Name) [pscustomobject]$script:fwState[$Name] } {
            $cap = [pscustomobject]@{ LogBlocked = [pscustomobject]@{ Domain = 'False'; Private = 'True'; Public = 'False' }; LogMaxSizeKilobytes = [pscustomobject]@{ Domain = '4096'; Private = '8192'; Public = '4096' } }
            Restore-WinWardenFirewallLogging -Captured $cap
            Assert-Equal '8192' $script:fwState.Private.LogMaxSizeKilobytes 'captured size'
            Assert-Equal 'True' $script:fwState.Private.LogBlocked 'captured LogBlocked'
            Restore-WinWardenFirewallLogging -Captured ([pscustomobject]@{ Domain = 'False'; Private = 'False'; Public = 'False' })
            Assert-Equal '4096' $script:fwState.Domain.LogMaxSizeKilobytes 'old snapshot: default size'
        }
    }
}
Test-Case 'DNS undo removes the empty NameServer value a reset leaves where none existed' {
    $base = "$testKey\Dns"; New-Item "$base\v4" -Force | Out-Null; New-Item "$base\v6" -Force | Out-Null
    Set-ItemProperty "$base\v4" -Name NameServer -Value ''; Set-ItemProperty "$base\v6" -Name NameServer -Value ''
    # $script: because Restore-WinWardenDnsState has a local $nic that the fake Get-NetAdapter would see first.
    $script:testNic = [pscustomobject]@{ ifIndex = 99; InterfaceGuid = '{TEST}'; Name = 'T' }
    $state = [pscustomobject]@{ DohServers = @(); Adapters = @([pscustomobject]@{ Alias = 'T'; Index = 99; Guid = '{TEST}'; V4 = @(); V6 = @(); V4Exists = $true; V6Exists = $false }) }
    Invoke-WithOverride 'Get-WinWardenNameServerKey' { param($InterfaceGuid, $Family) "HKCU:\Software\WinWarden-Test\Dns\$Family" } {
        Invoke-WithOverride 'Get-NetAdapter' { $script:testNic } {
            Invoke-WithOverride 'Set-DnsClientServerAddress' { } {
                Invoke-WithOverride 'Get-WinWardenStaticDns' { param($InterfaceGuid, $Family) @() } {
                    Restore-WinWardenDnsState -Action ([pscustomobject]@{ Type = 'Dns'; IPv4 = @('1.1.1.1') }) -State $state | Out-Null
                }
            }
        }
    }
    Assert-True ((Get-Item "$base\v4").GetValueNames() -contains 'NameServer') 'existing (empty) v4 value removed'
    Assert-True ((Get-Item "$base\v6").GetValueNames() -notcontains 'NameServer') 'empty v6 value left behind'
    Remove-Item $base -Recurse -Force
}
Test-Case 'an Exec test that cannot tell (returns $null) is Unknown, not "not applied"' {
    Assert-True ($null -eq (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Type = 'Exec'; Test = '$null' }))) 'null test cast to false'
    Assert-Equal 'False' (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Type = 'Exec'; Test = '1 -eq 2' })) 'false test'
    Assert-Equal 'True' (Test-WinWardenExecApplied -Action ([pscustomobject]@{ Type = 'Exec'; Test = '1 -eq 1' })) 'true test'
}
Test-Case 'adapter power saving is not offered where no adapter has the option (needs admin to tell)' {
    $it = $cat.ById['Net.AdapterPowerSaving']
    Invoke-WithOverride 'Test-WinWardenAdmin' { $true } {
        Invoke-WithOverride 'Get-WinWardenAdapterPowerDevices' { @() } { Assert-True ((Test-WinWardenBuildSupported -Item $it) -match 'Modern Standby') 'offered with no adapter option' }
        Invoke-WithOverride 'Get-WinWardenAdapterPowerDevices' { [pscustomobject]@{ InstanceName = 'PCI\A_0'; Adapter = 'Ethernet'; Enable = $true } } { Assert-True ($null -eq (Test-WinWardenBuildSupported -Item $it)) 'hidden although an adapter has the option' }
        Invoke-WithOverride 'Get-WinWardenAdapterPowerDevices' { throw 'WMI unavailable' } { Assert-True ($null -eq (Test-WinWardenBuildSupported -Item $it)) 'a failed query hid the item' }
    }
    Invoke-WithOverride 'Test-WinWardenAdmin' { $false } { Assert-True ($null -eq (Test-WinWardenBuildSupported -Item $it)) 'hidden without admin rights' }
}
Test-Case 'adapter power saving fails clearly when no adapter offers the option' {
    Invoke-WithOverride 'Get-WinWardenAdapterPowerDevices' { @() } { try { Set-WinWardenAdapterPowerSaving -Enable $false } catch { $script:threwPm = $true } }
    Assert-True $script:threwPm 'reported success with nothing to change'; $script:threwPm = $false
}
Test-Case 'adapter power saving changes only the Device Manager option and undoes only what it turned off' {
    $script:pm = @{ 'PCI\A_0' = $true; 'PCI\B_0' = $false }
    $mk = { foreach ($k in $script:pm.Keys) { [pscustomobject]@{ InstanceName = $k; Adapter = $k; Enable = $script:pm[$k]; Cim = [pscustomobject]@{ InstanceName = $k } } } }
    Invoke-WithOverride 'Get-WinWardenAdapterPowerDevices' $mk {
        Invoke-WithOverride 'Set-CimInstance' { param($InputObject, $Property) $script:pm[$InputObject.InstanceName] = [bool]$Property.Enable } {
            Invoke-WithOverride 'Get-CimInstance' { foreach ($k in $script:pm.Keys) { [pscustomobject]@{ InstanceName = $k; Enable = $script:pm[$k] } } } {
                $cap = @(Get-WinWardenAdapterPowerDevices | Where-Object { $_.Enable } | ForEach-Object { $_.InstanceName })
                Set-WinWardenAdapterPowerSaving -Enable $false
                Assert-True (-not $script:pm['PCI\A_0']) 'A not turned off'
                $script:pm['PCI\B_0'] = $false
                Set-WinWardenAdapterPowerSaving -Enable $true -Previous $cap
                Assert-True $script:pm['PCI\A_0'] 'A not turned on again'
                Assert-True (-not $script:pm['PCI\B_0']) 'B turned on although it was off before'
            }
        }
    }
}

if (-not $SkipBuild) {
    Write-Host "`nBuild" -ForegroundColor Cyan
    $dist = Join-Path $env:WinWarden_DATA 'dist'
    Test-Case 'build produces a valid single-file script' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'build\Build.ps1') -OutDir $dist | Out-Null
        if ($LASTEXITCODE) { throw "build exit code $LASTEXITCODE" }
        Assert-True (Test-Path (Join-Path $dist 'WinWarden.ps1')) 'missing output'
    }
    Test-Case 'built script: -List works' {
        $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dist 'WinWarden.ps1') -List -NoElevate 2>&1
        Assert-Equal 0 $LASTEXITCODE 'exit code'
        Assert-True (($o -join "`n") -match 'Privacy\.AdvertisingId') 'catalog not listed'
    }
    Test-Case 'built script: Balanced dry-run changes nothing and exits 0' {
        $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dist 'WinWarden.ps1') -Profile Balanced -DryRun -NoElevate 2>&1
        Assert-Equal 0 $LASTEXITCODE 'exit code'
        Assert-True (($o -join "`n") -match 'Dry run') 'no dry-run message'
    }
    Test-Case 'built script: invalid input exits 2 with one plain line (no stack trace)' {
        $bad = Join-Path $env:WinWarden_DATA 'bad-config.json'; Set-Content -LiteralPath $bad -Value '{ not json'
        foreach ($a in @(@('-Profile', 'NoSuchProfile', '-DryRun'), @('-Config', $bad, '-DryRun'))) {
            $o = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dist 'WinWarden.ps1') @a -NoElevate 2>&1 | ForEach-Object { "$_" }) -join "`n"
            Assert-Equal 2 $LASTEXITCODE "exit code for $($a -join ' ')"
            Assert-True ($o -notmatch 'Unhandled error|at <ScriptBlock>') "stack trace shown for $($a -join ' '): $o"
        }
    }
    Test-Case 'built script: stamped catalog hash equals the runtime hash' {
        $m = [regex]::Match([IO.File]::ReadAllText((Join-Path $dist 'WinWarden.ps1')), "CatalogHashExpected = '([0-9A-F]{64})'")
        Assert-True $m.Success 'hash not stamped'
        Assert-Equal (Get-WinWardenCatalogHash) $m.Groups[1].Value 'catalog hash'
    }
    Test-Case 'built script: embedded catalog hash is the same on Windows PowerShell 5.1 and PowerShell 7' {
        # Regression test for 1.1.2: the hash depended on the culture sort order of the runtime, so a build made with
        # one edition failed Preflight's integrity check (blocking every change) when run with the other.
        $built = Join-Path $dist 'WinWarden.ps1'
        $stamp = [regex]::Match([IO.File]::ReadAllText($built), "CatalogHashExpected = '([0-9A-F]{64})'").Groups[1].Value
        $probe = Join-Path $env:WinWarden_DATA 'hash-probe.ps1'
        Set-Content -LiteralPath $probe -Encoding UTF8 -Value @(
            'param($Built, $Src)'
            '$script:WinWardenEmbedded = @{}'
            'foreach ($m in [regex]::Matches([IO.File]::ReadAllText($Built), "(?m)^\s+''(Catalog/[^'']+)'' = ''([^'']+)''")) { $script:WinWardenEmbedded[$m.Groups[1].Value] = $m.Groups[2].Value }'
            '$script:WinWardenRoot = $Src'
            '. (Join-Path $Src ''Core\Common.ps1''); . (Join-Path $Src ''Core\Catalog.ps1'')'
            'Get-WinWardenCatalogHash'
        )
        $hosts = @("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
        $pwsh = Get-Command pwsh.exe -ErrorAction SilentlyContinue
        if ($pwsh) { $hosts += $pwsh.Source } else { Write-Host '        (pwsh.exe not found: only Windows PowerShell 5.1 checked)' -ForegroundColor DarkGray }
        foreach ($h in $hosts) {
            $got = (& $h -NoProfile -ExecutionPolicy Bypass -File $probe -Built $built -Src $src 2>&1 | Select-Object -Last 1)
            Assert-Equal $stamp "$got" "catalog hash under $(Split-Path -Leaf $h)"
        }
    }
}

Remove-Item $testKey -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $env:WinWarden_DATA -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ("`n{0} passed, {1} failed" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
