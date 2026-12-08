<#
    UI/Tui.ps1 : interactive console menu (WinWarden.cmd -TUI). Uses the same engine as the CLI and GUI.
#>

function Read-WinWardenChoice {
    param([string]$Prompt = 'Select')
    Write-Host ''
    return (Read-Host $Prompt).Trim()
}

function Show-WinWardenTuiHeader {
    Clear-Host
    $i = Get-WinWardenSystemInfo
    Write-Host '  WinWarden - privacy & hardening toolkit' -ForegroundColor Cyan
    Write-Host "  $($i.ProductName) $($i.DisplayVer) build $($i.Build) | $($i.UserName)" -ForegroundColor DarkGray
    Write-Host '  ------------------------------------------------------------' -ForegroundColor DarkGray
}

function Invoke-WinWardenTuiSelection {
    <# Shows items of one category with their status and lets the user pick numbers to apply or revert. #>
    param([string]$Category)
    $items = @(Get-WinWardenItem -Category $Category -Kind Tweak)
    $audit = @{}; foreach ($a in Invoke-WinWardenAudit -Id @($items.Id)) { $audit[$a.Id] = $a.Status }
    while ($true) {
        Show-WinWardenTuiHeader
        Write-Host "  $Category" -ForegroundColor Cyan
        for ($n = 0; $n -lt $items.Count; $n++) {
            $it = $items[$n]; $st = $audit[$it.Id]
            $color = switch ($st) { 'Applied' { 'Green' } 'Partial' { 'Yellow' } 'Unsupported' { 'DarkGray' } default { 'Gray' } }
            Write-Host ("  {0,3}. [{1,-10}] {2,-9} {3}" -f ($n + 1), $st, $it.Risk, $it.Title) -ForegroundColor $color
        }
        Write-Host "`n  Enter numbers (e.g. 1,3,5-7), 'r <numbers>' to revert, 'i <n>' for details, B to go back."
        $c = Read-WinWardenChoice
        if ($c -match '^[Bb]$' -or -not $c) { return }
        if ($c -match '^[Ii]\s*(\d+)$') {
            $it = $items[[int]$Matches[1] - 1]
            Write-Host "`n  $($it.Title)`n  $($it.Description)" -ForegroundColor White
            foreach ($w in @($it.Warnings)) { Write-Host "  ! $w" -ForegroundColor Yellow }
            foreach ($a in @($it.Actions)) { $d = Invoke-WinWardenActionVerb -Verb Describe -Action $a; Write-Host "    $($d.Target) -> $($d.New)" -ForegroundColor DarkGray }
            Read-Host '  Enter to continue' | Out-Null; continue
        }
        $revert = $c -match '^[Rr]\s*'
        $nums = ($c -replace '^[Rr]\s*', '') -split '[,\s]+' | ForEach-Object {
            if ($_ -match '^(\d+)-(\d+)$') { [int]$Matches[1]..[int]$Matches[2] } elseif ($_ -match '^\d+$') { [int]$_ }
        }
        $ids = @($nums | Where-Object { $_ -ge 1 -and $_ -le $items.Count } | ForEach-Object { $items[$_ - 1].Id } | Select-Object -Unique)
        if (-not $ids) { continue }
        if ($revert) {
            if ((Read-Host "  Revert $($ids.Count) item(s)? (y/n)") -match '^[Yy]') { Invoke-WinWardenRevert -Id $ids | Out-Null }
        } else {
            Invoke-WinWardenApplyFlow -Ids $ids -P @{} -ProfileName "TUI: $Category" | Out-Null
        }
        foreach ($a in Invoke-WinWardenAudit -Id @($items.Id)) { $audit[$a.Id] = $a.Status }
        Read-Host '  Enter to continue' | Out-Null
    }
}

