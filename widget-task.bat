@echo off
setlocal
chcp 65001 >nul
cd /d "%~dp0"

set "ACTION=%~1"
if not defined ACTION set "ACTION=status"

set "REMOVE_DATA="
if /I "%~2"=="--remove-data" set "REMOVE_DATA=-RemoveData"

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0widget\manage-widget.ps1" -Action "%ACTION%" %REMOVE_DATA%
set "RESULT=%ERRORLEVEL%"

if "%~1"=="" (
    echo.
    pause
)

exit /b %RESULT%
