<#
    UI/Gui.ps1 : WPF graphical interface ("cyber" theme). A thin client over the same engine the CLI uses.

    Threading: the window runs on this STA thread. Engine work runs in one background runspace that has every
    WinWarden function loaded; it reports through $global:WinWardenSync.Queue, drained by a DispatcherTimer.
    Jobs are queued and run one at a time, so a click during a running job is never lost.

    Event handlers are plain script-scope scriptblocks (no GetNewClosure) so they can call WinWarden functions;
    window state lives in $script:G.
#>

$script:G = $null
$script:WinWardenAccents = @{
    'Neon cyan'     = @{ Color = '#00E5FF'; Fg = '#00131A'; Soft = '#0A2A33'; Line = '#0F4A57' }
    'Matrix green'  = @{ Color = '#39FF88'; Fg = '#001A0B'; Soft = '#0A2A1A'; Line = '#145A33' }
    'Synth magenta' = @{ Color = '#FF2BD6'; Fg = '#1A0016'; Soft = '#2A0A26'; Line = '#5A1450' }
}

#region Infrastructure --------------------------------------------------------------------------
function Initialize-WinWardenWpf {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml, System.Windows.Forms
    if (-not ('WinWarden.ItemVM' -as [type])) { Add-Type -TypeDefinition (Get-WinWardenResource -RelativePath 'UI/ViewModels.cs') -Language CSharp }
    $app = [System.Windows.Application]::Current
    if (-not $app) { $app = New-Object System.Windows.Application; $app.ShutdownMode = 'OnExplicitShutdown' }
    if ($app.Resources.MergedDictionaries.Count -eq 0) {
        $app.Resources.MergedDictionaries.Add([Windows.Markup.XamlReader]::Parse((Get-WinWardenResource -RelativePath 'UI/Xaml/Theme.Cyber.xaml')))
        $app.Resources.MergedDictionaries.Add([Windows.Markup.XamlReader]::Parse((Get-WinWardenResource -RelativePath 'UI/Xaml/Styles.xaml')))
    }
    return $app
}

function Set-WinWardenAccent {
    <# Swaps the accent brushes in the theme dictionary; every DynamicResource updates live. #>
    param([string]$Name = 'Neon cyan')
    if (-not $script:WinWardenAccents.ContainsKey($Name)) { $Name = 'Neon cyan' }
    $a = $script:WinWardenAccents[$Name]
    $theme = [System.Windows.Application]::Current.Resources.MergedDictionaries[0]
    # Values must be real WPF objects (not PSObject wrappers), hence the explicit casts and .Freeze().
    foreach ($pair in @(@('Accent', $a.Color), @('AccentFg', $a.Fg), @('AccentSoft', $a.Soft), @('AccentLine', $a.Line))) {
        $color = [System.Windows.Media.Color][System.Windows.Media.ColorConverter]::ConvertFromString($pair[1])
        $brush = [System.Windows.Media.SolidColorBrush]::new($color); $brush.Freeze()
        $theme.Remove($pair[0]); $theme.Add($pair[0], $brush)
        if ($pair[0] -eq 'Accent') { $theme.Remove('AccentColor'); $theme.Add('AccentColor', $color) }
    }
}

function Set-WinWardenTitleBar {
    param($Window)
    if (-not $Window) { return }
    $h = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
    if ($h -ne [IntPtr]::Zero) {
        [WinWarden.Native]::SetDarkTitleBar($h, $true)
        [WinWarden.Native]::SetCaptionColor($h, 0x00100A06)   # #060A10 as COLORREF (0x00BBGGRR)
    }
}

function New-WinWardenWindow {
    <# Parses a XAML window and returns it plus a hashtable of its named controls. #>
    param([string]$Resource)
    $xaml = Get-WinWardenResource -RelativePath $Resource
    $win = [Windows.Markup.XamlReader]::Parse($xaml)
    $named = @{}
    foreach ($m in [regex]::Matches($xaml, 'x:Name="([^"]+)"')) { $ctl = $win.FindName($m.Groups[1].Value); if ($ctl) { $named[$m.Groups[1].Value] = $ctl } }
    $win.Add_SourceInitialized({ param($s, $e) Set-WinWardenTitleBar -Window $s })
    return @{ Window = $win; C = $named }
}

function ConvertTo-WinWardenDataTable {
    <# PowerShell objects -> DataTable (reliable WPF binding, auto-generated columns and RowFilter). #>
    param([object[]]$Rows)
    $dt = New-Object System.Data.DataTable
    $rows = @($Rows | Where-Object { $null -ne $_ })
    if (-not $rows) { return , $dt }
    $cols = @($rows[0].PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($c in $cols) { [void]$dt.Columns.Add($c, [string]) }
    foreach ($r in $rows) {
        $dr = $dt.NewRow()
        foreach ($c in $cols) {
            $v = $r.$c
            if ($v -is [array]) { $v = ($v | ForEach-Object { [string]$_ }) -join ', ' }
            $dr[$c] = [string]$v
        }
        $dt.Rows.Add($dr)
    }
    return , $dt
}

function ConvertTo-WinWardenLikeFilter {
    <# Escapes user text for DataView.RowFilter LIKE expressions. #>
    param([string]$Text)
    $t = $Text -replace "'", "''"
    return ($t -replace '([\[\]\*%])', '[$1]')
}

function Get-WinWardenJobRunspace {
    <# One reusable runspace preloaded with every WinWarden function and variable. #>
    if ($script:G.Runspace -and $script:G.Runspace.RunspaceStateInfo.State -eq 'Opened') { return $script:G.Runspace }
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($f in Get-ChildItem function: | Where-Object { $_.Name -match 'WinWarden' }) {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($f.Name, $f.Definition)))
    }
    foreach ($v in Get-Variable -Scope Script | Where-Object { $_.Name -like 'WinWarden*' }) {
        $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry($v.Name, $v.Value, '')))
    }
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('WinWardenSync', $global:WinWardenSync, '')))
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('WinWardenConsole', $false, '')))
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('ProgressPreference', 'SilentlyContinue', '')))
    # Same as the CLI (WinWarden.ps1): a new runspace starts at 'Continue', where a failed cmdlet in an apply or
    # undo step is only written to the error stream and the step is recorded as done.
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('ErrorActionPreference', 'Stop', '')))
    $rs = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.ApartmentState = 'STA'; $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $script:G.Runspace = $rs
    return $rs
}

function Start-WinWardenJob {
    <#
        Queues $Work for the background runspace. $OnDone receives (output, errorText) on the UI thread.
        -Quiet keeps the overlay hidden (status line only). Jobs run one at a time, in order.
    #>
    param([string]$Title, [scriptblock]$Work, [hashtable]$Arguments = @{}, [scriptblock]$OnDone, [switch]$Quiet)
    $job = @{ Title = $Title; Work = $Work.ToString(); Arguments = $Arguments; OnDone = $OnDone; Quiet = [bool]$Quiet }
    if ($script:G.Job) {
        $script:G.Queue.Enqueue($job)
        if (-not $Quiet) { Show-WinWardenSnack "Queued: $Title" }
        return
    }
    Start-WinWardenRunJob -Job $job
}

function Start-WinWardenRunJob {
    param([hashtable]$Job)
    $global:WinWardenSync.Cancel = $false
    $ps = [PowerShell]::Create()
    $ps.Runspace = Get-WinWardenJobRunspace
    [void]$ps.AddScript($Job.Work)
    foreach ($k in $Job.Arguments.Keys) { [void]$ps.AddParameter($k, $Job.Arguments[$k]) }
    $Job.PS = $ps; $Job.Handle = $ps.BeginInvoke()
    $script:G.Job = $Job
    $c = $script:G.C
    if ($Job.Quiet) { $c.SelSummary.Text = "$($Job.Title.ToLowerInvariant())..." }
    else {
        $c.BusyTitle.Text = $Job.Title; $c.BusyText.Text = ''; $c.BusyLog.Text = ''
        $c.BusyBar.IsIndeterminate = $true; $c.BusyCancel.IsEnabled = $true
        $c.Busy.Visibility = 'Visible'
    }
}

function Complete-WinWardenJob {
    $job = $script:G.Job
    $result = $null; $err = $null
    try {
        $result = $job.PS.EndInvoke($job.Handle)
        if ($job.PS.Streams.Error.Count -gt 0) {
            $err = ($job.PS.Streams.Error | Select-Object -First 3 | ForEach-Object { $_.Exception.Message }) -join "`n"
        }
    } catch { $err = $_.Exception.InnerException.Message; if (-not $err) { $err = $_.Exception.Message } }
    $job.PS.Dispose()
    $script:G.Job = $null
    $script:G.C.Busy.Visibility = 'Collapsed'
    if ($job.Quiet) { Update-WinWardenSelSummary }
    if ($err) { Write-WinWardenLog -Component 'GUI' -Level ERROR -Message "$($job.Title): $err" }
    # Start the next queued job first, so a modal window opened by OnDone does not stall the queue.
    if ($script:G.Queue.Count -gt 0) { Start-WinWardenRunJob -Job $script:G.Queue.Dequeue() }
    if ($job.OnDone) {
        try { & $job.OnDone $result $err }
        catch { Show-WinWardenMessage -Text "Unexpected error: $($_.Exception.Message)" -Icon Error | Out-Null }
    }
}

function Invoke-WinWardenTick {
    <# DispatcherTimer callback: drain engine events, finish completed jobs, hide the toast. #>
    $c = $script:G.C
    $ev = $null; $n = 0
    while ($n -lt 200 -and $global:WinWardenSync.Queue.TryDequeue([ref]$ev)) {
        $n++
        switch ($ev.Type) {
            'Log' {
                if ($ev.Level -eq 'DEBUG') { continue }
                $line = "[$($ev.Time)] $($ev.Level.PadRight(5)) $($ev.Message)"
                [void]$script:G.LogBuffer.AppendLine($line)
                if ($c.Busy.Visibility -eq 'Visible') { $c.BusyLog.AppendText($line + "`r`n"); $c.BusyLog.ScrollToEnd() }
            }
            'Progress' {
                if ($ev.Total -gt 0) { $c.BusyBar.IsIndeterminate = $false; $c.BusyBar.Maximum = $ev.Total; $c.BusyBar.Value = $ev.Current }
                $c.BusyText.Text = $ev.Text
            }
            'ItemDone' { $vm = $script:G.ById[$ev.Id]; if ($vm) { $vm.Status = $ev.Status } }
        }
    }
    if ($script:G.LogBuffer.Length -gt 0) {
        $c.LogBox.AppendText($script:G.LogBuffer.ToString()); [void]$script:G.LogBuffer.Clear()
        if ($c.LogBox.LineCount -gt 4000) { $c.LogBox.Text = ($c.LogBox.Text -split "`r?`n" | Select-Object -Last 2000) -join "`r`n" }
        $c.LogBox.ScrollToEnd()
    }
    if ($script:G.ToastUntil -and (Get-Date) -gt $script:G.ToastUntil) { $c.Toast.Visibility = 'Collapsed'; $script:G.ToastUntil = $null }
    if ($script:G.Job -and $script:G.Job.Handle.IsCompleted) { Complete-WinWardenJob }
    if ($script:G.Mon -and $script:G.Mon.Running) { Invoke-WinWardenMonitorTick }
}

function Show-WinWardenSnack {
    <# Small in-app notification, bottom right, for 4 seconds. #>
    param([string]$Text)
    if (-not $script:G -or -not $script:G.C) { return }
    $script:G.C.ToastText.Text = $Text
    $script:G.C.Toast.Visibility = 'Visible'
    $script:G.ToastUntil = (Get-Date).AddSeconds(4)
}

