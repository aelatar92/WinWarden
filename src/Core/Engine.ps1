<#
    Core/Engine.ps1 : audit, planning (dry-run), apply, undo, revert, repairs and tools.

    The GUI, the TUI and the CLI all call these same functions, so every front end behaves identically.
    Cancellation: set $global:WinWardenSync.Cancel = $true (checked between items).
#>

function Test-WinWardenCancel { return ($global:WinWardenSync -and $global:WinWardenSync.Cancel) }

function Send-WinWardenProgress {
    param([int]$Current, [int]$Total, [string]$Text)
    Send-WinWardenEvent -Data @{ Type = 'Progress'; Current = $Current; Total = $Total; Text = $Text }
    if ($script:WinWardenConsole -and $Total -gt 0) {
        Write-Progress -Activity 'WinWarden' -Status $Text -PercentComplete ([math]::Min(100, [int](100 * $Current / $Total)))
    }
}

function Get-WinWardenActionRoots {
    <# Expands one action into (action, userRoot) pairs according to the targets. #>
    param($Action, $Targets)
    # Targets with NoUser (no signed-in user: Remoting, services) never receive per-user actions.
    if (Test-WinWardenActionIsUserScoped -Action $Action) { return @($Targets | Where-Object { -not $_.NoUser } | ForEach-Object { $_.Root }) }
    return @($null)
}

function Test-WinWardenNoUserTarget {
    <# True when no target has a user hive to change (see Get-WinWardenUserTargets). #>
    param($Targets)
    return (@($Targets | Where-Object { -not $_.NoUser }).Count -eq 0)
}

#region Audit -----------------------------------------------------------------------------------
function Get-WinWardenItemStatus {
    <# Applied | NotApplied | Partial | Unknown | Unsupported | N/A (repairs and tools). #>
    param([Parameter(Mandatory)]$Item, $Targets)
    if (-not $Item.Supported) { return 'Unsupported' }
    if ($Item.Kind -ne 'Tweak') { return 'N/A' }
    if (-not $Targets) { $Targets = Get-WinWardenUserTargets -Target Current }
    $results = foreach ($a in @($Item.Actions)) {
        foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $Targets) {
            try { Invoke-WinWardenActionVerb -Verb Test -Action $a -UserRoot $root } catch { $null }
        }
    }
    $known = @($results | Where-Object { $null -ne $_ })
    if ($known.Count -eq 0) { return 'Unknown' }
    $yes = @($known | Where-Object { $_ -eq $true }).Count
    if ($yes -eq $known.Count) { return 'Applied' }
    if ($yes -eq 0) { return 'NotApplied' }
    return 'Partial'
}

function Invoke-WinWardenAudit {
    <# Status of every (or the given) catalog item. #>
    param([string[]]$Id, [string]$Target = 'Current')
    $items = if ($Id) { Get-WinWardenItem -Id $Id } else { (Import-WinWardenCatalog).Items }
    $i = 0; $n = @($items).Count
    $out = New-Object System.Collections.Generic.List[object]
    try {
        $targets = Get-WinWardenUserTargets -Target $Target
        foreach ($it in $items) {
            $i++
            if ($it.Kind -eq 'Tweak') { Send-WinWardenProgress -Current $i -Total $n -Text "Checking $($it.Title)" }
            $out.Add([pscustomobject]@{
                Id = $it.Id; Title = $it.Title; Category = $it.Category; Group = $it.Group; Kind = $it.Kind
                Risk = $it.Risk; Recommended = [bool]$it.Recommended
                Status = Get-WinWardenItemStatus -Item $it -Targets $targets
                Reason = $it.UnsupportedReason
            })
        }
    } finally {
        # Hives of other users mounted for this check are unloaded again: a loaded NTUSER.DAT gives that user a
        # temporary profile at the next sign-in.
        if ($Target -and $Target -ne 'Current') { Dismount-WinWardenHives }
    }
    if ($script:WinWardenConsole) { Write-Progress -Activity 'WinWarden' -Completed }
    $result = $out.ToArray()
    if (-not $Id -and (!$Target -or $Target -eq 'Current')) {
        try { Add-WinWardenScorePoint -Audit $result }
        catch { Write-WinWardenLog -Component 'Audit' -Level DEBUG -Message "Score history not updated: $($_.Exception.Message)" }
    }
    return $result
}

function Get-WinWardenPrivacyScore {
    <# Share (0-100) of recommended privacy-related tweaks that are applied. Takes Invoke-WinWardenAudit output. #>
    param([Parameter(Mandatory)]$Audit)
    $scope = @('Privacy', 'Ads', 'AI', 'Security', 'Network', 'Browsers')
    $relevant = @($Audit | Where-Object { $_.Kind -eq 'Tweak' -and $_.Recommended -and $_.Category -in $scope -and $_.Status -in 'Applied', 'NotApplied', 'Partial' })
    if ($relevant.Count -eq 0) { return 0 }
    $points = 0.0
    foreach ($r in $relevant) { if ($r.Status -eq 'Applied') { $points += 1 } elseif ($r.Status -eq 'Partial') { $points += 0.5 } }
    return [int][math]::Round(100 * $points / $relevant.Count)
}
#endregion

#region Plan (dry-run) --------------------------------------------------------------------------
function New-WinWardenPlan {
    <# Dry-run plan (see New-WinWardenPlanCore). Hives of other users mounted for the preview are unloaded afterwards. #>
    param([Parameter(Mandatory)][string[]]$Id, [ValidateSet('Apply', 'Revert')][string]$Mode = 'Apply', [string]$Target = 'Current')
    try { return (New-WinWardenPlanCore -Id $Id -Mode $Mode -Target $Target) }
    finally { if ($Target -and $Target -ne 'Current') { Dismount-WinWardenHives } }
}

