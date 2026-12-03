<#
.SYNOPSIS
    Starts Windows Sandbox and runs tests\Sandbox\Invoke-InSandbox.ps1 inside it: every tweak is applied,
    detected and undone in the disposable Sandbox, never on this PC.

.DESCRIPTION
    This script changes nothing on the host. It writes a .wsb file that maps the repository read-only and an
    output folder read-write into the Sandbox, then opens it. Results appear in the output folder while it runs
    (phase.txt, tweaks.jsonl) and done.json is written at the end; the Sandbox then shuts itself down.

    Needs the "Windows Sandbox" optional feature (Windows 10/11 Pro, Enterprise or Education).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-sandbox

.EXAMPLE
    # GUI test: every page, Balanced through Preview/Apply, then History > Restore original state (screenshots in OutDir).
    powershell -NoProfile -ExecutionPolicy Bypass -File tests\Sandbox\Start-SandboxTest.ps1 -OutDir C:\Temp\ww-gui -Gui
#>
param(
    [Parameter(Mandatory)][string]$OutDir,
    [string[]]$Only,
    [switch]$NoShutdown,
    [switch]$Gui,               # run Invoke-GuiTestInSandbox.ps1 instead: drive the GUI with UI Automation
    [int]$MemoryMB = 6144
)
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$exe = Join-Path $env:SystemRoot 'System32\WindowsSandbox.exe'
if (-not (Test-Path $exe)) { throw 'Windows Sandbox is not installed (optional feature Containers-DisposableClientVM).' }
if (Get-Process -Name WindowsSandbox, WindowsSandboxClient, WindowsSandboxRemoteSession -ErrorAction SilentlyContinue) { throw 'Windows Sandbox is already running (only one instance is allowed). Close it first.' }

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
Get-ChildItem -LiteralPath $OutDir -Force | Remove-Item -Recurse -Force

$inner = if ($Gui) { 'Invoke-GuiTestInSandbox.ps1' } else { 'Invoke-InSandbox.ps1' }
$psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "C:\WWsrc\tests\Sandbox\$inner", '-Repo', 'C:\WWsrc', '-Out', 'C:\WWout')
if ($Only -and -not $Gui) { $psArgs += @('-Only', ($Only -join ',')) }
if ($NoShutdown) { $psArgs += '-NoShutdown' }
$cmd = 'powershell.exe ' + ($psArgs -join ' ')
$esc = { param($s) [Security.SecurityElement]::Escape($s) }
$wsb = @"
<Configuration>
  <MemoryInMB>$MemoryMB</MemoryInMB>
  <ClipboardRedirection>Disable</ClipboardRedirection>
  <PrinterRedirection>Disable</PrinterRedirection>
  <AudioInput>Disable</AudioInput>
  <VideoInput>Disable</VideoInput>
  <MappedFolders>
    <MappedFolder><HostFolder>$(& $esc $repo)</HostFolder><SandboxFolder>C:\WWsrc</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>
    <MappedFolder><HostFolder>$(& $esc $OutDir)</HostFolder><SandboxFolder>C:\WWout</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>
  </MappedFolders>
  <LogonCommand><Command>$(& $esc $cmd)</Command></LogonCommand>
</Configuration>
"@
$wsbFile = Join-Path ([IO.Path]::GetTempPath()) 'WinWarden-sandbox-test.wsb'
Set-Content -LiteralPath $wsbFile -Value $wsb -Encoding UTF8
Start-Process -FilePath $exe -ArgumentList "`"$wsbFile`""
Write-Host "Windows Sandbox started. Watch $OutDir\phase.txt; results in $OutDir\done.json when finished."
