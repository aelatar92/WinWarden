<#
.SYNOPSIS
    Runs INSIDE Windows Sandbox only: drives the WinWarden GUI with UI Automation the way a user would.

.DESCRIPTION
    Started by tests\Sandbox\Start-SandboxTest.ps1 -Gui through the .wsb LogonCommand. It refuses to run anywhere
    else: it really applies the Balanced profile.

      1. Build dist\WinWarden.ps1 and take a baseline audit with the CLI (-Audit -Json).
      2. Start the GUI, wait for its first audit, then open every sidebar page and take a screenshot of each.
         Every dialog that appears is recorded (title + text) and closed.
      3. Dashboard -> "Preview Balanced profile" -> tick the acknowledgements -> "Apply now"; wait until done.
      4. Close the GUI, audit with the CLI, start the GUI again (with sessions on disk now).
      5. History -> "Restore original state" -> Yes; wait until done; close the GUI.
      6. Audit with the CLI again: it must match the baseline. Collect WinWarden's log lines (ERROR / WARN).

    Results: <Out>\gui.json, <Out>\gui-*.png, <Out>\gui-log-*.txt, <Out>\done.json.
#>
param(
    [string]$Repo = 'C:\WWsrc',
    [string]$Out = 'C:\WWout',
    [switch]$NoShutdown
)
$ErrorActionPreference = 'Stop'
if ($env:USERNAME -ne 'WDAGUtilityAccount' -or -not (Test-Path 'C:\Users\WDAGUtilityAccount')) {
    throw 'Refusing to run: this script changes system settings and only runs inside Windows Sandbox.'
}
New-Item -ItemType Directory -Force -Path $Out | Out-Null
Start-Transcript -LiteralPath (Join-Path $Out 'transcript.txt') -Force | Out-Null
function Write-Phase([string]$Name) { Set-Content -LiteralPath (Join-Path $Out 'phase.txt') -Value "$((Get-Date).ToString('HH:mm:ss')) $Name"; Write-Host "== $Name" }
$t0 = Get-Date
$events = New-Object System.Collections.Generic.List[object]   # everything notable, in order
function Add-Event([string]$Kind, [string]$Text) { $events.Add([pscustomobject]@{ Time = (Get-Date).ToString('HH:mm:ss'); Kind = $Kind; Text = $Text }); Write-Host "[$Kind] $Text" }

Write-Phase 'copy'
$work = 'C:\WW'
& robocopy.exe $Repo $work /E /XD .git dist /NFL /NDL /NJH /NJS /NP | Out-Null
$ps51 = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
Write-Phase 'build'
$o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File (Join-Path $work 'build\Build.ps1') 2>&1
if ($LASTEXITCODE -ne 0) { Add-Event 'BuildFailed' (($o | ForEach-Object { "$_" }) -join "`n") }
$dist = Join-Path $work 'dist\WinWarden.ps1'

function Get-AuditMap {
    $o = & $ps51 -NoProfile -ExecutionPolicy Bypass -File $dist -Audit -Json 2>&1
    $line = $o | ForEach-Object { "$_" } | Where-Object { $_ -match '^\s*\{.*"Items"' } | Select-Object -Last 1
    if (-not $line) { throw "-Audit -Json gave no JSON (exit $LASTEXITCODE)" }
    $m = @{}; foreach ($i in @(($line | ConvertFrom-Json).Items)) { $m[$i.Id] = $i.Status }
    return $m
}