function New-WinWardenPlanCore {
    <#
        Builds the list of concrete changes WITHOUT touching the system.
        Returns { Mode; Items; Steps[]; Warnings[]; Skipped[]; Errors[]; NeedsReboot; Risky[]; NonReversible[] }.
    #>
    param([Parameter(Mandatory)][string[]]$Id, [ValidateSet('Apply', 'Revert')][string]$Mode = 'Apply', [string]$Target = 'Current')
    $items = Get-WinWardenItem -Id $Id
    $targets = Get-WinWardenUserTargets -Target $Target
    $steps = New-Object System.Collections.Generic.List[object]
    $warnings = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]
    $planned = New-Object System.Collections.Generic.List[object]

    foreach ($it in $items) {
        if ($it.Kind -ne 'Tweak') { $skipped.Add([pscustomobject]@{ Id = $it.Id; Reason = "$($it.Kind) items run on demand, not in a plan" }); continue }
        if (-not $it.Supported) { $skipped.Add([pscustomobject]@{ Id = $it.Id; Reason = $it.UnsupportedReason }); continue }
        if ((Test-WinWardenNoUserTarget -Targets $targets) -and @($it.Actions | Where-Object { Test-WinWardenActionIsUserScoped -Action $_ }).Count) {
            # Applying only the machine-wide part would report a half-done item as done.
            $skipped.Add([pscustomobject]@{ Id = $it.Id; Reason = 'Per-user setting, and nobody is signed in to this session (remote or service). Use -User <name> or -AllUsers.' })
            continue
        }
        foreach ($c in @($it.Conflicts)) {
            if ($c -and $c -in $Id) { $errors.Add("'$($it.Id)' conflicts with '$c' - select only one of them.") }
        }
        # Items can add warnings that depend on this PC (WarningsFrom = function name), e.g. Lockdown lists the VPN
        # and chat apps it would cut off. A copy is extended so the catalog item itself never changes.
        if ($it.WarningsFrom -and $Mode -eq 'Apply' -and (Get-Command $it.WarningsFrom -CommandType Function -ErrorAction SilentlyContinue)) {
            $extra = @(try { & $it.WarningsFrom } catch { Write-WinWardenLog -Component 'Engine' -Level DEBUG -Message "$($it.WarningsFrom): $($_.Exception.Message)" }) | Where-Object { $_ }
            if ($extra) { $it = $it.PSObject.Copy(); $it.Warnings = @(@($it.Warnings) + $extra) }
        }
        $planned.Add($it)
        foreach ($w in @($it.Warnings)) { if ($w) { $warnings.Add([pscustomobject]@{ Id = $it.Id; Title = $it.Title; Risk = $it.Risk; Text = $w }) } }
        foreach ($a in @($it.Actions)) {
            foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $targets) {
                $desc = Invoke-WinWardenActionVerb -Verb Describe -Action $a
                $cur = try { Invoke-WinWardenActionVerb -Verb Format -Action $a -State (Invoke-WinWardenActionVerb -Verb State -Action $a -UserRoot $root) } catch { "error: $($_.Exception.Message)" }
                $new = $desc.New
                if ($Mode -eq 'Revert') { $new = '(previous state)' }
                $who = if ($root) { " [$($targets | Where-Object { $_.Root -eq $root } | Select-Object -ExpandProperty Name -First 1)]" } else { '' }
                $steps.Add([pscustomobject]@{ Id = $it.Id; Title = $it.Title; Risk = $it.Risk; Type = $a.Type; Target = "$($desc.Target)$who"; Current = [string]$cur; New = [string]$new })
            }
        }
    }
    # Repeated keys can appear when two items touch the same value; deduplicate the warning list only.
    $uniqWarnings = @($warnings | Sort-Object Id, Text -Unique)
    return [pscustomobject]@{
        Mode          = $Mode
        Target        = $Target
        Items         = $planned.ToArray()
        Steps         = $steps.ToArray()
        Warnings      = $uniqWarnings
        Skipped       = $skipped.ToArray()
        Errors        = $errors.ToArray()
        NeedsReboot   = @($planned.ToArray() | Where-Object { $_.RequiresReboot }).Count -gt 0
        Risky         = @($planned.ToArray() | Where-Object { $_.Risk -ne 'Safe' })
        NonReversible = @($planned.ToArray() | Where-Object { -not $_.Reversible })
    }
}
#endregion

