@echo off
title MoonFox Vision
cd /d "%~dp0"
echo Starting MoonFox Vision...
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0launcher.ps1"
if errorlevel 11 goto blocked
if errorlevel 10 goto already_running
echo.
echo MoonFox Vision has stopped.
pause
exit /b

:already_running
echo.
echo The existing MoonFox Vision page has been opened.
echo Close this window when you no longer need it.
pause
exit /b

:blocked
echo.
echo MoonFox Vision could not replace the old process.
pause