#region UI Automation helpers ------------------------------------------------------------------
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System; using System.Drawing; using System.Runtime.InteropServices;
public static class WwShot {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern bool PrintWindow(IntPtr h, IntPtr hdc, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    public static void Save(IntPtr h, string path) {
        RECT r; GetWindowRect(h, out r);
        int w = r.R - r.L, ht = r.B - r.T;
        if (w <= 0 || ht <= 0) throw new Exception("window has no size");
        using (Bitmap bmp = new Bitmap(w, ht)) {
            using (Graphics g = Graphics.FromImage(bmp)) {
                IntPtr dc = g.GetHdc(); bool ok = PrintWindow(h, dc, 2); g.ReleaseHdc(dc);   // 2 = PW_RENDERFULLCONTENT (WPF)
                if (!ok) g.CopyFromScreen(r.L, r.T, 0, 0, new Size(w, ht));
            }
            bmp.Save(path, System.Drawing.Imaging.ImageFormat.Png);
        }
    }
}
'@
$AE = [Windows.Automation.AutomationElement]
$Scope = [Windows.Automation.TreeScope]
function New-Cond($Property, $Value) { New-Object Windows.Automation.PropertyCondition($Property, $Value) }
function Find-Id($El, [string]$Id) { if (-not $El) { return $null }; try { $El.FindFirst($Scope::Descendants, (New-Cond $AE::AutomationIdProperty $Id)) } catch { $null } }
function Get-Name($El) { if ($El) { try { $El.Current.Name } catch { '' } } }
function Invoke-El($El) { $El.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }

$script:Gui = $null   # @{ Proc; Pid; Main }
$script:PollSec = 5
function Get-GuiWindows {
    <# Top-level windows of the GUI process (owned dialogs included). #>
    if (-not $script:Gui) { return @() }
    $list = @()
    try { $list += @($AE::RootElement.FindAll($Scope::Children, (New-Cond $AE::ProcessIdProperty $script:Gui.Pid))) } catch { }
    if ($script:Gui.Main) {
        try { $list += @($script:Gui.Main.FindAll($Scope::Children, (New-Cond $AE::ControlTypeProperty ([Windows.Automation.ControlType]::Window)))) } catch { }
    }
    # An owned window can show up both ways: keep one per window handle.
    $seen = @{}
    return @($list | Where-Object { $h = try { $_.Current.NativeWindowHandle } catch { 0 }; if ($h -and $seen.ContainsKey($h)) { $false } else { $seen[$h] = 1; $true } })
}
$script:Shot = 0
function Save-Shot($El, [string]$Name) {
    $script:Shot++
    $file = Join-Path $Out ('gui-{0:D2}-{1}.png' -f $script:Shot, ($Name -replace '[^\w\-]+', '_'))
    try { [WwShot]::Save([IntPtr]$El.Current.NativeWindowHandle, $file) } catch { Add-Event 'ShotFailed' "$Name : $($_.Exception.Message)" }
}
function Resolve-Dialogs([string]$Context, [ValidateSet('No', 'Yes')][string]$Answer = 'No') {
    <# Records and closes every WinWarden message box. Returns what it saw. #>
    $seen = @()
    $mainHandle = try { $script:Gui.Main.Current.NativeWindowHandle } catch { 0 }
    foreach ($w in @(Get-GuiWindows)) {
        $wh = try { $w.Current.NativeWindowHandle } catch { 0 }
        if ($wh -eq $mainHandle) { continue }   # message boxes are separate windows
        # A closed dialog can linger in UI Automation for a moment with no size: it is not on screen any more.
        $r = try { $w.Current.BoundingRectangle } catch { [Windows.Rect]::Empty }
        if ($r.IsEmpty -or $r.Width -le 0) { continue }
        $yes = Find-Id $w 'DlgYes'; if (-not $yes) { continue }
        $d = [pscustomobject]@{ Context = $Context; Title = (Get-Name (Find-Id $w 'DlgTitle')); Text = (Get-Name (Find-Id $w 'DlgText')) }
        Save-Shot $w "dialog-$Context"
        Add-Event 'Dialog' "$Context | $($d.Title) | $($d.Text)"
        $no = Find-Id $w 'DlgNo'
        $btn = if ($Answer -eq 'No' -and $no -and -not $no.Current.IsOffscreen) { $no } else { $yes }
        try { Invoke-El $btn } catch { Add-Event 'HarnessError' "could not close dialog: $($_.Exception.Message)" }
        # Wait until it is really gone, so the next poll does not record it again.
        $h = $w.Current.NativeWindowHandle; $end = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $end -and @(Get-GuiWindows | Where-Object { $_.Current.NativeWindowHandle -eq $h }).Count) { Start-Sleep -Milliseconds 300 }
        $seen += $d
    }
    return $seen
}
function Find-TopId($El, [string]$Id) {
    <# Cheap lookup among the window's direct automation children. The overlay and status-line TextBlocks sit only in
       panels without automation peers, so they are direct children of the window. A full descendant search on every
       poll is answered on the GUI thread and slows the app down once big grids are loaded. #>
    if (-not $El) { return $null }
    try { $El.FindFirst($Scope::Children, (New-Cond $AE::AutomationIdProperty $Id)) } catch { $null }
}
function Test-Busy {
    <# A job runs: the overlay is up, or a quiet background job shows "<title>..." in the status line. #>
    $b = Find-TopId $script:Gui.Main 'BusyTitle'
    if ($b -and -not $b.Current.IsOffscreen) { return $true }
    $s = Find-TopId $script:Gui.Main 'SelSummary'
    if (-not $s) { $s = Find-Id $script:Gui.Main 'SelSummary'; if (-not $script:WarnedDeep) { $script:WarnedDeep = $true; Add-Event 'HarnessNote' 'SelSummary is not a direct child: using the slow search' } }
    return ((Get-Name $s) -like '*...')
}
function Wait-Idle([string]$Context, [int]$TimeoutSec = 180, [int]$QuietSec = 4) {
    <# Waits until no job runs for $QuietSec seconds; closes (and records) dialogs meanwhile. #>
    $end = (Get-Date).AddSeconds($TimeoutSec); $quiet = 0; $dialogs = @()
    while ((Get-Date) -lt $end) {
        if ($script:Gui.Proc.HasExited) { Add-Event 'GuiExited' "$Context : GUI process exited (code $($script:Gui.Proc.ExitCode))"; return $dialogs }
        $dialogs += @(Resolve-Dialogs $Context)
        if (Test-Busy) { $quiet = 0 } else { $quiet += $script:PollSec }
        if ($quiet -ge $QuietSec) { return $dialogs }
        Start-Sleep -Seconds $script:PollSec   # UI Automation calls run on the GUI thread: poll gently
    }
    $what = Get-Name (Find-TopId $script:Gui.Main 'SelSummary')
    $ov = Find-TopId $script:Gui.Main 'BusyTitle'; if ($ov -and -not $ov.Current.IsOffscreen) { $what = Get-Name $ov }
    # CPU of the GUI process over 10 s: ~1 core busy means its UI thread is working, ~0 means it waits.
    $p = Get-Process -Id $script:Gui.Pid -ErrorAction SilentlyContinue; $c0 = $p.TotalProcessorTime.TotalSeconds; Start-Sleep -Seconds 10
    $p.Refresh(); $cpu = [math]::Round(($p.TotalProcessorTime.TotalSeconds - $c0) / 10 * 100)
    Add-Event 'Timeout' "$Context : still busy after $TimeoutSec s ($what); GUI CPU $cpu% of one core, $($p.Threads.Count) threads"
    return $dialogs
}
function Start-Gui([string]$Tag) {
    $so = Join-Path $Out "gui-stdout-$Tag.txt"; $se = Join-Path $Out "gui-stderr-$Tag.txt"
    $p = Start-Process -FilePath $ps51 -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', $dist, '-GUI') -PassThru -RedirectStandardOutput $so -RedirectStandardError $se
    $null = $p.Handle   # keeps the process handle so ExitCode is readable after it exits
    $script:Gui = @{ Proc = $p; Pid = $p.Id; Main = $null }
    $end = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $end -and -not $p.HasExited) {
        $m = @(Get-GuiWindows | Where-Object { (Get-Name $_) -eq 'WinWarden' })[0]
        if ($m) { $script:Gui.Main = $m; break }
        Start-Sleep -Seconds 1
    }
    if (-not $script:Gui.Main) { throw "GUI window did not appear ($Tag); exited=$($p.HasExited)" }
    Add-Event 'GuiStarted' "$Tag pid $($p.Id) after $([int]((Get-Date) - $p.StartTime).TotalSeconds) s"
    try { $script:Gui.Main.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState('Maximized') } catch { }
    Start-Sleep -Seconds 3
    $null = Wait-Idle "startup-$Tag" 300
}
function Stop-Gui([string]$Tag) {
    try { $script:Gui.Main.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close() } catch { Add-Event 'HarnessError' "close: $($_.Exception.Message)" }
    $null = Resolve-Dialogs "close-$Tag"
    if (-not $script:Gui.Proc.WaitForExit(30000)) { Add-Event 'CloseHung' "$Tag : GUI did not exit within 30 s; killed"; $script:Gui.Proc.Kill() }
    else { Add-Event 'GuiClosed' "$Tag exit code $($script:Gui.Proc.ExitCode)" }
}
# Sidebar entries (key -> label), same as Initialize-WinWardenNav in src\UI\Gui.ps1. Section headers are left out.
$navPages = [ordered]@{
    'Dashboard' = 'Dashboard'; 'Selected' = 'Selected'; 'Cat:Privacy' = 'Privacy'; 'Cat:Ads' = 'Ads & suggestions'; 'Cat:AI' = 'AI features'
    'Cat:Browsers' = 'Browsers'; 'Cat:Security' = 'Security'; 'Cat:Updates' = 'Windows Update'; 'Cat:Interface' = 'Interface'
    'Cat:Performance' = 'Performance'; 'Cat:Features' = 'Windows features'; 'Apps' = 'Apps'; 'LiveMonitor' = 'Live monitor'
    'SecAudit' = 'Security audit'; 'Bench' = 'Benchmark'; 'NetOverview' = 'Overview'; 'Group:Network:Diagnostics' = 'Diagnostics'
    'Group:Network:Repairs' = 'Repairs'; 'Group:Network:Privacy & Security' = 'Privacy & security'; 'Group:Network:Monitor' = 'Monitor'
    'Services' = 'Services'; 'Startup' = 'Startup & tasks'; 'Menu' = 'Context menu'; 'Hosts' = 'Hosts file'; 'Firewall' = 'Firewall center'
    'Group:Tools:Privacy tools' = 'Privacy tools'; 'Group:Tools:Hardware' = 'Hardware'; 'Group:Tools:Backup' = 'Backup'
    'Cat:Maintenance' = 'Maintenance'; 'Cleaner' = 'Privacy cleaner'; 'Fleet' = 'Fleet'; 'History' = 'History'; 'Logs' = 'Logs'; 'Settings' = 'Settings'
}
function Open-Page([string]$Key) {
    <# The sidebar is virtualized: walk every entry with ItemContainerPattern, realize it, and pick it by its label. #>
    $label = $navPages[$Key]
    $nav = Find-Id $script:Gui.Main 'Nav'
    $icp = $nav.GetCurrentPattern([Windows.Automation.ItemContainerPattern]::Pattern)
    $textCond = New-Cond $AE::ControlTypeProperty ([Windows.Automation.ControlType]::Text)
    $prev = $null; $hit = $null; $n = 0
    while ($n -lt 100) {
        $it = $icp.FindItemByProperty($prev, $null, $null); if (-not $it) { break }; $n++
        try { $it.GetCurrentPattern([Windows.Automation.VirtualizedItemPattern]::Pattern).Realize() } catch { }
        $texts = @($it.FindAll($Scope::Descendants, $textCond) | ForEach-Object { Get-Name $_ })
        if ($texts -contains $label) { $hit = $it; break }
        $prev = $it
    }
    if (-not $hit) { throw "sidebar entry '$label' not found ($n entries walked)" }
    try { $hit.GetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern).ScrollIntoView() } catch { }
    $hit.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 1500
}
#endregion