function Show-WinWardenMessage {
    <# Themed replacement for MessageBox. Returns 'OK', 'Yes' or 'No'. #>
    param([string]$Text, [string]$Icon = 'Information', [string]$Buttons = 'OK', [string]$Title)
    $w = New-WinWardenWindow -Resource 'UI/Xaml/DialogWindow.xaml'
    $dw = $w.Window; $dc = $w.C
    $owner = @($script:G.Children | Where-Object { $_ -and $_.IsVisible }) | Select-Object -Last 1
    if (-not $owner) { $owner = $script:G.Win }
    if ($owner -and $owner.IsVisible) { $dw.Owner = $owner } else { $dw.WindowStartupLocation = 'CenterScreen' }
    $kind = switch ($Icon) { 'Warning' { 'Warn' } 'Error' { 'Err' } default { 'Accent' } }
    $glyph = switch ($Icon) { 'Warning' { [char]0xE7BA } 'Error' { [char]0xEA39 } 'Question' { [char]0xE9CE } default { [char]0xE946 } }
    $brush = $dw.FindResource($kind)
    $dc.DlgIcon.Text = [string]$glyph; $dc.DlgIcon.Foreground = $brush; $dc.Frame.BorderBrush = $brush
    $dc.DlgTitle.Text = if ($Title) { $Title } else { switch ($Icon) { 'Warning' { 'WARNING' } 'Error' { 'ERROR' } 'Question' { 'CONFIRM' } default { 'WinWarden' } } }
    $dc.DlgText.Text = $Text
    if ($Buttons -eq 'YesNo') { $dc.DlgYes.Content = 'Yes'; $dc.DlgNo.Visibility = 'Visible' }
    $script:G.DlgResult = 'No'
    $dc.DlgYes.Add_Click({ param($s, $e) $script:G.DlgResult = $(if ([string]$s.Content -eq 'Yes') { 'Yes' } else { 'OK' }); [System.Windows.Window]::GetWindow($s).Close() })
    $dc.DlgNo.Add_Click({ param($s, $e) $script:G.DlgResult = 'No'; [System.Windows.Window]::GetWindow($s).Close() })
    if ($Buttons -ne 'YesNo') { $script:G.DlgResult = 'OK' }
    [void]$dw.ShowDialog()
    return $script:G.DlgResult
}

function Request-WinWardenRestart { $script:G.C.RestartBanner.Visibility = 'Visible' }
#endregion

#region Items, views and selection --------------------------------------------------------------
function New-WinWardenItemVMs {
    $oc = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.ItemVM]'
    $byId = @{}
    foreach ($i in (Import-WinWardenCatalog).Items) {
        $vm = New-Object WinWarden.ItemVM
        $vm.Id = $i.Id; $vm.Title = $i.Title; $vm.Description = $i.Description
        $vm.Category = $i.Category; $vm.CategoryTitle = $i.CategoryTitle; $vm.Group = $i.Group
        $vm.Kind = $i.Kind; $vm.Risk = $i.Risk; $vm.Recommended = [bool]$i.Recommended
        $vm.Supported = [bool]$i.Supported; $vm.UnsupportedReason = [string]$i.UnsupportedReason
        $vm.RequiresReboot = [bool]$i.RequiresReboot; $vm.Reversible = [bool]$i.Reversible
        $vm.Warnings = (@($i.Warnings) | Where-Object { $_ } | ForEach-Object { "! $_" }) -join "`n"
        if ($i.Kind -eq 'Tweak') {
            $lines = foreach ($a in @($i.Actions)) { $d = Invoke-WinWardenActionVerb -Verb Describe -Action $a; "$($a.Type.ToUpperInvariant()): $($d.Target) -> $($d.New)" }
            $vm.Details = ($lines -join "`n") + "`nid: $($i.Id)" + $(if (-not $i.Reversible) { '   (not reversible)' } else { '   undo: snapshot' })
        } else { $vm.Details = "id: $($i.Id)   handler: $($i.Handler)" }
        $vm.SearchText = ("$($i.Title) $($i.Description) $($i.Id) $($i.CategoryTitle) $($i.Group)").ToLowerInvariant()
        $vm.Status = if ($i.Supported) { if ($i.Kind -eq 'Tweak') { '...' } else { 'N/A' } } else { 'Unsupported' }
        $vm.add_PropertyChanged({ param($s, $e) if ($e.PropertyName -eq 'IsSelected') { Update-WinWardenSelSummary } })
        $oc.Add($vm); $byId[$i.Id] = $vm
    }
    $script:G.Items = $oc; $script:G.ById = $byId
}

function New-WinWardenView {
    <# A filtered, grouped view over the shared item collection (selection state is shared). #>
    param([string]$Category, [string]$Group, [string]$Search, [string]$GroupBy = 'Group', [switch]$SelectedOnly)
    $G = $script:G
    $sel = [bool]$SelectedOnly
    $view = [System.Windows.Data.ListCollectionView]::new($G.Items)
    $view.Filter = [Predicate[object]]{
        param($o)
        if ($sel) { return $o.IsSelected }
        if (-not $G.Advanced -and $o.Risk -eq 'Advanced') { return $false }
        if ($G.StatusFilter -eq 'Applied' -and $o.Status -notin 'Applied', 'Partial') { return $false }
        if ($G.StatusFilter -eq 'NotApplied' -and $o.Status -ne 'NotApplied') { return $false }
        if ($Search) { return $o.SearchText.Contains($Search) }
        if ($Category -and $o.Category -ne $Category) { return $false }
        if ($Group -and $o.Group -ne $Group) { return $false }
        return $true
    }.GetNewClosure()
    [void]$view.GroupDescriptions.Add((New-Object System.Windows.Data.PropertyGroupDescription($GroupBy)))
    return , $view   # comma: do not let PowerShell unroll the collection view
}

function Update-WinWardenSelSummary {
    if (-not $script:G -or -not $script:G.C -or -not $script:G.Items) { return }
    $sel = @($script:G.Items | Where-Object { $_.IsSelected })
    $c = $script:G.C
    if ($sel.Count -eq 0) { $c.SelSummary.Text = 'nothing selected  -  tick tweaks, then preview or apply' }
    else {
        $parts = @("$($sel.Count) selected")
        $rb = @($sel | Where-Object { $_.RequiresReboot }).Count; if ($rb) { $parts += "$rb need restart" }
        $mod = @($sel | Where-Object { $_.Risk -eq 'Moderate' }).Count; if ($mod) { $parts += "$mod moderate" }
        $adv = @($sel | Where-Object { $_.Risk -eq 'Advanced' }).Count; if ($adv) { $parts += "$adv advanced" }
        $c.SelSummary.Text = $parts -join '   |   '
    }
    $has = $sel.Count -gt 0
    $c.BtnPreview.IsEnabled = $has; $c.BtnApply.IsEnabled = $has; $c.BtnClear.IsEnabled = $has
    # Revert only makes sense for tweaks that are currently in effect.
    $c.BtnRevert.IsEnabled = @($sel | Where-Object { $_.Status -in 'Applied', 'Partial' }).Count -gt 0
    # Sidebar badges
    if ($script:G.Nav) {
        foreach ($n in $script:G.Nav) {
            $count = 0
            if ($n.Key -eq 'Selected') { $count = $sel.Count }
            elseif ($n.Key -match '^Cat:(.+)$') { $cat = $Matches[1]; $count = @($sel | Where-Object { $_.Category -eq $cat }).Count }
            elseif ($n.Key -match '^Group:([^:]+):(.+)$') { $cat = $Matches[1]; $grp = $Matches[2]; $count = @($sel | Where-Object { $_.Category -eq $cat -and $_.Group -eq $grp }).Count }
            $n.Badge = if ($count) { [string]$count } else { '' }
        }
    }
    if ($script:G.CurrentKey -eq 'Selected' -and $script:G.CurrentView) { $script:G.CurrentView.Refresh() }
}

function Get-WinWardenSelectedIds { return @($script:G.Items | Where-Object { $_.IsSelected } | ForEach-Object { $_.Id }) }

function Set-WinWardenStatuses {
    param($Audit)
    foreach ($a in @($Audit)) { $vm = $script:G.ById[$a.Id]; if ($vm) { $vm.Status = $a.Status } }
    Update-WinWardenSelSummary
}

function Start-WinWardenAuditJob {
    param([switch]$WithPreflight, [switch]$Visible)
    Start-WinWardenJob -Title 'Scanning the current state of your system' -Quiet:(-not $Visible) -Arguments @{ Pre = [bool]$WithPreflight; Target = $script:G.Target } -Work {
        param($Pre, $Target)
        $out = @{ Audit = @(Invoke-WinWardenAudit -Target $Target) }
        if ($Pre) { $out.Preflight = @(Invoke-WinWardenPreflight) }
        $out.Sessions = @(Get-WinWardenSessions | Select-Object -First 1)
        $out.Active = @(Get-WinWardenActiveItems)
        $out.History = @(Get-WinWardenScoreHistory -Days 90)
        $out
    } -OnDone {
        param($r, $err)
        if (-not $r) { return }
        $res = $r[0]
        Set-WinWardenStatuses -Audit $res.Audit
        Update-WinWardenDashboard -Audit $res.Audit -Preflight $res.Preflight -LastSession $res.Sessions -Active $res.Active -History $res.History
        if ($script:G.CurrentView) { $script:G.CurrentView.Refresh() }
    }
}
#endregion

#region Navigation ------------------------------------------------------------------------------
$script:WinWardenPages = 'Page_Dashboard', 'Page_Items', 'Page_Apps', 'Page_NetOverview', 'Page_Services', 'Page_Startup', 'Page_Menu', 'Page_Hosts', 'Page_Monitor', 'Page_Audit', 'Page_Bench', 'Page_Firewall', 'Page_Cleaner', 'Page_Fleet', 'Page_History', 'Page_Logs', 'Page_Settings'

function Show-WinWardenPage {
    param([string]$Name)
    foreach ($p in $script:WinWardenPages) { $script:G.C[$p].Visibility = if ($p -eq $Name) { 'Visible' } else { 'Collapsed' } }
}

function Select-WinWardenNavKey {
    <# Keeps the sidebar highlight in sync with programmatic navigation without re-triggering it. #>
    param([string]$Key)
    $script:G.Navigating = $true
    try { $script:G.C.Nav.SelectedItem = ($script:G.Nav | Where-Object { $_.Key -eq $Key } | Select-Object -First 1) }
    finally { $script:G.Navigating = $false }
}

function Show-WinWardenItemsPage {
    param([string]$Kicker, [string]$Title, [string]$Sub, $View)
    $c = $script:G.C
    $c.ItemsKicker.Text = $Kicker; $c.ItemsTitle.Text = $Title; $c.ItemsSub.Text = $Sub
    $c.ItemsList.ItemsSource = $View
    $c.ItemsList.GroupStyle.Clear(); $c.ItemsList.GroupStyle.Add($script:G.Win.FindResource('ItemGroups'))
    $script:G.CurrentView = $View
    Show-WinWardenPage 'Page_Items'
    $hasTweaks = @($View | Where-Object { $_.IsTweak }).Count -gt 0
    foreach ($b in 'SelRecommended', 'SelPage') { $c[$b].Visibility = if ($hasTweaks) { 'Visible' } else { 'Collapsed' } }
}

