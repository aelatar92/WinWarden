<#
    Modules/SecurityAudit.ps1 : read-only security posture audit.

    Every check returns Pass / Fail / Unknown (Unknown = could not be determined, e.g. without elevation)
    with a short detail. Checks with a "Fix" point at catalog tweak ids, so fixing goes through the normal
    preview -> snapshot -> apply -> undo flow.
    Score = weighted share of passed checks among those that could be determined (High 3, Medium 2, Low 1).
#>

$script:WinWardenSevWeight = @{ High = 3; Medium = 2; Low = 1 }

function New-WinWardenCheckResult { param([ValidateSet('Pass', 'Fail', 'Unknown')][string]$Status, [string]$Detail) [pscustomobject]@{ Status = $Status; Detail = $Detail } }

function Get-WinWardenOtherAntivirus {
    <# Antivirus products other than Microsoft Defender registered with Windows Security Center (client Windows only). #>
    try {
        return @(Get-CimInstance -Namespace 'root\SecurityCenter2' -ClassName AntiVirusProduct -ErrorAction Stop |
                Where-Object { $_.displayName -and $_.displayName -notmatch 'Defender' } | ForEach-Object { [string]$_.displayName } | Sort-Object -Unique)
    } catch { return @() }
}

function Get-WinWardenDefenderAbsentResult {
    <# Result for an antivirus check when Microsoft Defender is not the active antivirus: says who protects the PC, if anyone. #>
    param($Status, [switch]$Brief)
    $other = @(Get-WinWardenOtherAntivirus)
    if ($other) { return (New-WinWardenCheckResult Unknown "Another antivirus is active ($($other -join ', ')); this Defender check does not apply") }
    if ($Brief) { return (New-WinWardenCheckResult Unknown 'Microsoft Defender is not running here; this check does not apply') }
    $mode = if ($Status -and $Status.AMRunningMode) { " (mode: $($Status.AMRunningMode))" } else { '' }
    return (New-WinWardenCheckResult Unknown "Microsoft Defender is not running$mode and no other antivirus is registered with Windows Security Center")
}

function Get-WinWardenRegValue {
    param([string]$Path, [string]$Name)
    try { return (Get-ItemProperty -LiteralPath $Path -Name $Name -ErrorAction Stop).$Name } catch { return $null }
}

