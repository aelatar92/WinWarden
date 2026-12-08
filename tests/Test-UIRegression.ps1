# Standalone fixture checks; no WPF, Explorer, or system actions.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidOverwritingBuiltInCmdlets', '', Justification = 'Test doubles: the fixture must not open Explorer or wait for input.')]
param()
$ErrorActionPreference = 'Stop'
$src = Join-Path (Split-Path $PSScriptRoot) src
. (Join-Path $src Core/Logging.ps1)
. (Join-Path $src UI/Gui.ps1)
. (Join-Path $src UI/Tui.ps1)

# Exercise the actual button callback without constructing the window.
$registration = (Get-Command Register-WinWardenEvents).ScriptBlock.Ast.Find({
    param($node)
    $node -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Expression.Extent.Text -eq '$c.LogsFolder' -and $node.Member.Value -eq 'Add_Click'
}, $true)
$click = $registration.Arguments[0].ScriptBlock.GetScriptBlock()
function Get-WinWardenDataPath { param($Child) Join-Path $src "Default/$Child" }
function Start-Process { param($FilePath, $ArgumentList) $script:opened = $ArgumentList }
function Invoke-Item { param($LiteralPath) $script:opened = $LiteralPath }
$directory = Join-Path $src 'alternate log location [fixture]'
Initialize-WinWardenLog -Directory $directory | Out-Null
& $click
if ($opened -ne $directory) { throw "Logs button opened '$opened' instead of '$directory'." }
'PASS: Logs button opens the active log directory as a literal path.'

# Zero is not a menu entry (PowerShell index -1 selects the final item).
function Show-WinWardenTuiHeader { }
function Get-WinWardenItem {
    [pscustomobject]@{ Id = 'fixture'; Title = 'fixture'; Risk = 'Safe'; Kind = 'Repair'; Supported = $true }
}
function Invoke-WinWardenCli { param($P) $script:dispatches += $P.Repair }
function Read-Host { '' }
function Read-WinWardenChoice {
    if (-not $choices.Count) { throw 'Unexpected extra menu read.' }
    $choices.Dequeue()
}
$choices = [Collections.Queue]::new()
foreach ($choice in '0', 'oops', '9999999999999999999', '1', 'B') { $choices.Enqueue($choice) }
$script:dispatches = @()
Invoke-WinWardenTuiRunner -Category Fixture
if ($choices.Count -or $dispatches.Count -ne 1 -or $dispatches[0] -ne 'fixture') {
    throw "Invalid input must not run a repair or leave the menu; dispatched $($dispatches.Count), $($choices.Count) inputs unread."
}
'PASS: Invalid runner choices neither dispatch nor leave the menu; valid input runs once.'