function Invoke-WinWardenNavigate {
    param([string]$Key)
    $G = $script:G
    $G.CurrentKey = $Key
    if ($G.StatusFilter -ne 'All') { $G.StatusFilter = 'All'; $G.C.ChipAll.IsChecked = $true }
    $catTitle = @{}; foreach ($ct in (Import-WinWardenCatalog).Categories) { $catTitle[$ct.Category] = $ct.Title }
    switch -Regex ($Key) {
        '^Dashboard$' { Show-WinWardenPage 'Page_Dashboard' }
        '^Selected$' {
            Show-WinWardenItemsPage -Kicker '// REVIEW' -Title 'Selected items' -Sub 'Everything currently ticked, across all categories. Untick to remove; press Preview or Apply when ready.' -View (New-WinWardenView -SelectedOnly -GroupBy 'CategoryTitle')
        }
        '^Cat:(.+)$' {
            $cat = $Matches[1]
            Show-WinWardenItemsPage -Kicker "// $($cat.ToUpperInvariant())" -Title $catTitle[$cat] -Sub 'Tick the tweaks you want, then Preview or Apply below. Repairs and tools run on their own with their button.' -View (New-WinWardenView -Category $cat)
        }
        '^Group:([^:]+):(.+)$' {
            $cat = $Matches[1]; $grp = $Matches[2]
            $sub = switch ($grp) {
                'Diagnostics' { 'Read-only tools: nothing on the system is changed.' }
                'Repairs' { 'One-shot repairs. Risky ones save a network settings backup first (restorable with "Restore network settings backup").' }
                'Monitor' { 'Background monitoring tasks. Select and Apply to install, Revert to remove.' }
                default { 'Select items and Apply, or run tools with their button.' }
            }
            Show-WinWardenItemsPage -Kicker "// $($cat.ToUpperInvariant()) / $($grp.ToUpperInvariant())" -Title $grp -Sub $sub -View (New-WinWardenView -Category $cat -Group $grp)
        }
        '^Apps$' { Show-WinWardenPage 'Page_Apps'; if (-not $G.AppsLoaded) { Initialize-WinWardenAppsPage } }
        '^NetOverview$' { Show-WinWardenPage 'Page_NetOverview'; Update-WinWardenNetOverview }
        '^Services$' { Show-WinWardenPage 'Page_Services'; if (-not $G.SvcTable) { Update-WinWardenServices } }
        '^Startup$' { Show-WinWardenPage 'Page_Startup'; if (-not $G.StartLoaded) { Update-WinWardenStartupPage } }
        '^Menu$' { Show-WinWardenPage 'Page_Menu'; if (-not $G.MenuEntries) { Update-WinWardenMenuPage } }
        '^Hosts$' { Show-WinWardenPage 'Page_Hosts'; if (-not $G.HostsLoaded) { Update-WinWardenHostsPage } }
        '^LiveMonitor$' { Show-WinWardenPage 'Page_Monitor'; if ($G.MonState) { Update-WinWardenMonitorGrid } }
        '^SecAudit$' { Show-WinWardenPage 'Page_Audit'; if (-not $G.AuditResult) { Start-WinWardenSecurityAuditJob } }
        '^Bench$' { Show-WinWardenPage 'Page_Bench'; Update-WinWardenBenchList }
        '^Firewall$' { Show-WinWardenPage 'Page_Firewall'; if (-not $G.FwLoaded) { Update-WinWardenFirewallPage } }
        '^Cleaner$' { Show-WinWardenPage 'Page_Cleaner'; if (-not $G.Clean) { Start-WinWardenCleanScan } }
        '^Fleet$' { Show-WinWardenPage 'Page_Fleet' }
        '^History$' { Show-WinWardenPage 'Page_History'; Update-WinWardenHistory }
        '^Logs$' { Show-WinWardenPage 'Page_Logs' }
        '^Settings$' { Show-WinWardenPage 'Page_Settings' }
    }
    Select-WinWardenNavKey -Key $Key
}

function Initialize-WinWardenNav {
    $defs = @(
        @('Dashboard', 'Dashboard', 0xE80F, ''), @('Selected', 'Selected', 0xE73E, ''),
        @('Hdr:Tweaks', 'TWEAKS', 0xE9E9, ''),
        @('Cat:Privacy', 'Privacy', 0xE72E, 'Tweaks'), @('Cat:Ads', 'Ads & suggestions', 0xE8EC, 'Tweaks'), @('Cat:AI', 'AI features', 0xE945, 'Tweaks'),
        @('Cat:Browsers', 'Browsers', 0xE774, 'Tweaks'), @('Cat:Security', 'Security', 0xEA18, 'Tweaks'), @('Cat:Updates', 'Windows Update', 0xE895, 'Tweaks'),
        @('Cat:Interface', 'Interface', 0xE771, 'Tweaks'), @('Cat:Performance', 'Performance', 0xEC4A, 'Tweaks'), @('Cat:Features', 'Windows features', 0xE9F5, 'Tweaks'),
        @('Apps', 'Apps', 0xE71D, 'Tweaks'),
        @('Hdr:Insight', 'INSIGHT', 0xE9D9, ''),
        @('LiveMonitor', 'Live monitor', 0xE7B3, 'Insight'), @('SecAudit', 'Security audit', 0xE83D, 'Insight'), @('Bench', 'Benchmark', 0xEC4A, 'Insight'),
        @('Hdr:Network', 'NETWORK', 0xE968, ''),
        @('NetOverview', 'Overview', 0xE8A7, 'Network'), @('Group:Network:Diagnostics', 'Diagnostics', 0xE9D9, 'Network'),
        @('Group:Network:Repairs', 'Repairs', 0xE90F, 'Network'), @('Group:Network:Privacy & Security', 'Privacy & security', 0xEA18, 'Network'),
        @('Group:Network:Monitor', 'Monitor', 0xE9D2, 'Network'),
        @('Hdr:System', 'SYSTEM', 0xE770, ''),
        @('Services', 'Services', 0xE912, 'System'), @('Startup', 'Startup & tasks', 0xE7B5, 'System'),
        @('Menu', 'Context menu', 0xE8FD, 'System'), @('Hosts', 'Hosts file', 0xE8EF, 'System'), @('Firewall', 'Firewall center', 0xE785, 'System'),
        @('Hdr:Tools', 'TOOLS', 0xE90F, ''),
        @('Group:Tools:Privacy tools', 'Privacy tools', 0xE72E, 'Tools'), @('Group:Tools:Hardware', 'Hardware', 0xE7F8, 'Tools'),
        @('Group:Tools:Backup', 'Backup', 0xE74E, 'Tools'), @('Cat:Maintenance', 'Maintenance', 0xE9F5, 'Tools'), @('Cleaner', 'Privacy cleaner', 0xE74D, 'Tools'),
        @('Hdr:Manage', 'MANAGE', 0xE977, ''),
        @('Fleet', 'Fleet', 0xE977, 'Manage'),
        @('Hdr:Log', 'RECORDS', 0xE81C, ''),
        @('History', 'History', 0xE81C, 'Log'), @('Logs', 'Logs', 0xE8A5, 'Log'), @('Settings', 'Settings', 0xE713, 'Log')
    )
    $oc = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.NavVM]'
    foreach ($d in $defs) {
        $n = New-Object WinWarden.NavVM
        $n.Key = $d[0]; $n.Label = $d[1]; $n.Glyph = [string][char]$d[2]; $n.Parent = $d[3]; $n.IsHeader = $d[0] -like 'Hdr:*'
        $oc.Add($n)
    }
    $script:G.Nav = $oc
    $script:G.C.Nav.ItemsSource = $oc
}
#endregion

#region Dashboard -------------------------------------------------------------------------------
function Set-WinWardenGauge {
    <# Draws the glowing score arc (centre 85,85 radius 75, clockwise from 12 o'clock). #>
    param([int]$Score)
    $c = $script:G.C
    $c.ScoreText.Text = [string]$Score
    $script:G.LastScore = $Score
    $key = if ($Score -lt 40) { 'Err' } elseif ($Score -lt 70) { 'Warn' } else { 'Accent' }
    $brush = $script:G.Win.FindResource($key)
    $c.ScoreArc.Stroke = $brush; $c.ScoreText.Foreground = $brush
    if ($Score -le 0) { $c.ScoreArc.Data = $null; return }
    $deg = [math]::Min(359.9, 3.6 * $Score)
    $rad = $deg * [math]::PI / 180
    $x = 85 + 75 * [math]::Sin($rad); $y = 85 - 75 * [math]::Cos($rad)
    $large = if ($deg -gt 180) { 1 } else { 0 }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    $c.ScoreArc.Data = [System.Windows.Media.Geometry]::Parse([string]::Format($inv, 'M 85,10 A 75,75 0 {0} 1 {1:0.##},{2:0.##}', $large, $x, $y))
}

function Update-WinWardenHistoryChart {
    param($History)
    $c = $script:G.C
    $pts = New-Object System.Windows.Media.PointCollection
    $h = @($History | Sort-Object { [datetime]$_.Time })
    if ($h.Count -lt 2) {
        $c.HistLine.Points = $pts; $c.HistEmpty.Visibility = 'Visible'
        $c.HistText.Text = if ($h.Count -eq 1) { "1 measurement: $($h[0].Score)/100" } else { '' }
        return
    }
    $c.HistEmpty.Visibility = 'Collapsed'
    $w = 382.0; $ht = 84.0
    $t0 = ([datetime]$h[0].Time).Ticks; $t1 = ([datetime]$h[-1].Time).Ticks
    $span = [double][math]::Max([int64]1, [int64]($t1 - $t0))
    foreach ($p in $h) {
        $x = $w * (([datetime]$p.Time).Ticks - $t0) / $span
        $y = 2 + $ht - ($ht * [int]$p.Score / 100)
        $pts.Add((New-Object System.Windows.Point($x, $y)))
    }
    $c.HistLine.Points = $pts
    $first = $h[0].Score; $last = $h[-1].Score; $delta = $last - $first
    $c.HistText.Text = "$($h.Count) points  |  $first -> $last  ($(if ($delta -ge 0) { '+' })$delta)"
}

function Update-WinWardenDashboard {
    param($Audit, $Preflight, $LastSession, $Active, $History)
    $c = $script:G.C
    $score = Get-WinWardenPrivacyScore -Audit $Audit
    Set-WinWardenGauge -Score $score
    $scope = 'Privacy', 'Ads', 'AI', 'Security', 'Network', 'Browsers'
    $openIds = @($Audit | Where-Object { $_.Kind -eq 'Tweak' -and $_.Recommended -and $_.Status -in 'NotApplied', 'Partial' -and $_.Category -in $scope } | ForEach-Object { $_.Id })
    $open = $openIds.Count
    # Point at the profile that really covers what is left: after Balanced, only higher-risk items remain.
    $inProfile = { param($Name) $p = @(Resolve-WinWardenProfile -Name $Name); @($openIds | Where-Object { $_ -in $p }).Count }
    $c.ScoreHint.Text = if (-not $open) { 'All recommended privacy tweaks are in effect.' }
    elseif ((& $inProfile 'Balanced') -gt 0) { "$open recommended privacy tweak(s) still open. 'Preview Balanced profile' is a safe start." }
    elseif ((& $inProfile 'Privacy') -gt 0) { "$open recommended privacy tweak(s) still open, outside the Balanced profile (moderate risk). 'Preview Privacy profile' covers them; read the warnings first." }
    else { "$open recommended privacy tweak(s) still open; none is in a profile. Review them on their category page." }
    Update-WinWardenHistoryChart -History $History
    # Drift: tweaks WinWarden applied (and you did not undo) that are no longer in effect.
    $act = @{}; foreach ($i in @($Active)) { $act[$i] = $true }
    $drift = @($Audit | Where-Object { $_.Kind -eq 'Tweak' -and $act[$_.Id] -and $_.Status -in 'NotApplied', 'Partial' })
    $script:G.Drift = @($drift | ForEach-Object { $_.Id })
    if (-not $act.Count) { $c.DriftText.Text = 'No active WinWarden tweaks yet - nothing to guard.'; $c.DriftList.Text = ''; $c.DriftFix.Visibility = 'Collapsed' }
    elseif (-not $drift) { $c.DriftText.Text = "All $($act.Count) active tweak(s) are still in effect."; $c.DriftList.Text = ''; $c.DriftFix.Visibility = 'Collapsed' }
    else {
        $c.DriftText.Text = "$($drift.Count) tweak(s) were reverted outside WinWarden (often by Windows Update):"
        $c.DriftList.Text = (($drift | Select-Object -First 6 | ForEach-Object { "> $($_.Title)" }) -join "`n") + $(if ($drift.Count -gt 6) { "`n> ... and $($drift.Count - 6) more" })
        $c.DriftFix.Visibility = 'Visible'
    }
    $rows = foreach ($cat in (Import-WinWardenCatalog).Categories) {
        $tw = @($Audit | Where-Object { $_.Category -eq $cat.Category -and $_.Kind -eq 'Tweak' -and $_.Status -ne 'Unsupported' })
        if (-not $tw) { continue }
        $ap = @($tw | Where-Object { $_.Status -eq 'Applied' }).Count
        [pscustomobject]@{ Title = $cat.Title; Percent = [string][int](100 * $ap / $tw.Count); Text = "$ap / $($tw.Count)" }
    }
    $c.CatStats.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($rows)).DefaultView
    if ($Preflight) { $c.PreflightList.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($Preflight)).DefaultView }
    if ($LastSession) {
        $s = @($LastSession)[0]
        $c.LastSessionText.Text = "$($s.Mode) - $($s.Status)`n$(([datetime]$s.Created).ToString('yyyy-MM-dd HH:mm'))`n$(@($s.Items).Count) item(s)$(if ($s.Profile) { " - $($s.Profile)" })"
    }
}

