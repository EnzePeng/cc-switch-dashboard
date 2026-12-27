@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"

set "ACTION=%~1"
if not defined ACTION set "ACTION=status"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0manage-dashboard.ps1" -Action "%ACTION%"
set "RESULT=%ERRORLEVEL%"

if "%~1"=="" (
    echo.
    pause
)

exit /b %RESULT%
