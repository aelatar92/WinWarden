# PSScriptAnalyzer settings for WinWarden (used by CI and by:
#   Invoke-ScriptAnalyzer -Path src -Recurse -Settings .\PSScriptAnalyzerSettings.psd1)
#
# Every rule runs except the ones below. Each exclusion is a deliberate design choice, not a hidden problem:
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @(
        # WinWarden is an interactive console/GUI tool: coloured console output is its user interface.
        'PSAvoidUsingWriteHost',
        # Public function names (Get-WinWardenSessions, Remove-WinWardenApps...) are used by the CLI, the GUI,
        # scheduled tasks and saved configurations; renaming them would break those callers.
        'PSUseSingularNouns',
        # Every change goes through WinWarden's own preview -> confirm -> snapshot -> undo flow (-DryRun is the
        # equivalent of -WhatIf), so the internal functions do not also implement ShouldProcess.
        'PSUseShouldProcessForStateChangingFunctions',
        # Action and handler functions share one signature (Action, State, UserRoot / Item) that the dispatcher
        # calls; many of them do not need every parameter.
        'PSReviewUnusedParameter',
        # $global:WinWardenSync is the one synchronized hashtable shared between the GUI thread and its background
        # runspaces (documented in Core\Engine.ps1).
        'PSAvoidGlobalVars'
    )
}