#region Apply -----------------------------------------------------------------------------------
function Invoke-WinWardenApply {
    <#
        Applies tweaks with full safety:
          restore point -> per-action snapshot -> apply -> journal -> verify -> report.
        -RollbackOnError undoes everything done in this session as soon as one step fails.
    #>
    param(
        [Parameter(Mandatory)][string[]]$Id,
        [string]$Target = 'Current',
        [string]$ProfileName,
        [switch]$NoRestorePoint,
        [switch]$RollbackOnError
    )
    $plan = New-WinWardenPlan -Id $Id -Target $Target
    if ($plan.Errors.Count) { throw ($plan.Errors -join "`n") }
    foreach ($s in $plan.Skipped) { Write-WinWardenLog -Component 'Engine' -Level WARN -Message "Skipped $($s.Id): $($s.Reason)" }
    $items = $plan.Items
    if (-not $items.Count) { Write-WinWardenLog -Component 'Engine' -Level WARN -Message 'Nothing to apply.'; return $null }

    $session = New-WinWardenSession -Mode Apply -Items @($items.Id) -ProfileName $ProfileName -Target $Target
    $sid = $session.Id
    Write-WinWardenLog -Component 'Engine' -SessionId $sid -Message "Session $sid started: $($items.Count) item(s), target '$Target'."

    if (-not $NoRestorePoint) {
        Send-WinWardenProgress -Current 0 -Total $items.Count -Text 'Creating restore point...'
        $rp = New-WinWardenRestorePoint -Description "WinWarden session $sid"
        Update-WinWardenSession -Session $session -Set @{ RestorePoint = $rp }
    }

    $results = New-Object System.Collections.Generic.List[object]
    $failed = $false; $cancelled = $false; $n = 0; $final = 'Completed'; $fatal = $null; $targets = @()
    try {
        $targets = @(Get-WinWardenUserTargets -Target $Target)
        foreach ($it in $items) {
            if (Test-WinWardenCancel) { $cancelled = $true; Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message 'Cancelled by user.'; break }
            $n++
            Send-WinWardenProgress -Current $n -Total $items.Count -Text $it.Title
            $itemOk = $true; $errMsg = $null
            $ai = 0
            foreach ($a in @($it.Actions)) {
                foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $targets) {
                    $entry = $null
                    try {
                        # 1) capture BEFORE changing anything, and persist it immediately. Exec code is not
                        #    stored: Undo takes it from the catalog again (see Restore-WinWardenSnapshotEntries).
                        $state = Invoke-WinWardenActionVerb -Verb State -Action $a -UserRoot $root
                        $snapAction = if ($a.Type -eq 'Exec') { [pscustomobject]@{ Type = 'Exec'; Label = $a.Label } } else { $a }
                        # The SID lets Undo find this user's hive again even if it is loaded or mounted differently by then.
                        $userSid = if (Test-WinWardenActionIsUserScoped -Action $a) {
                            if ($root) { Get-WinWardenUserRootSid -UserRoot $root } else { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
                        } else { $null }
                        $entry = [pscustomobject]@{ ItemId = $it.Id; ActionIndex = $ai; UserRoot = $root; UserSid = $userSid; Type = $a.Type; Action = $snapAction; State = $state; Failed = $false }
                        Add-WinWardenSnapshotEntry -Session $session -Entry $entry
                        # 2) apply
                        Invoke-WinWardenActionVerb -Verb Apply -Action $a -UserRoot $root
                        # 3) some types learn what else changed only while applying (features enabled as dependencies).
                        $completed = Complete-WinWardenActionState -Action $a -State $state -UserRoot $root
                        if ($null -ne $completed) { $entry.State = $completed; Save-WinWardenSnapshot -Session $session }
                        Add-WinWardenJournal -Session $session -Entry @{ ItemId = $it.Id; ActionIndex = $ai; UserRoot = $root; Type = $a.Type; Result = 'OK' }
                    } catch {
                        # Marked, so Undo never runs 'Revert' code for a change that did not happen. An Exec step with
                        # several commands can fail after some of them changed the system: when its Test says the
                        # change is now in place although it was not before, Undo must revert it after all.
                        if ($entry) {
                            $partly = $false
                            if ($a.Type -eq 'Exec' -and $a.Test -and $entry.State.Applied -ne $true) {
                                $partly = (Test-WinWardenExecApplied -Action $a) -eq $true
                            }
                            $entry.Failed = -not $partly
                            if ($partly) {
                                $entry | Add-Member -NotePropertyName PartlyApplied -NotePropertyValue $true -Force
                                Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message "$($it.Title): the step failed after part of it took effect; Undo will revert it."
                            }
                            Save-WinWardenSnapshot -Session $session
                        }
                        $itemOk = $false; $errMsg = $_.Exception.Message
                        Add-WinWardenJournal -Session $session -Entry @{ ItemId = $it.Id; ActionIndex = $ai; UserRoot = $root; Type = $a.Type; Result = 'Error'; Error = $errMsg }
                        Write-WinWardenLog -Component 'Engine' -Level ERROR -SessionId $sid -Message "$($it.Title) [$($a.Type)]: $errMsg"
                    }
                }
                $ai++
            }
            $status = if ($itemOk) { Get-WinWardenItemStatus -Item $it -Targets $targets } else { 'Error' }
            # Every step ran without an error but detection does not see the change: something undid or blocked it
            # (or it only takes effect after a restart). Reported as an error, never as done. The snapshot entries stay
            # valid, so Undo still puts back whatever part did change.
            if ($itemOk -and $status -in 'NotApplied', 'Partial' -and -not $it.RequiresReboot) {
                $itemOk = $false
                $errMsg = "All steps ran, but the change is not in effect (status: $status). Another program or a policy may block it."
                Write-WinWardenLog -Component 'Engine' -Level ERROR -SessionId $sid -Message "$($it.Title): $errMsg"
                $status = 'Error'
            }
            if ($itemOk) { Write-WinWardenLog -Component 'Engine' -Level OK -SessionId $sid -Message "$($it.Title) -> $status" }
            $results.Add([pscustomobject]@{ Id = $it.Id; Title = $it.Title; Risk = $it.Risk; Result = $(if ($itemOk) { 'OK' } else { 'Error' }); Status = $status; Error = $errMsg })
            Send-WinWardenEvent -Data @{ Type = 'ItemDone'; Id = $it.Id; Status = $status }
            if (-not $itemOk) { $failed = $true; if ($RollbackOnError) { break } }
        }

        if ($failed -and $RollbackOnError) {
            Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message 'A step failed: rolling back this session.'
            $rb = @(Restore-WinWardenSnapshotEntries -Entries $script:WinWardenSnapshot.ToArray() -Session $session)
            # Only items whose every step came back are rolled back; the others stay in History so they can be undone again.
            $kept = @($rb | Where-Object { $_.Result -eq 'Error' } | ForEach-Object { $_.ItemId } | Select-Object -Unique)
            # Steps that cannot be reverted (e.g. removed apps) are not retried, but they are named, never hidden.
            $leftIn = @($rb | Where-Object { $_.Result -eq 'NotReverted' } | ForEach-Object { $_.ItemId } | Select-Object -Unique)
            if ($leftIn.Count) { Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message "Rollback left these changes in place (they cannot be reverted): $($leftIn -join ', ')." }
            Update-WinWardenSession -Session $session -Set @{ UndoneItems = @(@($items.Id) | Where-Object { $_ -notin $kept }); LeftInPlace = $leftIn
                RestoredEntries = @($rb | Where-Object { $_.Result -ne 'Error' } | ForEach-Object { $_.EntryId }) }
            if ($kept.Count) {
                $final = 'RollbackIncomplete'
                Write-WinWardenLog -Component 'Engine' -Level ERROR -SessionId $sid -Message "Rollback could not restore: $($kept -join ', '). They stay in History: undo this session again once the cause is fixed."
            } else { $final = 'RolledBack' }
        } elseif ($cancelled) { $final = 'Cancelled' }
        elseif ($failed) { $final = 'CompletedWithErrors' }
    } catch {
        # A failure outside a single step (e.g. a user hive that cannot be loaded). Everything changed so far is in the
        # snapshot, so the session is closed as Failed instead of staying 'Running', and it can be undone from History.
        $fatal = $_; $failed = $true; $final = 'Failed'
        Write-WinWardenLog -Component 'Engine' -Level ERROR -SessionId $sid -Message "Session stopped: $($_.Exception.Message) Changes made so far can be undone from History."
    } finally {
        try { Sync-WinWardenPolicyFiles -Entries $script:WinWardenSnapshot.ToArray() }
        catch { Write-WinWardenLog -Component 'Policy' -Level WARN -SessionId $sid -Message "Registry.pol not updated: $($_.Exception.Message)" }
        if (-not $fatal -and ($items | Where-Object { $_.RestartExplorer })) {
            if (-not ($targets | Where-Object { $_.Root -or $_.NoUser })) {
                Write-WinWardenLog -Component 'Engine' -Message 'Restarting Explorer to show the changes.'
                Restart-WinWardenExplorer
            } else {
                # Another user's Explorer (or none, remotely) must not be restarted from this elevated process: a new
                # Explorer would start as the administrator.
                Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message 'Some changes show after the signed-in user signs out and back in (Explorer was not restarted).'
            }
        }
        Dismount-WinWardenHives
    }

    $summary = [ordered]@{
        Applied     = @($results | Where-Object { $_.Result -eq 'OK' }).Count
        Failed      = @($results | Where-Object { $_.Result -eq 'Error' }).Count
        NotRun      = $items.Count - $results.Count
        NeedsReboot = $plan.NeedsReboot
        Results     = $results.ToArray()
    }
    Update-WinWardenSession -Session $session -Set @{ Status = $final; Finished = (Get-Date).ToString('o'); Summary = $summary }
    $report = $null
    try { $report = New-WinWardenSessionReport -SessionId $sid }
    catch { Write-WinWardenLog -Component 'Engine' -Level WARN -SessionId $sid -Message "Report not written: $($_.Exception.Message)" }
    Write-WinWardenLog -Component 'Engine' -Level $(if ($failed) { 'WARN' } else { 'OK' }) -SessionId $sid -Message "Session $sid $final. Applied $($summary.Applied), failed $($summary.Failed). Report: $report"
    if ($script:WinWardenConsole) { Write-Progress -Activity 'WinWarden' -Completed }
    if ($fatal) { throw $fatal }
    return [pscustomobject]@{ SessionId = $sid; Status = $final; Summary = [pscustomobject]$summary; Report = $report }
}
#endregion

