@echo off
setlocal
if /I "%~1"=="-Cli" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0nomm_gh_updater.ps1" %2 %3 %4 %5 %6 %7 %8 %9
    exit /b %ERRORLEVEL%
)
if /I "%~1"=="-Action" (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0nomm_gh_updater.ps1" %*
    exit /b %ERRORLEVEL%
)
start "" /b powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%~dp0nomm_gh_gui.ps1" %*
