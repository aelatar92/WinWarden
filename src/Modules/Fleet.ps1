<#
    Modules/Fleet.ps1 : run WinWarden on several PCs through PowerShell Remoting (WinRM).

    For each computer: open a session, copy the single-file WinWarden.ps1 (and the config) to
    %ProgramData%\WinWarden\bin, run it silently in Audit, DryRun or Apply mode, collect exit code and
    output, and build one HTML report. Requirements on targets: WinRM enabled (Enable-PSRemoting) and an
    administrator account; workgroup PCs also need TrustedHosts on this PC. Credentials are entered by the
    user in the standard Windows prompt and are never stored.
#>

function Get-WinWardenFleetArguments {
    <# Command-line arguments for the remote run (testable without remoting). #>
    param([Parameter(Mandatory)][ValidateSet('Audit', 'DryRun', 'Apply')][string]$Mode, [string]$ConfigName, [switch]$AcceptRisk)
    $a = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', 'C:\ProgramData\WinWarden\bin\WinWarden.ps1')
    switch ($Mode) {
        'Audit' { $a += @('-Audit', '-Json', '-Silent') }
        'DryRun' { if (-not $ConfigName) { throw 'DryRun needs a config file.' }; $a += @('-Config', "C:\ProgramData\WinWarden\bin\$ConfigName", '-DryRun', '-Silent') }
        'Apply' {
            if (-not $ConfigName) { throw 'Apply needs a config file.' }
            $a += @('-Config', "C:\ProgramData\WinWarden\bin\$ConfigName", '-Silent')
            if ($AcceptRisk) { $a += '-AcceptRisk' }
        }
    }
    return $a
}

function Get-WinWardenFleetScript {
    <# Path of the single-file build to deploy. #>
    if ($script:WinWardenCompiledPath -and (Test-Path $script:WinWardenCompiledPath)) { return $script:WinWardenCompiledPath }
    $dist = Join-Path (Split-Path $script:WinWardenRoot -Parent) 'dist\WinWarden.ps1'
    if (Test-Path $dist) { return $dist }
    throw 'Fleet mode needs the single-file build (run build\Build.ps1 first).'
}

