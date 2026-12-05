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
    # A profile folder that is a junction could lead anywhere (another user's data): it is never cleaned.
    return @(Get-ChildItem -LiteralPath $UserData -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { ($_.Name -eq 'Default' -or $_.Name -like 'Profile *') -and -not (Test-WinWardenLinkItem $_) } | ForEach-Object { $_.FullName })
}

function Resolve-WinWardenUserFolder {
    <#
        A shell folder read from another user's registry (which that user controls) is used only when it lies inside
        that user's profile; otherwise the default layout is used. Elevated cleaning must not follow a value pointing
        at an administrator's or another user's data.
    #>
    param([string]$Value, [Parameter(Mandatory)][string]$ProfilePath, [Parameter(Mandatory)][string]$Default)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $Default }
    try { $full = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($Value)).TrimEnd('\'); $root = [IO.Path]::GetFullPath($ProfilePath).TrimEnd('\') } catch { return $Default }
    if ($full -ieq $root -or $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) { return $full }
    return $Default
}

function Test-WinWardenPathThroughLink {
    <# True when the path itself or any existing folder above it is a junction or symbolic link. #>
    param([Parameter(Mandatory)][string]$Path)
    try { $cur = [IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $true }
    while ($cur -and $cur -notmatch '^[A-Za-z]:$') {
        $i = Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue
        if ($i -and (Test-WinWardenLinkItem $i)) { return $true }
        $cur = Split-Path -Parent $cur
    }
    return $false
}

function Initialize-WinWardenFileNative {
    if ('WinWarden.FileNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace WinWarden {
    public static class FileNative {
        [StructLayout(LayoutKind.Sequential)]
        struct Info {
            public uint Attributes; public uint C1, C2, A1, A2, W1, W2;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
        // Number of names (hard links) of the open file, or -1 when it cannot be read.
        public static int LinkCount(SafeFileHandle handle) {
            Info i;
            if (!GetFileInformationByHandle(handle, out i)) return -1;
            return (int)i.Links;
        }
    }
}
'@
}

function Get-WinWardenCleanUser {
    <#
        The person at the keyboard. WinWarden runs elevated, and when an administrator approves the UAC
        prompt with another account, this process's %LOCALAPPDATA% and HKCU belong to that account, not
        to the user whose traces should be cleaned. The owner of Explorer in this session is that user.
    #>
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $self = [pscustomobject]@{ Sid = $me; Profile = $env:USERPROFILE; Local = $env:LOCALAPPDATA; Roaming = $env:APPDATA; Hkcu = 'HKCU:'; Other = $false }
    try {
        $sess = (Get-Process -Id $PID).SessionId
        $ex = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop | Where-Object { $_.SessionId -eq $sess } | Select-Object -First 1
        if (-not $ex) { return $self }
        $sid = (Invoke-CimMethod -InputObject $ex -MethodName GetOwnerSid -ErrorAction Stop).Sid
        if (-not $sid -or $sid -eq $me) { return $self }
        $prof = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction Stop).ProfileImagePath
        if (-not $prof -or -not (Test-Path -LiteralPath "Registry::HKEY_USERS\$sid")) { return $self }
        # Shell folders of that user (they can be redirected), with the default layout as fallback.
        $sf = Get-ItemProperty "Registry::HKEY_USERS\$sid\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders" -ErrorAction SilentlyContinue
        $local = Resolve-WinWardenUserFolder -Value $(if ($sf) { $sf.'Local AppData' }) -ProfilePath $prof -Default (Join-Path $prof 'AppData\Local')
        $roam = Resolve-WinWardenUserFolder -Value $(if ($sf) { $sf.AppData }) -ProfilePath $prof -Default (Join-Path $prof 'AppData\Roaming')
        return [pscustomobject]@{ Sid = $sid; Profile = $prof; Local = $local; Roaming = $roam; Hkcu = "Registry::HKEY_USERS\$sid"; Other = $true }
    } catch { return $self }
}

function Get-WinWardenCleanTargets {
    <#
        Target definitions. Paths = scriptblock called with the target's Arg, returning files/folders to delete
        (folders are emptied, not removed). Paths are passed as data, never pasted into code, so any character
        in a profile path is safe. Registry = keys whose values are cleared. Custom = scriptblock doing the work.
    #>
    param($User = (Get-WinWardenCleanUser))
    $la = $User.Local; $ad = $User.Roaming; $hk = $User.Hkcu
    $chromium = @(
        @{ Key = 'Edge'; Name = 'Microsoft Edge'; Process = 'msedge'; Data = Join-Path $la 'Microsoft\Edge\User Data' },
        @{ Key = 'Chrome'; Name = 'Google Chrome'; Process = 'chrome'; Data = Join-Path $la 'Google\Chrome\User Data' },
        @{ Key = 'Brave'; Name = 'Brave'; Process = 'brave'; Data = Join-Path $la 'BraveSoftware\Brave-Browser\User Data' }
    )
    $sub = { param($a) foreach ($p in Get-WinWardenChromiumProfiles $a.Root) { foreach ($n in $a.Names) { Join-Path $p $n } } }
    $children = { param($a) Get-ChildItem -LiteralPath $a.Root -Directory -Force -ErrorAction SilentlyContinue | Where-Object { -not (Test-WinWardenLinkItem $_) } | ForEach-Object { foreach ($n in $a.Names) { Join-Path $_.FullName $n } } }
    $files = { param($a) Get-ChildItem -LiteralPath $a.Root -File -Filter $a.Filter -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName } }
    $list = { param($a) $a }
    $t = New-Object System.Collections.Generic.List[object]
    foreach ($b in $chromium) {
        $t.Add(@{ Id = "Browser.$($b.Key).Cache"; Group = 'Browsers'; Name = "$($b.Name): cache"; Process = $b.Process; Note = 'Pages load slower once.'
                Paths = $sub; Arg = @{ Root = $b.Data; Names = @('Cache', 'Code Cache', 'GPUCache') } })
        $t.Add(@{ Id = "Browser.$($b.Key).Cookies"; Group = 'Browsers'; Name = "$($b.Name): cookies"; Process = $b.Process; Note = 'You will be signed out of websites.'
                Paths = $sub; Arg = @{ Root = $b.Data; Names = @('Network\Cookies', 'Network\Cookies-journal') } })
        $t.Add(@{ Id = "Browser.$($b.Key).History"; Group = 'Browsers'; Name = "$($b.Name): browsing history"; Process = $b.Process; Note = 'Bookmarks and passwords are kept.'
                Paths = $sub; Arg = @{ Root = $b.Data; Names = @('History', 'History-journal', 'Visited Links', 'Top Sites') } })
    }
    $t.Add(@{ Id = 'Browser.Firefox.Cache'; Group = 'Browsers'; Name = 'Firefox: cache'; Process = 'firefox'; Note = 'Pages load slower once.'
            Paths = $children; Arg = @{ Root = (Join-Path $la 'Mozilla\Firefox\Profiles'); Names = @('cache2') } })
    $t.Add(@{ Id = 'Browser.Firefox.Cookies'; Group = 'Browsers'; Name = 'Firefox: cookies'; Process = 'firefox'; Note = 'You will be signed out of websites. (Firefox history is kept: it shares a file with bookmarks.)'
            Paths = $children; Arg = @{ Root = (Join-Path $ad 'Mozilla\Firefox\Profiles'); Names = @('cookies.sqlite', 'cookies.sqlite-wal') } })

    $t.Add(@{ Id = 'Win.Recent'; Group = 'Windows'; Name = 'Recent files list'; Note = 'Clears Quick access / Start recent items (not the files themselves).'
            Paths = $files; Arg = @{ Root = (Join-Path $ad 'Microsoft\Windows\Recent'); Filter = '*.lnk' } })
    $t.Add(@{ Id = 'Win.JumpLists'; Group = 'Windows'; Name = 'Jump lists'; Note = 'Taskbar right-click recent lists are emptied (pinned items too).'
            Paths = $list; Arg = @((Join-Path $ad 'Microsoft\Windows\Recent\AutomaticDestinations'), (Join-Path $ad 'Microsoft\Windows\Recent\CustomDestinations')) })
    $t.Add(@{ Id = 'Win.RunHistory'; Group = 'Windows'; Name = 'Run dialog history'; Registry = @("$hk\Software\Microsoft\Windows\CurrentVersion\Explorer\RunMRU") })
    $t.Add(@{ Id = 'Win.TypedPaths'; Group = 'Windows'; Name = 'File Explorer address bar history'; Registry = @("$hk\Software\Microsoft\Windows\CurrentVersion\Explorer\TypedPaths") })
    $t.Add(@{ Id = 'Win.SearchHistory'; Group = 'Windows'; Name = 'File Explorer search history'; Registry = @("$hk\Software\Microsoft\Windows\CurrentVersion\Explorer\WordWheelQuery") })
    $t.Add(@{ Id = 'Win.Clipboard'; Group = 'Windows'; Name = 'Clipboard history (Win+V)'; Note = 'Pinned clipboard items are kept.'
            Custom = { try { [Windows.ApplicationModel.DataTransfer.Clipboard, Windows.ApplicationModel.DataTransfer, ContentType = WindowsRuntime] | Out-Null; [void][Windows.ApplicationModel.DataTransfer.Clipboard]::ClearHistory(); 1 } catch { 0 } } })
    $t.Add(@{ Id = 'Win.Thumbnails'; Group = 'Windows'; Name = 'Thumbnail cache'; Note = 'Thumbnails are rebuilt when folders are opened. Files in use are skipped.'
            Paths = $files; Arg = @{ Root = (Join-Path $la 'Microsoft\Windows\Explorer'); Filter = 'thumbcache_*.db' } })
    $pd = [Environment]::GetFolderPath('CommonApplicationData')
    $t.Add(@{ Id = 'Win.ErrorReports'; Group = 'Windows'; Name = 'Windows error report archive'; Note = 'Crash reports already processed by Windows.'
            Paths = $list; Arg = @((Join-Path $pd 'Microsoft\Windows\WER\ReportArchive'), (Join-Path $pd 'Microsoft\Windows\WER\ReportQueue'), (Join-Path $la 'Microsoft\Windows\WER\ReportArchive')) })
    $t.Add(@{ Id = 'Win.DnsCache'; Group = 'Windows'; Name = 'DNS cache'; Note = 'The list of recently visited host names.'
            Custom = { $n = @(Get-DnsClientCache -ErrorAction SilentlyContinue).Count; Clear-DnsClientCache -ErrorAction SilentlyContinue; $n } })
    $t.Add(@{ Id = 'Win.RecycleBin'; Group = 'Windows'; Name = 'Recycle Bin'; Note = 'Deleted files can no longer be restored.'
            Custom = { Clear-RecycleBin -Force -ErrorAction SilentlyContinue; 1 } })
    return $t.ToArray()
}

