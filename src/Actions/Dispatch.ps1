<#
    Actions/Dispatch.ps1 : one entry point per verb, routed to the action type implementation.

    Every action type <T> implements:
      Get-WinWarden<T>State        current state (serialisable, stored in the snapshot)
      Test-WinWarden<T>Applied     $true / $false / $null (not present or not testable)
      Invoke-WinWarden<T>Apply     apply the desired state
      Restore-WinWarden<T>State    put a captured state back
      Get-WinWarden<T>Description  @{ Target; New } for previews
      Format-WinWarden<T>State     human readable state for previews
#>

function Test-WinWardenActionIsUserScoped {
    <# HKCU registry actions run once per targeted user hive; everything else is machine-wide. #>
    param($Action)
    return ($Action.Type -eq 'Registry' -and $Action.Path -match '^(HKCU:|HKEY_CURRENT_USER)')
}

function Invoke-WinWardenActionVerb {
    param(
        [Parameter(Mandatory)][ValidateSet('State', 'Test', 'Apply', 'Restore', 'Describe', 'Format')][string]$Verb,
        [Parameter(Mandatory)]$Action,
        $State,
        [string]$UserRoot
    )
    $t = $Action.Type
    switch ($Verb) {
        'State'    { return (& "Get-WinWarden${t}State" -Action $Action -UserRoot $UserRoot) }
        'Test'     { return (& "Test-WinWarden${t}Applied" -Action $Action -UserRoot $UserRoot) }
        'Apply'    { & "Invoke-WinWarden${t}Apply" -Action $Action -UserRoot $UserRoot; return }
        'Restore'  { return (& "Restore-WinWarden${t}State" -Action $Action -State $State -UserRoot $UserRoot) }
        'Describe' { return (& "Get-WinWarden${t}Description" -Action $Action) }
        'Format'   { return (& "Format-WinWarden${t}State" -State $State) }
    }
}

function Complete-WinWardenActionState {
    <#
        Optional per-type hook run right after a successful apply: returns the snapshot state extended with what
        the apply changed besides the target itself (Complete-WinWarden<Type>State), or $null when the type has
        nothing to add.
    #>
    param([Parameter(Mandatory)]$Action, $State, [string]$UserRoot)
    $fn = "Complete-WinWarden$($Action.Type)State"
    if (-not (Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue)) { return $null }
    return (& $fn -Action $Action -State $State -UserRoot $UserRoot)
}

function Get-WinWardenActionDefaultState {
    <# Fallback state for Revert when no snapshot exists. $null = cannot revert this action safely. #>
    param($Action, [string]$UserRoot)
    switch ($Action.Type) {
        'Registry' { return (Get-WinWardenRegistryDefaultState -Action $Action -UserRoot $UserRoot) }
        'Exec' { return [pscustomobject]@{ Applied = $false; Captured = $null } }   # Restore runs the Revert code with its defaults
        'FirewallRule' { return [pscustomobject]@{ Exists = $false } } # rule did not exist by default
        'Service' {
            if ($Action.Default) { return [pscustomobject]@{ Exists = $true; StartupType = $Action.Default } }
            return $null
        }
        'Task' {
            # Only a documented default: some tasks ship disabled, so 'Enabled' would be a guess.
            if ($Action.Default) { return [pscustomobject]@{ Exists = $true; State = [string]$Action.Default } }
            return $null
        }
        default { return $null }
    }
}