function Invoke-WinWardenTuiRunner {
    <# Lists repairs/tools of a category and runs the chosen one. #>
    param([string]$Category)
    $items = @(Get-WinWardenItem -Category $Category | Where-Object { $_.Kind -in 'Repair', 'Tool' -and $_.Supported })
    while ($true) {
        Show-WinWardenTuiHeader
        for ($n = 0; $n -lt $items.Count; $n++) { Write-Host ("  {0,3}. {1,-6} {2,-9} {3}" -f ($n + 1), $items[$n].Kind, $items[$n].Risk, $items[$n].Title) }
        $c = Read-WinWardenChoice 'Number to run (B = back)'
        if (-not $c -or $c -eq 'B') { return }
        $index = 0
        if ($c -notmatch '^\d+$' -or -not [int]::TryParse($c, [ref]$index) -or $index -lt 1 -or $index -gt $items.Count) { continue }
        $it = $items[$index - 1]
        if ($it.Kind -eq 'Tool') { Invoke-WinWardenCli -P @{ Tool = $it.Id } | Out-Null }
        else { Invoke-WinWardenCli -P @{ Repair = $it.Id } | Out-Null }
        Read-Host '  Enter to continue' | Out-Null
    }
}

function Start-WinWardenTui {
    while ($true) {
        Show-WinWardenTuiHeader
        Write-Host '   1. Audit (what is applied) and privacy score'
        Write-Host '   2. Apply a profile'
        Write-Host '   3. Browse tweaks by category'
        Write-Host '   4. Network diagnostics and repairs'
        Write-Host '   5. Maintenance, apps and system tools'
        Write-Host '   6. History / undo a session'
        Write-Host '   Q. Quit'
        switch -Regex (Read-WinWardenChoice) {
            '^1$' { Invoke-WinWardenCli -P @{ Audit = $true } | Out-Null; Read-Host '  Enter to continue' | Out-Null }
            '^2$' {
                $profiles = @((Import-WinWardenCatalog).Profiles)
                for ($n = 0; $n -lt $profiles.Count; $n++) { Write-Host ("  {0}. {1,-10} {2}" -f ($n + 1), $profiles[$n].Name, $profiles[$n].Description) }
                $c = Read-WinWardenChoice 'Profile number'
                if ($c -match '^\d+$' -and [int]$c -le $profiles.Count) {
                    $name = $profiles[[int]$c - 1].Name
                    Invoke-WinWardenApplyFlow -Ids (Resolve-WinWardenProfile -Name $name) -P @{} -ProfileName $name | Out-Null
                    Read-Host '  Enter to continue' | Out-Null
                }
            }
            '^3$' {
                $cats = @((Import-WinWardenCatalog).Categories | Where-Object { @(Get-WinWardenItem -Category $_.Category -Kind Tweak).Count -gt 0 })
                for ($n = 0; $n -lt $cats.Count; $n++) { Write-Host ("  {0,2}. {1}" -f ($n + 1), $cats[$n].Title) }
                $c = Read-WinWardenChoice 'Category number'
                if ($c -match '^\d+$' -and [int]$c -le $cats.Count) { Invoke-WinWardenTuiSelection -Category $cats[[int]$c - 1].Category }
            }
            '^4$' { Invoke-WinWardenTuiRunner -Category 'Network' }
            '^5$' {
                Write-Host '  a. Maintenance & repair   b. Apps   c. System tools'
                switch (Read-WinWardenChoice) { 'a' { Invoke-WinWardenTuiRunner -Category 'Maintenance' } 'b' { Invoke-WinWardenTuiRunner -Category 'Apps' } 'c' { Invoke-WinWardenTuiRunner -Category 'Tools' } }
            }
            '^6$' {
                $s = @(Get-WinWardenSessions | Select-Object -First 20)
                for ($n = 0; $n -lt $s.Count; $n++) { Write-Host ("  {0,2}. {1}  {2,-7} {3,-20} {4}" -f ($n + 1), $s[$n].Id, $s[$n].Mode, $s[$n].Status, $s[$n].Profile) }
                $c = Read-WinWardenChoice 'Session number to undo (B = back)'
                if ($c -match '^\d+$' -and [int]$c -le $s.Count) { Invoke-WinWardenCli -P @{ Undo = $true; Session = $s[[int]$c - 1].Id } | Out-Null; Read-Host '  Enter to continue' | Out-Null }
            }
            '^[Qq]$' { return 0 }
        }
    }
}
