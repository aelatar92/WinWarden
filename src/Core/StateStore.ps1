<#
    Core/StateStore.ps1 : sessions, snapshots and journals.

    %ProgramData%\WinWarden\Sessions\<id>\
        session.json    metadata: mode, items, target, status, summary, undone items
        snapshot.json   state of every action BEFORE it was changed (the source of truth for Undo)
        journal.jsonl   one line per executed step with its result
#>

function New-WinWardenSession {
    param(
        [Parameter(Mandatory)][ValidateSet('Apply', 'Undo', 'Revert', 'Repair')][string]$Mode,
        [string[]]$Items = @(),
        [string]$ProfileName,
        [string]$Target = 'Current',
        [string]$Parent
    )
    $id = New-WinWardenId
    $dir = Join-Path (Get-WinWardenDataPath -Child Sessions) $id
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $s = [ordered]@{
        Id = $id; Mode = $Mode; Created = (Get-Date).ToString('o'); Finished = $null
        Computer = $env:COMPUTERNAME; User = "$env:USERDOMAIN\$env:USERNAME"; Target = $Target
        Profile = $ProfileName; Parent = $Parent; Items = @($Items); Status = 'Running'
        RestorePoint = $null; Summary = $null; UndoneItems = @(); WinWarden = $script:WinWardenVersion
    }
    Save-WinWardenJson -InputObject $s -Path (Join-Path $dir 'session.json')
    $script:WinWardenSnapshot = New-Object System.Collections.Generic.List[object]
    return [pscustomobject]@{ Id = $id; Dir = $dir; Meta = $s }
}

function Update-WinWardenSession {
    param([Parameter(Mandatory)]$Session, [hashtable]$Set)
    foreach ($k in $Set.Keys) { $Session.Meta[$k] = $Set[$k] }
    Save-WinWardenJson -InputObject $Session.Meta -Path (Join-Path $Session.Dir 'session.json')
}

function Add-WinWardenSnapshotEntry {
    <# Appends a captured state and rewrites snapshot.json immediately, so a crash mid-run is still undoable. #>
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)]$Entry)
    $script:WinWardenSnapshot.Add($Entry)
    Save-WinWardenSnapshot -Session $Session
}

function Save-WinWardenSnapshot {
    param([Parameter(Mandatory)]$Session)
    Save-WinWardenJson -InputObject $script:WinWardenSnapshot.ToArray() -Path (Join-Path $Session.Dir 'snapshot.json') -Depth 15
}

function Test-WinWardenSessionTrusted {
    <#
        In the shared data folder a session counts only when Administrators/SYSTEM own its folder and
        files: snapshots drive Undo, which runs elevated. (Per-user and test folders are not checked.)
    #>
    param([Parameter(Mandatory)][string]$Dir)
    if ($script:WinWardenTestMode -or -not (Test-WinWardenAdmin)) { return $true }
    foreach ($p in @($Dir) + @(Get-ChildItem -LiteralPath $Dir -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })) {
        if (-not (Test-WinWardenTrustedItem -Path $p)) {
            Write-WinWardenLog -Component 'Safety' -Level WARN -Message "Ignored session folder $(Split-Path -Leaf $Dir): '$(Split-Path -Leaf $p)' is not owned by Administrators or SYSTEM."
            return $false
        }
    }
    return $true
}

function Add-WinWardenJournal {
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)][hashtable]$Entry)
    $Entry.Time = (Get-Date).ToString('o')
    $line = ([pscustomobject]$Entry | ConvertTo-Json -Depth 8 -Compress)
    [IO.File]::AppendAllText((Join-Path $Session.Dir 'journal.jsonl'), $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
}

function Get-WinWardenSessions {
    <# All sessions, newest first. #>
    $root = Get-WinWardenDataPath -Child Sessions
    $out = foreach ($d in Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue) {
        $f = Join-Path $d.FullName 'session.json'
        if (Test-Path -LiteralPath $f) {
            try { $m = Read-WinWardenJson -Path $f; $m | Add-Member -NotePropertyName Dir -NotePropertyValue $d.FullName -Force; $m }
            catch { Write-WinWardenLog -Component 'History' -Level WARN -Message "Session $($d.Name) is unreadable and was skipped: $($_.Exception.Message)" }
        }
    }
    return @($out | Sort-Object { ConvertTo-WinWardenUtcTime $_.Created } -Descending)
}

function Get-WinWardenSession {
    param([Parameter(Mandatory)][string]$Id)
    $dir = Join-Path (Get-WinWardenDataPath -Child Sessions) $Id
    $f = Join-Path $dir 'session.json'
    if ($Id -notmatch '^[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$' -or -not (Test-Path -LiteralPath $f)) { throw (New-WinWardenUsageError "Session '$Id' not found (see -Sessions).") }
    if (-not (Test-WinWardenSessionTrusted -Dir $dir)) { throw "Session '$Id' is not trusted (its files were not written by WinWarden running as administrator)." }
    $meta = Read-WinWardenJson -Path $f
    $snapFile = Join-Path $dir 'snapshot.json'
    $snap = @()
    if (Test-Path -LiteralPath $snapFile) {
        # A damaged snapshot is an error, never an empty one: treating it as empty would mark the session undone.
        # (No file at all means no step started; an empty or cut-off file means the write was interrupted.)
        $why = $null
        try {
            if ([string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($snapFile))) { $why = 'the file is empty' }
            else { $snap = @(Read-WinWardenJson -Path $snapFile) }
        } catch { $why = $_.Exception.Message }
        if ($why) { throw "The snapshot of session $Id is damaged and cannot be used to undo it ($why). Nothing was changed." }
    }
    $journal = @()
    $jf = Join-Path $dir 'journal.jsonl'
    if (Test-Path -LiteralPath $jf) {
        # The journal is a log: a line cut off by a crash or power cut is skipped, it must not block undo.
        $bad = 0
        $journal = @(foreach ($l in Get-Content -LiteralPath $jf -Encoding UTF8) {
                if ([string]::IsNullOrWhiteSpace($l)) { continue }
                try { $l | ConvertFrom-Json -ErrorAction Stop } catch { $bad++ }
            })
        if ($bad) { Write-WinWardenLog -Component 'History' -Level WARN -Message "Session ${Id}: $bad damaged journal line(s) skipped (an interrupted run). Undo uses the snapshot, not the journal." }
    }
    return [pscustomobject]@{ Id = $Id; Dir = $dir; Meta = $meta; Snapshot = $snap; Journal = $journal }
}

