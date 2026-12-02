<#
    UI/GuiInsight.ps1 : GUI pages added in 1.1 - Live monitor, Security audit, Benchmark, Firewall center,
    Privacy cleaner, Fleet - plus the update check. Same conventions as Gui.ps1: plain script-scope handlers,
    state in $script:G, engine work through Start-WinWardenJob (the live monitor uses its own runspace so it
    never blocks the job queue).
#>

#region Live monitor ----------------------------------------------------------------------------
function New-WinWardenRunspace {
    <# A runspace preloaded with every WinWarden function and variable (like the job runspace). #>
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($f in Get-ChildItem function: | Where-Object { $_.Name -match 'WinWarden' }) {
        $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($f.Name, $f.Definition)))
    }
    foreach ($v in Get-Variable -Scope Script | Where-Object { $_.Name -like 'WinWarden*' }) {
        $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry($v.Name, $v.Value, '')))
    }
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('WinWardenSync', $global:WinWardenSync, '')))
    $iss.Variables.Add((New-Object Management.Automation.Runspaces.SessionStateVariableEntry('WinWardenConsole', $false, '')))
    $rs = [Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.Open()
    return $rs
}

function Start-WinWardenLiveMonitor {
    $G = $script:G
    if ($G.Mon -and $G.Mon.Running) { return }
    if (-not $global:WinWardenSync.MonQueue) { $global:WinWardenSync.MonQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]' }
    $global:WinWardenSync.MonStop = $false
    if (-not $G.MonState) { $G.MonState = @{} }
    $rs = New-WinWardenRunspace
    $ps = [PowerShell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript({
            while (-not $WinWardenSync.MonStop) {
                try { $WinWardenSync.MonQueue.Enqueue(@(Get-WinWardenConnectionSample)) } catch { }
                for ($i = 0; $i -lt 6 -and -not $WinWardenSync.MonStop; $i++) { Start-Sleep -Milliseconds 500 }
            }
        }.ToString())
    $G.Mon = @{ PS = $ps; Runspace = $rs; Handle = $ps.BeginInvoke(); Running = $true; Started = Get-Date }
    $G.C.MonStart.Content = 'Stop monitoring'
    Write-WinWardenLog -Component 'Monitor' -Message 'Live monitor started.'
}

function Stop-WinWardenLiveMonitor {
    $G = $script:G
    if (-not $G.Mon -or -not $G.Mon.Running) { return }
    $global:WinWardenSync.MonStop = $true
    $G.Mon.Running = $false
    $m = $G.Mon
    # Let the loop end on its own (it checks the flag every 0.5 s), then clean up.
    try { [void]$m.Handle.AsyncWaitHandle.WaitOne(1500); $m.PS.Dispose(); $m.Runspace.Close(); $m.Runspace.Dispose() } catch { }
    if ($G.C) { $G.C.MonStart.Content = 'Start monitoring' }
    Write-WinWardenLog -Component 'Monitor' -Message 'Live monitor stopped.'
}

function Invoke-WinWardenMonitorTick {
    <# Called by the main DispatcherTimer: merge new samples and refresh the grid when it is visible. #>
    $G = $script:G
    if (-not $global:WinWardenSync.MonQueue) { return }
    $sample = $null; $changed = $false
    while ($global:WinWardenSync.MonQueue.TryDequeue([ref]$sample)) {
        $null = Update-WinWardenMonitorState -State $G.MonState -Sample @($sample)
        $changed = $true
    }
    if ($changed -and $G.C.Page_Monitor.Visibility -eq 'Visible') { Update-WinWardenMonitorGrid }
}

function Update-WinWardenMonitorGrid {
    $G = $script:G
    $all = @($G.MonState.Values)
    $rows = if ($G.C.MonOnly.IsChecked) { @($all | Where-Object { $_.Category }) } else { $all }
    $rows = @($rows | Sort-Object LastSeen -Descending | Select-Object Process, Host, Port, Category, Owner, Hits, @{ n = 'LastSeen'; e = { $_.LastSeen.ToString('HH:mm:ss') } }, Path)
    $sel = $G.C.MonGrid.SelectedItem
    $selKey = if ($sel) { "$($sel['Process'])|$($sel['Host'])" } else { '' }
    $G.MonTable = ConvertTo-WinWardenDataTable -Rows $rows
    $G.C.MonGrid.ItemsSource = $G.MonTable.DefaultView
    if ($selKey) { foreach ($r in $G.C.MonGrid.Items) { if ("$($r['Process'])|$($r['Host'])" -eq $selKey) { $G.C.MonGrid.SelectedItem = $r; break } } }
    $tr = @($all | Where-Object { $_.Category })
    $mins = if ($G.Mon -and $G.Mon.Started) { [int]((Get-Date) - $G.Mon.Started).TotalMinutes } else { 0 }
    $G.C.MonStats.Text = "$($all.Count) connection(s)  |  $($tr.Count) to trackers  |  $(@($tr | Select-Object -ExpandProperty Process -Unique).Count) program(s)  |  $mins min"
}
#endregion

#region Security audit --------------------------------------------------------------------------
function Start-WinWardenSecurityAuditJob {
    Start-WinWardenJob -Title 'Running security audit' -Work { Invoke-WinWardenSecurityAudit } -OnDone {
        param($r, $err)
        $res = @($r)[0]; if (-not $res) { Show-WinWardenMessage -Text "Audit failed:`n$err" -Icon Error | Out-Null; return }
        Show-WinWardenAuditResult -Result $res
    }
}

function Show-WinWardenAuditResult {
    param([Parameter(Mandatory)]$Result)
    $res = $Result
        $G = $script:G; $G.AuditResult = $res
        $rows = @($res.Checks | Sort-Object @{ e = { @{ Fail = 0; Unknown = 1; Pass = 2 }[$_.Status] } }, @{ e = { @{ High = 0; Medium = 1; Low = 2 }[$_.Severity] } } | Select-Object Status, Severity, Category, Title, Detail, @{ n = 'Fix'; e = { if ($_.Status -ne 'Pass') { $_.Fix } } })
        $G.C.AuditGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows $rows).DefaultView
        $G.C.AuditScore.Text = [string]$res.Score
        $key = if ($res.Score -lt 50) { 'Err' } elseif ($res.Score -lt 75) { 'Warn' } else { 'Accent' }
        $G.C.AuditScore.Foreground = $G.Win.FindResource($key)
        $fixable = @($res.Checks | Where-Object { $_.Fix -and $_.Status -eq 'Fail' }).Count
        $G.C.AuditSummary.Text = "Passed $($res.Passed), failed $($res.Failed), not determinable $($res.Unknown) (score covers $($res.Coverage)% of the checks). $fixable failing check(s) can be fixed by WinWarden."
}

