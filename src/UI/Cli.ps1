<#
    UI/Cli.ps1 : command-line front end (parameters, silent mode, config files).

    Exit codes: 0 success | 1 completed with errors | 2 blocked (preflight, invalid usage, risk not accepted)
                3 success, restart required
#>

$script:WinWardenExit = @{ OK = 0; Errors = 1; Blocked = 2; Reboot = 3 }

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
  WinWarden.cmd -UndoAll                         Undo every WinWarden change (original state)
  WinWarden.cmd -DriftCheck [-Fix]               Find tweaks Windows reverted (and re-apply them)
  WinWarden.cmd -Repair Net.FlushDns             Run a repair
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
        Write-WinWardenTable -Rows $r -Property Session, Status, Restored, Failed
        if (@($r | Where-Object { $_.Failed }).Count) { return 1 } else { return 0 }
    }

    if ($P.List) {
        $items = Get-WinWardenItem -Category $P.Category
        Write-WinWardenTable -Rows $items -Property Id, Kind, Risk, Recommended, Supported, Title
        return 0
    }

    if ($P.Audit) {
        $a = @(Invoke-WinWardenAudit -Target (Get-WinWardenTargetFromParams -P $P))
        if ($P.Category) { $a = @($a | Where-Object { $_.Category -eq $P.Category }) }
        $tw = @($a | Where-Object { $_.Kind -eq 'Tweak' })
        Write-WinWardenTable -Rows $tw -Property Category, Status, Risk, Title, Id
        Write-Host ("Privacy score: {0}/100  |  Applied {1}, partial {2}, not applied {3}, unsupported {4}" -f (Get-WinWardenPrivacyScore -Audit $a),
            @($tw | Where-Object Status -eq 'Applied').Count, @($tw | Where-Object Status -eq 'Partial').Count,
            @($tw | Where-Object Status -eq 'NotApplied').Count, @($tw | Where-Object Status -eq 'Unsupported').Count) -ForegroundColor Cyan
        if ($P.Out) { ConvertTo-WinWardenHtml -Title 'WinWarden audit' -Sections @(@{ Title = 'Tweaks'; Rows = @($tw | Select-Object Category, Title, Status, Risk, Id) }) | Set-Content -LiteralPath $P.Out -Encoding UTF8; Write-Host "Saved $($P.Out)" }
        return 0
    }

    if ($P.Sessions) {
        Write-WinWardenTable -Rows (Get-WinWardenSessions | Select-Object -First 30) -Property Id, Mode, Status, Profile, Target, Created
        return 0
    }

    if ($P.Undo) {
        if (-not $P.Session) { Write-Host '-Undo needs -Session <id> (see -Sessions).' -ForegroundColor Red; return 2 }
        if (-not $P.Silent) { $a = Read-Host "Undo session $($P.Session)? (y/n)"; if ($a -notmatch '^[Yy]') { return 2 } }
        $r = Undo-WinWardenSession -SessionId $P.Session
        if ($r -and $r.Failed) { return 1 } else { return 0 }
    }

    if ($P.Revert) {
        $ids = @($P.Revert | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
        $plan = New-WinWardenPlan -Id $ids -Mode Revert -Target (Get-WinWardenTargetFromParams -P $P)
        Write-WinWardenPlan -Plan $plan
        if ($P.DryRun) { return 0 }
        if (-not $P.Silent) { $a = Read-Host 'Revert these items? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 } }
        Invoke-WinWardenRevert -Id $ids -Target (Get-WinWardenTargetFromParams -P $P) | Out-Null
        return 0
    }

    if ($P.Repair) {
        $it = (Get-WinWardenItem -Id $P.Repair)[0]
        if (-not $P.Silent) {
            Write-Host "$($it.Title) [$($it.Risk)]`n  $($it.Description)"
            foreach ($w in @($it.Warnings)) { Write-Host "  - $w" -ForegroundColor Yellow }
            $a = Read-Host 'Run now? (y/n)'; if ($a -notmatch '^[Yy]') { return 2 }
        } elseif ($it.Risk -ne 'Safe' -and -not $P.AcceptRisk) { Write-Host 'This repair needs -AcceptRisk in silent mode.' -ForegroundColor Red; return 2 }
        $r = Invoke-WinWardenRepair -Id $P.Repair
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
    if ($P.Apply) { $ids += @($P.Apply | ForEach-Object { $_ -split ',' } | Where-Object { $_ }) }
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