#region Undo / Revert ---------------------------------------------------------------------------
function Get-WinWardenCatalogExecAction {
    <# The Exec action at this index of a catalog item, or $null (ad-hoc items cannot hold Exec actions). #>
    param([Parameter(Mandatory)][string]$ItemId, [int]$Index, [string]$Label)
    $cat = Import-WinWardenCatalog
    if (-not $cat.ById.ContainsKey($ItemId)) { return $null }
    $it = $cat.ById[$ItemId]
    if ($it.Adhoc) { return $null }
    $acts = @($it.Actions)
    if ($Label) {
        # Matched by label, not position: an update that reorders or inserts actions must never run another command's Revert.
        $hit = @($acts | Where-Object { $_.Type -eq 'Exec' -and $_.Label -eq $Label })
        if ($hit.Count -eq 1) { return $hit[0] }
        return $null
    }
    if ($Index -lt 0 -or $Index -ge $acts.Count -or $acts[$Index].Type -ne 'Exec') { return $null }
    return $acts[$Index]
}

function Get-WinWardenEntryId {
    <# Stable id of a snapshot entry (item, action, user): steps an earlier, partly failed undo restored are not run again. #>
    param($Entry)
    $who = ''
    if ($Entry.PSObject.Properties['UserSid'] -and $Entry.UserSid) { $who = [string]$Entry.UserSid }
    elseif ($Entry.UserRoot) { $s = Get-WinWardenRootSid -Root $Entry.UserRoot; $who = if ($s) { $s } else { [string]$Entry.UserRoot } }
    return "$($Entry.ItemId)|$($Entry.ActionIndex)|$who"
}

function Restore-WinWardenSnapshotEntries {
    <#
        Restores captured states in reverse order. Returns per-entry results:
        OK | NotReverted (left in place on purpose, or impossible) | Skipped (the step never ran) | Error.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entries, $Session)
    $out = New-Object System.Collections.Generic.List[object]
    $list = @($Entries); [array]::Reverse($list)
    foreach ($e in $list) {
        $eid = Get-WinWardenEntryId -Entry $e
        $action = $e.Action
        if ($e.Type -eq 'Exec') {
            if ($e.Failed) { $out.Add([pscustomobject]@{ ItemId = $e.ItemId; EntryId = $eid; Type = $e.Type; Result = 'Skipped' }); continue }
            # The code always comes from the catalog, never from the snapshot file.
            $action = Get-WinWardenCatalogExecAction -ItemId $e.ItemId -Index ([int]$e.ActionIndex) -Label $(if ($e.Action) { [string]$e.Action.Label } else { '' })
            if (-not $action) {
                Write-WinWardenLog -Component 'Undo' -Level WARN -Message "$($e.ItemId): this command is not in the catalog, so it cannot be undone automatically."
                $out.Add([pscustomobject]@{ ItemId = $e.ItemId; EntryId = $eid; Type = $e.Type; Result = 'NotReverted' })
                if ($Session) { Add-WinWardenJournal -Session $Session -Entry @{ ItemId = $e.ItemId; Type = $e.Type; Result = 'NotReverted' } }
                continue
            }
        }
        try {
            # Per-user entries: find the user's hive where it is now (see Resolve-WinWardenUserRoot).
            $root = $e.UserRoot
            if ($e.UserRoot -or $e.UserSid) { $root = Resolve-WinWardenUserRoot -UserRoot $e.UserRoot -Sid $e.UserSid }
            $r = @(Invoke-WinWardenActionVerb -Verb Restore -Action $action -State $e.State -UserRoot $root)
            $res = if ($r -contains 'NotReverted') { 'NotReverted' } else { 'OK' }
            $out.Add([pscustomobject]@{ ItemId = $e.ItemId; EntryId = $eid; Type = $e.Type; Result = $res })
            if ($Session) { Add-WinWardenJournal -Session $Session -Entry @{ ItemId = $e.ItemId; Type = $e.Type; UserRoot = $e.UserRoot; Result = $(if ($res -eq 'OK') { 'Restored' } else { $res }) } }
        } catch {
            $out.Add([pscustomobject]@{ ItemId = $e.ItemId; EntryId = $eid; Type = $e.Type; Result = 'Error'; Error = $_.Exception.Message })
            Write-WinWardenLog -Component 'Undo' -Level ERROR -Message "Restore of $($e.ItemId) [$($e.Type)] failed: $($_.Exception.Message)"
            if ($Session) { Add-WinWardenJournal -Session $Session -Entry @{ ItemId = $e.ItemId; Type = $e.Type; Result = 'Error'; Error = $_.Exception.Message } }
        }
    }
    return $out.ToArray()
}

function Get-WinWardenEntryKey {
    <# What a snapshot entry changes, e.g. 'Registry|HKLM:\X|Name|root'; $null for actions without a stable target. #>
    param($Entry)
    $a = $Entry.Action
    $what = switch ($Entry.Type) {
        'Registry' { "$($a.Path)|$($a.Name)" }
        'Service' { $a.Name }
        'Task' { "$($a.TaskPath)$($a.TaskName)" }
        'Feature' { $a.FeatureName }
        'Dns' { 'dns' }
        'File' { $a.Path }
        'FirewallRule' { $a.Name }
        'FirewallRuleState' { $a.Name }
        'FirewallGroup' { $a.Group }
        'Exec' { "$($Entry.ItemId)#$($Entry.ActionIndex)" }
        default { $null }
    }
    if (-not $what) { return $null }
    return "$($Entry.Type)|$what|$($Entry.UserRoot)".ToLowerInvariant()
}

