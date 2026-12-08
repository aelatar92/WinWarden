<#
    WinWarden
    Core/Common.ps1 : shared paths, resource loading and small helpers.

    All code must stay compatible with Windows PowerShell 5.1 AND PowerShell 7
    (no ternary, no null-coalescing, no pipeline chain operators).
#>

$script:WinWardenVersion = '1.1.4'

# Root of the source tree when running from src\ (dev mode). In the compiled build this
# is the folder that holds WinWarden.ps1, and resources come from $script:WinWardenEmbedded instead.
if (-not $script:WinWardenRoot) { $script:WinWardenRoot = Split-Path -Parent $PSScriptRoot }

# Embedded resources (filled by build\Build.ps1). Key = relative path, value = base64 UTF-8 text.
if (-not $script:WinWardenEmbedded) { $script:WinWardenEmbedded = @{} }

#region Data folder and its permissions ------------------------------------------------------------
# Elevated runs keep their state in %ProgramData%\WinWarden, which is locked to Administrators and
# SYSTEM: sessions and snapshots drive Undo, and bin\ holds scripts that scheduled tasks run elevated.
# Anything in there owned by another account was planted by a standard user and is never trusted.
$script:WinWardenTrustedOwners = @('S-1-5-32-544', 'S-1-5-18', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
$script:WinWardenDataRootReady = $null

function Test-WinWardenReparsePoint {
    <# True for a junction, symbolic link or other reparse point (where the path really leads is decided elsewhere). #>
    param([Parameter(Mandatory)][string]$Path)
    $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    return [bool]($i -and ($i.Attributes -band [IO.FileAttributes]::ReparsePoint))
}

function Grant-WinWardenAdminAccess {
    <# Elevated: Administrators take ownership of ONE item (never a link: that would act on its target) and get full control. #>
    param([Parameter(Mandatory)][string]$Path)
    if ((Test-WinWardenReparsePoint -Path $Path) -or -not (Test-WinWardenAdmin)) { return }
    & { $ErrorActionPreference = 'Continue'; & takeown.exe /F $Path /A 2>&1 | Out-Null; & icacls.exe $Path /grant '*S-1-5-32-544:(F)' /C /Q 2>&1 | Out-Null }
}

function Remove-WinWardenTreeNoFollow {
    <#
        Deletes a file or folder tree. Junctions and symbolic links inside it are removed as links, never followed.
        -Seize (elevated): every item is taken over by Administrators first, so permissions set by another account
        (e.g. denying Administrators) cannot keep a planted item in place.
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Seize)
    $i = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not $i) { return }
    if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        if ($i.PSIsContainer) { [IO.Directory]::Delete($i.FullName, $false) } else { [IO.File]::Delete($i.FullName) }
        return
    }
    if ($Seize) { Grant-WinWardenAdminAccess -Path $i.FullName }
    if (-not $i.PSIsContainer) { [IO.File]::SetAttributes($i.FullName, [IO.FileAttributes]::Normal); [IO.File]::Delete($i.FullName); return }
    foreach ($c in Get-ChildItem -LiteralPath $i.FullName -Force -ErrorAction SilentlyContinue) { Remove-WinWardenTreeNoFollow -Path $c.FullName -Seize:$Seize }
    [IO.Directory]::Delete($i.FullName, $false)
}

