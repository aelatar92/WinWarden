<#
    UI/Cli.ps1 : command-line front end (parameters, silent mode, config files).

    Exit codes: 0 success | 1 completed with errors | 2 blocked (preflight, invalid usage, risk not accepted)
                3 success, restart required | 4 undo/revert finished, but some changes were left in place on purpose
                (not reversible, e.g. removed apps, or no safe default to go back to)
#>

$script:WinWardenExit = @{ OK = 0; Errors = 1; Blocked = 2; Reboot = 3; Kept = 4 }

function Get-WinWardenUndoExitCode {
    <# Exit code for Undo / Undo all / Revert results: 1 when anything failed or was skipped, 4 when changes were kept. #>
    param([object[]]$Results)
    $r = @($Results | Where-Object { $_ })
    if (@($r | Where-Object { $_.Failed -or $_.Status -in 'Failed', 'Skipped' }).Count) { return $script:WinWardenExit.Errors }
    if (@($r | Where-Object { $_.NotReverted }).Count) { return $script:WinWardenExit.Kept }
    return $script:WinWardenExit.OK
}

function Show-WinWardenHelp {
    @"
WinWarden $script:WinWardenVersion - WinWarden

USAGE
  WinWarden.cmd                                  Open the graphical interface
  WinWarden.cmd -TUI                             Interactive menu in the console
  WinWarden.cmd -List [-Category Privacy]        List catalog items
  WinWarden.cmd -Audit [-Category X] [-Out f.html]  Show which tweaks are applied
  WinWarden.cmd -Profile Balanced -DryRun        Preview changes without applying
  WinWarden.cmd -Profile Privacy [-Silent -AcceptRisk]
  WinWarden.cmd -Apply Id1,Id2 [-DryRun]         Apply specific tweaks
  WinWarden.cmd -Config my.json [-Silent]        Apply a saved configuration
  WinWarden.cmd -Export my.json -Profile Privacy Save a selection to a config file
  WinWarden.cmd -Revert Id1,Id2                  Revert tweaks (from snapshot, else Windows default)
  WinWarden.cmd -Sessions                        List past sessions
  WinWarden.cmd -Undo -Session <id>              Undo a whole session
  WinWarden.cmd -Undo -Session <id> -Force       ...even if newer sessions changed the same settings
  WinWarden.cmd -UndoAll                         Undo every WinWarden change (original state)
  WinWarden.cmd -DriftCheck [-Fix]               Find tweaks Windows reverted (and re-apply them)
  WinWarden.cmd -Monitor [-Seconds 60]           Watch which programs contact trackers
  WinWarden.cmd -SecurityAudit [-Out r.html]     Security posture score with fixes
  WinWarden.cmd -Clean all|<ids> [-DryRun]        Remove privacy traces (browsers, recent files...)
  WinWarden.cmd -Shred <path>                    Overwrite and delete files
  WinWarden.cmd -CheckUpdate | -Update           Check GitHub for a new version / install it
  WinWarden.cmd -Fleet -Computers a,b -Config f.json [-Audit|-DryRun]   Run on other PCs (WinRM)
  WinWarden.cmd -Benchmark [-Label Before] | -BenchmarkCompare id1,id2
  WinWarden.cmd -AllowApp <exe>                  Allow a program (also in Lockdown mode)
  WinWarden.cmd -Repair Net.FlushDns             Run a repair
  WinWarden.cmd -Repair Net.RestoreBackup [-Backup Network-20261203-101500]  Restore a network backup (newest by default)
  WinWarden.cmd -Tool Net.Connectivity [-Out r.html]  Run a diagnostic tool
  WinWarden.cmd -BlockApp C:\path\app.exe | -UnblockApp app.exe

OPTIONS
  -User <name> | -AllUsers | -DefaultProfile   Target other user hives for per-user tweaks
  -NoRestorePoint      Skip the System Restore point
  -RollbackOnError     Undo the whole session if one step fails
  -Silent              No prompts (Moderate/Advanced items also need -AcceptRisk)

PROFILES: $(((Import-WinWardenCatalog).Profiles | ForEach-Object { $_.Name }) -join ', ')
DATA:     $(Get-WinWardenDataPath)
"@ | Write-Host
}