function Get-WinWardenUndoConflicts {
    <#
        Newer Apply sessions that changed the same settings and are still in effect. Undoing an older
        session first would put back a value from before those newer changes (and their own undo would
        later restore the newer value again), so they should be undone first.
    #>
    param([Parameter(Mandatory)][string]$SessionId, [string[]]$ItemId)
    $src = Get-WinWardenSession -Id $SessionId
    $mine = @($src.Snapshot | Where-Object { $_.ItemId -notin @($src.Meta.UndoneItems) -and (-not $ItemId -or $_.ItemId -in $ItemId) })
    $keys = @{}; foreach ($e in $mine) { $k = Get-WinWardenEntryKey -Entry $e; if ($k) { $keys[$k] = $true } }
    if (-not $keys.Count) { return @() }
    $out = foreach ($s in Get-WinWardenSessions) {
        if ($s.Mode -ne 'Apply' -or $s.Id -eq $SessionId -or $s.Status -eq 'RolledBack' -or (ConvertTo-WinWardenUtcTime $s.Created) -le (ConvertTo-WinWardenUtcTime $src.Meta.Created)) { continue }
        $snapFile = Join-Path $s.Dir 'snapshot.json'
        if (-not (Test-Path -LiteralPath $snapFile)) { continue }
        $hit = @(Read-WinWardenJson -Path $snapFile | Where-Object { $_.ItemId -notin @($s.UndoneItems) -and $keys.ContainsKey([string](Get-WinWardenEntryKey -Entry $_)) })
        if ($hit.Count) { [pscustomobject]@{ SessionId = $s.Id; Profile = $s.Profile; Created = $s.Created; Items = @($hit.ItemId | Select-Object -Unique) } }
    }
    return @($out)
}

function Get-WinWardenRootSid {
    <# The user a hive root belongs to: its SID ('Default' for the default profile), or $null. #>
    param([string]$Root)
    if ($Root -match '^HKEY_USERS\\(S-1-[0-9-]+)$') { return $Matches[1] }
    if ($Root -match '^HKEY_USERS\\WinWarden_(.+)$') {
        $name = $Matches[1]
        if ($name -eq 'Default') { return 'Default' }
        $p = @(Get-WinWardenProfiles | Where-Object { $_.UserName -eq $name })
        if ($p.Count) { return $p[0].Sid }
    }
    return $null
}

function Update-WinWardenEntryUserRoot {
    <#
        Points snapshot entries of other users' hives at the root that user has NOW: the hive may be loaded under its SID
        (the user signed in) or mounted by WinWarden, unlike when the change was made. Entries whose user is not found
        keep their root; restoring them then fails visibly (see Restore-WinWardenRegistryState) instead of writing nowhere.
    #>
    param([AllowEmptyCollection()][object[]]$Entries, [AllowEmptyCollection()][object[]]$Targets)
    $bySid = @{}
    foreach ($t in @($Targets)) { if ($t.Root -and $t.Sid) { $bySid[[string]$t.Sid] = [string]$t.Root } }
    foreach ($e in @($Entries)) {
        if (-not $e.UserRoot) { continue }
        $sid = if ($e.PSObject.Properties['UserSid'] -and $e.UserSid) { [string]$e.UserSid } else { Get-WinWardenRootSid -Root $e.UserRoot }
        if (-not $sid -or -not $bySid.ContainsKey($sid) -or $bySid[$sid] -eq $e.UserRoot) { continue }
        $e.UserRoot = $bySid[$sid]
        if ($e.Type -eq 'Registry' -and $e.State -and $e.State.PSObject.Properties['Path']) {
            $e.State.Path = ConvertTo-WinWardenRegistryPath -Path $e.Action.Path -UserRoot $e.UserRoot
        }
    }
}

function Undo-WinWardenSession {
    <#
        Reverts a whole Apply session (or only -ItemId) from its snapshot. Refuses when newer sessions
        changed the same settings (see Get-WinWardenUndoConflicts) unless -Force is given.
        An item is marked undone only when every one of its steps came back (or was left in place on purpose): items
        with a failed restore stay in effect in History, so the undo can be repeated once the cause is fixed.
    #>
    param([Parameter(Mandatory)][string]$SessionId, [string[]]$ItemId, [switch]$Force)
    $src = Get-WinWardenSession -Id $SessionId
    if ($src.Meta.Mode -ne 'Apply') { throw (New-WinWardenUsageError "Session $SessionId is a '$($src.Meta.Mode)' session; only Apply sessions can be undone.") }
    $pending = @(@($src.Meta.Items) | Where-Object { $_ -and $_ -notin @($src.Meta.UndoneItems) -and (-not $ItemId -or $_ -in $ItemId) })
    $entries = @($src.Snapshot | Where-Object { $_.ItemId -notin @($src.Meta.UndoneItems) -and (-not $ItemId -or $_.ItemId -in $ItemId) })
    # Items without any snapshot entry (cancelled, or stopped before their first step) changed nothing.
    $unchanged = @($pending | Where-Object { $_ -notin @($entries | ForEach-Object { $_.ItemId }) })
    if ($unchanged.Count) { Set-WinWardenSessionItemsUndone -Id $SessionId -ItemIds $unchanged }
    if (-not $entries.Count) { Write-WinWardenLog -Component 'Undo' -Level WARN -Message 'Nothing left to undo in this session.'; return $null }
    if (-not $Force) {
        $conf = @(Get-WinWardenUndoConflicts -SessionId $SessionId -ItemId $ItemId)
        if ($conf.Count) {
            throw ("Newer sessions changed the same settings: $(($conf | ForEach-Object { $_.SessionId }) -join ', '). " +
                'Undo those first (or use Undo all, which goes newest first), or repeat with -Force to restore this older snapshot anyway.')
        }
    }
    $ids = @($entries | ForEach-Object { $_.ItemId } | Select-Object -Unique)
    $session = New-WinWardenSession -Mode Undo -Items $ids -Parent $SessionId -Target $src.Meta.Target
    Write-WinWardenLog -Component 'Undo' -SessionId $session.Id -Message "Undoing $($ids.Count) item(s) from session $SessionId."
    $res = @()
    try {
        if ($src.Meta.Target -and $src.Meta.Target -ne 'Current') {
            Update-WinWardenEntryUserRoot -Entries $entries -Targets @(Get-WinWardenUserTargets -Target $src.Meta.Target)
        }
        # Steps an earlier, partly failed attempt already restored are not run again (an Exec Revert may not be repeatable).
        $already = @($src.Meta.RestoredEntries | Where-Object { $_ })
        $todo = @($entries | Where-Object { (Get-WinWardenEntryId -Entry $_) -notin $already })
        $res = @(Restore-WinWardenSnapshotEntries -Entries $todo -Session $session)
        try { Sync-WinWardenPolicyFiles -Entries $entries }
        catch { Write-WinWardenLog -Component 'Policy' -Level WARN -SessionId $session.Id -Message "Registry.pol not updated: $($_.Exception.Message)" }
    } catch {
        Update-WinWardenSession -Session $session -Set @{ Status = 'Failed'; Finished = (Get-Date).ToString('o'); Summary = @{ Restored = 0; Failed = $entries.Count; NotReverted = 0; Error = $_.Exception.Message } }
        Write-WinWardenLog -Component 'Undo' -Level ERROR -SessionId $session.Id -Message "Undo of session $SessionId stopped: $($_.Exception.Message) Nothing was marked as undone."
        throw
    } finally { Dismount-WinWardenHives }
    $stillIn = @($res | Where-Object { $_.Result -eq 'Error' } | ForEach-Object { $_.ItemId } | Select-Object -Unique)
    $doneIds = @($ids | Where-Object { $_ -notin $stillIn })
    $restoredIds = @($res | Where-Object { $_.Result -ne 'Error' -and $_.EntryId } | ForEach-Object { $_.EntryId })
    if ($doneIds.Count -or $restoredIds.Count) { Set-WinWardenSessionItemsUndone -Id $SessionId -ItemIds $doneIds -RestoredEntries $restoredIds }
    $failed = @($res | Where-Object { $_.Result -eq 'Error' }).Count
    $restored = @($res | Where-Object { $_.Result -eq 'OK' }).Count
    $kept = @($res | Where-Object { $_.Result -eq 'NotReverted' }).Count
    $status = if ($failed) { 'CompletedWithErrors' } else { 'Completed' }
    Update-WinWardenSession -Session $session -Set @{ Status = $status; Finished = (Get-Date).ToString('o'); Summary = @{ Restored = $restored; Failed = $failed; NotReverted = $kept; StillApplied = $stillIn } }
    $msg = "Undo $status. Restored $restored, failed $failed." + $(if ($kept) { " $kept change(s) were left in place (see the warnings above)." } else { '' }) +
        $(if ($stillIn.Count) { " Still in effect: $($stillIn -join ', ') - undo this session again once the cause is fixed." } else { '' })
    Write-WinWardenLog -Component 'Undo' -Level $(if ($failed -or $kept) { 'WARN' } else { 'OK' }) -SessionId $session.Id -Message $msg
    return [pscustomobject]@{ SessionId = $session.Id; Status = $status; Restored = $restored; Failed = $failed; NotReverted = $kept; StillApplied = $stillIn }
}

