<#
    Actions/Exec.ps1 : 'Exec' and 'AppxRemove' action types, plus the Appx helper.

      { "Type": "Exec", "Apply": "powercfg /hibernate off", "Revert": "powercfg /hibernate on",
        "Test": "-not (Test-Path \"$env:SystemDrive\\hiberfil.sys\")" }
        Apply/Revert/Test are PowerShell code taken ONLY from the hash-verified catalog.
        Exec actions are undone by running 'Revert' (no state snapshot is possible).

      { "Type": "AppxRemove", "Packages": ["Microsoft.Copilot*"], "Provisioned": true }
        Not reversible: removed packages are recorded so they can be reinstalled from the Store.
#>

#region Exec -----------------------------------------------------------------------------------
function Invoke-WinWardenCode {
    param([Parameter(Mandatory)][string]$Code)
    $sb = [scriptblock]::Create($Code)
    $global:LASTEXITCODE = 0
    $result = & $sb
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "Command exited with code $LASTEXITCODE" }
    return $result
}

function Get-WinWardenExecState { param([Parameter(Mandatory)]$Action, [string]$UserRoot) [pscustomobject]@{ Applied = (Test-WinWardenExecApplied -Action $Action) } }
function Test-WinWardenExecApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    if (-not $Action.Test) { return $null }
    # Errors from status checks (e.g. DISM without elevation) mean "unknown", not a failure worth reporting.
    try { return [bool](Invoke-WinWardenCode -Code $Action.Test 2>$null) } catch { return $null }
}
function Invoke-WinWardenExecApply { param([Parameter(Mandatory)]$Action, [string]$UserRoot) Invoke-WinWardenCode -Code $Action.Apply | Out-Null }
function Restore-WinWardenExecState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    # Only revert when the change was not already in place before this session.
    if ($State.Applied -ne $true) { Invoke-WinWardenCode -Code $Action.Revert | Out-Null }
}
function Get-WinWardenExecDescription { param($Action) @{ Target = $(if ($Action.Label) { $Action.Label } else { 'Command' }); New = $Action.Apply } }
function Format-WinWardenExecState { param($State) switch ($State.Applied) { $true { 'already applied' } $false { 'not applied' } default { 'unknown' } } }
#endregion

#region Appx -----------------------------------------------------------------------------------
function Invoke-WinWardenAppx {
    <#
        Runs Appx cmdlets. The Appx module does not work inside PowerShell 7, so under pwsh the
        script is executed by Windows PowerShell 5.1 and the result comes back as JSON.
    #>
    param([Parameter(Mandatory)][string]$Script)
    if ($PSVersionTable.PSEdition -ne 'Core') {
        return (& ([scriptblock]::Create($Script)))
    }
    $wrapped = "`$ProgressPreference='SilentlyContinue'; `$r = & { $Script }; if (`$null -ne `$r) { `$r | ConvertTo-Json -Depth 4 -Compress }"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($wrapped))
    $json = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc
    if ($LASTEXITCODE -ne 0) { throw "Windows PowerShell Appx call failed (exit $LASTEXITCODE)." }
    if ($json) { return (($json -join '') | ConvertFrom-Json) }
}

function Get-WinWardenAppxInstalled {
    <# Installed packages matching wildcard names, for all users. Returns Name/PackageFullName. #>
    param([string[]]$Names)
    # Guard: an empty name would make Get-AppxPackage match everything.
    $Names = @($Names | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne '*' })
    if ($Names.Count -eq 0) { return @() }
    $list = "'" + (($Names | ForEach-Object { $_ -replace "'", "''" }) -join "','") + "'"
    $script = "foreach (`$n in @($list)) { Get-AppxPackage -AllUsers -Name `$n -ErrorAction SilentlyContinue | Select-Object Name, PackageFullName, Version, NonRemovable }"
    return @(Invoke-WinWardenAppx -Script $script)
}

function Get-WinWardenAppxProvisioned {
    param([string[]]$Names)
    $Names = @($Names | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_ -ne '*' })
    if ($Names.Count -eq 0) { return @() }
    $list = "'" + (($Names | ForEach-Object { $_ -replace "'", "''" }) -join "','") + "'"
    $script = "`$all = Get-AppxProvisionedPackage -Online; foreach (`$n in @($list)) { `$all | Where-Object { `$_.DisplayName -like `$n } | Select-Object DisplayName, PackageName }"
    return @(Invoke-WinWardenAppx -Script $script)
}

function Remove-WinWardenAppxPackages {
    <# Removes packages for all users and (optionally) their provisioned copies so new users do not get them. #>
    param([string[]]$Names, [switch]$Provisioned)
    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($p in Get-WinWardenAppxInstalled -Names $Names) {
        if ($p.NonRemovable) { Write-WinWardenLog -Component 'Appx' -Level WARN -Message "$($p.Name) is marked non-removable - skipped."; continue }
        $full = $p.PackageFullName -replace "'", "''"
        try {
            Invoke-WinWardenAppx -Script "Remove-AppxPackage -Package '$full' -AllUsers -ErrorAction Stop" | Out-Null
            $removed.Add($p.Name)
            Write-WinWardenLog -Component 'Appx' -Level OK -Message "Removed $($p.Name)"
        } catch {
            Write-WinWardenLog -Component 'Appx' -Level ERROR -Message "Failed to remove $($p.Name): $($_.Exception.Message)"
        }
    }
    if ($Provisioned) {
        foreach ($pp in Get-WinWardenAppxProvisioned -Names $Names) {
            $pn = $pp.PackageName -replace "'", "''"
            try {
                Invoke-WinWardenAppx -Script "Remove-AppxProvisionedPackage -Online -PackageName '$pn' -ErrorAction Stop | Out-Null" | Out-Null
                Write-WinWardenLog -Component 'Appx' -Message "Removed provisioned package $($pp.DisplayName)"
            } catch {
                Write-WinWardenLog -Component 'Appx' -Level WARN -Message "Could not remove provisioned $($pp.DisplayName): $($_.Exception.Message)"
            }
        }
    }
    return @($removed | Select-Object -Unique)
}

function Get-WinWardenAppxRemoveState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    [pscustomobject]@{ Installed = @(Get-WinWardenAppxInstalled -Names @($Action.Packages) | ForEach-Object { $_.Name } | Select-Object -Unique) }
}
function Test-WinWardenAppxRemoveApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    return (@(Get-WinWardenAppxInstalled -Names @($Action.Packages)).Count -eq 0)
}
function Invoke-WinWardenAppxRemoveApply {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    Remove-WinWardenAppxPackages -Names @($Action.Packages) -Provisioned:([bool]$Action.Provisioned) | Out-Null
}
function Restore-WinWardenAppxRemoveState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    if (@($State.Installed).Count -gt 0) {
        Write-WinWardenLog -Component 'Appx' -Level WARN -Message ("App removal cannot be undone automatically. Reinstall from the Microsoft Store: " + (@($State.Installed) -join ', '))
    }
}
function Get-WinWardenAppxRemoveDescription { param($Action) @{ Target = "Apps: $(@($Action.Packages) -join ', ')"; New = 'removed' } }
function Format-WinWardenAppxRemoveState { param($State) if (@($State.Installed).Count) { 'installed: ' + (@($State.Installed) -join ', ') } else { '(not installed)' } }
#endregion
