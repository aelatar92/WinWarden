<#
    Core/UserHive.ps1 : resolves which user registry hives HKCU actions should target.

    Targets:
      Current          -> HKEY_CURRENT_USER of this process (default)
      User:<name>      -> that user's hive (HKEY_USERS\<SID> if loaded, otherwise NTUSER.DAT is mounted)
      AllUsers         -> every real profile + the Default profile (new users)
      Default          -> C:\Users\Default\NTUSER.DAT only (Sysprep / new users)
#>

$script:WinWardenMountedHives = New-Object System.Collections.Generic.List[string]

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

function Get-WinWardenUserTargets {
    <#
        Returns objects { Name; Root } where Root is the HKEY_USERS path to use instead of HKCU,
        or $null for the current user.
    #>
    param([string]$Target = 'Current')
    if (-not $Target -or $Target -eq 'Current') { return @([pscustomobject]@{ Name = $env:USERNAME; Root = $null; Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }) }

    $defaultDat = Join-Path $env:SystemDrive 'Users\Default\NTUSER.DAT'
    if ($Target -eq 'Default') {
        return @([pscustomobject]@{ Name = 'Default'; Root = (Mount-WinWardenHive -Name 'Default' -DatFile $defaultDat); Sid = 'Default' })
    }
    if ($Target -eq 'AllUsers') {
        $targets = foreach ($p in Get-WinWardenProfiles) {
            if ($p.Loaded) { [pscustomobject]@{ Name = $p.UserName; Root = "HKEY_USERS\$($p.Sid)"; Sid = $p.Sid } }
            else { [pscustomobject]@{ Name = $p.UserName; Root = (Mount-WinWardenHive -Name $p.UserName -DatFile (Join-Path $p.Path 'NTUSER.DAT')); Sid = $p.Sid } }
        }
        $targets = @($targets) + [pscustomobject]@{ Name = 'Default'; Root = (Mount-WinWardenHive -Name 'Default' -DatFile $defaultDat); Sid = 'Default' }
        return $targets
    }
    if ($Target -like 'User:*') {
        $name = $Target.Substring(5)
        $p = Get-WinWardenProfiles | Where-Object { $_.UserName -eq $name } | Select-Object -First 1
        if (-not $p) { throw "User profile '$name' not found." }
        if ($p.Loaded) { return @([pscustomobject]@{ Name = $p.UserName; Root = "HKEY_USERS\$($p.Sid)"; Sid = $p.Sid }) }
        return @([pscustomobject]@{ Name = $p.UserName; Root = (Mount-WinWardenHive -Name $p.UserName -DatFile (Join-Path $p.Path 'NTUSER.DAT')); Sid = $p.Sid })
    }
    throw "Invalid target '$Target'. Use Current, User:<name>, AllUsers or Default."
}