function Invoke-WinWardenRevert {
    <#
        Reverts individual tweaks: from the newest snapshot that contains them, otherwise from
        the catalog defaults (policy values removed, Exec 'Revert' code). Items with no safe
        default are reported, never guessed.
    #>
    param([Parameter(Mandatory)][string[]]$Id, [string]$Target = 'Current', [switch]$Force)
    $bySession = @{}; $fallback = @()
    $cat = Import-WinWardenCatalog
    foreach ($i in $Id) {
        $hit = Find-WinWardenSnapshotForItem -ItemId $i
        if ($hit) { if (-not $bySession[$hit.SessionId]) { $bySession[$hit.SessionId] = @() }; $bySession[$hit.SessionId] += $i }
        elseif ($cat.ById.ContainsKey($i)) { $fallback += $i }
        else { Write-WinWardenLog -Component 'Revert' -Level WARN -Message "$i : no snapshot holds this change and it is not a catalog item - nothing to revert." }
    }
    $results = @()
    foreach ($sid in $bySession.Keys) {
        $r = Undo-WinWardenSession -SessionId $sid -ItemId $bySession[$sid] -Force:$Force
        if ($r) { $results += $r }
    }
    if ($fallback) {
        $session = New-WinWardenSession -Mode Revert -Items $fallback -Target $Target
        $synced = @(); $tDone = 0; $tKept = 0; $tErr = 0; $failedItems = @()
        try {
            $targets = Get-WinWardenUserTargets -Target $Target
            foreach ($it in Get-WinWardenItem -Id $fallback) {
                $done = 0; $kept = 0; $errors = 0
                foreach ($a in @($it.Actions)) {
                    foreach ($root in Get-WinWardenActionRoots -Action $a -Targets $targets) {
                        $def = Get-WinWardenActionDefaultState -Action $a -UserRoot $root
                        if (-not $def) {
                            Write-WinWardenLog -Component 'Revert' -Level WARN -SessionId $session.Id -Message "$($it.Title) [$($a.Type)]: no snapshot and no safe default - left unchanged."
                            $kept++; continue
                        }
                        $synced += [pscustomobject]@{ Action = $a; UserRoot = $root }
                        try {
                            $r = @(Invoke-WinWardenActionVerb -Verb Restore -Action $a -State $def -UserRoot $root)
                            if ($r -contains 'NotReverted') { $kept++ } else { $done++ }
                            Add-WinWardenJournal -Session $session -Entry @{ ItemId = $it.Id; Type = $a.Type; Result = $(if ($r -contains 'NotReverted') { 'NotReverted' } else { 'Default restored' }) }
                        } catch {
                            $errors++
                            Add-WinWardenJournal -Session $session -Entry @{ ItemId = $it.Id; Type = $a.Type; Result = 'Error'; Error = $_.Exception.Message }
                            Write-WinWardenLog -Component 'Revert' -Level ERROR -SessionId $session.Id -Message "$($it.Title): $($_.Exception.Message)"
                        }
                    }
                }
                $tDone += $done; $tKept += $kept; $tErr += $errors
                if ($errors) { $failedItems += $it.Id }
                if ($done -and -not $kept -and -not $errors) { Write-WinWardenLog -Component 'Revert' -Level OK -SessionId $session.Id -Message "$($it.Title) reverted to Windows default." }
                elseif ($done) { Write-WinWardenLog -Component 'Revert' -Level WARN -SessionId $session.Id -Message "$($it.Title) partly reverted: $done step(s) done, $kept left unchanged, $errors failed." }
                else { Write-WinWardenLog -Component 'Revert' -Level WARN -SessionId $session.Id -Message "$($it.Title) was not reverted ($kept left unchanged, $errors failed)." }
            }
            try { Sync-WinWardenPolicyFiles -Entries $synced }
            catch { Write-WinWardenLog -Component 'Policy' -Level WARN -SessionId $session.Id -Message "Registry.pol not updated: $($_.Exception.Message)" }
        } finally { Dismount-WinWardenHives }
        $status = if ($tErr) { 'CompletedWithErrors' } else { 'Completed' }
        Update-WinWardenSession -Session $session -Set @{ Status = $status; Finished = (Get-Date).ToString('o'); Summary = @{ Restored = $tDone; Failed = $tErr; NotReverted = $tKept; FailedItems = @($failedItems) } }
        $results += [pscustomobject]@{ SessionId = $session.Id; Status = $status; Restored = $tDone; Failed = $tErr; NotReverted = $tKept }
    }
    return $results
}
#endregion