function Get-WinWardenTreeItems {
    <# Every file and folder under a folder; links are listed but never entered. #>
    param([Parameter(Mandatory)][string]$Path)
    foreach ($c in Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue) {
        $c
        if ($c.PSIsContainer -and -not ($c.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Get-WinWardenTreeItems -Path $c.FullName }
    }
}

function New-WinWardenLockedAcl {
    <#
        A complete, protected DACL: full control for the given SIDs (default Administrators and SYSTEM) and nothing else.
        It REPLACES the existing one: 'icacls /grant:r' only replaced the entries it named, so an 'Everyone: Modify'
        added by whoever created the folder first survived, and that account could swap scripts run elevated.
    #>
    param([string[]]$Sid = @('S-1-5-32-544', 'S-1-5-18'))
    $sec = New-Object Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    foreach ($s in $Sid) {
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $s), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    return $sec
}

function Reset-WinWardenChildAcl {
    <#
        Everything under a locked folder inherits from it again (explicit entries removed). Links are deleted, never
        followed. An item whose permissions cannot be reset shuts Administrators out on purpose: WinWarden never
        creates such items, so it is deleted (not taken over and kept, which would make it look trusted).
        No logging here: this runs while the data folder (where the log lives) is being set up.
    #>
    param([Parameter(Mandatory)][string]$Path)
    foreach ($c in Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue) {
        if ($c.Attributes -band [IO.FileAttributes]::ReparsePoint) { try { Remove-WinWardenTreeNoFollow -Path $c.FullName } catch { }; continue }
        $o = & { $ErrorActionPreference = 'Continue'; & icacls.exe $c.FullName /reset /C /Q 2>&1 }
        if ($LASTEXITCODE -ne 0) {
            try { Remove-WinWardenTreeNoFollow -Path $c.FullName -Seize }
            catch { throw "Permissions of $($c.FullName) could not be reset ($((@($o) -join ' ').Trim())) and it could not be removed: $($_.Exception.Message)" }
            continue
        }
        if ($c.PSIsContainer) { Reset-WinWardenChildAcl -Path $c.FullName }
    }
}

function Protect-WinWardenFolder {
    <# Owner = Administrators, a fresh protected DACL (Administrators and SYSTEM only), children reset to inherit it. #>
    param([Parameter(Mandatory)][string]$Path, [switch]$NoChildReset)
    # A junction here could point at any folder: locking it would take over that folder's permissions instead.
    if (Test-WinWardenReparsePoint -Path $Path) { throw "Refusing to lock $Path : it is a junction or symbolic link." }
    if (-not (Test-WinWardenAdmin)) { return }   # a standard user cannot (and need not) lock its own folders
    & { $ErrorActionPreference = 'Continue'; & takeown.exe /F $Path /A 2>&1 | Out-Null }
    Set-Acl -LiteralPath $Path -AclObject (New-WinWardenLockedAcl) -ErrorAction Stop
    if ($NoChildReset) { return }
    Reset-WinWardenChildAcl -Path $Path
    # Checked, not assumed: scripts in here run elevated.
    if (-not (Test-WinWardenFolderLocked -Path $Path)) { throw "$Path could not be restricted to Administrators and SYSTEM." }
}

function Get-WinWardenItemOwner {
    param([Parameter(Mandatory)][string]$Path)
    try { return (Get-Acl -LiteralPath $Path -ErrorAction Stop).GetOwner([Security.Principal.SecurityIdentifier]).Value } catch { return $null }
}

function Test-WinWardenTrustedItem {
    <# True when the file or folder is owned by Administrators, SYSTEM or TrustedInstaller. #>
    param([Parameter(Mandatory)][string]$Path)
    return ((Get-WinWardenItemOwner -Path $Path) -in $script:WinWardenTrustedOwners)
}

function Test-WinWardenFolderLocked {
    <# The folder is owned by a trusted account and grants nothing to anyone else. #>
    param([Parameter(Mandatory)][string]$Path)
    if (Test-WinWardenReparsePoint -Path $Path) { return $false }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        if ($acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $script:WinWardenTrustedOwners) { return $false }
        if (-not $acl.AreAccessRulesProtected) { return $false }
        foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($r.AccessControlType -eq 'Allow' -and $r.IdentityReference.Value -notin $script:WinWardenTrustedOwners) { return $false }
        }
        return $true
    } catch { return $false }
}