function Get-WinWardenTargetPaths {
    param([Parameter(Mandatory)]$Target)
    return @(& $Target.Paths $Target.Arg)
}

function Test-WinWardenLinkItem {
    <# Junctions and symbolic links (cloud placeholders such as OneDrive files are not links). #>
    param($Item)
    return [bool]($Item -and ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) -and $Item.LinkType -in 'Junction', 'SymbolicLink')
}

function Get-WinWardenTreeFiles {
    <# Files under a folder, never following junctions or symbolic links. #>
    param([Parameter(Mandatory)][string]$Dir)
    foreach ($c in Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue) {
        if (Test-WinWardenLinkItem $c) { continue }
        if ($c.PSIsContainer) { Get-WinWardenTreeFiles -Dir $c.FullName } else { $c }
    }
}

function Get-WinWardenTreeDirs {
    param([Parameter(Mandatory)][string]$Dir)
    foreach ($c in Get-ChildItem -LiteralPath $Dir -Directory -Force -ErrorAction SilentlyContinue) {
        if (Test-WinWardenLinkItem $c) { continue }
        $c; Get-WinWardenTreeDirs -Dir $c.FullName
    }
}

function Get-WinWardenPathFiles {
    <# Expands a list of files/folders to existing files (folders recursively). Links are never followed. #>
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        # A junction anywhere on the way (not only the last part) would lead the deletion somewhere else.
        if (Test-WinWardenPathThroughLink -Path $p) {
            Write-WinWardenLog -Component 'Cleaner' -Level WARN -Message "Skipped $p : it goes through a junction or symbolic link."
            continue
        }
        $i = Get-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        if (-not $i -or (Test-WinWardenLinkItem $i)) { continue }
        if ($i.PSIsContainer) { Get-WinWardenTreeFiles -Dir $i.FullName }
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
        foreach ($f in Get-WinWardenPathFiles -Paths (Get-WinWardenTargetPaths -Target $Target)) { $items++; $bytes += $f.Length }
    } elseif ($Target.Registry) {
        foreach ($k in $Target.Registry) { $p = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue; if ($p) { $items += @($p.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }).Count } }
    } else { $items = -1 }   # custom targets cannot be measured in advance
    return [pscustomobject]@{ Id = $Target.Id; Group = $Target.Group; Name = $Target.Name; Items = $items; SizeMB = [math]::Round($bytes / 1MB, 1); Blocked = $blocked; Note = $Target.Note }
}

