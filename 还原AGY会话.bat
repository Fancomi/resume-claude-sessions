@echo off
chcp 65001 >nul
goto :run

:notes
REM Windows launcher for Antigravity (AGY) sessions.
REM Double-click to choose WezTerm (default, 5s timeout) or Windows Terminal.
REM Pass arguments (e.g. -TerminalHost wt, -List, -AutoSelect -DryRun) to skip the prompt.

:run
setlocal EnableExtensions
set "SCRIPT=%~dp0resume-agy-sessions.ps1"
set "HOST="
set "INTERACTIVE=0"

if not exist "%SCRIPT%" (
    echo [error] Missing PowerShell launcher: "%SCRIPT%" 1>&2
    exit /b 2
)

if not "%~1"=="" goto :launch
set "INTERACTIVE=1"
echo.
echo  Select terminal host (default WezTerm in 5s):
echo    [1] WezTerm           Grouped sessions share one window with tabs
echo    [2] Windows Terminal  Grouped tabs running PowerShell (fallback: conhost)
choice /c 12 /n /t 5 /d 1 /m "  Press 1 or 2: "
if errorlevel 2 (
    where wt.exe >nul 2>nul
    if errorlevel 1 (
        echo  Windows Terminal not found; falling back to standalone PowerShell windows.
        set "HOST=-TerminalHost conhost"
    ) else (
        set "HOST=-TerminalHost wt"
    )
) else (
    set "HOST=-TerminalHost wezterm"
)

:launch
powershell -NoProfile -STA -ExecutionPolicy Bypass -File "%SCRIPT%" %HOST% %*
set "RC=%errorlevel%"
if not "%RC%"=="0" (
    echo [error] AGY session launcher failed with exit code %RC%. 1>&2
    if "%INTERACTIVE%"=="1" pause
)
exit /b %RC%