function Invoke-WinWardenAuditFix {
    param([switch]$All)
    $G = $script:G
    if (-not $G.AuditResult) { Show-WinWardenMessage -Text 'Run the audit first.' | Out-Null; return }
    $ids = if ($All) { @($G.AuditResult.Checks | Where-Object { $_.Fix -and $_.Status -eq 'Fail' } | ForEach-Object { $_.Fix }) }
           else { $r = $G.C.AuditGrid.SelectedItem; if ($r -and $r['Fix'] -and $r['Status'] -ne 'Pass') { @($r['Fix']) } else { @() } }
    $ids = @($ids | Where-Object { $_ -and $G.ById[$_] } | Select-Object -Unique)
    if (-not $ids) { Show-WinWardenMessage -Text $(if ($All) { 'Nothing WinWarden can fix automatically.' } else { 'Select a failing check that has a fix.' }) | Out-Null; return }
    foreach ($vm in $G.Items) { $vm.IsSelected = $false }
    foreach ($i in $ids) { $G.ById[$i].IsSelected = $true }
    Show-WinWardenPreview -Ids $ids
}
#endregion

#region Benchmark -------------------------------------------------------------------------------
function Update-WinWardenBenchList {
    $G = $script:G
    $all = @(Get-WinWardenBenchmarks)
    $G.Benches = $all
    $G.C.BenchGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($all | Select-Object Label, @{ n = 'Time'; e = { ([datetime]$_.Time).ToString('yyyy-MM-dd HH:mm') } },
                @{ n = 'Boot s'; e = { $_.Metrics.BootSeconds } }, @{ n = 'CPU %'; e = { $_.Metrics.CpuIdlePercent } }, @{ n = 'RAM MB'; e = { $_.Metrics.MemoryUsedMB } },
                @{ n = 'Processes'; e = { $_.Metrics.Processes } }, @{ n = 'Services'; e = { $_.Metrics.ServicesRunning } }, Id)).DefaultView
    foreach ($cb in $G.C.BenchA, $G.C.BenchB) {
        $cb.Items.Clear()
        foreach ($b in $all) { $it = New-Object System.Windows.Controls.ComboBoxItem; $it.Content = "$($b.Label)  ($(([datetime]$b.Time).ToString('MM-dd HH:mm')))"; $it.Tag = $b.Id; [void]$cb.Items.Add($it) }
    }
    if ($all.Count -ge 2) { $G.C.BenchA.SelectedIndex = 1; $G.C.BenchB.SelectedIndex = 0 }
}