function Get-WinWardenSecurityChecks {
    <# The check definitions. Test blocks must never throw (failures become Unknown). #>
    @(
        @{ Id = 'BitLocker'; Category = 'Encryption'; Severity = 'High'; Title = 'System drive encrypted (BitLocker)'; Test = {
                $v = Get-BitLockerVolume -MountPoint $env:SystemDrive -ErrorAction Stop
                if ($v.ProtectionStatus -eq 'On') { New-WinWardenCheckResult Pass "$($v.EncryptionMethod), $($v.VolumeStatus)" } else { New-WinWardenCheckResult Fail "Protection is $($v.ProtectionStatus) ($($v.VolumeStatus)). Turn on BitLocker / Device encryption in Settings > Privacy & security." }
            } },
        @{ Id = 'SecureBoot'; Category = 'Boot'; Severity = 'High'; Title = 'Secure Boot enabled'; Test = {
                if (Confirm-SecureBootUEFI -ErrorAction Stop) { New-WinWardenCheckResult Pass 'On' } else { New-WinWardenCheckResult Fail 'Off - enable Secure Boot in the UEFI firmware settings.' }
            } },
        @{ Id = 'TPM'; Category = 'Boot'; Severity = 'Medium'; Title = 'TPM present and ready'; Test = {
                $t = Get-Tpm -ErrorAction Stop
                if ($null -eq $t.TpmPresent) { return (New-WinWardenCheckResult Unknown 'Not readable without administrator rights') }
                if ($t.TpmPresent -and $t.TpmReady) { New-WinWardenCheckResult Pass 'Present and ready' } else { New-WinWardenCheckResult Fail "Present: $($t.TpmPresent), Ready: $($t.TpmReady)" }
            } },
        @{ Id = 'MemoryIntegrity'; Category = 'Boot'; Severity = 'Medium'; Title = 'Memory integrity (HVCI) on'; Fix = 'Security.MemoryIntegrity'; Test = {
                $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Stop
                if (@($dg.SecurityServicesRunning) -contains 2) { New-WinWardenCheckResult Pass 'Running' } else { New-WinWardenCheckResult Fail 'Not running' }
            } },
        @{ Id = 'CredentialGuard'; Category = 'Accounts'; Severity = 'Low'; Title = 'Credential Guard running'; Test = {
                $dg = Get-CimInstance -Namespace root\Microsoft\Windows\DeviceGuard -ClassName Win32_DeviceGuard -ErrorAction Stop
                if (@($dg.SecurityServicesRunning) -contains 1) { New-WinWardenCheckResult Pass 'Running' } else { New-WinWardenCheckResult Fail 'Not running (available on Enterprise/Education, or enabled by default on recent Windows 11)' }
            } },
        @{ Id = 'LsaProtection'; Category = 'Accounts'; Severity = 'Medium'; Title = 'LSA protection'; Fix = 'Security.LsaProtection'; Test = {
                $v = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa' 'RunAsPPL'
                if ($v -in 1, 2) { New-WinWardenCheckResult Pass "RunAsPPL = $v" } else { New-WinWardenCheckResult Fail 'Not enabled' }
            } },
        @{ Id = 'UAC'; Category = 'Accounts'; Severity = 'High'; Title = 'User Account Control at default or higher'; Fix = 'Security.UacDefault'; Test = {
                $k = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
                $lua = Get-WinWardenRegValue $k 'EnableLUA'; $c = Get-WinWardenRegValue $k 'ConsentPromptBehaviorAdmin'; $sd = Get-WinWardenRegValue $k 'PromptOnSecureDesktop'
                if ($lua -eq 0) { New-WinWardenCheckResult Fail 'UAC is turned off (EnableLUA = 0)' }
                elseif ($c -eq 0) { New-WinWardenCheckResult Fail 'Administrators are elevated without any prompt' }
                elseif ($sd -eq 0) { New-WinWardenCheckResult Fail 'Prompts are not shown on the secure desktop' }
                else { New-WinWardenCheckResult Pass "ConsentPromptBehaviorAdmin = $c" }
            } },
        @{ Id = 'AdminCount'; Category = 'Accounts'; Severity = 'Medium'; Title = 'Few local administrator accounts'; Test = {
                # Disabled local accounts (typically the built-in Administrator) cannot sign in, so they do not count.
                $disabled = @{}; foreach ($u in Get-LocalUser -ErrorAction SilentlyContinue) { if (-not $u.Enabled) { $disabled[$u.SID.Value] = $true } }
                $m = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | Where-Object { $_.ObjectClass -eq 'User' -and -not $disabled.ContainsKey([string]$_.SID.Value) })
                if ($m.Count -le 2) { New-WinWardenCheckResult Pass "$($m.Count) enabled administrator account(s)" } else { New-WinWardenCheckResult Fail "$($m.Count) enabled administrator accounts - use a standard account for daily work" }
            } },
        @{ Id = 'Guest'; Category = 'Accounts'; Severity = 'Medium'; Title = 'Guest account disabled'; Fix = 'Security.GuestDisabled'; Test = {
                $g = Get-LocalUser -ErrorAction Stop | Where-Object { $_.SID -like '*-501' }
                if (-not $g -or -not $g.Enabled) { New-WinWardenCheckResult Pass 'Disabled' } else { New-WinWardenCheckResult Fail 'The Guest account is enabled' }
            } },
        @{ Id = 'BuiltinAdmin'; Category = 'Accounts'; Severity = 'Low'; Title = 'Built-in Administrator account disabled'; Test = {
                $a = Get-LocalUser -ErrorAction Stop | Where-Object { $_.SID -like '*-500' }
                if (-not $a -or -not $a.Enabled) { New-WinWardenCheckResult Pass 'Disabled' } else { New-WinWardenCheckResult Fail 'Enabled - a well-known target for password guessing' }
            } },
        @{ Id = 'AutoLogon'; Category = 'Accounts'; Severity = 'High'; Title = 'No automatic sign-in with a stored password'; Test = {
                $k = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
                if ((Get-WinWardenRegValue $k 'AutoAdminLogon') -eq '1' -and $null -ne (Get-WinWardenRegValue $k 'DefaultPassword')) { New-WinWardenCheckResult Fail 'Automatic sign-in is on and a password is stored in the registry in plain text (run netplwiz to turn it off)' }
                else { New-WinWardenCheckResult Pass 'Not configured' }
            } },
        @{ Id = 'PasswordLength'; Category = 'Accounts'; Severity = 'Low'; Title = 'Local password minimum length >= 8'; Test = {
                # secedit writes fixed English key names in every Windows language (net accounts output is translated).
                $n = $null
                $tmp = Join-Path $env:TEMP ('ww-secpol-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.inf')
                try {
                    & secedit.exe /export /cfg $tmp /areas SECURITYPOLICY /quiet 2>&1 | Out-Null
                    if (Test-Path -LiteralPath $tmp) {
                        $l = Get-Content -LiteralPath $tmp -Encoding Unicode | Where-Object { $_ -match '^\s*MinimumPasswordLength\s*=\s*(\d+)' } | Select-Object -First 1
                        if ($l -match '=\s*(\d+)') { $n = [int]$Matches[1] }
                    }
                } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
                if ($null -eq $n) {
                    $line = (net.exe accounts) | Where-Object { $_ -match '^Minimum password length' } | Select-Object -First 1
                    if ($line) { $n = [int]($line -replace '\D', '') }
                }
                if ($null -eq $n) { return (New-WinWardenCheckResult Unknown 'Not readable (needs administrator)') }
                if ($n -ge 8) { New-WinWardenCheckResult Pass "$n characters" } else { New-WinWardenCheckResult Fail "$n characters (only affects local accounts; Microsoft accounts use their own policy)" }
            } },
        @{ Id = 'DefenderRealtime'; Category = 'Antivirus'; Severity = 'High'; Title = 'Antivirus real-time protection on'; Test = {
                $s = try { Get-MpComputerStatus -ErrorAction Stop } catch { $null }   # fails when Defender is not running
                if ($s -and $s.RealTimeProtectionEnabled) { New-WinWardenCheckResult Pass 'Microsoft Defender real-time protection on' }
                elseif ($s -and $s.AMRunningMode -eq 'Normal') { New-WinWardenCheckResult Fail 'Real-time protection is OFF' }
                else { Get-WinWardenDefenderAbsentResult -Status $s }
            } },
        @{ Id = 'DefenderSignatures'; Category = 'Antivirus'; Severity = 'Medium'; Title = 'Antivirus definitions up to date (< 3 days)'; Test = {
                if (-not (Test-WinWardenDefenderActive)) { return (Get-WinWardenDefenderAbsentResult -Brief) }
                $s = Get-MpComputerStatus -ErrorAction Stop
                $age = [int]$s.AntivirusSignatureAge
                if ($age -le 3) { New-WinWardenCheckResult Pass "$age day(s) old" } else { New-WinWardenCheckResult Fail "$age days old - run Windows Update" }
            } },
        @{ Id = 'PUA'; Category = 'Antivirus'; Severity = 'Low'; Title = 'Potentially unwanted app blocking'; Fix = 'Security.DefenderPUA'; Test = {
                if (-not (Test-WinWardenDefenderActive)) { return (Get-WinWardenDefenderAbsentResult -Brief) }
                if ((Get-MpPreference -ErrorAction Stop).PUAProtection -eq 1) { New-WinWardenCheckResult Pass 'On' } else { New-WinWardenCheckResult Fail 'Off' }
            } },
        @{ Id = 'NetworkProtection'; Category = 'Antivirus'; Severity = 'Low'; Title = 'Defender network protection'; Fix = 'Security.DefenderNetworkProtection'; Test = {
                if (-not (Test-WinWardenDefenderActive)) { return (Get-WinWardenDefenderAbsentResult -Brief) }
                if ((Get-MpPreference -ErrorAction Stop).EnableNetworkProtection -eq 1) { New-WinWardenCheckResult Pass 'On' } else { New-WinWardenCheckResult Fail 'Off' }
            } },
        @{ Id = 'SmartScreen'; Category = 'Antivirus'; Severity = 'Medium'; Title = 'SmartScreen for apps and files on'; Test = {
                $pol = Get-WinWardenRegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\System' 'EnableSmartScreen'
                $ui = Get-WinWardenRegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' 'SmartScreenEnabled'
                if ($pol -eq 0 -or $ui -eq 'Off') { New-WinWardenCheckResult Fail 'SmartScreen is turned off' } else { New-WinWardenCheckResult Pass 'On' }
            } },
        @{ Id = 'Firewall'; Category = 'Network'; Severity = 'High'; Title = 'Firewall on for every network profile'; Fix = 'Security.FirewallOn'; Test = {
                $off = @(Get-NetFirewallProfile -ErrorAction Stop | Where-Object { -not $_.Enabled })
                if (-not $off) { New-WinWardenCheckResult Pass 'Domain, Private and Public on' } else { New-WinWardenCheckResult Fail "Off for: $(($off.Name) -join ', ')" }
            } },
        # The fix only adds Network Level Authentication: switching Remote Desktop off is never proposed
        # automatically, because on a PC administered remotely that would lock the administrator out.
        @{ Id = 'RDP'; Category = 'Network'; Severity = 'Medium'; Title = 'Remote Desktop disabled (or protected)'; Fix = 'Security.RdpNla'; Test = {
                $deny = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections'
                $nla = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' 'UserAuthentication'
                if ($deny -ne 0) { New-WinWardenCheckResult Pass 'Remote Desktop is off' }
                elseif ($nla -ne 0) { New-WinWardenCheckResult Pass 'Remote Desktop is on, protected by Network Level Authentication (turn it off in Settings if you never use it)' }
                else { New-WinWardenCheckResult Fail 'Remote Desktop is on WITHOUT Network Level Authentication' }
            } },
        @{ Id = 'RdpNla'; Category = 'Network'; Severity = 'High'; Title = 'Remote Desktop requires Network Level Authentication'; Fix = 'Security.RdpNla'; Test = {
                $deny = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' 'fDenyTSConnections'
                $nla = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp' 'UserAuthentication'
                if ($deny -ne 0) { New-WinWardenCheckResult Pass 'Remote Desktop is off' } elseif ($nla -eq 1) { New-WinWardenCheckResult Pass 'NLA required' } else { New-WinWardenCheckResult Fail 'Remote Desktop is on WITHOUT NLA' }
            } },
        @{ Id = 'OpenPorts'; Category = 'Network'; Severity = 'Medium'; Title = 'No risky services listening on the network'; Test = {
                $risky = @{ 21 = 'FTP'; 22 = 'SSH'; 23 = 'Telnet'; 135 = 'RPC'; 139 = 'NetBIOS'; 445 = 'SMB'; 3389 = 'RDP'; 5900 = 'VNC'; 5985 = 'WinRM'; 5986 = 'WinRM' }
                $hits = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Where-Object { $_.LocalAddress -notmatch '^(127\.|::1)' -and $risky.ContainsKey([int]$_.LocalPort) } |
                    Sort-Object LocalPort -Unique | ForEach-Object { "$($_.LocalPort) ($($risky[[int]$_.LocalPort]))" })
                if (-not $hits) { New-WinWardenCheckResult Pass 'None' } else { New-WinWardenCheckResult Fail "Listening: $($hits -join ', '). Make sure the firewall only allows them on trusted networks." }
            } },
        @{ Id = 'SMB1'; Category = 'Network'; Severity = 'High'; Title = 'SMBv1 removed'; Fix = 'Security.SMB1'; Test = {
                $f = Get-WindowsOptionalFeature -Online -FeatureName SMB1Protocol -ErrorAction Stop
                if ($f.State -notlike 'Enable*') { New-WinWardenCheckResult Pass 'Not installed' } else { New-WinWardenCheckResult Fail 'SMB 1.0 is installed' }
            } },
        @{ Id = 'SmbSigning'; Category = 'Network'; Severity = 'Low'; Title = 'SMB signing required'; Fix = 'Net.SmbSigning'; Test = {
                # The effective settings (client and server): Windows 11 24H2 requires signing by default without any
                # registry value, so a missing value is not evidence that signing is off.
                $cli = $null; $srv = $null
                try { $cli = [bool](Get-SmbClientConfiguration -ErrorAction Stop).RequireSecuritySignature }
                catch { $v = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanWorkstation\Parameters' 'RequireSecuritySignature'; if ($null -ne $v) { $cli = ($v -eq 1) } }
                try { $srv = [bool](Get-SmbServerConfiguration -ErrorAction Stop).RequireSecuritySignature }
                catch { $v = Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Services\LanmanServer\Parameters' 'RequireSecuritySignature'; if ($null -ne $v) { $srv = ($v -eq 1) } }
                $txt = "client: $(if ($null -eq $cli) { 'unknown' } elseif ($cli) { 'required' } else { 'not required' }), server: $(if ($null -eq $srv) { 'unknown' } elseif ($srv) { 'required' } else { 'not required' })"
                if ($cli -eq $false -or $srv -eq $false) { New-WinWardenCheckResult Fail $txt }
                elseif ($null -eq $cli -or $null -eq $srv) { New-WinWardenCheckResult Unknown $txt }
                else { New-WinWardenCheckResult Pass $txt }
            } },
        @{ Id = 'LLMNR'; Category = 'Network'; Severity = 'Low'; Title = 'LLMNR disabled'; Fix = 'Net.DisableLLMNR'; Test = {
                if ((Get-WinWardenRegValue 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\DNSClient' 'EnableMulticast') -eq 0) { New-WinWardenCheckResult Pass 'Disabled' } else { New-WinWardenCheckResult Fail 'Enabled' }
            } },
        @{ Id = 'WPAD'; Category = 'Network'; Severity = 'Low'; Title = 'Proxy auto-discovery (WPAD) disabled'; Fix = 'Net.DisableWPAD'; Test = {
                if ((Get-WinWardenRegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\WinHttp' 'DisableWpad') -eq 1) { New-WinWardenCheckResult Pass 'Disabled' } else { New-WinWardenCheckResult Fail 'Enabled' }
            } },
        @{ Id = 'RemoteAssistance'; Category = 'Network'; Severity = 'Low'; Title = 'Remote Assistance disabled'; Fix = 'Security.RemoteAssistance'; Test = {
                if ((Get-WinWardenRegValue 'HKLM:\SYSTEM\CurrentControlSet\Control\Remote Assistance' 'fAllowToGetHelp') -eq 0) { New-WinWardenCheckResult Pass 'Disabled' } else { New-WinWardenCheckResult Fail 'Enabled' }
            } },
        @{ Id = 'UpdatesRecent'; Category = 'Updates'; Severity = 'High'; Title = 'Updates installed in the last 45 days'; Test = {
                $last = Get-HotFix -ErrorAction Stop | Where-Object { $_.InstalledOn } | Sort-Object InstalledOn -Descending | Select-Object -First 1
                if (-not $last) { return (New-WinWardenCheckResult Unknown 'No update history readable') }
                $d = [int]((Get-Date) - $last.InstalledOn).TotalDays
                if ($d -le 45) { New-WinWardenCheckResult Pass "Last update $d day(s) ago ($($last.HotFixID))" } else { New-WinWardenCheckResult Fail "Last update $d days ago - run Windows Update" }
            } },
        @{ Id = 'PendingReboot'; Category = 'Updates'; Severity = 'Low'; Title = 'No restart pending'; Test = {
                if (Test-WinWardenPendingReboot) { New-WinWardenCheckResult Fail 'A restart is pending to finish installing updates' } else { New-WinWardenCheckResult Pass 'None' }
            } },
        @{ Id = 'PowerShell2'; Category = 'Hardening'; Severity = 'Medium'; Title = 'PowerShell 2.0 removed'; Fix = 'Security.PowerShell2'; Test = {
                $f = Get-WindowsOptionalFeature -Online -FeatureName MicrosoftWindowsPowerShellV2Root -ErrorAction SilentlyContinue
                if (-not $f -or $f.State -notlike 'Enable*') { New-WinWardenCheckResult Pass 'Not installed' } else { New-WinWardenCheckResult Fail 'Installed' }
            } },
        @{ Id = 'AutoPlay'; Category = 'Hardening'; Severity = 'Low'; Title = 'AutoPlay / AutoRun disabled'; Fix = 'Security.AutoPlay'; Test = {
                if ((Get-WinWardenRegValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\Explorer' 'NoDriveTypeAutoRun') -eq 255) { New-WinWardenCheckResult Pass 'Disabled for all drives' } else { New-WinWardenCheckResult Fail 'Enabled for some drive types' }
            } }
    )
}

function Invoke-WinWardenSecurityAudit {
    <# Runs every check. Returns { Score; Passed; Failed; Unknown; Checks[] }. #>
    $rows = New-Object System.Collections.Generic.List[object]
    $i = 0; $defs = @(Get-WinWardenSecurityChecks)
    foreach ($c in $defs) {
        $i++
        Send-WinWardenProgress -Current $i -Total $defs.Count -Text $c.Title
        $r = $null
        try { $r = & $c.Test } catch { $r = New-WinWardenCheckResult Unknown "Not determinable: $($_.Exception.Message)" }
        if (-not $r) { $r = New-WinWardenCheckResult Unknown 'No result' }
        $fix = if ($c.Fix -and $r.Status -eq 'Fail') { $c.Fix } else { '' }
        $rows.Add([pscustomobject]@{ Id = $c.Id; Category = $c.Category; Severity = $c.Severity; Title = $c.Title; Status = $r.Status; Detail = $r.Detail; Fix = $fix })
    }
    $known = @($rows.ToArray() | Where-Object { $_.Status -ne 'Unknown' })
    $total = 0; $got = 0
    foreach ($k in $known) { $w = $script:WinWardenSevWeight[$k.Severity]; $total += $w; if ($k.Status -eq 'Pass') { $got += $w } }
    $score = if ($total) { [int][math]::Round(100 * $got / $total) } else { 0 }
    # Share of checks that could be determined: a high score with low coverage means little (e.g. not elevated).
    $coverage = if ($rows.Count) { [int][math]::Round(100 * $known.Count / $rows.Count) } else { 0 }
    Write-WinWardenLog -Component 'SecurityAudit' -Message "Security audit: score $score ($coverage% of checks determinable), $(@($known | Where-Object Status -eq 'Fail').Count) failing check(s)."
    return [pscustomobject]@{
        Score   = $score
        Coverage = $coverage
        Passed  = @($rows.ToArray() | Where-Object Status -eq 'Pass').Count
        Failed  = @($rows.ToArray() | Where-Object Status -eq 'Fail').Count
        Unknown = @($rows.ToArray() | Where-Object Status -eq 'Unknown').Count
        Checks  = $rows.ToArray()
    }
}

function Export-WinWardenSecurityAudit {
    param([Parameter(Mandatory)]$Audit, [Parameter(Mandatory)][string]$Path)
    $sections = @(
        @{ Title = "Security score: $($Audit.Score) / 100"; Text = "Passed $($Audit.Passed), failed $($Audit.Failed), not determinable $($Audit.Unknown) (score based on $($Audit.Coverage)% of the checks)." },
        @{ Title = 'Checks'; Rows = @($Audit.Checks | Sort-Object @{ e = { @{ Fail = 0; Unknown = 1; Pass = 2 }[$_.Status] } }, Category | Select-Object Status, Severity, Category, Title, Detail, Fix) }
    )
    ConvertTo-WinWardenHtml -Title 'WinWarden security audit' -Sections $sections | Set-Content -LiteralPath $Path -Encoding UTF8
}