function Invoke-WinWardenFleet {
    # The remote script blocks get their values through param() and -ArgumentList, not $using:.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseUsingScopeModifierInNewRunspaces', '', Justification = 'Values are passed with -ArgumentList')]
    param(
        [Parameter(Mandatory)][string[]]$ComputerName,
        [ValidateSet('Audit', 'DryRun', 'Apply')][string]$Mode = 'Audit',
        [string]$ConfigPath,
        [pscredential]$Credential,
        [switch]$AcceptRisk
    )
    if ($ConfigPath -and [IO.Path]::GetFileName($ConfigPath) -in 'WinWarden.ps1', 'WinWarden.cmd') {
        throw (New-WinWardenUsageError "Rename the config file: '$([IO.Path]::GetFileName($ConfigPath))' is the name of the script Fleet deploys.")
    }
    $script = Get-WinWardenFleetScript
    if ($Mode -ne 'Audit' -and -not ($ConfigPath -and (Test-Path $ConfigPath))) { throw "$Mode mode needs an existing config file (-Config)." }
    $configName = if ($ConfigPath) { [IO.Path]::GetFileName($ConfigPath) } else { $null }
    $argList = Get-WinWardenFleetArguments -Mode $Mode -ConfigName $configName -AcceptRisk:$AcceptRisk
    $results = New-Object System.Collections.Generic.List[object]
    $n = 0
    $computers = @($ComputerName | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    $hashes = @{ 'WinWarden.ps1' = (Get-FileHash -LiteralPath $script -Algorithm SHA256).Hash }
    if ($ConfigPath) { $hashes[$configName] = (Get-FileHash -LiteralPath $ConfigPath -Algorithm SHA256).Hash }
    foreach ($c in $computers) {
        $n++
        if (Test-WinWardenCancel) { break }
        Send-WinWardenProgress -Current $n -Total $computers.Count -Text "$c ($Mode)"
        $row = [ordered]@{ Computer = $c; Status = ''; ExitCode = $null; Score = $null; Applied = $null; Detail = '' }
        $s = $null
        try {
            $p = @{ ComputerName = $c; ErrorAction = 'Stop' }
            if ($Credential) { $p.Credential = $Credential }
            $s = New-PSSession @p
            # The remote folder is locked to Administrators/SYSTEM (owner included) and the files are replaced, so a
            # local user on that computer cannot pre-create or swap the files WinWarden runs elevated there.
            Invoke-Command -Session $s -ArgumentList (, [string[]]@($hashes.Keys)) -ScriptBlock {
                param($names)
                foreach ($d in 'C:\ProgramData\WinWarden', 'C:\ProgramData\WinWarden\bin') {
                    # A link planted there is removed (never followed), then the folder gets a complete new DACL:
                    # icacls /grant:r kept entries such as 'Everyone: Modify' added by whoever created the folder.
                    $i = Get-Item -LiteralPath $d -Force -ErrorAction SilentlyContinue
                    if ($i -and ($i.Attributes -band [IO.FileAttributes]::ReparsePoint)) { [IO.Directory]::Delete($d, $false); $i = $null }
                    if (-not $i) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
                    & takeown.exe /F $d /A 2>&1 | Out-Null
                    $sec = New-Object Security.AccessControl.DirectorySecurity
                    $sec.SetAccessRuleProtection($true, $false)
                    foreach ($s in 'S-1-5-32-544', 'S-1-5-18') {
                        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $s), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
                    }
                    Set-Acl -LiteralPath $d -AclObject $sec -ErrorAction Stop
                }
                # Delete before copying: an overwritten file keeps its old owner. Other files (task scripts) stay.
                foreach ($n in $names) { Remove-Item -LiteralPath "C:\ProgramData\WinWarden\bin\$n" -Force -ErrorAction SilentlyContinue }
            }
            Copy-Item -LiteralPath $script -Destination 'C:\ProgramData\WinWarden\bin\WinWarden.ps1' -ToSession $s -Force
            if ($ConfigPath) { Copy-Item -LiteralPath $ConfigPath -Destination "C:\ProgramData\WinWarden\bin\$configName" -ToSession $s -Force }
            $r = Invoke-Command -Session $s -ArgumentList (, $argList), $hashes -ScriptBlock {
                param($a, $h)
                foreach ($k in $h.Keys) {
                    $got = (Get-FileHash -LiteralPath "C:\ProgramData\WinWarden\bin\$k" -Algorithm SHA256).Hash
                    if ($got -ne $h[$k]) { return [pscustomobject]@{ Exit = 2; Output = "ERROR: $k changed after copying (SHA-256 $got). Not run." } }
                }
                $out = & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" @a 2>&1 | ForEach-Object { [string]$_ }
                [pscustomobject]@{ Exit = $LASTEXITCODE; Output = ($out -join "`n") }
            }
            $row.ExitCode = $r.Exit
            $row.Status = switch ($r.Exit) { 0 { 'OK' } 1 { 'Completed with errors' } 2 { 'Blocked' } 3 { 'OK - restart needed' } 4 { 'OK - some changes kept' } default { "Exit $($r.Exit)" } }
            if ($Mode -eq 'Audit') {
                $json = ($r.Output -split "`n" | Where-Object { $_ -match '^\s*\{.*"Score"' } | Select-Object -Last 1)
                if ($json) { $j = $json | ConvertFrom-Json; $row.Score = $j.Score; $row.Applied = "$($j.Applied)/$($j.Total)" }
            } else {
                $m = [regex]::Match($r.Output, 'Applied (\d+), failed (\d+)')
                if ($m.Success) { $row.Applied = "$($m.Groups[1].Value) ok / $($m.Groups[2].Value) failed" }
            }
            $row.Detail = (($r.Output -split "`n") | Where-Object { $_ -match 'ERROR|Blocked|Session|Dry run' } | Select-Object -Last 3) -join ' | '
        } catch {
            $row.Status = 'Unreachable'; $row.Detail = $_.Exception.Message
        } finally { if ($s) { Remove-PSSession $s -ErrorAction SilentlyContinue } }
        Write-WinWardenLog -Component 'Fleet' -Level $(if ($row.Status -like 'OK*') { 'OK' } else { 'WARN' }) -Message "${c}: $($row.Status) $($row.Detail)"
        $results.Add([pscustomobject]$row)
    }
    $report = Join-Path (Get-WinWardenDataPath -Child Reports) ('Fleet-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.html')
    ConvertTo-WinWardenHtml -Title "WinWarden fleet - $Mode" -Sections @(@{ Title = "$($results.Count) computer(s)"; Rows = $results.ToArray() }) | Set-Content -LiteralPath $report -Encoding UTF8
    return [pscustomobject]@{ Mode = $Mode; Results = $results.ToArray(); Report = $report }
}
