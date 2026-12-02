<#
    Modules/Update.ps1 : self-update from GitHub releases.

    Privacy first: nothing is contacted unless you press "Check for updates", run -CheckUpdate / -Update,
    or enable "Check for updates when WinWarden opens" in Settings (off by default).
    The downloaded script must match the SHA-256 published in the same release's SHA256SUMS.txt and must
    parse as valid PowerShell before it replaces the running copy (the old one is kept as .bak).
#>

$script:WinWardenRepo = 'aelatar92/WinWarden'

function Compare-WinWardenVersion {
    <# -1 if A < B, 0 if equal, 1 if A > B. Accepts 'v1.2.3' or '1.2.3'. #>
    param([Parameter(Mandatory)][string]$A, [Parameter(Mandatory)][string]$B)
    $va = [version]($A.TrimStart('v', 'V')); $vb = [version]($B.TrimStart('v', 'V'))
    return $va.CompareTo($vb)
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

function Test-WinWardenUpdatePackage {
    <# Verifies a downloaded package folder: hash matches SHA256SUMS.txt and the script parses. Throws on failure. #>
    param([Parameter(Mandatory)][string]$Folder)
    $ps1 = Join-Path $Folder 'WinWarden.ps1'; $sums = Join-Path $Folder 'SHA256SUMS.txt'
    if (-not (Test-Path $ps1) -or -not (Test-Path $sums)) { throw 'Release is missing WinWarden.ps1 or SHA256SUMS.txt.' }
    $expected = ((Get-Content $sums | Where-Object { $_ -match 'WinWarden\.ps1' } | Select-Object -First 1) -split '\s+')[0]
    $actual = (Get-FileHash $ps1 -Algorithm SHA256).Hash
    if (-not $expected -or $expected -ne $actual) { throw "SHA-256 mismatch (expected $expected, got $actual). Update aborted." }
    $t = $null; $e = $null
    [void][Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$t, [ref]$e)
    if ($e) { throw "Downloaded script has syntax errors: $($e[0].Message)" }
    if (-not (Select-String -LiteralPath $ps1 -Pattern 'WinWardenCatalogHashExpected' -SimpleMatch -Quiet)) { throw 'Downloaded file is not a WinWarden build.' }
    return $actual
}

function Update-WinWarden {
    <# Downloads, verifies and installs the latest release next to the running script. #>
    param([switch]$Force)
    if (-not $script:WinWardenCompiledPath -or -not (Test-Path $script:WinWardenCompiledPath)) {
        throw 'Self-update works with the released single-file WinWarden.ps1. In a source checkout use: git pull'
    }
    $info = Test-WinWardenUpdate
    if (-not $info.Available -and -not $Force) { Write-WinWardenLog -Component 'Update' -Level OK -Message "Already up to date ($($info.Current))."; return $info }
    $tmp = Join-Path $env:TEMP ('WinWarden-update-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $tmp -Force | Out-Null
    try {
        foreach ($n in 'WinWarden.ps1', 'WinWarden.cmd', 'SHA256SUMS.txt') {
            if (-not $info.Release.Assets[$n]) { if ($n -eq 'WinWarden.cmd') { continue } else { throw "Release asset $n not found." } }
            Invoke-WebRequest -Uri $info.Release.Assets[$n] -OutFile (Join-Path $tmp $n) -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'WinWarden-Updater' }
        }
        $hash = Test-WinWardenUpdatePackage -Folder $tmp
        $dir = Split-Path $script:WinWardenCompiledPath -Parent
        Copy-Item -LiteralPath $script:WinWardenCompiledPath -Destination "$script:WinWardenCompiledPath.bak" -Force
        Copy-Item -LiteralPath (Join-Path $tmp 'WinWarden.ps1') -Destination $script:WinWardenCompiledPath -Force
        if (Test-Path (Join-Path $tmp 'WinWarden.cmd')) { Copy-Item -LiteralPath (Join-Path $tmp 'WinWarden.cmd') -Destination (Join-Path $dir 'WinWarden.cmd') -Force }
        # Keep the copy used by scheduled tasks in sync.
        $bin = Join-Path (Get-WinWardenDataPath) 'bin\WinWarden.ps1'
        if (Test-Path $bin) { Copy-Item -LiteralPath (Join-Path $tmp 'WinWarden.ps1') -Destination $bin -Force }
        Write-WinWardenLog -Component 'Update' -Level OK -Message "Updated $($info.Current) -> $($info.Latest) (SHA-256 $hash verified). Restart WinWarden to use it."
        return [pscustomobject]@{ Current = $info.Current; Latest = $info.Latest; Available = $false; Updated = $true; Url = $info.Url }
    } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}
