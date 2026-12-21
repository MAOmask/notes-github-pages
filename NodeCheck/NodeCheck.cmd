@echo off
setlocal EnableExtensions DisableDelayedExpansion
set "engine=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%ProgramFiles%\PowerShell\7\pwsh.exe" set "engine=%ProgramFiles%\PowerShell\7\pwsh.exe"
if not exist "%~dp0Invoke-NodeReport.ps1" (
    echo NodeCheck: Please extract all files from the ZIP before starting.
    pause
    exit /b 1
)
"%engine%" -NoLogo -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0Invoke-NodeReport.ps1" -Wizard
if errorlevel 1 (
    echo NodeCheck: See the message above and the guide in the ZIP.
    pause
    exit /b 1
)
endlocal
