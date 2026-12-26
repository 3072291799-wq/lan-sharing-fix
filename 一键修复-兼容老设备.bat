@echo off
title LAN Sharing Fix - Max Compatibility
setlocal
cd /d "%~dp0"

fltmc >nul 2>&1
if errorlevel 1 (
    echo.
    echo   Requesting administrator privileges...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo.
echo   Max compatibility mode: SMB1 + share all printers
echo.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-LAN-Sharing.ps1" -MaxCompatibility -SharePrinters

echo.
echo   Done. Press any key to close.
pause >nul