function Initialize-WinWardenDashboardStatic {
    $i = Get-WinWardenSystemInfo
    $c = $script:G.C
    $c.SysText.Text = "$($i.ProductName) $($i.DisplayVer)`nbuild $($i.Build).$($i.UBR) / $($i.Edition)`n$(if ($i.IsLaptop) { 'Laptop' } else { 'Desktop' })$(if ($i.HasNpu) { ' + NPU' })  /  PowerShell $($i.PSVersion)`n$($i.UserName)"
    $c.AdminText.Text = if ($i.IsAdmin) { 'ADMIN' } else { 'NOT ELEVATED' }
    if (-not $i.IsAdmin) { $c.AdminText.Foreground = $script:G.Win.FindResource('Warn') } else { $c.AdminText.Foreground = $script:G.Win.FindResource('Ok') }
    $c.AboutText.Text = "WinWarden $script:WinWardenVersion`nData folder: $(Get-WinWardenDataPath)`nCommand line: WinWarden.cmd -Help`nEvery change is snapshotted and can be undone from History."
}
#endregion

#region Preview / apply / revert / run ---------------------------------------------------------
function Show-WinWardenPreview {
    <# Builds the plan in the background, then shows the preview window with mandatory acknowledgements. #>
    param([string[]]$Ids)
    if (-not $Ids) { return }
    Start-WinWardenJob -Title 'Building preview' -Arguments @{ Ids = $Ids; Target = $script:G.Target } -Work {
        param($Ids, $Target) New-WinWardenPlan -Id $Ids -Target $Target
    } -OnDone {
        param($r, $err)
        if ($err -or -not $r) { Show-WinWardenMessage -Text "Could not build the preview:`n$err" -Icon Error | Out-Null; return }
        $plan = $r[0]
        if ($plan.Errors.Count) { Show-WinWardenMessage -Text ($plan.Errors -join "`n") -Icon Warning | Out-Null; return }
        $w = New-WinWardenWindow -Resource 'UI/Xaml/PreviewWindow.xaml'
        $pw = $w.Window; $pc = $w.C
        $pw.Owner = $script:G.Win
        $pc.PvTitle.Text = "Preview: $(@($plan.Items).Count) item(s), $(@($plan.Steps).Count) change(s)"
        $pc.PvSub.Text = "Target: $($plan.Target). Nothing has been changed yet. 'Now' is the current value on this PC."
        $pc.PvGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($plan.Steps | Select-Object Title, Risk, Target, Current, New)).DefaultView
        $acks = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.AckVM]'
        foreach ($it in @($plan.Risky)) {
            $texts = @($it.Warnings | Where-Object { $_ }); if (-not $texts) { $texts = @('This item is not rated Safe.') }
            foreach ($t in $texts) { $a = New-Object WinWarden.AckVM; $a.Title = $it.Title; $a.Risk = $it.Risk; $a.Text = $t; $acks.Add($a) }
        }
        foreach ($it in @($plan.NonReversible)) { $a = New-Object WinWarden.AckVM; $a.Title = $it.Title; $a.Risk = $it.Risk; $a.Text = 'This change cannot be undone automatically.'; $acks.Add($a) }
        $pc.PvAcks.ItemsSource = $acks
        if ($acks.Count) { $pc.PvAckPanel.Visibility = 'Visible' }
        $notes = @()
        if ($plan.NeedsReboot) { $notes += 'Some changes need a restart.' }
        foreach ($s in @($plan.Skipped)) { $notes += "Skipped $($s.Id): $($s.Reason)" }
        $notes += $(if ($script:G.C.BarRestorePoint.IsChecked) { 'A System Restore point will be created first.' } else { 'No restore point will be created (disabled).' })
        $pc.PvNotes.Text = $notes -join "`n"
        $script:G.Pv = @{ Win = $pw; C = $pc; Acks = $acks }
        foreach ($a in $acks) { $a.add_PropertyChanged({ param($s, $e) Update-WinWardenPreviewApply }) }
        Update-WinWardenPreviewApply
        $pc.PvApply.Add_Click({ $script:G.Pv.Win.DialogResult = $true })
        $script:G.Children = @($pw)
        $ok = $pw.ShowDialog()
        $script:G.Children = @()
        if ($ok) { Start-WinWardenApplyJob -Ids @($plan.Items | ForEach-Object { $_.Id }) -Bench:([bool]$pc.PvBench.IsChecked) }
    }
}

function Update-WinWardenPreviewApply {
    <# 'Apply now' is enabled only when every warning is acknowledged. #>
    $pv = $script:G.Pv
    if ($pv) { $pv.C.PvApply.IsEnabled = (@($pv.Acks | Where-Object { -not $_.Acknowledged }).Count -eq 0) }
}

function Start-WinWardenApplyJob {
    param([string[]]$Ids, [string]$Source = 'GUI selection', [switch]$Bench)
    Start-WinWardenJob -Title "Applying $($Ids.Count) item(s)" -Arguments @{
        Ids = $Ids; Target = $script:G.Target; NoRp = -not [bool]$script:G.C.BarRestorePoint.IsChecked; Rb = [bool]$script:G.C.SetRollback.IsChecked; Src = $Source; Bench = [bool]$Bench
    } -Work {
        param($Ids, $Target, $NoRp, $Rb, $Src, $Bench)
        # Optional "before" measurement; compare it with an "After" one on the Benchmark page.
        if ($Bench) { $null = Measure-WinWardenPerformance -Label 'Before' -SampleSeconds 10 }
        # Same safety gate as the CLI: never change anything when a preflight check fails.
        $pre = Invoke-WinWardenPreflight -ForChanges
        if (-not (Test-WinWardenPreflightPassed $pre)) {
            throw ('Blocked by safety checks: ' + ((@($pre | Where-Object { $_.Level -eq 'Fail' }) | ForEach-Object { "$($_.Name) - $($_.Message)" }) -join '; '))
        }
        Invoke-WinWardenApply -Id $Ids -Target $Target -ProfileName $Src -NoRestorePoint:$NoRp -RollbackOnError:$Rb
    } -OnDone {
        param($r, $err)
        foreach ($vm in $script:G.Items) { $vm.IsSelected = $false }
        $res = @($r)[0]
        if ($err -and -not $res) { Show-WinWardenMessage -Text "Nothing was changed.`n`n$err" -Icon Error | Out-Null }
        elseif ($res) {
            $failed = @($res.Summary.Results | Where-Object { $_.Result -eq 'Error' })
            if ($failed) {
                $msg = "Session $($res.SessionId): $($res.Status)`nApplied: $($res.Summary.Applied)   Failed: $($res.Summary.Failed)"
                foreach ($f in $failed) { $msg += "`n - $($f.Title): $($f.Error)" }
                $msg += "`n`nYou can undo this session from History."
                Show-WinWardenMessage -Text $msg -Icon Warning | Out-Null
            } else { Show-WinWardenSnack "Applied $($res.Summary.Applied) item(s). Undo any time from History." }
            if ($res.Summary.NeedsReboot) { Request-WinWardenRestart }
        }
        Start-WinWardenAuditJob
    }
}

function Start-WinWardenRevertJob {
    param([string[]]$Ids)
    $ids2 = @($Ids | Where-Object { $script:G.ById[$_].Status -in 'Applied', 'Partial' })
    if (-not $ids2) { Show-WinWardenMessage -Text 'None of the selected tweaks is currently applied.' | Out-Null; return }
    $names = ($ids2 | ForEach-Object { " - $($script:G.ById[$_].Title)" }) -join "`n"
    if ((Show-WinWardenMessage -Text "Revert these items to their previous state?`n$names`n`nThe newest snapshot is used; without one, the Windows default is restored where it is known." -Icon Question -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Reverting $($ids2.Count) item(s)" -Arguments @{ Ids = $ids2; Target = $script:G.Target } -Work {
        param($Ids, $Target) Invoke-WinWardenRevert -Id $Ids -Target $Target
    } -OnDone {
        param($r, $err)
        foreach ($vm in $script:G.Items) { $vm.IsSelected = $false }
        if ($err) { Show-WinWardenMessage -Text "Revert finished with problems:`n$err`nSee Logs for details." -Icon Warning | Out-Null }
        else { Show-WinWardenSnack 'Revert completed.' }
        Start-WinWardenAuditJob
    }
}

function Invoke-WinWardenRunItem {
    <# Run / Open button of a Repair or Tool row. #>
    param([string]$Id)
    $vm = $script:G.ById[$Id]; if (-not $vm) { return }
    if ($vm.Kind -eq 'Repair') {
        $text = "$($vm.Title)`n`n$($vm.Description)"
        if ($vm.Warnings) { $text += "`n`n$($vm.Warnings)" }
        if ($Id -eq 'Net.RestoreBackup') {
            $bks = @(Get-WinWardenNetworkBackups)
            if ($bks.Count) {
                $text += "`n`nThe newest backup will be restored: $($bks[0].Name) ($($bks[0].Adapters) adapter(s), $($bks[0].WifiProfiles) Wi-Fi profile(s))."
                if ($bks.Count -gt 1) { $text += "`nOlder backups: $((@($bks | Select-Object -Skip 1).Name) -join ', '). To restore one of them: WinWarden.cmd -Repair Net.RestoreBackup -Backup <name>" }
            } else { $text += "`n`nNo network backup exists yet (one is taken automatically before risky network repairs)." }
        }
        if ($vm.Risk -ne 'Safe') { $text += "`n`nRisk: $($vm.Risk). I understand the warnings above." }
        $text += "`n`nRun now?"
        if ((Show-WinWardenMessage -Text $text -Icon $(if ($vm.Risk -eq 'Safe') { 'Question' } else { 'Warning' }) -Buttons YesNo) -ne 'Yes') { return }
        Start-WinWardenJob -Title $vm.Title -Arguments @{ Id = $Id } -Work { param($Id) Invoke-WinWardenRepair -Id $Id } -OnDone {
            param($r, $err)
            $res = @($r)[0]
            if ($res -and $res.Status -eq 'Completed') {
                $out = [string]$res.Output; if ($out.Length -gt 1200) { $out = $out.Substring($out.Length - 1200) }
                Show-WinWardenMessage -Text "Completed.`n`n$out" -Title 'DONE' | Out-Null
                if ($res.NeedsReboot) { Request-WinWardenRestart }
            } else { Show-WinWardenMessage -Text "Failed: $(if ($res) { $res.Error } else { $err })" -Icon Error | Out-Null }
            Start-WinWardenAuditJob
        }
    } else {
        $script:G.LastToolId = $Id
        Start-WinWardenJob -Title $vm.Title -Arguments @{ Id = $Id } -Work { param($Id) Invoke-WinWardenTool -Id $Id } -OnDone {
            param($r, $err)
            $res = @($r)[0]
            if (-not $res) { Show-WinWardenMessage -Text "The tool failed:`n$err" -Icon Error | Out-Null; return }
            Show-WinWardenOutput -Result $res -Id $script:G.LastToolId
        }
    }
}
#endregion

#region Tool output window ----------------------------------------------------------------------
function Update-WinWardenOutputView {
    $o = $script:G.Out; $res = $o.Result; $oc = $o.C
    $o.Win.Title = "WinWarden - $($res.Title)"; $oc.OutTitle.Text = $res.Title; $oc.OutSummary.Text = [string]$res.Summary
    $oc.OutPanel.Children.Clear(); $o.Grids = @()
    foreach ($s in @($res.Sections)) {
        $h = New-Object System.Windows.Controls.TextBlock
        $h.Text = "// $($s.Title)"; $h.FontFamily = $o.Win.FindResource('Mono'); $h.FontSize = 12; $h.Foreground = $o.Win.FindResource('Accent'); $h.Margin = '0,14,0,6'
        [void]$oc.OutPanel.Children.Add($h)
        if ($s.Rows) {
            $g = New-Object System.Windows.Controls.DataGrid
            $g.AutoGenerateColumns = $true; $g.IsReadOnly = $true; $g.MaxHeight = 440
            $g.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($s.Rows)).DefaultView
            [void]$oc.OutPanel.Children.Add($g); $o.Grids += $g
        } else {
            $t = New-Object System.Windows.Controls.TextBox
            $t.Text = [string]$s.Text; $t.IsReadOnly = $true; $t.FontFamily = $o.Win.FindResource('Mono'); $t.FontSize = 12; $t.TextWrapping = 'Wrap'
            [void]$oc.OutPanel.Children.Add($t)
        }
    }
    $oc.OutOpen.Visibility = if ($res.OpenFile) { 'Visible' } else { 'Collapsed' }
}

