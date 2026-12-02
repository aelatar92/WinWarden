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
    $s1 = Invoke-WinWardenApply -Id 'Test.Item' -NoRestorePoint
    $s2 = Invoke-WinWardenAdhoc -Id 'Custom.Test2' -Title 'second' -Actions @([pscustomobject]@{ Type = 'Registry'; Path = $testKey; Name = 'A'; Value = 77 })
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
Test-Case 'lockdown allow-list always keeps core Windows networking' {
    $l = @(Get-WinWardenLockdownAllowList)
    Assert-True ($l -contains "$env:SystemRoot\System32\svchost.exe") 'svchost missing'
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
    Test-Case 'built script: stamped catalog hash equals the runtime hash' {
        $m = [regex]::Match([IO.File]::ReadAllText((Join-Path $dist 'WinWarden.ps1')), "CatalogHashExpected = '([0-9A-F]{64})'")
        Assert-True $m.Success 'hash not stamped'
        Assert-Equal (Get-WinWardenCatalogHash) $m.Groups[1].Value 'catalog hash'
    }
}

Remove-Item $testKey -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $env:WinWarden_DATA -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ("`n{0} passed, {1} failed" -f $script:Pass, $script:Fail) -ForegroundColor $(if ($script:Fail) { 'Red' } else { 'Green' })
exit $script:Fail
