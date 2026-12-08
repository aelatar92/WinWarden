<#
    Modules/Update.ps1 : self-update from GitHub releases.

    Privacy first: nothing is contacted unless you press "Check for updates", run -CheckUpdate / -Update,
    or enable "Check for updates when WinWarden opens" in Settings (off by default).
    The downloaded files (WinWarden.ps1 and WinWarden.cmd) must match the SHA-256 values in the same
    release's SHA256SUMS.txt and the script must parse as valid PowerShell before it replaces the running
    copy (the old one is kept as .bak). This proves the download is intact; it is not a signature: whoever
    could replace the release files could replace SHA256SUMS.txt too.
#>

$script:WinWardenRepo = 'aelatar92/WinWarden'

function Compare-WinWardenVersion {
    <#
        -1 if A < B, 0 if equal, 1 if A > B. Accepts 'v1.2.3', '1.2.3' and pre-release suffixes such as
        '1.2.0-beta.1': a pre-release is lower than the release with the same number (1.2.0-beta.1 < 1.2.0).
        Two pre-releases of the same number compare by their suffix text.
    #>
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    $va = ConvertTo-WinWardenVersion $A; $vb = ConvertTo-WinWardenVersion $B
    $c = $va.CompareTo($vb)
    if ($c -ne 0) { return [Math]::Sign($c) }
    $pa = Get-WinWardenVersionSuffix $A; $pb = Get-WinWardenVersionSuffix $B
    if ($pa -eq $pb) { return 0 }
    if (-not $pa) { return 1 }
    if (-not $pb) { return -1 }
    return [Math]::Sign([string]::CompareOrdinal($pa, $pb))
}

function Get-WinWardenVersionSuffix {
    param([string]$Text)
    $m = [regex]::Match($Text.Trim(), '^[vV]?\d+(?:\.\d+){1,3}-(.+)$')
    if ($m.Success) { return $m.Groups[1].Value }
    return ''
}

function ConvertTo-WinWardenVersion {
    param([Parameter(Mandatory)][string]$Text)
    $m = [regex]::Match($Text.Trim(), '^[vV]?(\d+(?:\.\d+){1,3})')
    if (-not $m.Success) { throw "Not a version number: '$Text'" }
    return [version]$m.Groups[1].Value
}

function Read-WinWardenHashList {
    <# SHA256SUMS.txt -> @{ 'WinWarden.ps1' = 'ABC...' }. Exact file names only ('*' binary marker allowed). #>
    param([Parameter(Mandatory)][string]$Path)
    $h = @{}
    foreach ($l in Get-Content -LiteralPath $Path) {
        $m = [regex]::Match($l, '^\s*([0-9A-Fa-f]{64})\s+\*?(.+?)\s*$')
        if ($m.Success) { $h[$m.Groups[2].Value] = $m.Groups[1].Value.ToUpperInvariant() }
    }
    return $h
}

function Get-WinWardenLatestRelease {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $r = Invoke-RestMethod -Uri "https://api.github.com/repos/$script:WinWardenRepo/releases/latest" -Headers @{ 'User-Agent' = 'WinWarden-Updater'; Accept = 'application/vnd.github+json' } -TimeoutSec 20
    $assets = @{}; foreach ($a in @($r.assets)) { $assets[$a.name] = $a.browser_download_url }
    return [pscustomobject]@{ Version = $r.tag_name.TrimStart('v', 'V'); Tag = $r.tag_name; Url = $r.html_url; Published = $r.published_at; Assets = $assets; Notes = [string]$r.body }
}

function Test-WinWardenUpdate {
    <# Returns { Current; Latest; Available; Url } (network call). #>
    $l = Get-WinWardenLatestRelease
    $avail = (Compare-WinWardenVersion -A $l.Version -B $script:WinWardenVersion) -gt 0
    Write-WinWardenLog -Component 'Update' -Message "Current $script:WinWardenVersion, latest $($l.Version)$(if ($avail) { ' - update available' })."
    return [pscustomobject]@{ Current = $script:WinWardenVersion; Latest = $l.Version; Available = $avail; Url = $l.Url; Release = $l }
}

function Get-WinWardenSha256 {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    $h = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($h.ComputeHash($Bytes))).Replace('-', '') } finally { $h.Dispose() }
}

