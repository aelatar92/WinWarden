<#
    Modules/Cleaner.ps1 : privacy traces cleaner and secure file shredder.

    Cleaning is NOT reversible, so it always works in two steps: Measure (what would be removed, how much)
    and Clear (after confirmation). Every clean is recorded as a Repair session with what was removed.
    Browsers that are running are skipped (their files are locked and would be rewritten anyway).
#>

function Get-WinWardenChromiumProfiles {
    <# Profile folders (Default, Profile 1, ...) of a Chromium browser's User Data folder. #>
    param([string]$UserData)
    if (-not (Test-Path -LiteralPath $UserData)) { return @() }
    return @(Get-ChildItem -LiteralPath $UserData -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'Default' -or $_.Name -like 'Profile *' } | ForEach-Object { $_.FullName })
}

function Get-WinWardenCleanTargets {
    <#
        Target definitions. Paths = scriptblock returning files/folders to delete (folders are emptied, not removed).
        Registry = registry keys whose values are cleared. Custom = scriptblock doing the work (returns count).
    #>
    $la = $env:LOCALAPPDATA; $ad = $env:APPDATA
    $chromium = @(
        @{ Key = 'Edge'; Name = 'Microsoft Edge'; Process = 'msedge'; Data = Join-Path $la 'Microsoft\Edge\User Data' },
        @{ Key = 'Chrome'; Name = 'Google Chrome'; Process = 'chrome'; Data = Join-Path $la 'Google\Chrome\User Data' },
        @{ Key = 'Brave'; Name = 'Brave'; Process = 'brave'; Data = Join-Path $la 'BraveSoftware\Brave-Browser\User Data' }
    )
    $t = New-Object System.Collections.Generic.List[object]
    foreach ($b in $chromium) {
        $data = $b.Data
        $t.Add(@{ Id = "Browser.$($b.Key).Cache"; Group = 'Browsers'; Name = "$($b.Name): cache"; Process = $b.Process; Note = 'Pages load slower once.'
                Paths = [scriptblock]::Create("foreach (`$p in Get-WinWardenChromiumProfiles '$data') { Join-Path `$p 'Cache'; Join-Path `$p 'Code Cache'; Join-Path `$p 'GPUCache' }") })
        $t.Add(@{ Id = "Browser.$($b.Key).Cookies"; Group = 'Browsers'; Name = "$($b.Name): cookies"; Process = $b.Process; Note = 'You will be signed out of websites.'
                Paths = [scriptblock]::Create("foreach (`$p in Get-WinWardenChromiumProfiles '$data') { Join-Path `$p 'Network\Cookies'; Join-Path `$p 'Network\Cookies-journal' }") })
        $t.Add(@{ Id = "Browser.$($b.Key).History"; Group = 'Browsers'; Name = "$($b.Name): browsing history"; Process = $b.Process; Note = 'Bookmarks and passwords are kept.'
                Paths = [scriptblock]::Create("foreach (`$p in Get-WinWardenChromiumProfiles '$data') { Join-Path `$p 'History'; Join-Path `$p 'History-journal'; Join-Path `$p 'Visited Links'; Join-Path `$p 'Top Sites' }") })
    }
    $ffRoam = Join-Path $ad 'Mozilla\Firefox\Profiles'; $ffLocal = Join-Path $la 'Mozilla\Firefox\Profiles'
    $t.Add(@{ Id = 'Browser.Firefox.Cache'; Group = 'Browsers'; Name = 'Firefox: cache'; Process = 'firefox'; Note = 'Pages load slower once.'
            Paths = [scriptblock]::Create("Get-ChildItem -LiteralPath '$ffLocal' -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path `$_.FullName 'cache2' }") })
    $t.Add(@{ Id = 'Browser.Firefox.Cookies'; Group = 'Browsers'; Name = 'Firefox: cookies'; Process = 'firefox'; Note = 'You will be signed out of websites. (Firefox history is kept: it shares a file with bookmarks.)'
            Paths = [scriptblock]::Create("Get-ChildItem -LiteralPath '$ffRoam' -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path `$_.FullName 'cookies.sqlite'; Join-Path `$_.FullName 'cookies.sqlite-wal' }") })

    $t.Add(@{ Id = 'Win.Recent'; Group = 'Windows'; Name = 'Recent files list'; Note = 'Clears Quick access / Start recent items (not the files themselves).'
            Paths = [scriptblock]::Create("Get-ChildItem -LiteralPath '$(Join-Path $ad 'Microsoft\Windows\Recent')' -File -Filter *.lnk -ErrorAction SilentlyContinue | ForEach-Object { `$_.FullName }") })
    $t.Add(@{ Id = 'Win.JumpLists'; Group = 'Windows'; Name = 'Jump lists'; Note = 'Taskbar right-click recent lists are emptied (pinned items too).'
            Paths = [scriptblock]::Create("Join-Path '$ad' 'Microsoft\Windows\Recent\AutomaticDestinations'; Join-Path '$ad' 'Microsoft\Windows\Recent\CustomDestinations'") })
    $t.Add(@{ Id = 'Win.RunHistory'; Group = 'Windows'; Name = 'Run dialog history'; Registry = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU') })
    $t.Add(@{ Id = 'Win.TypedPaths'; Group = 'Windows'; Name = 'File Explorer address bar history'; Registry = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths') })
    $t.Add(@{ Id = 'Win.SearchHistory'; Group = 'Windows'; Name = 'File Explorer search history'; Registry = @('HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery') })
    $t.Add(@{ Id = 'Win.Clipboard'; Group = 'Windows'; Name = 'Clipboard history (Win+V)'; Note = 'Pinned clipboard items are kept.'
            Custom = { try { [Windows.ApplicationModel.DataTransfer.Clipboard, Windows.ApplicationModel.DataTransfer, ContentType = WindowsRuntime] | Out-Null; [void][Windows.ApplicationModel.DataTransfer.Clipboard]::ClearHistory(); 1 } catch { 0 } } })
    $t.Add(@{ Id = 'Win.Thumbnails'; Group = 'Windows'; Name = 'Thumbnail cache'; Note = 'Thumbnails are rebuilt when folders are opened. Files in use are skipped.'
            Paths = [scriptblock]::Create("Get-ChildItem -LiteralPath '$(Join-Path $la 'Microsoft\Windows\Explorer')' -File -Filter 'thumbcache_*.db' -ErrorAction SilentlyContinue | ForEach-Object { `$_.FullName }") })
    $t.Add(@{ Id = 'Win.ErrorReports'; Group = 'Windows'; Name = 'Windows error report archive'; Note = 'Crash reports already processed by Windows.'
            Paths = [scriptblock]::Create("Join-Path '$env:ProgramData' 'Microsoft\Windows\WER\ReportArchive'; Join-Path '$env:ProgramData' 'Microsoft\Windows\WER\ReportQueue'; Join-Path '$la' 'Microsoft\Windows\WER\ReportArchive'") })
    $t.Add(@{ Id = 'Win.DnsCache'; Group = 'Windows'; Name = 'DNS cache'; Note = 'The list of recently visited host names.'
            Custom = { $n = @(Get-DnsClientCache -ErrorAction SilentlyContinue).Count; Clear-DnsClientCache -ErrorAction SilentlyContinue; $n } })
    $t.Add(@{ Id = 'Win.RecycleBin'; Group = 'Windows'; Name = 'Recycle Bin'; Note = 'Deleted files can no longer be restored.'
            Custom = { Clear-RecycleBin -Force -ErrorAction SilentlyContinue; 1 } })
    return $t.ToArray()
}

function Get-WinWardenPathFiles {
    <# Expands a list of files/folders to existing files (folders recursively). #>
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if ($i.PSIsContainer) { Get-ChildItem -LiteralPath $p -Recurse -File -Force -ErrorAction SilentlyContinue }
        else { $i }
    }
}

function Measure-WinWardenCleanTarget {
    <# What a target would remove: Items, Bytes, and Blocked (reason it would be skipped). #>
    param([Parameter(Mandatory)]$Target)
    $blocked = ''
    if ($Target.Process -and (Get-Process -Name $Target.Process -ErrorAction SilentlyContinue)) { $blocked = "Close $($Target.Process) first" }
    $items = 0; $bytes = 0L
    if ($Target.Paths) {
        foreach ($f in Get-WinWardenPathFiles -Paths @(& $Target.Paths)) { $items++; $bytes += $f.Length }
    } elseif ($Target.Registry) {
        foreach ($k in $Target.Registry) { $p = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue; if ($p) { $items += @($p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }).Count } }
    } else { $items = -1 }   # custom targets cannot be measured in advance
    return [pscustomobject]@{ Id = $Target.Id; Group = $Target.Group; Name = $Target.Name; Items = $items; SizeMB = [math]::Round($bytes / 1MB, 1); Blocked = $blocked; Note = $Target.Note }
}

function Clear-WinWardenPaths {
    <# Deletes files under the given paths (folders are emptied but kept). Returns @{ Removed; Bytes; Skipped }. #>
    param([string[]]$Paths)
    $removed = 0; $bytes = 0L; $skipped = 0
    foreach ($f in @(Get-WinWardenPathFiles -Paths $Paths)) {
        $len = $f.Length
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++; $bytes += $len } catch { $skipped++ }
    }
    foreach ($p in $Paths) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Container)) {
            Get-ChildItem -LiteralPath $p -Recurse -Directory -Force -ErrorAction SilentlyContinue | Sort-Object { $_.FullName.Length } -Descending |
                Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) } | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    return [pscustomobject]@{ Removed = $removed; Bytes = $bytes; Skipped = $skipped }
}