function Get-WinWardenOutputSelection {
    $o = $script:G.Out
    if ($o.Grids.Count -and $o.Grids[0].SelectedItem) { return $o.Grids[0].SelectedItem.Row }
    throw 'Select a row first.'
}

function Add-WinWardenOutputAction {
    param([string]$Label, [scriptblock]$Action)
    $script:G.Out.Actions[$Label] = $Action
    $b = New-Object System.Windows.Controls.Button
    $b.Content = $Label; $b.Margin = '0,0,8,0'
    $b.Add_Click({
            param($s, $e)
            try {
                & $script:G.Out.Actions[[string]$s.Content]
                $script:G.Out.Result = Invoke-WinWardenTool -Id $script:G.Out.Id
                Update-WinWardenOutputView
            } catch { Show-WinWardenMessage -Text $_.Exception.Message -Icon Warning | Out-Null }
        })
    [void]$script:G.Out.C.OutActions.Children.Add($b)
}

function Show-WinWardenOutput {
    param($Result, [string]$Id)
    $w = New-WinWardenWindow -Resource 'UI/Xaml/OutputWindow.xaml'
    $w.Window.Owner = $script:G.Win
    $script:G.Out = @{ Win = $w.Window; C = $w.C; Result = $Result; Id = $Id; Grids = @(); Actions = @{} }
    Update-WinWardenOutputView
    switch ($Id) {
        'Net.AppBlocker' {
            Add-WinWardenOutputAction 'Block a program...' {
                $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Filter = 'Programs (*.exe)|*.exe'
                if ($d.ShowDialog()) { Add-WinWardenAppBlock -Program $d.FileName }
            }
            Add-WinWardenOutputAction 'Unblock selected' { $r = Get-WinWardenOutputSelection; Remove-WinWardenAppBlock -ProgramOrRule $r['Rule'] }
        }
        'Tool.StartupManager' {
            Add-WinWardenOutputAction 'Disable selected' { $r = Get-WinWardenOutputSelection; Set-WinWardenStartupItemManaged -Name $r['Name'] -Location $r['Location'] -Enabled $false | Out-Null }
            Add-WinWardenOutputAction 'Enable selected' { $r = Get-WinWardenOutputSelection; Set-WinWardenStartupItemManaged -Name $r['Name'] -Location $r['Location'] -Enabled $true | Out-Null }
        }
        'Tool.AppPermissions' {
            Add-WinWardenOutputAction 'Revoke access for selected' {
                $r = Get-WinWardenOutputSelection
                $p = Get-WinWardenAppPermissions | Where-Object { $_.Capability -eq $r['Capability'] -and $_.App -eq $r['App'] } | Select-Object -First 1
                if ($p) { Set-WinWardenAppPermission -Key $p.Key -Value Deny }
            }
        }
        'Net.WifiProfiles' {
            Add-WinWardenOutputAction 'Forget selected network' {
                $r = Get-WinWardenOutputSelection
                if ((Show-WinWardenMessage -Text "Forget Wi-Fi network '$($r['Name'])'?" -Icon Question -Buttons YesNo) -eq 'Yes') { Remove-WinWardenWifiProfile -Name $r['Name'] }
            }
        }
    }
    $w.C.OutOpen.Add_Click({ if ($script:G.Out.Result.OpenFile) { Start-Process $script:G.Out.Result.OpenFile } })
    $w.C.OutExport.Add_Click({
            $res = $script:G.Out.Result
            $d = New-Object Microsoft.Win32.SaveFileDialog
            $d.Filter = 'HTML report (*.html)|*.html'; $d.FileName = (($res.Title -replace '[^\w\- ]', '') + '.html')
            if ($d.ShowDialog()) {
                ConvertTo-WinWardenHtml -Title $res.Title -Sections @($res.Sections) | Set-Content -LiteralPath $d.FileName -Encoding UTF8
                Start-Process $d.FileName
            }
        })
    $script:G.Children = @($w.Window)
    [void]$w.Window.ShowDialog()
    $script:G.Children = @(); $script:G.Out = $null
}
#endregion

#region Apps page -------------------------------------------------------------------------------
function Initialize-WinWardenAppsPage {
    $G = $script:G; $c = $G.C
    $G.AppsLoaded = $true
    $c.AppsItemsList.ItemsSource = (New-WinWardenView -Category 'Apps')
    $c.AppsItemsList.GroupStyle.Add($G.Win.FindResource('ItemGroups'))
    $inst = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.AppVM]'
    foreach ($a in Get-WinWardenInstallableApps) { $v = New-Object WinWarden.AppVM; $v.Package = $a.Id; $v.Name = $a.Name; $v.Category = $a.Category; $inst.Add($v) }
    $c.InstallGrid.ItemsSource = $inst; $G.Installs = $inst
    $c.WingetState.Text = if (Test-WinWardenWinget) { 'winget: available' } else { 'winget: not found - install "App Installer" from the Microsoft Store' }
    $c.InstallSelected.IsEnabled = Test-WinWardenWinget
    Update-WinWardenAppsList
}

function Update-WinWardenAppsList {
    Start-WinWardenJob -Title 'Reading installed apps' -Quiet -Work { Get-WinWardenRemovableApps } -OnDone {
        param($r, $err)
        $G = $script:G
        $oc = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.AppVM]'
        foreach ($a in @($r)) {
            $v = New-Object WinWarden.AppVM
            $v.Package = $a.Package; $v.Name = $a.Name; $v.Recommendation = $a.Recommendation; $v.Installed = [bool]$a.Installed; $v.Version = [string]$a.Version
            $oc.Add($v)
        }
        $view = [System.Windows.Data.ListCollectionView]::new($oc)
        $view.Filter = [Predicate[object]]{ param($o) ($G.Advanced -or $o.Recommendation -ne 'Unsafe') }.GetNewClosure()
        $view.SortDescriptions.Add((New-Object System.ComponentModel.SortDescription('Installed', 'Descending')))
        $G.Apps = $oc; $G.AppsView = $view
        $G.C.AppsGrid.ItemsSource = $view
        if ($err) { Write-WinWardenLog -Component 'Apps' -Level WARN -Message $err }
    }
}
#endregion

#region System managers -------------------------------------------------------------------------
function Update-WinWardenServices {
    Start-WinWardenJob -Title 'Reading services' -Quiet -Work {
        Get-WinWardenServiceList | ForEach-Object {
            [pscustomobject]@{ DisplayName = $_.DisplayName; Name = $_.Name; StartupType = $_.StartupType; State = $_.State; Publisher = $_.Publisher
                Changed = $(if ($_.ChangedByWinWarden) { 'yes' } else { '' }); Critical = $(if ($_.Critical) { 'protected' } else { '' }); Description = $_.Description; Path = $_.Path }
        }
    } -OnDone {
        param($r, $err)
        $script:G.SvcTable = ConvertTo-WinWardenDataTable -Rows @($r)
        $script:G.C.SvcGrid.ItemsSource = $script:G.SvcTable.DefaultView
        Set-WinWardenServiceFilter
    }
}

function Set-WinWardenServiceFilter {
    $c = $script:G.C; $t = $script:G.SvcTable
    if (-not $t -or $t.Columns.Count -eq 0) { return }
    $parts = @()
    $q = $c.SvcSearch.Text.Trim()
    if ($q) { $e = ConvertTo-WinWardenLikeFilter $q; $parts += "(DisplayName LIKE '%$e%' OR Name LIKE '%$e%')" }
    switch ($c.SvcFilter.SelectedIndex) { 1 { $parts += "Publisher = 'Third-party'" } 2 { $parts += "Changed = 'yes'" } 3 { $parts += "State = 'Running'" } }
    $t.DefaultView.RowFilter = $parts -join ' AND '
}

function Invoke-WinWardenServiceChange {
    param([string]$StartupType)
    $row = $script:G.C.SvcGrid.SelectedItem
    if (-not $row) { Show-WinWardenMessage -Text 'Select a service first.' | Out-Null; return }
    $name = $row['Name']; $disp = $row['DisplayName']
    if ($row['Critical'] -and $StartupType -in 'Manual', 'Disabled') {
        Show-WinWardenMessage -Text "'$disp' is a critical Windows service and is protected: WinWarden will not set it to $StartupType." -Icon Warning | Out-Null; return
    }
    $warn = if ($row['Publisher'] -eq 'Windows' -and $StartupType -eq 'Disabled') { "`n`nThis is a Windows service. Disabling it can break the features that depend on it." } else { '' }
    if ((Show-WinWardenMessage -Text "Set '$disp' ($name) to $StartupType?$warn`n`nThis is recorded as a session and can be undone from History." -Icon $(if ($warn) { 'Warning' } else { 'Question' }) -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Service $name -> $StartupType" -Arguments @{ N = $name; T = $StartupType } -Work { param($N, $T) Set-WinWardenServiceStartupManaged -Name $N -StartupType $T } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Service updated. Undo from History if needed.' }
        Update-WinWardenServices
    }
}

function Update-WinWardenStartupPage {
    $script:G.StartLoaded = $true
    Start-WinWardenJob -Title 'Reading startup items and tasks' -Quiet -Work {
        @{
            S = @(Get-WinWardenStartupItems | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Enabled = $(if ($_.Enabled) { 'yes' } else { 'no' }); Location = $_.Location; Command = $_.Command } })
            T = @(Get-WinWardenTaskList | ForEach-Object { [pscustomobject]@{ TaskName = $_.TaskName; TaskPath = $_.TaskPath; State = $_.State; Flag = $_.Flag; Action = $_.Action; Microsoft = [string]$_.Microsoft } })
        }
    } -OnDone {
        param($r, $err)
        $res = @($r)[0]; if (-not $res) { return }
        $script:G.C.StartGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows $res.S).DefaultView
        $script:G.TaskTable = ConvertTo-WinWardenDataTable -Rows $res.T
        $script:G.C.TaskGrid.ItemsSource = $script:G.TaskTable.DefaultView
        Set-WinWardenTaskFilter
    }
}