function Show-WinWardenBenchCompare {
    $G = $script:G
    $a = $G.C.BenchA.SelectedItem; $b = $G.C.BenchB.SelectedItem
    if (-not $a -or -not $b) { Show-WinWardenMessage -Text 'Take at least two measurements, then choose them.' | Out-Null; return }
    $before = $G.Benches | Where-Object Id -eq $a.Tag; $after = $G.Benches | Where-Object Id -eq $b.Tag
    $rows = @(Compare-WinWardenBenchmark -Before $before -After $after)
    $panel = $G.C.BenchChart; $panel.Children.Clear()
    $good = $G.Win.FindResource('Ok'); $bad = $G.Win.FindResource('Err'); $dim = $G.Win.FindResource('Line'); $acc = $G.Win.FindResource('Accent')
    foreach ($r in $rows) {
        $row = New-Object System.Windows.Controls.Grid; $row.Margin = '0,0,0,10'
        foreach ($w in 240, 340, 220) { $cd = New-Object System.Windows.Controls.ColumnDefinition; $cd.Width = $w; $row.ColumnDefinitions.Add($cd) }
        $t = New-Object System.Windows.Controls.TextBlock; $t.Text = $r.Metric; $t.VerticalAlignment = 'Center'; [void]$row.Children.Add($t)
        $bars = New-Object System.Windows.Controls.StackPanel; [System.Windows.Controls.Grid]::SetColumn($bars, 1)
        $max = [math]::Max(1, [math]::Max([double]$r.Before, [double]$r.After))
        foreach ($pair in @(@($r.Before, $dim), @($r.After, $acc))) {
            $rect = New-Object System.Windows.Shapes.Rectangle; $rect.Height = 8; $rect.RadiusX = 3; $rect.RadiusY = 3; $rect.Margin = '0,1'
            $rect.HorizontalAlignment = 'Left'; $rect.Fill = $pair[1]; $rect.Width = if ($null -ne $pair[0]) { [math]::Max(2, 320 * [double]$pair[0] / $max) } else { 2 }
            [void]$bars.Children.Add($rect)
        }
        [void]$row.Children.Add($bars)
        $d = New-Object System.Windows.Controls.TextBlock; [System.Windows.Controls.Grid]::SetColumn($d, 2); $d.VerticalAlignment = 'Center'; $d.Margin = '12,0,0,0'
        $d.FontFamily = $G.Win.FindResource('Mono'); $d.FontSize = 11
        $d.Text = "$($r.Before) -> $($r.After)$(if ($null -ne $r.ChangePercent) { "  ($(if ($r.Change -gt 0) { '+' })$($r.ChangePercent)%)" })"
        $d.Foreground = if ($r.Better -eq 'True') { $good } elseif ($r.Better -eq 'False') { $bad } else { $G.Win.FindResource('FgMuted') }
        [void]$row.Children.Add($d)
        [void]$panel.Children.Add($row)
    }
}
#endregion