#region Repairs and tools ---------------------------------------------------------------------
function Invoke-WinWardenRepair {
    <#
        Runs a one-shot repair (Repairs.ps1: Invoke-WinWardenRepair_<Handler>), journaled in its own session.
        -Options is passed to handlers that declare an Options parameter (e.g. Backup for Net.RestoreBackup).
    #>
    param([Parameter(Mandatory)][string]$Id, [hashtable]$Options)
    $it = (Get-WinWardenItem -Id $Id)[0]
    if ($it.Kind -ne 'Repair') { throw (New-WinWardenUsageError "$Id is not a repair (it is a $($it.Kind); see -List).") }
    if (-not $it.Supported) { throw "$($it.Title) is not supported here: $($it.UnsupportedReason)" }
    $session = New-WinWardenSession -Mode Repair -Items @($Id)
    Write-WinWardenLog -Component 'Repair' -SessionId $session.Id -Message "Running repair: $($it.Title)"
    $fn = "Invoke-WinWardenRepair_$($it.Handler)"
    try {
        # Inside the try: a failed backup closes the session as Failed and the repair does not run.
        if ($it.BackupNetwork) {
            $bk = Backup-WinWardenNetworkConfig
            Update-WinWardenSession -Session $session -Set @{ Summary = @{ NetworkBackup = $bk } }
        }
        # Repairs cannot be undone from a snapshot: a non-Safe one gets a restore point first (catalog
        # "NoRestorePoint": true marks the few that change nothing lasting, such as renewing the IP address).
        # Options.NoRestorePoint is the explicit opt-out (System Protection turned off by policy, for example).
        if ($it.Risk -ne 'Safe' -and -not $it.NoRestorePoint -and $it.Handler -ne 'CreateRestorePoint' -and -not ($Options -and $Options.NoRestorePoint)) {
            if (-not (New-WinWardenRestorePoint -Description "WinWarden - before $($it.Title)")) {
                throw 'Not run - safety step failed: a restore point could not be created (see the log). Fix System Protection, or run the repair again with -NoRestorePoint.'
            }
        }
        $hp = @{ Item = $it }
        if ($Options -and (Get-Command $fn).Parameters.ContainsKey('Options')) { $hp.Options = $Options }
        $out = & $fn @hp
        Add-WinWardenJournal -Session $session -Entry @{ ItemId = $Id; Result = 'OK' }
        Update-WinWardenSession -Session $session -Set @{ Status = 'Completed'; Finished = (Get-Date).ToString('o') }
        Write-WinWardenLog -Component 'Repair' -Level OK -SessionId $session.Id -Message "$($it.Title) completed.$(if ($it.RequiresReboot) { ' Restart required.' })"
        return [pscustomobject]@{ SessionId = $session.Id; Status = 'Completed'; Output = $out; NeedsReboot = [bool]$it.RequiresReboot }
    } catch {
        Add-WinWardenJournal -Session $session -Entry @{ ItemId = $Id; Result = 'Error'; Error = $_.Exception.Message }
        Update-WinWardenSession -Session $session -Set @{ Status = 'Failed'; Finished = (Get-Date).ToString('o') }
        Write-WinWardenLog -Component 'Repair' -Level ERROR -SessionId $session.Id -Message "$($it.Title) failed: $($_.Exception.Message)"
        return [pscustomobject]@{ SessionId = $session.Id; Status = 'Failed'; Error = $_.Exception.Message }
    }
}

function Invoke-WinWardenTool {
    <#
        Runs a read-only tool (Tools.ps1: Invoke-WinWardenTool_<Handler>).
        Tools return { Title; Sections = @( @{ Title; Text } | @{ Title; Rows } ) }.
    #>
    param([Parameter(Mandatory)][string]$Id, [string]$OutFile)
    $it = (Get-WinWardenItem -Id $Id)[0]
    if ($it.Kind -ne 'Tool') { throw (New-WinWardenUsageError "$Id is not a tool (it is a $($it.Kind); see -List).") }
    if (-not $it.Supported) { throw "$($it.Title) is not supported here: $($it.UnsupportedReason)" }
    Write-WinWardenLog -Component 'Tool' -Message "Running tool: $($it.Title)"
    $result = & "Invoke-WinWardenTool_$($it.Handler)" -Item $it
    if (-not $result.Title) { $result | Add-Member -NotePropertyName Title -NotePropertyValue $it.Title -Force }
    if ($OutFile) {
        ConvertTo-WinWardenHtml -Title $result.Title -Sections $result.Sections | Set-Content -LiteralPath $OutFile -Encoding UTF8
        Write-WinWardenLog -Component 'Tool' -Level OK -Message "Report saved to $OutFile"
    }
    return $result
}
#endregion

#region Ad-hoc changes, undo everything, drift, score history ------------------------------
function Register-WinWardenAdhocItem {
    <#
        Registers a synthetic tweak (not in the catalog) so manager actions - service start types,
        task states, context menu entries, hosts edits - go through the normal snapshot/undo engine.
    #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [string]$Description = '',
        [Parameter(Mandatory)][object[]]$Actions, [string]$Risk = 'Safe', [string[]]$Warnings)
    # Only data actions: Exec code must come from the catalog so Undo can look it up again.
    if (@($Actions | Where-Object { $_.Type -eq 'Exec' }).Count) { throw 'Ad-hoc changes cannot contain Exec (code) actions.' }
    $cat = Import-WinWardenCatalog
    $item = [pscustomobject]@{
        Id = $Id; Title = $Title; Description = $Description; Kind = 'Tweak'; Risk = $Risk
        Category = 'Custom'; CategoryTitle = 'Custom changes'; Group = 'Managers'; Recommended = $false
        Supported = $true; UnsupportedReason = $null; Reversible = $true; Warnings = $Warnings; Actions = @($Actions); Adhoc = $true
    }
    $cat.ById[$Id] = $item
    return $item
}

function Invoke-WinWardenAdhoc {
    <# Applies one ad-hoc change in its own session (undoable from History). No restore point: changes are small. #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [string]$Description = '',
        [Parameter(Mandatory)][object[]]$Actions, [string]$Risk = 'Safe', [string]$Source = 'Manager')
    $null = Register-WinWardenAdhocItem -Id $Id -Title $Title -Description $Description -Actions $Actions -Risk $Risk
    return (Invoke-WinWardenApply -Id $Id -ProfileName "${Source}: $Title" -NoRestorePoint)
}