function Set-WinWardenTaskFilter {
    $t = $script:G.TaskTable
    if ($t -and $t.Columns.Count) { $t.DefaultView.RowFilter = if ($script:G.C.TaskShowMs.IsChecked) { '' } else { "Microsoft = 'False'" } }
}

function Invoke-WinWardenStartupChange {
    param([bool]$Enabled)
    $row = $script:G.C.StartGrid.SelectedItem
    if (-not $row) { Show-WinWardenMessage -Text 'Select a startup entry first.' | Out-Null; return }
    Start-WinWardenJob -Title "Startup '$($row['Name'])'" -Arguments @{ N = $row['Name']; L = $row['Location']; E = $Enabled } -Work { param($N, $L, $E) Set-WinWardenStartupItemManaged -Name $N -Location $L -Enabled $E } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Startup entry updated.' }
        Update-WinWardenStartupPage
    }
}

function Invoke-WinWardenTaskChange {
    param([string]$State)
    $row = $script:G.C.TaskGrid.SelectedItem
    if (-not $row) { Show-WinWardenMessage -Text 'Select a task first.' | Out-Null; return }
    if ($row['Microsoft'] -eq 'True' -and $State -eq 'Disabled' -and (Show-WinWardenMessage -Text "'$($row['TaskName'])' is a Windows task. Disabling it may affect maintenance or updates. Continue?" -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Task '$($row['TaskName'])' -> $State" -Arguments @{ P = $row['TaskPath']; N = $row['TaskName']; S = $State } -Work { param($P, $N, $S) Set-WinWardenTaskStateManaged -TaskPath $P -TaskName $N -State $S } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Task updated.' }
        Update-WinWardenStartupPage
    }
}

function Update-WinWardenMenuPage {
    Start-WinWardenJob -Title 'Reading context menu entries' -Quiet -Work { @(Get-WinWardenContextMenuEntries) } -OnDone {
        param($r, $err)
        $entries = @($r)
        $script:G.MenuEntries = $entries
        $i = 0
        $rows = foreach ($e in $entries) { [pscustomobject]@{ Idx = $i; Name = $e.Name; Scope = $e.Scope; Type = $e.Type; Hidden = $(if ($e.Hidden) { 'yes' } else { '' }); Target = $e.Target; Windows = [string]$e.Windows }; $i++ }
        $script:G.MenuTable = ConvertTo-WinWardenDataTable -Rows @($rows)
        $script:G.C.MenuGrid.ItemsSource = $script:G.MenuTable.DefaultView
        Set-WinWardenMenuFilter
    }
}

function Set-WinWardenMenuFilter {
    $t = $script:G.MenuTable
    if ($t -and $t.Columns.Count) { $t.DefaultView.RowFilter = if ($script:G.C.MenuShowWin.IsChecked) { '' } else { "Windows = 'False'" } }
}

function Invoke-WinWardenMenuChange {
    param([bool]$Hidden)
    $row = $script:G.C.MenuGrid.SelectedItem
    if (-not $row) { Show-WinWardenMessage -Text 'Select an entry first.' | Out-Null; return }
    $entry = $script:G.MenuEntries[[int]$row['Idx']]
    Start-WinWardenJob -Title "Context menu '$($entry.Name)'" -Arguments @{ E = $entry; H = $Hidden } -Work { param($E, $H) Set-WinWardenContextMenuEntry -Entry $E -Hidden $H } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Context menu updated (Explorer may restart).' }
        Update-WinWardenMenuPage
    }
}

function Update-WinWardenHostsPage {
    $script:G.HostsLoaded = $true
    try { $script:G.C.HostsBox.Text = Get-WinWardenHostsText; Update-WinWardenHostsStatus -Saved $true }
    catch { $script:G.C.HostsStatus.Text = "Cannot read hosts file: $($_.Exception.Message)" }
}

function Update-WinWardenHostsStatus {
    param([bool]$Saved)
    $t = $script:G.C.HostsBox.Text
    $active = @(($t -split "`r?`n") | Where-Object { ($_ -replace '#.*$', '').Trim() }).Count
    $hasList = $t.Contains($script:WinWardenBlockBegin)
    $script:G.C.HostsStatus.Text = "$active active entr(y/ies)$(if ($hasList) { '  |  WinWarden blocklist present' })  |  $(if ($Saved) { 'saved' } else { 'UNSAVED CHANGES - press Save' })"
}
#endregion

#region History / settings / network -----------------------------------------------------------
function Update-WinWardenNetOverview {
    Start-WinWardenJob -Title 'Reading network adapters' -Quiet -Work { Invoke-WinWardenTool_NetOverview -Item ([pscustomobject]@{ Title = 'Network overview' }) } -OnDone {
        param($r, $err)
        $res = @($r)[0]; if (-not $res) { return }
        $c = $script:G.C
        $ad = $res.Sections | Where-Object { $_.Title -eq 'Adapters' } | Select-Object -First 1
        $c.NetGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($ad.Rows)).DefaultView
        $wifi = $res.Sections | Where-Object { $_.Title -eq 'Wi-Fi' } | Select-Object -First 1
        $c.NetWifi.Text = if ($wifi) { $wifi.Text } else { 'No Wi-Fi connection.' }
    }
}

function Update-WinWardenHistory {
    $rows = foreach ($s in Get-WinWardenSessions) {
        [pscustomobject]@{
            Id = $s.Id; Mode = $s.Mode; Status = $s.Status; Profile = $s.Profile; Count = @($s.Items).Count
            Undone = @($s.UndoneItems).Count; Started = ([datetime]$s.Created).ToString('yyyy-MM-dd HH:mm:ss')
        }
    }
    $script:G.C.HistGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($rows)).DefaultView
}

function Get-WinWardenHistorySelection {
    $r = $script:G.C.HistGrid.SelectedItem
    if (-not $r) { Show-WinWardenMessage -Text 'Select a session first.' | Out-Null; return $null }
    return $r.Row
}

function Initialize-WinWardenSettings {
    $c = $script:G.C
    $c.TargetBox.Items.Clear()
    $opts = @(@("Current user ($env:USERNAME)", 'Current'), @('All users + new users', 'AllUsers'), @('New users only (Default profile)', 'Default'))
    foreach ($p in Get-WinWardenProfiles) { if ($p.UserName -ne $env:USERNAME) { $opts += , @("User: $($p.UserName)", "User:$($p.UserName)") } }
    foreach ($o in $opts) { $it = New-Object System.Windows.Controls.ComboBoxItem; $it.Content = $o[0]; $it.Tag = $o[1]; [void]$c.TargetBox.Items.Add($it) }
    $c.TargetBox.SelectedIndex = 0
    $accent = Get-WinWardenSetting -Name Accent -Default 'Neon cyan'
    $idx = [array]::IndexOf(@('Neon cyan', 'Matrix green', 'Synth magenta'), [string]$accent); if ($idx -lt 0) { $idx = 0 }
    $c.AccentBox.SelectedIndex = $idx
    $gp = Test-Path (Join-Path $env:SystemRoot 'System32\gpedit.msc')
    $c.SetPolicySync.IsChecked = [bool](Get-WinWardenSetting -Name PolicySync -Default $true) -and $gp
    $c.SetPolicySync.IsEnabled = $gp
    if (-not $gp) { $c.PolicySyncNote.Text = 'Group Policy Editor is not available on this edition (Home), so policy mirroring is off. Snapshots and logs are always written.' }
}
#endregion

