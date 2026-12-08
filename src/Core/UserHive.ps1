<#
    Core/UserHive.ps1 : resolves which user registry hives HKCU actions should target.

    Targets:
      Current          -> HKEY_CURRENT_USER of this process (default)
      User:<name>      -> that user's hive (HKEY_USERS\<SID> if loaded, otherwise NTUSER.DAT is mounted)
      AllUsers         -> every real profile + the Default profile (new users)
      Default          -> C:\Users\Default\NTUSER.DAT only (Sysprep / new users)
#>

$script:WinWardenMountedHives = New-Object System.Collections.Generic.List[string]
$script:WinWardenSignedInUser = $null   # cache of Get-WinWardenSignedInUser (tests may set it)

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

function Get-WinWardenSignedInUser {
    <#
        The person at the keyboard. WinWarden runs elevated, and when an administrator approves the UAC prompt
        with ANOTHER account (over-the-shoulder elevation), this process's HKCU, %LOCALAPPDATA% and %APPDATA%
        belong to that administrator, not to the user whose settings should change. The owner of Explorer in
        this process's session is that user.

        Returns { Sid; UserName; Profile; Local; Roaming; Hkcu; Other; Interactive }:
          Other       = $true when the signed-in user is not the account this process runs as.
          Interactive = $false in session 0 (PowerShell Remoting / Fleet, services): there is no signed-in
                        user here, and this process's own HKCU is not anybody's desktop.
    #>
    if ($script:WinWardenSignedInUser) { return $script:WinWardenSignedInUser }
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $me = $id.User.Value
    $sess = try { (Get-Process -Id $PID).SessionId } catch { -1 }
    $self = [pscustomobject]@{
        Sid = $me; UserName = $env:USERNAME; Profile = $env:USERPROFILE; Local = $env:LOCALAPPDATA; Roaming = $env:APPDATA
        Hkcu = 'HKCU:'; Other = $false; Interactive = ($sess -ne 0 -or [bool]$script:WinWardenTestMode)
    }
    $result = $self
    if ($sess -ne 0) {
        try {
            $ex = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop | Where-Object { $_.SessionId -eq $sess } | Select-Object -First 1
            $sid = if ($ex) { (Invoke-CimMethod -InputObject $ex -MethodName GetOwnerSid -ErrorAction Stop).Sid } else { $null }
            if ($sid -and $sid -ne $me) {
                $prof = (Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList\$sid" -ErrorAction Stop).ProfileImagePath
                if ($prof -and (Test-Path -LiteralPath "Registry::HKEY_USERS\$sid")) {
                    # Shell folders of that user (they can be redirected), with the default layout as fallback.
                    $sf = Get-ItemProperty "Registry::HKEY_USERS\$sid\Software\Microsoft\Windows\CurrentVersion\Explorer\Shell Folders" -ErrorAction SilentlyContinue
                    $local = Resolve-WinWardenUserFolder -Value $(if ($sf) { $sf.'Local AppData' }) -ProfilePath $prof -Default (Join-Path $prof 'AppData\Local')
                    $roam = Resolve-WinWardenUserFolder -Value $(if ($sf) { $sf.AppData }) -ProfilePath $prof -Default (Join-Path $prof 'AppData\Roaming')
                    $name = try { ([Security.Principal.SecurityIdentifier]$sid).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1] } catch { Split-Path -Leaf $prof }
                    $result = [pscustomobject]@{ Sid = $sid; UserName = $name; Profile = $prof; Local = $local; Roaming = $roam; Hkcu = "Registry::HKEY_USERS\$sid"; Other = $true; Interactive = $true }
                    Write-WinWardenLog -Component 'UserHive' -Level WARN -Message "Elevated with another account ($env:USERNAME): per-user settings go to the signed-in user '$name', not to the administrator."
                }
            }
        } catch {
            Write-WinWardenLog -Component 'UserHive' -Level DEBUG -Message "Signed-in user not determined ($($_.Exception.Message)); using this process's account."
        }
    }
    $script:WinWardenSignedInUser = $result
    return $result
}