#region Firewall center -------------------------------------------------------------------------
function Update-WinWardenFirewallPage {
    Start-WinWardenJob -Title 'Reading firewall' -Quiet -Work {
        @{ Status = @(Get-WinWardenFirewallStatus); Apps = @(Get-WinWardenFirewallApps); Rules = @(Get-WinWardenFirewallRules | Select-Object DisplayName, Direction, Action, Enabled, Group, Program, Name, WinWarden); Lock = (Test-WinWardenLockdown) }
    } -OnDone {
        param($r, $err)
        $res = @($r)[0]; if ($res) { Show-WinWardenFirewallData -Data $res }
    }
}

function Show-WinWardenFirewallData {
    param([Parameter(Mandatory)]$Data)
    $res = $Data
        $G = $script:G
        $G.C.FwStatus.Text = (($res.Status | ForEach-Object { "$($_.Profile): $(if ($_.Enabled) { 'ON' } else { 'OFF' }) (out: $(if ($_.DefaultOutbound -eq 'NotConfigured') { 'Allow (default)' } else { $_.DefaultOutbound }))" }) -join '   |   ') + $(if ($res.Lock) { '   |   LOCKDOWN ACTIVE' } else { '' })
        $G.FwAppTable = ConvertTo-WinWardenDataTable -Rows @($res.Apps | Sort-Object @{ e = { $_.Connected }; Descending = $true }, Name)
        $G.C.FwAppGrid.ItemsSource = $G.FwAppTable.DefaultView
        $G.FwRuleTable = ConvertTo-WinWardenDataTable -Rows @($res.Rules | Sort-Object DisplayName)
        $G.C.FwRuleGrid.ItemsSource = $G.FwRuleTable.DefaultView
        Set-WinWardenFirewallFilters
        $G.FwLoaded = $true
}

function Set-WinWardenFirewallFilters {
    $G = $script:G; $c = $G.C
    if ($G.FwAppTable -and $G.FwAppTable.Columns.Count) {
        $q = $c.FwSearch.Text.Trim()
        $G.FwAppTable.DefaultView.RowFilter = if ($q) { $e = ConvertTo-WinWardenLikeFilter $q; "Name LIKE '%$e%' OR Program LIKE '%$e%'" } else { '' }
    }
    if ($G.FwRuleTable -and $G.FwRuleTable.Columns.Count) {
        $parts = @()
        $q = $c.FwRuleSearch.Text.Trim()
        if ($q) { $e = ConvertTo-WinWardenLikeFilter $q; $parts += "(DisplayName LIKE '%$e%' OR Group LIKE '%$e%' OR Program LIKE '%$e%')" }
        switch ($c.FwRuleFilter.SelectedIndex) { 1 { $parts += "Enabled = 'True'" } 2 { $parts += "Enabled = 'False'" } 3 { $parts += "Action = 'Block'" } 4 { $parts += "WinWarden = 'True'" } }
        $G.FwRuleTable.DefaultView.RowFilter = $parts -join ' AND '
    }
}

function Invoke-WinWardenFirewallAppAction {
    param([ValidateSet('Block', 'Allow', 'Remove')][string]$Mode, [string]$Program)
    if (-not $Program) {
        $row = $script:G.C.FwAppGrid.SelectedItem
        if (-not $row) { Show-WinWardenMessage -Text 'Select a program first.' | Out-Null; return }
        $Program = $row['Program']
    }
    $verb = @{ Block = 'Block internet access for'; Allow = 'Allow internet access for (also in Lockdown)'; Remove = 'Remove WinWarden firewall rules for' }[$Mode]
    if ((Show-WinWardenMessage -Text "$verb`n$Program ?$(if ($Mode -ne 'Remove') { "`n`nThis is recorded as a session and can be undone from History." })" -Icon Question -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Firewall: $Mode $([IO.Path]::GetFileName($Program))" -Arguments @{ P = $Program; M = $Mode } -Work {
        param($P, $M)
        $r = Set-WinWardenAppFirewall -Program $P -Mode $M
        if ($M -eq 'Allow') { Add-WinWardenLockdownAllow -Program $P }
        $r
    } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack 'Firewall updated.' }
        Update-WinWardenFirewallPage
    }
}