#region Event wiring ----------------------------------------------------------------------------
function Register-WinWardenEvents {
    $c = $script:G.C
    $w = $script:G.Win

    # Window chrome
    $c.WinMin.Add_Click({ $script:G.Win.WindowState = 'Minimized' })
    $c.WinMax.Add_Click({ $script:G.Win.WindowState = if ($script:G.Win.WindowState -eq 'Maximized') { 'Normal' } else { 'Maximized' } })
    $c.WinClose.Add_Click({ $script:G.Win.Close() })
    $w.Add_StateChanged({
            $max = $script:G.Win.WindowState -eq 'Maximized'
            $script:G.C.RootGrid.Margin = if ($max) { 7 } else { 0 }   # a maximised chromeless window overhangs the screen by the frame size
            $script:G.C.WinMax.Content = [string][char]$(if ($max) { 0xE923 } else { 0xE922 })
        })

    # Keyboard shortcuts
    $w.Add_PreviewKeyDown({
            param($s, $e)
            $ctrl = ([System.Windows.Input.Keyboard]::Modifiers -band [System.Windows.Input.ModifierKeys]::Control) -ne 0
            if ($ctrl -and $e.Key -eq 'F') { $script:G.C.SearchBox.Focus() | Out-Null; $script:G.C.SearchBox.SelectAll(); $e.Handled = $true }
            elseif ($ctrl -and $e.Key -eq 'Return') { if ($script:G.C.BtnPreview.IsEnabled) { Show-WinWardenPreview -Ids (Get-WinWardenSelectedIds) }; $e.Handled = $true }
            elseif ($e.Key -eq 'Escape' -and $script:G.C.SearchBox.Text) { $script:G.C.SearchBox.Text = ''; $e.Handled = $true }
        })

    $c.Nav.Add_SelectionChanged({
            if ($script:G.Navigating) { return }
            $n = $script:G.C.Nav.SelectedItem
            if (-not $n) { return }
            if ($n.IsHeader) {
                $n.Expanded = -not $n.Expanded
                $hdr = $n.Key.Substring(4)
                foreach ($x in $script:G.Nav) { if ($x.Parent -eq $hdr) { $x.Visible = $n.Expanded } }
                Select-WinWardenNavKey -Key $script:G.CurrentKey
                return
            }
            if ($script:G.C.SearchBox.Text) { $script:G.SkipSearchNav = $true; $script:G.C.SearchBox.Text = ''; $script:G.SkipSearchNav = $false }
            Invoke-WinWardenNavigate -Key $n.Key
        })

    $c.SearchBox.Add_TextChanged({
            $t = $script:G.C.SearchBox.Text.Trim().ToLowerInvariant()
            $script:G.C.SearchHint.Visibility = if ($script:G.C.SearchBox.Text) { 'Collapsed' } else { 'Visible' }
            if ($script:G.SkipSearchNav) { return }
            if ($t.Length -ge 2) {
                Show-WinWardenItemsPage -Kicker '// SEARCH' -Title "Results for '$t'" -Sub 'Matches from every category.' -View (New-WinWardenView -Search $t -GroupBy 'CategoryTitle')
                $script:G.Navigating = $true; $script:G.C.Nav.SelectedItem = $null; $script:G.Navigating = $false
            } elseif ($t.Length -eq 0 -and $script:G.CurrentKey) { Invoke-WinWardenNavigate -Key $script:G.CurrentKey }
        })

    $c.ModeToggle.Add_Click({
            $adv = [bool]$script:G.C.ModeToggle.IsChecked
            $script:G.Advanced = $adv
            foreach ($vm in $script:G.Items) {
                $vm.ShowDetails = $adv
                if (-not $adv -and $vm.Risk -eq 'Advanced') { $vm.IsSelected = $false }
            }
            if ($script:G.CurrentView) { $script:G.CurrentView.Refresh() }
            if ($script:G.C.AppsItemsList.ItemsSource) { $script:G.C.AppsItemsList.ItemsSource.Refresh() }
            if ($script:G.AppsView) { $script:G.AppsView.Refresh() }
            Show-WinWardenSnack $(if ($adv) { 'Advanced mode: red items and technical details are visible.' } else { 'Simple mode.' })
        })

    # Status filter chips
    foreach ($chip in 'ChipAll', 'ChipApplied', 'ChipNot') {
        $c[$chip].Add_Checked({
                param($s, $e)
                $script:G.StatusFilter = switch ($s.Name) { 'ChipApplied' { 'Applied' } 'ChipNot' { 'NotApplied' } default { 'All' } }
                if ($script:G.CurrentView) { $script:G.CurrentView.Refresh() }
            })
    }

    # Run / Open buttons inside item rows (routed click from the templates).
    $runHandler = [System.Windows.RoutedEventHandler]{
        param($s, $e)
        $b = $e.OriginalSource
        if ($b -is [System.Windows.Controls.Button] -and $b.Tag) { $e.Handled = $true; Invoke-WinWardenRunItem -Id ([string]$b.Tag) }
    }
    $c.ItemsList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, $runHandler)
    $c.AppsItemsList.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, $runHandler)

    $c.SelRecommended.Add_Click({ foreach ($vm in @($script:G.CurrentView)) { if ($vm.Recommended -and $vm.CanSelect) { $vm.IsSelected = $true } } })
    $c.SelPage.Add_Click({ foreach ($vm in @($script:G.CurrentView)) { if ($vm.CanSelect) { $vm.IsSelected = $true } } })
    $c.SelClearPage.Add_Click({ foreach ($vm in @($script:G.CurrentView)) { $vm.IsSelected = $false } })
    $c.BtnClear.Add_Click({ foreach ($vm in $script:G.Items) { $vm.IsSelected = $false } })
    $c.BtnPreview.Add_Click({ Show-WinWardenPreview -Ids (Get-WinWardenSelectedIds) })
    $c.BtnApply.Add_Click({ Show-WinWardenPreview -Ids (Get-WinWardenSelectedIds) })
    $c.BtnRevert.Add_Click({ Start-WinWardenRevertJob -Ids (Get-WinWardenSelectedIds) })
    $c.BusyCancel.Add_Click({ $global:WinWardenSync.Cancel = $true; $script:G.C.BusyCancel.IsEnabled = $false; $script:G.C.BusyText.Text = 'cancelling after the current step...' })
    $c.BannerDismiss.Add_Click({ $script:G.C.RestartBanner.Visibility = 'Collapsed' })
    $c.BannerRestart.Add_Click({
            if ((Show-WinWardenMessage -Text 'Restart Windows now? Save your work in other apps first.' -Icon Question -Buttons YesNo) -eq 'Yes') {
                Write-WinWardenLog -Component 'GUI' -Message 'User requested restart.'
                & shutdown.exe /r /t 5 /c "WinWarden: restarting to finish applying changes"
            }
        })

    $c.ProfileSelect.Add_Click({
            $name = [string]$script:G.C.ProfileBox.SelectedItem
            if (-not $name) { return }
            $n = Select-WinWardenProfileItems -Name $name
            Show-WinWardenSnack "Profile '$name': $n item(s) selected. Review them under 'Selected'."
            Invoke-WinWardenNavigate -Key 'Selected'
        })
    $c.QaBalanced.Add_Click({ [void](Select-WinWardenProfileItems -Name 'Balanced'); Show-WinWardenPreview -Ids (Get-WinWardenSelectedIds) })
    $c.QaPrivacy.Add_Click({ [void](Select-WinWardenProfileItems -Name 'Privacy'); Show-WinWardenPreview -Ids (Get-WinWardenSelectedIds) })
    $c.QaAudit.Add_Click({ Start-WinWardenAuditJob -WithPreflight -Visible })
    $c.QaNetHealth.Add_Click({ Invoke-WinWardenRunItem -Id 'Net.HealthReport' })
    $c.QaSupport.Add_Click({ Invoke-WinWardenRunItem -Id 'Tool.EnvironmentReport' })
    $c.DashHistory.Add_Click({ Invoke-WinWardenNavigate -Key 'History' })
    $c.DriftFix.Add_Click({ if ($script:G.Drift) { Show-WinWardenPreview -Ids $script:G.Drift } })

    # Apps
    $c.AppsRefresh.Add_Click({ Update-WinWardenAppsList })
    $c.AppsSelSafe.Add_Click({ foreach ($a in $script:G.Apps) { $a.IsSelected = ($a.Installed -and $a.Recommendation -eq 'Safe') } })
    $c.AppsRemove.Add_Click({
            $sel = @($script:G.Apps | Where-Object { $_.IsSelected -and $_.Installed })
            if (-not $sel) { Show-WinWardenMessage -Text 'Tick the installed apps you want to remove.' | Out-Null; return }
            $unsafe = @($sel | Where-Object { $_.Recommendation -eq 'Unsafe' })
            $txt = "Remove $($sel.Count) app(s)?`n" + (($sel | ForEach-Object { " - $($_.Name)" }) -join "`n") + "`n`nThis cannot be undone automatically; apps can be reinstalled from the Microsoft Store."
            if ($unsafe) { $txt += "`n`nWARNING: $(($unsafe | ForEach-Object { $_.Name }) -join ', ') are used by other Windows features (Xbox sign-in, Terminal...)." }
            if ((Show-WinWardenMessage -Text $txt -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
            $scope = if ($script:G.C.AppScope.SelectedIndex -eq 1) { 'CurrentUser' } else { 'AllUsers' }
            Start-WinWardenJob -Title "Removing $($sel.Count) app(s)" -Arguments @{ P = @($sel | ForEach-Object { $_.Package }); S = $scope; Prov = [bool]$script:G.C.AppProv.IsChecked } -Work {
                param($P, $S, $Prov) Remove-WinWardenApps -Package $P -Scope $S -Provisioned:$Prov
            } -OnDone {
                param($r, $err)
                $res = @($r)[0]
                Show-WinWardenMessage -Text "Removed: $(if ($res -and $res.Removed) { ($res.Removed -join ', ') } else { 'none' })$(if ($err) { "`n`nProblems:`n$err" })" | Out-Null
                Update-WinWardenAppsList
            }
        })
    $c.InstallSelected.Add_Click({
            $sel = @($script:G.Installs | Where-Object { $_.IsSelected })
            if (-not $sel) { Show-WinWardenMessage -Text 'Tick the programs you want to install.' | Out-Null; return }
            Start-WinWardenJob -Title "Installing $($sel.Count) program(s) with winget" -Arguments @{ Ids = @($sel | ForEach-Object { $_.Package }) } -Work { param($Ids) Install-WinWardenApps -Id $Ids } -OnDone {
                param($r, $err)
                $lines = @($r) | ForEach-Object { " - $($_.Id): $($_.Result)" }
                Show-WinWardenMessage -Text ("Installation finished:`n" + ($lines -join "`n")) | Out-Null
                foreach ($a in $script:G.Installs) { $a.IsSelected = $false }
            }
        })

    # Services
    $c.SvcRefresh.Add_Click({ Update-WinWardenServices })
    $c.SvcSearch.Add_TextChanged({ Set-WinWardenServiceFilter })
    $c.SvcFilter.Add_SelectionChanged({ Set-WinWardenServiceFilter })
    $c.SvcGrid.Add_SelectionChanged({
            $r = $script:G.C.SvcGrid.SelectedItem
            $script:G.C.SvcDesc.Text = if ($r) { "$($r['Description'])`n$($r['Path'])" } else { '' }
        })
    $c.SvcAuto.Add_Click({ Invoke-WinWardenServiceChange -StartupType 'Automatic' })
    $c.SvcDelayed.Add_Click({ Invoke-WinWardenServiceChange -StartupType 'AutomaticDelayed' })
    $c.SvcManual.Add_Click({ Invoke-WinWardenServiceChange -StartupType 'Manual' })
    $c.SvcDisabled.Add_Click({ Invoke-WinWardenServiceChange -StartupType 'Disabled' })

    # Startup & tasks
    $c.StartRefresh.Add_Click({ Update-WinWardenStartupPage })
    $c.TaskRefresh.Add_Click({ Update-WinWardenStartupPage })
    $c.StartDisable.Add_Click({ Invoke-WinWardenStartupChange -Enabled $false })
    $c.StartEnable.Add_Click({ Invoke-WinWardenStartupChange -Enabled $true })
    $c.TaskDisable.Add_Click({ Invoke-WinWardenTaskChange -State 'Disabled' })
    $c.TaskEnable.Add_Click({ Invoke-WinWardenTaskChange -State 'Enabled' })
    $c.TaskShowMs.Add_Click({ Set-WinWardenTaskFilter })

    # Context menu
    $c.MenuRefresh.Add_Click({ Update-WinWardenMenuPage })
    $c.MenuShowWin.Add_Click({ Set-WinWardenMenuFilter })
    $c.MenuHide.Add_Click({ Invoke-WinWardenMenuChange -Hidden $true })
    $c.MenuShow.Add_Click({ Invoke-WinWardenMenuChange -Hidden $false })

    # Hosts
    $c.HostsBox.Add_TextChanged({ if ($script:G.HostsLoaded) { Update-WinWardenHostsStatus -Saved $false } })
    $c.HostsReload.Add_Click({ Update-WinWardenHostsPage })
    $c.HostsValidate.Add_Click({
            $p = @(Test-WinWardenHostsText -Text $script:G.C.HostsBox.Text)
            if ($p) { Show-WinWardenMessage -Text ("Problems found:`n" + (($p | Select-Object -First 15) -join "`n")) -Icon Warning | Out-Null } else { Show-WinWardenSnack 'Hosts file is valid.' }
        })
    $c.HostsSave.Add_Click({
            $text = $script:G.C.HostsBox.Text
            $p = @(Test-WinWardenHostsText -Text $text)
            if ($p) { Show-WinWardenMessage -Text ("Not saved - fix these first:`n" + (($p | Select-Object -First 15) -join "`n")) -Icon Warning | Out-Null; return }
            if ((Show-WinWardenMessage -Text 'Save the hosts file? The previous version is kept in the session snapshot (undo from History).' -Icon Question -Buttons YesNo) -ne 'Yes') { return }
            Start-WinWardenJob -Title 'Saving hosts file' -Arguments @{ T = $text } -Work { param($T) Save-WinWardenHostsText -Text $T } -OnDone {
                param($r, $err)
                if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Hosts file saved. DNS cache cleared.'; Update-WinWardenHostsStatus -Saved $true }
            }
        })
    $c.HostsBlock.Add_Click({
            $msg = "Download the StevenBlack unified hosts list (ads + malware, ~100,000 domains) from GitHub and add it to the editor?`n`n" +
            "- Nothing is saved until you review it and press Save.`n- Very large hosts files can slow down the Windows DNS Client on some PCs.`n- Some sites that rely on ad or analytics domains may break.`n- Fully undoable from History."
            if ((Show-WinWardenMessage -Text $msg -Icon Question -Buttons YesNo) -ne 'Yes') { return }
            Start-WinWardenJob -Title 'Downloading blocklist' -Arguments @{ T = $script:G.C.HostsBox.Text } -Work { param($T) Get-WinWardenHostsBlocklist -CurrentText $T } -OnDone {
                param($r, $err)
                $res = @($r)[0]
                if (-not $res) { Show-WinWardenMessage -Text "Download failed:`n$err" -Icon Error | Out-Null; return }
                $script:G.C.HostsBox.Text = $res.Text
                Update-WinWardenHostsStatus -Saved $false
                Show-WinWardenSnack "$($res.Count) domains added to the editor. Review, then press Save."
            }
        })
    $c.HostsUnblock.Add_Click({ $script:G.C.HostsBox.Text = Remove-WinWardenHostsBlocklist -Text $script:G.C.HostsBox.Text; Update-WinWardenHostsStatus -Saved $false; Show-WinWardenSnack 'Blocklist removed from the editor. Press Save to apply.' })

    # Network overview / history / logs / settings
    $c.NetRefresh.Add_Click({ Update-WinWardenNetOverview })
    $c.HistRefresh.Add_Click({ Update-WinWardenHistory })
    $c.HistRestore.Add_Click({ Start-Process rstrui.exe })
    $c.HistReport.Add_Click({
            $r = Get-WinWardenHistorySelection; if (-not $r) { return }
            $f = Join-Path (Get-WinWardenDataPath -Child Reports) "$($r['Id']).html"
            if (Test-Path $f) { Start-Process $f } else { Show-WinWardenMessage -Text 'This session has no report (only Apply sessions create one).' | Out-Null }
        })
    $c.HistFolder.Add_Click({ $r = Get-WinWardenHistorySelection; if ($r) { Start-Process explorer.exe (Join-Path (Get-WinWardenDataPath -Child Sessions) $r['Id']) } })
    $c.HistUndo.Add_Click({
            $r = Get-WinWardenHistorySelection; if (-not $r) { return }
            if ($r['Mode'] -ne 'Apply') { Show-WinWardenMessage -Text 'Only Apply sessions can be undone.' | Out-Null; return }
            $conf = @(); try { $conf = @(Get-WinWardenUndoConflicts -SessionId $r['Id']) } catch { Show-WinWardenMessage -Text $_.Exception.Message -Icon Error | Out-Null; return }
            if ($conf.Count) {
                $list = ($conf | Select-Object -First 8 | ForEach-Object { " - $($_.SessionId)  $($_.Profile)" }) -join "`n"
                $q = "Newer sessions changed some of the same settings:`n$list`n`nUndoing this older session now puts back values from before those changes. Undo the newer sessions first (or use 'Undo all'), unless you are sure.`n`nUndo this session anyway?"
                if ((Show-WinWardenMessage -Text $q -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
            } elseif ((Show-WinWardenMessage -Text "Undo session $($r['Id'])?`nEvery value it changed is put back exactly as it was." -Icon Question -Buttons YesNo) -ne 'Yes') { return }
            Start-WinWardenJob -Title "Undoing session $($r['Id'])" -Arguments @{ Id = $r['Id'] } -Work { param($Id) Undo-WinWardenSession -SessionId $Id -Force } -OnDone {
                param($res, $err)
                $x = @($res)[0]
                if ($x) { Show-WinWardenSnack "Undo $($x.Status): restored $($x.Restored), failed $($x.Failed)$(if ($x.NotReverted) { ", left in place $($x.NotReverted) (see Logs)" })." } else { Show-WinWardenMessage -Text "Nothing to undo.$(if ($err) { "`n$err" })" | Out-Null }
                Update-WinWardenHistory; Start-WinWardenAuditJob
            }
        })
    $c.HistUndoAll.Add_Click({
            $plan = @(Get-WinWardenUndoAllPlan)
            if (-not $plan) { Show-WinWardenMessage -Text 'Nothing to undo: no WinWarden change is in effect.' | Out-Null; return }
            $list = ($plan | Select-Object -First 12 | ForEach-Object { " - $($_.Id)  $($_.Profile)  ($($_.Remaining) item(s))" }) -join "`n"
            if ($plan.Count -gt 12) { $list += "`n - ... and $($plan.Count - 12) more" }
            $txt = "Restore the original state?`n`nThese $($plan.Count) session(s) will be undone, newest first, putting back every value exactly as it was before WinWarden changed it:`n$list`n`nApp removals cannot be undone and are not affected."
            if ((Show-WinWardenMessage -Text $txt -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
            Start-WinWardenJob -Title 'Restoring original state' -Work { Undo-WinWardenAll } -OnDone {
                param($r, $err)
                $res = @($r)
                $failed = @($res | Where-Object { $_.Failed -or $_.Status -eq 'Failed' }).Count
                $skipped = @($res | Where-Object { $_.Status -eq 'Skipped' }).Count
                $kept = @($res | Where-Object { $_.NotReverted }).Count
                $txt = "Undid $(@($res | Where-Object { $_.Status -like 'Completed*' }).Count) of $($res.Count) session(s)." +
                    $(if ($failed) { "`n$failed had failures: their changes are still in effect (see Logs), undo them again once the cause is fixed." } else { '' }) +
                    $(if ($skipped) { "`n$skipped older session(s) were skipped because they changed the same settings." } else { '' }) +
                    $(if ($kept) { "`n$kept session(s) left changes in place that cannot be reverted (e.g. removed apps)." } else { '' })
                if ($err) { $txt += "`n$err" }
                Show-WinWardenMessage -Text $txt -Icon $(if ($failed -or $skipped) { 'Warning' } else { 'Information' }) | Out-Null
                Update-WinWardenHistory; Start-WinWardenAuditJob
            }
        })
    $c.LogsFolder.Add_Click({
        $directory = if ($script:WinWardenLogFile) { Split-Path -Parent $script:WinWardenLogFile } else { Get-WinWardenDataPath -Child Logs }
        Invoke-Item -LiteralPath $directory
    })
    $c.LogsClear.Add_Click({ $script:G.C.LogBox.Clear() })
    $c.OpenData.Add_Click({ Start-Process explorer.exe (Get-WinWardenDataPath) })
    $c.AccentBox.Add_SelectionChanged({
            $name = @('Neon cyan', 'Matrix green', 'Synth magenta')[$script:G.C.AccentBox.SelectedIndex]
            Set-WinWardenAccent -Name $name
            if ($null -ne $script:G.LastScore) { Set-WinWardenGauge -Score $script:G.LastScore }   # gauge brush is resolved at draw time
            if ($script:G.Started) { Set-WinWardenSetting -Name Accent -Value $name }
        })
    $c.SetPolicySync.Add_Click({ Set-WinWardenSetting -Name PolicySync -Value ([bool]$script:G.C.SetPolicySync.IsChecked) })
    $c.TargetBox.Add_SelectionChanged({
            $it = $script:G.C.TargetBox.SelectedItem
            if ($it) { $script:G.Target = [string]$it.Tag; if ($script:G.Started) { Start-WinWardenAuditJob } }
        })
    $c.SetRestorePoint.Add_Click({ $script:G.C.BarRestorePoint.IsChecked = $script:G.C.SetRestorePoint.IsChecked })
    $c.BarRestorePoint.Add_Click({ $script:G.C.SetRestorePoint.IsChecked = $script:G.C.BarRestorePoint.IsChecked })
    $c.CfgExport.Add_Click({
            $ids = Get-WinWardenSelectedIds
            if (-not $ids) { Show-WinWardenMessage -Text 'Select some tweaks first.' | Out-Null; return }
            $d = New-Object Microsoft.Win32.SaveFileDialog; $d.Filter = 'WinWarden config (*.json)|*.json'; $d.FileName = 'WinWarden-config.json'
            if ($d.ShowDialog()) { Export-WinWardenConfig -Id $ids -Path $d.FileName -Options @{ RollbackOnError = [bool]$script:G.C.SetRollback.IsChecked }; Show-WinWardenSnack "Saved $($ids.Count) item(s) to $($d.FileName)" }
        })
    $c.CfgImport.Add_Click({
            $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Filter = 'WinWarden config (*.json)|*.json'
            if (-not $d.ShowDialog()) { return }
            try {
                $cfg = Import-WinWardenConfig -Path $d.FileName
                foreach ($vm in $script:G.Items) { $vm.IsSelected = $false }
                foreach ($i in $cfg.Items) { if ($script:G.ById[$i]) { $script:G.ById[$i].IsSelected = $true } }
                $msg = "$(@($cfg.Items).Count) item(s) selected from the config. Review them under 'Selected', then Preview."
                if ($cfg.Skipped) { $msg += "`nUnknown ids skipped: $($cfg.Skipped -join ', ')" }
                Show-WinWardenMessage -Text $msg | Out-Null
                Invoke-WinWardenNavigate -Key 'Selected'
            } catch { Show-WinWardenMessage -Text $_.Exception.Message -Icon Error | Out-Null }
        })

    # Collapse the sidebar to icons on narrow windows.
    $w.Add_SizeChanged({
            $narrow = $script:G.Win.ActualWidth -lt 1240
            $script:G.C.NavColumn.Width = if ($narrow) { 64 } else { 236 }
            foreach ($n in $script:G.Nav) { $n.ShowLabel = -not $narrow }
        })
    $w.Add_Closing({
            param($s, $e)
            if ($script:G.Job -and -not $script:G.Job.Quiet) {
                if ((Show-WinWardenMessage -Text 'WinWarden is still applying changes. Closing now may leave a session half-done (it stays undoable). Close anyway?' -Icon Warning -Buttons YesNo) -ne 'Yes') { $e.Cancel = $true }
            }
        })
}

function Select-WinWardenProfileItems {
    <# Ticks every item of a profile (Advanced items only in Advanced mode). Returns the count. #>
    param([string]$Name)
    $ids = Resolve-WinWardenProfile -Name $Name
    foreach ($vm in $script:G.Items) { $vm.IsSelected = $false }
    $n = 0
    foreach ($i in $ids) { $vm = $script:G.ById[$i]; if ($vm -and ($script:G.Advanced -or $vm.Risk -ne 'Advanced')) { $vm.IsSelected = $true; $n++ } }
    return $n
}
#endregion

function Start-WinWardenGui {
    $null = Initialize-WinWardenWpf
    $global:WinWardenSync = [hashtable]::Synchronized(@{ Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'; Cancel = $false })
    $script:G = @{
        Advanced = $false; Target = 'Current'; Children = @(); LogBuffer = New-Object Text.StringBuilder; Started = $false
        Queue = New-Object System.Collections.Queue; StatusFilter = 'All'; Navigating = $false
    }
    Set-WinWardenAccent -Name (Get-WinWardenSetting -Name Accent -Default 'Neon cyan')

    $w = New-WinWardenWindow -Resource 'UI/Xaml/MainWindow.xaml'
    $script:G.Win = $w.Window; $script:G.C = $w.C

    New-WinWardenItemVMs
    Initialize-WinWardenNav
    foreach ($p in (Import-WinWardenCatalog).Profiles) { [void]$script:G.C.ProfileBox.Items.Add($p.Name) }
    $script:G.C.ProfileBox.SelectedIndex = 0
    Initialize-WinWardenSettings
    Initialize-WinWardenDashboardStatic
    Register-WinWardenEvents
    Register-WinWardenInsightEvents
    Update-WinWardenSelSummary
    Set-WinWardenGauge -Score 0

    $tail = @(Get-WinWardenLogTail -Count 300 | Where-Object { $_.Level -ne 'DEBUG' } | ForEach-Object { "[$(([datetime]$_.Time).ToString('HH:mm:ss'))] $($_.Level.PadRight(5)) $($_.Message)" })
    if ($tail) { $script:G.C.LogBox.Text = ($tail -join "`r`n") + "`r`n" }

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $timer.Add_Tick({ Invoke-WinWardenTick })
    $timer.Start()

    $script:G.Win.Add_ContentRendered({
            if ($script:G.Started) { return }
            $script:G.Started = $true
            Invoke-WinWardenNavigate -Key 'Dashboard'
            Start-WinWardenAuditJob -WithPreflight
            if (Get-WinWardenSetting -Name CheckUpdates -Default $false) { Start-WinWardenUpdateCheck }
        })
    [void]$script:G.Win.ShowDialog()
    $timer.Stop()
    if ($script:G.Runspace) { $script:G.Runspace.Close(); $script:G.Runspace.Dispose() }
}
