<#
    Core/Report.ps1 : self-contained HTML reports (sessions and tools). No external resources.
#>

function ConvertTo-WinWardenHtmlEncoded { param([string]$Text) return [Net.WebUtility]::HtmlEncode([string]$Text) }

function ConvertTo-WinWardenHtml {
    <# Sections: @{ Title; Text } (preformatted) or @{ Title; Rows = objects } (table). #>
    param([Parameter(Mandatory)][string]$Title, [object[]]$Sections)
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append(@"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>$(ConvertTo-WinWardenHtmlEncoded $Title)</title>
<style>
:root{--bg:#f6f7f9;--fg:#1b1f24;--card:#fff;--muted:#5d6670;--line:#dde1e6;--ok:#1a7f37;--warn:#9a6700;--err:#cf222e;--acc:#0b63ce}
@media (prefers-color-scheme:dark){:root{--bg:#111418;--fg:#e6e8eb;--card:#1a1e24;--muted:#9aa4ae;--line:#2c323a;--ok:#3fb950;--warn:#d29922;--err:#f85149;--acc:#58a6ff}}
body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 "Segoe UI",system-ui,sans-serif}
main{max-width:1100px;margin:0 auto;padding:24px 16px}
h1{font-size:22px;margin:0 0 4px}.sub{color:var(--muted);margin-bottom:20px}
section{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:16px;margin-bottom:16px;overflow-x:auto}
h2{font-size:16px;margin:0 0 10px}
table{border-collapse:collapse;width:100%;font-size:13px}th,td{text-align:left;padding:6px 8px;border-bottom:1px solid var(--line);vertical-align:top}
th{color:var(--muted);font-weight:600}pre{white-space:pre-wrap;margin:0;font:12px/1.45 Consolas,monospace}
.OK,.Applied,.Pass,.Completed{color:var(--ok)}.WARN,.Warn,.Partial,.CompletedWithErrors,.Skipped,.Cancelled,.NotReverted{color:var(--warn)}.Error,.ERROR,.Fail,.Failed,.RollbackIncomplete{color:var(--err)}
</style></head><body><main>
<h1>$(ConvertTo-WinWardenHtmlEncoded $Title)</h1>
<div class="sub">WinWarden $script:WinWardenVersion &middot; $env:COMPUTERNAME &middot; $((Get-Date).ToString('yyyy-MM-dd HH:mm'))</div>
"@)
    foreach ($s in @($Sections)) {
        if (-not $s) { continue }
        [void]$sb.Append("<section><h2>$(ConvertTo-WinWardenHtmlEncoded $s.Title)</h2>")
        if ($s.Rows) {
            $rows = @($s.Rows)
            $cols = @($rows[0].PSObject.Properties.Name)
            [void]$sb.Append('<table><tr>')
            foreach ($c in $cols) { [void]$sb.Append("<th>$(ConvertTo-WinWardenHtmlEncoded $c)</th>") }
            [void]$sb.Append('</tr>')
            foreach ($row in $rows) {
                [void]$sb.Append('<tr>')
                foreach ($c in $cols) {
                    $v = $row.$c
                    if ($v -is [array]) { $v = $v -join ', ' }
                    $v = [string]$v
                    [void]$sb.Append("<td class=`"$(ConvertTo-WinWardenHtmlEncoded $v)`">$(ConvertTo-WinWardenHtmlEncoded $v)</td>")
                }
                [void]$sb.Append('</tr>')
            }
            [void]$sb.Append('</table>')
        } elseif ($null -ne $s.Text) {
            [void]$sb.Append("<pre>$(ConvertTo-WinWardenHtmlEncoded ([string]$s.Text))</pre>")
        } else {
            [void]$sb.Append('<p>No data.</p>')
        }
        [void]$sb.Append('</section>')
    }
    [void]$sb.Append('</main></body></html>')
    return $sb.ToString()
}

function New-WinWardenSessionReport {
    <# Writes Reports\<session>.html and returns its path. #>
    param([Parameter(Mandatory)][string]$SessionId)
    $s = Get-WinWardenSession -Id $SessionId
    $m = $s.Meta
    $info = [pscustomobject]@{
        Session = $m.Id; Mode = $m.Mode; Status = $m.Status; Profile = $m.Profile; Target = $m.Target
        Started = $m.Created; Finished = $m.Finished; RestorePoint = $m.RestorePoint
    }
    $sections = @(@{ Title = 'Session'; Rows = @($info) })
    if ($m.Summary -and $m.Summary.Results) {
        $sections += @{ Title = 'Items'; Rows = @($m.Summary.Results | Select-Object Title, Risk, Result, Status, Error) }
    }
    if ($s.Snapshot.Count) {
        $rows = foreach ($e in $s.Snapshot) {
            $d = Invoke-WinWardenActionVerb -Verb Describe -Action $e.Action
            [pscustomobject]@{ Item = $e.ItemId; Target = $d.Target; Before = (Invoke-WinWardenActionVerb -Verb Format -Action $e.Action -State $e.State); After = $d.New }
        }
        $sections += @{ Title = 'Changes (before / after)'; Rows = @($rows) }
    }
    $sections += @{ Title = 'How to undo'; Text = "WinWarden.cmd -Undo -Session $($m.Id)`nor open History in the GUI and choose 'Undo session'." }
    $path = Join-Path (Get-WinWardenDataPath -Child Reports) "$($m.Id).html"
    ConvertTo-WinWardenHtml -Title "WinWarden session $($m.Id)" -Sections $sections | Set-Content -LiteralPath $path -Encoding UTF8
    return $path
}