$result = [ordered]@{ Started = $t0.ToString('o') }
try {
    Write-Phase 'audit-before'
    $audit0 = Get-AuditMap

    # --- 1) Page tour --------------------------------------------------------------------------
    Write-Phase 'gui-tour'
    Start-Gui 'first'
    Save-Shot $script:Gui.Main 'start'
    $pages = @()
    foreach ($k in @($navPages.Keys)) {
        $err = $null
        try { Open-Page $k } catch { $err = $_.Exception.Message; Add-Event 'NavError' "$k : $err" }
        $dl = @(Wait-Idle "page-$k" 240)
        Save-Shot $script:Gui.Main "page-$k"
        # Which sidebar entry is highlighted now (proves the page really changed).
        $sel = ''
        try {
            $s = @((Find-Id $script:Gui.Main 'Nav').GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())[0]
            $sel = (@($s.FindAll($Scope::Descendants, (New-Cond $AE::ControlTypeProperty ([Windows.Automation.ControlType]::Text))) | ForEach-Object { Get-Name $_ } | Where-Object { $_ -match '\w{2}' }) -join ' ')
        } catch { }
        if ($sel -ne $navPages[$k]) { Add-Event 'NavWrong' "$k : highlighted entry is '$sel'" }
        $pages += [pscustomobject]@{ Key = $k; Highlighted = $sel; Error = $err; Dialogs = $dl.Count }
        if ($script:Gui.Proc.HasExited) { break }
    }
    $result.Pages = $pages

    # --- 2) Balanced through Preview -> Apply --------------------------------------------------
    Write-Phase 'gui-apply'
    Open-Page 'Dashboard'
    Invoke-El (Find-Id $script:Gui.Main 'QaBalanced')
    $pv = $null; $end = (Get-Date).AddSeconds(120)
    while (-not $pv -and (Get-Date) -lt $end) {
        $pv = @(Get-GuiWindows | Where-Object { (Get-Name $_) -like '*Preview*' })[0]
        if (-not $pv) { $null = Resolve-Dialogs 'preview-open'; Start-Sleep -Seconds 1 }
    }
    if (-not $pv) { throw 'Preview window did not open' }
    Start-Sleep -Seconds 2
    $result.PreviewSub = Get-Name (Find-Id $pv 'PvSub')
    $result.PreviewNotes = Get-Name (Find-Id $pv 'PvNotes')
    $acks = @($pv.FindAll($Scope::Descendants, (New-Cond $AE::ControlTypeProperty ([Windows.Automation.ControlType]::CheckBox))) | Where-Object { $_.Current.AutomationId -ne 'PvBench' })
    $result.PreviewAcks = @($acks | ForEach-Object { Get-Name $_ })
    Save-Shot $pv 'preview-balanced'
    foreach ($a in $acks) {
        $tp = $a.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
        if ($tp.Current.ToggleState -ne 'On') { $tp.Toggle() }
    }
    Start-Sleep -Milliseconds 500
    $apply = Find-Id $pv 'PvApply'
    $result.ApplyEnabledAfterAcks = $apply.Current.IsEnabled
    Invoke-El $apply
    Start-Sleep -Seconds 3
    $result.ApplyDialogs = @(Wait-Idle 'apply' 1200 6)
    $result.ToastAfterApply = Get-Name (Find-Id $script:Gui.Main 'ToastText')
    $result.ScoreAfterApply = Get-Name (Find-Id $script:Gui.Main 'ScoreText')
    $result.ScoreHintAfterApply = Get-Name (Find-Id $script:Gui.Main 'ScoreHint')
    # The banner Border has no automation peer; its "Restart now" button does (never pressed here).
    $rb = $script:Gui.Main.FindFirst($Scope::Descendants, (New-Cond $AE::NameProperty 'Restart now'))
    $result.RestartBannerShown = [bool]($rb -and -not $rb.Current.IsOffscreen)
    Save-Shot $script:Gui.Main 'after-apply'
    Open-Page 'History'; $null = Wait-Idle 'history-after-apply' 60
    Save-Shot $script:Gui.Main 'history-after-apply'
    Stop-Gui 'first'

    Write-Phase 'audit-after-apply'
    $audit1 = Get-AuditMap
    $result.NewlyApplied = @($audit1.Keys | Where-Object { $audit1[$_] -eq 'Applied' -and $audit0[$_] -ne 'Applied' } | Sort-Object)

    # --- 3) Restore original state from History -----------------------------------------------
    Write-Phase 'gui-undo'
    Start-Gui 'second'
    Open-Page 'History'; $null = Wait-Idle 'history' 60
    Save-Shot $script:Gui.Main 'history-before-undo'
    Invoke-El (Find-Id $script:Gui.Main 'HistUndoAll')
    $confirm = $null; $end = (Get-Date).AddSeconds(30)
    while (-not $confirm -and (Get-Date) -lt $end) {
        $mh = $script:Gui.Main.Current.NativeWindowHandle
        $confirm = @(Get-GuiWindows | Where-Object { $_.Current.NativeWindowHandle -ne $mh -and (Find-Id $_ 'DlgYes') })[0]
        if (-not $confirm) { Start-Sleep -Milliseconds 500 }
    }
    if (-not $confirm) { throw '"Restore original state" showed no confirmation' }
    $result.UndoConfirmText = Get-Name (Find-Id $confirm 'DlgText')
    Save-Shot $confirm 'undo-confirm'
    Invoke-El (Find-Id $confirm 'DlgYes')
    Start-Sleep -Seconds 3
    $result.UndoDialogs = @(Wait-Idle 'undo' 1200 6)
    Save-Shot $script:Gui.Main 'after-undo'
    Stop-Gui 'second'

    Write-Phase 'audit-after-undo'
    $audit2 = Get-AuditMap
    $result.DifferentAfterUndo = @($audit0.Keys | Where-Object { $audit0[$_] -ne $audit2[$_] } | Sort-Object | ForEach-Object { [pscustomobject]@{ Id = $_; Before = $audit0[$_]; AfterUndo = $audit2[$_] } })
} catch {
    Add-Event 'HarnessError' "$($_.Exception.Message) @ $($_.InvocationInfo.ScriptLineNumber)"
    if ($script:Gui -and -not $script:Gui.Proc.HasExited) { try { Save-Shot $script:Gui.Main 'harness-error' } catch { }; $script:Gui.Proc.Kill() }
}