function Write-WinWardenTable {
    param([object[]]$Rows, [string[]]$Property)
    if (-not $Rows) { Write-Host '  (none)' -ForegroundColor DarkGray; return }
    $Rows | Format-Table -Property $Property -AutoSize -Wrap | Out-String -Width 220 | Write-Host
}

function Get-WinWardenTargetFromParams {
    param([hashtable]$P)
    if ($P.AllUsers) { return 'AllUsers' }
    if ($P.DefaultProfile) { return 'Default' }
    if ($P.User) { return "User:$($P.User)" }
    return 'Current'
}

function Write-WinWardenPlan {
    param($Plan)
    Write-Host ''
    Write-Host "Plan: $(@($Plan.Items).Count) item(s), $(@($Plan.Steps).Count) change(s), target '$($Plan.Target)'" -ForegroundColor Cyan
    Write-WinWardenTable -Rows $Plan.Steps -Property Title, Risk, Target, Current, New
    foreach ($s in $Plan.Skipped) { Write-Host "  skipped $($s.Id): $($s.Reason)" -ForegroundColor DarkGray }
    foreach ($w in $Plan.Warnings) { Write-Host "  [$($w.Risk)] $($w.Title): $($w.Text)" -ForegroundColor Yellow }
    foreach ($n in $Plan.NonReversible) { Write-Host "  NOT REVERSIBLE: $($n.Title)" -ForegroundColor Red }
    if ($Plan.NeedsReboot) { Write-Host '  A restart is required for some changes.' -ForegroundColor Yellow }
    foreach ($e in $Plan.Errors) { Write-Host "  ERROR: $e" -ForegroundColor Red }
}

function Confirm-WinWardenPlan {
    <# Interactive confirmation, mirroring the GUI: every Moderate/Advanced warning must be acknowledged. #>
    param($Plan)
    if (@($Plan.Risky).Count -gt 0) {
        Write-Host ''
        Write-Host 'The selection contains items that can affect Windows features:' -ForegroundColor Yellow
        foreach ($r in $Plan.Risky) {
            Write-Host "  [$($r.Risk)] $($r.Title)" -ForegroundColor $(if ($r.Risk -eq 'Advanced') { 'Red' } else { 'Yellow' })
            foreach ($w in @($r.Warnings)) { Write-Host "      - $w" }
            $a = Read-Host '      I understand (y/n)'
            if ($a -notmatch '^[Yy]') { Write-Host 'Cancelled.'; return $false }
        }
    }
    $a = Read-Host "Apply $(@($Plan.Items).Count) item(s) now? (y/n)"
    return ($a -match '^[Yy]')
}

