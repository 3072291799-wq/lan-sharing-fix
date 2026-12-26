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
powershell -NoProfile -ExecutionPolicy Bypass -Command "$p='%~dp0Fix-LAN-Sharing.ps1'; $t=Join-Path $env:TEMP ('LANFix_'+[guid]::NewGuid().ToString('N')+'.ps1'); [IO.File]::WriteAllText($t,[IO.File]::ReadAllText($p,[Text.Encoding]::UTF8),(New-Object Text.UTF8Encoding $true)); try { & $t -MaxCompatibility -SharePrinters } finally { Remove-Item -LiteralPath $t -Force -ErrorAction SilentlyContinue }"

echo.
echo   Done. Press any key to close.
pause >nul