# WinWarden's own log: every ERROR and WARN line written during the run.
$logDir = Join-Path $env:ProgramData 'WinWarden\Logs'
$logLines = @(Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue | ForEach-Object { [IO.File]::ReadAllLines($_.FullName) })
$logLines | Set-Content -LiteralPath (Join-Path $Out 'gui-log-all.txt') -Encoding UTF8
$logEntries = @($logLines | Where-Object { $_.Trim() } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { [pscustomobject]@{ Level = 'RAW'; Component = ''; Message = $_ } } })
$fmt = { "$($_.Time) $($_.Level) [$($_.Component)] $($_.Message)" }
$result.LogErrors = @($logEntries | Where-Object { $_.Level -in 'ERROR', 'RAW' } | ForEach-Object $fmt)
$result.LogWarnings = @($logEntries | Where-Object { $_.Level -eq 'WARN' } | ForEach-Object $fmt)
$result.Events = $events.ToArray()
$result.Minutes = [math]::Round(((Get-Date) - $t0).TotalMinutes, 1)
$result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $Out 'gui.json') -Encoding UTF8
Set-Content -LiteralPath (Join-Path $Out 'done.json') -Value (@{ Mode = 'Gui'; Minutes = $result.Minutes } | ConvertTo-Json)
Write-Phase 'done'
Stop-Transcript | Out-Null
if (-not $NoShutdown) { & shutdown.exe /s /t 15 }
