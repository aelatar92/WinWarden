<#
    WinWarden
    Core/Common.ps1 : shared paths, resource loading and small helpers.

    All code must stay compatible with Windows PowerShell 5.1 AND PowerShell 7
    (no ternary, no null-coalescing, no pipeline chain operators).
#>

$script:WinWardenVersion = '1.1.0'

# Root of the source tree when running from src\ (dev mode). In the compiled build this
# is the folder that holds WinWarden.ps1, and resources come from $script:WinWardenEmbedded instead.
if (-not $script:WinWardenRoot) { $script:WinWardenRoot = Split-Path -Parent $PSScriptRoot }

# Embedded resources (filled by build\Build.ps1). Key = relative path, value = base64 UTF-8 text.
if (-not $script:WinWardenEmbedded) { $script:WinWardenEmbedded = @{} }

function Get-WinWardenDataPath {
    <# Returns (and creates) the machine-wide data folder, or one of its sub folders. #>
    param([ValidateSet('', 'Sessions', 'Logs', 'Reports', 'Backups')][string]$Child = '')
    $base = $env:WinWarden_DATA
    if ([string]::IsNullOrWhiteSpace($base)) {
        $pd = $env:ProgramData
        if ([string]::IsNullOrWhiteSpace($pd)) { $pd = 'C:\ProgramData' }
        $base = Join-Path $pd 'WinWarden'
    }
    $path = if ($Child) { Join-Path $base $Child } else { $base }
    if (-not (Test-Path -LiteralPath $path)) { New-Item -ItemType Directory -Path $path -Force | Out-Null }
    return $path
}

function Get-WinWardenResource {
    <# Reads a text resource (catalog JSON, XAML, C#) from the embedded table or from disk. #>
    param([Parameter(Mandatory)][string]$RelativePath)
    $key = $RelativePath -replace '\\', '/'
    if ($script:WinWardenEmbedded.ContainsKey($key)) {
        return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($script:WinWardenEmbedded[$key]))
    }
    $file = Join-Path $script:WinWardenRoot ($key -replace '/', '\')
    if (-not (Test-Path -LiteralPath $file)) { throw "Resource not found: $RelativePath" }
    return [IO.File]::ReadAllText($file, [Text.Encoding]::UTF8)
}

function Get-WinWardenResourceList {
    <# Lists resource paths under a folder prefix, e.g. 'Catalog/tweaks/'. #>
    param([Parameter(Mandatory)][string]$Prefix)
    $Prefix = $Prefix -replace '\\', '/'
    if ($script:WinWardenEmbedded.Count -gt 0) {
        return @($script:WinWardenEmbedded.Keys | Where-Object { $_ -like "$Prefix*" } | Sort-Object)
    }
    $dir = Join-Path $script:WinWardenRoot ($Prefix -replace '/', '\')
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -File | Sort-Object Name | ForEach-Object { "$Prefix$($_.Name)" })
}

function Test-WinWardenAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WinWardenSystemInfo {
    <# Cached facts about the running system used by build filters, preflight and the dashboard. #>
    if ($script:WinWardenSysInfo) { return $script:WinWardenSysInfo }
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $build = [int]$cv.CurrentBuildNumber
    $isLaptop = $false
    try {
        $enc = Get-CimInstance Win32_SystemEnclosure -ErrorAction Stop
        # 8,9,10,11,14,30,31,32 = portable chassis types
        $isLaptop = @($enc.ChassisTypes | Where-Object { $_ -in 8, 9, 10, 11, 14, 30, 31, 32 }).Count -gt 0
        if (-not $isLaptop) { $isLaptop = $null -ne (Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue) }
    } catch { }
    $hasNpu = $false
    try {
        $hasNpu = $null -ne (Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object { $_.PNPClass -eq 'ComputeAccelerator' } | Select-Object -First 1)
    } catch { }
    $script:WinWardenSysInfo = [pscustomobject]@{
        Build        = $build
        UBR          = [int]$cv.UBR
        DisplayVer   = [string]$cv.DisplayVersion
        Edition      = [string]$cv.EditionID
        ProductName  = if ($build -ge 22000) { ([string]$cv.ProductName) -replace 'Windows 10', 'Windows 11' } else { [string]$cv.ProductName }
        IsWin11      = $build -ge 22000
        IsLaptop     = $isLaptop
        HasNpu       = $hasNpu
        IsAdmin      = Test-WinWardenAdmin
        PSVersion    = $PSVersionTable.PSVersion.ToString()
        PSEdition    = $PSVersionTable.PSEdition
        ComputerName = $env:COMPUTERNAME
        UserName     = "$env:USERDOMAIN\$env:USERNAME"
    }
    return $script:WinWardenSysInfo
}