function Clear-WinWardenPaths {
    <# Deletes files under the given paths (folders are emptied but kept). Returns @{ Removed; Bytes; Skipped }. #>
    param([string[]]$Paths)
    $removed = 0; $bytes = 0L; $skipped = 0; $safeDir = @{}
    foreach ($f in @(Get-WinWardenPathFiles -Paths $Paths)) {
        $len = $f.Length
        # Checked again right before deleting (once per folder): a folder swapped for a junction after the listing is skipped.
        $dir = $f.DirectoryName
        if (-not $safeDir.ContainsKey($dir)) { $safeDir[$dir] = -not (Test-WinWardenPathThroughLink -Path $dir) }
        if (-not $safeDir[$dir]) { $skipped++; continue }
        try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $removed++; $bytes += $len } catch { $skipped++ }
    }
    foreach ($p in $Paths) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Container) -and -not (Test-WinWardenPathThroughLink -Path $p)) {
            Get-WinWardenTreeDirs -Dir $p | Sort-Object { $_.FullName.Length } -Descending |
                Where-Object { -not (Get-ChildItem -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue) } | ForEach-Object { try { [IO.Directory]::Delete($_.FullName, $false) } catch { } }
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
            if ($t.Paths) { $r = Clear-WinWardenPaths -Paths (Get-WinWardenTargetPaths -Target $t); $removed = $r.Removed; $bytes = $r.Bytes; if ($r.Skipped) { $detail = "$($r.Skipped) file(s) in use were skipped" } }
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

function Resolve-WinWardenShredPath {
    <#
        One absolute path, resolved exactly once against the PowerShell location (relative paths), and
        used for both the safety check and the deletion. Only local drive paths are accepted.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if ($full -notmatch '^[A-Za-z]:\\') { throw "Only files on a local drive can be shredded: $Path" }
    return [IO.Path]::GetFullPath($full).TrimEnd('\')
}

function Test-WinWardenShredAllowed {
    <#
        Refuses system locations, other users' data, shared folders, whole profile/known folders, and any
        path that goes through a junction or symbolic link (it could point anywhere). Relative paths are
        resolved like Resolve-WinWardenShredPath does, i.e. exactly as the shredder will.
    #>
    param([Parameter(Mandatory)][string]$Path)
    try { $full = Resolve-WinWardenShredPath -Path $Path } catch { return $false }
    if ($full -match '^[A-Za-z]:$') { return $false }
    $under = { param($p, $root) [bool]($root -and ($p -ieq $root.TrimEnd('\') -or $p.StartsWith($root.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase))) }
    # 1) System and program folders, entirely.
    foreach ($d in @($env:SystemRoot, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, (Join-Path $env:SystemDrive 'Recovery'), (Join-Path $env:SystemDrive '$Recycle.Bin'), (Join-Path $env:SystemDrive 'System Volume Information'))) {
        if (& $under $full $d) { return $false }
    }
    # 2) ProgramData: itself, any application's whole folder, and Microsoft's data entirely.
    $pd = [Environment]::GetFolderPath('CommonApplicationData').TrimEnd('\')
    if ($full -ieq $pd -or (Split-Path -Parent $full) -ieq $pd -or (& $under $full (Join-Path $pd 'Microsoft'))) { return $false }
    # 3) Profiles: the Users folder, every profile root, Public and Default, and other users' data.
    $profRoot = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue).ProfilesDirectory
    $profRoot = if ($profRoot) { [Environment]::ExpandEnvironmentVariables($profRoot).TrimEnd('\') } else { Split-Path -Parent $env:USERPROFILE }
    if ($full -ieq $profRoot) { return $false }
    $mine = @(@($env:USERPROFILE, (Get-WinWardenCleanUser).Profile) | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') } | Select-Object -Unique)
    if (& $under $full $profRoot) {
        if (-not @($mine | Where-Object { & $under $full $_ }).Count) { return $false }   # Public, Default or another user
        foreach ($m in $mine) {
            if ($full -ieq $m) { return $false }
            foreach ($k in 'AppData', 'AppData\Local', 'AppData\Roaming', 'AppData\LocalLow', 'Desktop', 'Documents', 'Downloads', 'Pictures', 'Music', 'Videos', 'OneDrive', 'Favorites', 'Contacts', 'Saved Games', 'Searches', 'Links') {
                if ($full -ieq (Join-Path $m $k)) { return $false }
            }
        }
    }
    foreach ($k in 'Desktop', 'MyDocuments', 'UserProfile', 'ApplicationData', 'LocalApplicationData', 'MyPictures', 'MyMusic', 'MyVideos') {
        $kf = [Environment]::GetFolderPath($k)
        if ($kf -and $full -ieq $kf.TrimEnd('\')) { return $false }
    }
    # 4) No junction or symbolic link on the way: the checks above would be about the wrong place.
    $cur = $full
    while ($cur -and $cur -notmatch '^[A-Za-z]:\\?$') {
        if (Test-WinWardenLinkItem (Get-Item -LiteralPath $cur -Force -ErrorAction SilentlyContinue)) { return $false }
        $cur = Split-Path -Parent $cur
    }
    return $true
}

function Remove-WinWardenEmptyTree {
    <# Removes a folder after its files were shredded: links inside are removed as links, never followed. #>
    param([Parameter(Mandatory)][string]$Dir)
    foreach ($c in Get-ChildItem -LiteralPath $Dir -Force -ErrorAction SilentlyContinue) {
        if (Test-WinWardenLinkItem $c) {
            try { if ($c.PSIsContainer) { [IO.Directory]::Delete($c.FullName, $false) } else { [IO.File]::Delete($c.FullName) } } catch { }
        } elseif ($c.PSIsContainer) { Remove-WinWardenEmptyTree -Dir $c.FullName }
    }
    try { [IO.Directory]::Delete($Dir, $false) } catch { }
}

function Remove-WinWardenSecureFile {
    <#
        Overwrites file contents with random data (-Passes times), renames the file to a random name, then deletes it.
        Folders are processed recursively (links inside are not followed). NOTE: on SSDs (wear levelling, TRIM) and on
        copy-on-write or cloud-synced folders, old copies may survive - full-disk encryption is the reliable protection there.
    #>
    param([Parameter(Mandatory)][string[]]$Path, [ValidateRange(1, 7)][int]$Passes = 1)
    # Every path is resolved and checked before anything is touched, and the resolved path is what gets deleted.
    $resolved = foreach ($p in $Path) {
        $full = Resolve-WinWardenShredPath -Path $p
        if (-not (Test-WinWardenShredAllowed -Path $full)) { throw "Refusing to shred a protected location: $full" }
        $full
    }
    Initialize-WinWardenFileNative
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 1048576
    $done = 0; $failed = @()
    foreach ($p in @($resolved)) {
        if (-not (Test-Path -LiteralPath $p)) { $failed += "$p (not found)"; continue }
        $files = @(Get-WinWardenPathFiles -Paths @($p))
        foreach ($f in $files) {
            try {
                if (Test-WinWardenPathThroughLink -Path $f.DirectoryName) { $failed += "$($f.FullName) (a folder on the way is now a link; not touched)"; continue }
                # A file with another hard link shares its content with a name elsewhere (possibly outside this folder):
                # overwriting would destroy that file too. Checked on an open handle, before attributes or data change.
                $rh = [IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
                try { $links = [WinWarden.FileNative]::LinkCount($rh.SafeFileHandle) } finally { $rh.Dispose() }
                if ($links -ne 1) { $failed += "$($f.FullName) ($(if ($links -gt 1) { "has $($links - 1) other hard link(s)" } else { 'link count unknown' }); not overwritten)"; continue }
                $f.Attributes = 'Normal'
                $len = $f.Length
                for ($i = 0; $i -lt $Passes; $i++) {
                    $fs = [IO.File]::Open($f.FullName, 'Open', 'Write', 'None')
                    try {
                        # Again on the handle that writes: a hard link created after the first check stops the overwrite.
                        if ([WinWarden.FileNative]::LinkCount($fs.SafeFileHandle) -ne 1) { throw 'a hard link was added during shredding; not overwritten' }
                        $left = $len
                        while ($left -gt 0) { $n = [int][math]::Min($buf.Length, $left); $rng.GetBytes($buf); $fs.Write($buf, 0, $n); $left -= $n }
                        $fs.Flush($true)
                        # Emptied through the same checked handle on the last pass, never through the path afterwards.
                        if ($i -eq $Passes - 1) { $fs.SetLength(0); $fs.Flush($true) }
                    } finally { $fs.Dispose() }
                }
                $tmp = Join-Path $f.DirectoryName ([guid]::NewGuid().ToString('N').Substring(0, 12) + '.tmp')
                [IO.File]::Move($f.FullName, $tmp)
                Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop
                $done++
            } catch { $failed += "$($f.FullName) ($($_.Exception.Message))" }
        }
        if (Test-Path -LiteralPath $p -PathType Container) { Remove-WinWardenEmptyTree -Dir $p }
    }
    $rng.Dispose()
    Write-WinWardenLog -Component 'Shredder' -Level $(if ($failed) { 'WARN' } else { 'OK' }) -Message "Shredded $done file(s)$(if ($failed) { "; failed: $($failed -join '; ')" })."
    return [pscustomobject]@{ Shredded = $done; Failed = $failed }
}