function Test-WinWardenUpdatePackage {
    <#
        Verifies a downloaded package folder: hash matches SHA256SUMS.txt and the script parses. Throws on failure.
        Each file is read ONCE; the verified bytes are returned and are what gets installed, so nothing can swap the
        download in %TEMP% between the check and the copy. Returns { Hash; Script (bytes); Launcher (bytes or $null) }.
    #>
    param([Parameter(Mandatory)][string]$Folder)
    $ps1 = Join-Path $Folder 'WinWarden.ps1'; $sums = Join-Path $Folder 'SHA256SUMS.txt'
    if (-not (Test-Path $ps1) -or -not (Test-Path $sums)) { throw 'Release is missing WinWarden.ps1 or SHA256SUMS.txt.' }
    $list = Read-WinWardenHashList -Path $sums
    $expected = $list['WinWarden.ps1']
    $bytes = [IO.File]::ReadAllBytes($ps1)
    $actual = Get-WinWardenSha256 -Bytes $bytes
    if (-not $expected -or $expected -ne $actual) { throw "SHA-256 mismatch for WinWarden.ps1 (expected $expected, got $actual). Update aborted." }
    $cmd = Join-Path $Folder 'WinWarden.cmd'
    $cmdBytes = $null
    if (Test-Path -LiteralPath $cmd) {
        $cmdBytes = [IO.File]::ReadAllBytes($cmd)
        $ce = $list['WinWarden.cmd']; $ca = Get-WinWardenSha256 -Bytes $cmdBytes
        if (-not $ce -or $ce -ne $ca) { throw "SHA-256 mismatch for WinWarden.cmd (expected $ce, got $ca). Update aborted." }
    }
    $text = [Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xFEFF)
    $t = $null; $e = $null
    [void][Management.Automation.Language.Parser]::ParseInput($text, [ref]$t, [ref]$e)
    if ($e) { throw "Downloaded script has syntax errors: $($e[0].Message)" }
    if (-not $text.Contains('WinWardenCatalogHashExpected')) { throw 'Downloaded file is not a WinWarden build.' }
    return [pscustomobject]@{ Hash = $actual; Script = $bytes; Launcher = $cmdBytes }
}

function Update-WinWarden {
    <# Downloads, verifies and installs the latest release next to the running script. #>
    param([switch]$Force)
    if (-not $script:WinWardenCompiledPath -or -not (Test-Path $script:WinWardenCompiledPath)) {
        throw 'Self-update works with the released single-file WinWarden.ps1. In a source checkout use: git pull'
    }
    $info = Test-WinWardenUpdate
    # -Force reinstalls the same version; it never installs an older one (e.g. a release that was pulled back).
    if (-not $info.Latest) { throw 'The latest release could not be determined. Nothing was changed.' }
    if ((Compare-WinWardenVersion -A $info.Latest -B $info.Current) -lt 0) { throw "The newest release ($($info.Latest)) is older than this version ($($info.Current)). WinWarden does not downgrade itself." }
    if (-not $info.Available -and -not $Force) { Write-WinWardenLog -Component 'Update' -Level OK -Message "Already up to date ($($info.Current))."; return $info }
    # Downloaded into the data folder, not %TEMP%: elevated, it is writable by Administrators/SYSTEM only, so no program
    # running as the signed-in user can replace the files (or SHA256SUMS.txt) before they are checked.
    $tmp = Join-Path (Get-WinWardenDataPath) ('update-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        foreach ($n in 'SHA256SUMS.txt', 'WinWarden.ps1', 'WinWarden.cmd') {
            if (-not $info.Release.Assets[$n]) { if ($n -eq 'WinWarden.cmd') { continue } else { throw "Release asset $n not found." } }
            Invoke-WebRequest -Uri $info.Release.Assets[$n] -OutFile (Join-Path $tmp $n) -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'WinWarden-Updater' }
        }
        # Releases before 1.1.1 listed only WinWarden.ps1: their launcher is not installed rather than trusted unverified.
        if ((Test-Path (Join-Path $tmp 'WinWarden.cmd')) -and -not (Read-WinWardenHashList -Path (Join-Path $tmp 'SHA256SUMS.txt'))['WinWarden.cmd']) {
            Remove-Item -LiteralPath (Join-Path $tmp 'WinWarden.cmd') -Force
            Write-WinWardenLog -Component 'Update' -Level WARN -Message 'WinWarden.cmd has no SHA-256 in this release, so the existing launcher is kept.'
        }
        $pkg = Test-WinWardenUpdatePackage -Folder $tmp
        $hash = $pkg.Hash
        $dir = Split-Path $script:WinWardenCompiledPath -Parent
        Copy-Item -LiteralPath $script:WinWardenCompiledPath -Destination "$script:WinWardenCompiledPath.bak" -Force
        # The verified bytes are written; the files in %TEMP% are not read again.
        Write-WinWardenFileAtomic -Path $script:WinWardenCompiledPath -Bytes $pkg.Script
        if ($pkg.Launcher) { Write-WinWardenFileAtomic -Path (Join-Path $dir 'WinWarden.cmd') -Bytes $pkg.Launcher }
        # Keep the copy used by scheduled tasks in sync (deleted first: a replaced file keeps its owner).
        $bin = Join-Path (Get-WinWardenDataPath) 'bin\WinWarden.ps1'
        if (Test-Path -LiteralPath $bin) {
            # Replaced in one step, so the scheduled tasks always find a complete copy. A copy owned by another account
            # is deleted first (a replaced file keeps its owner, and with it that owner's rights).
            if (-not (Test-WinWardenTrustedItem -Path $bin)) { Remove-Item -LiteralPath $bin -Force }
            Write-WinWardenFileAtomic -Path $bin -Bytes $pkg.Script
        }
        Write-WinWardenLog -Component 'Update' -Level OK -Message "Updated $($info.Current) -> $($info.Latest) (SHA-256 $hash verified). Restart WinWarden to use it."
        return [pscustomobject]@{ Current = $info.Current; Latest = $info.Latest; Available = $false; Updated = $true; Url = $info.Url }
    } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