function ConvertTo-WinWardenRegistryPath {
    <#
        Normalises 'HKCU:\X', 'HKLM:\X', 'HKEY_LOCAL_MACHINE\X' to a provider path 'Registry::HKEY_...\X'.
        HKCU paths are redirected to -UserRoot (e.g. 'HKEY_USERS\WinWarden_Default') when given.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$UserRoot)
    $p = $Path -replace '/', '\'
    $p = $p -replace '^Registry::', ''
    $p = $p -replace '^HKLM:\\?', 'HKEY_LOCAL_MACHINE\' -replace '^HKCU:\\?', 'HKEY_CURRENT_USER\' -replace '^HKCR:\\?', 'HKEY_CLASSES_ROOT\' -replace '^HKU:\\?', 'HKEY_USERS\'
    if ($UserRoot -and $p -match '^HKEY_CURRENT_USER(\\|$)') {
        $p = $UserRoot.TrimEnd('\') + $p.Substring('HKEY_CURRENT_USER'.Length)
    }
    return 'Registry::' + $p.TrimEnd('\')
}

function Test-WinWardenBuildSupported {
    <# Returns $null when the item supports this build, otherwise the reason it does not. #>
    param([Parameter(Mandatory)]$Item)
    $info = Get-WinWardenSystemInfo
    if ($Item.MinBuild -and $info.Build -lt [int]$Item.MinBuild) { return "Requires Windows build $($Item.MinBuild) or newer" }
    if ($Item.MaxBuild -and $info.Build -gt [int]$Item.MaxBuild) { return "Not applicable after Windows build $($Item.MaxBuild)" }
    if ($Item.Requires) {
        foreach ($req in @($Item.Requires)) {
            switch ($req) {
                'Laptop'    { if (-not $info.IsLaptop) { return 'Only applies to laptops' } }
                'Desktop'   { if ($info.IsLaptop) { return 'Not recommended on laptops (battery and heat)' } }
                'NPU'       { if (-not $info.HasNpu) { return 'No NPU detected' } }
                'Win11'     { if (-not $info.IsWin11) { return 'Windows 11 only' } }
                'Win10'     { if ($info.IsWin11) { return 'Windows 10 only' } }
                'Enterprise' { if ($info.Edition -notmatch 'Enterprise|Education') { return 'Enterprise/Education only' } }
                'NotHome'   { if ($info.Edition -match '^Core') { return 'Not available on Windows Home' } }
                'Firefox'   { if (-not (Test-WinWardenAppInstalled 'firefox.exe')) { return 'Firefox is not installed' } }
                'Chrome'    { if (-not (Test-WinWardenAppInstalled 'chrome.exe')) { return 'Google Chrome is not installed' } }
                'Brave'     { if (-not (Test-WinWardenAppInstalled 'brave.exe')) { return 'Brave is not installed' } }
                'WiFi'      { if (-not (Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.NdisPhysicalMedium -eq 9 })) { return 'No Wi-Fi adapter' } }
            }
        }
    }
    return $null
}

function New-WinWardenId {
    <# Session id: sortable timestamp plus a short random suffix. #>
    return (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4))
}

function ConvertTo-WinWardenJson {
    param([Parameter(Mandatory)]$InputObject, [int]$Depth = 12)
    return ($InputObject | ConvertTo-Json -Depth $Depth)
}

function Save-WinWardenJson {
    param([Parameter(Mandatory)]$InputObject, [Parameter(Mandatory)][string]$Path, [int]$Depth = 12)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($Path, (ConvertTo-WinWardenJson -InputObject $InputObject -Depth $Depth), (New-Object Text.UTF8Encoding($false)))
}

function Read-WinWardenJson {
    param([Parameter(Mandatory)][string]$Path)
    return ([IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json)
}

function Restart-WinWardenExplorer {
    <# Restarts Explorer so taskbar / Explorer tweaks become visible. #>
    Get-Process explorer -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 800
    if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) { Start-Process explorer.exe }
}

function Test-WinWardenAppInstalled {
    <# True when an executable is registered under App Paths (how browsers register themselves). #>
    param([Parameter(Mandatory)][string]$Exe)
    foreach ($h in 'HKLM:', 'HKCU:') {
        if (Test-Path "$h\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\$Exe") { return $true }
    }
    return $false
}

#region Settings (%ProgramData%\WinWarden\settings.json) ------------------------------------------------
function Get-WinWardenSettings {
    # Read every time (tiny file): the GUI and its background runspace must see the same values.
    $f = Join-Path (Get-WinWardenDataPath) 'settings.json'
    $h = @{}
    if (Test-Path -LiteralPath $f) { try { foreach ($p in (Read-WinWardenJson -Path $f).PSObject.Properties) { $h[$p.Name] = $p.Value } } catch { } }
    return $h
}
function Get-WinWardenSetting {
    param([Parameter(Mandatory)][string]$Name, $Default)
    $s = Get-WinWardenSettings
    if ($s.ContainsKey($Name) -and $null -ne $s[$Name]) { return $s[$Name] }
    return $Default
}
function Set-WinWardenSetting {
    param([Parameter(Mandatory)][string]$Name, $Value)
    $s = Get-WinWardenSettings
    $s[$Name] = $Value
    Save-WinWardenJson -InputObject $s -Path (Join-Path (Get-WinWardenDataPath) 'settings.json')
}
#endregion