function Invoke-WinWardenClean {
    <# Cleans the given target ids ('all' = every target). -DryRun only measures. Recorded as a Repair session. #>
    param([Parameter(Mandatory)][string[]]$Id, [switch]$DryRun)
    $all = @(Get-WinWardenCleanTargets)
    $targets = if ($Id -contains 'all') { $all } else { @($all | Where-Object { $_.Id -in $Id }) }
    $unknown = @($Id | Where-Object { $_ -ne 'all' -and $_ -notin $all.Id })
    if ($unknown) { throw "Unknown clean target(s): $($unknown -join ', '). Valid: $(($all.Id) -join ', ')" }
    if ($DryRun) { return @($targets | ForEach-Object { Measure-WinWardenCleanTarget -Target $_ }) }

    $session = New-WinWardenSession -Mode Repair -Items @($targets | ForEach-Object { "Clean:$($_.Id)" })
    $results = foreach ($t in $targets) {
        $m = Measure-WinWardenCleanTarget -Target $t
        if ($m.Blocked) {
            Write-WinWardenLog -Component 'Cleaner' -Level WARN -SessionId $session.Id -Message "$($t.Name): skipped ($($m.Blocked))."
            [pscustomobject]@{ Id = $t.Id; Name = $t.Name; Result = 'Skipped'; Removed = 0; FreedMB = 0; Detail = $m.Blocked }
            continue
        }
        $removed = 0; $bytes = 0L; $detail = ''
        try {
            if ($t.Paths) { $r = Clear-WinWardenPaths -Paths @(& $t.Paths); $removed = $r.Removed; $bytes = $r.Bytes; if ($r.Skipped) { $detail = "$($r.Skipped) file(s) in use were skipped" } }
            elseif ($t.Registry) {
                foreach ($k in $t.Registry) {
                    $p = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue
                    if ($p) { foreach ($v in $p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) { Remove-ItemProperty -LiteralPath $k -Name $v.Name -ErrorAction SilentlyContinue; $removed++ } }
                }
            } else { $removed = [int](& $t.Custom) }
            Write-WinWardenLog -Component 'Cleaner' -Level OK -SessionId $session.Id -Message "$($t.Name): removed $removed item(s), $([math]::Round($bytes / 1MB, 1)) MB."
            [pscustomobject]@{ Id = $t.Id; Name = $t.Name; Result = 'OK'; Removed = $removed; FreedMB = [math]::Round($bytes / 1MB, 1); Detail = $detail }
        } catch {
            Write-WinWardenLog -Component 'Cleaner' -Level ERROR -SessionId $session.Id -Message "$($t.Name): $($_.Exception.Message)"
            [pscustomobject]@{ Id = $t.Id; Name = $t.Name; Result = 'Error'; Removed = $removed; FreedMB = 0; Detail = $_.Exception.Message }
        }
    }
    $results = @($results)
    Add-WinWardenJournal -Session $session -Entry @{ Clean = $results }
    Update-WinWardenSession -Session $session -Set @{ Status = 'Completed'; Finished = (Get-Date).ToString('o'); Summary = @{ FreedMB = ($results | Measure-Object FreedMB -Sum).Sum } }
    return $results
}