function Get-WinWardenUserRegistryPath {
    <# 'HKCU:\X' -> the same key in the signed-in user's hive (provider path). Other paths are only normalised. #>
    param([Parameter(Mandatory)][string]$Path)
    $u = Get-WinWardenSignedInUser
    $root = if ($u.Other) { "HKEY_USERS\$($u.Sid)" } else { $null }
    return (ConvertTo-WinWardenRegistryPath -Path $Path -UserRoot $root)
}

function Get-WinWardenProfiles {
    <# Real user profiles (local/AD S-1-5-21-*, Entra ID S-1-12-1-*), with their folder and load state. #>
    $list = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    foreach ($k in Get-ChildItem $list -ErrorAction SilentlyContinue) {
        $sid = $k.PSChildName
        if ($sid -notlike 'S-1-5-21-*' -and $sid -notlike 'S-1-12-1-*') { continue }   # local/AD and Microsoft Entra ID accounts
        $path = (Get-ItemProperty $k.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
        if (-not $path -or -not (Test-Path -LiteralPath $path)) { continue }
        [pscustomobject]@{
            Sid      = $sid
            UserName = Split-Path -Leaf $path
            Path     = $path
            Loaded   = Test-Path -LiteralPath "Registry::HKEY_USERS\$sid"
        }
    }
}

function Mount-WinWardenHive {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$DatFile)
    $mount = "HKEY_USERS\WinWarden_$Name"
    if (Test-Path -LiteralPath "Registry::$mount") { return $mount }
    if (-not (Test-Path -LiteralPath $DatFile)) { throw "Hive file not found: $DatFile" }
    $out = & reg.exe load $mount $DatFile 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Failed to load hive $DatFile : $out" }
    $script:WinWardenMountedHives.Add($mount)
    Write-WinWardenLog -Component 'UserHive' -Message "Mounted $DatFile at $mount"
    return $mount
}

function Dismount-WinWardenHives {
    <# Unloads every hive this process mounted. Handles must be released first, hence the GC calls. #>
    foreach ($m in @($script:WinWardenMountedHives)) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        $out = & reg.exe unload $m 2>&1
        if ($LASTEXITCODE -eq 0) {
            [void]$script:WinWardenMountedHives.Remove($m)
            Write-WinWardenLog -Component 'UserHive' -Message "Unloaded $m"
        } else {
            Write-WinWardenLog -Component 'UserHive' -Level WARN -Message "Could not unload ${m}: $out"
        }
    }
}

$script:WinWardenRootSids = @{}   # user root (HKEY_USERS\...) -> SID, filled by Get-WinWardenUserTargets

function Get-WinWardenUserRootSid {
    <# The SID of the user behind a root returned by Get-WinWardenUserTargets ('Default' for the Default profile). #>
    param([string]$UserRoot)
    if (-not $UserRoot) { return $null }
    if ($script:WinWardenRootSids.ContainsKey($UserRoot)) { return $script:WinWardenRootSids[$UserRoot] }
    if ($UserRoot -match '^HKEY_USERS\\(S-1-[0-9-]+)$') { return $Matches[1] }
    return $null
}

