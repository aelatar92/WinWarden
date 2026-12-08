<#
    Actions/Exec.ps1 : 'Exec' and 'AppxRemove' action types, plus the Appx helper.

      { "Type": "Exec", "Apply": "powercfg /hibernate off", "Revert": "powercfg /hibernate on",
        "Test": "-not (Test-Path \"$env:SystemDrive\\hiberfil.sys\")" }
        Apply/Revert/Test/Capture are PowerShell code taken ONLY from the catalog (never from a snapshot).
        Exec actions are undone by running 'Revert', fed with the value 'Capture' returned before the change.

      { "Type": "AppxRemove", "Packages": ["Microsoft.Copilot*"], "Provisioned": true }
        Not reversible: removed packages are recorded so they can be reinstalled from the Store.
#>

#region Exec -----------------------------------------------------------------------------------
# Exec code (Apply / Revert / Test / Capture) is taken from the catalog only, never from a snapshot:
# snapshots keep data (Applied, Captured) and Undo looks the code up again by item id and action index.
#   "Capture": optional code whose result (e.g. the previous Defender mode) is stored in the snapshot;
#              'Revert' receives it as $Captured ($null when there is none, so Revert needs a default).
#   "NoRevert": true -> Undo leaves the change in place on purpose (reported as 'not reverted').
function Invoke-WinWardenCode {
    <#
        -Strict (Apply, Revert): any error inside the code stops it and fails the step. The CLI always ran this way
        (ErrorActionPreference Stop); the GUI did not, and journaled a step whose command had failed as OK.
    #>
    param([Parameter(Mandatory)][string]$Code, $Captured, [switch]$Strict)
    $sb = [scriptblock]::Create("param(`$Captured)`n" + $Code)
    $global:LASTEXITCODE = 0
    if ($Strict) {
        # Errors are collected and checked here rather than with ErrorActionPreference Stop: under Stop, Windows
        # PowerShell 5.1 turns any stderr line of a native program (netsh, powercfg...) into a terminating error.
        # Native programs are judged by their exit code below.
        $ErrorActionPreference = 'Continue'
        $out = @(& $sb $Captured 2>&1)
        $errs = @($out | Where-Object { $_ -is [Management.Automation.ErrorRecord] -and [string]$_.FullyQualifiedErrorId -notlike 'NativeCommandError*' })
        if ($errs.Count) { throw $errs[0].Exception.Message }
        $result = @($out | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] })
    } else {
        $result = & $sb $Captured
    }
    if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { throw "Command exited with code $LASTEXITCODE" }
    return $result
}

