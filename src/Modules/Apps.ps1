<#
    Modules/Apps.ps1 : pre-installed app removal (Apps page) and winget installation.
#>

function Get-WinWardenRemovableApps {
    <# Catalog of removable apps joined with what is actually installed (all users). #>
    $list = @((Get-WinWardenResource -RelativePath 'Catalog/lists/apps-remove.json' | ConvertFrom-Json).Apps)
    $installed = @(Get-WinWardenAppxInstalled -Names @($list.Package))
    foreach ($a in $list) {
        $hit = @($installed | Where-Object { $_.Name -like $a.Package })
        [pscustomobject]@{
            Package = $a.Package; Name = $a.Name; Recommendation = $a.Recommendation
            Installed = $hit.Count -gt 0
            Version = (@($hit | ForEach-Object { $_.Version }) | Select-Object -First 1)
        }
    }
}

function Remove-WinWardenApps {
    <#
        Removes the given packages. Not reversible: the removed list is recorded in a 'Repair' session
        so you know what to reinstall from the Store.
        -Scope CurrentUser | AllUsers ; -Provisioned also removes the copy new users would get.
    #>
    param([Parameter(Mandatory)][string[]]$Package, [ValidateSet('CurrentUser', 'AllUsers')][string]$Scope = 'AllUsers', [switch]$Provisioned)
    $session = New-WinWardenSession -Mode Repair -Items @($Package | ForEach-Object { "App:$_" })
    Write-WinWardenLog -Component 'Apps' -SessionId $session.Id -Message "Removing $($Package.Count) app(s), scope $Scope$(if ($Provisioned) { ' + provisioned' })."
    $removed = @()
    $failed = 0
    if ($Scope -eq 'AllUsers') {
        $before = $script:WinWardenLogErrors
        $removed = Remove-WinWardenAppxPackages -Names $Package -Provisioned:$Provisioned
        $failed = $script:WinWardenLogErrors - $before
    } else {
        # "Current user" is the person signed in, not an administrator account the process was elevated with.
        $u = Get-WinWardenSignedInUser
        if (-not $u.Interactive) { throw 'Nobody is signed in to this session: use -Scope AllUsers, or run WinWarden in the user''s session.' }
        $userArg = if ($u.Other) { " -User '$($u.Sid)'" } else { '' }
        foreach ($n in $Package) {
            $n2 = $n -replace "'", "''"
            try {
                $r = Invoke-WinWardenAppx -Script "Get-AppxPackage -Name '$n2'$userArg | ForEach-Object { Remove-AppxPackage -Package `$_.PackageFullName$userArg -ErrorAction Stop; `$_.Name }"
                $removed += @($r)
                foreach ($x in @($r)) { Write-WinWardenLog -Component 'Apps' -Level OK -Message "Removed $x ($($u.UserName))" }
            } catch { $failed++; Write-WinWardenLog -Component 'Apps' -Level ERROR -Message "Failed to remove ${n}: $($_.Exception.Message)" }
        }
        if ($Provisioned) {
            foreach ($pp in Get-WinWardenAppxProvisioned -Names $Package) {
                $pn = $pp.PackageName -replace "'", "''"
                try { Invoke-WinWardenAppx -Script "Remove-AppxProvisionedPackage -Online -PackageName '$pn' -ErrorAction Stop | Out-Null" | Out-Null; Write-WinWardenLog -Component 'Apps' -Message "Removed provisioned $($pp.DisplayName)" }
                catch { Write-WinWardenLog -Component 'Apps' -Level WARN -Message "Could not remove provisioned $($pp.DisplayName): $($_.Exception.Message)" }
            }
        }
    }
    Add-WinWardenJournal -Session $session -Entry @{ Removed = @($removed); Scope = $Scope }
    $status = if ($failed -gt 0) { 'CompletedWithErrors' } else { 'Completed' }
    Update-WinWardenSession -Session $session -Set @{ Status = $status; Finished = (Get-Date).ToString('o'); Summary = @{ Removed = @($removed); Failed = $failed } }
    return [pscustomobject]@{ SessionId = $session.Id; Status = $status; Removed = @($removed); Failed = $failed }
}

function Test-WinWardenWinget { return [bool](Get-Command winget.exe -ErrorAction SilentlyContinue) }

function Get-WinWardenInstallableApps { @((Get-WinWardenResource -RelativePath 'Catalog/lists/apps-install.json' | ConvertFrom-Json).Apps) }

function Install-WinWardenApps {
    <# Installs programs with winget, one by one, silently. Returns per-app results. #>
    param([Parameter(Mandatory)][string[]]$Id)
    if (-not (Test-WinWardenWinget)) { throw 'winget is not available. Install "App Installer" from the Microsoft Store.' }
    $i = 0
    foreach ($app in $Id) {
        $i++
        if (Test-WinWardenCancel) { break }
        Send-WinWardenProgress -Current $i -Total $Id.Count -Text "Installing $app"
        Write-WinWardenLog -Component 'Install' -Message "Installing $app ..."
        $out = & winget.exe install --id $app --exact --silent --source winget --accept-source-agreements --accept-package-agreements --disable-interactivity 2>&1
        $code = $LASTEXITCODE
        # -1978335189 = already installed / no newer version
        $ok = $code -in 0, -1978335189, -1978335135
        $detail = if ($ok) { '' } else { ': ' + ((@($out) | ForEach-Object { "$_".Trim() } | Where-Object { $_ } | Select-Object -Last 3) -join ' | ') }
        Write-WinWardenLog -Component 'Install' -Level $(if ($ok) { 'OK' } else { 'ERROR' }) -Message "$app -> exit $code$detail"
        [pscustomobject]@{ Id = $app; Result = $(if ($ok) { 'OK' } else { 'Error' }); ExitCode = $code }
    }
}