function Initialize-WinWardenDataRoot {
    <#
        Elevated runs only. Creates the data folder locked down, or repairs one that is not: an older version (or a
        standard user who created the folder first) may have left it writable. Order matters:
          1. the root gets its new DACL first, so Administrators can always get in;
          2. links and items another account owns are deleted (sessions, scripts, settings, logs: all are read back),
             taken over first because their permissions may shut Administrators out;
          3. what is left inherits the root again, and the result is checked.
    #>
    param([Parameter(Mandatory)][string]$Root)
    if (Test-WinWardenReparsePoint -Path $Root) {
        # A link planted where the data folder belongs: remove the link (never its target) and create the real folder.
        Remove-WinWardenTreeNoFollow -Path $Root
    }
    if (-not (Test-Path -LiteralPath $Root)) {
        New-Item -ItemType Directory -Path $Root -Force | Out-Null
        Protect-WinWardenFolder -Path $Root
        return
    }
    if (Test-WinWardenFolderLocked -Path $Root) { return }
    Protect-WinWardenFolder -Path $Root -NoChildReset
    $removed = 0
    foreach ($d in @(Get-WinWardenTreeItems -Path $Root) | Sort-Object { $_.FullName.Length } -Descending) {
        if (-not (Test-Path -LiteralPath $d.FullName)) { continue }
        if (($d.Attributes -band [IO.FileAttributes]::ReparsePoint) -or -not (Test-WinWardenTrustedItem -Path $d.FullName)) {
            try { Remove-WinWardenTreeNoFollow -Path $d.FullName -Seize } catch { }
            $removed++
        }
    }
    Reset-WinWardenChildAcl -Path $Root
    if (-not (Test-WinWardenFolderLocked -Path $Root)) { throw "$Root could not be restricted to Administrators and SYSTEM." }
    $script:WinWardenDataRootRepaired = $removed
}

function Get-WinWardenDataRoot {
    <#
        Elevated: %ProgramData%\WinWarden (locked down on first use in this process).
        Not elevated: %LOCALAPPDATA%\WinWarden, so a standard run never creates the shared folder
        (whoever creates it first would own it). WinWarden_DATA is honoured only for tests or when
        not elevated: an elevated process inherits the user's environment, which the user controls.
    #>
    if ($script:WinWardenDataRootReady) { return $script:WinWardenDataRootReady }
    $admin = Test-WinWardenAdmin
    $base = $env:WinWarden_DATA
    if (-not [string]::IsNullOrWhiteSpace($base) -and ($script:WinWardenTestMode -or -not $admin)) {
        if (-not (Test-Path -LiteralPath $base)) { New-Item -ItemType Directory -Path $base -Force | Out-Null }
        $script:WinWardenDataRootReady = $base
        return $base
    }
    if ($admin) {
        $pd = [Environment]::GetFolderPath('CommonApplicationData')
        if ([string]::IsNullOrWhiteSpace($pd)) { $pd = 'C:\ProgramData' }
        $base = Join-Path $pd 'WinWarden'
        Initialize-WinWardenDataRoot -Root $base
    } else {
        $base = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'WinWarden'
        if (-not (Test-Path -LiteralPath $base)) { New-Item -ItemType Directory -Path $base -Force | Out-Null }
    }
    $script:WinWardenDataRootReady = $base
    return $base
}