function Get-WinWardenUndoAllPlan {
    <# Apply sessions that still have changes in effect, newest first. #>
    foreach ($s in Get-WinWardenSessions) {
        if ($s.Mode -ne 'Apply' -or $s.Status -eq 'RolledBack') { continue }
        $left = @(@($s.Items) | Where-Object { $_ -notin @($s.UndoneItems) })
        if ($left.Count) { [pscustomobject]@{ Id = $s.Id; Profile = $s.Profile; Created = $s.Created; Remaining = $left.Count } }
    }
}

function Undo-WinWardenAll {
    <#
        Restores the state from before WinWarden's first change: undoes every session newest-first, so each
        snapshot is applied on top of the state it was taken from. When a session cannot be undone, its settings
        stay as they are and older sessions that changed the SAME settings are skipped (undoing them would put back
        values from underneath it); independent sessions are still undone. A session that cannot even be read
        stops the run, because what it changed is unknown.
    #>
    $plan = @(Get-WinWardenUndoAllPlan)
    if (-not $plan) { Write-WinWardenLog -Component 'Undo' -Level WARN -Message 'Nothing to undo: no WinWarden change is in effect.'; return @() }
    Write-WinWardenLog -Component 'Undo' -Message "Restoring original state: undoing $($plan.Count) session(s)."
    $n = 0; $blocked = @{}
    $results = foreach ($p in $plan) {
        $n++
        if (Test-WinWardenCancel) { Write-WinWardenLog -Component 'Undo' -Level WARN -Message 'Cancelled by user.'; break }
        Send-WinWardenProgress -Current $n -Total $plan.Count -Text "Undoing session $($p.Id)"
        $keys = $null; $why = ''
        try {
            $s = Get-WinWardenSession -Id $p.Id
            $keys = @(@($s.Snapshot) | Where-Object { $_.ItemId -notin @($s.Meta.UndoneItems) } | ForEach-Object { Get-WinWardenEntryKey -Entry $_ } | Where-Object { $_ })
        } catch { $why = $_.Exception.Message }
        if ($null -eq $keys) {
            Write-WinWardenLog -Component 'Undo' -Level ERROR -Message "Session $($p.Id) cannot be read ($why). Stopped here: older sessions may have changed the same settings."
            [pscustomobject]@{ Session = $p.Id; Status = 'Failed'; Restored = 0; Failed = 1; NotReverted = 0; Detail = $why }
            break
        }
        if (@($keys | Where-Object { $blocked.ContainsKey($_) }).Count) {
            foreach ($k in $keys) { $blocked[$k] = $true }
            Write-WinWardenLog -Component 'Undo' -Level WARN -Message "Session $($p.Id) skipped: a newer session that changed the same settings could not be undone."
            [pscustomobject]@{ Session = $p.Id; Status = 'Skipped'; Restored = 0; Failed = 0; NotReverted = 0; Detail = 'A newer session on the same settings could not be undone.' }
            continue
        }
        $r = $null
        try { $r = Undo-WinWardenSession -SessionId $p.Id -Force }
        catch {
            Write-WinWardenLog -Component 'Undo' -Level ERROR -Message "Session $($p.Id): $($_.Exception.Message)"
            $r = [pscustomobject]@{ Status = 'Failed'; Restored = 0; Failed = 1; NotReverted = 0; Error = $_.Exception.Message }
        }
        if ($r -and $r.Failed) { foreach ($k in $keys) { $blocked[$k] = $true } }
        if ($r) {
            [pscustomobject]@{ Session = $p.Id; Status = $r.Status; Restored = $r.Restored; Failed = $r.Failed; NotReverted = $r.NotReverted
                Detail = $(if ($r.PSObject.Properties['Error']) { $r.Error } elseif (@($r.StillApplied).Count) { "Still in effect: $(@($r.StillApplied) -join ', ')" } else { '' }) }
        }
    }
    return @($results)
}

function Get-WinWardenDrift {
    <# Tweaks WinWarden applied (and you did not undo) that are no longer in effect - typically reset by Windows Update. #>
    $cat = Import-WinWardenCatalog
    $active = @(Get-WinWardenActiveItems | Where-Object { $cat.ById.ContainsKey($_) -and $cat.ById[$_].Kind -eq 'Tweak' -and -not $cat.ById[$_].Adhoc })
    if (-not $active) { return @() }
    return @(Invoke-WinWardenAudit -Id $active | Where-Object { $_.Status -in 'NotApplied', 'Partial' })
}

function Invoke-WinWardenDriftCheck {
    <# Logs drift, optionally notifies (toast) and/or re-applies the drifted tweaks. Returns the drifted items. #>
    param([switch]$Fix, [switch]$Notify)
    $drift = @(Get-WinWardenDrift)
    if (-not $drift) { Write-WinWardenLog -Component 'Drift' -Level OK -Message 'No drift: every active tweak is still in effect.'; return @() }
    Write-WinWardenLog -Component 'Drift' -Level WARN -Message "$($drift.Count) tweak(s) were reverted outside WinWarden: $(($drift | ForEach-Object { $_.Title }) -join ', ')"
    if ($Notify) { Show-WinWardenToast -Title 'WinWarden: settings were reverted' -Text "$($drift.Count) privacy tweak(s) were changed back (often by Windows Update). Open WinWarden to re-apply." }
    if ($Fix) { Invoke-WinWardenApply -Id @($drift | ForEach-Object { $_.Id }) -ProfileName 'Drift fix' | Out-Null }
    return $drift
}

function Add-WinWardenScorePoint {
    <# Appends the privacy score to Logs\score-history.jsonl (at most one point per hour unless it changed). #>
    param([Parameter(Mandatory)]$Audit)
    $file = Join-Path (Get-WinWardenDataPath -Child Logs) 'score-history.jsonl'
    $score = Get-WinWardenPrivacyScore -Audit $Audit
    $applied = @($Audit | Where-Object { $_.Kind -eq 'Tweak' -and $_.Status -eq 'Applied' }).Count
    $last = $null
    if (Test-Path -LiteralPath $file) { $l = Get-Content -LiteralPath $file -Tail 1 -Encoding UTF8; if ($l) { try { $last = $l | ConvertFrom-Json } catch { } } }
    if ($last -and $last.Score -eq $score -and ((Get-Date) - [datetime]$last.Time).TotalHours -lt 1) { return }
    $line = ([pscustomobject]@{ Time = (Get-Date).ToString('o'); Score = $score; Applied = $applied } | ConvertTo-Json -Compress)
    [IO.File]::AppendAllText($file, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
}

function Get-WinWardenScoreHistory {
    param([int]$Days = 90)
    $file = Join-Path (Get-WinWardenDataPath -Child Logs) 'score-history.jsonl'
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    $since = (Get-Date).AddDays(-$Days)
    return @(Get-Content -LiteralPath $file -Encoding UTF8 | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { $_ -and [datetime]$_.Time -ge $since })
}
#endregion