function Test-WinWardenShredAllowed {
    <# Refuses system locations and whole profile/drive roots. #>
    param([string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    $deny = @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, $env:USERPROFILE, (Split-Path $env:USERPROFILE -Parent)) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }   # drive roots are refused below
    if ($full -match '^[A-Za-z]:$') { return $false }
    foreach ($d in $deny) {
        if ($full -ieq $d) { return $false }
        if ($d -notin @($env:USERPROFILE, (Split-Path $env:USERPROFILE -Parent), $env:ProgramData) -and $full.StartsWith($d + '\', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Remove-WinWardenSecureFile {
    <#
        Overwrites file contents with random data (-Passes times), renames the file to a random name, then deletes it.
        Folders are processed recursively. NOTE: on SSDs (wear levelling, TRIM) and on copy-on-write or cloud-synced
        folders, old copies may survive - full-disk encryption is the reliable protection there.
    #>
    param([Parameter(Mandatory)][string[]]$Path, [ValidateRange(1, 7)][int]$Passes = 1)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 1048576
    $done = 0; $failed = @()
    foreach ($p in $Path) {
        if (-not (Test-Path -LiteralPath $p)) { $failed += "$p (not found)"; continue }
        if (-not (Test-WinWardenShredAllowed -Path $p)) { throw "Refusing to shred a system or profile root: $p" }
        $files = @(Get-WinWardenPathFiles -Paths @($p))
        foreach ($f in $files) {
            try {
                $f.Attributes = 'Normal'
                $len = $f.Length
                for ($i = 0; $i -lt $Passes; $i++) {
                    $fs = [IO.File]::Open($f.FullName, 'Open', 'Write', 'None')
                    try {
                        $left = $len
                        while ($left -gt 0) { $n = [int][math]::Min($buf.Length, $left); $rng.GetBytes($buf); $fs.Write($buf, 0, $n); $left -= $n }
                        $fs.Flush($true)
                    } finally { $fs.Dispose() }
                }
                $tmp = Join-Path $f.DirectoryName ([guid]::NewGuid().ToString('N').Substring(0, 12) + '.tmp')
                [IO.File]::Move($f.FullName, $tmp)
                [IO.File]::WriteAllBytes($tmp, [byte[]]@())
                Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop
                $done++
            } catch { $failed += "$($f.FullName) ($($_.Exception.Message))" }
        }
        if ((Test-Path -LiteralPath $p -PathType Container)) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $rng.Dispose()
    Write-WinWardenLog -Component 'Shredder' -Level $(if ($failed) { 'WARN' } else { 'OK' }) -Message "Shredded $done file(s)$(if ($failed) { "; failed: $($failed -join '; ')" })."
    return [pscustomobject]@{ Shredded = $done; Failed = $failed }
}