function Get-WinWardenExecState {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    $captured = $null; $captureFailed = $false
    if ($Action.Capture) {
        # A Capture that fails is recorded and logged: Undo then leaves the setting alone instead of running Revert on a guess.
        try { $captured = Invoke-WinWardenCode -Code $Action.Capture 2>$null }
        catch {
            $captured = $null; $captureFailed = $true
            $label = if ($Action.Label) { $Action.Label } else { 'command' }
            Write-WinWardenLog -Component 'Exec' -Level WARN -Message "$label : could not read the current value before the change ($($_.Exception.Message)); Undo will leave this setting as it is."
        }
    }
    [pscustomobject]@{ Applied = (Test-WinWardenExecApplied -Action $Action); Captured = $captured; CaptureFailed = $captureFailed }
}
function Test-WinWardenExecApplied {
    param([Parameter(Mandatory)]$Action, [string]$UserRoot)
    if (-not $Action.Test) { return $null }
    # Errors from status checks (e.g. DISM without elevation) mean "unknown", not a failure worth reporting.
    try { $r = @(Invoke-WinWardenCode -Code $Action.Test 2>$null) } catch { return $null }
    # $null means "cannot tell here" (not connected to Wi-Fi, no such adapter): kept as $null (status Unknown)
    # instead of $false, which reported "not applied" after a successful apply. Several results (e.g. one per
    # adapter) mean applied only when every known one is true, not when there is any output.
    $r = @($r | Where-Object { $null -ne $_ })
    if ($r.Count -eq 0) { return $null }
    return (@($r | Where-Object { -not $_ }).Count -eq 0)
}
function Invoke-WinWardenExecApply { param([Parameter(Mandatory)]$Action, [string]$UserRoot) Invoke-WinWardenCode -Code $Action.Apply -Strict | Out-Null }
function Restore-WinWardenExecState {
    <# Returns 'NotReverted' when nothing was run; the engine reports those separately. #>
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $label = if ($Action.Label) { $Action.Label } else { 'command' }
    if ($Action.NoRevert) {
        if ($Action.Revert) { Invoke-WinWardenCode -Code $Action.Revert -Captured $State.Captured -Strict | Out-Null }
        return 'NotReverted'
    }
    # Already in place before the session: there is nothing to undo.
    if ($State.Applied -eq $true) { return }
    if ($State.PSObject.Properties['CaptureFailed'] -and $State.CaptureFailed) {
        Write-WinWardenLog -Component 'Undo' -Level WARN -Message "$label : the previous value could not be read before the change, so it was left as it is."
        return 'NotReverted'
    }
    # The state could not be read before the change: running Revert would be a guess.
    if ($null -eq $State.Applied -and $Action.Test) {
        Write-WinWardenLog -Component 'Undo' -Level WARN -Message "$label : the state before the change is unknown, so it was left as it is."
        return 'NotReverted'
    }
    Invoke-WinWardenCode -Code $Action.Revert -Captured $State.Captured -Strict | Out-Null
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
    param([string[]]$Names, [switch]$Provisioned, [switch]$ThrowOnError)
    $removed = New-Object System.Collections.Generic.List[string]
    $errors = New-Object System.Collections.Generic.List[string]
    foreach ($p in Get-WinWardenAppxInstalled -Names $Names) {
        if ($p.NonRemovable) { Write-WinWardenLog -Component 'Appx' -Level WARN -Message "$($p.Name) is marked non-removable - skipped."; continue }
        $full = $p.PackageFullName -replace "'", "''"
        try {
            Invoke-WinWardenAppx -Script "Remove-AppxPackage -Package '$full' -AllUsers -ErrorAction Stop" | Out-Null
            $removed.Add($p.Name)
            Write-WinWardenLog -Component 'Appx' -Level OK -Message "Removed $($p.Name)"
        } catch {
            Write-WinWardenLog -Component 'Appx' -Level ERROR -Message "Failed to remove $($p.Name): $($_.Exception.Message)"
            $errors.Add("$($p.Name): $($_.Exception.Message)")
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
    # As a catalog step, a package that could not be removed fails the step (it was reported OK before).
    if ($ThrowOnError -and $errors.Count) { throw "Could not remove $($errors -join '; ')" }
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
    # A package that could not be removed fails the item, so the result never reports a removal that did not happen.
    Remove-WinWardenAppxPackages -Names @($Action.Packages) -Provisioned:([bool]$Action.Provisioned) -ThrowOnError | Out-Null
}
function Restore-WinWardenAppxRemoveState {
    param([Parameter(Mandatory)]$Action, [Parameter(Mandatory)]$State, [string]$UserRoot)
    $was = @(@($State.Installed) | Where-Object { $_ })
    if (-not $was.Count) { return }
    $now = @(Get-WinWardenAppxInstalled -Names $was | ForEach-Object { $_.Name })
    $gone = @($was | Where-Object { $_ -notin $now })
    if ($gone.Count) {
        # Reported as 'left in place', not as restored: the apps are gone.
        Write-WinWardenLog -Component 'Appx' -Level WARN -Message ("App removal cannot be undone automatically. Reinstall from the Microsoft Store: " + ($gone -join ', '))
        return 'NotReverted'
    }
}
function Get-WinWardenAppxRemoveDescription { param($Action) @{ Target = "Apps: $(@($Action.Packages) -join ', ')"; New = 'removed' } }
function Format-WinWardenAppxRemoveState { param($State) if (@($State.Installed).Count) { 'installed: ' + (@($State.Installed) -join ', ') } else { '(not installed)' } }
#endregion