function Resolve-WinWardenUserRoot {
    <#
        Where a snapshot entry's per-user value lives NOW. A hive WinWarden mounted (HKEY_USERS\WinWarden_<name>)
        is gone after the session, and a profile that was loaded (HKEY_USERS\<SID>) may be unloaded when its user
        signs out (and the other way round), so the root saved at apply time is re-resolved from the SID:
          loaded at HKEY_USERS\<SID>  -> that
          not loaded                  -> its NTUSER.DAT is mounted (Dismount-WinWardenHives unloads it)
        An entry without a root was applied to the process's own HKCU: if that was another account (an older
        session, or another administrator undoing it now), its hive is used instead of this process's HKCU.
        Throws when the profile no longer exists, so Undo reports it instead of writing somewhere else.
    #>
    param([string]$UserRoot, [string]$Sid)
    if (-not $Sid) { $Sid = Get-WinWardenUserRootSid -UserRoot $UserRoot }
    if (-not $UserRoot) {
        if (-not $Sid -or $Sid -eq [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) { return $null }
    } elseif (Test-Path -LiteralPath "Registry::$UserRoot") { return $UserRoot }
    if (-not $Sid) { return $UserRoot }
    if ($Sid -eq 'Default') { return (Mount-WinWardenHive -Name 'Default' -DatFile (Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT')) }
    if (Test-Path -LiteralPath "Registry::HKEY_USERS\$Sid") { return "HKEY_USERS\$Sid" }
    $p = Get-WinWardenProfiles | Where-Object { $_.Sid -eq $Sid } | Select-Object -First 1
    if (-not $p) { throw "The user profile $Sid no longer exists on this PC." }
    return (Mount-WinWardenHive -Name $p.UserName -DatFile (Join-Path $p.Path 'NTUSER.DAT'))
}

function Get-WinWardenProfileAccountName {
    <# 'DOMAIN\name' -> 'name' for a SID, or $null when it cannot be translated (deleted account). #>
    param([string]$Sid)
    try { return ([Security.Principal.SecurityIdentifier]$Sid).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1] } catch { return $null }
}

function Get-WinWardenUserTargets {
    <#
        Returns objects { Name; Root; NoUser } where Root is the HKEY_USERS path to use instead of HKCU, or $null
        for this process's own HKCU. 'Current' means the signed-in user (see Get-WinWardenSignedInUser): their
        loaded hive when an administrator elevated with another account, and NoUser = $true when there is no
        signed-in user at all (Remoting / Fleet, services), so per-user actions are skipped instead of landing
        in the administrator's or a service's hive.
    #>
    param([string]$Target = 'Current')
    if (-not $Target -or $Target -eq 'Current') {
        $u = Get-WinWardenSignedInUser
        if (-not $u.Interactive) { return @([pscustomobject]@{ Name = $u.UserName; Root = $null; Sid = $null; NoUser = $true }) }
        if ($u.Other) {
            $script:WinWardenRootSids["HKEY_USERS\$($u.Sid)"] = $u.Sid
            return @([pscustomobject]@{ Name = $u.UserName; Root = "HKEY_USERS\$($u.Sid)"; Sid = $u.Sid; NoUser = $false })
        }
        return @([pscustomobject]@{ Name = $env:USERNAME; Root = $null; Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value; NoUser = $false })
    }

    $defaultDat = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
    # Every root is remembered with its SID, so snapshot entries can find the hive again at undo time.
    $profileTarget = {
        param($p)
        $root = if ($p.Loaded) { "HKEY_USERS\$($p.Sid)" } else { Mount-WinWardenHive -Name $p.UserName -DatFile (Join-Path $p.Path 'NTUSER.DAT') }
        $script:WinWardenRootSids[$root] = $p.Sid
        [pscustomobject]@{ Name = $p.UserName; Root = $root; Sid = $p.Sid }
    }
    $defaultTarget = {
        $root = Mount-WinWardenHive -Name 'Default' -DatFile $defaultDat
        $script:WinWardenRootSids[$root] = 'Default'
        [pscustomobject]@{ Name = 'Default'; Root = $root; Sid = 'Default' }
    }
    if ($Target -eq 'Default') { return @(& $defaultTarget) }
    if ($Target -eq 'AllUsers') {
        $targets = foreach ($p in Get-WinWardenProfiles) { & $profileTarget $p }
        return @(@($targets) + (& $defaultTarget))
    }
    if ($Target -like 'User:*') {
        $name = $Target.Substring(5)
        # The profile folder name and the account name differ after a rename and for Microsoft / Entra accounts
        # (folder 'jdoe' for account 'john@outlook.com' shown as 'John'): either one is accepted.
        $all = @(Get-WinWardenProfiles)
        $p = $all | Where-Object { $_.UserName -eq $name } | Select-Object -First 1
        if (-not $p) { $p = $all | Where-Object { (Get-WinWardenProfileAccountName -Sid $_.Sid) -eq $name } | Select-Object -First 1 }
        if (-not $p) { throw "User profile '$name' not found (use the account name or the profile folder name)." }
        return @(& $profileTarget $p)
    }
    throw "Invalid target '$Target'. Use Current, User:<name>, AllUsers or Default."
}