function Invoke-WinWardenFirewallRuleAction {
    param([ValidateSet('Enable', 'Disable', 'Delete')][string]$Mode)
    $row = $script:G.C.FwRuleGrid.SelectedItem
    if (-not $row) { Show-WinWardenMessage -Text 'Select a rule first.' | Out-Null; return }
    $name = $row['Name']; $disp = $row['DisplayName']
    if ($Mode -eq 'Delete' -and $row['WinWarden'] -ne 'True') { Show-WinWardenMessage -Text 'Only rules created by WinWarden can be deleted. Disable other rules instead (undoable).' | Out-Null; return }
    if ((Show-WinWardenMessage -Text "$Mode rule '$disp'?" -Icon Question -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Firewall rule: $Mode" -Arguments @{ N = $name; M = $Mode } -Work {
        param($N, $M)
        if ($M -eq 'Delete') { Remove-WinWardenFirewallRule -Name $N } else { Set-WinWardenFirewallRuleEnabled -Name $N -Enabled ($M -eq 'Enable') }
    } -OnDone {
        param($r, $err)
        if ($err) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null } else { Show-WinWardenSnack "Rule $($Mode.ToLower())d." }
        Update-WinWardenFirewallPage
    }
}
#endregion

#region Privacy cleaner -------------------------------------------------------------------------
function Start-WinWardenCleanScan {
    Start-WinWardenJob -Title 'Scanning privacy traces' -Work { @(Invoke-WinWardenClean -Id all -DryRun) } -OnDone {
        param($r, $err)
        if ($err -and -not $r) { Show-WinWardenMessage -Text "Scan failed:`n$err" -Icon Error | Out-Null; return }
        Show-WinWardenCleanScan -Rows @($r)
    }
}

function Show-WinWardenCleanScan {
    param([object[]]$Rows)
    $r = $Rows
        $G = $script:G
        $oc = New-Object 'System.Collections.ObjectModel.ObservableCollection[WinWarden.CleanVM]'
        foreach ($m in @($r)) {
            $v = New-Object WinWarden.CleanVM
            $v.Id = $m.Id; $v.Group = $m.Group; $v.Name = $m.Name; $v.Items = [int]$m.Items; $v.SizeMB = [double]$m.SizeMB
            $v.Blocked = [string]$m.Blocked; $v.Note = $(if ($m.Blocked) { "SKIPPED: $($m.Blocked)" } else { [string]$m.Note })
            $v.IsSelected = ($m.Items -ne 0 -and -not $m.Blocked -and $m.Id -notin 'Browser.Edge.Cookies', 'Browser.Chrome.Cookies', 'Browser.Brave.Cookies', 'Browser.Firefox.Cookies', 'Win.RecycleBin', 'Win.JumpLists')
            $oc.Add($v)
        }
        $G.Clean = $oc
        $G.C.CleanGrid.ItemsSource = $oc
        $G.C.CleanTotal.Text = "$([math]::Round(($oc | Measure-Object SizeMB -Sum).Sum, 1)) MB found. Cookies, Recycle Bin and jump lists are not pre-selected."
}