function Invoke-WinWardenApplyFlow {
    <# Shared by -Profile, -Apply and -Config: plan, confirm, apply, report, exit code. #>
    param([string[]]$Ids, [hashtable]$P, [string]$ProfileName)
    if (-not $Ids -or $Ids.Count -eq 0) { Write-Host 'Nothing selected.' -ForegroundColor Yellow; return $script:WinWardenExit.Blocked }
    $target = Get-WinWardenTargetFromParams -P $P
    $plan = New-WinWardenPlan -Id $Ids -Target $target
    Write-WinWardenPlan -Plan $plan
    if ($plan.Errors.Count) { return $script:WinWardenExit.Blocked }
    if ($P.DryRun) { Write-Host 'Dry run: nothing was changed.' -ForegroundColor Cyan; return $script:WinWardenExit.OK }

    $pre = Invoke-WinWardenPreflight -ForChanges
    if (-not (Test-WinWardenPreflightPassed $pre)) {
        Write-WinWardenTable -Rows ($pre | Where-Object { $_.Level -ne 'Pass' }) -Property Name, Level, Message
        return $script:WinWardenExit.Blocked
    }
    if ($P.Silent) {
        if (@($plan.Risky).Count -and -not $P.AcceptRisk) {
            Write-WinWardenLog -Component 'CLI' -Level ERROR -Message "Silent mode: $(@($plan.Risky).Count) Moderate/Advanced item(s) need -AcceptRisk: $((@($plan.Risky).Id) -join ', ')"
            return $script:WinWardenExit.Blocked
        }
    } elseif (-not (Confirm-WinWardenPlan -Plan $plan)) { return $script:WinWardenExit.Blocked }

    $r = Invoke-WinWardenApply -Id @($plan.Items.Id) -Target $target -ProfileName $ProfileName -NoRestorePoint:([bool]$P.NoRestorePoint) -RollbackOnError:([bool]$P.RollbackOnError)
    if (-not $r) { return $script:WinWardenExit.OK }
    Write-Host ''
    Write-Host "Session $($r.SessionId): $($r.Status). Applied $($r.Summary.Applied), failed $($r.Summary.Failed)." -ForegroundColor $(if ($r.Status -eq 'Completed') { 'Green' } else { 'Yellow' })
    Write-Host "Report: $($r.Report)"
    Write-Host "Undo:   WinWarden.cmd -Undo -Session $($r.SessionId)"
    if ($r.Status -ne 'Completed') { return $script:WinWardenExit.Errors }
    if ($r.Summary.NeedsReboot) { Write-Host 'Restart Windows to finish.' -ForegroundColor Yellow; return $script:WinWardenExit.Reboot }
    return $script:WinWardenExit.OK
}