function Set-WinWardenSessionItemsUndone {
    param([Parameter(Mandatory)][string]$Id, [string[]]$ItemIds, [string[]]$RestoredEntries)
    $dir = Join-Path (Get-WinWardenDataPath -Child Sessions) $Id
    $f = Join-Path $dir 'session.json'
    $m = Read-WinWardenJson -Path $f
    $h = [ordered]@{}; foreach ($p in $m.PSObject.Properties) { $h[$p.Name] = $p.Value }
    $h.UndoneItems = @(@($m.UndoneItems) + $ItemIds | Where-Object { $_ } | Select-Object -Unique)
    if ($RestoredEntries) { $h.RestoredEntries = @(@($m.RestoredEntries) + $RestoredEntries | Where-Object { $_ } | Select-Object -Unique) }
    Save-WinWardenJson -InputObject $h -Path $f
}

function Find-WinWardenSnapshotForItem {
    <# Latest Apply session whose snapshot holds this item and where it was not undone yet. #>
    param([Parameter(Mandatory)][string]$ItemId)
    foreach ($s in Get-WinWardenSessions) {
        if ($s.Mode -ne 'Apply' -or $ItemId -notin @($s.Items) -or $ItemId -in @($s.UndoneItems)) { continue }
        $snapFile = Join-Path $s.Dir 'snapshot.json'
        if (-not (Test-Path -LiteralPath $snapFile) -or -not (Test-WinWardenSessionTrusted -Dir $s.Dir)) { continue }
        # A damaged newest snapshot stops the search: an older one (or a guessed default) would restore stale values.
        $entries = @((Get-WinWardenSession -Id $s.Id).Snapshot | Where-Object { $_.ItemId -eq $ItemId })
        if ($entries.Count) { return [pscustomobject]@{ SessionId = $s.Id; Entries = $entries } }
    }
    return $null
}

function New-WinWardenRestorePoint {
    <#
        Creates a System Restore point through CIM (works in PowerShell 5.1 and 7).
        Temporarily lifts the 24-hour creation limit, the same way Sophia Script does.
    #>
    param([string]$Description = 'WinWarden - before changes')
    $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    # Remember the administrator's own value (if any) so it is put back afterwards, not deleted.
    $prev = (Get-ItemProperty -Path $srKey -Name SystemRestorePointCreationFrequency -ErrorAction SilentlyContinue).SystemRestorePointCreationFrequency
    try {
        # System Protection is on when the SPP client list names at least one volume. Read-only probe: an
        # unreadable list counts as "off", which only means Enable-ComputerRestore runs (harmless when on).
        $spp = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SPP\Clients' -ErrorAction SilentlyContinue).'{09F7EDC5-294E-4180-AF6A-FB0E6A0E9513}'
        if (-not @($spp | Where-Object { $_ }).Count) {
            Enable-ComputerRestore -Drive "$env:SystemDrive\" -ErrorAction Stop
            # A visible change to the user's system: say so, it is not undone by WinWarden.
            Write-WinWardenLog -Component 'Safety' -Level WARN -Message "System Protection was off for $env:SystemDrive and was turned on to create the restore point. It stays on (System Properties > System Protection to change it); restore points use disk space."
        }
        New-ItemProperty -Path $srKey -Name SystemRestorePointCreationFrequency -PropertyType DWord -Value 0 -Force | Out-Null
        $r = Invoke-CimMethod -Namespace root/default -ClassName SystemRestore -MethodName CreateRestorePoint `
            -Arguments @{ Description = $Description; RestorePointType = [uint32]12; EventType = [uint32]100 } -ErrorAction Stop
        if ($r.ReturnValue -ne 0) { throw "CreateRestorePoint returned $($r.ReturnValue)" }
        Write-WinWardenLog -Component 'Safety' -Level OK -Message "Restore point created: $Description"
        return $true
    } catch {
        Write-WinWardenLog -Component 'Safety' -Level WARN -Message "Restore point could not be created: $($_.Exception.Message)"
        return $false
    } finally {
        try {
            if ($null -ne $prev) { Set-ItemProperty -Path $srKey -Name SystemRestorePointCreationFrequency -Value $prev -Type DWord -ErrorAction Stop }
            elseif ($null -ne (Get-ItemProperty -Path $srKey -Name SystemRestorePointCreationFrequency -ErrorAction SilentlyContinue)) {
                Remove-ItemProperty -Path $srKey -Name SystemRestorePointCreationFrequency -ErrorAction Stop
            }
        } catch {
            Write-WinWardenLog -Component 'Safety' -Level WARN -Message "Could not put SystemRestorePointCreationFrequency back ($($_.Exception.Message)); restore points may be created more often than once a day."
        }
    }
}

function Get-WinWardenRestorePoints {
    try { return @(Get-CimInstance -Namespace root/default -ClassName SystemRestore -ErrorAction Stop | Sort-Object SequenceNumber -Descending) }
    catch { return @() }
}