function Start-WinWardenCleanRun {
    $G = $script:G
    $sel = @($G.Clean | Where-Object { $_.IsSelected })
    if (-not $sel) { Show-WinWardenMessage -Text 'Scan first, then tick what you want to remove.' | Out-Null; return }
    $list = ($sel | ForEach-Object { " - $($_.Name)  ($($_.SizeMB) MB)" }) -join "`n"
    if ((Show-WinWardenMessage -Text "Permanently remove these traces?`n$list`n`nThis cannot be undone." -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title "Cleaning $($sel.Count) item(s)" -Arguments @{ Ids = @($sel | ForEach-Object { $_.Id }) } -Work { param($Ids) @(Invoke-WinWardenClean -Id $Ids) } -OnDone {
        param($r, $err)
        $res = @($r)
        $freed = [math]::Round(($res | Measure-Object FreedMB -Sum).Sum, 1)
        $skipped = @($res | Where-Object { $_.Result -ne 'OK' -or $_.Detail })
        $msg = "Cleaned $(@($res | Where-Object Result -eq 'OK').Count) item(s), freed $freed MB."
        if ($skipped) { $msg += "`n`n" + (($skipped | ForEach-Object { " - $($_.Name): $($_.Result) $($_.Detail)" }) -join "`n") }
        Show-WinWardenMessage -Text $msg -Title 'CLEANED' | Out-Null
        Start-WinWardenCleanScan
    }
}

function Start-WinWardenShred {
    param([switch]$Folder)
    $paths = @()
    if ($Folder) {
        Add-Type -AssemblyName System.Windows.Forms
        $d = New-Object System.Windows.Forms.FolderBrowserDialog; $d.Description = 'Folder to shred (everything inside is destroyed)'
        if ($d.ShowDialog() -eq 'OK') { $paths = @($d.SelectedPath) }
    } else {
        $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Multiselect = $true; $d.Title = 'Files to shred'
        if ($d.ShowDialog()) { $paths = @($d.FileNames) }
    }
    if (-not $paths) { return }
    $msg = "Overwrite and permanently delete:`n" + (($paths | Select-Object -First 10 | ForEach-Object { " - $_" }) -join "`n") + $(if ($paths.Count -gt 10) { "`n - ... and $($paths.Count - 10) more" }) +
    "`n`nThe data cannot be recovered. Note: on SSDs and in cloud-synced folders (OneDrive) older copies may still exist elsewhere."
    if ((Show-WinWardenMessage -Text $msg -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
    Start-WinWardenJob -Title 'Shredding' -Arguments @{ P = $paths } -Work { param($P) Remove-WinWardenSecureFile -Path $P } -OnDone {
        param($r, $err)
        $res = @($r)[0]
        if (-not $res) { Show-WinWardenMessage -Text "Shredding failed:`n$err" -Icon Error | Out-Null; return }
        Show-WinWardenMessage -Text "Shredded $($res.Shredded) file(s).$(if ($res.Failed) { "`n`nFailed:`n" + ($res.Failed -join "`n") })" -Icon $(if ($res.Failed) { 'Warning' } else { 'Information' }) | Out-Null
    }
}
#endregion

#region Fleet ----------------------------------------------------------------------------------
function Start-WinWardenFleetRun {
    $G = $script:G; $c = $G.C
    $pcs = @($c.FleetComputers.Text -split '[\r\n,;]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if (-not $pcs) { Show-WinWardenMessage -Text 'Enter at least one computer name or IP address.' | Out-Null; return }
    $mode = @('Audit', 'DryRun', 'Apply')[$c.FleetMode.SelectedIndex]
    if ($mode -ne 'Audit' -and -not $G.FleetConfig) { Show-WinWardenMessage -Text 'Choose a config file (export one from Settings > Configuration files).' | Out-Null; return }
    if ($mode -eq 'Apply' -and (Show-WinWardenMessage -Text "Apply '$([IO.Path]::GetFileName($G.FleetConfig))' on $($pcs.Count) computer(s)?$(if ($c.FleetRisk.IsChecked) { "`nModerate/Advanced items WILL be applied (-AcceptRisk)." })" -Icon Warning -Buttons YesNo) -ne 'Yes') { return }
    $cred = $null
    if (-not $c.FleetCurrent.IsChecked) { $cred = Get-Credential -Message 'Administrator account for the remote computers'; if (-not $cred) { return } }
    Start-WinWardenJob -Title "Fleet: $mode on $($pcs.Count) computer(s)" -Arguments @{ Pcs = $pcs; M = $mode; Cfg = $G.FleetConfig; Cr = $cred; Ar = [bool]$c.FleetRisk.IsChecked } -Work {
        param($Pcs, $M, $Cfg, $Cr, $Ar) Invoke-WinWardenFleet -ComputerName $Pcs -Mode $M -ConfigPath $Cfg -Credential $Cr -AcceptRisk:$Ar
    } -OnDone {
        param($r, $err)
        $res = @($r)[0]
        if (-not $res) { Show-WinWardenMessage -Text "Fleet run failed:`n$err" -Icon Error | Out-Null; return }
        $script:G.C.FleetGrid.ItemsSource = (ConvertTo-WinWardenDataTable -Rows @($res.Results)).DefaultView
        $script:G.FleetReport = $res.Report; $script:G.C.FleetReport.IsEnabled = $true
        Show-WinWardenSnack "Fleet $($res.Mode) finished: $(@($res.Results | Where-Object { $_.Status -like 'OK*' }).Count)/$(@($res.Results).Count) OK."
    }
}
#endregion

#region Updates --------------------------------------------------------------------------------
function Start-WinWardenUpdateCheck {
    param([switch]$Quiet)
    $script:G.C.UpdateStatus.Text = 'checking...'
    Start-WinWardenJob -Title 'Checking for updates' -Quiet -Arguments @{} -Work { Test-WinWardenUpdate } -OnDone {
        param($r, $err)
        $res = @($r)[0]; $c = $script:G.C
        if (-not $res) { $c.UpdateStatus.Text = "check failed: $err"; return }
        if ($res.Available) {
            $c.UpdateStatus.Text = "version $($res.Latest) available"
            $c.UpdateText.Text = "WinWarden $($res.Latest) is available (you have $($res.Current))."
            $c.UpdateBanner.Visibility = 'Visible'
        } else { $c.UpdateStatus.Text = "up to date ($($res.Current))" }
    }
}

function Start-WinWardenSelfUpdate {
    Start-WinWardenJob -Title 'Updating WinWarden' -Work { Update-WinWarden } -OnDone {
        param($r, $err)
        $res = @($r)[0]
        if (-not $res -or -not $res.Updated) { Show-WinWardenMessage -Text "Update not installed.`n$err" -Icon Warning | Out-Null; return }
        $script:G.C.UpdateBanner.Visibility = 'Collapsed'
        Show-WinWardenMessage -Text "Updated to $($res.Latest) (SHA-256 verified). Close and start WinWarden again to use the new version." -Title 'UPDATED' | Out-Null
    }
}
#endregion

function Register-WinWardenInsightEvents {
    $c = $script:G.C
    # Monitor
    $c.MonStart.Add_Click({ if ($script:G.Mon -and $script:G.Mon.Running) { Stop-WinWardenLiveMonitor } else { Start-WinWardenLiveMonitor } })
    $c.MonOnly.Add_Click({ Update-WinWardenMonitorGrid })
    $c.MonBlock.Add_Click({
            $r = $script:G.C.MonGrid.SelectedItem
            if (-not $r -or -not $r['Path']) { Show-WinWardenMessage -Text 'Select a connection whose program path is known.' | Out-Null; return }
            Invoke-WinWardenFirewallAppAction -Mode Block -Program $r['Path']
        })
    $c.MonExport.Add_Click({
            $d = New-Object Microsoft.Win32.SaveFileDialog; $d.Filter = 'HTML report (*.html)|*.html'; $d.FileName = 'WinWarden-monitor.html'
            if ($d.ShowDialog()) {
                ConvertTo-WinWardenHtml -Title 'WinWarden live monitor' -Sections @(@{ Title = 'Connections'; Rows = @($script:G.MonState.Values | Select-Object Process, Host, Remote, Port, Category, Owner, Hits, FirstSeen, LastSeen, Path) }) | Set-Content -LiteralPath $d.FileName -Encoding UTF8
                Start-Process $d.FileName
            }
        })
    # Security audit
    $c.AuditRun.Add_Click({ Start-WinWardenSecurityAuditJob })
    $c.AuditFix.Add_Click({ Invoke-WinWardenAuditFix })
    $c.AuditFixAll.Add_Click({ Invoke-WinWardenAuditFix -All })
    $c.AuditExport.Add_Click({
            if (-not $script:G.AuditResult) { Show-WinWardenMessage -Text 'Run the audit first.' | Out-Null; return }
            $d = New-Object Microsoft.Win32.SaveFileDialog; $d.Filter = 'HTML report (*.html)|*.html'; $d.FileName = 'WinWarden-security-audit.html'
            if ($d.ShowDialog()) { Export-WinWardenSecurityAudit -Audit $script:G.AuditResult -Path $d.FileName; Start-Process $d.FileName }
        })
    # Benchmark
    $c.BenchRun.Add_Click({
            $label = $script:G.C.BenchLabel.Text.Trim(); if (-not $label) { $label = 'Measurement' }
            Start-WinWardenJob -Title "Measuring performance ($label)" -Arguments @{ L = $label } -Work { param($L) Measure-WinWardenPerformance -Label $L -SampleSeconds 10 } -OnDone {
                param($r, $err)
                if ($err -and -not $r) { Show-WinWardenMessage -Text $err -Icon Error | Out-Null }
                Update-WinWardenBenchList
                if ($script:G.C.BenchLabel.Text -eq 'Before') { $script:G.C.BenchLabel.Text = 'After' }
            }
        })
    $c.BenchCompare.Add_Click({ Show-WinWardenBenchCompare })
    # Firewall
    $c.FwRefresh.Add_Click({ Update-WinWardenFirewallPage })
    $c.FwSearch.Add_TextChanged({ Set-WinWardenFirewallFilters })
    $c.FwRuleSearch.Add_TextChanged({ Set-WinWardenFirewallFilters })
    $c.FwRuleFilter.Add_SelectionChanged({ Set-WinWardenFirewallFilters })
    $c.FwBlock.Add_Click({ Invoke-WinWardenFirewallAppAction -Mode Block })
    $c.FwAllow.Add_Click({ Invoke-WinWardenFirewallAppAction -Mode Allow })
    $c.FwRemove.Add_Click({ Invoke-WinWardenFirewallAppAction -Mode Remove })
    $c.FwBrowse.Add_Click({ $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Filter = 'Programs (*.exe)|*.exe'; if ($d.ShowDialog()) { Invoke-WinWardenFirewallAppAction -Mode Block -Program $d.FileName } })
    $c.FwRuleEnable.Add_Click({ Invoke-WinWardenFirewallRuleAction -Mode Enable })
    $c.FwRuleDisable.Add_Click({ Invoke-WinWardenFirewallRuleAction -Mode Disable })
    $c.FwRuleDelete.Add_Click({ Invoke-WinWardenFirewallRuleAction -Mode Delete })
    $c.FwLockOn.Add_Click({
            $vm = $script:G.ById['Net.OutboundLockdown']; if (-not $vm) { return }
            foreach ($x in $script:G.Items) { $x.IsSelected = $false }
            $vm.IsSelected = $true
            Show-WinWardenPreview -Ids @('Net.OutboundLockdown')
        })
    $c.FwLockOff.Add_Click({
            if ((Show-WinWardenMessage -Text 'Turn Lockdown off and restore normal outbound traffic?' -Icon Question -Buttons YesNo) -ne 'Yes') { return }
            Start-WinWardenJob -Title 'Disabling lockdown' -Work { Invoke-WinWardenRevert -Id 'Net.OutboundLockdown' -Force } -OnDone { param($r, $err) Show-WinWardenSnack 'Lockdown disabled.'; Update-WinWardenFirewallPage; Start-WinWardenAuditJob }
        })
    # Cleaner
    $c.CleanScan.Add_Click({ Start-WinWardenCleanScan })
    $c.CleanRun.Add_Click({ Start-WinWardenCleanRun })
    $c.ShredFiles.Add_Click({ Start-WinWardenShred })
    $c.ShredFolder.Add_Click({ Start-WinWardenShred -Folder })
    # Fleet
    $c.FleetConfig.Add_Click({ $d = New-Object Microsoft.Win32.OpenFileDialog; $d.Filter = 'WinWarden config (*.json)|*.json'; if ($d.ShowDialog()) { $script:G.FleetConfig = $d.FileName; $script:G.C.FleetConfigPath.Text = $d.FileName } })
    $c.FleetRun.Add_Click({ Start-WinWardenFleetRun })
    $c.FleetReport.Add_Click({ if ($script:G.FleetReport) { Start-Process $script:G.FleetReport } })
    # Updates
    $c.CheckUpdates.Add_Click({ Start-WinWardenUpdateCheck })
    $c.UpdateNow.Add_Click({ Start-WinWardenSelfUpdate })
    $c.UpdateLater.Add_Click({ $script:G.C.UpdateBanner.Visibility = 'Collapsed' })
    $c.SetUpdateCheck.IsChecked = [bool](Get-WinWardenSetting -Name CheckUpdates -Default $false)
    $c.SetUpdateCheck.Add_Click({ Set-WinWardenSetting -Name CheckUpdates -Value ([bool]$script:G.C.SetUpdateCheck.IsChecked) })
    $script:G.Win.Add_Closed({ Stop-WinWardenLiveMonitor })
}