function Split-WinWardenListArg {
    <#
        List parameters arrive as arrays (PowerShell), as 'a,b' (cmd / -File) or as 'a|b' (elevated relaunch,
        see Start-WinWardenElevated: '|' never occurs in paths or ids). -Paths: an existing path is never
        split, so a file name with a comma stays whole.
    #>
    param($Values, [switch]$Paths)
    $out = foreach ($v in @($Values)) {
        if ([string]::IsNullOrWhiteSpace($v)) { continue }
        if ($v -match '\|') { $v -split '\|' }
        elseif ($Paths -and (Test-Path -LiteralPath $v)) { $v }
        else { $v -split ',' }
    }
    return @($out | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
}

function Invoke-WinWardenCli {
    param([Parameter(Mandatory)][hashtable]$P)
    if ($P.Help) { Show-WinWardenHelp; return 0 }

    if ($P.ReapplyIfUpgraded) { $script:WinWardenConsole = $false; return (Invoke-WinWardenReapplyIfUpgraded) }

    if ($P.DriftCheck) {
        if ($P.Silent) { $script:WinWardenConsole = $false }
        $d = @(Invoke-WinWardenDriftCheck -Fix:([bool]$P.Fix) -Notify:([bool]$P.Notify))
        if (-not $P.Silent) { Write-WinWardenTable -Rows $d -Property Category, Title, Status, Id }
        if ($d.Count -and -not $P.Fix) { return 1 } else { return 0 }
    }

    if ($P.UndoAll) {
        $plan = @(Get-WinWardenUndoAllPlan)
        if (-not $plan) { Write-Host 'Nothing to undo: no WinWarden change is in effect.' -ForegroundColor Cyan; return 0 }
        Write-Host 'These sessions will be undone (newest first), restoring the state from before WinWarden:' -ForegroundColor Yellow
        Write-WinWardenTable -Rows $plan -Property Id, Profile, Created, Remaining
        if (-not $P.Silent) { $a = Read-Host 'Restore the original state? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 } }
        $r = @(Undo-WinWardenAll)
        Write-WinWardenTable -Rows $r -Property Session, Status, Restored, Failed, NotReverted, Detail
        return (Get-WinWardenUndoExitCode -Results $r)
    }

    if ($P.List) {
        $items = Get-WinWardenItem -Category $P.Category
        Write-WinWardenTable -Rows $items -Property Id, Kind, Risk, Recommended, Supported, Title
        return 0
    }

    if ($P.Audit) {
        if ($P.Json) { $script:WinWardenConsole = $false }
        $a = @(Invoke-WinWardenAudit -Target (Get-WinWardenTargetFromParams -P $P))
        if ($P.Category) { $a = @($a | Where-Object { $_.Category -eq $P.Category }) }
        $tw = @($a | Where-Object { $_.Kind -eq 'Tweak' })
        if ($P.Json) {
            # Written straight to stdout so it is not mixed into this function's return value (the exit code).
            $doc = [pscustomobject]@{ Computer = $env:COMPUTERNAME; Version = $script:WinWardenVersion; Score = (Get-WinWardenPrivacyScore -Audit $a)
                Applied = @($tw | Where-Object Status -eq 'Applied').Count; Total = @($tw | Where-Object Status -ne 'Unsupported').Count
                Items = @($tw | Select-Object Id, Status) }
            [Console]::Out.WriteLine(($doc | ConvertTo-Json -Depth 4 -Compress))
            return 0
        }
        Write-WinWardenTable -Rows $tw -Property Category, Status, Risk, Title, Id
        Write-Host ("Privacy score: {0}/100  |  Applied {1}, partial {2}, not applied {3}, unsupported {4}" -f (Get-WinWardenPrivacyScore -Audit $a),
            @($tw | Where-Object Status -eq 'Applied').Count, @($tw | Where-Object Status -eq 'Partial').Count,
            @($tw | Where-Object Status -eq 'NotApplied').Count, @($tw | Where-Object Status -eq 'Unsupported').Count) -ForegroundColor Cyan
        if ($P.Out) { ConvertTo-WinWardenHtml -Title 'WinWarden audit' -Sections @(@{ Title = 'Tweaks'; Rows = @($tw | Select-Object Category, Title, Status, Risk, Id) }) | Set-Content -LiteralPath $P.Out -Encoding UTF8; Write-Host "Saved $($P.Out)" }
        return 0
    }

    if ($P.Monitor) {
        $rows = @(Invoke-WinWardenMonitor -Seconds $P.Seconds)
        $tr = @($rows | Where-Object { $_.Category })
        Write-Host "`n$($rows.Count) connection(s), $($tr.Count) to known trackers." -ForegroundColor Cyan
        Write-WinWardenTable -Rows $tr -Property Process, Host, Port, Category, Owner, Hits
        if ($P.Out) { ConvertTo-WinWardenHtml -Title 'WinWarden live monitor' -Sections @(@{ Title = 'Connections'; Rows = @($rows | Select-Object Process, Host, Remote, Port, Category, Owner, Hits, Path) }) | Set-Content -LiteralPath $P.Out -Encoding UTF8 }
        return 0
    }

    if ($P.SecurityAudit) {
        if ($P.Json) { $script:WinWardenConsole = $false }   # keep stdout pure JSON
        $r = Invoke-WinWardenSecurityAudit
        if ($P.Json) { [Console]::Out.WriteLine(($r | ConvertTo-Json -Depth 4 -Compress)); return 0 }
        Write-WinWardenTable -Rows @($r.Checks | Sort-Object @{ e = { @{ Fail = 0; Unknown = 1; Pass = 2 }[$_.Status] } }) -Property Status, Severity, Title, Detail, Fix
        Write-Host "Security score: $($r.Score)/100 (based on $($r.Coverage)% of the checks)  |  passed $($r.Passed), failed $($r.Failed), unknown $($r.Unknown)" -ForegroundColor Cyan
        $fixes = @($r.Checks | Where-Object { $_.Fix -and $_.Status -eq 'Fail' } | ForEach-Object { $_.Fix })
        if ($fixes) { Write-Host "Fix with: WinWarden.cmd -Apply $($fixes -join ',')" -ForegroundColor Yellow }
        if ($P.Out) { Export-WinWardenSecurityAudit -Audit $r -Path $P.Out; Write-Host "Saved $($P.Out)" }
        return 0
    }

    if ($P.Clean) {
        $ids = @(Split-WinWardenListArg -Values $P.Clean)
        $m = @(Invoke-WinWardenClean -Id $ids -DryRun)
        Write-WinWardenTable -Rows $m -Property Id, Items, SizeMB, Blocked, Note
        if ($P.DryRun) { Write-Host 'Dry run: nothing was removed.' -ForegroundColor Cyan; return 0 }
        if (-not $P.Silent) { $a = Read-Host 'Permanently remove these traces? This cannot be undone. (y/n)'; if ($a -notmatch '^[Yy]') { return 2 } }
        $r = @(Invoke-WinWardenClean -Id $ids)
        Write-WinWardenTable -Rows $r -Property Name, Result, Removed, FreedMB, Detail
        if (@($r | Where-Object Result -eq 'Error').Count) { return 1 } else { return 0 }
    }

    if ($P.Shred) {
        $paths = @(Split-WinWardenListArg -Values $P.Shred -Paths)
        if (-not $P.Silent) {
            Write-Host 'Files will be overwritten and deleted. They cannot be recovered. (On SSDs and cloud-synced folders old copies may survive.)' -ForegroundColor Yellow
            $a = Read-Host "Shred $($paths.Count) path(s)? (y/n)"; if ($a -notmatch '^[Yy]') { return 2 }
        }
        $r = Remove-WinWardenSecureFile -Path $paths
        Write-Host "Shredded $($r.Shredded) file(s)." -ForegroundColor Green
        if ($r.Failed) { $r.Failed | ForEach-Object { Write-Host "  failed: $_" -ForegroundColor Red }; return 1 }
        return 0
    }

    if ($P.CheckUpdate -or $P.Update) {
        if ($P.Update) {
            $r = Update-WinWarden
            if ($r.Updated) { Write-Host "Updated to $($r.Latest). Start WinWarden again." -ForegroundColor Green } else { Write-Host "Already up to date ($($r.Current))." -ForegroundColor Green }
        } else {
            $r = Test-WinWardenUpdate
            if ($r.Available) { Write-Host "Update available: $($r.Current) -> $($r.Latest)  ($($r.Url))  - run WinWarden.cmd -Update" -ForegroundColor Yellow } else { Write-Host "WinWarden $($r.Current) is up to date." -ForegroundColor Green }
        }
        return 0
    }

    if ($P.Fleet) {
        if (-not $P.Computers) { Write-Host '-Fleet needs -Computers pc1,pc2' -ForegroundColor Red; return 2 }
        $mode = if ($P.Audit) { 'Audit' } elseif ($P.DryRun) { 'DryRun' } else { 'Apply' }
        $pcs = @(Split-WinWardenListArg -Values $P.Computers)
        if ($mode -eq 'Apply' -and -not $P.Silent) { $a = Read-Host "Apply '$($P.Config)' on $($pcs.Count) computer(s)? (y/n)"; if ($a -notmatch '^[Yy]') { return 2 } }
        $cred = if ($P.Silent) { $null } else { Get-Credential -Message 'Administrator account for the remote computers (Cancel = use your current account)' }
        $r = Invoke-WinWardenFleet -ComputerName $pcs -Mode $mode -ConfigPath $P.Config -Credential $cred -AcceptRisk:([bool]$P.AcceptRisk)
        Write-WinWardenTable -Rows $r.Results -Property Computer, Status, ExitCode, Score, Applied, Detail
        Write-Host "Report: $($r.Report)"
        if (@($r.Results | Where-Object { $_.Status -notlike 'OK*' }).Count) { return 1 } else { return 0 }
    }

    if ($P.Benchmark) {
        $m = Measure-WinWardenPerformance -Label $(if ($P.Label) { $P.Label } else { 'Measurement' })
        Write-WinWardenTable -Rows @($script:WinWardenBenchMetrics.Keys | ForEach-Object { [pscustomobject]@{ Metric = $script:WinWardenBenchMetrics[$_].Label; Value = $m.Metrics.$_ } }) -Property Metric, Value
        Write-Host "Saved as $($m.Id). Compare later with: WinWarden.cmd -BenchmarkCompare $($m.Id),<other id>" -ForegroundColor Cyan
        return 0
    }

    if ($P.BenchmarkCompare) {
        $ids = @(Split-WinWardenListArg -Values $P.BenchmarkCompare)
        $all = Get-WinWardenBenchmarks
        if ($ids.Count -ne 2) { Write-WinWardenTable -Rows $all -Property Id, Label, Time; Write-Host 'Give two ids: -BenchmarkCompare <before>,<after>' -ForegroundColor Yellow; return 2 }
        $b = $all | Where-Object Id -eq $ids[0]; $a = $all | Where-Object Id -eq $ids[1]
        if (-not $b -or -not $a) { Write-Host 'Unknown measurement id.' -ForegroundColor Red; return 2 }
        Write-WinWardenTable -Rows @(Compare-WinWardenBenchmark -Before $b -After $a) -Property Metric, Before, After, Change, ChangePercent, Better
        return 0
    }

    if ($P.AllowApp) { Set-WinWardenAppFirewall -Program $P.AllowApp -Mode Allow | Out-Null; Add-WinWardenLockdownAllow -Program $P.AllowApp; return 0 }

    if ($P.Sessions) {
        Write-WinWardenTable -Rows (Get-WinWardenSessions | Select-Object -First 30) -Property Id, Mode, Status, Profile, Target, Created
        return 0
    }

    if ($P.Undo) {
        if (-not $P.Session) { Write-Host '-Undo needs -Session <id> (see -Sessions).' -ForegroundColor Red; return 2 }
        $force = [bool]$P.Force
        $conf = @(Get-WinWardenUndoConflicts -SessionId $P.Session)
        if ($conf.Count -and -not $force) {
            Write-Host "Newer sessions changed some of the same settings: $(($conf | ForEach-Object { $_.SessionId }) -join ', ')." -ForegroundColor Yellow
            Write-Host 'Undo those first (or use -UndoAll, which goes newest first). Undoing this one now restores values from before them.' -ForegroundColor Yellow
            if ($P.Silent) { Write-Host 'Add -Force to undo it anyway.' -ForegroundColor Red; return 2 }
            $a = Read-Host 'Undo this session anyway? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 }
            $force = $true
        } elseif (-not $P.Silent) { $a = Read-Host "Undo session $($P.Session)? (y/n)"; if ($a -notmatch '^[Yy]') { return 2 } }
        $r = Undo-WinWardenSession -SessionId $P.Session -Force:$force
        if ($r) { Write-Host "Undo $($r.Status): restored $($r.Restored), failed $($r.Failed), left in place $($r.NotReverted)." }
        return (Get-WinWardenUndoExitCode -Results @($r))
    }

    if ($P.Revert) {
        $ids = @(Split-WinWardenListArg -Values $P.Revert)
        # Ad-hoc changes (Custom.*: services, firewall rules, hosts...) are not catalog items: they can only be
        # reverted from the snapshot that recorded them, so they are listed apart from the catalog plan.
        $cat = Import-WinWardenCatalog
        $catIds = @($ids | Where-Object { $cat.ById.ContainsKey($_) })
        $other = @($ids | Where-Object { -not $cat.ById.ContainsKey($_) })
        foreach ($o in $other) {
            if (Find-WinWardenSnapshotForItem -ItemId $o) { Write-Host "  $o : restored from its snapshot" }
            else { Write-Host "Unknown id '$o': not in the catalog and no snapshot holds it." -ForegroundColor Red; return 2 }
        }
        if ($catIds) {
            $plan = New-WinWardenPlan -Id $catIds -Mode Revert -Target (Get-WinWardenTargetFromParams -P $P)
            Write-WinWardenPlan -Plan $plan
        }
        if ($P.DryRun) { return 0 }
        if (-not $P.Silent) { $a = Read-Host 'Revert these items? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 } }
        $res = @(Invoke-WinWardenRevert -Id $ids -Target (Get-WinWardenTargetFromParams -P $P) -Force:([bool]$P.Force))
        Write-WinWardenTable -Rows $res -Property SessionId, Status, Restored, Failed, NotReverted
        return (Get-WinWardenUndoExitCode -Results $res)
    }

    if ($P.Repair) {
        $it = (Get-WinWardenItem -Id $P.Repair)[0]
        $opts = $null
        if ($it.Handler -eq 'RestoreNetworkBackup') {
            $bks = @(Get-WinWardenNetworkBackups)
            if ($bks.Count) { Write-WinWardenTable -Rows $bks -Property Name, Created, Adapters, WifiProfiles }
            if ($P.Backup) { $opts = @{ Backup = $P.Backup } }
            elseif ($bks.Count) { Write-Host "Restoring the newest backup ($($bks[0].Name)). Choose another one with -Backup <name>." -ForegroundColor Cyan }
        }
        if (-not $P.Silent) {
            Write-Host "$($it.Title) [$($it.Risk)]`n  $($it.Description)"
            foreach ($w in @($it.Warnings)) { Write-Host "  - $w" -ForegroundColor Yellow }
            $a = Read-Host 'Run now? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 }
        } elseif ($it.Risk -ne 'Safe' -and -not $P.AcceptRisk) { Write-Host 'This repair needs -AcceptRisk in silent mode.' -ForegroundColor Red; return 2 }
        # -NoRestorePoint: run a risky repair without its restore point (System Protection off by policy, for example).
        if ($P.NoRestorePoint) { if (-not $opts) { $opts = @{} }; $opts.NoRestorePoint = $true }
        $r = Invoke-WinWardenRepair -Id $P.Repair -Options $opts
        if ($r.Output) { Write-Host $r.Output }
        if ($r.Status -ne 'Completed') { return 1 }
        if ($r.NeedsReboot) { return 3 }
        return 0
    }

    if ($P.Tool) {
        $r = Invoke-WinWardenTool -Id $P.Tool -OutFile $P.Out
        foreach ($s in $r.Sections) {
            Write-Host "`n== $($s.Title)" -ForegroundColor Cyan
            if ($s.Rows) { $s.Rows | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host } elseif ($s.Text) { Write-Host $s.Text }
        }
        if ($r.Summary) { Write-Host "`n$($r.Summary)" -ForegroundColor Green }
        if ($r.OpenFile) { Write-Host "File: $($r.OpenFile)" }
        return 0
    }

    if ($P.BlockApp) { Add-WinWardenAppBlock -Program $P.BlockApp; return 0 }
    if ($P.UnblockApp) { Remove-WinWardenAppBlock -ProgramOrRule $P.UnblockApp; return 0 }

    # Selection-based modes
    $ids = @(); $profileName = $null
    if ($P.ProfileName) { $ids += Resolve-WinWardenProfile -Name $P.ProfileName; $profileName = $P.ProfileName }
    if ($P.Apply) { $ids += @(Split-WinWardenListArg -Values $P.Apply) }
    if ($P.Config) {
        $cfg = Import-WinWardenConfig -Path $P.Config
        $ids += $cfg.Items
        foreach ($k in 'NoRestorePoint', 'RollbackOnError') { if ($cfg.Options[$k] -and -not $P.ContainsKey($k)) { $P[$k] = [bool]$cfg.Options[$k] } }
        if (-not $profileName) { $profileName = "Config: $([IO.Path]::GetFileName($P.Config))" }
    }
    $ids = @($ids | Select-Object -Unique)

    if ($P.Export) {
        if (-not $ids) { Write-Host '-Export needs a selection (-Profile, -Apply or -Config).' -ForegroundColor Red; return 2 }
        Export-WinWardenConfig -Id $ids -Path $P.Export -Options @{ NoRestorePoint = [bool]$P.NoRestorePoint; RollbackOnError = [bool]$P.RollbackOnError }
        return 0
    }
    if ($ids) { return (Invoke-WinWardenApplyFlow -Ids $ids -P $P -ProfileName $profileName) }

    Show-WinWardenHelp
    return 2
}
