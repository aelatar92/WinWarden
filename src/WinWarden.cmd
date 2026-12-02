@echo off
rem WinWarden launcher: runs WinWarden.ps1 with Windows PowerShell 5.1 (best Appx/restore point support).
rem All arguments are passed through, e.g.  WinWarden.cmd -Profile Balanced -DryRun
setlocal
set "WinWarden_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
"%WinWarden_PS%" -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0WinWarden.ps1" %*
exit /b %ERRORLEVEL%