function Get-WinWardenDataPath {
    <# Returns (and creates) the data folder, or one of its sub folders. #>
    param([ValidateSet('', 'Sessions', 'Logs', 'Reports', 'Backups')][string]$Child = '')
    $base = Get-WinWardenDataRoot
    $path = if ($Child) { Join-Path $base $Child } else { $base }
    if (-not (Test-Path -LiteralPath $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    return $path
}
#endregion

function Get-WinWardenResource {
    <# Reads a text resource (catalog JSON, XAML, C#) from the embedded table or from disk. #>
    param([Parameter(Mandatory)][string]$RelativePath)
    $key = $RelativePath -replace '\\', '/'
    if ($script:WinWardenEmbedded.ContainsKey($key)) {
        return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($script:WinWardenEmbedded[$key]))
    }
    $file = Join-Path $script:WinWardenRoot ($key -replace '/', '\')
    if (-not (Test-Path -LiteralPath $file)) { throw "Resource not found: $RelativePath" }
    return [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
}

function Get-WinWardenResourceList {
    <# Lists resource paths under a folder prefix, e.g. 'Catalog/tweaks/'. #>
    param([Parameter(Mandatory)][string]$Prefix)
    $Prefix = $Prefix -replace '\\', '/'
    # Ordinal order: Sort-Object uses the culture rules of the .NET runtime, which put '10-privacy' and '100-network'
    # in a different order on Windows PowerShell 5.1 (NLS) and PowerShell 7 (ICU). The catalog hash depends on this
    # order, so a build made with one failed its integrity check when run with the other.
    if ($script:WinWardenEmbedded.Count -gt 0) {
        [string[]]$list = @($script:WinWardenEmbedded.Keys | Where-Object { $_ -like "$Prefix*" })
    } else {
        $dir = Join-Path $script:WinWardenRoot ($Prefix -replace '/', '\')
        if (-not (Test-Path -LiteralPath $dir)) { return @() }
        [string[]]$list = @(Get-ChildItem -LiteralPath $dir -File | ForEach-Object { "$Prefix$($_.Name)" })
    }
    [Array]::Sort($list, [StringComparer]::Ordinal)
    return $list
}

function Test-WinWardenAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WinWardenSystemInfo {
    <# Cached facts about the running system used by build filters, preflight and the dashboard. #>
    if ($script:WinWardenSysInfo) { return $script:WinWardenSysInfo }
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = [int]$cv.CurrentBuildNumber
    $isLaptop = $false
    try {
        $enc = Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop
        # 8,9,10,11,14,30,31,32 = portable chassis types
        $isLaptop = @($enc.ChassisTypes | Where-Object { $_ -in 8, 9, 10, 11, 14, 30, 31, 32 }).Count -gt 0
        # A battery only says "laptop" when the chassis type is Other/Unknown (1, 2): desktops with a UPS
        # attached by USB also report a Win32_Battery. Read-only probe: no answer = no battery.
        $unknownChassis = @($enc.ChassisTypes | Where-Object { $_ -notin 1, 2 }).Count -eq 0
        if (-not $isLaptop -and $unknownChassis) { $isLaptop = $null -ne (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue) }
    } catch { }
    $hasNpu = $false
    try {
        $hasNpu = $null -ne (Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.PNPClass -eq 'ComputeAccelerator' } | Select-Object -First 1)
    } catch { }
    $script:WinWardenSysInfo = [pscustomobject]@{
        Build        = $build
        UBR          = [int]$cv.UBR
        DisplayVer   = [string]$cv.DisplayVersion
        Edition      = [string]$cv.EditionID
        ProductName  = if ($build -ge 22000) { ([string]$cv.ProductName) -replace 'Windows 10', 'Windows 11' } else { [string]$cv.ProductName }
        IsWin11      = $build -ge 22000
        IsLaptop     = $isLaptop
        HasNpu       = $hasNpu
        IsAdmin      = Test-WinWardenAdmin
        PSVersion    = $PSVersionTable.PSVersion.ToString()
        PSEdition    = $PSVersionTable.PSEdition
        ComputerName = $env:COMPUTERNAME
        UserName     = "$env:USERDOMAIN\$env:USERNAME"
    }
    return $script:WinWardenSysInfo
}

function Get-WinWardenEnvironment {
    <#
        Whether this PC is managed by an organisation: joined to an Active Directory domain, joined to
        Microsoft Entra ID, or enrolled in MDM (Intune and similar). Items marked "Requires": ["Unmanaged"]
        (DNS changes, disabling Remote Assistance...) are skipped there: they would cut off IT support,
        internal name resolution or policies the organisation relies on.
    #>
    if ($script:WinWardenEnvironment) { return $script:WinWardenEnvironment }
    $domain = $false; $domainName = $null
    try { $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop; $domain = [bool]$cs.PartOfDomain; if ($domain) { $domainName = [string]$cs.Domain } } catch { }
    $entra = @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\CloudDomainJoin\JoinInfo' -ErrorAction SilentlyContinue).Count -gt 0
    $mdm = $false
    foreach ($k in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Enrollments' -ErrorAction SilentlyContinue) {
        $p = Get-ItemProperty -LiteralPath $k.PSPath -ErrorAction SilentlyContinue
        if ($p -and $p.ProviderID -and $p.UPN -and $p.EnrollmentState -eq 1) { $mdm = $true; break }
    }
    $why = @(); if ($domain) { $why += "domain $domainName" }; if ($entra) { $why += 'Microsoft Entra ID' }; if ($mdm) { $why += 'MDM' }
    $script:WinWardenEnvironment = [pscustomobject]@{ PartOfDomain = $domain; Domain = $domainName; EntraJoined = $entra; MdmEnrolled = $mdm; Managed = ($domain -or $entra -or $mdm); Reason = ($why -join ', ') }
    return $script:WinWardenEnvironment
}

function ConvertTo-WinWardenRegistryPath {
    <#
        Normalises 'HKCU:\X', 'HKLM:\X', 'HKEY_LOCAL_MACHINE\X' to a provider path 'Registry::HKEY_...\X'.
        HKCU paths are redirected to -UserRoot (e.g. 'HKEY_USERS\WinWarden_Default') when given.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$UserRoot)
    $p = $Path -replace '/', '\'
    $p = $p -replace '^Registry::', ''
    $p = $p -replace '^HKLM:\\?', 'HKEY_LOCAL_MACHINE\' -replace '^HKCU:\\?', 'HKEY_CURRENT_USER\' -replace '^HKCR:\\?', 'HKEY_CLASSES_ROOT\' -replace '^HKU:\\?', 'HKEY_USERS\'
    if ($UserRoot -and $p -match '^HKEY_CURRENT_USER(\\|$)') {
        $p = $UserRoot.TrimEnd('\') + $p.Substring('HKEY_CURRENT_USER'.Length)
    }
    return 'Registry::' + $p.TrimEnd('\')
}

function Get-WinWardenAuditSetting {
    <#
        Audit policy of one subcategory, by GUID, as a number: 0 none, 1 success, 2 failure, 3 both.
        Read from 'auditpol /backup' by column position, so it does not depend on the language of Windows
        ('auditpol /get' prints localized text). A subcategory missing from the backup is not audited (0).
    #>
    param([Parameter(Mandatory)][string]$Guid)
    $f = [IO.Path]::GetTempFileName()
    try {
        # Continue inside: under Stop, Windows PowerShell 5.1 turns auditpol's stderr into an error before the exit code is read.
        $out = & { $ErrorActionPreference = 'Continue'; & auditpol.exe /backup /file:$f 2>&1 }
        if ($LASTEXITCODE -ne 0) { throw "auditpol /backup exited with code $LASTEXITCODE : $((@($out) | Select-Object -Last 1))" }
        $row = Get-Content -LiteralPath $f | ConvertFrom-Csv -Header c1, c2, c3, c4, c5, c6, c7 |
            Where-Object { $_.c4 -eq $Guid } | Select-Object -First 1
        if ($row -and $row.c7 -match '^\d+$') { return [int]$row.c7 }
        return 0
    } finally {
        # Temporary file of our own: if it cannot be deleted now, Windows' temp cleanup removes it.
        Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    }
}

function Test-WinWardenDefenderActive {
    <# True when Microsoft Defender Antivirus is running in normal (active) mode, so Set-MpPreference settings take effect. #>
    if ($null -ne $script:WinWardenDefenderActive) { return $script:WinWardenDefenderActive }
    $ok = $false
    try {
        $s = Get-MpComputerStatus -ErrorAction Stop
        $mode = if ($s.PSObject.Properties['AMRunningMode']) { [string]$s.AMRunningMode } else { '' }
        $ok = [bool]$s.AntivirusEnabled -and ($mode -eq '' -or $mode -eq 'Normal')
    } catch { $ok = $false }   # Defender service missing or stopped (e.g. Windows Sandbox, third-party antivirus)
    $script:WinWardenDefenderActive = $ok
    return $ok
}

function Test-WinWardenBuildSupported {
    <# Returns $null when the item supports this build, otherwise the reason it does not. #>
    param([Parameter(Mandatory)]$Item)
    $info = Get-WinWardenSystemInfo
    if ($Item.MinBuild -and $info.Build -lt [int]$Item.MinBuild) { return "Requires Windows build $($Item.MinBuild) or newer" }
    if ($Item.MaxBuild -and $info.Build -gt [int]$Item.MaxBuild) { return "Not applicable after Windows build $($Item.MaxBuild)" }
    if ($Item.Requires) {
        foreach ($req in @($Item.Requires)) {
            switch ($req) {
                'Laptop'    { if (-not $info.IsLaptop) { return 'Only applies to laptops' } }
                'Desktop'   { if ($info.IsLaptop) { return 'Not recommended on laptops (battery and heat)' } }
                'NPU'       { if (-not $info.HasNpu) { return 'No NPU detected' } }
                'Win11'     { if (-not $info.IsWin11) { return 'Windows 11 only' } }
                'Win10'     { if ($info.IsWin11) { return 'Windows 10 only' } }
                'Enterprise' { if ($info.Edition -notmatch 'Enterprise|Education') { return 'Enterprise/Education only' } }
                'NotHome'   { if ($info.Edition -match '^Core') { return 'Not available on Windows Home' } }
                'Firefox'   { if (-not (Test-WinWardenAppInstalled 'firefox.exe')) { return 'Firefox is not installed' } }
                'Chrome'    { if (-not (Test-WinWardenAppInstalled 'chrome.exe')) { return 'Google Chrome is not installed' } }
                'Brave'     { if (-not (Test-WinWardenAppInstalled 'brave.exe')) { return 'Brave is not installed' } }
                'WiFi'      { if (-not (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq 9 })) { return 'No Wi-Fi adapter' } }
                'Defender'  { if (-not (Test-WinWardenDefenderActive)) { return 'Microsoft Defender is not the active antivirus here (another antivirus is installed, or Defender is off)' } }
                'AdapterPowerOption' {
                    # Needs administrator rights to read; without them (or if the query fails) the item stays offered
                    # and Apply reports clearly when there is nothing to change.
                    $devs = $null
                    if (Test-WinWardenAdmin) { try { $devs = @(Get-WinWardenAdapterPowerDevices) } catch { $devs = $null } }
                    if ($null -ne $devs -and $devs.Count -eq 0) { return 'No network adapter here offers "Allow the computer to turn off this device to save power" (Modern Standby PCs hide it)' }
                }
                'Unmanaged' { $env = Get-WinWardenEnvironment; if ($env.Managed) { return "Skipped on a managed PC ($($env.Reason)): it would interfere with your organisation's network or support" } }
            }
        }
    }
    return $null
}

# Commands that hide what they run or start a script host: used to flag scheduled tasks (Managers, Tools).
# Word boundaries matter: 'iexplore.exe' must not match 'iex'.
$script:WinWardenSuspiciousCommand = '(?i)-enc(odedcommand)?\s|frombase64string|\biex\b|invoke-expression|\bmshta(\.exe)?\b|\bwscript(\.exe)?\b|\bregsvr32(\.exe)?\b'

function New-WinWardenId {
    <# Session id: sortable timestamp plus a short random suffix. #>
    return (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4))
}

function ConvertTo-WinWardenJson {
    param([Parameter(Mandatory)]$InputObject, [int]$Depth = 12)
    return ($InputObject | ConvertTo-Json -Depth $Depth)
}

function Write-WinWardenFileAtomic {
    <#
        Writes a file so that a crash or power cut leaves either the old or the new content, never a cut-off file:
        the text goes to a temporary file in the same folder, is flushed to disk, then replaces the target in one step.
        Snapshots and session files depend on this: a truncated snapshot.json would lose every undo of its session.
    #>
    param([Parameter(Mandatory)][string]$Path, [AllowEmptyString()][string]$Text, [byte[]]$Bytes)
    $tmp = '{0}.tmp-{1}' -f $Path, [guid]::NewGuid().ToString('N').Substring(0, 8)
    $bytes = if ($PSBoundParameters.ContainsKey('Bytes')) { $Bytes } else { (New-Object Text.UTF8Encoding($false)).GetBytes([string]$Text) }
    try {
        $fs = [IO.File]::Open($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try { $fs.Write($bytes, 0, $bytes.Length); $fs.Flush($true) } finally { $fs.Dispose() }
        # Retried briefly: an antivirus scan or a reader (the GUI) can hold the file open for a moment.
        for ($try = 1; ; $try++) {
            try {
                # [NullString]::Value: PowerShell passes $null to a .NET string parameter as '' ("path is empty").
                if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
                break
            } catch { if ($try -ge 5) { throw }; Start-Sleep -Milliseconds (60 * $try) }
        }
    } catch {
        # Never fall back to overwriting in place: that is exactly the cut-off file this function prevents.
        # The old file is still intact, and the error reaches the caller before anything else is changed.
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "Could not save $Path : $($_.Exception.Message)"
    }
}

function Save-WinWardenJson {
    param([Parameter(Mandatory)]$InputObject, [Parameter(Mandatory)][string]$Path, [int]$Depth = 12)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = ConvertTo-WinWardenJson -InputObject $InputObject -Depth $Depth
    if ($null -eq $json) { $json = '[]' }   # an empty array gives no output at all
    Write-WinWardenFileAtomic -Path $Path -Text ([string]$json)
}

# PowerShell 7 turns ISO-looking strings into DateTime when reading JSON (and [string] then formats them with the
# current culture). 7.5+ can keep them as text; older versions are covered by the Text64 copies in snapshots.
$script:WinWardenJsonDateKind = (Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')

function Read-WinWardenJson {
    param([Parameter(Mandatory)][string]$Path)
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ($script:WinWardenJsonDateKind) { return ($text | ConvertFrom-Json -DateKind String) }
    return ($text | ConvertFrom-Json)
}

function ConvertTo-WinWardenUtcTime {
    <#
        A stored time ('o' format with offset, or a DateTime from PowerShell 7's JSON reader) as UTC, so sessions sort
        by the real moment: on Windows PowerShell 5.1 the text sorts wrongly across a daylight-saving change.
    #>
    param($Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)) { return $d.UtcDateTime }
    return [datetime]::MinValue
}

function Test-WinWardenSamePath {
    <# True when two paths name the same file or folder (full path, case-insensitive, trailing slash ignored). #>
    param([string]$Path, [string]$Other)
    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($Other)) { return $false }
    try { $a = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/'); $b = [IO.Path]::GetFullPath($Other).TrimEnd('\', '/') } catch { return $false }
    return [string]::Equals($a, $b, [StringComparison]::OrdinalIgnoreCase)
}

function New-WinWardenUsageError {
    <#
        An error caused by what the user typed (unknown id or profile, bad config file). The entry point reports it
        as one plain line with exit code 2 ("invalid usage"), not as an unhandled error with a stack trace.
    #>
    param([Parameter(Mandatory)][string]$Message)
    $e = New-Object System.ArgumentException $Message
    $e.Data['WinWardenUsage'] = $true
    return $e
}

function Get-WinWardenUsageError {
    <# The usage error inside an exception chain (wrapped by PowerShell or .NET), or $null. #>
    param($Exception)
    $e = $Exception
    while ($e) { if ($e.Data -and $e.Data['WinWardenUsage']) { return $e }; $e = $e.InnerException }
    return $null
}

function Restart-WinWardenExplorer {
    <# Restarts Explorer so taskbar / Explorer tweaks become visible. #>
    Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
    if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
}

function Test-WinWardenAppInstalled {
    <# True when an executable is registered under App Paths (how browsers register themselves). #>
    param([Parameter(Mandatory)][string]$Exe)
    foreach ($h in 'HKLM:', 'HKCU:') {
        if (Test-Path "$h\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$Exe") { return $true }
    }
    return $false
}

#region Settings (%ProgramData%\WinWarden\settings.json) ------------------------------------------------
function Get-WinWardenSettings {
    # Read every time (tiny file): the GUI and its background runspace must see the same values.
    $f = Join-Path (Get-WinWardenDataPath) 'settings.json'
    $h = @{}
    if (Test-Path -LiteralPath $f) {
        try { foreach ($p in (Read-WinWardenJson -Path $f).PSObject.Properties) { $h[$p.Name] = $p.Value } }
        catch {
            # Keep the damaged file: the next Set-WinWardenSetting would otherwise overwrite it with defaults.
            $bad = Join-Path (Split-Path -Parent $f) ('settings.corrupt-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.json')
            $why = $_.Exception.Message
            try {
                Move-Item -LiteralPath $f -Destination $bad -Force -ErrorAction Stop
                Write-WinWardenLog -Component 'Settings' -Level WARN -Message "settings.json could not be read ($why); it was saved as $(Split-Path -Leaf $bad) and defaults are used."
            } catch {
                Write-WinWardenLog -Component 'Settings' -Level WARN -Message "settings.json could not be read ($why) and could not be moved aside ($($_.Exception.Message)); defaults are used for this run."
            }
        }
    }
    return $h
}
function Get-WinWardenSetting {
    param([Parameter(Mandatory)][string]$Name, $Default)
    $s = Get-WinWardenSettings
    if ($s.ContainsKey($Name) -and $null -ne $s[$Name]) { return $s[$Name] }
    return $Default
}
function Set-WinWardenSetting {
    param([Parameter(Mandatory)][string]$Name, $Value)
    $s = Get-WinWardenSettings
    $s[$Name] = $Value
    Save-WinWardenJson -InputObject $s -Path (Join-Path (Get-WinWardenDataPath) 'settings.json')
}
#endregion
